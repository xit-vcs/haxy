const std = @import("std");
const xit = @import("xit");
const rp = xit.repo;
const obj = xit.object;
const tr = xit.tree;
const hash = xit.hash;
const evt = @import("./event.zig");
const serve_common = @import("./serve_common.zig");
const serve_http = @import("./serve_http.zig");
const popularity = @import("./popularity.zig");
const torrent = @import("./torrent.zig");
const archive = @import("./archive.zig");
const ui = @import("./ui.zig");
const fork = @import("./fork.zig");
const pch = @import("./patch.zig");
const notify = @import("./notify.zig");
const xitui = xit.xitui;
const wgt = xitui.widget;
const Focus = xitui.focus.Focus;
const Grid = xitui.grid.Grid;

const cookie_name = "haxy_session";
// the session cookie a login or a claimed auto-login sets; both must scope
// it the same way. lax so links from other sites arrive logged in, and a
// max-age (chrome's 400 day cap) so it outlives the browser.
const session_cookie_fmt = cookie_name ++ "={s}; Path=/; HttpOnly; SameSite=Lax; Max-Age=34560000";
const form_flash_cookie = "haxy_form_flash";
const local_flash_cookie = "haxy_local_flash";
const local_required_title_prefix = "required_title:";
const local_sync_failure_prefix = "sync:";
const local_assignment_prefix = "assignment:";

pub const Embed = struct {
    path: []const u8,
    content_type: []const u8,
    body: []const u8,
};

// what a program built on haxy as a library swaps in for haxy's own web UI,
// by declaring it as `pub const haxy_frontend` in its root file
pub const Frontend = struct {
    // served ahead of haxy's own files, so one with the same path replaces it.
    // "index.html" is the page template.
    files: []const Embed = &.{},
    // writes the html for the template's HAXY_HTML token in place of haxy's
    renderHtml: ?fn (allocator: std.mem.Allocator, page: *const ui.Page, session: *const ui.Session.Data, writer: *std.Io.Writer) anyerror!void = null,
    // starts the title written for the template's HAXY_TITLE token
    site_name: []const u8 = "HAXY",
};

const frontend: Frontend = if (@hasDecl(@import("root"), "haxy_frontend")) @import("root").haxy_frontend else .{};

const embeds = [_]Embed{
    .{ .path = "index.html", .content_type = "text/html; charset=utf-8", .body = @embedFile("embed/index.html") },
    .{ .path = "script.js", .content_type = "text/javascript; charset=utf-8", .body = @embedFile("embed/script.js") },
    .{ .path = "HaxyMono-Core.woff2", .content_type = "font/woff2", .body = @embedFile("embed/HaxyMono-Core.woff2") },
    .{ .path = "HaxyMono-Full.woff2", .content_type = "font/woff2", .body = @embedFile("embed/HaxyMono-Full.woff2") },
    .{ .path = "haxy.wasm", .content_type = "application/wasm", .body = @embedFile("haxy.wasm") },
};

// changes whenever any embed does, so a url carrying it can be cached for good.
// hashing at comptime is too slow, so the listener sets it before serving
var asset_version: [16]u8 = @splat('0');

pub fn initAssetVersion() void {
    var hasher = std.hash.Wyhash.init(0);
    for (frontend.files ++ embeds) |embed| hasher.update(embed.body);
    asset_version = std.fmt.hex(hasher.final());
}

// what a web request is served from: the multi-user server (admin repo +
// login sessions) or a single local repo.
pub const Host = union(evt.HostKind) {
    local: ui.RepoSource,
    server: struct {
        admin_repo_path: []const u8,
        users_path: []const u8,
        // where served repos put their scratch databases, or null for each repo's dir
        temp_path: ?[]const u8 = null,
        session_store: SessionStore,
        // the public url of this listener, which git's http clones share
        web_url: []const u8,
        ssh_url: ?[]const u8,
        git_ssh_prefix: []const u8,
        serve_git: serve_http.GitHandler,
    },

    // where this host's event writes go
    pub fn event(self: Host) evt.Host {
        return switch (self) {
            .local => .local,
            .server => |server| .{ .server = .{ .users_path = server.users_path, .admin_repo_path = server.admin_repo_path } },
        };
    }
};

// an on-disk repo resolved from a request url. server paths are owned.
const RequestRepoSource = struct {
    source: ui.RepoSource,
    owned_path: ?[]const u8 = null,

    fn deinit(self: RequestRepoSource, allocator: std.mem.Allocator) void {
        if (self.owned_path) |path| allocator.free(path);
    }
};

// the "owner:name" identity a repo url base names, or null for any other base
fn repoBaseIdentity(repo_base: []const u8) ?[]const u8 {
    if (repo_base.len < 2 or repo_base[0] != '/') return null;
    const identity = repo_base[1..];
    if (std.mem.indexOfScalar(u8, identity, ':') == null or std.mem.indexOfAny(u8, identity, "/+") != null) return null;
    return identity;
}

// the route a url names under this host's url scheme
fn routeFromUrl(host: Host, path: []const u8) ?ui.RoutablePage {
    return switch (host) {
        .server => ui.RoutablePage.fromUrl(path),
        .local => ui.RoutablePage.fromUrlLocal(path),
    };
}

fn requestRepoSource(io: std.Io, allocator: std.mem.Allocator, host: Host, repo_base: []const u8) !?RequestRepoSource {
    return switch (host) {
        .server => |server| blk: {
            const identity = repoBaseIdentity(repo_base) orelse break :blk null;
            const path = switch (try serve_common.resolveRepoPath(io, allocator, server.users_path, server.admin_repo_path, identity)) {
                .ok => |value| value,
                .invalid, .not_found => break :blk null,
            };
            break :blk .{
                .source = .{ .path = path, .repo_kind = .xit, .temp_path = server.temp_path },
                .owned_path = path,
            };
        },
        .local => |source| if (repo_base.len == 0) .{ .source = source } else null,
    };
}

pub fn handleConnection(
    io: std.Io,
    allocator: std.mem.Allocator,
    stream: std.Io.net.Stream,
    host: Host,
    err: *std.Io.Writer,
) !void {
    var send_buffer: [64 * 1024]u8 = undefined;
    var recv_buffer: [64 * 1024]u8 = undefined;
    var conn_br = stream.reader(io, &recv_buffer);
    var conn_bw = stream.writer(io, &send_buffer);
    var http_server = std.http.Server.init(&conn_br.interface, &conn_bw.interface);

    // serve multiple requests on a single connection so HTTP/1.1 keep-alive
    // works — important for browser-native form POST: after the 303 the
    // browser issues GET / on the same socket, and forcibly closing here
    // would race the follow-up request into a "site can't be reached".
    while (http_server.reader.state == .ready) {
        var request = http_server.receiveHead() catch |receive_err| switch (receive_err) {
            error.HttpConnectionClosing => break,
            error.ReadFailed => break,
            else => |e| return e,
        };

        switch (host) {
            .server => |server| if (serve_http.isGitRequest(&request.head)) {
                try server.serve_git(io, allocator, server.users_path, server.admin_repo_path, server.temp_path, stream.socket.address, &http_server, &request, err);
                // git's responses end with "Connection: close"
                break;
            },
            .local => {},
        }

        // reading a POST body can overwrite the head, so its target is copied
        const owned_target = if (request.head.method == .POST) try allocator.dupe(u8, request.head.target) else null;
        defer if (owned_target) |target| allocator.free(target);
        const target = owned_target orelse request.head.target;
        const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
        // only anonymous visitors to the server use the pinned lane, since crawlers have no session
        const pinned = std.mem.indexOf(u8, path, "/object:") != null and switch (host) {
            .server => |server| blk: {
                const token = getCookieValue(&request, cookie_name) orelse break :blk true;
                var user_id: [evt.event_id_size]u8 = undefined;
                break :blk !server.session_store.lookup(token, &user_id);
            },
            .local => false,
        };
        const lane_maybe: ?*std.Io.Semaphore = if (findEmbed(path) != null)
            // embeds are served from memory, so they skip the line
            null
        else if (isDownload(path))
            &downloads_building
        else if (pinned)
            &pinned_building
        else
            &pages_building;
        // only the pages lane is waited for. the others refuse at once when full, freeing the connection
        if (lane_maybe) |lane| lane.waitTimeout(io, .{ .duration = .{ .raw = if (lane == &pages_building) page_wait else .zero, .clock = .awake } }) catch |wait_err| switch (wait_err) {
            // its client may give up before a longer wait ends, wasting the work
            error.Timeout => {
                try respondBusy(&request);
                continue;
            },
            error.Canceled => |e| return e,
        };
        defer if (lane_maybe) |lane| lane.post(io);
        handleRequest(io, &request, target, allocator, host, stream.socket.address, err) catch |request_err| {
            serve_common.logError(io, err, "web ui request failed: {s} {s} {s}\n", .{ @errorName(request_err), @tagName(request.head.method), target });
            // best-effort 500. if handleRequest already started writing a
            // response before throwing, this respond may fail too, but at
            // that point the connection is unrecoverable anyway.
            request.respond(@errorName(request_err), .{
                .status = .internal_server_error,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
            }) catch {};
        };
    }
}

// requests handled at once. more would only share the cores, making each slower.
// pages pinned to a commit get their own small lane, since crawlers flood them
var pages_building: std.Io.Semaphore = .{ .permits = 6 };
var pinned_building: std.Io.Semaphore = .{ .permits = 4 };
// a download holds its place for as long as its client takes, but mostly waits
// on the network, so many run at once
var downloads_building: std.Io.Semaphore = .{ .permits = 64 };
// how long a request waits for its turn before it's refused
const page_wait = std.Io.Duration.fromSeconds(5);

// a file for an hf client or from a web seed, or a tar.gz, whose builds have a lower limit too
fn isDownload(path: []const u8) bool {
    if (hubRequest(.{ .scheme = "", .path = .{ .percent_encoded = path } })) |hub| return hub.kind == .resolve or hub.kind == .xet;
    if (torrentRequest(path)) |torrent_request| return torrent_request.file != null;
    return ui.RoutablePage.fromTarUrl(path) != null;
}

fn respondBusy(request: *std.http.Server.Request) !void {
    try request.respond("the server is busy, try again shortly", .{
        .status = .service_unavailable,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/plain" },
            .{ .name = "retry-after", .value = "5" },
        },
    });
}

fn handleRequest(
    io: std.Io,
    request: *std.http.Server.Request,
    target: []const u8,
    allocator: std.mem.Allocator,
    host: Host,
    // the connection's peer
    peer: std.Io.net.IpAddress,
    error_writer: *std.Io.Writer,
) !void {
    const method = request.head.method;
    const uri = try std.Uri.parseAfterScheme("", target);
    const path = uri.path.percent_encoded;

    // POST routes can be scoped by any page, so they can redirect using
    // the base of the URL. this allows logging in to keep you on the page
    // you were on. local mode has no accounts, so only the repo routes.
    if (method == .POST) {
        if (!isSameOrigin(request)) return respondForbidden(request);
        switch (host) {
            .server => |server| {
                // "repo/new" and "user/new" come before "new", which would claim them
                const PostRoute = enum { login, logout, @"repo/new", @"user/new", user, addkey, removekey, delete, settings, grant, revoke, promote, demote, protect, unprotect, default, new, edit, remove, open, close, resolve, publish, merge, squash, attach, assign, unassign, subscribe, mute, undo, search };
                inline for (@typeInfo(PostRoute).@"enum".field_names) |name| {
                    const suffix = "/" ++ name;
                    if (std.mem.endsWith(u8, path, suffix)) {
                        const base = path[0 .. path.len - suffix.len];
                        return switch (@field(PostRoute, name)) {
                            .login => handleLogin(io, request, allocator, base, server.admin_repo_path, server.session_store),
                            .logout => handleLogout(request, allocator, base, server.session_store),
                            .@"repo/new" => handleRepoNew(io, request, allocator, path, server.admin_repo_path, server.users_path, server.session_store),
                            .@"user/new" => handleUserNew(io, request, allocator, path, server.admin_repo_path, server.users_path, server.session_store, error_writer),
                            .user => handleUserSettings(io, request, allocator, base, server.admin_repo_path, server.users_path, server.session_store),
                            .addkey => handleUserKeyAdd(io, request, allocator, base, server.admin_repo_path, server.users_path, server.session_store),
                            .removekey => handleUserKeyRemove(io, request, allocator, base, server.admin_repo_path, server.users_path, server.session_store),
                            .delete => handleDelete(io, request, allocator, path, server, error_writer),
                            .settings => handleRepoSettings(io, request, allocator, path, host),
                            .grant => handleMembers(io, request, allocator, base, host, .grant),
                            .revoke => handleMembers(io, request, allocator, base, host, .revoke),
                            .promote => handleMembers(io, request, allocator, base, host, .promote),
                            .demote => handleMembers(io, request, allocator, base, host, .demote),
                            .protect => handleBranches(io, request, allocator, base, host, .protect),
                            .unprotect => handleBranches(io, request, allocator, base, host, .unprotect),
                            .default => handleBranches(io, request, allocator, base, host, .default),
                            .new => handleNew(io, request, allocator, base, host),
                            .edit => handleEdit(io, request, allocator, base, host),
                            .remove => handleRemove(io, request, allocator, base, host),
                            .open => handleThreadStatus(io, request, allocator, base, host, true),
                            .close => handleThreadStatus(io, request, allocator, base, host, false),
                            .resolve => handleThreadResolve(io, request, allocator, base, host),
                            .publish => handlePatchPublish(io, request, allocator, base, host),
                            .merge => handlePatchMerge(io, request, allocator, base, host, .source),
                            .squash => handlePatchMerge(io, request, allocator, base, host, .squash),
                            .undo => handleUndo(io, request, allocator, base, host),
                            .attach => handleAttach(io, request, allocator, base, host),
                            .assign => handleAssign(io, request, allocator, base, host),
                            .unassign => handleUnassign(io, request, allocator, base, host),
                            .subscribe => handleNotify(io, request, allocator, base, host, server.users_path, .subscribe),
                            .mute => handleNotify(io, request, allocator, base, host, server.users_path, .mute),
                            .search => handleSearch(request, allocator, base, host),
                        };
                    }
                }
            },
            .local => |local| {
                const PostRoute = enum { new, edit, remove, open, close, resolve, sync, attach, assign, unassign, search };
                inline for (@typeInfo(PostRoute).@"enum".field_names) |name| {
                    const suffix = "/" ++ name;
                    if (std.mem.endsWith(u8, path, suffix)) {
                        const base = path[0 .. path.len - suffix.len];
                        return switch (@field(PostRoute, name)) {
                            .new => handleNew(io, request, allocator, base, host),
                            .edit => handleEdit(io, request, allocator, base, host),
                            .remove => handleRemove(io, request, allocator, base, host),
                            .open => handleThreadStatus(io, request, allocator, base, host, true),
                            .close => handleThreadStatus(io, request, allocator, base, host, false),
                            .resolve => handleThreadResolve(io, request, allocator, base, host),
                            .sync => handleSync(io, request, allocator, base, local),
                            .attach => handleAttach(io, request, allocator, base, host),
                            .assign => handleAssign(io, request, allocator, base, host),
                            .unassign => handleUnassign(io, request, allocator, base, host),
                            .search => handleSearch(request, allocator, base, host),
                        };
                    }
                }
            },
        }
    }

    const get_or_head = method == .GET or method == .HEAD;
    if (!get_or_head) {
        try request.respond("method not allowed", .{
            .status = .method_not_allowed,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
        });
        return;
    }

    // go asks for an import path's source with go-get=1. module paths can't
    // hold the colon in repo urls, so owner/name stands for owner:name
    if (uri.query) |query| if (std.mem.eql(u8, query.percent_encoded, "go-get=1")) switch (host) {
        .server => |server| return serveGoImport(request, allocator, server.web_url, path),
        .local => {},
    };

    if (std.mem.eql(u8, path, "/favicon.ico")) {
        try request.respond("", .{
            .status = .no_content,
            .extra_headers = &.{.{ .name = "content-type", .value = "image/x-icon" }},
        });
        return;
    }

    // hugging face hub clients name a repo owner/name, which no page url does
    if (host == .server) if (hubRequest(uri)) |hub| return serveHub(io, request, allocator, hub, host, peer);
    // a repo's torrent, and the files its web seed downloads
    if (host == .server) if (torrentRequest(path)) |torrent_request| return serveTorrent(io, request, allocator, torrent_request, host, peer);
    // a branch or tag as a tar.gz
    if (host == .server) if (ui.RoutablePage.fromTarUrl(path)) |tar| return serveTar(io, request, allocator, tar, host, peer);

    // raw files and attachments serve bytes rather than a page, so they are
    // matched before the routable pages
    if (ui.RoutablePage.fromRawUrl(path, host == .local)) |raw| return serveRaw(io, request, allocator, raw, host);
    if (attachmentRequest(path)) |attachment| return serveAttachment(io, request, allocator, attachment, host);

    // embeds are matched before the pages so an embed's name never reads as a user
    if (findEmbed(path)) |embed| {
        if (uri.query) |query| if (std.mem.startsWith(u8, query.percent_encoded, "v=") and std.mem.eql(u8, query.percent_encoded[2..], &asset_version))
            return request.respond(embed.body, .{ .extra_headers = &.{
                .{ .name = "content-type", .value = embed.content_type },
                .{ .name = "cache-control", .value = "public, max-age=31536000, immutable" },
            } });
        // the embeds change with every build, so the browser must revalidate
        // rather than heuristically cache them across server restarts. the tag
        // lets an unchanged embed answer with a 304 instead of its body.
        const tag = std.fmt.hex(std.hash.Wyhash.hash(0, embed.body));
        const etag = "\"".* ++ tag ++ "\"".*;
        const headers: []const std.http.Header = &.{
            .{ .name = "content-type", .value = embed.content_type },
            .{ .name = "cache-control", .value = "no-cache" },
            .{ .name = "etag", .value = &etag },
        };
        // a proxy that compresses may weaken the tag, so the hash is matched anywhere in the header
        if (getHeader(request, "if-none-match")) |value| if (std.mem.indexOf(u8, value, &tag) != null)
            return request.respond("", .{ .status = .not_modified, .extra_headers = headers });
        return request.respond(embed.body, .{ .extra_headers = headers });
    }
    {
        // a page's snapshot for third-party UIs. a fetch keeps the accept header
        // when it follows a form's redirect, so form posts answer with json too.
        const wants_json = if (getHeader(request, "accept")) |accept| std.mem.indexOf(u8, accept, "application/json") != null else false;
        // a path that's neither a page nor an embed gets the not-found page
        const current_page = routeFromUrl(host, path) orelse .not_found;
        // resolve the haxy_session cookie's token to a user_id via the
        // store. user_id_buf lives on the stack for the rest of handleRequest,
        // which is plenty for renderPage to consume. local mode has no
        // accounts, so it is always logged out.
        var user_id_buf: [evt.event_id_size]u8 = undefined;
        var user_id: ?[]const u8 = null;
        // the session token that named the user, so a stale one can be revoked
        var token_buf: [SessionStore.token_hex_len]u8 = undefined;
        var session_token: ?[]const u8 = null;
        var form_arena = std.heap.ArenaAllocator.init(allocator);
        defer form_arena.deinit();
        var form_feedback: ?ui.Session.FormFeedback = null;
        var form_cookie_seen = false;
        var local_flash_seen = false;
        var sync_failure: ?[]const u8 = null;
        var sync_failure_allocated: ?[]u8 = null;
        defer if (sync_failure_allocated) |value| allocator.free(value);
        // backs the cookie a claimed auto-login sets
        var cookie_buf: [256]u8 = undefined;
        var session_cookie: ?[]const u8 = null;
        switch (host) {
            .server => |server| {
                user_id = blk: {
                    const token = getCookieValue(request, cookie_name) orelse break :blk null;
                    if (!server.session_store.lookup(token, &user_id_buf)) break :blk null;
                    session_token = token;
                    break :blk user_id_buf[0..evt.event_id_size];
                };
                // whoever seeded the store may have left a session to claim
                if (user_id == null and !wants_json) {
                    if (server.session_store.autoLogin(&token_buf) and server.session_store.lookup(&token_buf, &user_id_buf)) {
                        session_cookie = try std.fmt.bufPrint(&cookie_buf, session_cookie_fmt, .{token_buf});
                        session_token = &token_buf;
                        user_id = user_id_buf[0..evt.event_id_size];
                    }
                }
                if (getCookieValue(request, form_flash_cookie)) |token| {
                    form_cookie_seen = true;
                    form_feedback = server.session_store.takeFlash(form_arena.allocator(), token);
                }
            },
            .local => {
                if (getCookieValue(request, local_flash_cookie)) |raw| {
                    local_flash_seen = true;
                    if (std.mem.startsWith(u8, raw, local_required_title_prefix)) {
                        const tag = std.meta.stringToEnum(std.meta.Tag(ui.Session.FormFeedback), raw[local_required_title_prefix.len..]);
                        form_feedback = if (tag) |feedback_tag| switch (feedback_tag) {
                            .issue => .{ .issue = .{ .failure = .required_title } },
                            .patch => .{ .patch = .{ .failure = .required_title } },
                            .discussion => .{ .discussion = .{ .failure = .required_title } },
                            else => null,
                        } else null;
                    } else if (std.mem.startsWith(u8, raw, local_assignment_prefix)) {
                        const rest = raw[local_assignment_prefix.len..];
                        if (std.mem.indexOfScalar(u8, rest, ':')) |colon| {
                            if (std.meta.stringToEnum(ui.Session.FormFeedback.AssignmentFailure, rest[0..colon])) |failure| {
                                const text = std.Uri.percentDecodeInPlace(try form_arena.allocator().dupe(u8, rest[colon + 1 ..]));
                                form_feedback = .{ .assignment = .{ .failure = failure, .text = text } };
                            }
                        }
                    } else if (std.mem.startsWith(u8, raw, local_sync_failure_prefix)) {
                        const value = try allocator.dupe(u8, raw[local_sync_failure_prefix.len..]);
                        sync_failure_allocated = value;
                        sync_failure = std.Uri.percentDecodeInPlace(value);
                    }
                }
            },
        }

        const git_http_url: ?[]const u8, const git_ssh_url: ?[]const u8, const git_ssh_prefix: []const u8 = switch (host) {
            .server => |server| .{ server.web_url, server.ssh_url, server.git_ssh_prefix },
            .local => .{ null, null, "" },
        };
        var session_data: ui.Session.Data = .{
            .user_id = user_id,
            .form_feedback = form_feedback,
            .sync_failure = sync_failure,
            .current_page = current_page,
            .host_kind = std.meta.activeTag(host),
            .git_http_url = git_http_url,
            .git_ssh_url = git_ssh_url,
            .git_ssh_prefix = git_ssh_prefix,
        };
        // a page that can't be built shows the not-found page instead
        const body = renderPage(io, allocator, host, session_token, session_data, wants_json) catch |err| switch (err) {
            error.NotFound, error.ObjectNotFound => blk: {
                session_data.current_page = .not_found;
                break :blk try renderPage(io, allocator, host, session_token, session_data, wants_json);
            },
            error.LoginRequired => return respondOlderCommit(request),
            else => |e| return e,
        };
        defer allocator.free(body);

        const expired_form_cookie = if (form_cookie_seen)
            try allocator.print(form_flash_cookie ++ "=; Path={s}; Max-Age=0", .{path})
        else
            null;
        defer if (expired_form_cookie) |cookie| allocator.free(cookie);
        var header_buf: [6]std.http.Header = undefined;
        var headers: std.ArrayList(std.http.Header) = .initBuffer(&header_buf);
        headers.appendAssumeCapacity(.{ .name = "content-type", .value = if (wants_json) "application/json" else "text/html; charset=utf-8" });
        if (wants_json) {
            headers.appendAssumeCapacity(.{ .name = "cache-control", .value = "no-store" });
            // only a logged-out server snapshot may be read from other origins
            if (host == .server and user_id == null) headers.appendAssumeCapacity(.{ .name = "access-control-allow-origin", .value = "*" });
        }
        if (expired_form_cookie) |cookie| headers.appendAssumeCapacity(.{ .name = "set-cookie", .value = cookie });
        if (local_flash_seen) headers.appendAssumeCapacity(.{ .name = "set-cookie", .value = local_flash_cookie ++ "=; Path=/; Max-Age=0" });
        if (session_cookie) |cookie| headers.appendAssumeCapacity(.{ .name = "set-cookie", .value = cookie });
        try request.respond(body, .{
            .status = if (session_data.current_page == .not_found) .not_found else .ok,
            .extra_headers = headers.items,
        });
    }
}

fn handleLogin(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    base: []const u8,
    admin_repo_path: []const u8,
    session_store: SessionStore,
) !void {
    const body = try readFormBody(request, allocator);
    defer allocator.free(body);

    const username = (try parseFormField(allocator, body, "username")) orelse try allocator.dupe(u8, "");
    defer allocator.free(username);
    const password = (try parseFormField(allocator, body, "password")) orelse try allocator.dupe(u8, "");
    defer allocator.free(password);

    const Repo = rp.Repo(.xit, evt.admin_repo_opts);
    var repo = try Repo.open(io, allocator, .{ .path = admin_repo_path });
    defer repo.deinit(io, allocator);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const haxy_moment = try evt.currentMoment(evt.admin_repo_opts, &repo);
    const result = try evt.User.verifyCredentials(evt.AdminDB, evt.admin_repo_opts.hash, haxy_moment, &arena, username, password);

    // on success, return to the page whose user tab the login came from; on
    // failure, stay on that tab to surface the error.
    const success_location = try userTabPageRoot(&arena, base);
    const failure_location = base;

    switch (result) {
        .success => |user_id| {
            const token = try session_store.create(&user_id);
            var cookie_buf: [256]u8 = undefined;
            const cookie = try std.fmt.bufPrint(&cookie_buf, session_cookie_fmt, .{token});
            try request.respond("", .{
                .status = .see_other,
                .extra_headers = &.{
                    .{ .name = "location", .value = success_location },
                    .{ .name = "set-cookie", .value = cookie },
                },
            });
        },
        .unknown_user => try respondFormFailure(request, allocator, session_store, failure_location, .{ .login = .{ .failure = .unknown_user, .username = username } }),
        .wrong_password => try respondFormFailure(request, allocator, session_store, failure_location, .{ .login = .{ .failure = .wrong_password, .username = username } }),
    }
}

fn respondFormFailure(request: *std.http.Server.Request, allocator: std.mem.Allocator, session_store: SessionStore, location: []const u8, feedback: ui.Session.FormFeedback) !void {
    const token = try session_store.createFlash(allocator, feedback);
    const cookie = try allocator.print(form_flash_cookie ++ "={s}; Path={s}; HttpOnly; SameSite=Strict", .{ token, location });
    defer allocator.free(cookie);
    try request.respond("", .{
        .status = .see_other,
        .extra_headers = &.{
            .{ .name = "location", .value = location },
            .{ .name = "set-cookie", .value = cookie },
        },
    });
}

fn respondThreadFormFailure(request: *std.http.Server.Request, allocator: std.mem.Allocator, host: Host, location: []const u8, feedback: ui.Session.FormFeedback) !void {
    return switch (host) {
        .server => |server| respondFormFailure(request, allocator, server.session_store, location, feedback),
        .local => {
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const cookie = switch (feedback) {
                .assignment => |value| try arena.allocator().print(
                    local_flash_cookie ++ "=" ++ local_assignment_prefix ++ "{s}:{s}; Path=/; HttpOnly; SameSite=Strict",
                    .{ @tagName(value.failure), try ui.urlEncodeRef(arena.allocator(), value.text) },
                ),
                else => blk: {
                    const required_title = switch (feedback) {
                        .issue => |value| value.failure == .required_title,
                        .discussion => |value| value.failure == .required_title,
                        .patch => |value| value.failure == .required_title,
                        else => false,
                    };
                    if (!required_title) return error.InvalidFormFeedback;
                    break :blk try arena.allocator().print(local_flash_cookie ++ "=" ++ local_required_title_prefix ++ "{s}; Path=/; HttpOnly; SameSite=Strict", .{@tagName(std.meta.activeTag(feedback))});
                },
            };
            try request.respond("", .{
                .status = .see_other,
                .extra_headers = &.{
                    .{ .name = "location", .value = location },
                    .{ .name = "set-cookie", .value = cookie },
                },
            });
        },
    };
}

fn requiredTitleFeedback(kind: evt.EventKind, title: []const u8, labels: []const u8, description: []const u8, target_branch: []const u8, source_branch: ?[]const u8) ui.Session.FormFeedback {
    return switch (kind) {
        .issue => .{ .issue = .{ .failure = .required_title, .fields = .{
            .title = title,
            .labels = labels,
            .description = description,
        } } },
        .patch => patchFeedback(.required_title, title, labels, description, target_branch, source_branch),
        .discuss => .{ .discussion = .{ .failure = .required_title, .fields = .{
            .title = title,
            .labels = labels,
            .description = description,
        } } },
        else => unreachable,
    };
}

fn patchFeedback(failure: ui.Session.FormFeedback.PatchFailure, title: []const u8, labels: []const u8, description: []const u8, target_branch: []const u8, source_branch: ?[]const u8) ui.Session.FormFeedback {
    return .{ .patch = .{ .failure = failure, .fields = .{
        .title = title,
        .labels = labels,
        .description = description,
        .target_branch = target_branch,
        .source_branch = source_branch orelse "",
        .source_kind = if (source_branch != null) .branch else .fork,
    } } };
}

// the root of the page whose user tab route is `base`
fn userTabPageRoot(arena: *std.heap.ArenaAllocator, base: []const u8) ![]const u8 {
    const route = ui.RoutablePage.fromUrl(base) orelse return "/";
    return route.pageRoot().toUrl(arena);
}

fn handleLogout(request: *std.http.Server.Request, allocator: std.mem.Allocator, base: []const u8, session_store: SessionStore) !void {
    // revoke the session server-side so the cookie is dead for anyone holding
    // a copy, not just this browser.
    if (getCookieValue(request, cookie_name)) |token| session_store.remove(token);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    // return to the page whose user tab the logout came from
    const location = try userTabPageRoot(&arena, base);
    // close the connection instead of keeping it alive: we don't read the
    // request body, and respond()'s keep-alive path would otherwise try to
    // discard it — which asserts on a bodyless POST that carries no
    // content-length, and would block on one with no framing at all. a logout
    // is just a redirect, so the browser reconnects for the follow-up GET.
    try request.respond("", .{
        .status = .see_other,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "location", .value = location },
            .{ .name = "set-cookie", .value = cookie_name ++ "=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0" },
        },
    });
}

// the actor for a write to the repo `repo_base` names with at least `min_role`
// and in the `thread_kind` tab when there is one, or null once the refusal has
// been sent. local mode always writes.
fn authorizeWrite(
    io: std.Io,
    allocator: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    request: *std.http.Server.Request,
    host: Host,
    repo_base: []const u8,
    min_role: evt.Repo.Role,
    thread_kind: ?evt.EventKind,
) !?ui.Actor {
    const server = switch (host) {
        .server => |server| server,
        .local => |src| return .{ .author = try ui.localAuthor(src, io, allocator, arena), .role = .owner },
    };
    const authorization: ui.Authorization = blk: {
        const user_id = requestUserId(request, server.session_store) orelse break :blk .login_required;

        const identity = repoBaseIdentity(repo_base) orelse break :blk .repo_not_found;

        var admin_repo = try rp.Repo(.xit, evt.admin_repo_opts).open(io, allocator, .{ .path = server.admin_repo_path });
        defer admin_repo.deinit(io, allocator);
        const moment = try evt.currentMoment(evt.admin_repo_opts, &admin_repo);
        break :blk try ui.authorizeUser(io, moment, arena, server.users_path, user_id, identity, min_role, thread_kind);
    };
    switch (authorization) {
        .actor => |actor| return actor,
        .login_required => try respondLoginRequired(request),
        .repo_not_found => try respondRepoNotFound(request),
        .forbidden => try respondForbidden(request),
    }
    return null;
}

// whether the request may read the repo `repo_base` names. local mode always
// may. without a request, whether anyone may.
fn mayRead(
    io: std.Io,
    allocator: std.mem.Allocator,
    request: ?*std.http.Server.Request,
    host: Host,
    repo_base: []const u8,
) !bool {
    const server = switch (host) {
        .server => |server| server,
        .local => return true,
    };
    const identity = repoBaseIdentity(repo_base) orelse return false;

    var admin_repo = try rp.Repo(.xit, evt.admin_repo_opts).open(io, allocator, .{ .path = server.admin_repo_path });
    defer admin_repo.deinit(io, allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const moment = try evt.currentMoment(evt.admin_repo_opts, &admin_repo);
    const user_id = blk: {
        const id = requestUserId(request orelse break :blk null, server.session_store) orelse break :blk null;
        break :blk if (try ui.activeUser(moment, &arena, id) != null) id else null;
    };
    const owner_repo = evt.parseOwnerRepoPath(identity) orelse return false;
    const repo = (try evt.readRepoByOwnerAndName(io, allocator, &arena, moment, server.users_path, owner_repo.owner, owner_repo.name, user_id)) orelse return false;
    return repo.role != null;
}

// the logged-in user the request's session cookie names
fn requestUserId(request: *std.http.Server.Request, session_store: SessionStore) ?[evt.event_id_size]u8 {
    const token = getCookieValue(request, cookie_name) orelse return null;
    var user_id: [evt.event_id_size]u8 = undefined;
    return if (session_store.lookup(token, &user_id)) user_id else null;
}

// refuse a write from a request with no logged-in user. the body goes unread,
// so the connection closes.
fn respondLoginRequired(request: *std.http.Server.Request) !void {
    try request.respond("log in to make changes", .{
        .status = .forbidden,
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
    });
}

// a small static page, since crawlers get it constantly
fn respondOlderCommit(request: *std.http.Server.Request) !void {
    try request.respond(@embedFile("embed/login-required.html"), .{
        .status = .forbidden,
        .extra_headers = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }},
    });
}

// refuse a write the user's role in the repo doesn't allow
fn respondForbidden(request: *std.http.Server.Request) !void {
    try request.respond("you don't have permission to do that", .{
        .status = .forbidden,
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
    });
}

// a search box's form, for browsers without js. its text joins the url the
// form posts to, which names the list it searches or the files it finds in.
fn handleSearch(request: *std.http.Server.Request, allocator: std.mem.Allocator, base: []const u8, host: Host) !void {
    const body = try readFormBody(request, allocator);
    defer allocator.free(body);
    const text = try parseFormField(allocator, body, "search");
    defer if (text) |value| allocator.free(value);

    const route = routeFromUrl(host, base) orelse return request.respond("not found", .{ .status = .not_found });
    const searched = route.withSearch(text orelse "") orelse route.withFind(text orelse "") orelse return request.respond("not found", .{ .status = .not_found });
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    try request.respond("", .{
        .status = .see_other,
        .extra_headers = &.{.{ .name = "location", .value = try searched.toUrl(&arena) }},
    });
}

fn respondRepoNotFound(request: *std.http.Server.Request) !void {
    try request.respond("repo not found", .{
        .status = .not_found,
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
    });
}

// new actions share a suffix; the base identifies whether the form creates a
// thread or comment.
fn handleNew(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    base: []const u8,
    host: Host,
) !void {
    if (commentBaseParts(host, base) != null) return handleCommentNew(io, request, allocator, base, host);

    const issues_suffix = "/issues";
    if (std.mem.endsWith(u8, base, issues_suffix))
        return handleThreadNew(io, request, allocator, base[0 .. base.len - issues_suffix.len], host, .issue);
    const discussions_suffix = "/discussions";
    if (std.mem.endsWith(u8, base, discussions_suffix))
        return handleThreadNew(io, request, allocator, base[0 .. base.len - discussions_suffix.len], host, .discuss);
    const patches_suffix = "/patches";
    if (std.mem.endsWith(u8, base, patches_suffix))
        return handleThreadNew(io, request, allocator, base[0 .. base.len - patches_suffix.len], host, .patch);

    try request.respond("new event target not found", .{
        .status = .not_found,
        .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
    });
}

// create a repo for the logged-in user and redirect to it. a failure goes
// back to the new-repo page that posted the form.
fn handleRepoNew(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    form_location: []const u8,
    admin_repo_path: []const u8,
    users_path: []const u8,
    session_store: SessionStore,
) !void {
    const user_id = requestUserId(request, session_store) orelse return respondLoginRequired(request);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var admin_repo = try rp.Repo(.xit, evt.admin_repo_opts).open(io, allocator, .{ .path = admin_repo_path });
    defer admin_repo.deinit(io, allocator);
    const moment = try evt.currentMoment(evt.admin_repo_opts, &admin_repo);
    const user = (try ui.activeUser(moment, &arena, user_id)) orelse return respondLoginRequired(request);

    const body = try readFormBody(request, allocator);
    defer allocator.free(body);
    const name = (try parseFormField(allocator, body, "name")) orelse try allocator.dupe(u8, "");
    defer allocator.free(name);
    const description = (try parseFormField(allocator, body, "description")) orelse try allocator.dupe(u8, "");
    defer allocator.free(description);
    const hash_value = (try parseFormField(allocator, body, "hash")) orelse try allocator.dupe(u8, "");
    defer allocator.free(hash_value);
    const access_value = (try parseFormField(allocator, body, "access")) orelse try allocator.dupe(u8, "");
    defer allocator.free(access_value);
    const copy = (try parseFormField(allocator, body, "copy")) orelse try allocator.dupe(u8, "");
    defer allocator.free(copy);
    const bad_request: std.http.Server.Request.RespondOptions = .{ .status = .bad_request, .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }} };
    const hash_kind = std.meta.stringToEnum(hash.HashKind, hash_value) orelse return request.respond("invalid hash", bad_request);
    const access = std.meta.stringToEnum(evt.Repo.Access, access_value) orelse return request.respond("invalid access", bad_request);

    _ = evt.createRepo(io, allocator, users_path, &user_id, .{ .name = user.event.name, .email = user.event.email }, name, description, access, hash_kind, if (copy.len == 0) null else .{ .admin_moment = moment, .path = copy }) catch |err| {
        const failure = ui.Session.FormFeedback.RepoFailure.fromError(err) orelse return err;
        return respondFormFailure(request, allocator, session_store, form_location, .{ .repo = .{ .failure = failure, .fields = .{
            .name = name,
            .description = description,
            .hash = hash_kind,
            .access = access,
            .copy = copy,
        } } });
    };

    const location = try allocator.print("/{s}:{s}", .{ user.event.name, name });
    defer allocator.free(location);
    try request.respond("", .{
        .status = .see_other,
        .extra_headers = &.{.{ .name = "location", .value = location }},
    });
}

// change the repo the settings url `form_location` names as its owner, then
// redirect to its settings under its new name. a failure goes back to the
// settings page.
fn handleRepoSettings(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    form_location: []const u8,
    host: Host,
) !void {
    const server = switch (host) {
        .server => |server| server,
        .local => return respondRepoNotFound(request),
    };
    const route = routeFromUrl(host, form_location) orelse return respondRepoNotFound(request);
    if (route != .repo_settings) return respondRepoNotFound(request);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const repo_base = try arena.allocator().print("/{s}", .{route.repo_settings.slice()});
    const actor = (try authorizeWrite(io, allocator, &arena, request, host, repo_base, .owner, null)) orelse return;

    const body = try readFormBody(request, allocator);
    defer allocator.free(body);
    const name = (try parseFormField(allocator, body, "name")) orelse try allocator.dupe(u8, "");
    defer allocator.free(name);
    const description = (try parseFormField(allocator, body, "description")) orelse try allocator.dupe(u8, "");
    defer allocator.free(description);
    const access_value = (try parseFormField(allocator, body, "access")) orelse try allocator.dupe(u8, "");
    defer allocator.free(access_value);
    const access = std.meta.stringToEnum(evt.Repo.Access, access_value) orelse return request.respond("invalid access", .{ .status = .bad_request, .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }} });
    var roles: [3]?evt.Repo.Role = undefined;
    for (&roles, [_][]const u8{ "discuss_role", "issue_role", "patch_role" }) |*role, field| {
        const role_value = (try parseFormField(allocator, body, field)) orelse try allocator.dupe(u8, "");
        defer allocator.free(role_value);
        role.* = ui.Repo.Settings.labelRole(role_value) catch return request.respond("invalid role", .{ .status = .bad_request, .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }} });
    }
    const discuss_role, const issue_role, const patch_role = roles;

    const updated = ui.Repo.Settings.update(io, allocator, server.users_path, actor, route.repo_settings.slice(), name, description, access, discuss_role, issue_role, patch_role) catch |err| switch (err) {
        error.NotFound => return respondRepoNotFound(request),
        else => {
            const failure = ui.Session.FormFeedback.RepoFailure.fromError(err) orelse return err;
            return respondFormFailure(request, allocator, server.session_store, form_location, .{ .repo_settings = .{ .failure = failure, .fields = .{
                .name = name,
                .description = description,
                .access = access,
                .discuss_role = discuss_role,
                .issue_role = issue_role,
                .patch_role = patch_role,
            } } });
        },
    };

    try request.respond("", .{
        .status = .see_other,
        .extra_headers = &.{.{ .name = "location", .value = try updated.toUrl(&arena) }},
    });
}

// act on a user's role in the repo the members url `base` names, as one of its
// owners, then redirect back to the list. the add form names the user in its
// body and the row forms in the url.
fn handleMembers(io: std.Io, request: *std.http.Server.Request, allocator: std.mem.Allocator, base: []const u8, host: Host, action: ui.Repo.Members.Action) !void {
    const server = switch (host) {
        .server => |server| server,
        .local => return respondRepoNotFound(request),
    };
    const route = routeFromUrl(host, base) orelse return respondRepoNotFound(request);
    if (route != .repo_members) return respondRepoNotFound(request);
    const target = route.repo_members;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const identity = target.name.slice();
    const actor = (try authorizeWrite(io, allocator, &arena, request, host, try arena.allocator().print("/{s}", .{identity}), .owner, null)) orelse return;

    const name = switch (action) {
        .grant => blk: {
            const body = try readFormBody(request, allocator);
            defer allocator.free(body);
            break :blk (try parseFormField(arena.allocator(), body, "name")) orelse "";
        },
        .revoke, .promote, .demote => if (target.user.len != 0) target.user.slice() else return respondRepoNotFound(request),
    };

    const failure = blk: {
        var admin_repo = try rp.Repo(.xit, evt.admin_repo_opts).open(io, allocator, .{ .path = server.admin_repo_path });
        defer admin_repo.deinit(io, allocator);
        const moment = try evt.currentMoment(evt.admin_repo_opts, &admin_repo);
        break :blk ui.Repo.Members.perform(io, allocator, moment, server.users_path, actor, identity, action, name) catch |err| switch (err) {
            error.NotFound, error.EventNotFound => return respondRepoNotFound(request),
            else => return err,
        };
    };
    if (failure) |value| {
        const location = try (ui.RoutablePage.repoMembersRoute(identity, target.start) orelse return error.RouteTooLong).toUrl(&arena);
        return respondFormFailure(request, allocator, server.session_store, location, .{ .repo_members = .{ .failure = value, .name = name } });
    }
    const location = try (ui.Repo.Members.landingRoute(identity, target.start, actor, action, name) orelse return error.RouteTooLong).toUrl(&arena);
    try request.respond("", .{ .status = .see_other, .keep_alive = false, .extra_headers = &.{.{ .name = "location", .value = location }} });
}

// make a branch the default, or protect or unprotect it, in the repo the
// branches url `base` names, as one of its owners, then redirect back to the
// list. the default and add forms name the branch in their body and the row
// forms in the url.
fn handleBranches(io: std.Io, request: *std.http.Server.Request, allocator: std.mem.Allocator, base: []const u8, host: Host, action: ui.Repo.Branches.Action) !void {
    const server = switch (host) {
        .server => |server| server,
        .local => return respondRepoNotFound(request),
    };
    const route = routeFromUrl(host, base) orelse return respondRepoNotFound(request);
    if (route != .repo_branches) return respondRepoNotFound(request);
    const target = route.repo_branches;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const identity = target.name.slice();
    const actor = (try authorizeWrite(io, allocator, &arena, request, host, try arena.allocator().print("/{s}", .{identity}), .owner, null)) orelse return;

    const branch = switch (action) {
        .default, .protect => blk: {
            const body = try readFormBody(request, allocator);
            defer allocator.free(body);
            break :blk (try parseFormField(arena.allocator(), body, "name")) orelse "";
        },
        .unprotect => if (target.branch.len != 0) std.Uri.percentDecodeInPlace(try arena.allocator().dupe(u8, target.branch.slice())) else return respondRepoNotFound(request),
    };

    const failure = ui.Repo.Branches.perform(io, allocator, server.users_path, actor, identity, action, branch) catch |err| switch (err) {
        error.NotFound => return respondRepoNotFound(request),
        else => return err,
    };
    const location = try (ui.RoutablePage.repoBranchesRoute(identity) orelse return error.RouteTooLong).toUrl(&arena);
    if (failure) |value| return respondFormFailure(request, allocator, server.session_store, location, .{ .repo_branches = .{ .failure = value, .name = branch, .default = action == .default } });
    try request.respond("", .{ .status = .see_other, .keep_alive = false, .extra_headers = &.{.{ .name = "location", .value = location }} });
}

// create a user, log them in, and redirect to their page. a failure goes
// back to the new-user page that posted the form.
fn handleUserNew(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    form_location: []const u8,
    admin_repo_path: []const u8,
    users_path: []const u8,
    session_store: SessionStore,
    error_writer: *std.Io.Writer,
) !void {
    if (requestUserId(request, session_store) != null) {
        return request.respond("log out to create a user", .{
            .status = .forbidden,
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
        });
    }

    // copied before the body read, which invalidates the request's headers
    const client = try allocator.dupe(u8, serve_http.findHeader(request, "x-forwarded-for") orelse "-");
    defer allocator.free(client);
    const body = try readFormBody(request, allocator);
    defer allocator.free(body);
    const name = (try parseFormField(allocator, body, "name")) orelse try allocator.dupe(u8, "");
    defer allocator.free(name);
    const email = (try parseFormField(allocator, body, "email")) orelse try allocator.dupe(u8, "");
    defer allocator.free(email);
    const password = (try parseFormField(allocator, body, "password")) orelse try allocator.dupe(u8, "");
    defer allocator.free(password);
    const password_again = (try parseFormField(allocator, body, "password_again")) orelse try allocator.dupe(u8, "");
    defer allocator.free(password_again);

    const user_id = blk: {
        var admin_repo = try rp.Repo(.xit, evt.admin_repo_opts).open(io, allocator, .{ .path = admin_repo_path });
        defer admin_repo.deinit(io, allocator);
        break :blk evt.createUser(io, allocator, users_path, &admin_repo, name, email, password, password_again) catch |err| {
            serve_common.logError(io, error_writer, "web signup failed: ip={s} name=\"{f}\" error={s}\n", .{ client, std.zig.fmtString(name), @errorName(err) });
            const failure = ui.Session.FormFeedback.UserFailure.fromError(err) orelse return err;
            return respondFormFailure(request, allocator, session_store, form_location, .{ .user = .{ .failure = failure, .fields = .{ .name = name, .email = email } } });
        };
    };

    const token = try session_store.create(&user_id);
    var cookie_buf: [256]u8 = undefined;
    const cookie = try std.fmt.bufPrint(&cookie_buf, session_cookie_fmt, .{token});
    const location = try allocator.print("/{s}", .{name});
    defer allocator.free(location);
    try request.respond("", .{
        .status = .see_other,
        .extra_headers = &.{
            .{ .name = "location", .value = location },
            .{ .name = "set-cookie", .value = cookie },
        },
    });
}

// change the logged-in user's settings, then return to the settings tab that
// posted the form, which a failure also goes back to.
fn handleUserSettings(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    form_location: []const u8,
    admin_repo_path: []const u8,
    users_path: []const u8,
    session_store: SessionStore,
) !void {
    const user_id = requestUserId(request, session_store) orelse return respondLoginRequired(request);

    const body = try readFormBody(request, allocator);
    defer allocator.free(body);
    const email = (try parseFormField(allocator, body, "email")) orelse try allocator.dupe(u8, "");
    defer allocator.free(email);
    const current_password = (try parseFormField(allocator, body, "current_password")) orelse try allocator.dupe(u8, "");
    defer allocator.free(current_password);
    const new_password = (try parseFormField(allocator, body, "new_password")) orelse try allocator.dupe(u8, "");
    defer allocator.free(new_password);
    const new_password_again = (try parseFormField(allocator, body, "new_password_again")) orelse try allocator.dupe(u8, "");
    defer allocator.free(new_password_again);

    {
        var admin_repo = try rp.Repo(.xit, evt.admin_repo_opts).open(io, allocator, .{ .path = admin_repo_path });
        defer admin_repo.deinit(io, allocator);
        evt.updateUser(io, allocator, users_path, &admin_repo, &user_id, email, current_password, new_password, new_password_again) catch |err| switch (err) {
            error.NotFound => return respondLoginRequired(request),
            else => {
                const failure = ui.Session.FormFeedback.UserFailure.fromError(err) orelse return err;
                return respondFormFailure(request, allocator, session_store, form_location, .{ .user_settings = .{ .failure = failure, .fields = .{ .email = email } } });
            },
        };
    }

    try request.respond("", .{
        .status = .see_other,
        .extra_headers = &.{.{ .name = "location", .value = form_location }},
    });
}

// add one of the logged-in user's ssh keys, then return to the ssh keys tab
// that posted the form, which a failure also goes back to.
fn handleUserKeyAdd(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    form_location: []const u8,
    admin_repo_path: []const u8,
    users_path: []const u8,
    session_store: SessionStore,
) !void {
    const user_id = requestUserId(request, session_store) orelse return respondLoginRequired(request);

    const body = try readFormBody(request, allocator);
    defer allocator.free(body);
    const key = (try parseFormField(allocator, body, "key")) orelse try allocator.dupe(u8, "");
    defer allocator.free(key);

    {
        var admin_repo = try rp.Repo(.xit, evt.admin_repo_opts).open(io, allocator, .{ .path = admin_repo_path });
        defer admin_repo.deinit(io, allocator);
        evt.addUserKey(io, allocator, users_path, &admin_repo, &user_id, key) catch |err| switch (err) {
            error.NotFound => return respondLoginRequired(request),
            else => {
                const failure = ui.Session.FormFeedback.KeyFailure.fromError(err) orelse return err;
                return respondFormFailure(request, allocator, session_store, form_location, .{ .user_keys = .{ .failure = failure, .key = key } });
            },
        };
    }

    try request.respond("", .{
        .status = .see_other,
        .extra_headers = &.{.{ .name = "location", .value = form_location }},
    });
}

// remove the logged-in user's ssh key the confirmation url names, then return
// to the ssh keys tab
fn handleUserKeyRemove(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    base: []const u8,
    admin_repo_path: []const u8,
    users_path: []const u8,
    session_store: SessionStore,
) !void {
    const user_id = requestUserId(request, session_store) orelse return respondLoginRequired(request);
    const route = ui.RoutablePage.fromUrl(base) orelse return respondKeyNotFound(request);
    const tab = route.userTab();
    if (tab.view != .keys or tab.key.len != evt.User.fingerprint_len) return respondKeyNotFound(request);

    {
        var admin_repo = try rp.Repo(.xit, evt.admin_repo_opts).open(io, allocator, .{ .path = admin_repo_path });
        defer admin_repo.deinit(io, allocator);
        evt.removeUserKey(io, allocator, users_path, &admin_repo, &user_id, &tab.key.bytes) catch |err| switch (err) {
            error.NotFound => return respondLoginRequired(request),
            else => return err,
        };
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const location = try route.withUserTab(.{ .view = .keys }).toUrl(&arena);
    try request.respond("", .{
        .status = .see_other,
        .extra_headers = &.{.{ .name = "location", .value = location }},
    });
}

// delete the repo, fork or user the delete tab url `base` names, as its main
// owner. a failure goes back to the tab.
fn handleDelete(io: std.Io, request: *std.http.Server.Request, allocator: std.mem.Allocator, base: []const u8, server: @FieldType(Host, "server"), error_writer: *std.Io.Writer) !void {
    const user_id = requestUserId(request, server.session_store) orelse return respondLoginRequired(request);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var admin_repo = try rp.Repo(.xit, evt.admin_repo_opts).open(io, allocator, .{ .path = server.admin_repo_path });
    defer admin_repo.deinit(io, allocator);
    const user = (try ui.activeUser(try evt.currentMoment(evt.admin_repo_opts, &admin_repo), &arena, user_id)) orelse return respondLoginRequired(request);

    const route = ui.RoutablePage.fromUrl(base) orelse return respondDeleteNotFound(request);
    const target: ui.Delete.Target = switch (route) {
        .repo_delete => |*name| .{ .repo = name.slice() },
        .fork_delete => |*f| .{ .fork = .{ .identity = f.name.slice(), .id = f.id.bytes } },
        else => if (route.userTab().view == .delete) .{ .user = user.event.name } else return respondDeleteNotFound(request),
    };

    // copied before the body read, which invalidates the request's headers
    const token = if (getCookieValue(request, cookie_name)) |value| try arena.allocator().dupe(u8, value) else null;
    const client = try arena.allocator().dupe(u8, serve_http.findHeader(request, "x-forwarded-for") orelse "-");
    const body = try readFormBody(request, allocator);
    defer allocator.free(body);
    const confirm = (try parseFormField(arena.allocator(), body, "confirm")) orelse "";
    const password = (try parseFormField(arena.allocator(), body, "password")) orelse "";

    const failure = ui.Delete.perform(io, allocator, server.users_path, &admin_repo, user_id, target, confirm, password) catch |err| switch (err) {
        error.NotFound => return respondDeleteNotFound(request),
        else => return err,
    };
    if (failure) |value| return respondFormFailure(request, allocator, server.session_store, base, .{ .delete = .{ .failure = value, .target = std.meta.activeTag(target), .confirm = confirm } });
    serve_common.logError(io, error_writer, "web delete: ip={s} user={s} target={f}\n", .{ client, user.event.name, target });

    switch (target) {
        .repo, .fork => {
            const location = try arena.allocator().print("/{s}", .{user.event.name});
            try request.respond("", .{ .status = .see_other, .keep_alive = false, .extra_headers = &.{.{ .name = "location", .value = location }} });
        },
        // log the deleted user out, as a logout does
        .user => {
            if (token) |value| server.session_store.remove(value);
            try request.respond("", .{
                .status = .see_other,
                .keep_alive = false,
                .extra_headers = &.{
                    .{ .name = "location", .value = "/" },
                    .{ .name = "set-cookie", .value = cookie_name ++ "=; Path=/; HttpOnly; SameSite=Lax; Max-Age=0" },
                },
            });
        },
    }
}

fn respondDeleteNotFound(request: *std.http.Server.Request) !void {
    try request.respond("nothing to delete", .{
        .status = .not_found,
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
    });
}

fn respondKeyNotFound(request: *std.http.Server.Request) !void {
    try request.respond("ssh key not found", .{
        .status = .not_found,
        .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
    });
}

// create a thread in the repo the form's page names and redirect to it.
fn handleThreadNew(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    base: []const u8,
    host: Host,
    kind: evt.EventKind,
) !void {
    var author_arena = std.heap.ArenaAllocator.init(allocator);
    defer author_arena.deinit();
    const actor = (try authorizeWrite(io, allocator, &author_arena, request, host, base, .read, kind)) orelse return;
    const author = actor.author;
    const body = try readFormBody(request, allocator);
    defer allocator.free(body);

    const title = (try parseFormField(allocator, body, "title")) orelse try allocator.dupe(u8, "");
    defer allocator.free(title);
    const labels = (try parseFormField(allocator, body, "labels")) orelse try allocator.dupe(u8, "");
    defer allocator.free(labels);
    const description_crlf = (try parseFormField(allocator, body, "description")) orelse try allocator.dupe(u8, "");
    defer allocator.free(description_crlf);
    // form submission normalizes textarea line breaks to CRLF; store plain
    // newlines so the text renders the same on every host
    const description = try std.mem.replaceOwned(u8, allocator, description_crlf, "\r\n", "\n");
    defer allocator.free(description);
    const target_branch = (try parseFormField(allocator, body, "target_branch")) orelse try allocator.dupe(u8, "");
    defer allocator.free(target_branch);

    const source_branch = if (kind == .patch) try parseFormField(allocator, body, "source_branch") else null;
    defer if (source_branch) |branch| allocator.free(branch);

    const valid = switch (kind) {
        .issue => evt.Issue.fieldsValid(title, labels),
        .patch => evt.Patch.fieldsValid(title, labels),
        .discuss => evt.Discussion.fieldsValid(title, labels),
        else => unreachable,
    };
    if (!valid) {
        const form_location = try allocator.print("{s}/{s}/new", .{ base, threadListName(kind) });
        defer allocator.free(form_location);
        if (!evt.titleValid(title)) {
            return respondThreadFormFailure(request, allocator, host, form_location, requiredTitleFeedback(kind, title, labels, description, target_branch, source_branch));
        }
        try request.respond("", .{
            .status = .see_other,
            .extra_headers = &.{.{ .name = "location", .value = form_location }},
        });
        return;
    }

    var id_bytes: [evt.event_id_size]u8 = undefined;
    io.random(&id_bytes);
    const event_id_hex = std.fmt.bytesToHex(id_bytes, .lower);

    const not_found = "repo not found";
    const request_repo = (try requestRepoSource(io, allocator, host, base)) orelse {
        try request.respond(not_found, .{
            .status = .not_found,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
        });
        return;
    };
    defer request_repo.deinit(allocator);
    const source = request_repo.source;
    if (kind == .patch and source_branch == null) {
        const server = switch (host) {
            .server => |server| server,
            .local => return respondRemoveNotFound(request),
        };
        const user_id = actor.user_id orelse return respondLoginRequired(request);
        if (!evt.Patch.branchValid(target_branch) or !try request_repo.source.hasBranch(io, allocator, target_branch)) {
            const form_location = try allocator.print("{s}/patches/new", .{base});
            defer allocator.free(form_location);
            return respondThreadFormFailure(request, allocator, host, form_location, patchFeedback(.invalid_target_branch, title, labels, description, target_branch, null));
        }
        const repo_id = evt.parseEventId(std.Io.Dir.path.basename(request_repo.source.path)) catch return respondRemoveNotFound(request);
        const repo_user_id = actor.repo_user_id orelse unreachable;
        const identity = ui.RoutablePage.RepoIdentity.parse(repoBaseIdentity(base) orelse return respondRemoveNotFound(request)) orelse return respondRemoveNotFound(request);
        const fork_path = try fork.create(.{}, io, allocator, server.users_path, .{
            .id = event_id_hex,
            .user_id = user_id,
            .repo_id = repo_id,
            .repo_user_id = repo_user_id,
            .repo_name = identity.name,
            .title = title,
            .description = description,
            .labels = labels,
            .target_branch = target_branch,
            .author = author,
            .timestamp = @intCast(std.Io.Timestamp.now(io, .real).toSeconds()),
        });
        defer allocator.free(fork_path);
    } else {
        const event = evt.EventWithId{
            .id = event_id_hex,
            .timestamp = @intCast(std.Io.Timestamp.now(io, .real).toSeconds()),
            .author = author,
            .event = switch (kind) {
                .issue => .{ .issue = .{ .title = title, .description = description, .labels = labels } },
                .patch => .{ .patch = .{ .title = title, .description = description, .labels = labels, .target_branch = target_branch, .source_branch = source_branch } },
                .discuss => .{ .discuss = .{ .title = title, .description = description, .labels = labels } },
                else => unreachable,
            },
        };

        switch (source.repo_kind) {
            inline else => |repo_kind| {
                var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, source.localInitOpts());
                defer any_repo.deinit(io, allocator);
                switch (any_repo) {
                    inline else => |*repo| {
                        const result = if (kind == .patch)
                            pch.writeBranchPatch(host.event(), repo_kind, repo.self_repo_opts, io, allocator, repo, event_id_hex, event.event.patch orelse unreachable, null, author)
                        else
                            evt.consume(host.event(), .repo, repo_kind, repo.self_repo_opts, io, allocator, repo, evt.events_ref, &.{event});
                        result catch |err| {
                            if (kind != .patch) return err;
                            const failure = ui.Session.FormFeedback.PatchFailure.fromError(err) orelse return err;
                            const form_location = try allocator.print("{s}/patches/new", .{base});
                            defer allocator.free(form_location);
                            return respondThreadFormFailure(request, allocator, host, form_location, patchFeedback(failure, title, labels, description, target_branch, source_branch));
                        };
                    },
                }
            },
        }
    }

    const location = try allocator.print("{s}/{s}:{s}", .{ base, @tagName(kind), &event_id_hex });
    defer allocator.free(location);
    try request.respond("", .{
        .status = .see_other,
        .extra_headers = &.{.{ .name = "location", .value = location }},
    });
}

const CommentBaseParts = struct {
    repo_base: []const u8,
    thread_kind: evt.EventKind,
    thread_id: [evt.event_id_size]u8,
    comment_id: ?[evt.event_id_size]u8,
};

fn commentBaseParts(host: Host, base: []const u8) ?CommentBaseParts {
    const route = routeFromUrl(host, base) orelse return null;
    const identity, const thread_kind, const thread_hex, const comment_hex = switch (route) {
        .repo_issues => |*issue| .{ issue.name.slice(), evt.EventKind.issue, issue.selected.slice(), issue.comment.slice() },
        .repo_patches => |*patch| .{ patch.name.slice(), evt.EventKind.patch, patch.selected.slice(), patch.comment.slice() },
        .repo_discussions => |*discussion| .{ discussion.name.slice(), evt.EventKind.discuss, discussion.selected.slice(), discussion.comment.slice() },
        else => return null,
    };
    const thread_id = evt.parseEventId(thread_hex) catch return null;
    const comment_id = if (comment_hex.len == 0) null else evt.parseEventId(comment_hex) catch return null;
    const repo_base_len = if (identity.len == 0) 0 else "/".len + identity.len;
    return .{ .repo_base = base[0..repo_base_len], .thread_kind = thread_kind, .thread_id = thread_id, .comment_id = comment_id };
}

fn handlePatchPublish(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    base: []const u8,
    host: Host,
) !void {
    const parts = commentBaseParts(host, base) orelse return respondRemoveNotFound(request);
    if (parts.thread_kind != .patch or parts.comment_id != null) return respondRemoveNotFound(request);
    const server = switch (host) {
        .server => |server| server,
        .local => return respondRemoveNotFound(request),
    };
    var author_arena = std.heap.ArenaAllocator.init(allocator);
    defer author_arena.deinit();
    // only the draft's author may publish it, which publish checks
    const actor = (try authorizeWrite(io, allocator, &author_arena, request, host, parts.repo_base, .read, .patch)) orelse return;
    const user_id = actor.user_id orelse return respondLoginRequired(request);
    const author = actor.author;

    const request_repo = (try requestRepoSource(io, allocator, host, parts.repo_base)) orelse return respondRemoveNotFound(request);
    defer request_repo.deinit(allocator);
    const repo_id = evt.parseEventId(std.Io.Dir.path.basename(request_repo.source.path)) catch return respondRemoveNotFound(request);
    var target_repo = try rp.AnyRepo(.xit, .{}).open(io, allocator, request_repo.source.localInitOpts());
    defer target_repo.deinit(io, allocator);
    var admin_repo = try rp.Repo(.xit, evt.admin_repo_opts).open(io, allocator, .{ .path = server.admin_repo_path });
    defer admin_repo.deinit(io, allocator);
    const id = std.fmt.bytesToHex(parts.thread_id, .lower);
    switch (target_repo) {
        inline else => |*repo| try pch.publish(repo.self_repo_opts, io, allocator, host.event().server, &admin_repo, repo, .{
            .id = id,
            .user_id = user_id,
            .repo_id = repo_id,
            .author = author,
            .timestamp = @intCast(std.Io.Timestamp.now(io, .real).toSeconds()),
        }),
    }
    try request.respond("", .{
        .status = .see_other,
        .extra_headers = &.{.{ .name = "location", .value = base }},
    });
}

fn handlePatchMerge(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    base: []const u8,
    host: Host,
    revision: evt.Patch.MergeRevision,
) !void {
    const parts = commentBaseParts(host, base) orelse return respondRemoveNotFound(request);
    if (parts.thread_kind != .patch or parts.comment_id != null) return respondRemoveNotFound(request);
    const server = switch (host.event()) {
        .server => |server| server,
        .local => return respondRemoveNotFound(request),
    };
    var author_arena = std.heap.ArenaAllocator.init(allocator);
    defer author_arena.deinit();
    const author = ((try authorizeWrite(io, allocator, &author_arena, request, host, parts.repo_base, .write, .patch)) orelse return).author;

    const request_repo = (try requestRepoSource(io, allocator, host, parts.repo_base)) orelse return respondRemoveNotFound(request);
    defer request_repo.deinit(allocator);
    var target_repo = try rp.AnyRepo(.xit, .{}).open(io, allocator, request_repo.source.localInitOpts());
    defer target_repo.deinit(io, allocator);

    const id = std.fmt.bytesToHex(parts.thread_id, .lower);
    const merged = switch (target_repo) {
        inline else => |*repo| pch.mergeAndRemoveFork(repo.self_repo_opts, io, allocator, server, repo, .{
            .id = id,
            .revision = revision,
            .author = author,
            .timestamp = @intCast(std.Io.Timestamp.now(io, .real).toSeconds()),
        }),
    };
    merged catch |err| switch (err) {
        error.MergeConflict => return request.respond("merge conflict", .{
            .status = .conflict,
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
        }),
        error.MergeCheckUnavailable, error.PatchOutOfDate, error.PatchDataUnavailable => {},
        else => return err,
    };

    const location = try allocator.print("{s}/patch:{s}", .{ parts.repo_base, &id });
    defer allocator.free(location);
    try request.respond("", .{
        .status = .see_other,
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "location", .value = location }},
    });
}

// create a reply and redirect to its permalink.
fn handleCommentNew(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    base: []const u8,
    host: Host,
) !void {
    const not_found = "comment parent not found";
    const parts = commentBaseParts(host, base) orelse {
        try request.respond(not_found, .{
            .status = .not_found,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
        });
        return;
    };

    var author_arena = std.heap.ArenaAllocator.init(allocator);
    defer author_arena.deinit();
    const author = ((try authorizeWrite(io, allocator, &author_arena, request, host, parts.repo_base, .read, parts.thread_kind)) orelse return).author;

    const form_body = try readFormBody(request, allocator);
    defer allocator.free(form_body);
    const body_crlf = (try parseFormField(allocator, form_body, "body")) orelse try allocator.dupe(u8, "");
    defer allocator.free(body_crlf);
    const body = try std.mem.replaceOwned(u8, allocator, body_crlf, "\r\n", "\n");
    defer allocator.free(body);

    if (!evt.Comment.fieldsValid(body)) {
        const form_location = try allocator.print("{s}/new", .{base});
        defer allocator.free(form_location);
        try request.respond("", .{
            .status = .see_other,
            .extra_headers = &.{.{ .name = "location", .value = form_location }},
        });
        return;
    }

    const thread_id_hex = std.fmt.bytesToHex(parts.thread_id, .lower);
    const parent_id_hex = std.fmt.bytesToHex(parts.comment_id orelse parts.thread_id, .lower);

    const request_repo = (try requestRepoSource(io, allocator, host, parts.repo_base)) orelse {
        try request.respond(not_found, .{
            .status = .not_found,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
        });
        return;
    };
    defer request_repo.deinit(allocator);
    const source = request_repo.source;
    var event_id_hex: [evt.event_id_size * 2]u8 = undefined;
    switch (source.repo_kind) {
        inline else => |repo_kind| {
            var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, source.localInitOpts());
            defer any_repo.deinit(io, allocator);
            switch (any_repo) {
                inline else => |*repo| event_id_hex = evt.Comment.create(host.event(), repo_kind, repo.self_repo_opts, io, allocator, repo, parts.thread_kind, &thread_id_hex, &parent_id_hex, body, author) catch |err| switch (err) {
                    // the url's thread or parent comment isn't what it claims
                    error.NotFound => return request.respond(not_found, .{
                        .status = .not_found,
                        .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
                    }),
                    else => |e| return e,
                },
            }
        },
    }

    const location = try allocator.print("{s}/{s}:{s}/comment:{s}", .{ parts.repo_base, @tagName(parts.thread_kind), &thread_id_hex, &event_id_hex });
    defer allocator.free(location);
    try request.respond("", .{
        .status = .see_other,
        .extra_headers = &.{.{ .name = "location", .value = location }},
    });
}

const AttachmentRequest = struct {
    repo_base: []const u8,
    id: [evt.event_id_size]u8,
};

// an attachment url is its repo's base and the attachment's event id
fn attachmentRequest(path: []const u8) ?AttachmentRequest {
    const infix = "/attachment:";
    const at = std.mem.lastIndexOf(u8, path, infix) orelse return null;
    const tail = path[at + infix.len ..];
    const id = evt.parseEventId(tail) catch return null;
    return .{ .repo_base = path[0..at], .id = id };
}

// serve an attachment's bytes from the repo its url names
fn serveAttachment(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    attachment: AttachmentRequest,
    host: Host,
) !void {
    if (!try mayRead(io, allocator, request, host, attachment.repo_base)) return respondAttachmentNotFound(request);
    const request_repo = (try requestRepoSource(io, allocator, host, attachment.repo_base)) orelse return respondAttachmentNotFound(request);
    defer request_repo.deinit(allocator);
    const source = request_repo.source;
    switch (source.repo_kind) {
        inline else => |repo_kind| {
            var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, source.localInitOpts());
            defer any_repo.deinit(io, allocator);
            switch (any_repo) {
                inline else => |*repo| try sendAttachment(repo_kind, repo.self_repo_opts, io, request, allocator, repo, &attachment.id),
            }
        },
    }
}

fn sendAttachment(
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    repo: *rp.Repo(repo_kind, repo_opts),
    id: *const [evt.event_id_size]u8,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const DB = evt.EventDB(repo_opts.hash);
    var event_db_maybe: ?evt.LocalEventDB(repo_opts.hash) = if (repo_kind == .git) try evt.LocalEventDB(repo_opts.hash).openReadOnly(io, allocator, repo.core.repo_dir) else null;
    defer if (event_db_maybe) |*event_db| event_db.deinit(io, allocator);
    const haxy_moment = (if (event_db_maybe) |*event_db|
        evt.currentMomentFromDb(repo_opts.hash, event_db.db)
    else if (repo_kind == .git)
        return respondAttachmentNotFound(request)
    else
        evt.currentMoment(repo_opts, repo)) catch return respondAttachmentNotFound(request);

    const record = (try evt.Attachment.readById(DB, repo_opts.hash, haxy_moment, &arena, id)) orelse return respondAttachmentNotFound(request);
    if (record.removed) return respondAttachmentNotFound(request);
    if (record.blob_oid.len != hash.hexLen(repo_opts.hash)) return respondAttachmentNotFound(request);
    const blob_oid: *const [hash.hexLen(repo_opts.hash)]u8 = @ptrCast(record.blob_oid.ptr);

    var moment = repo.core.latestMoment() catch return respondAttachmentNotFound(request);
    const state = rp.Repo(repo_kind, repo_opts).State(.read_only){ .core = &repo.core, .extra = .{ .moment = &moment } };
    var object_reader = obj.ObjectReader(repo_kind, repo_opts).init(state, io, allocator, blob_oid) catch return respondAttachmentNotFound(request);
    defer object_reader.deinit();
    if (object_reader.header().kind != .blob) return respondAttachmentNotFound(request);
    try respondBlob(request, allocator, &object_reader, record.name, record.blob_oid, null, null);
}

// the bytes a range request asks for, its end inclusive, or null for the
// whole blob. only a single range with a start is honored.
fn requestRange(request: *std.http.Server.Request, etag: []const u8, total: u64) error{RangeNotSatisfiable}!?struct { start: u64, end: u64 } {
    const value = getHeader(request, "range") orelse return null;
    if (getHeader(request, "if-range")) |if_range| if (!std.mem.eql(u8, if_range, etag)) return null;
    const first_text, const last_text = std.mem.cut(u8, std.mem.cutPrefix(u8, value, "bytes=") orelse return null, "-") orelse return null;
    const start = std.fmt.parseInt(u64, first_text, 10) catch return null;
    const last = if (last_text.len == 0) std.math.maxInt(u64) else std.fmt.parseInt(u64, last_text, 10) catch return null;
    if (last < start) return null;
    // a resumed download of a complete file asks from its end
    if (start >= total) return error.RangeNotSatisfiable;
    return .{ .start = start, .end = @min(last, total - 1) };
}

fn respondRangeNotSatisfiable(request: *std.http.Server.Request, total: u64) !void {
    var content_range_buf: [72]u8 = undefined;
    try request.respond("", .{
        .status = .range_not_satisfiable,
        .extra_headers = &.{.{ .name = "content-range", .value = try std.fmt.bufPrint(&content_range_buf, "bytes */{d}", .{total}) }},
    });
}

// stream a blob named `name`: an image or markdown shows inline, anything else downloads
fn respondBlob(
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    object_reader: anytype,
    name: []const u8,
    blob_oid: []const u8,
    repo_commit: ?[]const u8,
    // a hub file that downloads over xet names its id and where to get a token
    xet: ?struct { hash: []const u8, refresh_route: []const u8 },
) !void {
    const total_size = object_reader.header().size;
    var etag_buf: [66]u8 = undefined;
    const etag = try std.fmt.bufPrint(&etag_buf, "\"{s}\"", .{blob_oid});

    if (getHeader(request, "if-none-match")) |value| if (std.mem.indexOf(u8, value, etag) != null) {
        return request.respond("", .{
            .status = .not_modified,
            .extra_headers = &.{
                .{ .name = "etag", .value = etag },
                .{ .name = "accept-ranges", .value = "bytes" },
            },
        });
    };

    const range = requestRange(request, etag, total_size) catch return respondRangeNotSatisfiable(request, total_size);

    const content_type = inlineContentType(name);
    const encoded_name = try ui.urlEncodeRef(allocator, name);
    defer allocator.free(encoded_name);
    const disposition = try allocator.print("{s}; filename*=UTF-8''{s}", .{ if (content_type == null) "attachment" else "inline", encoded_name });
    defer allocator.free(disposition);

    var content_range_buf: [72]u8 = undefined;
    const headers = [_]std.http.Header{
        .{ .name = "x-xet-hash", .value = if (xet) |x| x.hash else "" },
        .{ .name = "x-xet-refresh-route", .value = if (xet) |x| x.refresh_route else "" },
        // hub clients pin a download to the commit it came from
        .{ .name = "x-repo-commit", .value = repo_commit orelse "" },
        .{ .name = "content-type", .value = content_type orelse "application/octet-stream" },
        .{ .name = "content-disposition", .value = disposition },
        // served bytes are never sniffed into a type that could run as
        // script on this origin
        .{ .name = "x-content-type-options", .value = "nosniff" },
        .{ .name = "accept-ranges", .value = "bytes" },
        .{ .name = "etag", .value = etag },
        .{
            .name = "content-range",
            .value = if (range) |r| try std.fmt.bufPrint(&content_range_buf, "bytes {d}-{d}/{d}", .{ r.start, r.end, total_size }) else "",
        },
    };
    const body_len = if (range) |r| r.end - r.start + 1 else total_size;
    const first_header: usize = if (xet != null) 0 else if (repo_commit != null) 2 else 3;

    var send_buf: [64 * 1024]u8 = undefined;
    var body = try request.respondStreaming(&send_buf, .{
        .content_length = body_len,
        .respond_options = .{
            .status = if (range == null) .ok else .partial_content,
            .extra_headers = headers[first_header..if (range == null) headers.len - 1 else headers.len],
        },
    });
    if (body.isEliding()) {
        try body.flush();
        return;
    }

    if (range) |r| try object_reader.seekTo(r.start);
    try object_reader.interface.streamExact64(&body.writer, body_len);
    try body.end();
}

// the images and plain text a browser renders safely inline. anything else
// downloads as opaque bytes, so a served page can't run on this origin.
fn inlineContentType(name: []const u8) ?[]const u8 {
    const types = [_]struct { ext: []const u8, value: []const u8 }{
        .{ .ext = ".png", .value = "image/png" },
        .{ .ext = ".jpg", .value = "image/jpeg" },
        .{ .ext = ".jpeg", .value = "image/jpeg" },
        .{ .ext = ".gif", .value = "image/gif" },
        .{ .ext = ".webp", .value = "image/webp" },
        .{ .ext = ".md", .value = "text/plain; charset=utf-8" },
        .{ .ext = ".markdown", .value = "text/plain; charset=utf-8" },
    };
    for (types) |entry| {
        if (name.len > entry.ext.len and std.ascii.eqlIgnoreCase(name[name.len - entry.ext.len ..], entry.ext)) return entry.value;
    }
    return null;
}

// serve a file's bytes from the tree its url names
fn serveRaw(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    raw: ui.RoutablePage.RawFile,
    host: Host,
) !void {
    if (!try mayRead(io, allocator, request, host, raw.base)) return respondFileNotFound(request);
    const request_repo = (try requestRepoSource(io, allocator, host, raw.base)) orelse return respondFileNotFound(request);
    defer request_repo.deinit(allocator);
    const source = request_repo.source;
    switch (source.repo_kind) {
        inline else => |repo_kind| {
            var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, source.localInitOpts());
            defer any_repo.deinit(io, allocator);
            switch (any_repo) {
                inline else => |*repo| {
                    // the same rule as the pages
                    if (host == .server and raw.ref_or_oid == .object and requestUserId(request, host.server.session_store) == null) {
                        if (!try ui.Repo.Commits.isRecent(repo_kind, repo.self_repo_opts, repo, io, allocator, raw.value)) return respondOlderCommit(request);
                    }
                    try sendRaw(repo_kind, repo.self_repo_opts, io, request, allocator, repo, raw);
                },
            }
        },
    }
}

fn sendRaw(
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    repo: *rp.Repo(repo_kind, repo_opts),
    raw: ui.RoutablePage.RawFile,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    // resolved as the files view does, so a patch revision's tree oid works too
    const resolved = (try ui.ResolvedRefOrOid(repo_kind, repo_opts).init(repo, io, arena.allocator(), raw.ref_or_oid, raw.value)) orelse return respondFileNotFound(request);

    var moment = repo.core.latestMoment() catch return respondFileNotFound(request);
    const state = rp.Repo(repo_kind, repo_opts).State(.read_only){ .core = &repo.core, .extra = .{ .moment = &moment } };
    const name, const blob_oid = blob: {
        var tree_dir = tr.TreeDir(repo_kind, repo_opts).init(state, io, allocator, &resolved.oid, raw.path.slice()) catch return respondFileNotFound(request);
        defer tree_dir.deinit();
        // a directory has no file name
        const file_name = tree_dir.file_name orelse return respondFileNotFound(request);
        const entry = tree_dir.entries.get(file_name) orelse unreachable;
        break :blob .{ file_name, std.fmt.bytesToHex(entry.oid, .lower) };
    };

    var object_reader = obj.ObjectReader(repo_kind, repo_opts).init(state, io, allocator, &blob_oid) catch return respondFileNotFound(request);
    defer object_reader.deinit();
    // a submodule's commit isn't a blob
    if (object_reader.header().kind != .blob) return respondFileNotFound(request);
    try respondBlob(request, allocator, &object_reader, name, &blob_oid, null, null);
}

fn respondFileNotFound(request: *std.http.Server.Request) !void {
    try request.respond("file not found", .{
        .status = .not_found,
        .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
    });
}

// a torrent url: the repo's metainfo, or a file at the commit its web seed names
const TorrentRequest = struct {
    // "/<owner>:<name>"
    base: []const u8,
    // url-encoded, after the commit and the torrent's name. null for the metainfo.
    file: ?struct { commit: []const u8, path: []const u8 } = null,
};

// a fork's identity is no repo base, so it never matches
fn torrentRequest(path: []const u8) ?TorrentRequest {
    if (path.len < 2 or path[0] != '/') return null;
    var segments = std.mem.splitScalar(u8, path[1..], '/');
    const base = path[0 .. 1 + (segments.next() orelse return null).len];
    _ = repoBaseIdentity(base) orelse return null;
    if (!std.mem.eql(u8, segments.next() orelse return null, "torrent")) return null;
    const commit = segments.next() orelse return .{ .base = base };
    // clients put the torrent's name before a file's path
    _ = segments.next() orelse return null;
    return .{ .base = base, .file = .{ .commit = commit, .path = segments.rest() } };
}

// count a download of a repo towards its owner's popularity
fn countFetch(io: std.Io, allocator: std.mem.Allocator, users_path: []const u8, repo_path: []const u8, client_address: ?std.Io.net.IpAddress) void {
    const location = evt.parseRepoPath(users_path, repo_path) orelse return;
    popularity.count(io, allocator, users_path, location, client_address orelse return);
}

// a branch or tag of a repo the requester may read
fn serveTar(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    tar: ui.RoutablePage.TarDownload,
    host: Host,
    peer: std.Io.net.IpAddress,
) !void {
    if (!try mayRead(io, allocator, request, host, tar.base)) return respondRepoNotFound(request);
    const request_repo = (try requestRepoSource(io, allocator, host, tar.base)) orelse return respondRepoNotFound(request);
    defer request_repo.deinit(allocator);
    const identity = ui.RoutablePage.RepoIdentity.parse(tar.base[1..]) orelse return respondRepoNotFound(request);
    // a server's repos are all xit repos
    var any_repo = try rp.AnyRepo(.xit, .{}).open(io, allocator, request_repo.source.localInitOpts());
    defer any_repo.deinit(io, allocator);
    // the headers can't be read once the response is sent
    const client_address = serve_http.clientAddress(peer, getHeader(request, "x-forwarded-for"));
    switch (any_repo) {
        inline else => |*repo| if (try sendTar(repo.self_repo_opts, io, request, allocator, repo, tar, identity.name)) {
            countFetch(io, allocator, host.server.users_path, request_repo.source.path, client_address);
        },
    }
}

// compressing a tree takes a core, so few archives are built at once
var archives_building: std.Io.Semaphore = .{ .permits = 2 };

// respond with the tar.gz of a branch or tag, reporting whether it was sent
fn sendTar(
    comptime repo_opts: rp.RepoOpts(.xit),
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    repo: *rp.Repo(.xit, repo_opts),
    tar: ui.RoutablePage.TarDownload,
    name: []const u8,
) !bool {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const resolved = (try ui.ResolvedRefOrOid(.xit, repo_opts).init(repo, io, aa, tar.ref_or_oid, tar.value)) orelse {
        try respondFileNotFound(request);
        return false;
    };
    // the repo page shows no button for a commit that isn't archived
    if (!try archive.available(repo_opts, repo, io, allocator, &resolved.oid)) {
        try respondFileNotFound(request);
        return false;
    }
    // a repo with a ref has a moment
    var moment = try repo.core.latestMoment();
    const state = rp.Repo(.xit, repo_opts).State(.read_only){ .core = &repo.core, .extra = .{ .moment = &moment } };
    const tree_oid, const mtime = blk: {
        var commit = try obj.Object(.xit, repo_opts).initCommit(state, io, allocator, &resolved.oid);
        defer commit.deinit();
        break :blk .{ commit.content.commit.tree, commit.content.commit.metadata.timestamp };
    };

    // a slash in the ref name would nest the directory
    const ref_name = std.Uri.percentDecodeInPlace(try aa.dupe(u8, tar.value));
    std.mem.replaceScalar(u8, ref_name, '/', '-');
    const root = try aa.print("{s}-{s}", .{ name, ref_name });
    const disposition = try aa.print("attachment; filename*=UTF-8''{s}.tar.gz", .{try ui.urlEncodeRef(aa, root)});

    archives_building.waitTimeout(io, .{ .duration = .{ .raw = .zero, .clock = .awake } }) catch |err| switch (err) {
        error.Timeout => {
            try respondBusy(request);
            return false;
        },
        error.Canceled => |e| return e,
    };
    defer archives_building.post(io);

    var send_buf: [64 * 1024]u8 = undefined;
    var body = try request.respondStreaming(&send_buf, .{ .respond_options = .{ .extra_headers = &.{
        .{ .name = "content-type", .value = "application/gzip" },
        .{ .name = "content-disposition", .value = disposition },
    } } });
    if (body.isEliding()) {
        try body.flush();
        return false;
    }
    try archive.writeTarGz(repo_opts, state, io, allocator, &body.writer, &tree_oid, root, mtime);
    try body.end();
    return true;
}

// only public repos are served, whoever asks, as hub requests are
fn serveTorrent(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    torrent_request: TorrentRequest,
    host: Host,
    peer: std.Io.net.IpAddress,
) !void {
    if (!try mayRead(io, allocator, null, host, torrent_request.base)) return respondRepoNotFound(request);
    const request_repo = (try requestRepoSource(io, allocator, host, torrent_request.base)) orelse return respondRepoNotFound(request);
    defer request_repo.deinit(allocator);
    const identity = ui.RoutablePage.RepoIdentity.parse(torrent_request.base[1..]) orelse return respondRepoNotFound(request);
    // a server's repos are all xit repos
    var any_repo = try rp.AnyRepo(.xit, .{}).open(io, allocator, request_repo.source.localInitOpts());
    defer any_repo.deinit(io, allocator);
    // the headers can't be read once the response is sent
    const client_address = serve_http.clientAddress(peer, getHeader(request, "x-forwarded-for"));
    switch (any_repo) {
        inline else => |*repo| if (torrent_request.file) |file| {
            try sendSeedFile(repo.self_repo_opts, io, request, allocator, repo, file.commit, file.path);
        } else if (try sendMetainfo(repo.self_repo_opts, io, request, allocator, repo, identity, host.server.web_url)) {
            countFetch(io, allocator, host.server.users_path, request_repo.source.path, client_address);
        },
    }
}

// respond with the repo's torrent, reporting whether it has one
fn sendMetainfo(
    comptime repo_opts: rp.RepoOpts(.xit),
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    repo: *rp.Repo(.xit, repo_opts),
    identity: ui.RoutablePage.RepoIdentity,
    web_url: []const u8,
) !bool {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const written = blk: {
        // an empty repo has no moment, and so no torrent
        var moment = repo.core.latestMoment() catch break :blk null;
        const state = rp.Repo(.xit, repo_opts).State(.read_only){ .core = &repo.core, .extra = .{ .moment = &moment } };
        var out: std.Io.Writer.Allocating = .init(aa);
        const repo_url = try aa.print("{s}/{s}", .{ web_url, identity.identity });
        if (!try torrent.writeMetainfo(repo_opts, state, io, allocator, &out.writer, identity.name, repo_url)) break :blk null;
        break :blk out.written();
    } orelse {
        try request.respond("this repo has no torrent", .{
            .status = .not_found,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
        });
        return false;
    };
    // inline, so a browser may offer to open it in a torrent client
    const disposition = try aa.print("inline; filename*=UTF-8''{s}.torrent", .{try ui.urlEncodeRef(aa, identity.name)});
    try request.respond(written, .{ .extra_headers = &.{
        .{ .name = "content-type", .value = "application/x-bittorrent" },
        .{ .name = "content-disposition", .value = disposition },
    } });
    return true;
}

// a file at the commit a torrent's web seed names
fn sendSeedFile(
    comptime repo_opts: rp.RepoOpts(.xit),
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    repo: *rp.Repo(.xit, repo_opts),
    commit: []const u8,
    encoded_path: []const u8,
) !void {
    const hex_len = comptime hash.hexLen(repo_opts.hash);
    if (commit.len != hex_len) return respondFileNotFound(request);
    var moment = repo.core.latestMoment() catch return respondFileNotFound(request);
    const state = rp.Repo(.xit, repo_opts).State(.read_only){ .core = &repo.core, .extra = .{ .moment = &moment } };

    const decoded = try allocator.dupe(u8, encoded_path);
    defer allocator.free(decoded);
    const path = std.mem.trim(u8, std.Uri.percentDecodeInPlace(decoded), "/");
    const file_name, const blob_oid = blob: {
        var tree_dir = tr.TreeDir(.xit, repo_opts).init(state, io, allocator, commit[0..hex_len], path) catch return respondPadFile(request, path);
        defer tree_dir.deinit();
        const file_name = tree_dir.file_name orelse return respondPadFile(request, path);
        break :blob .{ file_name, std.fmt.bytesToHex((tree_dir.entries.get(file_name) orelse unreachable).oid, .lower) };
    };
    var object_reader = obj.ObjectReader(.xit, repo_opts).init(state, io, allocator, &blob_oid) catch return respondFileNotFound(request);
    defer object_reader.deinit();
    // a submodule's commit isn't a blob
    if (object_reader.header().kind != .blob) return respondFileNotFound(request);
    try respondBlob(request, allocator, &object_reader, file_name, &blob_oid, null, null);
}

// the zeros of a torrent's pad file, which some clients ask the web seed for.
// any other path is not found.
fn respondPadFile(request: *std.http.Server.Request, path: []const u8) !void {
    const total = std.fmt.parseInt(u64, std.mem.cutPrefix(u8, path, ".pad/") orelse return respondFileNotFound(request), 10) catch return respondFileNotFound(request);
    if (total == 0 or total >= torrent.piece_len) return respondFileNotFound(request);
    const range = requestRange(request, "", total) catch return respondRangeNotSatisfiable(request, total);

    var content_range_buf: [72]u8 = undefined;
    const headers = [_]std.http.Header{
        .{ .name = "content-type", .value = "application/octet-stream" },
        .{ .name = "accept-ranges", .value = "bytes" },
        .{
            .name = "content-range",
            .value = if (range) |r| try std.fmt.bufPrint(&content_range_buf, "bytes {d}-{d}/{d}", .{ r.start, r.end, total }) else "",
        },
    };
    const body_len = if (range) |r| r.end - r.start + 1 else total;

    var send_buf: [64 * 1024]u8 = undefined;
    var body = try request.respondStreaming(&send_buf, .{
        .content_length = body_len,
        .respond_options = .{
            .status = if (range == null) .ok else .partial_content,
            .extra_headers = headers[0..if (range == null) headers.len - 1 else headers.len],
        },
    });
    if (body.isEliding()) {
        try body.flush();
        return;
    }
    try body.writer.splatByteAll(0, @intCast(body_len));
    try body.end();
}

// what a hugging face hub client asks for: a repo's info, a dir's listing, a
// file's bytes, or a large file's parts over xet
const HubRequest = struct {
    kind: enum { info, tree, resolve, xet_token, xet },
    owner: []const u8,
    name: []const u8,
    // url-encoded. hub clients ask for "main" when given none.
    rev: []const u8 = "main",
    // url-encoded
    path: []const u8 = "",
    recursive: bool = false,
};

// only the hub's default type of repo, a model, is served. its api urls name
// the type and its file urls leave it out.
fn hubRequest(uri: std.Uri) ?HubRequest {
    const path = uri.path.percent_encoded;
    if (path.len < 2 or path[0] != '/') return null;
    var segments = std.mem.splitScalar(u8, path[1..], '/');
    const api = std.mem.eql(u8, segments.peek() orelse return null, "api");
    if (api) {
        _ = segments.next();
        if (!std.mem.eql(u8, segments.next() orelse return null, "models")) return null;
    }
    const owner = segments.next() orelse return null;
    const name = segments.next() orelse return null;
    evt.User.validateName(owner) catch return null;
    evt.Repo.validateName(name) catch return null;

    const action = segments.next() orelse return if (api) .{ .kind = .info, .owner = owner, .name = name } else null;
    // the repo's url and "/xet" is the cas url a xet client is given
    if (!api and std.mem.eql(u8, action, "xet")) return .{ .kind = .xet, .owner = owner, .name = name, .path = segments.rest() };
    const kind: @FieldType(HubRequest, "kind") = if (!api and std.mem.eql(u8, action, "resolve"))
        .resolve
    else if (api and std.mem.eql(u8, action, "tree"))
        .tree
    else if (api and std.mem.eql(u8, action, "revision"))
        .info
    else if (api and std.mem.eql(u8, action, "xet-read-token"))
        .xet_token
    else
        return null;
    const rev = segments.next() orelse return null;
    if (kind == .info and segments.peek() != null) return null;

    var params = std.mem.splitScalar(u8, if (uri.query) |query| query.percent_encoded else "", '&');
    const recursive = while (params.next()) |param| {
        if (std.ascii.eqlIgnoreCase(param, "recursive=true")) break true;
    } else false;
    return .{ .kind = kind, .owner = owner, .name = name, .rev = rev, .path = segments.rest(), .recursive = recursive };
}

// only public repos are served, whoever asks. a private one answers as a
// missing one, so its name stays hidden.
fn serveHub(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    hub: HubRequest,
    host: Host,
    peer: std.Io.net.IpAddress,
) !void {
    const base = try allocator.print("/{s}:{s}", .{ hub.owner, hub.name });
    defer allocator.free(base);
    if (!try mayRead(io, allocator, null, host, base)) return respondHubNotFound(request, "RepoNotFound");
    const request_repo = (try requestRepoSource(io, allocator, host, base)) orelse return respondHubNotFound(request, "RepoNotFound");
    defer request_repo.deinit(allocator);
    // a client downloading the whole repo lists every file first, which counts as a fetch
    if (hub.kind == .tree and hub.recursive and hub.path.len == 0)
        countFetch(io, allocator, host.server.users_path, request_repo.source.path, serve_http.clientAddress(peer, getHeader(request, "x-forwarded-for")));
    // a server's repos are all xit repos
    var any_repo = try rp.AnyRepo(.xit, .{}).open(io, allocator, request_repo.source.localInitOpts());
    defer any_repo.deinit(io, allocator);
    switch (any_repo) {
        inline else => |*repo| try sendHub(repo.self_repo_opts, io, request, allocator, repo, hub, host.server.web_url),
    }
}

fn sendHub(
    comptime repo_opts: rp.RepoOpts(.xit),
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    repo: *rp.Repo(.xit, repo_opts),
    hub: HubRequest,
    web_url: []const u8,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    // an empty repo has no moment, and so nothing a request could name
    var moment = repo.core.latestMoment() catch return respondHubNotFound(request, "RevisionNotFound");
    const state = rp.Repo(.xit, repo_opts).State(.read_only){ .core = &repo.core, .extra = .{ .moment = &moment } };

    if (hub.kind == .xet) return sendXet(repo_opts, state, io, request, aa, hub, web_url);
    // repos are public, so the token is never checked and need not expire
    if (hub.kind == .xet_token) return request.respond("", .{ .extra_headers = &.{
        .{ .name = "x-xet-cas-url", .value = try aa.print("{s}/{s}/{s}/xet", .{ web_url, hub.owner, hub.name }) },
        .{ .name = "x-xet-access-token", .value = "public" },
        .{ .name = "x-xet-token-expiration", .value = "4102444800" },
    } });

    const Resolved = ui.ResolvedRefOrOid(.xit, repo_opts);
    const resolved = blk: {
        if (try Resolved.init(repo, io, aa, .branch, hub.rev)) |branch| break :blk branch;
        // a repo without a main branch answers with the one its HEAD names
        if (std.mem.eql(u8, hub.rev, "main")) break :blk try Resolved.init(repo, io, aa, null, "");
        break :blk (try Resolved.init(repo, io, aa, .tag, hub.rev)) orelse try Resolved.init(repo, io, aa, .object, hub.rev);
    } orelse return respondHubNotFound(request, "RevisionNotFound");

    // the hub wants the commit an annotated tag points at
    var commit_oid = resolved.oid;
    while (true) {
        var object = obj.Object(.xit, repo_opts).init(state, io, allocator, &commit_oid) catch return respondHubNotFound(request, "RevisionNotFound");
        defer object.deinit();
        switch (object.content) {
            .commit => break,
            .tag => |tag| commit_oid = tag.target,
            else => return respondHubNotFound(request, "RevisionNotFound"),
        }
    }

    if (hub.kind == .info) {
        const body = try aa.print("{{\"id\":\"{s}/{s}\",\"sha\":\"{s}\",\"private\":false}}", .{ hub.owner, hub.name, commit_oid });
        return request.respond(body, .{ .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
    }

    // a dir may be named with a slash after it, which its entries' paths must not repeat
    const path = std.mem.trim(u8, std.Uri.percentDecodeInPlace(try aa.dupe(u8, hub.path)), "/");
    var tree_dir = tr.TreeDir(.xit, repo_opts).init(state, io, allocator, &commit_oid, path) catch return respondHubNotFound(request, "EntryNotFound");
    defer tree_dir.deinit();

    if (hub.kind == .tree) {
        if (tree_dir.file_name != null) return respondHubNotFound(request, "EntryNotFound");
        var send_buf: [64 * 1024]u8 = undefined;
        var body = try request.respondStreaming(&send_buf, .{
            .respond_options = .{ .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} },
        });
        var json: std.json.Stringify = .{ .writer = &body.writer };
        try json.beginArray();
        try writeHubEntries(repo_opts, state, io, allocator, &json, tree_dir.entries, path, hub.recursive);
        try json.endArray();
        return body.end();
    }

    const file_name = tree_dir.file_name orelse return respondHubNotFound(request, "EntryNotFound");
    const blob_oid = std.fmt.bytesToHex((tree_dir.entries.get(file_name) orelse unreachable).oid, .lower);
    var object_reader = obj.ObjectReader(.xit, repo_opts).init(state, io, allocator, &blob_oid) catch return respondHubNotFound(request, "EntryNotFound");
    defer object_reader.deinit();
    // a submodule's commit isn't a blob
    if (object_reader.header().kind != .blob) return respondHubNotFound(request, "EntryNotFound");
    const file_id = blob_oid ++ @as([64 - blob_oid.len]u8, @splat('0'));
    const refresh_route = try aa.print("{s}/api/models/{s}/{s}/xet-read-token/{s}", .{ web_url, hub.owner, hub.name, commit_oid });
    // the files tab shows the hf command for the same files
    try respondBlob(request, allocator, &object_reader, file_name, &blob_oid, &commit_oid, if (object_reader.header().size > torrent.large_file_size)
        .{ .hash = &file_id, .refresh_route = refresh_route }
    else
        null);
}

// xet clients download a file as terms, each one fetched in a ranged request
// from a "xorb" that holds the term's chunks. a blob is cut into chunks as it
// is read: 128 KiB each, the largest the client takes, and 64 to a term. the
// client reports progress a term at a time, so an 8 MiB term keeps a slow
// download from looking stuck. the client checks no hash, so a file id is
// the blob's oid padded to 64 chars.
const xet_chunk_size = 128 * 1024;
const xet_term_chunks = 64;
const xet_term_size = xet_term_chunks * xet_chunk_size;
// a chunk is sent uncompressed after an 8-byte header
const xet_chunk_stride = 8 + xet_chunk_size;

fn sendXet(
    comptime repo_opts: rp.RepoOpts(.xit),
    state: rp.Repo(.xit, repo_opts).State(.read_only),
    io: std.Io,
    request: *std.http.Server.Request,
    aa: std.mem.Allocator,
    hub: HubRequest,
    web_url: []const u8,
) !void {
    const hex_len = comptime hash.hexLen(repo_opts.hash);

    // a client always asks for a range. a reconstruction without one, or without its end, runs to the end of the file.
    const range = getHeader(request, "range") orelse "bytes=0-";
    const first_text, const last_text = std.mem.cut(u8, std.mem.cutPrefix(u8, range, "bytes=") orelse "", "-") orelse
        return request.respond("bad range", .{ .status = .range_not_satisfiable });
    const first = std.fmt.parseInt(u64, first_text, 10) catch return request.respond("bad range", .{ .status = .range_not_satisfiable });
    const last = if (last_text.len == 0) std.math.maxInt(u64) else std.fmt.parseInt(u64, last_text, 10) catch return request.respond("bad range", .{ .status = .range_not_satisfiable });
    if (first > last) return request.respond("bad range", .{ .status = .range_not_satisfiable });

    if (std.mem.cutPrefix(u8, hub.path, "v1/reconstructions/")) |file_id| {
        if (file_id.len != 64 or !std.mem.allEqual(u8, file_id[hex_len..], '0')) return respondHubNotFound(request, "EntryNotFound");
        const oid = file_id[0..hex_len];
        var object_reader = obj.ObjectReader(.xit, repo_opts).init(state, io, aa, oid) catch return respondHubNotFound(request, "EntryNotFound");
        defer object_reader.deinit();
        const size = object_reader.header().size;
        // only a blob large enough to be offered over xet, which no attachment is
        if (object_reader.header().kind != .blob or size <= torrent.large_file_size) return respondHubNotFound(request, "EntryNotFound");
        if (first >= size) return request.respond("bad range", .{ .status = .range_not_satisfiable });

        const Range = struct { start: u64, end: u64 };
        var terms: std.ArrayList(struct { hash: []const u8, unpacked_length: u64, range: Range }) = .empty;
        var fetch_info: std.json.ArrayHashMap([1]struct { range: Range, url: []const u8, url_range: Range }) = .{};
        // the chunks the range touches, listed one term at a time
        const first_chunk = first / xet_chunk_size;
        const end_chunk = @min(last, size - 1) / xet_chunk_size + 1;
        var chunk = first_chunk;
        while (chunk < end_chunk) {
            const term = chunk / xet_term_chunks;
            const term_end = @min(end_chunk, (term + 1) * xet_term_chunks);
            const chunks: Range = .{ .start = chunk - term * xet_term_chunks, .end = term_end - term * xet_term_chunks };
            const unpacked_length = @min(term_end * xet_chunk_size, size) - chunk * xet_chunk_size;
            const url_start = chunks.start * xet_chunk_stride;
            const url_end = url_start + 8 * (chunks.end - chunks.start) + unpacked_length - 1;
            // the client caches chunks by their xorb's hash, so every term of every
            // blob needs its own: the file id with the term's index as its last digits
            const xorb_hash = try aa.print("{s}{x:0>8}", .{ file_id[0..56], term });
            try terms.append(aa, .{ .hash = xorb_hash, .unpacked_length = unpacked_length, .range = chunks });
            try fetch_info.map.put(aa, xorb_hash, .{.{
                .range = chunks,
                .url = try aa.print("{s}/{s}/{s}/xet/xorb/{s}/{d}", .{ web_url, hub.owner, hub.name, oid, term }),
                .url_range = .{ .start = url_start, .end = url_end },
            }});
            chunk = term_end;
        }
        const body = try std.json.Stringify.valueAlloc(aa, .{
            .offset_into_first_range = first - first_chunk * xet_chunk_size,
            .terms = terms.items,
            .fetch_info = fetch_info,
        }, .{});
        return request.respond(body, .{ .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }} });
    }

    const oid, const term_text = std.mem.cut(u8, std.mem.cutPrefix(u8, hub.path, "xorb/") orelse "", "/") orelse return respondHubNotFound(request, "EntryNotFound");
    const term = std.fmt.parseInt(u32, term_text, 10) catch return respondHubNotFound(request, "EntryNotFound");
    if (oid.len != hex_len) return respondHubNotFound(request, "EntryNotFound");
    var object_reader = obj.ObjectReader(.xit, repo_opts).init(state, io, aa, oid[0..hex_len]) catch return respondHubNotFound(request, "EntryNotFound");
    defer object_reader.deinit();
    const size = object_reader.header().size;
    if (object_reader.header().kind != .blob or size <= torrent.large_file_size) return respondHubNotFound(request, "EntryNotFound");
    const term_start = @as(u64, term) * xet_term_size;
    if (term_start >= size) return respondHubNotFound(request, "EntryNotFound");
    const term_len = @min(size - term_start, xet_term_size);
    const xorb_len = term_len + 8 * ((term_len + xet_chunk_size - 1) / xet_chunk_size);
    // only the whole chunks a reconstruction hands out are served
    if (first % xet_chunk_stride != 0 or last >= xorb_len or last + 1 != @min((last / xet_chunk_stride + 1) * xet_chunk_stride, xorb_len))
        return request.respond("bad range", .{ .status = .range_not_satisfiable });

    var content_range_buf: [72]u8 = undefined;
    var send_buf: [64 * 1024]u8 = undefined;
    var body = try request.respondStreaming(&send_buf, .{
        .content_length = last + 1 - first,
        .respond_options = .{ .status = .partial_content, .extra_headers = &.{
            .{ .name = "content-range", .value = try std.fmt.bufPrint(&content_range_buf, "bytes {d}-{d}/{d}", .{ first, last, xorb_len }) },
        } },
    });
    try object_reader.seekTo(term_start + first / xet_chunk_stride * xet_chunk_size);
    var chunk = first / xet_chunk_stride;
    while (chunk <= last / xet_chunk_stride) : (chunk += 1) {
        const len: u24 = @intCast(@min(xet_chunk_size, term_len - chunk * xet_chunk_size));
        // a version byte, the compressed length, no compression, the length
        var header: [8]u8 = @splat(0);
        std.mem.writeInt(u24, header[1..4], len, .little);
        std.mem.writeInt(u24, header[5..8], len, .little);
        try body.writer.writeAll(&header);
        try object_reader.interface.streamExact64(&body.writer, len);
    }
    try body.end();
}

// write a dir's entries, and with `recursive` everything below them, as the
// hub lists them
fn writeHubEntries(
    comptime repo_opts: rp.RepoOpts(.xit),
    state: rp.Repo(.xit, repo_opts).State(.read_only),
    io: std.Io,
    allocator: std.mem.Allocator,
    json: *std.json.Stringify,
    entries: std.array_hash_map.String(tr.TreeEntry(repo_opts.hash)),
    dir: []const u8,
    recursive: bool,
) !void {
    for (entries.keys(), entries.values()) |name, entry| {
        // a submodule's commit isn't in this repo
        if (entry.mode.content.object_type == .gitlink) continue;
        const path = try allocator.print("{s}{s}{s}", .{ dir, if (dir.len == 0) "" else "/", name });
        defer allocator.free(path);
        const oid = std.fmt.bytesToHex(entry.oid, .lower);
        if (entry.isTree()) {
            try json.write(.{ .type = "directory", .oid = oid, .size = 0, .path = path });
            if (!recursive) continue;
            var tree_dir = try tr.TreeDir(.xit, repo_opts).init(state, io, allocator, &oid, "");
            defer tree_dir.deinit();
            try writeHubEntries(repo_opts, state, io, allocator, json, tree_dir.entries, path, recursive);
        } else {
            var object_reader = try obj.ObjectReader(.xit, repo_opts).init(state, io, allocator, &oid);
            defer object_reader.deinit();
            try json.write(.{ .type = "file", .oid = oid, .size = object_reader.header().size, .path = path });
        }
    }
}

// hub clients read the error's kind from this header
fn respondHubNotFound(request: *std.http.Server.Request, code: []const u8) !void {
    try request.respond(code, .{
        .status = .not_found,
        .extra_headers = &.{
            .{ .name = "content-type", .value = "text/plain" },
            .{ .name = "x-error-code", .value = code },
        },
    });
}

fn respondAttachmentNotFound(request: *std.http.Server.Request) !void {
    try request.respond("attachment not found", .{
        .status = .not_found,
        .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
    });
}

fn respondAttachmentTargetNotFound(request: *std.http.Server.Request) !void {
    try request.respond("attachment target not found", .{
        .status = .not_found,
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
    });
}

// the upload declares its file's name here, since the body is the file itself
const attachment_name_header = "x-attachment-name";

const AttachTargetParts = struct {
    repo_base: []const u8,
    kind: evt.EventKind,
    id_bytes: [evt.event_id_size]u8,
};

// what an attachment hangs off: the `<kind>:<id>` segment the form's page ends
// with, whatever kind that is
fn attachTargetParts(base: []const u8) ?AttachTargetParts {
    const segment_at = std.mem.lastIndexOfScalar(u8, base, '/') orelse return null;
    const segment = base[segment_at + 1 ..];
    const colon_at = std.mem.lastIndexOfScalar(u8, segment, ':') orelse return null;
    const kind = std.meta.stringToEnum(evt.EventKind, segment[0..colon_at]) orelse return null;
    const id_bytes = evt.parseEventId(segment[colon_at + 1 ..]) catch return null;
    return .{ .repo_base = base[0..segment_at], .kind = kind, .id_bytes = id_bytes };
}

// attach the uploaded file to the event the url names, then reload. the file is
// the whole request body, so it streams from the socket into the object store
// without being buffered.
fn handleAttach(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    base: []const u8,
    host: Host,
) !void {
    const parts = attachTargetParts(base) orelse return respondAttachmentTargetNotFound(request);

    var author_arena = std.heap.ArenaAllocator.init(allocator);
    defer author_arena.deinit();
    const actor = (try authorizeWrite(io, allocator, &author_arena, request, host, parts.repo_base, .read, parts.kind)) orelse return;
    const author = actor.author;
    // an attachment changes the event it hangs off
    const request_repo = (try requestRepoSource(io, allocator, host, parts.repo_base)) orelse return respondAttachmentTargetNotFound(request);
    defer request_repo.deinit(allocator);
    const source = request_repo.source;
    if (!try source.canModify(io, allocator, actor, parts.kind, &parts.id_bytes)) return respondForbidden(request);

    const name = (try attachmentName(allocator, request)) orelse return respondUploadError(request, .bad_request, "attachment needs a name");
    defer allocator.free(name);
    if (!evt.Attachment.nameValid(name)) return respondUploadError(request, .bad_request, "invalid attachment name");

    const size = request.head.content_length orelse return respondUploadError(request, .length_required, "attachments must declare a content length");
    if (size == 0) return respondUploadError(request, .bad_request, "attachment is empty");
    if (size > evt.Attachment.max_size) return respondUploadError(request, .payload_too_large, "attachment is too large");

    const target_id_hex = std.fmt.bytesToHex(parts.id_bytes, .lower);

    var body_buf: [64 * 1024]u8 = undefined;
    const blob: evt.Blob = .{ .name = name, .size = size, .reader = try request.readerExpectContinue(&body_buf) };

    switch (source.repo_kind) {
        inline else => |repo_kind| {
            var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, source.localInitOpts());
            defer any_repo.deinit(io, allocator);
            switch (any_repo) {
                inline else => |*repo| _ = evt.Attachment.create(host.event(), repo_kind, repo.self_repo_opts, io, allocator, repo, parts.kind, &target_id_hex, blob, author) catch |err| switch (err) {
                    error.TargetNotFound => return respondAttachmentTargetNotFound(request),
                    else => return err,
                },
            }
        },
    }

    // the client reloads the page itself
    try request.respond("", .{ .status = .no_content, .keep_alive = false });
}

// assign the posted email, or the email of the user it names, to the thread the
// url names, then reload it
fn handleAssign(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    base: []const u8,
    host: Host,
) !void {
    const parts = commentBaseParts(host, base) orelse return respondRemoveNotFound(request);
    if (parts.comment_id != null) return respondRemoveNotFound(request);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const actor = (try authorizeWrite(io, allocator, &arena, request, host, parts.repo_base, .read, parts.thread_kind)) orelse return;
    const request_repo = (try requestRepoSource(io, allocator, host, parts.repo_base)) orelse return respondRemoveNotFound(request);
    defer request_repo.deinit(allocator);
    const source = request_repo.source;
    if (!try source.canModify(io, allocator, actor, parts.thread_kind, &parts.thread_id)) return respondForbidden(request);

    const text = blk: {
        const body = try readFormBody(request, allocator);
        defer allocator.free(body);
        break :blk (try parseFormField(arena.allocator(), body, "assignee")) orelse "";
    };
    const failure: ?ui.Session.FormFeedback.AssignmentFailure = blk: {
        const lookup = switch (host) {
            .local => try ui.assigneeEmail(null, &arena, text),
            .server => |server| server: {
                var admin_repo = try rp.Repo(.xit, evt.admin_repo_opts).open(io, allocator, .{ .path = server.admin_repo_path });
                defer admin_repo.deinit(io, allocator);
                break :server try ui.assigneeEmail(try evt.currentMoment(evt.admin_repo_opts, &admin_repo), &arena, text);
            },
        };
        const email = switch (lookup) {
            .email => |email| email,
            .failure => |value| break :blk value,
        };
        const thread_id_hex = std.fmt.bytesToHex(parts.thread_id, .lower);
        switch (source.repo_kind) {
            inline else => |repo_kind| {
                var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, source.localInitOpts());
                defer any_repo.deinit(io, allocator);
                switch (any_repo) {
                    inline else => |*repo| _ = evt.Assignment.create(host.event(), repo_kind, repo.self_repo_opts, io, allocator, repo, parts.thread_kind, &thread_id_hex, email, actor.author) catch |err| switch (err) {
                        error.AlreadyAssigned => break :blk .already_assigned,
                        error.InvalidFields => break :blk .not_an_email,
                        error.NotFound => return respondRemoveNotFound(request),
                        else => |e| return e,
                    },
                }
            },
        }
        break :blk null;
    };
    if (failure) |value| return respondThreadFormFailure(request, allocator, host, base, .{ .assignment = .{ .failure = value, .text = text } });
    try request.respond("", .{ .status = .see_other, .keep_alive = false, .extra_headers = &.{.{ .name = "location", .value = base }} });
}

// unassign the email the url's last segment carries from the thread before it,
// then reload the thread
fn handleUnassign(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    base: []const u8,
    host: Host,
) !void {
    const infix = "/assignee:";
    const at = std.mem.lastIndexOf(u8, base, infix) orelse return respondRemoveNotFound(request);
    const thread_url = base[0..at];
    const parts = commentBaseParts(host, thread_url) orelse return respondRemoveNotFound(request);
    if (parts.comment_id != null) return respondRemoveNotFound(request);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const email = std.Uri.percentDecodeInPlace(try arena.allocator().dupe(u8, base[at + infix.len ..]));
    const actor = (try authorizeWrite(io, allocator, &arena, request, host, parts.repo_base, .read, parts.thread_kind)) orelse return;
    const request_repo = (try requestRepoSource(io, allocator, host, parts.repo_base)) orelse return respondRemoveNotFound(request);
    defer request_repo.deinit(allocator);
    const source = request_repo.source;
    if (!try source.canModify(io, allocator, actor, parts.thread_kind, &parts.thread_id)) return respondForbidden(request);

    switch (source.repo_kind) {
        inline else => |repo_kind| {
            var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, source.localInitOpts());
            defer any_repo.deinit(io, allocator);
            switch (any_repo) {
                inline else => |*repo| evt.removeInThread(host.event(), repo_kind, repo.self_repo_opts, io, allocator, repo, parts.thread_kind, &parts.thread_id, .assign, &evt.Assignment.idOf(&parts.thread_id, email), actor.author) catch |err| switch (err) {
                    error.EventNotFound => return respondRemoveNotFound(request),
                    else => |e| return e,
                },
            }
        },
    }
    try request.respond("", .{ .status = .see_other, .keep_alive = false, .extra_headers = &.{.{ .name = "location", .value = thread_url }} });
}

// subscribe the logged-in user to the thread the url names, or mute it, then reload it
fn handleNotify(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    base: []const u8,
    host: Host,
    users_path: []const u8,
    mode: ui.NotifyAction,
) !void {
    const parts = commentBaseParts(host, base) orelse return respondRemoveNotFound(request);
    if (parts.comment_id != null) return respondRemoveNotFound(request);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const actor = (try authorizeWrite(io, allocator, &arena, request, host, parts.repo_base, .read, null)) orelse return;
    const request_repo = (try requestRepoSource(io, allocator, host, parts.repo_base)) orelse return respondRemoveNotFound(request);
    defer request_repo.deinit(allocator);
    // a server actor always has both ids
    const user_id = actor.user_id orelse unreachable;
    const location: evt.RepoLocation = .{
        .owner_id = actor.repo_user_id orelse unreachable,
        .repo_id = evt.parseEventId(std.Io.Dir.path.basename(request_repo.source.path)) catch return respondRemoveNotFound(request),
    };

    switch (mode) {
        .subscribe => try notify.subscribe(io, allocator, users_path, &user_id, location, &parts.thread_id, actor.author),
        .mute => try notify.mute(io, allocator, users_path, &user_id, location, &parts.thread_id, actor.author),
    }
    try request.respond("", .{ .status = .see_other, .keep_alive = false, .extra_headers = &.{.{ .name = "location", .value = base }} });
}

// the name the upload declares for its file, percent-encoded so it survives a
// header
fn attachmentName(allocator: std.mem.Allocator, request: *std.http.Server.Request) !?[]u8 {
    const value = getHeader(request, attachment_name_header) orelse return null;
    return try decodeFormValue(allocator, value);
}

// an upload that failed leaves the body partly read, so the connection closes
fn respondUploadError(request: *std.http.Server.Request, status: std.http.Status, message: []const u8) !void {
    try request.respond(message, .{
        .status = status,
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
    });
}

// re-emit the comment `parts` names with a new body, in the repo the host
// resolves the base to.
fn updateComment(
    io: std.Io,
    allocator: std.mem.Allocator,
    host: Host,
    parts: CommentBaseParts,
    body: []const u8,
    author: evt.CommitAuthor,
) !void {
    const comment_id = parts.comment_id orelse return error.NotFound;
    const thread_id = std.fmt.bytesToHex(parts.thread_id, .lower);
    const request_repo = (try requestRepoSource(io, allocator, host, parts.repo_base)) orelse return error.NotFound;
    defer request_repo.deinit(allocator);
    const source = request_repo.source;
    switch (source.repo_kind) {
        inline else => |repo_kind| {
            var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, source.localInitOpts());
            defer any_repo.deinit(io, allocator);
            switch (any_repo) {
                inline else => |*repo| try evt.Comment.update(host.event(), repo_kind, repo.self_repo_opts, io, allocator, repo, parts.thread_kind, &thread_id, &comment_id, body, author),
            }
        },
    }
}

// edit actions share a suffix; the base identifies the event being edited.
fn handleEdit(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    base: []const u8,
    host: Host,
) !void {
    const parts = commentBaseParts(host, base) orelse return respondRemoveNotFound(request);
    if (parts.comment_id != null) return handleCommentEdit(io, request, allocator, base, host, parts);
    return handleThreadEdit(io, request, allocator, base, host, parts);
}

// replace the body of the comment the url names, then redirect to its
// permalink.
fn handleCommentEdit(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    base: []const u8,
    host: Host,
    parts: CommentBaseParts,
) !void {
    var author_arena = std.heap.ArenaAllocator.init(allocator);
    defer author_arena.deinit();
    const actor = (try authorizeWrite(io, allocator, &author_arena, request, host, parts.repo_base, .read, parts.thread_kind)) orelse return;
    const author = actor.author;
    // edits only reach here for a comment
    const comment_id = parts.comment_id orelse unreachable;
    {
        const request_repo = (try requestRepoSource(io, allocator, host, parts.repo_base)) orelse return respondRemoveNotFound(request);
        defer request_repo.deinit(allocator);
        if (!try request_repo.source.canModify(io, allocator, actor, .comment, &comment_id)) return respondForbidden(request);
    }

    const form_body = try readFormBody(request, allocator);
    defer allocator.free(form_body);
    const body_crlf = (try parseFormField(allocator, form_body, "body")) orelse try allocator.dupe(u8, "");
    defer allocator.free(body_crlf);
    const body = try std.mem.replaceOwned(u8, allocator, body_crlf, "\r\n", "\n");
    defer allocator.free(body);

    if (!evt.Comment.fieldsValid(body)) {
        const form_location = try allocator.print("{s}/edit", .{base});
        defer allocator.free(form_location);
        try request.respond("", .{
            .status = .see_other,
            .extra_headers = &.{.{ .name = "location", .value = form_location }},
        });
        return;
    }

    const not_found = "comment not found";
    updateComment(io, allocator, host, parts, body, author) catch |err| switch (err) {
        error.NotFound => {
            try request.respond(not_found, .{
                .status = .not_found,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
            });
            return;
        },
        else => |e| return e,
    };

    try request.respond("", .{
        .status = .see_other,
        .extra_headers = &.{.{ .name = "location", .value = base }},
    });
}

fn updateThread(
    comptime Event: type,
    io: std.Io,
    allocator: std.mem.Allocator,
    host: Host,
    repo_base: []const u8,
    id: *const [evt.event_id_size]u8,
    update: Event.Update,
    author: evt.CommitAuthor,
) !void {
    const request_repo = (try requestRepoSource(io, allocator, host, repo_base)) orelse return error.NotFound;
    defer request_repo.deinit(allocator);
    const source = request_repo.source;
    switch (source.repo_kind) {
        inline else => |repo_kind| {
            var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, source.localInitOpts());
            defer any_repo.deinit(io, allocator);
            switch (any_repo) {
                inline else => |*repo| try Event.update(host.event(), repo_kind, repo.self_repo_opts, io, allocator, repo, id, update, author),
            }
        },
    }
}

const RemoveParts = struct {
    repo_base: []const u8,
    kind: evt.EventKind,
    // the thread the removed event is, or belongs to
    thread_kind: evt.EventKind,
    thread_id: [evt.event_id_size]u8,
    id: [evt.event_id_size]u8,
};

// split a remove url into the repo and event it names
fn removeParts(host: Host, base: []const u8) ?RemoveParts {
    if (attachmentRequest(base)) |attachment| {
        const target = attachTargetParts(attachment.repo_base) orelse return null;
        return .{
            .repo_base = target.repo_base,
            .kind = .attach,
            .thread_kind = target.kind,
            .thread_id = target.id_bytes,
            .id = attachment.id,
        };
    }
    if (commentBaseParts(host, base)) |thread| return .{
        .repo_base = thread.repo_base,
        .kind = if (thread.comment_id != null) .comment else thread.thread_kind,
        .thread_kind = thread.thread_kind,
        .thread_id = thread.thread_id,
        .id = thread.comment_id orelse thread.thread_id,
    };
    return null;
}

// remove the event named by the form's url
fn handleRemove(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    base: []const u8,
    host: Host,
) !void {
    const parts = removeParts(host, base) orelse return respondRemoveNotFound(request);

    var author_arena = std.heap.ArenaAllocator.init(allocator);
    defer author_arena.deinit();
    const actor = (try authorizeWrite(io, allocator, &author_arena, request, host, parts.repo_base, .read, parts.thread_kind)) orelse return;
    const author = actor.author;

    const request_repo = (try requestRepoSource(io, allocator, host, parts.repo_base)) orelse return respondRemoveNotFound(request);
    defer request_repo.deinit(allocator);
    const source = request_repo.source;

    if (parts.kind == .patch) switch (host) {
        .server => |server| {
            const user_id = actor.user_id orelse return respondLoginRequired(request);

            // a draft lives in its author's user repo
            if (try evt.readForkById(io, allocator, &author_arena, server.users_path, &user_id, &parts.id)) |fork_record| {
                const repo_id = evt.parseEventId(std.Io.Dir.path.basename(source.path)) catch return respondRemoveNotFound(request);
                if (!fork_record.removed and fork_record.event.stage == .draft and std.mem.eql(u8, &fork_record.event.repo_id, &std.fmt.bytesToHex(repo_id, .lower))) {
                    const id = std.fmt.bytesToHex(parts.id, .lower);
                    try fork.remove(io, allocator, server.users_path, &user_id, &id, author);

                    const location = try allocator.print("{s}/patches/drafts", .{parts.repo_base});
                    defer allocator.free(location);
                    try request.respond("", .{
                        .status = .see_other,
                        .keep_alive = false,
                        .extra_headers = &.{.{ .name = "location", .value = location }},
                    });
                    return;
                }
            }
        },
        .local => {},
    };

    // a draft is its author's alone, which its removal above checks
    if (!try source.canModify(io, allocator, actor, parts.kind, &parts.id)) return respondForbidden(request);

    switch (source.repo_kind) {
        inline else => |repo_kind| {
            var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, source.localInitOpts());
            defer any_repo.deinit(io, allocator);
            switch (any_repo) {
                inline else => |*repo| evt.removeInThread(host.event(), repo_kind, repo.self_repo_opts, io, allocator, repo, parts.thread_kind, &parts.thread_id, parts.kind, &parts.id, author) catch |err| switch (err) {
                    error.EventNotFound => return respondRemoveNotFound(request),
                    else => |e| return e,
                },
            }
        },
    }

    // back to the thread a comment or attachment was on, or to the list a thread left
    const location = if (parts.kind == parts.thread_kind)
        try allocator.print("{s}/{s}", .{ parts.repo_base, threadListName(parts.thread_kind) })
    else
        try allocator.print("{s}/{s}:{s}", .{ parts.repo_base, @tagName(parts.thread_kind), &std.fmt.bytesToHex(parts.thread_id, .lower) });
    defer allocator.free(location);
    try request.respond("", .{
        .status = .see_other,
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "location", .value = location }},
    });
}

// the tab listing threads of `kind`
fn threadListName(kind: evt.EventKind) []const u8 {
    return switch (kind) {
        .issue => "issues",
        .patch => "patches",
        .discuss => "discussions",
        else => unreachable,
    };
}

fn respondRemoveNotFound(request: *std.http.Server.Request) !void {
    try request.respond("event not found", .{
        .status = .not_found,
        .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
    });
}

fn updateDiscussion(
    io: std.Io,
    allocator: std.mem.Allocator,
    host: Host,
    repo_base: []const u8,
    id: *const [evt.event_id_size]u8,
    title: []const u8,
    labels: []const u8,
    description: []const u8,
    author: evt.CommitAuthor,
) !void {
    const request_repo = (try requestRepoSource(io, allocator, host, repo_base)) orelse return error.NotFound;
    defer request_repo.deinit(allocator);
    const source = request_repo.source;
    switch (source.repo_kind) {
        inline else => |repo_kind| {
            var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, source.localInitOpts());
            defer any_repo.deinit(io, allocator);
            switch (any_repo) {
                inline else => |*repo| try evt.Discussion.update(host.event(), repo_kind, repo.self_repo_opts, io, allocator, repo, id, title, labels, description, author),
            }
        },
    }
}

// set the status of the issue the url names (base is
// "/<owner>:<name>/issue:<id>", identity elided in local mode) by
// re-emitting its event, then redirect back to it
fn handleThreadStatus(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    base: []const u8,
    host: Host,
    open: bool,
) !void {
    const not_found = "thread not found";
    const parts = commentBaseParts(host, base) orelse {
        try request.respond(not_found, .{
            .status = .not_found,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
        });
        return;
    };

    var author_arena = std.heap.ArenaAllocator.init(allocator);
    defer author_arena.deinit();
    const actor = (try authorizeWrite(io, allocator, &author_arena, request, host, parts.repo_base, .read, parts.thread_kind)) orelse return;
    const author = actor.author;
    {
        const request_repo = (try requestRepoSource(io, allocator, host, parts.repo_base)) orelse return respondRemoveNotFound(request);
        defer request_repo.deinit(allocator);
        if (!try request_repo.source.canModify(io, allocator, actor, parts.thread_kind, &parts.thread_id)) return respondForbidden(request);
    }

    (switch (parts.thread_kind) {
        .issue => updateThread(evt.Issue, io, allocator, host, parts.repo_base, &parts.thread_id, .{ .status = if (open) .open else .closed }, author),
        .patch => updateThread(evt.Patch, io, allocator, host, parts.repo_base, &parts.thread_id, .{ .status = if (open) .open else .closed }, author),
        else => return respondRemoveNotFound(request),
    }) catch |err| switch (err) {
        error.NotFound => {
            try request.respond(not_found, .{
                .status = .not_found,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
            });
            return;
        },
        else => |e| return e,
    };

    // like logout, this is a bodyless POST, so close the connection rather than
    // letting the keep-alive path try to discard a body that isn't framed.
    try request.respond("", .{
        .status = .see_other,
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "location", .value = base }},
    });
}

// replace a thread's editable fields.
fn handleThreadEdit(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    base: []const u8,
    host: Host,
    parts: CommentBaseParts,
) !void {
    var author_arena = std.heap.ArenaAllocator.init(allocator);
    defer author_arena.deinit();
    const actor = (try authorizeWrite(io, allocator, &author_arena, request, host, parts.repo_base, .read, parts.thread_kind)) orelse return;
    const author = actor.author;

    const body = try readFormBody(request, allocator);
    defer allocator.free(body);

    const title = (try parseFormField(allocator, body, "title")) orelse try allocator.dupe(u8, "");
    defer allocator.free(title);
    const labels = (try parseFormField(allocator, body, "labels")) orelse try allocator.dupe(u8, "");
    defer allocator.free(labels);
    const description_crlf = (try parseFormField(allocator, body, "description")) orelse try allocator.dupe(u8, "");
    defer allocator.free(description_crlf);
    // form submission normalizes textarea line breaks to CRLF; store plain
    // newlines so the text renders the same on every host
    const description = try std.mem.replaceOwned(u8, allocator, description_crlf, "\r\n", "\n");
    defer allocator.free(description);
    const target_branch = (try parseFormField(allocator, body, "target_branch")) orelse try allocator.dupe(u8, "");
    defer allocator.free(target_branch);

    // invalid fields send the user back to the edit form
    const valid = switch (parts.thread_kind) {
        .issue => evt.Issue.fieldsValid(title, labels),
        .patch => evt.Patch.fieldsValid(title, labels),
        .discuss => evt.Discussion.fieldsValid(title, labels),
        else => unreachable,
    };
    if (!valid) {
        const form_location = try allocator.print("{s}/edit", .{base});
        defer allocator.free(form_location);
        if (!evt.titleValid(title)) {
            return respondThreadFormFailure(request, allocator, host, form_location, requiredTitleFeedback(parts.thread_kind, title, labels, description, target_branch, null));
        }
        try request.respond("", .{
            .status = .see_other,
            .extra_headers = &.{.{ .name = "location", .value = form_location }},
        });
        return;
    }

    const request_repo = (try requestRepoSource(io, allocator, host, parts.repo_base)) orelse return respondRemoveNotFound(request);
    defer request_repo.deinit(allocator);

    const draft_user_id = if (parts.thread_kind == .patch) actor.user_id else null;
    if (draft_user_id) |user_id| {
        const server = switch (host) {
            .server => |server| server,
            .local => unreachable,
        };
        if (!evt.Patch.branchValid(target_branch) or !try request_repo.source.hasBranch(io, allocator, target_branch)) {
            const form_location = try allocator.print("{s}/edit", .{base});
            defer allocator.free(form_location);
            return respondThreadFormFailure(request, allocator, host, form_location, patchFeedback(.invalid_target_branch, title, labels, description, target_branch, null));
        }
        const repo_id = evt.parseEventId(std.Io.Dir.path.basename(request_repo.source.path)) catch return respondRemoveNotFound(request);
        var admin_repo = try rp.Repo(.xit, evt.admin_repo_opts).open(io, allocator, .{ .path = server.admin_repo_path });
        defer admin_repo.deinit(io, allocator);
        const id = std.fmt.bytesToHex(parts.thread_id, .lower);
        if (try pch.editDraft(.{}, io, allocator, server.users_path, &admin_repo, .{
            .id = id,
            .user_id = user_id,
            .repo_id = repo_id,
            .title = title,
            .labels = labels,
            .description = description,
            .target_branch = target_branch,
            .author = author,
            .timestamp = @intCast(std.Io.Timestamp.now(io, .real).toSeconds()),
        })) {
            try request.respond("", .{
                .status = .see_other,
                .extra_headers = &.{.{ .name = "location", .value = base }},
            });
            return;
        }
    }

    // a draft is its author's alone, which its edit above checks
    if (!try request_repo.source.canModify(io, allocator, actor, parts.thread_kind, &parts.thread_id)) return respondForbidden(request);

    const not_found = switch (parts.thread_kind) {
        .issue => "issue not found",
        .patch => "patch not found",
        .discuss => "discussion not found",
        else => unreachable,
    };
    (switch (parts.thread_kind) {
        .issue => updateThread(evt.Issue, io, allocator, host, parts.repo_base, &parts.thread_id, .{ .fields = .{
            .title = title,
            .labels = labels,
            .description = description,
        } }, author),
        .patch => updateThread(evt.Patch, io, allocator, host, parts.repo_base, &parts.thread_id, .{ .fields = .{
            .title = title,
            .labels = labels,
            .description = description,
            .target_branch = target_branch,
        } }, author),
        .discuss => updateDiscussion(io, allocator, host, parts.repo_base, &parts.thread_id, title, labels, description, author),
        else => unreachable,
    }) catch |err| switch (err) {
        error.NotFound => {
            try request.respond(not_found, .{
                .status = .not_found,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
            });
            return;
        },
        else => {
            if (parts.thread_kind != .patch) return err;
            const failure = ui.Session.FormFeedback.PatchFailure.fromError(err) orelse return err;
            const form_location = try allocator.print("{s}/edit", .{base});
            defer allocator.free(form_location);
            return respondThreadFormFailure(request, allocator, host, form_location, patchFeedback(failure, title, labels, description, target_branch, null));
        },
    };

    try request.respond("", .{
        .status = .see_other,
        .extra_headers = &.{.{ .name = "location", .value = base }},
    });
}

// resolve every conflicted field of the thread the url names
fn handleThreadResolve(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    base: []const u8,
    host: Host,
) !void {
    const parts = commentBaseParts(host, base) orelse {
        try request.respond("thread not found", .{
            .status = .not_found,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
        });
        return;
    };

    var author_arena = std.heap.ArenaAllocator.init(allocator);
    defer author_arena.deinit();
    const author = ((try authorizeWrite(io, allocator, &author_arena, request, host, parts.repo_base, .write, parts.thread_kind)) orelse return).author;

    const body = try readFormBody(request, allocator);
    defer allocator.free(body);

    var field_arena = std.heap.ArenaAllocator.init(allocator);
    defer field_arena.deinit();
    const aa = field_arena.allocator();
    const title = try parseFormField(aa, body, "title");
    const labels = try parseFormField(aa, body, "labels");

    // the hunk inputs are submitted as d0, d1, ...; form submission normalizes their
    // textarea line breaks to CRLF
    var hunks: std.ArrayList([]const u8) = .empty;
    var hunk_index: usize = 0;
    while (true) : (hunk_index += 1) {
        const name = try aa.print("d{d}", .{hunk_index});
        const submitted = (try parseFormField(aa, body, name)) orelse break;
        try hunks.append(aa, try std.mem.replaceOwned(u8, aa, submitted, "\r\n", "\n"));
    }

    if (parts.comment_id != null or (parts.thread_kind != .issue and parts.thread_kind != .patch)) {
        try request.respond("thread not found", .{
            .status = .not_found,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
        });
        return;
    }
    const route = routeFromUrl(host, base) orelse {
        try request.respond("thread not found", .{
            .status = .not_found,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
        });
        return;
    };
    const theirs: []const u8 = switch (route) {
        .repo_patches => |*patch| patch.theirs.slice(),
        .repo_issues => "",
        else => unreachable,
    };
    const not_found = if (parts.thread_kind == .patch) "patch not found" else "issue not found";

    (switch (parts.thread_kind) {
        .issue => updateThread(evt.Issue, io, allocator, host, parts.repo_base, &parts.thread_id, .{ .resolve = .{
            .title = title,
            .labels = labels,
            .hunks = hunks.items,
        } }, author),
        .patch => updateThread(evt.Patch, io, allocator, host, parts.repo_base, &parts.thread_id, .{ .resolve = .{
            .title = title,
            .labels = labels,
            .hunks = hunks.items,
            .theirs = theirs,
        } }, author),
        else => unreachable,
    }) catch |err| switch (err) {
        error.NotFound => {
            try request.respond(not_found, .{
                .status = .not_found,
                .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
            });
            return;
        },
        // invalid fields send the user back to the resolve form
        error.InvalidFields => {
            const form_location = try allocator.print("{s}/resolve", .{base});
            defer allocator.free(form_location);
            try request.respond("", .{
                .status = .see_other,
                .extra_headers = &.{.{ .name = "location", .value = form_location }},
            });
            return;
        },
        else => |e| return e,
    };

    try request.respond("", .{
        .status = .see_other,
        .extra_headers = &.{.{ .name = "location", .value = base }},
    });
}

// the posted path drops the action's own segment, so the route it parses is
// the undo page the action applies to
fn handleUndo(io: std.Io, request: *std.http.Server.Request, allocator: std.mem.Allocator, base: []const u8, host: Host) !void {
    const route = routeFromUrl(host, base) orelse return respondRepoNotFound(request);
    if (route != .repo_undo) return respondRepoNotFound(request);
    const target = route.repo_undo;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const repo_base = if (target.name.len == 0) "" else try arena.allocator().print("/{s}", .{target.name.slice()});
    _ = (try authorizeWrite(io, allocator, &arena, request, host, repo_base, .owner, null)) orelse return;
    const resolved = (try requestRepoSource(io, allocator, host, repo_base)) orelse return respondRepoNotFound(request);
    defer resolved.deinit(allocator);
    ui.Repo.Undo.execute(io, allocator, resolved.source, target.index orelse return respondRepoNotFound(request)) catch |err| switch (err) {
        error.NotFound, error.InvalidHistoryIndex, error.TransactionNotFound => return respondRepoNotFound(request),
        else => return err,
    };
    const location = try (ui.RoutablePage.repoUndoRoute(target.name.slice(), null) orelse return error.RouteTooLong).toUrl(&arena);
    try request.respond("", .{ .status = .see_other, .keep_alive = false, .extra_headers = &.{.{ .name = "location", .value = location }} });
}

fn handleSync(
    io: std.Io,
    request: *std.http.Server.Request,
    allocator: std.mem.Allocator,
    base: []const u8,
    source: ui.RepoSource,
) !void {
    if (base.len != 0) {
        try request.respond("not found", .{
            .status = .not_found,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
        });
        return;
    }

    var owned_failure: ?[]u8 = null;
    defer if (owned_failure) |message| allocator.free(message);
    const failure: ?[]const u8 = blk: {
        owned_failure = ui.Repo.Events.sync(io, allocator, source) catch |err| break :blk @errorName(err);
        break :blk owned_failure;
    };
    if (failure) |message| {
        var encoded: std.Io.Writer.Allocating = .init(allocator);
        defer encoded.deinit();
        try std.Uri.Component.percentEncode(&encoded.writer, message, struct {
            fn isUnreserved(c: u8) bool {
                return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~';
            }
        }.isUnreserved);
        const cookie = try allocator.print(
            local_flash_cookie ++ "=" ++ local_sync_failure_prefix ++ "{s}; Path=/; HttpOnly; SameSite=Strict",
            .{encoded.written()},
        );
        defer allocator.free(cookie);
        try request.respond("", .{
            .status = .see_other,
            .extra_headers = &.{
                .{ .name = "location", .value = "/events" },
                .{ .name = "set-cookie", .value = cookie },
            },
        });
        return;
    }

    try request.respond("", .{
        .status = .see_other,
        .extra_headers = &.{
            .{ .name = "location", .value = "/events" },
            .{ .name = "set-cookie", .value = local_flash_cookie ++ "=; Path=/; Max-Age=0" },
        },
    });
}

fn renderPage(
    io: std.Io,
    allocator: std.mem.Allocator,
    host: Host,
    session_token: ?[]const u8,
    session_data: ui.Session.Data,
    json_only: bool,
) ![]const u8 {
    const version_token = "{{{ HAXY_VERSION }}}";
    const template = try std.mem.replaceOwned(u8, allocator, (findEmbed("/index.html") orelse return error.MissingIndexAsset).body, version_token, &asset_version);
    defer allocator.free(template);

    var page_arena = std.heap.ArenaAllocator.init(allocator);
    defer page_arena.deinit();

    // the server admin repo must outlive the page build, since the session's
    // moment reads from it.
    var repo_maybe: ?rp.Repo(.xit, evt.admin_repo_opts) = null;
    defer if (repo_maybe) |*repo| repo.deinit(io, allocator);

    var session = switch (host) {
        .server => |server| blk: {
            // open the admin repo to read live user/repo data.
            repo_maybe = try rp.Repo(.xit, evt.admin_repo_opts).open(io, allocator, .{ .path = server.admin_repo_path });
            const repo = if (repo_maybe) |*repo| repo else unreachable;
            var session = try ui.Session.init(&page_arena, repo, session_data);
            // the session dropped a user whose account was removed, so revoke
            // the token that named them
            if (session_token) |token| {
                if (session.data.user_id == null) server.session_store.remove(token);
            }
            // give the page builders filesystem access to the on-disk repos (a
            // sibling "users" dir next to the admin repo) so the Repo page can
            // read its files.
            session.users_path = server.users_path;
            session.temp_path = server.temp_path;
            break :blk session;
        },
        .local => |local| ui.Session{
            .data = session_data,
            .arena = &page_arena,
            .page_arena = &page_arena,
            .local = local,
        },
    };
    session.io = io;
    session.data.now = std.math.cast(i64, std.Io.Timestamp.now(io, .real).toSeconds()) orelse return error.TimestampOutOfRange;

    var page = try ui.Page.init(session.page_arena, &session, session.data.current_page);
    var root = try ui.initRoot(allocator, &page, &session);
    defer root.deinit(allocator);

    const snapshot: ui.Snapshot = .{ .page = page, .session = session.data };

    // serialize the snapshot so the wasm side can parse it back without making
    // a second request. it's embedded raw in a <script type="application/json">
    // block, whose content is raw text terminated only by "</script". in json,
    // '<' appears solely inside string values, so escaping every '<' (and '>'
    // for good measure) to its \uXXXX form yields equivalent json that can't
    // break out of the tag. a frontend's template may leave it out.
    const json_token = "{{{ HAXY_JSON }}}";
    var json: std.Io.Writer.Allocating = .init(allocator);
    defer json.deinit();
    if (json_only or std.mem.indexOf(u8, template, json_token) != null) try std.json.Stringify.value(snapshot, .{}, &json.writer);
    if (json_only) return try json.toOwnedSlice();

    // a frontend's template may leave out the html
    const html_token = "{{{ HAXY_HTML }}}";
    const content = if (std.mem.indexOf(u8, template, html_token) == null)
        ""
    else if (frontend.renderHtml) |render| blk: {
        var html: std.Io.Writer.Allocating = .init(allocator);
        errdefer html.deinit();
        try render(allocator, &snapshot.page, &snapshot.session, &html.writer);
        break :blk try html.toOwnedSlice();
    } else try generateHtml(allocator, &root, &session);
    defer allocator.free(content);

    const title_token = "{{{ HAXY_TITLE }}}";
    var title: std.ArrayList(u8) = .empty;
    defer title.deinit(allocator);
    try appendTitle(allocator, &title, &snapshot.page);

    var json_escaped: std.ArrayList(u8) = .empty;
    defer json_escaped.deinit(allocator);
    for (json.written()) |c| switch (c) {
        '<' => try json_escaped.appendSlice(allocator, "\\u003c"),
        '>' => try json_escaped.appendSlice(allocator, "\\u003e"),
        else => try json_escaped.append(allocator, c),
    };

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    {
        var cursor: usize = 0;
        for (&[_]struct { needle: []const u8, replacement: []const u8 }{
            .{ .needle = title_token, .replacement = title.items },
            .{ .needle = html_token, .replacement = content },
            .{ .needle = json_token, .replacement = json_escaped.items },
        }) |sub| {
            const idx = std.mem.indexOfPos(u8, template, cursor, sub.needle) orelse continue;
            try out.appendSlice(allocator, template[cursor..idx]);
            try out.appendSlice(allocator, sub.replacement);
            cursor = idx + sub.needle.len;
        }
        try out.appendSlice(allocator, template[cursor..]);
    }
    return try out.toOwnedSlice(allocator);
}

fn findEmbed(request_path: []const u8) ?Embed {
    // embeds are matched before pages, so a dot keeps them from claiming a username or tab
    comptime for (frontend.files ++ embeds) |embed| {
        if (std.mem.indexOfScalar(u8, embed.path, '.') == null) @compileError("embed path needs a '.' so it can't shadow a page: " ++ embed.path);
    };
    if (request_path.len < 2 or request_path[0] != '/') return null;
    const path = request_path[1..];

    for (frontend.files) |file| {
        if (std.mem.eql(u8, path, file.path)) return file;
    }
    for (embeds) |embed| {
        if (std.mem.eql(u8, path, embed.path)) return embed;
    }
    return null;
}

// emits the TUI grid cells as static HTML. each web-native Scroll becomes its
// own absolutely-positioned, natively-scrollable <div> holding its full content,
// rendered recursively so nested scrolls work.
pub fn generateHtml(allocator: std.mem.Allocator, root: *ui.Widget, session: *ui.Session) ![]const u8 {
    const grid = root.getGrid() orelse return error.MissingGrid;
    const root_focus = root.getFocus();

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    switch (root.*) {
        .background => |*background| {
            if (background.art.getGrid()) |art| {
                try out.print(allocator, "<div class=\"ansi-art\" aria-hidden=\"true\" style=\"left:{d}ch;opacity:{d}%\">", .{ grid.size.width -| art.size.width, ui.widget.AnsiBackground.art_opacity });
                try renderPanel(allocator, &out, background.art.getFocus(), art, session, root_focus);
                try out.appendSlice(allocator, "</div>");
            }
        },
        else => {},
    }
    try out.appendSlice(allocator, "<div class=\"grid-content\" data-key=\"panel:root\">");
    try renderPanel(allocator, &out, root_focus, grid, session, root_focus);
    try out.appendSlice(allocator, "</div>");
    try renderForms(allocator, &out, root_focus, session);
    return try out.toOwnedSlice(allocator);
}

// render one panel — a focus subtree and its content grid — as HTML, recursing
// once per web-native Scroll inside it. the root panel is the whole page; each
// Scroll becomes a nested, natively-scrollable div holding its full content.
// emits the panel's grid cells as text, leaving holes where child scrolls sit,
// then the child scroll divs over those holes.
fn renderPanel(allocator: std.mem.Allocator, output: *std.ArrayList(u8), focus: *Focus, grid: Grid, session: *ui.Session, root_focus: *Focus) !void {
    // `direct` is this panel's scroll children, each drawn as an overlaid div.
    // `excluded` is every focus id that belongs to a scroll (the scroll nodes
    // plus their descendants, which the focus tree flattens into this panel's
    // children): the cell hit-test below skips them so this panel doesn't claim
    // cells that are really rendered inside a child scroll's own panel.
    // a nested scroll follows its parent scroll in the flattened tree, so it
    // is already excluded and drawn by that scroll's panel.
    var direct: std.ArrayList(usize) = .empty;
    defer direct.deinit(allocator);
    var excluded: std.AutoHashMapUnmanaged(usize, void) = .empty;
    defer excluded.deinit(allocator);
    {
        var it = focus.children.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.focus.scroll == null or excluded.contains(e.key_ptr.*)) continue;
            try direct.append(allocator, e.key_ptr.*);
            try excluded.put(allocator, e.key_ptr.*, {});
            var mit = e.value_ptr.focus.children.iterator();
            while (mit.next()) |m| try excluded.put(allocator, m.key_ptr.*, {});
        }
    }

    // the HTML element a run of cells is wrapped in, chosen from the cell's
    // focusable kind
    const CellTag = union(enum) {
        span, // clickable focusable cell
        a: []const u8, // clickable focusable link
        plain, // non-focusable, colored

        const a_prefix = "a:";
        // an "in-page" anchor: rendered as a real <a href> so it works with js
        // disabled, but wasm handles it without navigating.
        fn init(str: []const u8) @This() {
            if (std.mem.startsWith(u8, str, ui.raw_link_prefix)) {
                return .{ .a = str[ui.raw_link_prefix.len..] };
            }
            if (std.mem.startsWith(u8, str, ui.in_page_link_prefix)) {
                return .{ .a = str[ui.in_page_link_prefix.len..] };
            }
            if (std.mem.startsWith(u8, str, a_prefix)) {
                return .{ .a = str[a_prefix.len..] };
            }
            return .span;
        }

        fn writeOpenTag(self: @This(), alloc: std.mem.Allocator, out: *std.ArrayList(u8), id: usize, style_attr: []const u8) !void {
            var id_buf: [32]u8 = undefined;
            switch (self) {
                .span => {
                    try out.appendSlice(alloc, "<span class=\"clickable\" data-focus-id=\"");
                    try out.appendSlice(alloc, try std.fmt.bufPrint(&id_buf, "{d}", .{id}));
                    try out.appendSlice(alloc, "\"");
                    try out.appendSlice(alloc, style_attr);
                    try out.appendSlice(alloc, ">");
                },
                .a => |href| {
                    // tabindex=-1 keeps these out of the browser's tab order
                    try out.appendSlice(alloc, "<a class=\"clickable\" tabindex=\"-1\" data-focus-id=\"");
                    try out.appendSlice(alloc, try std.fmt.bufPrint(&id_buf, "{d}", .{id}));
                    try out.appendSlice(alloc, "\" href=\"");
                    try appendEscapedHtml(alloc, out, href);
                    try out.appendSlice(alloc, "\"");
                    try out.appendSlice(alloc, style_attr);
                    try out.appendSlice(alloc, ">");
                },
                .plain => {
                    try out.appendSlice(alloc, "<span");
                    try out.appendSlice(alloc, style_attr);
                    try out.appendSlice(alloc, ">");
                },
            }
        }

        fn closeTag(self: @This()) []const u8 {
            return switch (self) {
                .span, .plain => "</span>",
                .a => "</a>",
            };
        }
    };

    // the focusable owning each cell, among this panel's own (skipping any
    // that belong to a child scroll, whose cells are drawn in their own panel),
    // as one plus its index in focus.children, or 0 for none. claimed in focus
    // order, so the first focusable over a cell keeps it. looking every
    // focusable up for every cell is quadratic in a long list.
    const owners = try allocator.alloc(u32, grid.size.width * grid.size.height);
    defer allocator.free(owners);
    @memset(owners, 0);
    for (focus.children.keys(), focus.children.values(), 1..) |id, child, owner| {
        if (child.focus.mode != .all) continue;
        if (excluded.contains(id)) continue;
        const r = child.rect;
        for (@min(r.y, grid.size.height)..@min(r.y + r.size.height, grid.size.height)) |y| {
            for (@min(r.x, grid.size.width)..@min(r.x + r.size.width, grid.size.width)) |x| {
                const cell_owner = &owners[y * grid.size.width + x];
                if (cell_owner.* == 0) cell_owner.* = @intCast(owner);
            }
        }
    }

    // the cells are the volatile part of a panel. js replaces this one subtree
    // wholesale while retaining the panel's native controls and scroll shells.
    try output.appendSlice(allocator, "<div class=\"grid-cells\">");

    // emit this panel's grid as rows of text, coalescing adjacent cells that
    // share a focus id and style into one tag (a clickable span, a link, or a
    // plain styled span). cells under a child scroll keep only their background.
    // a cell's own link is an anchor nested in that tag.
    for (0..grid.size.height) |y| {
        var cur_owner: u32 = 0;
        var cur_style: Grid.Style = .{};
        var open_tag: ?CellTag = null;
        var open_link: ?[]const u8 = null;
        // a run of border runes, left out of text selection so copying framed
        // text skips its border. it nests inside the tag and link.
        var open_border = false;
        for (0..grid.size.width) |x| {
            const cell = (try grid.cell(x, y)).*;
            // a cell covered by a child scroll's viewport is drawn by that scroll's
            // own div, so blank its glyph and make it non-clickable here — but keep
            // its background, so the backdrop still shows through the scroll's
            // transparent div instead of a bare hole.
            const covered_by_scroll = blk: {
                for (direct.items) |id| {
                    const r = (focus.children.get(id) orelse continue).rect;
                    if (x >= r.x and y >= r.y and x < r.x + r.size.width and y < r.y + r.size.height) break :blk true;
                }
                break :blk false;
            };
            // the focusable owning the cell at (x, y); none for a covered cell.
            const owner = if (covered_by_scroll) 0 else owners[y * grid.size.width + x];
            const style: Grid.Style = if (covered_by_scroll) .{ .bg = cell.style.bg } else cell.style;
            const border = !covered_by_scroll and cell.rune >= 0x2500 and cell.rune <= 0x257f; // box drawing

            if (open_border and (!border or owner != cur_owner or !style.eql(cur_style))) {
                try output.appendSlice(allocator, "</span>");
                open_border = false;
            }

            if (owner != cur_owner or !style.eql(cur_style)) {
                if (open_link != null) try output.appendSlice(allocator, "</a>");
                open_link = null;
                if (open_tag) |t| try output.appendSlice(allocator, t.closeTag());

                var new_tag: ?CellTag = if (owner == 0) null else switch (focus.children.values()[owner - 1].focus.kind) {
                    .custom => |custom| CellTag.init(custom),
                    else => .span,
                };
                if (new_tag == null and !style.eql(.{})) new_tag = .plain;

                if (new_tag) |t| {
                    var style_buf: [192]u8 = undefined;
                    const id = if (owner == 0) 0 else focus.children.keys()[owner - 1];
                    try t.writeOpenTag(allocator, output, id, styleAttr(&style_buf, style));
                }

                open_tag = new_tag;
                cur_owner = owner;
                cur_style = style;
            }

            // an anchor can't nest in another, so a link tag's cells skip theirs
            const in_anchor = if (open_tag) |t| t == .a else false;
            const link = if (covered_by_scroll or in_anchor) null else webLink(grid.cellLink(cell));
            if (!sameLink(link, open_link)) {
                if (open_border) {
                    try output.appendSlice(allocator, "</span>");
                    open_border = false;
                }
                if (open_link != null) try output.appendSlice(allocator, "</a>");
                if (link) |url| {
                    try output.appendSlice(allocator, "<a class=\"cell-link\" tabindex=\"-1\" target=\"_blank\" rel=\"noopener noreferrer\" href=\"");
                    try appendEscapedHtml(allocator, output, url);
                    try output.appendSlice(allocator, "\">");
                }
                open_link = link;
            }
            if (border and !open_border) {
                try output.appendSlice(allocator, "<span class=\"b\">");
                open_border = true;
            }

            if (covered_by_scroll) {
                try appendEscapedHtml(allocator, output, " ");
            } else if (cell.continuation) {
                // the wide rune to the left was emitted 2ch wide, covering this column
            } else if (cell.rune != 0) {
                var encoded: [4]u8 = undefined;
                const encoded_len = try std.unicode.utf8Encode(cell.rune, &encoded);
                const rune_text = encoded[0..encoded_len];
                // a double-width rune is pinned inside a 2ch span so the
                // fallback glyph's advance width can't shift the rest of the row
                const wide = x + 1 < grid.size.width and (try grid.cell(x + 1, y)).continuation;
                if (wide) {
                    try output.appendSlice(allocator, "<span class=\"w2\">");
                    try appendEscapedHtml(allocator, output, rune_text);
                    try output.appendSlice(allocator, "</span>");
                } else {
                    try appendEscapedHtml(allocator, output, rune_text);
                }
            } else {
                try appendEscapedHtml(allocator, output, " ");
            }
        }
        if (open_border) try output.appendSlice(allocator, "</span>");
        if (open_link != null) try output.appendSlice(allocator, "</a>");
        if (open_tag) |t| try output.appendSlice(allocator, t.closeTag());
        try output.append(allocator, '\n');
    }
    try output.appendSlice(allocator, "</div>");

    // native controls live in their panel, beside the replaceable cells. their
    // stable keys let JS update layout without recreating their DOM nodes, and
    // being actual descendants of a scroll gives them native movement/clipping.
    try renderPanelControls(allocator, output, focus, session, root_focus, &excluded);

    // each child scroll becomes a natively-scrollable div positioned over its
    // viewport, holding its full content rendered recursively.
    for (direct.items) |id| {
        const child = focus.children.get(id) orelse continue;
        const info = child.focus.scroll orelse continue;
        const r = child.rect;
        // overflow only on the axes the widget scrolls; `auto` shows a bar only
        // when that axis actually overflows. the other axis is clipped (hidden),
        // matching how the terminal Scroll handles its non-scrolling axis.
        const overflow = switch (info.direction) {
            .vert => "overflow-x:hidden;overflow-y:auto",
            .horiz => "overflow-x:auto;overflow-y:hidden",
            .both => "overflow:auto",
        };
        // the id carries a content version so JS preserves the native scroll
        // position across re-renders of the same content but resets it when the
        // content is replaced — e.g. selecting a different commit. the widget's
        // scroll offset (in cells) rides along so JS can apply it when it has no
        // preserved position, letting a wasm-side scrollToRect (the files list
        // scrolling to its selected row on page load) reach the browser.
        var buf: [384]u8 = undefined;
        try output.appendSlice(allocator, try std.fmt.bufPrint(&buf, "<div class=\"scroll\" data-key=\"scroll:{d}\" data-scroll-id=\"{d}-{d}\" data-scroll-direction=\"{s}\" data-scroll-x=\"{d}\" data-scroll-y=\"{d}\" style=\"left:{d}ch;top:calc({d}*var(--row));width:{d}ch;height:calc({d}*var(--row));{s}\">", .{ id, id, child.focus.version, @tagName(info.direction), info.offset_x, info.offset_y, r.x, r.y, r.size.width, r.size.height, overflow }));
        // web-native scrolls always keep their content
        try renderPanel(allocator, output, child.focus, info.content orelse unreachable, session, root_focus);
        try output.appendSlice(allocator, "</div>");
    }
}

const form_prefix = "form:";
const form_id_prefix = "haxy-form-";

fn formAction(focus: *const Focus) ?[]const u8 {
    return switch (focus.kind) {
        .custom => |custom| if (std.mem.startsWith(u8, custom, form_prefix)) custom[form_prefix.len..] else null,
        else => null,
    };
}

// find the form ancestor of a flattened focus-tree child. html's `form`
// attribute then associates the control with that form without requiring the
// form and control to share a DOM parent.
fn formOwner(root_focus: *Focus, focus_id: usize) ?usize {
    var id = focus_id;
    while (root_focus.children.get(id)) |child| {
        const parent_id = child.parent_id;
        if (parent_id == root_focus.id) return if (formAction(root_focus) != null) root_focus.id else null;
        const parent = root_focus.children.get(parent_id) orelse return null;
        if (formAction(parent.focus) != null) return parent_id;
        id = parent_id;
    }
    return null;
}

fn appendFormAttribute(allocator: std.mem.Allocator, output: *std.ArrayList(u8), root_focus: *Focus, focus_id: usize) !void {
    const form_id = formOwner(root_focus, focus_id) orelse return;
    var buf: [64]u8 = undefined;
    try output.appendSlice(allocator, try std.fmt.bufPrint(&buf, " form=\"" ++ form_id_prefix ++ "{d}\"", .{form_id}));
}

fn renderPanelControls(
    allocator: std.mem.Allocator,
    output: *std.ArrayList(u8),
    focus: *Focus,
    session: *ui.Session,
    root_focus: *Focus,
    excluded: *const std.AutoHashMapUnmanaged(usize, void),
) !void {
    var iter = focus.children.iterator();
    while (iter.next()) |entry| {
        const id = entry.key_ptr.*;
        if (excluded.contains(id)) continue;
        const child = entry.value_ptr.*;
        const r = child.rect;

        if (r.size.width == 0 or r.size.height == 0) continue; // not laid out, rather than merely off-screen

        switch (child.focus.kind) {
            .text_input, .text_input_password, .text_area => {
                const ti = session.text_inputs.get(id) orelse continue;

                const inner_left = r.x + 1;
                const inner_top = r.y + 1;
                const inner_width = if (r.size.width > 2) r.size.width - 2 else 0;
                const preserve = !ti.options.read_only;

                if (child.focus.kind == .text_area) {
                    const value = try ti.text(allocator);
                    defer allocator.free(value);
                    var id_buf: [128]u8 = undefined;
                    try output.appendSlice(allocator, try std.fmt.bufPrint(&id_buf, "<textarea data-key=\"control:{d}\" data-focus-id=\"{d}\"", .{ id, id }));
                    if (preserve) try output.appendSlice(allocator, " data-preserve-value") else try output.appendSlice(allocator, " readonly");
                    if (!ti.options.wrap) try output.appendSlice(allocator, " wrap=\"off\"");
                    try appendFormAttribute(allocator, output, root_focus, id);
                    if (ti.options.name.len > 0) {
                        try output.appendSlice(allocator, " name=\"");
                        try appendEscapedHtml(allocator, output, ti.options.name);
                        try output.append(allocator, '"');
                    }
                    const inner_height = if (r.size.height > 2) r.size.height - 2 else 0;
                    var pos_buf: [192]u8 = undefined;
                    try output.appendSlice(allocator, try std.fmt.bufPrint(&pos_buf, " style=\"left:{d}ch;top:calc({d}*var(--row));width:{d}ch;height:calc({d}*var(--row))\">\n", .{ inner_left, inner_top, inner_width, inner_height }));
                    try appendEscapedHtml(allocator, output, value);
                    try output.appendSlice(allocator, "</textarea>");
                    continue;
                }

                var id_buf: [160]u8 = undefined;
                try output.appendSlice(allocator, try std.fmt.bufPrint(&id_buf, "<input type=\"{s}\" data-key=\"control:{d}\" data-focus-id=\"{d}\"", .{ if (child.focus.kind == .text_input_password) "password" else "text", id, id }));
                if (preserve) try output.appendSlice(allocator, " data-preserve-value") else try output.appendSlice(allocator, " readonly");
                if (session.search_actions.contains(id)) {
                    var form_buf: [64]u8 = undefined;
                    try output.appendSlice(allocator, try std.fmt.bufPrint(&form_buf, " form=\"" ++ form_id_prefix ++ "{d}\"", .{id}));
                } else try appendFormAttribute(allocator, output, root_focus, id);
                if (ti.options.name.len > 0) {
                    try output.appendSlice(allocator, " name=\"");
                    try appendEscapedHtml(allocator, output, ti.options.name);
                    try output.append(allocator, '"');
                }
                if (child.focus.kind != .text_input_password) {
                    const value = try ti.text(allocator);
                    defer allocator.free(value);
                    try output.appendSlice(allocator, " value=\"");
                    try appendEscapedHtml(allocator, output, value);
                    try output.append(allocator, '"');
                }
                var pos_buf: [128]u8 = undefined;
                try output.appendSlice(allocator, try std.fmt.bufPrint(&pos_buf, " style=\"left:{d}ch;top:calc({d}*var(--row));width:{d}ch;height:var(--row)\">", .{ inner_left, inner_top, inner_width }));
            },
            .custom => |custom| {
                if (std.mem.eql(u8, custom, "submit") or std.mem.startsWith(u8, custom, ui.submit_action_prefix)) {
                    if (formOwner(root_focus, id) == null) continue;
                    var id_buf: [128]u8 = undefined;
                    try output.appendSlice(allocator, try std.fmt.bufPrint(&id_buf, "<button type=\"submit\" data-key=\"control:{d}\" data-focus-id=\"{d}\"", .{ id, id }));
                    try appendFormAttribute(allocator, output, root_focus, id);
                    if (std.mem.startsWith(u8, custom, ui.submit_action_prefix)) {
                        try output.appendSlice(allocator, " formaction=\"");
                        try appendEscapedHtml(allocator, output, custom[ui.submit_action_prefix.len..]);
                        try output.append(allocator, '"');
                    }
                    var pos_buf: [192]u8 = undefined;
                    try output.appendSlice(allocator, try std.fmt.bufPrint(&pos_buf, " style=\"left:{d}ch;top:calc({d}*var(--row));width:{d}ch;height:calc({d}*var(--row))\"></button>", .{ r.x, r.y, r.size.width, r.size.height }));
                } else if (std.mem.startsWith(u8, custom, ui.radio_prefix)) {
                    // an invisible native radio over the option, checked when the option is its row's selection
                    const field = custom[ui.radio_prefix.len..];
                    const separator = std.mem.indexOfScalar(u8, field, '=') orelse continue;
                    const row = root_focus.children.get(child.parent_id) orelse continue;
                    var id_buf: [128]u8 = undefined;
                    try output.appendSlice(allocator, try std.fmt.bufPrint(&id_buf, "<input type=\"radio\" data-key=\"control:{d}\" data-focus-id=\"{d}\"", .{ id, id }));
                    try appendFormAttribute(allocator, output, root_focus, id);
                    try output.appendSlice(allocator, " name=\"");
                    try appendEscapedHtml(allocator, output, field[0..separator]);
                    try output.appendSlice(allocator, "\" value=\"");
                    try appendEscapedHtml(allocator, output, field[separator + 1 ..]);
                    try output.append(allocator, '"');
                    if (row.focus.child_id == id) try output.appendSlice(allocator, " checked");
                    var pos_buf: [192]u8 = undefined;
                    try output.appendSlice(allocator, try std.fmt.bufPrint(&pos_buf, " style=\"opacity:0;left:{d}ch;top:calc({d}*var(--row));width:{d}ch;height:calc({d}*var(--row))\">", .{ r.x, r.y, r.size.width, r.size.height }));
                } else if (std.mem.startsWith(u8, custom, ui.file_input_prefix)) {
                    try output.appendSlice(allocator, "<input type=\"file\" data-preserve-value data-action=\"");
                    try appendEscapedHtml(allocator, output, custom[ui.file_input_prefix.len..]);
                    var id_buf: [224]u8 = undefined;
                    try output.appendSlice(allocator, try std.fmt.bufPrint(&id_buf, "\" data-key=\"control:{d}\" data-focus-id=\"{d}\" style=\"opacity:0;left:{d}ch;top:calc({d}*var(--row));width:{d}ch;height:calc({d}*var(--row))\">", .{ id, id, r.x, r.y, r.size.width, r.size.height }));
                }
            },
            else => {},
        }
    }
}

// emit hidden form owners beside the rendered panels. their controls point
// back here with the standard HTML `form` attribute.
fn renderForms(allocator: std.mem.Allocator, output: *std.ArrayList(u8), root_focus: *Focus, session: *ui.Session) !void {
    // the focus child map preserves insertion order, which matches the order
    // widgets were added in code
    var iter = root_focus.children.iterator();
    while (iter.next()) |entry| {
        const child = entry.value_ptr.*;
        const action_url = formAction(child.focus) orelse continue;

        try output.appendSlice(allocator, "<form hidden data-key=\"form:");
        var id_buf: [96]u8 = undefined;
        try output.appendSlice(allocator, try std.fmt.bufPrint(&id_buf, "{d}\" id=\"" ++ form_id_prefix ++ "{d}\" action=\"", .{ entry.key_ptr.*, entry.key_ptr.* }));
        try appendEscapedHtml(allocator, output, action_url);
        try output.appendSlice(allocator, "\" method=\"post\"></form>");
    }
    // a search box's own form, which posts its text to the page it searches.
    // only browsers without js parse noscript, so with js the box has no form
    // and the TUI handles its keys.
    var search_iter = session.search_actions.iterator();
    while (search_iter.next()) |entry| {
        var id_buf: [96]u8 = undefined;
        try output.appendSlice(allocator, try std.fmt.bufPrint(&id_buf, "<noscript data-key=\"search:{d}\"><form id=\"" ++ form_id_prefix ++ "{d}\" action=\"", .{ entry.key_ptr.*, entry.key_ptr.* }));
        try appendEscapedHtml(allocator, output, entry.value_ptr.*);
        try output.appendSlice(allocator, "/search\" method=\"post\"></form></noscript>");
    }
}

// the 16 ansi colors as the browser shows them (ghostty's belafonte day,
// with a darker red and a dark teal for green and cyan so they read well)
const ansi_palette = [16]Grid.Color.Rgb{
    .{ .r = 0x20, .g = 0x11, .b = 0x1b }, .{ .r = 0xa5, .g = 0x0e, .b = 0x0c }, .{ .r = 0x1f, .g = 0x55, .b = 0x66 }, .{ .r = 0xd0, .g = 0x8b, .b = 0x30 },
    .{ .r = 0x42, .g = 0x6a, .b = 0x79 }, .{ .r = 0x97, .g = 0x52, .b = 0x2c }, .{ .r = 0x1f, .g = 0x55, .b = 0x66 }, .{ .r = 0x96, .g = 0x8c, .b = 0x83 },
    .{ .r = 0x5e, .g = 0x52, .b = 0x52 }, .{ .r = 0xbe, .g = 0x10, .b = 0x0e }, .{ .r = 0x85, .g = 0x81, .b = 0x62 }, .{ .r = 0xd0, .g = 0x8b, .b = 0x30 },
    .{ .r = 0x42, .g = 0x6a, .b = 0x79 }, .{ .r = 0x97, .g = 0x52, .b = 0x2c }, .{ .r = 0x98, .g = 0x9a, .b = 0x9c }, .{ .r = 0xd5, .g = 0xcc, .b = 0xba },
};

// resolve any color to rgb: palette colors through the ansi table and the
// xterm 256-color layout (16 ansi, a 6x6x6 cube, then 24 grays)
fn colorRgb(color: Grid.Color) Grid.Color.Rgb {
    const n: u8 = @truncate(color.value);
    return switch (color.kind) {
        .none => unreachable,
        .rgb => color.toRgb(),
        .ansi => ansi_palette[n],
        .indexed => if (n < 16)
            ansi_palette[n]
        else if (n < 232) blk: {
            const levels = [6]u8{ 0, 0x5f, 0x87, 0xaf, 0xd7, 0xff };
            const i = n - 16;
            break :blk .{ .r = levels[i / 36], .g = levels[(i / 6) % 6], .b = levels[i % 6] };
        } else blk: {
            const v: u8 = 8 + (n - 232) * 10;
            break :blk .{ .r = v, .g = v, .b = v };
        },
    };
}

// builds an HTML ` style="color:…;background-color:…"` attribute from a
// cell's style into `buf`, omitting whichever color is unset. an inverted
// cell swaps the two, falling back to the page's --fg/--bg variables for
// whichever side is unset. text attributes follow the colors. returns an
// empty slice when nothing is set.
fn styleAttr(buf: []u8, style: Grid.Style) []const u8 {
    if (style.eql(.{})) return buf[0..0];
    const prefix = " style=\"";
    @memcpy(buf[0..prefix.len], prefix);
    var i: usize = prefix.len;
    const inverted = style.inverted;
    i = cssColor(buf, i, "color", if (inverted) style.bg else style.fg, if (inverted) "var(--bg)" else null) orelse return buf[0..0];
    i = cssColor(buf, i, "background-color", if (inverted) style.fg else style.bg, if (inverted) "var(--fg)" else null) orelse return buf[0..0];
    const decoration: []const u8 = if (style.underline and style.strikethrough)
        "text-decoration:underline line-through;"
    else if (style.underline)
        "text-decoration:underline;"
    else if (style.strikethrough)
        "text-decoration:line-through;"
    else
        "";
    const attributes = std.fmt.bufPrint(buf[i..], "{s}{s}{s}{s}", .{
        if (style.bold) "font-weight:bold;" else "",
        if (style.italic) "font-style:italic;" else "",
        decoration,
        if (style.dim) "opacity:.6;" else "",
    }) catch return buf[0..0];
    i += attributes.len;
    if (i >= buf.len) return buf[0..0];
    buf[i] = '"';
    return buf[0 .. i + 1];
}

// append `prop:value;` at buf[i..] for the color, or for the fallback when
// the color is unset (nothing when both are). returns the new end, or null
// when it doesn't fit.
fn cssColor(buf: []u8, i: usize, prop: []const u8, color: Grid.Color, fallback: ?[]const u8) ?usize {
    const s = if (color.kind != .none) blk: {
        const v = colorRgb(color);
        break :blk std.fmt.bufPrint(buf[i..], "{s}:#{x:0>2}{x:0>2}{x:0>2};", .{ prop, v.r, v.g, v.b }) catch return null;
    } else if (fallback) |f|
        std.fmt.bufPrint(buf[i..], "{s}:{s};", .{ prop, f }) catch return null
    else
        return i;
    return i + s.len;
}

// a cell's link as an href, when it's a web or mail url. a page path stays
// out of the html so crawlers can't follow it; wasm follows it on click.
fn webLink(link: ?[]const u8) ?[]const u8 {
    const url = link orelse return null;
    for ([_][]const u8{ "http://", "https://", "mailto:" }) |scheme| {
        if (std.ascii.startsWithIgnoreCase(url, scheme)) return url;
    }
    return null;
}

fn sameLink(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |x| return if (b) |y| std.mem.eql(u8, x, y) else false;
    return b == null;
}

// writes the escaped title: the site name, then the user, repo or fork the page shows
fn appendTitle(allocator: std.mem.Allocator, out: *std.ArrayList(u8), page: *const ui.Page) !void {
    const owner: []const u8, const name: []const u8 = switch (page.*) {
        .user => |*user| .{ "", user.user.name },
        .repo => |*repo| .{ repo.header.owner_name, repo.header.name },
        .fork => |*fork_page| .{ fork_page.header.forker_name, fork_page.header.name },
        .home, .not_found => .{ "", "" },
    };
    try appendEscapedHtml(allocator, out, frontend.site_name);
    if (name.len > 0) try out.append(allocator, ' ');
    if (owner.len > 0) {
        try appendEscapedHtml(allocator, out, owner);
        try out.append(allocator, ':');
    }
    try appendEscapedHtml(allocator, out, name);
}

fn appendEscapedHtml(allocator: std.mem.Allocator, out: *std.ArrayList(u8), input: []const u8) !void {
    for (input) |ch| {
        switch (ch) {
            '&' => try out.appendSlice(allocator, "&amp;"),
            '<' => try out.appendSlice(allocator, "&lt;"),
            '>' => try out.appendSlice(allocator, "&gt;"),
            '"' => try out.appendSlice(allocator, "&quot;"),
            '\'' => try out.appendSlice(allocator, "&#39;"),
            else => try out.append(allocator, ch),
        }
    }
}

// --- helpers --------------------------------------------------------------

fn getHeader(request: *std.http.Server.Request, name: []const u8) ?[]const u8 {
    var iter = request.iterateHeaders();
    while (iter.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

// any website can post a form here, and local mode has no cookies to stop it.
// only browsers send an origin, which never holds a default port or a path.
fn isSameOrigin(request: *std.http.Server.Request) bool {
    const origin = getHeader(request, "origin") orelse return true;
    const host = getHeader(request, "host") orelse return false;
    const scheme_end = std.mem.indexOf(u8, origin, "://") orelse return false;
    return std.ascii.eqlIgnoreCase(origin[scheme_end + "://".len ..], host);
}

fn getCookieValue(request: *std.http.Server.Request, name: []const u8) ?[]const u8 {
    var iter = request.iterateHeaders();
    while (iter.next()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "cookie")) continue;
        var pairs = std.mem.splitScalar(u8, header.value, ';');
        while (pairs.next()) |pair| {
            const trimmed = std.mem.trim(u8, pair, " \t");
            const eq = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
            if (std.mem.eql(u8, trimmed[0..eq], name)) {
                return trimmed[eq + 1 ..];
            }
        }
    }
    return null;
}

fn parseFormField(allocator: std.mem.Allocator, body: []const u8, key: []const u8) !?[]u8 {
    var iter = std.mem.splitScalar(u8, body, '&');
    while (iter.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..eq], key)) {
            return try decodeFormValue(allocator, pair[eq + 1 ..]);
        }
    }
    return null;
}

// the go-import tag pointing an import path under owner/name or owner:name at
// that repo's http clone url. it answers whether or not the repo exists, so a
// private repo's existence stays hidden.
fn serveGoImport(request: *std.http.Server.Request, allocator: std.mem.Allocator, web_url: []const u8, path: []const u8) !void {
    var segments = std.mem.tokenizeScalar(u8, path, '/');
    const first = segments.next() orelse "";
    // go rejects the colon form today, but answer it in case that changes
    const colon = std.mem.indexOfScalar(u8, first, ':');
    const owner = if (colon) |i| first[0..i] else first;
    const name = if (colon) |i| first[i + 1 ..] else segments.next() orelse "";
    const separator: u8 = if (colon != null) ':' else '/';
    const valid = blk: {
        evt.User.validateName(owner) catch break :blk false;
        evt.Repo.validateName(name) catch break :blk false;
        break :blk true;
    };
    if (!valid) {
        try request.respond("not found", .{
            .status = .not_found,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain" }},
        });
        return;
    }

    // an import path starts with the host, without the scheme
    const import_host = if (std.mem.indexOf(u8, web_url, "://")) |i| web_url[i + 3 ..] else web_url;
    const body = try std.fmt.allocPrint(allocator, "<!doctype html><meta name=\"go-import\" content=\"{s}/{s}{c}{s} git {s}/{s}:{s}\">\n", .{ import_host, owner, separator, name, web_url, owner, name });
    defer allocator.free(body);
    try request.respond(body, .{
        .extra_headers = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }},
    });
}

fn readFormBody(request: *std.http.Server.Request, allocator: std.mem.Allocator) ![]u8 {
    var buffer: [256]u8 = undefined;
    return request.readerExpectNone(&buffer).allocRemaining(allocator, .limited(65536));
}

fn decodeFormValue(allocator: std.mem.Allocator, encoded: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < encoded.len) : (i += 1) {
        switch (encoded[i]) {
            '+' => try out.append(allocator, ' '),
            '%' => {
                if (i + 2 >= encoded.len) return error.InvalidPercentEncoding;
                const hi = std.fmt.charToDigit(encoded[i + 1], 16) catch return error.InvalidPercentEncoding;
                const lo = std.fmt.charToDigit(encoded[i + 2], 16) catch return error.InvalidPercentEncoding;
                try out.append(allocator, hi * 16 + lo);
                i += 2;
            },
            else => try out.append(allocator, encoded[i]),
        }
    }
    return try out.toOwnedSlice(allocator);
}

// disk-backed web session store. each login mints a random, opaque token
// (not the user's id) that is stored as a file named by the token hex, whose
// contents are the raw user_id bytes. authenticating a request is a lookup of
// the cookie's token; logout deletes the file, revoking the session. there is
// deliberately no expiry — a session lives until logout. form failures use
// files in the flash subdirectory that the redirected GET consumes. the
// directory is cleared whenever the server starts.
pub const SessionStore = struct {
    io: std.Io,
    dir: std.Io.Dir,
    flash_dir: std.Io.Dir,
    auto_login: ?[token_hex_len]u8,

    pub const token_hex_len = evt.event_id_size * 2;

    pub fn init(io: std.Io, data_dir: std.Io.Dir) !SessionStore {
        try data_dir.createDirPath(io, "sessions");
        const dir = try data_dir.openDir(io, "sessions", .{});
        errdefer dir.close(io);
        try dir.deleteTree(io, "flash");
        try dir.createDirPath(io, "flash");
        const flash_dir = try dir.openDir(io, "flash", .{});
        errdefer flash_dir.close(io);
        const auto_login = blk: {
            const file = dir.openFile(io, auto_login_name, .{ .mode = .read_only }) catch break :blk null;
            defer file.close(io);
            var token: [token_hex_len]u8 = undefined;
            var storage: [token_hex_len]u8 = undefined;
            var reader = file.reader(io, &storage);
            reader.interface.readSliceAll(&token) catch break :blk null;
            break :blk token;
        };
        return .{ .io = io, .dir = dir, .flash_dir = flash_dir, .auto_login = auto_login };
    }

    pub fn deinit(self: SessionStore) void {
        self.flash_dir.close(self.io);
        self.dir.close(self.io);
    }

    // mint a new session for user_id, returning the token hex to set as the
    // cookie value.
    pub fn create(self: SessionStore, user_id: *const [evt.event_id_size]u8) ![token_hex_len]u8 {
        var token: [evt.event_id_size]u8 = undefined;
        self.io.random(&token);
        const token_hex = std.fmt.bytesToHex(token, .lower);
        const file = try self.dir.createFile(self.io, &token_hex, .{});
        defer file.close(self.io);
        try file.writeStreamingAll(self.io, user_id);
        return token_hex;
    }

    fn createFlash(self: SessionStore, allocator: std.mem.Allocator, value: ui.Session.FormFeedback) ![token_hex_len]u8 {
        var token: [evt.event_id_size]u8 = undefined;
        self.io.random(&token);
        const token_hex = std.fmt.bytesToHex(token, .lower);
        const file = try self.flash_dir.createFile(self.io, &token_hex, .{});
        errdefer self.flash_dir.deleteFile(self.io, &token_hex) catch {};
        defer file.close(self.io);

        var json: std.Io.Writer.Allocating = .init(allocator);
        defer json.deinit();
        try std.json.Stringify.value(value, .{}, &json.writer);
        try file.writeStreamingAll(self.io, json.written());
        return token_hex;
    }

    fn takeFlash(self: SessionStore, allocator: std.mem.Allocator, token_hex: []const u8) ?ui.Session.FormFeedback {
        if (!isToken(token_hex)) return null;
        const file = self.flash_dir.openFile(self.io, token_hex, .{ .mode = .read_only }) catch return null;
        defer self.flash_dir.deleteFile(self.io, token_hex) catch {};
        defer file.close(self.io);

        var storage: [4096]u8 = undefined;
        var reader = file.reader(self.io, &storage);
        const bytes = reader.interface.allocRemaining(allocator, .limited(512 * 1024)) catch return null;
        return std.json.parseFromSliceLeaky(ui.Session.FormFeedback, allocator, bytes, .{}) catch null;
    }

    // resolve a cookie's token to its user_id. returns false (logged out) for a
    // missing, malformed, or unknown token.
    pub fn lookup(self: SessionStore, token_hex: []const u8, out: *[evt.event_id_size]u8) bool {
        if (!isToken(token_hex)) return false;
        const file = self.dir.openFile(self.io, token_hex, .{ .mode = .read_only }) catch return false;
        defer file.close(self.io);
        var storage: [evt.event_id_size]u8 = undefined;
        var file_reader = file.reader(self.io, &storage);
        file_reader.interface.readSliceAll(out) catch return false;
        return true;
    }

    // revoke a session. a no-op for a missing or malformed token.
    pub fn remove(self: SessionStore, token_hex: []const u8) void {
        if (!isToken(token_hex)) return;
        self.dir.deleteFile(self.io, token_hex) catch {};
    }

    // leave `token_hex`'s session for visitors arriving without one. only the
    // `try` fixture writes one. the name can't collide with a session token.
    pub fn offerAutoLogin(self: SessionStore, token_hex: *const [token_hex_len]u8) !void {
        const file = try self.dir.createFile(self.io, auto_login_name, .{});
        defer file.close(self.io);
        try file.writeStreamingAll(self.io, token_hex);
    }

    pub fn autoLogin(self: SessionStore, out: *[token_hex_len]u8) bool {
        out.* = self.auto_login orelse return false;
        return true;
    }

    const auto_login_name = "auto-login";

    // a token is exactly token_hex_len hex chars. validating before using the
    // value as a path keeps attacker-supplied cookies from escaping the
    // sessions dir (e.g. via "/" or ".." bytes).
    fn isToken(token_hex: []const u8) bool {
        if (token_hex.len != token_hex_len) return false;
        for (token_hex) |c| if (!std.ascii.isHex(c)) return false;
        return true;
    }
};
