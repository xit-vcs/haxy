const std = @import("std");
const builtin = @import("builtin");
const xit = @import("xit");
const rp = xit.repo;
const rf = xit.ref;
const hash = xit.hash;
const xitui = xit.xitui;
const term = xitui.terminal;
const wgt = xitui.widget;
const layout = xitui.layout;
const Key = xitui.input.Key;
const Grid = xitui.grid.Grid;
const Focus = xitui.focus.Focus;
// the random page art and the not-found page's fixed art. wasm receives its art
// from the server, so it links none.
const ansi_art = if (builtin.target.cpu.arch == .wasm32) struct {
    const art: []const []const u8 = &.{};
    const not_found: []const u8 = "";
} else @import("ansi_art");
const evt = @import("./event.zig");
const inp = @import("./ui/input.zig");
const serve_common = @import("./serve_common.zig");

pub const timestamp = @import("./ui/timestamp.zig");

pub const Home = @import("./ui/Home.zig");
pub const User = @import("./ui/User.zig");
pub const Repo = @import("./ui/Repo.zig");
pub const Fork = @import("./ui/Fork.zig");
pub const Title = @import("./ui/Title.zig");
pub const SubTitle = @import("./ui/SubTitle.zig");
pub const Quit = @import("./ui/Quit.zig");
pub const Unauthorized = @import("./ui/Unauthorized.zig");
pub const NotFound = @import("./ui/NotFound.zig");
pub const NewRepo = @import("./ui/NewRepo.zig");
pub const NewUser = @import("./ui/NewUser.zig");
pub const UserSettings = @import("./ui/UserSettings.zig");
pub const UserKeys = @import("./ui/UserKeys.zig");
pub const UserNotifications = @import("./ui/UserNotifications.zig");
pub const UserLogin = @import("./ui/UserLogin.zig");
pub const Delete = @import("./ui/Delete.zig");
pub const widget = @import("./ui/widget.zig");
pub const Widget = widget.Widget;

pub const clipped_bottom_label_max_len = 10 * 4;

pub fn clippedBottomLabel(buffer: []u8, text: []const u8) ![]const u8 {
    var iter = (try std.unicode.Utf8View.init(text)).iterator();
    var end: usize = 0;
    var clipped_end: usize = 0;
    for (0..10) |i| {
        const codepoint = iter.nextCodepointSlice() orelse break;
        end += codepoint.len;
        if (i == 7) clipped_end = end;
    }
    const clipped = iter.nextCodepointSlice() != null;
    return try std.fmt.bufPrint(buffer, "{s}{s}", .{ text[0..if (clipped) clipped_end else end], if (clipped) ".." else "" });
}

// `text` as a label with its padding, clipped from the start with ".." to fit
// `max_width` columns
pub fn startClippedLabel(allocator: std.mem.Allocator, text: []const u8, max_width: usize) ![]const u8 {
    var width = try xitui.width.displayWidth(text);
    if (width <= max_width) return allocator.print(" {s} ", .{text});

    const ellipsis = "..";
    var iter = (try std.unicode.Utf8View.init(text)).iterator();
    var start: usize = 0;
    while (width > max_width - ellipsis.len) {
        const slice = iter.nextCodepointSlice() orelse break;
        width -= xitui.width.cellWidth(try std.unicode.utf8Decode(slice));
        start += slice.len;
    }
    return allocator.print(" " ++ ellipsis ++ "{s} ", .{text[start..]});
}

pub const detail_preview_lines = 50;

pub fn detailPreviewEnd(text: []const u8) ?usize {
    var lines: usize = 1;
    for (text, 0..) |byte, i| {
        if (byte != '\n') continue;
        if (lines == detail_preview_lines and i + 1 < text.len) return i;
        lines += 1;
    }
    return null;
}

pub const PageKind = enum {
    home,
    user,
    repo,
    fork,
    not_found,
};

pub const Page = union(PageKind) {
    home: Home,
    user: User,
    repo: Repo,
    fork: Fork,
    not_found,

    pub fn init(arena: *std.heap.ArenaAllocator, session: *Session, route: RoutablePage) !Page {
        // the repo page can build without a moment in local mode; the home and
        // user pages always read from the admin db.
        return switch (route.parent()) {
            .home => .{ .home = try Home.init(arena, session, session.haxy_moment orelse return error.NoMoment, switch (route) {
                .home_users => |u| u,
                else => .{},
            }, route.userTab()) },
            .user => blk: {
                const haxy_moment = session.haxy_moment orelse return error.NoMoment;
                break :blk switch (route) {
                    .user_repos => |u| .{ .user = try User.init(arena, session, haxy_moment, u.name, u.start, u.search.slice(), 0, .{}) },
                    .user_forks => |u| .{ .user = try User.init(arena, session, haxy_moment, u.name, 0, "", u.start, .{}) },
                    .user_repo_new, .user_user_new => |name| .{ .user = try User.init(arena, session, haxy_moment, name, 0, "", 0, .{}) },
                    .user_user => |u| .{ .user = try User.init(arena, session, haxy_moment, u.name, 0, "", 0, u.tab) },
                    else => return error.UnexpectedRoute,
                };
            },
            .repo => switch (route) {
                .repo_files, .repo_commits, .repo_diff, .repo_refs, .repo_issues, .repo_patches, .repo_discussions, .repo_events, .repo_undo, .repo_settings, .repo_members, .repo_branches, .repo_delete, .repo_repo_new, .repo_user_new, .repo_user => .{ .repo = try Repo.init(arena, session, route) },
                else => return error.UnexpectedRoute,
            },
            .fork => switch (route) {
                .fork_patch, .fork_diff, .fork_files, .fork_commits, .fork_delete, .fork_repo_new, .fork_user_new, .fork_user => .{ .fork = try Fork.init(arena, session, route) },
                else => return error.UnexpectedRoute,
            },
            .not_found => .not_found,
        };
    }
};

// what the server hands to the client (and what main_wasm parses on _start).
// keeps Page free of any per-request session state.
pub const Snapshot = struct {
    page: Page,
    session: Session.Data = .{},
};

// a top-level "page" the user can navigate to. the user_* variants are the
// tabs of a user page; they each carry the user's name and all map to the
// .user parent page, so switching between them stays on that page (and just
// updates the url) rather than navigating away.
pub const RoutablePage = union(enum) {
    home_about,
    home_users: HomeUsersRoute,
    home_repo_new,
    home_user_new,
    home_user: UserTab,
    user_repos: struct {
        name: Array(evt.User.name_max_len),
        start: usize = 0,
        // the url-encoded name prefix the list is narrowed to ("" = none)
        search: Array(search_route_max_len) = .{},
    },
    user_forks: struct { name: Array(evt.User.name_max_len), start: usize = 0 },
    user_repo_new: Array(evt.User.name_max_len),
    user_user_new: Array(evt.User.name_max_len),
    user_user: struct { name: Array(evt.User.name_max_len), tab: UserTab = .{} },
    repo_files: RepoFilesRoute,
    repo_commits: RepoCommitsRoute,
    repo_diff: RepoDiffRoute,
    repo_refs: struct {
        name: Array(repo_route_max_len),
        kind: RefKind = .branch,
        // the url-encoded ref name `kind`'s column windows from ("" = the
        // first window; the other column always shows its first window).
        from: Array(ref_route_max_len) = .{},
        // the url-encoded prefix both columns are narrowed to ("" = none)
        search: Array(search_route_max_len) = .{},
    },
    repo_issues: struct {
        name: Array(repo_route_max_len),
        // the query the list is filtered to, url-encoded ("" = unfiltered).
        search: Array(search_route_max_len) = .{},
        // the issue the route names: the list's window root, or the issue the
        // edit/description/resolve view shows.
        selected: Array(evt.event_id_size * 2) = .{},
        // the resolve view's comma-separated list of fields prefilled from
        // their side of the conflict.
        theirs: Array(theirs_route_max_len) = .{},
        // the view the url names; a route with `selected` derives its view
        // from that issue's status instead.
        view: IssuesView = .open,
        // the selected issue's comment window (0 = the first window).
        comments_start: usize = 0,
        // the comment shown in the detail pane (empty = the issue thread).
        comment: Array(evt.event_id_size * 2) = .{},
        // the attachment a remove view confirms (empty = the issue or comment).
        attachment: Array(evt.event_id_size * 2) = .{},
        // whether `selected` only roots the list window, leaving that issue closed
        start: bool = false,
    },
    repo_patches: struct {
        name: Array(repo_route_max_len),
        search: Array(search_route_max_len) = .{},
        selected: Array(evt.event_id_size * 2) = .{},
        theirs: Array(theirs_route_max_len) = .{},
        view: PatchesView = .open,
        comments_start: usize = 0,
        comment: Array(evt.event_id_size * 2) = .{},
        attachment: Array(evt.event_id_size * 2) = .{},
        start: bool = false,
    },
    repo_discussions: struct {
        name: Array(repo_route_max_len),
        search: Array(search_route_max_len) = .{},
        selected: Array(evt.event_id_size * 2) = .{},
        view: DiscussionsView = .recent,
        comments_start: usize = 0,
        comment: Array(evt.event_id_size * 2) = .{},
        attachment: Array(evt.event_id_size * 2) = .{},
        start: bool = false,
    },
    repo_events: RepoEventsRoute,
    repo_undo: RepoUndoRoute,
    repo_repo_new: Array(repo_route_max_len),
    repo_user_new: Array(repo_route_max_len),
    repo_settings: Array(repo_route_max_len),
    repo_members: RepoMembersRoute,
    repo_branches: RepoBranchesRoute,
    repo_delete: Array(repo_route_max_len),
    repo_user: struct { name: Array(repo_route_max_len), tab: UserTab = .{} },
    fork_patch: ForkRoute,
    fork_diff: ForkDiffRoute,
    fork_files: ForkFilesRoute,
    fork_commits: ForkCommitsRoute,
    fork_delete: ForkRoute,
    fork_repo_new: ForkRoute,
    fork_user_new: ForkRoute,
    fork_user: struct { fork: ForkRoute, tab: UserTab = .{} },
    not_found,

    pub const default: RoutablePage = .home_about;

    pub const RefKind = enum { branch, tag };

    pub const IssuesView = enum { open, closed, labels, new, edit, description, new_comment, edit_comment, remove, conflicts, resolve };

    pub const PatchesView = enum { open, closed, merged, labels, new, drafts, edit, publish, merge, description, new_comment, edit_comment, remove, conflicts, resolve };

    pub const DiscussionsView = enum { recent, labels, new, edit, description, new_comment, edit_comment, remove };

    pub const EventsView = enum { active, removed };

    pub const UserView = enum { notifications, settings, keys, delete };

    // the user tab's sub tab and the notifications window it shows
    pub const UserTab = struct {
        view: UserView = .notifications,
        start: usize = 0,
        // the fingerprint of the ssh key a keys route acts on ("" = none)
        key: Array(evt.User.fingerprint_len) = .{},
        // the confirmation of removing `key`
        remove_key: bool = false,

        pub fn eql(a: UserTab, b: UserTab) bool {
            return a.view == b.view and a.start == b.start and std.mem.eql(u8, a.key.slice(), b.key.slice()) and a.remove_key == b.remove_key;
        }
    };

    pub const RefOrOid = enum {
        branch,
        tag,
        object,
    };

    // the "key:value" segments of a url tail, collected in any order
    const Params = struct {
        const ParamKey = enum { start, line, branch, tag, object, base, patchrev, theirs, find, search, from, moment, merge, user, key, attachment };

        // a branch:/tag:/object: param; the value stays url-encoded
        const RefParam = struct { kind: RefOrOid, value: []const u8 };

        values: std.enums.EnumArray(ParamKey, ?[]const u8) = .initFill(null),

        // consume the leading "key:value" segments, stopping at the first
        // segment that isn't one
        fn scanPairs(self: *Params, segments: *std.mem.SplitIterator(u8, .scalar)) error{BadUrl}!void {
            while (segments.peek()) |seg| {
                const colon = std.mem.indexOfScalar(u8, seg, ':') orelse return;
                const key = std.meta.stringToEnum(ParamKey, seg[0..colon]) orelse return;
                const value = seg[colon + 1 ..];
                if (value.len == 0) return error.BadUrl;
                if (self.values.get(key) != null) return error.BadUrl;
                self.values.set(key, value);
                _ = segments.next();
            }
        }

        // consume every remaining segment: pairs plus at most one bare word,
        // which is returned
        fn scanTail(self: *Params, segments: *std.mem.SplitIterator(u8, .scalar)) error{BadUrl}!?[]const u8 {
            var word: ?[]const u8 = null;
            while (true) {
                try self.scanPairs(segments);
                const seg = segments.next() orelse return word;
                if (seg.len == 0 or word != null) return error.BadUrl;
                word = seg;
            }
        }

        // true when every set param is one of `allowed`
        fn only(self: Params, allowed: []const ParamKey) bool {
            for (std.enums.values(ParamKey)) |key| {
                if (self.values.get(key) == null) continue;
                if (std.mem.indexOfScalar(ParamKey, allowed, key) == null) return false;
            }
            return true;
        }

        // the "start:<n>" window param (0 when absent), null when malformed
        fn start(self: Params) ?usize {
            const value = self.values.get(.start) orelse return 0;
            return std.fmt.parseInt(usize, value, 10) catch null;
        }

        // the "moment:<n>" event filter, null when absent
        fn moment(self: Params) error{BadUrl}!?u64 {
            const value = self.values.get(.moment) orelse return null;
            return std.fmt.parseInt(u64, value, 10) catch error.BadUrl;
        }

        // the "line:<n>" first-line param (0 when absent), null when malformed
        fn line(self: Params) ?usize {
            const value = self.values.get(.line) orelse return 0;
            return std.fmt.parseInt(usize, value, 10) catch null;
        }

        // the single branch:/tag:/object: param, null when none is set
        fn ref(self: Params) error{BadUrl}!?RefParam {
            var result: ?RefParam = null;
            inline for (@typeInfo(RefOrOid).@"enum".field_names) |name| {
                if (self.values.get(@field(ParamKey, name))) |value| {
                    if (result != null) return error.BadUrl;
                    result = .{ .kind = @field(RefOrOid, name), .value = value };
                }
            }
            return result;
        }
    };

    pub const HomeUsersRoute = struct {
        start: usize = 0,
        // the url-encoded name prefix the list is narrowed to ("" = none)
        search: Array(search_route_max_len) = .{},
    };

    const home_segment = "home";
    const files_seg = "files";
    // serves a file's bytes rather than a page
    const raw_seg = "raw";
    const tar_seg = "tar";
    // a files route whose file shows each line's commit
    const blame_seg = "blame";
    const commits_seg = "commits";
    // ends a commits route naming its commit's full message
    const message_seg = "message";
    // the `Params` key spellings the url emitters use
    const start_seg = @tagName(Params.ParamKey.start) ++ ":";
    const line_seg = @tagName(Params.ParamKey.line) ++ ":";
    const find_seg = @tagName(Params.ParamKey.find) ++ ":";
    const search_seg = @tagName(Params.ParamKey.search) ++ ":";
    const from_seg = @tagName(Params.ParamKey.from) ++ ":";
    const base_seg = @tagName(Params.ParamKey.base) ++ ":";
    const merge_seg = @tagName(Params.ParamKey.merge) ++ ":";
    const theirs_seg = @tagName(Params.ParamKey.theirs) ++ ":";
    const attachment_seg = @tagName(Params.ParamKey.attachment) ++ ":";
    const user_seg = @tagName(Params.ParamKey.user) ++ ":";
    const branch_seg = @tagName(Params.ParamKey.branch) ++ ":";
    const key_seg = @tagName(Params.ParamKey.key) ++ ":";
    // ends a key removal's confirmation url, so its form posts to the removal
    const remove_key_word = "removekey";
    const issue_seg = "issue:";
    const patch_seg = "patch:";
    const discuss_seg = "discuss:";
    const comment_seg = "comment:";
    // marks a files, diff or commits route's trailing path: the value is the
    // raw remainder of the url, so it must come last
    const path_seg = "path:";

    // a repo route is "username:reponame", optionally followed by the files
    // tab's "/files/<refkind>:<refvalue>[/line:<n>][/path:<dir>]" ("/blame/" in
    // place of "/files/" shows each line's commit); the bare
    // pair means the default branch's files root. a local session's routes
    // elide the identity: "" at the bare root, else starting at the tail's "/".
    pub const repo_route_max_len = 1024;
    pub const repo_identity_max_len = evt.User.name_max_len + 1 + evt.Repo.name_max_len;

    // true when a repo route's stored string elides its identity (local mode).
    // unambiguous because a full string always starts with its owner segment.
    fn identityElided(s: []const u8) bool {
        return s.len == 0 or s[0] == '/';
    }

    // caps the resolve view's theirs: field list (a longer one doesn't route).
    pub const theirs_route_max_len = 512;

    // caps a url-encoded ref name in a route (a longer name doesn't route).
    pub const ref_route_max_len = 512;

    // caps the files tab's url-encoded search term.
    pub const find_route_max_len = 100 * 3;

    // caps a url-encoded search query, room enough for an email assignee term.
    pub const search_route_max_len = 512 * 3;

    // the identity stored by every repo route. Local routes elide it.
    pub const RepoIdentity = struct {
        identity: []const u8, // "owner:name"
        owner: []const u8,
        name: []const u8,

        pub fn parse(s: []const u8) ?RepoIdentity {
            var result: RepoIdentity = .{
                .identity = "",
                .owner = "",
                .name = "",
            };
            if (identityElided(s)) return result;
            const parsed = evt.parseOwnerRepoPath(s) orelse return null;
            result.identity = s;
            result.owner = parsed.owner;
            result.name = parsed.name;
            return result;
        }
    };

    pub const RepoFilesRoute = struct {
        name: Array(repo_identity_max_len),
        ref_kind: ?RefOrOid = null,
        ref_value: Array(ref_route_max_len) = .{},
        patchrev_id: Array(evt.event_id_size * 2) = .{},
        // the url-encoded search term ("" = the plain directory listing). with
        // one set, `path` names the selected result rather than a directory.
        find: Array(find_route_max_len) = .{},
        path: Array(repo_route_max_len) = .{},
        // the selected file's first visible line (1-based; 0 = unset).
        line: usize = 0,
        // the selected file shows each line's commit
        line_history: bool = false,
    };

    pub const RepoDiffRoute = struct {
        name: Array(repo_identity_max_len),
        ref_or_oid: ?RefOrOid = null,
        value: Array(ref_route_max_len) = .{},
        base_oid: Array(ref_route_max_len) = .{},
        patchrev_id: Array(evt.event_id_size * 2) = .{},
        start: usize = 0,
        path: Array(repo_route_max_len) = .{},
    };

    pub const RepoCommitsRoute = struct {
        name: Array(repo_identity_max_len),
        ref_or_oid: ?RefOrOid = null,
        value: Array(ref_route_max_len) = .{},
        base_oid: Array(ref_route_max_len) = .{},
        // the url-encoded query this page holds the results of ("" = the plain
        // log). only a branch or tag can carry one.
        search: Array(search_route_max_len) = .{},
        // the commit the list starts at ("" = the ref's own commit).
        from: Array(ref_route_max_len) = .{},
        // a merge commit whose brought-in commits the page lists, resolved to an
        // object and base on load. set alone.
        merge: Array(ref_route_max_len) = .{},
        // the pane shows the whole message of the commit the log walks from.
        message: bool = false,
        // the file whose history the list shows ("" = the whole log)
        path: Array(repo_route_max_len) = .{},
    };

    pub const RepoUndoRoute = struct {
        name: Array(repo_identity_max_len),
        index: ?u64 = null,
    };

    pub const RepoMembersRoute = struct {
        name: Array(repo_identity_max_len),
        start: usize = 0,
        // the user a row's form acts on ("" = none)
        user: Array(evt.User.name_max_len) = .{},
        // the confirmation of taking `user`'s role away
        confirm: ?Repo.Members.Action = null,
    };

    pub const RepoBranchesRoute = struct {
        name: Array(repo_identity_max_len),
        // the url-encoded branch a row's form acts on ("" = none)
        branch: Array(ref_route_max_len) = .{},
    };

    pub fn repoSettingsRoute(identity: []const u8) ?RoutablePage {
        return .{ .repo_settings = Array(repo_route_max_len).from(identity) orelse return null };
    }

    pub fn repoMembersRoute(identity: []const u8, start: usize) ?RoutablePage {
        return .{ .repo_members = .{ .name = Array(repo_identity_max_len).from(identity) orelse return null, .start = start } };
    }

    pub fn repoBranchesRoute(identity: []const u8) ?RoutablePage {
        return .{ .repo_branches = .{ .name = Array(repo_identity_max_len).from(identity) orelse return null } };
    }

    pub fn repoDeleteRoute(identity: []const u8) ?RoutablePage {
        return .{ .repo_delete = Array(repo_route_max_len).from(identity) orelse return null };
    }

    pub fn repoUndoRoute(identity: []const u8, index: ?u64) ?RoutablePage {
        return .{ .repo_undo = .{ .name = Array(repo_identity_max_len).from(identity) orelse return null, .index = index } };
    }

    pub const RepoEventsRoute = struct {
        name: Array(repo_identity_max_len),
        view: EventsView = .active,
        kind: ?evt.EventKind = null,
        selected: Array(evt.event_id_size * 2) = .{},
        // a transaction's index in the repo history, limiting the list to the
        // events it wrote. the page reads that transaction's own state
        moment: ?u64 = null,
    };

    pub const ForkRoute = struct {
        name: Array(repo_identity_max_len),
        id: Array(evt.event_id_size * 2),
    };

    pub const ForkFilesRoute = struct {
        fork: ForkRoute,
        oid: Array(ref_route_max_len) = .{},
        find: Array(find_route_max_len) = .{},
        path: Array(repo_route_max_len) = .{},
        line: usize = 0,
    };

    pub const ForkCommitsRoute = struct {
        fork: ForkRoute,
        oid: Array(ref_route_max_len) = .{},
        message: bool = false,
    };

    pub const ForkDiffRoute = struct {
        fork: ForkRoute,
        // one commit's diff against `base_oid`, or the whole patch when unset
        oid: Array(ref_route_max_len) = .{},
        base_oid: Array(ref_route_max_len) = .{},
        start: usize = 0,
        path: Array(repo_route_max_len) = .{},
    };

    // where the shared files and commits views are mounted. fork routes always
    // read their implicit `patch` branch unless they name an object directly.
    pub const RepoLocation = union(enum) {
        repo: []const u8,
        fork: struct {
            identity: []const u8,
            id: []const u8,
        },

        pub fn dupe(self: RepoLocation, allocator: std.mem.Allocator) !RepoLocation {
            return switch (self) {
                .repo => |identity_value| .{ .repo = try allocator.dupe(u8, identity_value) },
                .fork => |f| .{ .fork = .{
                    .identity = try allocator.dupe(u8, f.identity),
                    .id = try allocator.dupe(u8, f.id),
                } },
            };
        }

        pub fn filesRoute(self: RepoLocation, ref_or_oid: RefOrOid, value: []const u8, path: []const u8, line: usize) ?RoutablePage {
            return switch (self) {
                .repo => |repo_identity| repoFilesRoute(repo_identity, ref_or_oid, value, path, line),
                .fork => |f| if (ref_or_oid == .branch and std.mem.eql(u8, value, "patch"))
                    forkFilesRoute(f.identity, f.id, "", path, line)
                else if (ref_or_oid == .object)
                    forkFilesRoute(f.identity, f.id, value, path, line)
                else
                    null,
            };
        }

        // the url a branch or tag downloads from as a tar.gz, null for anything else
        pub fn tarUrl(self: RepoLocation, arena: *std.heap.ArenaAllocator, ref_or_oid: RefOrOid, value: []const u8) !?[]const u8 {
            return switch (self) {
                .repo => |repo_identity| try arena.allocator().print("{s}/" ++ tar_seg ++ "/{s}:{s}", .{ try repoUrlPrefix(arena, repo_identity), @tagName(ref_or_oid), value }),
                .fork => null,
            };
        }

        // the url a file's bytes are served from, null for a fork
        pub fn rawUrl(self: RepoLocation, arena: *std.heap.ArenaAllocator, ref_or_oid: RefOrOid, value: []const u8, path: []const u8) !?[]const u8 {
            return switch (self) {
                .repo => |repo_identity| blk: {
                    var out: std.Io.Writer.Allocating = .init(arena.allocator());
                    try out.writer.print("{s}/" ++ raw_seg ++ "/{s}:{s}", .{ try repoUrlPrefix(arena, repo_identity), @tagName(ref_or_oid), value });
                    try writePath(&out.writer, path);
                    break :blk out.written();
                },
                .fork => null,
            };
        }

        // the commits that changed a file, null for a fork
        pub fn historyRoute(self: RepoLocation, ref_or_oid: RefOrOid, value: []const u8, path: []const u8) ?RoutablePage {
            return switch (self) {
                .repo => |repo_identity| repoHistoryRoute(repo_identity, ref_or_oid, value, path),
                .fork => null,
            };
        }

        pub fn commitsRoute(self: RepoLocation, ref_or_oid: ?RefOrOid, value: []const u8, base_oid: []const u8) ?RoutablePage {
            return switch (self) {
                .repo => |repo_identity| repoCommitsRoute(repo_identity, ref_or_oid, value, base_oid),
                .fork => |f| if (ref_or_oid == null or (ref_or_oid == .branch and std.mem.eql(u8, value, "patch")))
                    forkCommitsRoute(f.identity, f.id, "")
                else if (ref_or_oid == .object)
                    forkCommitsRoute(f.identity, f.id, value)
                else
                    null,
            };
        }

        // commit `oid`'s diff against `base_oid` (all zeros for a root commit),
        // narrowed to `path` unless it's ""
        pub fn commitDiffRoute(self: RepoLocation, oid: []const u8, base_oid: []const u8, path: []const u8) ?RoutablePage {
            return switch (self) {
                .repo => |repo_identity| repoDiffRoute(repo_identity, .object, oid, 0, path, base_oid),
                .fork => |f| forkDiffRoute(f.identity, f.id, oid, base_oid, 0, path),
            };
        }

        // fork commits routes carry no base, so only a repo can list a merge's commits
        pub fn commitsMergeRoute(self: RepoLocation, oid: []const u8) ?RoutablePage {
            return switch (self) {
                .repo => |repo_identity| repoCommitsMergeRoute(repo_identity, oid),
                .fork => null,
            };
        }

        pub fn commitMessageRoute(self: RepoLocation, ref_or_oid: RefOrOid, value: []const u8, base_oid: []const u8) ?RoutablePage {
            return switch (self) {
                .repo => |repo_identity| repoCommitMessageRoute(repo_identity, ref_or_oid, value, base_oid),
                .fork => |f| if (ref_or_oid == .object) forkCommitMessageRoute(f.identity, f.id, value) else null,
            };
        }
    };

    fn initForkRoute(identity: []const u8, id: []const u8) ?ForkRoute {
        if (id.len != evt.event_id_size * 2) return null;
        return .{
            .name = Array(repo_identity_max_len).from(identity) orelse return null,
            .id = Array(evt.event_id_size * 2).from(id) orelse return null,
        };
    }

    pub fn forkPatchRoute(identity: []const u8, id: []const u8) ?RoutablePage {
        return .{ .fork_patch = initForkRoute(identity, id) orelse return null };
    }

    // the whole patch's diff when `oid` is "", else that commit's against `base_oid`
    pub fn forkDiffRoute(identity: []const u8, id: []const u8, oid: []const u8, base_oid: []const u8, start: usize, path: []const u8) ?RoutablePage {
        if ((oid.len == 0) != (base_oid.len == 0)) return null;
        return .{ .fork_diff = .{
            .fork = initForkRoute(identity, id) orelse return null,
            .oid = Array(ref_route_max_len).from(oid) orelse return null,
            .base_oid = Array(ref_route_max_len).from(base_oid) orelse return null,
            .start = start,
            .path = Array(repo_route_max_len).from(path) orelse return null,
        } };
    }

    pub fn forkFilesRoute(identity: []const u8, id: []const u8, oid: []const u8, path: []const u8, line: usize) ?RoutablePage {
        return .{ .fork_files = .{
            .fork = initForkRoute(identity, id) orelse return null,
            .oid = Array(ref_route_max_len).from(oid) orelse return null,
            .path = Array(repo_route_max_len).from(path) orelse return null,
            .line = line,
        } };
    }

    pub fn forkCommitsRoute(identity: []const u8, id: []const u8, oid: []const u8) ?RoutablePage {
        return .{ .fork_commits = .{
            .fork = initForkRoute(identity, id) orelse return null,
            .oid = Array(ref_route_max_len).from(oid) orelse return null,
        } };
    }

    pub fn forkCommitMessageRoute(identity: []const u8, id: []const u8, oid: []const u8) ?RoutablePage {
        if (oid.len == 0) return null;
        return .{ .fork_commits = .{
            .fork = initForkRoute(identity, id) orelse return null,
            .oid = Array(ref_route_max_len).from(oid) orelse return null,
            .message = true,
        } };
    }

    pub fn forkDeleteRoute(identity: []const u8, id: []const u8) ?RoutablePage {
        return .{ .fork_delete = initForkRoute(identity, id) orelse return null };
    }

    pub fn forkRepoNewRoute(identity: []const u8, id: []const u8) ?RoutablePage {
        return .{ .fork_repo_new = initForkRoute(identity, id) orelse return null };
    }

    pub fn forkUserNewRoute(identity: []const u8, id: []const u8) ?RoutablePage {
        return .{ .fork_user_new = initForkRoute(identity, id) orelse return null };
    }

    pub fn forkUserRoute(identity: []const u8, id: []const u8) ?RoutablePage {
        return .{ .fork_user = .{ .fork = initForkRoute(identity, id) orelse return null } };
    }

    // the tab a user tab route names, the default for any other route
    pub fn userTab(self: RoutablePage) UserTab {
        return switch (self) {
            .home_user => |tab| tab,
            inline .user_user, .repo_user, .fork_user => |u| u.tab,
            else => .{},
        };
    }

    // a user tab route showing `tab` instead
    pub fn withUserTab(self: RoutablePage, tab: UserTab) RoutablePage {
        var route = self;
        switch (route) {
            .home_user => |*t| t.* = tab,
            inline .user_user, .repo_user, .fork_user => |*u| u.tab = tab,
            else => unreachable,
        }
        return route;
    }

    // build a `.repo_files` route (a null ref_kind = the bare default-branch
    // root). null if the result doesn't fit the inline name.
    pub fn repoFilesRoute(identity: []const u8, ref_kind: ?RefOrOid, ref_value: []const u8, dir: []const u8, line: usize) ?RoutablePage {
        if (ref_kind == null and (ref_value.len != 0 or dir.len != 0)) return null;
        if (ref_kind != null and ref_value.len == 0 and dir.len != 0) return null;
        return .{ .repo_files = .{
            .name = Array(repo_identity_max_len).from(identity) orelse return null,
            .ref_kind = ref_kind,
            .ref_value = Array(ref_route_max_len).from(ref_value) orelse return null,
            .path = Array(repo_route_max_len).from(dir) orelse return null,
            .line = line,
        } };
    }

    // carry a search term on a files route, url-encoding it into the route.
    // null when it doesn't fit.
    pub fn withFind(self: RoutablePage, file_name: []const u8) ?RoutablePage {
        const find = encodeParam(find_route_max_len, file_name) orelse return null;
        var route = self;
        switch (route) {
            .repo_files => |*f| f.find = find,
            .fork_files => |*f| f.find = find,
            else => return null,
        }
        return route;
    }

    // carry a search query on a searchable route, url-encoding it
    // into the route.
    pub fn withSearch(self: RoutablePage, query: []const u8) ?RoutablePage {
        const search = encodeParam(search_route_max_len, query) orelse return null;
        return withEncodedSearch(self, search.slice());
    }

    // carry an already-encoded search param, as a url hands it over
    fn withEncodedSearch(self: ?RoutablePage, value: []const u8) ?RoutablePage {
        var route = self orelse return null;
        const search = Array(search_route_max_len).from(value) orelse return null;
        switch (route) {
            .home_users => |*u| u.search = search,
            .user_repos => |*u| u.search = search,
            .repo_commits => |*c| c.search = search,
            .repo_refs => |*r| r.search = search,
            .repo_issues => |*i| i.search = search,
            .repo_patches => |*p| p.search = search,
            .repo_discussions => |*d| d.search = search,
            else => return null,
        }
        return route;
    }

    // root a commits route's list at `oid` rather than the ref's own commit.
    pub fn withFrom(self: RoutablePage, oid: []const u8) ?RoutablePage {
        var route = self;
        switch (route) {
            .repo_commits => |*c| c.from = Array(ref_route_max_len).from(oid) orelse return null,
            else => return null,
        }
        return route;
    }

    fn encodeParam(comptime max_len: usize, value: []const u8) ?Array(max_len) {
        var encoded: Array(max_len) = .{};
        var writer: std.Io.Writer = .fixed(&encoded.bytes);
        std.Uri.Component.percentEncode(&writer, value, isUnreserved) catch return null;
        encoded.len = @intCast(writer.buffered().len);
        return encoded;
    }

    pub fn repoPatchRevFilesRoute(identity: []const u8, id: []const u8, path: []const u8, line: usize) ?RoutablePage {
        _ = evt.parseEventId(id) catch return null;
        return .{ .repo_files = .{
            .name = Array(repo_identity_max_len).from(identity) orelse return null,
            .patchrev_id = Array(evt.event_id_size * 2).from(id) orelse return null,
            .path = Array(repo_route_max_len).from(path) orelse return null,
            .line = line,
        } };
    }

    // build a `.repo_commits` route (a null ref_or_oid = the default branch).
    // always carries the `commits` marker so the bare route doesn't collide
    // with the files root.
    pub fn repoCommitsRoute(identity: []const u8, ref_or_oid: ?RefOrOid, value: []const u8, base_oid: []const u8) ?RoutablePage {
        if (ref_or_oid == null and value.len != 0) return null;
        return .{ .repo_commits = .{
            .name = Array(repo_identity_max_len).from(identity) orelse return null,
            .ref_or_oid = ref_or_oid,
            .value = Array(ref_route_max_len).from(value) orelse return null,
            .base_oid = Array(ref_route_max_len).from(base_oid) orelse return null,
        } };
    }

    // build a `.repo_commits` route listing the commits that changed `path`
    pub fn repoHistoryRoute(identity: []const u8, ref_or_oid: RefOrOid, value: []const u8, path: []const u8) ?RoutablePage {
        var route = repoCommitsRoute(identity, ref_or_oid, value, "") orelse return null;
        route.repo_commits.path = Array(repo_route_max_len).from(path) orelse return null;
        return route;
    }

    pub fn repoCommitsMergeRoute(identity: []const u8, oid: []const u8) ?RoutablePage {
        return .{ .repo_commits = .{
            .name = Array(repo_identity_max_len).from(identity) orelse return null,
            .merge = Array(ref_route_max_len).from(oid) orelse return null,
        } };
    }

    pub fn repoDiffRoute(identity: []const u8, ref_or_oid: ?RefOrOid, value: []const u8, start: usize, path: []const u8, base_oid: []const u8) ?RoutablePage {
        if (base_oid.len == 0 or (ref_or_oid == null and value.len != 0)) return null;
        return .{ .repo_diff = .{
            .name = Array(repo_identity_max_len).from(identity) orelse return null,
            .ref_or_oid = ref_or_oid,
            .value = Array(ref_route_max_len).from(value) orelse return null,
            .base_oid = Array(ref_route_max_len).from(base_oid) orelse return null,
            .start = start,
            .path = Array(repo_route_max_len).from(path) orelse return null,
        } };
    }

    pub fn repoPatchRevDiffRoute(identity: []const u8, id: []const u8, start: usize, path: []const u8) ?RoutablePage {
        _ = evt.parseEventId(id) catch return null;
        return .{ .repo_diff = .{
            .name = Array(repo_identity_max_len).from(identity) orelse return null,
            .patchrev_id = Array(evt.event_id_size * 2).from(id) orelse return null,
            .start = start,
            .path = Array(repo_route_max_len).from(path) orelse return null,
        } };
    }

    // build a `.repo_commits` route showing the ref/oid's commit message in
    // full, which is the only content that page renders.
    pub fn repoCommitMessageRoute(identity: []const u8, ref_or_oid: RefOrOid, value: []const u8, base_oid: []const u8) ?RoutablePage {
        if (value.len == 0) return null;
        return .{ .repo_commits = .{
            .name = Array(repo_identity_max_len).from(identity) orelse return null,
            .ref_or_oid = ref_or_oid,
            .value = Array(ref_route_max_len).from(value) orelse return null,
            .base_oid = Array(ref_route_max_len).from(base_oid) orelse return null,
            .message = true,
        } };
    }

    // build a `.repo_refs` route windowing `kind`'s column from the
    // url-encoded ref name `from` ("" = the first window).
    pub fn repoRefsRoute(identity: []const u8, kind: RefKind, from: []const u8) ?RoutablePage {
        return .{ .repo_refs = .{
            .name = Array(repo_route_max_len).from(identity) orelse return null,
            .kind = kind,
            .from = Array(ref_route_max_len).from(from) orelse return null,
        } };
    }

    // build the events list or a window rooted at one event.
    pub fn repoEventsRoute(identity: []const u8, view: EventsView, kind: ?evt.EventKind, selected: []const u8, moment: ?u64) ?RoutablePage {
        if ((kind == null) != (selected.len == 0)) return null;
        return .{ .repo_events = .{
            .name = Array(repo_identity_max_len).from(identity) orelse return null,
            .view = view,
            .kind = kind,
            .selected = Array(evt.event_id_size * 2).from(selected) orelse return null,
            .moment = moment,
        } };
    }

    // build a `.repo_issues` route for "owner:name" (identity) showing
    // `status`'s list, rooted at the issue with hex event id `selected` ("" =
    // the first window).
    pub fn repoIssuesRoute(identity: []const u8, status: evt.Issue.Status, selected: []const u8) ?RoutablePage {
        return .{ .repo_issues = .{
            .name = Array(repo_route_max_len).from(identity) orelse return null,
            .selected = Array(evt.event_id_size * 2).from(selected) orelse return null,
            .view = switch (status) {
                .open => .open,
                .closed => .closed,
            },
        } };
    }

    pub fn repoPatchesRoute(identity: []const u8, status: evt.Patch.StatusKind, selected: []const u8) ?RoutablePage {
        return .{ .repo_patches = .{
            .name = Array(repo_route_max_len).from(identity) orelse return null,
            .selected = Array(evt.event_id_size * 2).from(selected) orelse return null,
            .view = switch (status) {
                .open => .open,
                .closed => .closed,
                .merged => .merged,
            },
        } };
    }

    pub fn repoPatchesDraftsRoute(identity: []const u8) ?RoutablePage {
        return .{ .repo_patches = .{
            .name = Array(repo_route_max_len).from(identity) orelse return null,
            .view = .drafts,
        } };
    }

    pub fn repoPatchPublishRoute(identity: []const u8, selected: []const u8) ?RoutablePage {
        if (selected.len == 0) return null;
        var route = repoPatchesRoute(identity, .open, selected) orelse return null;
        switch (route) {
            .repo_patches => |*patch| patch.view = .publish,
            else => unreachable,
        }
        return route;
    }

    pub fn repoPatchMergeRoute(identity: []const u8, selected: []const u8) ?RoutablePage {
        if (selected.len == 0) return null;
        var route = repoPatchesRoute(identity, .open, selected) orelse return null;
        switch (route) {
            .repo_patches => |*patch| patch.view = .merge,
            else => unreachable,
        }
        return route;
    }

    pub fn repoDiscussionsRoute(identity: []const u8, selected: []const u8) ?RoutablePage {
        return .{ .repo_discussions = .{
            .name = Array(repo_route_max_len).from(identity) orelse return null,
            .selected = Array(evt.event_id_size * 2).from(selected) orelse return null,
        } };
    }

    // a thread list route's window starting at thread `id`, without opening that thread
    pub fn startingAt(self: RoutablePage, id: []const u8) ?RoutablePage {
        const selected = Array(evt.event_id_size * 2).from(id) orelse return null;
        var route = self;
        switch (route) {
            inline .repo_issues, .repo_patches, .repo_discussions => |*list| {
                list.selected = selected;
                list.start = id.len != 0;
            },
            else => unreachable,
        }
        return route;
    }

    // build the default list route for a thread event kind.
    pub fn repoThreadRoute(kind: evt.EventKind, identity: []const u8, selected: []const u8) ?RoutablePage {
        return switch (kind) {
            .issue => repoIssuesRoute(identity, .open, selected),
            .patch => repoPatchesRoute(identity, .open, selected),
            .discuss => repoDiscussionsRoute(identity, selected),
            else => null,
        };
    }

    // build a selected thread route at one of its comment windows.
    pub fn repoThreadCommentsRoute(kind: evt.EventKind, identity: []const u8, selected: []const u8, start: usize) ?RoutablePage {
        var route = repoThreadRoute(kind, identity, selected) orelse return null;
        switch (route) {
            .repo_issues => |*thread| thread.comments_start = start,
            .repo_patches => |*thread| thread.comments_start = start,
            .repo_discussions => |*thread| thread.comments_start = start,
            else => unreachable,
        }
        return route;
    }

    // build a comment permalink route at one of its immediate-reply windows.
    pub fn repoThreadCommentRoute(kind: evt.EventKind, identity: []const u8, thread_id: []const u8, comment_id: []const u8, start: usize) ?RoutablePage {
        if (thread_id.len == 0 or comment_id.len == 0) return null;
        var route = repoThreadCommentsRoute(kind, identity, thread_id, start) orelse return null;
        const comment = Array(evt.event_id_size * 2).from(comment_id) orelse return null;
        switch (route) {
            .repo_issues => |*thread| thread.comment = comment,
            .repo_patches => |*thread| thread.comment = comment,
            .repo_discussions => |*thread| thread.comment = comment,
            else => unreachable,
        }
        return route;
    }

    // build the form route for replying to a thread or one of its comments.
    pub fn repoThreadCommentNewRoute(kind: evt.EventKind, identity: []const u8, thread_id: []const u8, parent_id: []const u8) ?RoutablePage {
        if (thread_id.len == 0) return null;
        var route = repoThreadCommentsRoute(kind, identity, thread_id, 0) orelse return null;
        const parent_event_id = Array(evt.event_id_size * 2).from(parent_id) orelse return null;
        switch (route) {
            .repo_issues => |*thread| {
                thread.comment = parent_event_id;
                thread.view = .new_comment;
            },
            .repo_patches => |*thread| {
                thread.comment = parent_event_id;
                thread.view = .new_comment;
            },
            .repo_discussions => |*thread| {
                thread.comment = parent_event_id;
                thread.view = .new_comment;
            },
            else => unreachable,
        }
        return route;
    }

    // build the form route for editing a comment.
    pub fn repoThreadCommentEditRoute(kind: evt.EventKind, identity: []const u8, thread_id: []const u8, comment_id: []const u8) ?RoutablePage {
        var route = repoThreadCommentRoute(kind, identity, thread_id, comment_id, 0) orelse return null;
        switch (route) {
            .repo_issues => |*thread| thread.view = .edit_comment,
            .repo_patches => |*thread| thread.view = .edit_comment,
            .repo_discussions => |*thread| thread.view = .edit_comment,
            else => unreachable,
        }
        return route;
    }

    // build the confirmation route for removing a thread or comment.
    pub fn repoThreadRemoveRoute(kind: evt.EventKind, identity: []const u8, thread_id: []const u8, comment_id: []const u8, attachment_id: []const u8) ?RoutablePage {
        var route = if (comment_id.len == 0)
            repoThreadCommentsRoute(kind, identity, thread_id, 0) orelse return null
        else
            repoThreadCommentRoute(kind, identity, thread_id, comment_id, 0) orelse return null;
        const attachment = Array(evt.event_id_size * 2).from(attachment_id) orelse return null;
        switch (route) {
            inline .repo_issues, .repo_patches, .repo_discussions => |*thread| {
                thread.view = .remove;
                thread.attachment = attachment;
            },
            else => unreachable,
        }
        return route;
    }

    // the attachment a thread remove route confirms, or "" for any other page
    pub fn threadAttachment(self: *const RoutablePage) []const u8 {
        return switch (self.*) {
            inline .repo_issues, .repo_patches, .repo_discussions => |*thread| thread.attachment.slice(),
            else => "",
        };
    }

    // build a thread labels route.
    pub fn repoThreadLabelsRoute(kind: evt.EventKind, identity: []const u8) ?RoutablePage {
        var route = repoThreadRoute(kind, identity, "") orelse return null;
        switch (route) {
            .repo_issues => |*thread| thread.view = .labels,
            .repo_patches => |*thread| thread.view = .labels,
            .repo_discussions => |*thread| thread.view = .labels,
            else => unreachable,
        }
        return route;
    }

    // build a new-thread form route.
    pub fn repoThreadNewRoute(kind: evt.EventKind, identity: []const u8) ?RoutablePage {
        var route = repoThreadRoute(kind, identity, "") orelse return null;
        switch (route) {
            .repo_issues => |*thread| thread.view = .new,
            .repo_patches => |*thread| thread.view = .new,
            .repo_discussions => |*thread| thread.view = .new,
            else => unreachable,
        }
        return route;
    }

    // build the edit form route for a thread.
    pub fn repoThreadEditRoute(kind: evt.EventKind, identity: []const u8, selected: []const u8) ?RoutablePage {
        if (selected.len == 0) return null;
        var route = repoThreadRoute(kind, identity, selected) orelse return null;
        switch (route) {
            .repo_issues => |*thread| thread.view = .edit,
            .repo_patches => |*thread| thread.view = .edit,
            .repo_discussions => |*thread| thread.view = .edit,
            else => unreachable,
        }
        return route;
    }

    // build a route showing a thread's whole description.
    pub fn repoThreadDescriptionRoute(kind: evt.EventKind, identity: []const u8, selected: []const u8) ?RoutablePage {
        if (selected.len == 0) return null;
        var route = repoThreadRoute(kind, identity, selected) orelse return null;
        switch (route) {
            .repo_issues => |*thread| thread.view = .description,
            .repo_patches => |*thread| thread.view = .description,
            .repo_discussions => |*thread| thread.view = .description,
            else => unreachable,
        }
        return route;
    }

    // build a `.repo_issues` route showing the conflicts list, rooted at the
    // issue with hex event id `start` ("" = the first window).
    pub fn repoIssuesConflictsRoute(identity: []const u8, start: []const u8) ?RoutablePage {
        return .{ .repo_issues = .{
            .name = Array(repo_route_max_len).from(identity) orelse return null,
            .selected = Array(evt.event_id_size * 2).from(start) orelse return null,
            .view = .conflicts,
        } };
    }

    // build a `.repo_issues` route showing the conflict resolve form for the
    // issue with hex event id `selected`; `theirs` is the comma-separated list
    // of fields prefilled from their side.
    pub fn repoIssuesResolveRoute(identity: []const u8, selected: []const u8, theirs: []const u8) ?RoutablePage {
        if (selected.len == 0) return null;
        return .{ .repo_issues = .{
            .name = Array(repo_route_max_len).from(identity) orelse return null,
            .selected = Array(evt.event_id_size * 2).from(selected) orelse return null,
            .theirs = Array(theirs_route_max_len).from(theirs) orelse return null,
            .view = .resolve,
        } };
    }

    pub fn repoPatchesConflictsRoute(identity: []const u8, start: []const u8) ?RoutablePage {
        return .{ .repo_patches = .{
            .name = Array(repo_route_max_len).from(identity) orelse return null,
            .selected = Array(evt.event_id_size * 2).from(start) orelse return null,
            .view = .conflicts,
        } };
    }

    pub fn repoPatchesResolveRoute(identity: []const u8, selected: []const u8, theirs: []const u8) ?RoutablePage {
        if (selected.len == 0) return null;
        return .{ .repo_patches = .{
            .name = Array(repo_route_max_len).from(identity) orelse return null,
            .selected = Array(evt.event_id_size * 2).from(selected) orelse return null,
            .theirs = Array(theirs_route_max_len).from(theirs) orelse return null,
            .view = .resolve,
        } };
    }

    // an inline, owned array of data. keeping it in the route (rather than a
    // borrowed slice) makes RoutablePage a plain value: it can be copied, stored
    // in history, and serialized without any arena tracking.
    pub fn Array(comptime max_len: usize) type {
        return struct {
            bytes: [max_len]u8 = undefined,
            len: u16 = 0,

            pub fn from(s: []const u8) ?Array(max_len) {
                if (s.len > max_len) return null;
                var name = Array(max_len){ .len = @intCast(s.len) };
                @memcpy(name.bytes[0..s.len], s);
                return name;
            }

            pub fn slice(self: *const Array(max_len)) []const u8 {
                return self.bytes[0..self.len];
            }

            // round-trip as a json string instead of an array of numbers.
            pub fn jsonStringify(self: *const Array(max_len), jw: anytype) !void {
                try jw.write(self.slice());
            }

            pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Array(max_len) {
                const s = try std.json.innerParse([]const u8, allocator, source, options);
                // ValueTooLong is std.json's error for an over-long field.
                return from(s) orelse error.ValueTooLong;
            }
        };
    }

    pub fn toUrl(self: RoutablePage, arena: *std.heap.ArenaAllocator) ![]const u8 {
        return switch (self) {
            .home_about => "/",
            .home_users => |u| blk: {
                var out: std.Io.Writer.Allocating = .init(arena.allocator());
                try out.writer.writeAll("/" ++ home_segment ++ "/users");
                try writeListWindow(&out.writer, u.search.slice(), u.start);
                break :blk out.written();
            },
            .home_repo_new => "/" ++ home_segment ++ "/repo/new",
            .home_user_new => "/" ++ home_segment ++ "/user/new",
            .home_user => |tab| try userTabUrl(arena, "/" ++ home_segment, tab),
            .not_found => "/" ++ home_segment ++ "/not-found",
            .user_repos => |u| blk: {
                var out: std.Io.Writer.Allocating = .init(arena.allocator());
                try out.writer.print("/{s}/repos", .{u.name.slice()});
                try writeListWindow(&out.writer, u.search.slice(), u.start);
                break :blk out.written();
            },
            .user_forks => |u| if (u.start == 0)
                try arena.allocator().print("/{s}/forks", .{u.name.slice()})
            else
                try arena.allocator().print("/{s}/forks/" ++ start_seg ++ "{d}", .{ u.name.slice(), u.start }),
            .user_repo_new => |name| try arena.allocator().print("/{s}/repo/new", .{name.slice()}),
            .user_user_new => |name| try arena.allocator().print("/{s}/user/new", .{name.slice()}),
            .user_user => |u| try userTabUrl(arena, try arena.allocator().print("/{s}", .{u.name.slice()}), u.tab),
            .repo_files => |f| blk: {
                const prefix = try repoUrlPrefix(arena, f.name.slice());
                if (f.ref_kind == null and f.patchrev_id.len == 0 and f.find.len == 0 and f.line == 0) break :blk if (prefix.len == 0) "/" else prefix;
                var out: std.Io.Writer.Allocating = .init(arena.allocator());
                try out.writer.print("{s}/{s}", .{ prefix, if (f.line_history) blame_seg else files_seg });
                if (f.ref_kind) |kind| if (f.ref_value.len != 0) try out.writer.print("/{s}:{s}", .{ @tagName(kind), f.ref_value.slice() });
                if (f.patchrev_id.len != 0) try out.writer.print("/patchrev:{s}", .{f.patchrev_id.slice()});
                if (f.find.len != 0) try out.writer.print("/" ++ find_seg ++ "{s}", .{f.find.slice()});
                if (f.line != 0) try out.writer.print("/" ++ line_seg ++ "{d}", .{f.line});
                if (f.path.len != 0) try writePath(&out.writer, f.path.slice());
                break :blk out.written();
            },
            .repo_commits => |c| blk: {
                const prefix = try repoUrlPrefix(arena, c.name.slice());
                var out: std.Io.Writer.Allocating = .init(arena.allocator());
                try out.writer.print("{s}/" ++ commits_seg, .{prefix});
                if (c.ref_or_oid) |kind| if (c.value.len != 0) try out.writer.print("/{s}:{s}", .{ @tagName(kind), c.value.slice() });
                if (c.base_oid.len != 0) try out.writer.print("/" ++ base_seg ++ "{s}", .{c.base_oid.slice()});
                if (c.search.len != 0) try out.writer.print("/" ++ search_seg ++ "{s}", .{c.search.slice()});
                if (c.from.len != 0) try out.writer.print("/" ++ from_seg ++ "{s}", .{c.from.slice()});
                if (c.merge.len != 0) try out.writer.print("/" ++ merge_seg ++ "{s}", .{c.merge.slice()});
                if (c.message) try out.writer.print("/" ++ message_seg, .{});
                if (c.path.len != 0) try writePath(&out.writer, c.path.slice());
                break :blk out.written();
            },
            .repo_diff => |d| blk: {
                const prefix = try repoUrlPrefix(arena, d.name.slice());
                var out: std.Io.Writer.Allocating = .init(arena.allocator());
                try out.writer.print("{s}/diff", .{prefix});
                if (d.ref_or_oid) |kind| if (d.value.len != 0) try out.writer.print("/{s}:{s}", .{ @tagName(kind), d.value.slice() });
                if (d.patchrev_id.len != 0) try out.writer.print("/patchrev:{s}", .{d.patchrev_id.slice()});
                if (d.base_oid.len != 0) try out.writer.print("/" ++ base_seg ++ "{s}", .{d.base_oid.slice()});
                if (d.start != 0) try out.writer.print("/" ++ start_seg ++ "{d}", .{d.start});
                if (d.path.len != 0) try writePath(&out.writer, d.path.slice());
                break :blk out.written();
            },
            .repo_refs => |r| blk: {
                var out: std.Io.Writer.Allocating = .init(arena.allocator());
                try out.writer.print("{s}/refs", .{try repoUrlPrefix(arena, r.name.slice())});
                if (r.from.len != 0) try out.writer.print("/{s}:{s}", .{ @tagName(r.kind), r.from.slice() });
                if (r.search.len != 0) try out.writer.print("/" ++ search_seg ++ "{s}", .{r.search.slice()});
                break :blk out.written();
            },
            .repo_issues => |i| blk: {
                const prefix = try repoUrlPrefix(arena, i.name.slice());
                if (i.view == .edit) break :blk try arena.allocator().print("{s}/" ++ issue_seg ++ "{s}/edit", .{ prefix, i.selected.slice() });
                if (i.view == .description) break :blk try arena.allocator().print("{s}/" ++ issue_seg ++ "{s}/description", .{ prefix, i.selected.slice() });
                if (i.view == .resolve) break :blk if (i.theirs.len == 0)
                    try arena.allocator().print("{s}/" ++ issue_seg ++ "{s}/resolve", .{ prefix, i.selected.slice() })
                else
                    try arena.allocator().print("{s}/" ++ issue_seg ++ "{s}/" ++ theirs_seg ++ "{s}/resolve", .{ prefix, i.selected.slice(), i.theirs.slice() });
                if (i.view == .new_comment) break :blk if (i.comment.len == 0)
                    try arena.allocator().print("{s}/" ++ issue_seg ++ "{s}/new", .{ prefix, i.selected.slice() })
                else
                    try arena.allocator().print("{s}/" ++ issue_seg ++ "{s}/" ++ comment_seg ++ "{s}/new", .{ prefix, i.selected.slice(), i.comment.slice() });
                if (i.view == .edit_comment) break :blk try arena.allocator().print("{s}/" ++ issue_seg ++ "{s}/" ++ comment_seg ++ "{s}/edit", .{ prefix, i.selected.slice(), i.comment.slice() });
                if (i.view == .remove) break :blk try threadRemoveUrl(arena, prefix, issue_seg, i.selected.slice(), i.comment.slice(), i.attachment.slice());
                if (i.view == .conflicts) break :blk if (i.selected.len == 0)
                    try arena.allocator().print("{s}/issues/conflicts", .{prefix})
                else
                    try arena.allocator().print("{s}/issues/" ++ start_seg ++ "{s}/conflicts", .{ prefix, i.selected.slice() });
                if (i.comment.len != 0) break :blk if (i.comments_start == 0)
                    try arena.allocator().print("{s}/" ++ issue_seg ++ "{s}/" ++ comment_seg ++ "{s}", .{ prefix, i.selected.slice(), i.comment.slice() })
                else
                    try arena.allocator().print("{s}/" ++ issue_seg ++ "{s}/" ++ comment_seg ++ "{s}/" ++ start_seg ++ "{d}", .{ prefix, i.selected.slice(), i.comment.slice(), i.comments_start });
                var out: std.Io.Writer.Allocating = .init(arena.allocator());
                // the list the thread is selected in stays filtered, so paging
                // and reloading keep the query
                if (i.selected.len != 0 and !i.start) {
                    try out.writer.print("{s}/" ++ issue_seg ++ "{s}", .{ prefix, i.selected.slice() });
                    if (i.search.len != 0) try out.writer.print("/" ++ search_seg ++ "{s}", .{i.search.slice()});
                    if (i.comments_start != 0) try out.writer.print("/" ++ start_seg ++ "{d}", .{i.comments_start});
                    break :blk out.written();
                }
                try out.writer.print("{s}/issues", .{prefix});
                if (i.start) try out.writer.print("/" ++ start_seg ++ "{s}", .{i.selected.slice()});
                try out.writer.print("/{s}", .{@tagName(i.view)});
                if (i.search.len != 0) try out.writer.print("/" ++ search_seg ++ "{s}", .{i.search.slice()});
                break :blk out.written();
            },
            .repo_patches => |p| blk: {
                const prefix = try repoUrlPrefix(arena, p.name.slice());
                if (p.view == .edit) break :blk try arena.allocator().print("{s}/" ++ patch_seg ++ "{s}/edit", .{ prefix, p.selected.slice() });
                if (p.view == .publish) break :blk try arena.allocator().print("{s}/" ++ patch_seg ++ "{s}/publish", .{ prefix, p.selected.slice() });
                if (p.view == .merge) break :blk try arena.allocator().print("{s}/" ++ patch_seg ++ "{s}/merge", .{ prefix, p.selected.slice() });
                if (p.view == .description) break :blk try arena.allocator().print("{s}/" ++ patch_seg ++ "{s}/description", .{ prefix, p.selected.slice() });
                if (p.view == .resolve) break :blk if (p.theirs.len == 0)
                    try arena.allocator().print("{s}/" ++ patch_seg ++ "{s}/resolve", .{ prefix, p.selected.slice() })
                else
                    try arena.allocator().print("{s}/" ++ patch_seg ++ "{s}/" ++ theirs_seg ++ "{s}/resolve", .{ prefix, p.selected.slice(), p.theirs.slice() });
                if (p.view == .new_comment) break :blk if (p.comment.len == 0)
                    try arena.allocator().print("{s}/" ++ patch_seg ++ "{s}/new", .{ prefix, p.selected.slice() })
                else
                    try arena.allocator().print("{s}/" ++ patch_seg ++ "{s}/" ++ comment_seg ++ "{s}/new", .{ prefix, p.selected.slice(), p.comment.slice() });
                if (p.view == .edit_comment) break :blk try arena.allocator().print("{s}/" ++ patch_seg ++ "{s}/" ++ comment_seg ++ "{s}/edit", .{ prefix, p.selected.slice(), p.comment.slice() });
                if (p.view == .remove) break :blk try threadRemoveUrl(arena, prefix, patch_seg, p.selected.slice(), p.comment.slice(), p.attachment.slice());
                if (p.view == .conflicts) break :blk if (p.selected.len == 0)
                    try arena.allocator().print("{s}/patches/conflicts", .{prefix})
                else
                    try arena.allocator().print("{s}/patches/" ++ start_seg ++ "{s}/conflicts", .{ prefix, p.selected.slice() });
                if (p.comment.len != 0) break :blk if (p.comments_start == 0)
                    try arena.allocator().print("{s}/" ++ patch_seg ++ "{s}/" ++ comment_seg ++ "{s}", .{ prefix, p.selected.slice(), p.comment.slice() })
                else
                    try arena.allocator().print("{s}/" ++ patch_seg ++ "{s}/" ++ comment_seg ++ "{s}/" ++ start_seg ++ "{d}", .{ prefix, p.selected.slice(), p.comment.slice(), p.comments_start });
                var out: std.Io.Writer.Allocating = .init(arena.allocator());
                // the list the thread is selected in stays filtered, so paging
                // and reloading keep the query
                if (p.selected.len != 0 and !p.start) {
                    try out.writer.print("{s}/" ++ patch_seg ++ "{s}", .{ prefix, p.selected.slice() });
                    if (p.search.len != 0) try out.writer.print("/" ++ search_seg ++ "{s}", .{p.search.slice()});
                    if (p.comments_start != 0) try out.writer.print("/" ++ start_seg ++ "{d}", .{p.comments_start});
                    break :blk out.written();
                }
                try out.writer.print("{s}/patches", .{prefix});
                if (p.start) try out.writer.print("/" ++ start_seg ++ "{s}", .{p.selected.slice()});
                try out.writer.print("/{s}", .{@tagName(p.view)});
                if (p.search.len != 0) try out.writer.print("/" ++ search_seg ++ "{s}", .{p.search.slice()});
                break :blk out.written();
            },
            .repo_discussions => |t| blk: {
                const prefix = try repoUrlPrefix(arena, t.name.slice());
                if (t.view == .edit) break :blk try arena.allocator().print("{s}/" ++ discuss_seg ++ "{s}/edit", .{ prefix, t.selected.slice() });
                if (t.view == .description) break :blk try arena.allocator().print("{s}/" ++ discuss_seg ++ "{s}/description", .{ prefix, t.selected.slice() });
                if (t.view == .new_comment) break :blk if (t.comment.len == 0)
                    try arena.allocator().print("{s}/" ++ discuss_seg ++ "{s}/new", .{ prefix, t.selected.slice() })
                else
                    try arena.allocator().print("{s}/" ++ discuss_seg ++ "{s}/" ++ comment_seg ++ "{s}/new", .{ prefix, t.selected.slice(), t.comment.slice() });
                if (t.view == .edit_comment) break :blk try arena.allocator().print("{s}/" ++ discuss_seg ++ "{s}/" ++ comment_seg ++ "{s}/edit", .{ prefix, t.selected.slice(), t.comment.slice() });
                if (t.view == .remove) break :blk try threadRemoveUrl(arena, prefix, discuss_seg, t.selected.slice(), t.comment.slice(), t.attachment.slice());
                if (t.comment.len != 0) break :blk if (t.comments_start == 0)
                    try arena.allocator().print("{s}/" ++ discuss_seg ++ "{s}/" ++ comment_seg ++ "{s}", .{ prefix, t.selected.slice(), t.comment.slice() })
                else
                    try arena.allocator().print("{s}/" ++ discuss_seg ++ "{s}/" ++ comment_seg ++ "{s}/" ++ start_seg ++ "{d}", .{ prefix, t.selected.slice(), t.comment.slice(), t.comments_start });
                var out: std.Io.Writer.Allocating = .init(arena.allocator());
                // the list the thread is selected in stays filtered, so paging
                // and reloading keep the query
                if (t.selected.len != 0 and !t.start) {
                    try out.writer.print("{s}/" ++ discuss_seg ++ "{s}", .{ prefix, t.selected.slice() });
                    if (t.search.len != 0) try out.writer.print("/" ++ search_seg ++ "{s}", .{t.search.slice()});
                    if (t.comments_start != 0) try out.writer.print("/" ++ start_seg ++ "{d}", .{t.comments_start});
                    break :blk out.written();
                }
                try out.writer.print("{s}/discussions", .{prefix});
                if (t.start) try out.writer.print("/" ++ start_seg ++ "{s}", .{t.selected.slice()});
                try out.writer.print("/{s}", .{@tagName(t.view)});
                if (t.search.len != 0) try out.writer.print("/" ++ search_seg ++ "{s}", .{t.search.slice()});
                break :blk out.written();
            },
            .repo_undo => |u| blk: {
                const prefix = try repoUrlPrefix(arena, u.name.slice());
                break :blk if (u.index) |index|
                    try arena.allocator().print("{s}/undo/{d}", .{ prefix, index })
                else
                    try arena.allocator().print("{s}/undo", .{prefix});
            },
            .repo_events => |e| blk: {
                const prefix = try repoUrlPrefix(arena, e.name.slice());
                const moment = if (e.moment) |value| try arena.allocator().print("/moment:{d}", .{value}) else "";
                break :blk if (e.kind) |kind|
                    try arena.allocator().print("{s}/event:{s}/kind:{s}{s}", .{ prefix, e.selected.slice(), @tagName(kind), moment })
                else
                    try arena.allocator().print("{s}/events/{s}{s}", .{ prefix, @tagName(e.view), moment });
            },
            .repo_repo_new => |name| try arena.allocator().print("{s}/repo/new", .{try repoUrlPrefix(arena, name.slice())}),
            .repo_user_new => |name| try arena.allocator().print("{s}/user/new", .{try repoUrlPrefix(arena, name.slice())}),
            .repo_settings => |name| try arena.allocator().print("{s}/repo/settings", .{try repoUrlPrefix(arena, name.slice())}),
            .repo_members => |r| blk: {
                var out: std.Io.Writer.Allocating = .init(arena.allocator());
                try out.writer.print("{s}/repo/members", .{try repoUrlPrefix(arena, r.name.slice())});
                if (r.user.len != 0) try out.writer.print("/" ++ user_seg ++ "{s}", .{r.user.slice()});
                if (r.start != 0) try out.writer.print("/" ++ start_seg ++ "{d}", .{r.start});
                if (r.confirm) |action| try out.writer.print("/{s}", .{@tagName(action)});
                break :blk out.written();
            },
            .repo_branches => |b| blk: {
                var out: std.Io.Writer.Allocating = .init(arena.allocator());
                try out.writer.print("{s}/repo/branches", .{try repoUrlPrefix(arena, b.name.slice())});
                if (b.branch.len != 0) try out.writer.print("/" ++ branch_seg ++ "{s}", .{b.branch.slice()});
                break :blk out.written();
            },
            .repo_delete => |name| try arena.allocator().print("{s}/repo/delete", .{try repoUrlPrefix(arena, name.slice())}),
            .repo_user => |u| try userTabUrl(arena, try repoUrlPrefix(arena, u.name.slice()), u.tab),
            .fork_patch => |f| try arena.allocator().print("/{s}+{s}", .{ f.name.slice(), f.id.slice() }),
            .fork_diff => |d| blk: {
                var out: std.Io.Writer.Allocating = .init(arena.allocator());
                try out.writer.print("/{s}+{s}/diff", .{ d.fork.name.slice(), d.fork.id.slice() });
                if (d.oid.len != 0) try out.writer.print("/object:{s}/" ++ base_seg ++ "{s}", .{ d.oid.slice(), d.base_oid.slice() });
                if (d.start != 0) try out.writer.print("/" ++ start_seg ++ "{d}", .{d.start});
                if (d.path.len != 0) try writePath(&out.writer, d.path.slice());
                break :blk out.written();
            },
            .fork_files => |f| blk: {
                var out: std.Io.Writer.Allocating = .init(arena.allocator());
                try out.writer.print("/{s}+{s}/" ++ files_seg, .{ f.fork.name.slice(), f.fork.id.slice() });
                if (f.oid.len != 0) try out.writer.print("/object:{s}", .{f.oid.slice()});
                if (f.find.len != 0) try out.writer.print("/" ++ find_seg ++ "{s}", .{f.find.slice()});
                if (f.line != 0) try out.writer.print("/" ++ line_seg ++ "{d}", .{f.line});
                if (f.path.len != 0) try writePath(&out.writer, f.path.slice());
                break :blk out.written();
            },
            .fork_commits => |c| blk: {
                var out: std.Io.Writer.Allocating = .init(arena.allocator());
                try out.writer.print("/{s}+{s}/" ++ commits_seg, .{ c.fork.name.slice(), c.fork.id.slice() });
                if (c.oid.len != 0) try out.writer.print("/object:{s}", .{c.oid.slice()});
                if (c.message) try out.writer.print("/" ++ message_seg, .{});
                break :blk out.written();
            },
            .fork_delete => |f| try arena.allocator().print("/{s}+{s}/delete", .{ f.name.slice(), f.id.slice() }),
            .fork_repo_new => |f| try arena.allocator().print("/{s}+{s}/repo/new", .{ f.name.slice(), f.id.slice() }),
            .fork_user_new => |f| try arena.allocator().print("/{s}+{s}/user/new", .{ f.name.slice(), f.id.slice() }),
            .fork_user => |u| try userTabUrl(arena, try arena.allocator().print("/{s}+{s}", .{ u.fork.name.slice(), u.fork.id.slice() }), u.tab),
        };
    }

    // a user tab's url under its page's `prefix`
    fn userTabUrl(arena: *std.heap.ArenaAllocator, prefix: []const u8, tab: UserTab) ![]const u8 {
        return switch (tab.view) {
            .settings => try arena.allocator().print("{s}/user/settings", .{prefix}),
            .delete => try arena.allocator().print("{s}/user/delete", .{prefix}),
            .keys => blk: {
                var out: std.Io.Writer.Allocating = .init(arena.allocator());
                try out.writer.print("{s}/user/keys", .{prefix});
                if (tab.key.len != 0) try out.writer.print("/" ++ key_seg ++ "{s}", .{try urlEncodeRef(arena.allocator(), tab.key.slice())});
                if (tab.remove_key) try out.writer.writeAll("/" ++ remove_key_word);
                break :blk out.written();
            },
            // the default sub tab, which also shows the login form when logged out
            .notifications => if (tab.start == 0)
                try arena.allocator().print("{s}/user", .{prefix})
            else
                try arena.allocator().print("{s}/user/notifications/" ++ start_seg ++ "{d}", .{ prefix, tab.start }),
        };
    }

    pub fn fromUrl(path: []const u8) ?RoutablePage {
        if (std.mem.eql(u8, path, "/")) return default;
        if (path.len < 2 or path[0] != '/') return null;
        var segments = std.mem.splitScalar(u8, path[1..], '/');
        const first = segments.next() orelse return null;
        // "<forker>:<reponame>+<patch id>[/files|/commits]"; the patch
        // branch is implicit, while object ids and view-specific params
        // use the same tails as the repo files and commits routes.
        if (std.mem.indexOfScalar(u8, first, '+')) |plus| {
            const identity = first[0..plus];
            _ = RepoIdentity.parse(identity) orelse return null;
            const id = first[plus + 1 ..];
            if (id.len != evt.event_id_size * 2) return null;
            for (id) |c| if (!std.ascii.isHex(c)) return null;
            const tab = segments.next() orelse return forkPatchRoute(identity, id);
            var params = Params{};
            if (std.mem.eql(u8, tab, "diff")) {
                params.scanPairs(&segments) catch return null;
                if (!params.only(&.{ .start, .object, .base })) return null;
                const ref = params.ref() catch return null;
                const oid = if (ref) |value| if (value.kind == .object) value.value else return null else "";
                const file = pathValue(segments.rest()) orelse return null;
                return forkDiffRoute(identity, id, oid, params.values.get(.base) orelse "", params.start() orelse return null, file.slice());
            }
            if (std.mem.eql(u8, tab, files_seg)) {
                params.scanPairs(&segments) catch return null;
                if (!params.only(&.{ .line, .object, .find })) return null;
                const line = params.line() orelse return null;
                const ref = params.ref() catch return null;
                const oid = if (ref) |value| if (value.kind == .object) value.value else return null else "";
                const file_path = pathValue(segments.rest()) orelse return null;
                var route = forkFilesRoute(identity, id, oid, file_path.slice(), line) orelse return null;
                if (params.values.get(.find)) |find| route.fork_files.find = Array(find_route_max_len).from(find) orelse return null;
                return route;
            }
            if (std.mem.eql(u8, tab, commits_seg)) {
                params.scanPairs(&segments) catch return null;
                if (!params.only(&.{.object})) return null;
                const ref = params.ref() catch return null;
                const oid = if (ref) |value| if (value.kind == .object) value.value else return null else "";
                if (std.mem.eql(u8, segments.rest(), message_seg))
                    return if (oid.len != 0) forkCommitMessageRoute(identity, id, oid) else null;
                return if (segments.rest().len == 0) forkCommitsRoute(identity, id, oid) else null;
            }
            if (std.mem.eql(u8, tab, "delete")) return if (segments.next() == null) forkDeleteRoute(identity, id) else null;
            if (std.mem.eql(u8, tab, "repo")) return if (isNewTail(&segments)) forkRepoNewRoute(identity, id) else null;
            if (std.mem.eql(u8, tab, "user")) return switch (userTail(&segments) orelse return null) {
                .new => forkUserNewRoute(identity, id),
                .tab => |user_tab| (forkUserRoute(identity, id) orelse return null).withUserTab(user_tab),
            };
            return null;
        }
        // "<username>:<reponame>[/<tab tail>]"; the bare pair is the files root
        if (std.mem.indexOfScalar(u8, first, ':') != null) {
            _ = RepoIdentity.parse(first) orelse return null;
            if (segments.peek() != null) {
                return repoSubRoute(first, segments.rest());
            }
            return repoFilesRoute(first, null, "", "", 0);
        }
        // "home[/users[/search:<s>][/start:<n>]|/repo/new|/user/<tail>|/not-found]"
        if (std.mem.eql(u8, first, home_segment)) {
            const sub = segments.next() orelse return default;
            if (std.mem.eql(u8, sub, "users")) {
                const params = listParams(&segments, &.{ .start, .search }) orelse return null;
                return withEncodedSearch(.{ .home_users = .{ .start = params.start() orelse return null } }, params.values.get(.search) orelse "");
            }
            if (std.mem.eql(u8, sub, "repo")) return if (isNewTail(&segments)) .home_repo_new else null;
            if (std.mem.eql(u8, sub, "user")) return switch (userTail(&segments) orelse return null) {
                .new => .home_user_new,
                .tab => |user_tab| .{ .home_user = user_tab },
            };
            if (std.mem.eql(u8, sub, "not-found")) return if (segments.peek() == null) .not_found else null;
            return null;
        }
        // "<username>[/repos[/search:<s>][/start:<n>]|/forks|/repo/new|/user/<tail>]"
        evt.User.validateName(first) catch return null;
        const parsed = Array(evt.User.name_max_len).from(first) orelse return null;
        const sub = segments.next() orelse return .{ .user_repos = .{ .name = parsed } };
        if (std.mem.eql(u8, sub, "repos")) {
            const params = listParams(&segments, &.{ .start, .search }) orelse return null;
            return withEncodedSearch(.{ .user_repos = .{ .name = parsed, .start = params.start() orelse return null } }, params.values.get(.search) orelse "");
        }
        if (std.mem.eql(u8, sub, "forks")) return .{ .user_forks = .{ .name = parsed, .start = listStart(&segments) orelse return null } };
        if (std.mem.eql(u8, sub, "repo")) return if (isNewTail(&segments)) .{ .user_repo_new = parsed } else null;
        if (std.mem.eql(u8, sub, "user")) return switch (userTail(&segments) orelse return null) {
            .new => .{ .user_user_new = parsed },
            .tab => |user_tab| .{ .user_user = .{ .name = parsed, .tab = user_tab } },
        };
        return null; // unknown sub-path
    }

    // parse a local-mode url, which elides the "/<owner>:<name>" prefix:
    // "/" is the files root and the sub-paths follow directly.
    pub fn fromUrlLocal(path: []const u8) ?RoutablePage {
        if (std.mem.eql(u8, path, "/")) return repoFilesRoute("", null, "", "", 0);
        if (path.len < 2 or path[0] != '/') return null;
        return repoSubRoute("", path[1..]);
    }

    // a file's bytes, which `RepoLocation.rawUrl` links to
    pub const RawFile = struct {
        // "/<owner>:<name>", or "" in local mode
        base: []const u8,
        ref_or_oid: RefOrOid,
        // url-encoded, as routes hold it
        value: []const u8,
        path: Array(repo_route_max_len),
    };

    // parse a raw file url, anchored on its leading segments since a path may
    // hold anything
    pub fn fromRawUrl(path: []const u8, local: bool) ?RawFile {
        if (path.len < 2 or path[0] != '/') return null;
        var segments = std.mem.splitScalar(u8, path[1..], '/');
        const base = if (local) "" else path[0 .. 1 + (segments.next() orelse return null).len];
        if (!std.mem.eql(u8, segments.next() orelse return null, raw_seg)) return null;
        var params = Params{};
        params.scanPairs(&segments) catch return null;
        if (!params.only(&.{ .branch, .tag, .object })) return null;
        const ref = (params.ref() catch return null) orelse return null;
        return .{ .base = base, .ref_or_oid = ref.kind, .value = ref.value, .path = pathValue(segments.rest()) orelse return null };
    }

    pub const TarDownload = struct {
        // "/<owner>:<name>"
        base: []const u8,
        ref_or_oid: RefOrOid,
        // url-encoded, as routes hold it
        value: []const u8,
    };

    // parse the url of a branch's or tag's tar.gz
    pub fn fromTarUrl(path: []const u8) ?TarDownload {
        if (path.len < 2 or path[0] != '/') return null;
        var segments = std.mem.splitScalar(u8, path[1..], '/');
        const base = path[0 .. 1 + (segments.next() orelse return null).len];
        if (!std.mem.eql(u8, segments.next() orelse return null, tar_seg)) return null;
        var params = Params{};
        params.scanPairs(&segments) catch return null;
        if (!params.only(&.{ .branch, .tag })) return null;
        const ref = (params.ref() catch return null) orelse return null;
        if (segments.rest().len != 0) return null;
        return .{ .base = base, .ref_or_oid = ref.kind, .value = ref.value };
    }

    // a thread remove view's url: the thread, then any comment and attachment
    // it narrows to, then "remove"
    fn threadRemoveUrl(arena: *std.heap.ArenaAllocator, prefix: []const u8, comptime thread_seg: []const u8, selected: []const u8, comment: []const u8, attachment: []const u8) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(arena.allocator());
        try out.writer.print("{s}/" ++ thread_seg ++ "{s}", .{ prefix, selected });
        if (comment.len != 0) try out.writer.print("/" ++ comment_seg ++ "{s}", .{comment});
        if (attachment.len != 0) try out.writer.print("/" ++ attachment_seg ++ "{s}", .{attachment});
        try out.writer.writeAll("/remove");
        return out.written();
    }

    // the url prefix for a repo route's identity: "/<identity>", or ""
    // when the identity is elided.
    fn repoUrlPrefix(arena: *std.heap.ArenaAllocator, identity: []const u8) ![]const u8 {
        if (identity.len == 0) return "";
        return arena.allocator().print("/{s}", .{identity});
    }

    // true when the page builds at its content height on the web, letting the
    // browser scroll the whole page, rather than being pinned to the viewport
    pub fn fullHeight(self: RoutablePage) bool {
        return switch (self) {
            .repo_issues => |i| i.view == .resolve,
            .repo_patches => |p| p.view == .resolve,
            else => false,
        };
    }

    // the "owner:name" a repo route carries, null for any other route. the
    // result borrows the route, so it must outlive the slice.
    pub fn repoIdentity(self: *const RoutablePage) ?[]const u8 {
        return switch (self.*) {
            .repo_files => |*f| f.name.slice(),
            .repo_commits => |*c| c.name.slice(),
            .repo_diff => |*d| d.name.slice(),
            .repo_refs => |*r| r.name.slice(),
            .repo_issues => |*i| i.name.slice(),
            .repo_patches => |*p| p.name.slice(),
            .repo_discussions => |*t| t.name.slice(),
            .repo_events => |*e| e.name.slice(),
            .repo_undo => |*u| u.name.slice(),
            .repo_members => |*r| r.name.slice(),
            .repo_branches => |*b| b.name.slice(),
            .repo_user => |*u| u.name.slice(),
            .repo_settings, .repo_delete, .repo_repo_new, .repo_user_new => |*name| name.slice(),
            else => null,
        };
    }

    pub fn forkRoute(self: *const RoutablePage) ?*const ForkRoute {
        return switch (self.*) {
            .fork_patch => |*f| f,
            .fork_diff => |*d| &d.fork,
            .fork_files => |*f| &f.fork,
            .fork_commits => |*f| &f.fork,
            .fork_delete => |*f| f,
            .fork_repo_new => |*f| f,
            .fork_user_new => |*f| f,
            .fork_user => |*u| &u.fork,
            else => null,
        };
    }

    // the route this route's page lands on, with no tab or params: the users
    // list, a user's repos, or a repo's files root.
    pub fn pageRoot(self: RoutablePage) RoutablePage {
        return switch (self.parent()) {
            .home => .default,
            .user => switch (self) {
                .user_repos => |u| .{ .user_repos = .{ .name = u.name } },
                .user_forks => |u| .{ .user_repos = .{ .name = u.name } },
                .user_repo_new, .user_user_new => |name| .{ .user_repos = .{ .name = name } },
                .user_user => |u| .{ .user_repos = .{ .name = u.name } },
                else => self,
            },
            // every repo route stores the same identity, so it always fits
            .repo => repoFilesRoute(self.repoIdentity() orelse return self, null, "", "", 0) orelse self,
            .fork => blk: {
                const f = self.forkRoute() orelse break :blk self;
                break :blk forkPatchRoute(f.name.slice(), f.id.slice()) orelse self;
            },
            .not_found => self,
        };
    }

    pub fn parent(self: RoutablePage) PageKind {
        return switch (self) {
            .home_about, .home_users, .home_repo_new, .home_user_new, .home_user => .home,
            .user_repos, .user_forks, .user_repo_new, .user_user_new, .user_user => .user,
            .repo_files, .repo_commits, .repo_diff, .repo_refs, .repo_issues, .repo_patches, .repo_discussions, .repo_events, .repo_undo, .repo_settings, .repo_members, .repo_branches, .repo_delete, .repo_repo_new, .repo_user_new, .repo_user => .repo,
            .fork_patch, .fork_diff, .fork_files, .fork_commits, .fork_delete, .fork_repo_new, .fork_user_new, .fork_user => .fork,
            .not_found => .not_found,
        };
    }

    // the dir a trailing "path:<dir>" names: the percent-decoded remainder
    // (empty when absent, null when malformed)
    fn pathValue(rest: []const u8) ?Array(repo_route_max_len) {
        if (rest.len == 0) return .{};
        if (!std.mem.startsWith(u8, rest, path_seg)) return null;
        const dir = rest[path_seg.len..];
        if (dir.len == 0) return null;
        var encoded = Array(repo_route_max_len).from(dir) orelse return null;
        return Array(repo_route_max_len).from(std.Uri.percentDecodeInPlace(encoded.bytes[0..encoded.len]));
    }

    // a trailing "/path:<dir>" segment, percent-encoded
    fn writePath(writer: *std.Io.Writer, path: []const u8) !void {
        try writer.writeAll("/" ++ path_seg);
        try std.Uri.Component.formatPath(.{ .raw = path }, writer);
    }

    // a list route's tail: at most a "start:<n>" param, null on anything else
    // whether the rest of `segments` is exactly "new"
    fn isNewTail(segments: *std.mem.SplitIterator(u8, .scalar)) bool {
        const next = segments.next() orelse return false;
        return std.mem.eql(u8, next, "new") and segments.next() == null;
    }

    // the tail after a page's "user": none or "notifications" with an optional
    // "start:<n>", "settings", "delete", "keys" with an optional "key:<fingerprint>" and
    // removal confirmation, or "new"
    fn userTail(segments: *std.mem.SplitIterator(u8, .scalar)) ?union(enum) { new, tab: UserTab } {
        const word = segments.next() orelse return .{ .tab = .{} };
        if (std.mem.eql(u8, word, "new")) return if (segments.next() == null) .new else null;
        return switch (std.meta.stringToEnum(UserView, word) orelse return null) {
            .settings => if (segments.next() == null) .{ .tab = .{ .view = .settings } } else null,
            .delete => if (segments.next() == null) .{ .tab = .{ .view = .delete } } else null,
            .keys => .{ .tab = keysTab(segments) orelse return null },
            .notifications => .{ .tab = .{ .start = listStart(segments) orelse return null } },
        };
    }

    fn keysTab(segments: *std.mem.SplitIterator(u8, .scalar)) ?UserTab {
        var params = Params{};
        const word = params.scanTail(segments) catch return null;
        if (!params.only(&.{.key})) return null;
        var tab: UserTab = .{ .view = .keys };
        if (params.values.get(.key)) |encoded| {
            var buf: [3 * evt.User.fingerprint_len]u8 = undefined;
            if (encoded.len > buf.len) return null;
            @memcpy(buf[0..encoded.len], encoded);
            tab.key = Array(evt.User.fingerprint_len).from(std.Uri.percentDecodeInPlace(buf[0..encoded.len])) orelse return null;
        }
        if (word) |value| {
            if (!std.mem.eql(u8, value, remove_key_word) or tab.key.len == 0) return null;
            tab.remove_key = true;
        }
        return tab;
    }

    fn listStart(segments: *std.mem.SplitIterator(u8, .scalar)) ?usize {
        const params = listParams(segments, &.{.start}) orelse return null;
        return params.start();
    }

    // a list route's tail of `allowed` params, null on anything else
    fn listParams(segments: *std.mem.SplitIterator(u8, .scalar), allowed: []const Params.ParamKey) ?Params {
        var params = Params{};
        const word = params.scanTail(segments) catch return null;
        if (word != null or !params.only(allowed)) return null;
        return params;
    }

    // a searchable list url's search and window segments, each optional
    fn writeListWindow(writer: *std.Io.Writer, search: []const u8, start: usize) !void {
        if (search.len != 0) try writer.print("/" ++ search_seg ++ "{s}", .{search});
        if (start != 0) try writer.print("/" ++ start_seg ++ "{d}", .{start});
    }

    // parse the sub-path after a repo route's identity ("" for a local
    // route): a tab keyword followed by "key:value" params in any order, plus
    // the files tab's trailing "path:<dir>".
    fn repoSubRoute(pair: []const u8, sub: []const u8) ?RoutablePage {
        var segments = std.mem.splitScalar(u8, sub, '/');
        const tab = segments.next() orelse return null;
        var params = Params{};
        if (std.mem.eql(u8, tab, "repo")) {
            const word = segments.peek() orelse return null;
            if (std.mem.eql(u8, word, "settings")) {
                _ = segments.next();
                return if (segments.next() == null) repoSettingsRoute(pair) else null;
            }
            if (std.mem.eql(u8, word, "members")) {
                _ = segments.next();
                const confirm_word = params.scanTail(&segments) catch return null;
                if (!params.only(&.{ .user, .start })) return null;
                var route = repoMembersRoute(pair, params.start() orelse return null) orelse return null;
                if (params.values.get(.user)) |user| route.repo_members.user = Array(evt.User.name_max_len).from(user) orelse return null;
                if (confirm_word) |value| {
                    // only taking a role away asks first, and it names whose
                    const action = std.meta.stringToEnum(Repo.Members.Action, value) orelse return null;
                    if ((action != .revoke and action != .demote) or route.repo_members.user.len == 0) return null;
                    route.repo_members.confirm = action;
                }
                return route;
            }
            if (std.mem.eql(u8, word, "branches")) {
                _ = segments.next();
                if ((params.scanTail(&segments) catch return null) != null) return null;
                if (!params.only(&.{.branch})) return null;
                var route = repoBranchesRoute(pair) orelse return null;
                if (params.values.get(.branch)) |branch| route.repo_branches.branch = Array(ref_route_max_len).from(branch) orelse return null;
                return route;
            }
            if (std.mem.eql(u8, word, "delete")) {
                _ = segments.next();
                return if (segments.next() == null) repoDeleteRoute(pair) else null;
            }
            return if (isNewTail(&segments)) .{ .repo_repo_new = Array(repo_route_max_len).from(pair) orelse return null } else null;
        }
        if (std.mem.eql(u8, tab, "user")) return switch (userTail(&segments) orelse return null) {
            .new => .{ .repo_user_new = Array(repo_route_max_len).from(pair) orelse return null },
            .tab => |user_tab| .{ .repo_user = .{ .name = Array(repo_route_max_len).from(pair) orelse return null, .tab = user_tab } },
        };
        if (std.mem.eql(u8, tab, "refs")) {
            const word = params.scanTail(&segments) catch return null;
            if (word != null or !params.only(&.{ .branch, .tag, .search })) return null;
            const ref = params.ref() catch return null;
            const kind: RefKind = if (ref) |r| std.meta.stringToEnum(RefKind, @tagName(r.kind)) orelse return null else .branch;
            const from = if (ref) |r| r.value else "";
            return withEncodedSearch(repoRefsRoute(pair, kind, from), params.values.get(.search) orelse "");
        }
        if (std.mem.startsWith(u8, tab, issue_seg)) {
            const issue_id = tab[issue_seg.len..];
            if (issue_id.len == 0) return null;
            if (segments.peek()) |tail| {
                if (std.mem.startsWith(u8, tail, comment_seg)) {
                    _ = segments.next();
                    const comment_id = tail[comment_seg.len..];
                    if (comment_id.len == 0) return null;
                    const word = params.scanTail(&segments) catch return null;
                    if (word) |last| {
                        if (std.mem.eql(u8, last, "remove")) return if (params.only(&.{.attachment})) repoThreadRemoveRoute(.issue, pair, issue_id, comment_id, params.values.get(.attachment) orelse "") else null;
                        if (!params.only(&.{})) return null;
                        if (std.mem.eql(u8, last, "new")) return repoThreadCommentNewRoute(.issue, pair, issue_id, comment_id);
                        if (std.mem.eql(u8, last, "edit")) return repoThreadCommentEditRoute(.issue, pair, issue_id, comment_id);
                        return null;
                    }
                    if (!params.only(&.{.start})) return null;
                    return repoThreadCommentRoute(.issue, pair, issue_id, comment_id, params.start() orelse return null);
                }
            }
            const word = params.scanTail(&segments) catch return null;
            if (word) |tail| {
                if (std.mem.eql(u8, tail, "new")) return if (params.only(&.{})) repoThreadCommentNewRoute(.issue, pair, issue_id, "") else null;
                if (std.mem.eql(u8, tail, "edit")) return if (params.only(&.{})) repoThreadEditRoute(.issue, pair, issue_id) else null;
                if (std.mem.eql(u8, tail, "remove")) return if (params.only(&.{.attachment})) repoThreadRemoveRoute(.issue, pair, issue_id, "", params.values.get(.attachment) orelse "") else null;
                if (std.mem.eql(u8, tail, "description")) return if (params.only(&.{})) repoThreadDescriptionRoute(.issue, pair, issue_id) else null;
                if (std.mem.eql(u8, tail, "resolve")) {
                    if (!params.only(&.{.theirs})) return null;
                    return repoIssuesResolveRoute(pair, issue_id, params.values.get(.theirs) orelse "");
                }
                return null;
            }
            if (!params.only(&.{ .start, .search })) return null;
            return withEncodedSearch(repoThreadCommentsRoute(.issue, pair, issue_id, params.start() orelse return null), params.values.get(.search) orelse "");
        }
        if (std.mem.startsWith(u8, tab, patch_seg)) {
            const patch_id = tab[patch_seg.len..];
            if (patch_id.len == 0) return null;
            if (segments.peek()) |tail| {
                if (std.mem.startsWith(u8, tail, comment_seg)) {
                    _ = segments.next();
                    const comment_id = tail[comment_seg.len..];
                    if (comment_id.len == 0) return null;
                    const word = params.scanTail(&segments) catch return null;
                    if (word) |last| {
                        if (std.mem.eql(u8, last, "remove")) return if (params.only(&.{.attachment})) repoThreadRemoveRoute(.patch, pair, patch_id, comment_id, params.values.get(.attachment) orelse "") else null;
                        if (!params.only(&.{})) return null;
                        if (std.mem.eql(u8, last, "new")) return repoThreadCommentNewRoute(.patch, pair, patch_id, comment_id);
                        if (std.mem.eql(u8, last, "edit")) return repoThreadCommentEditRoute(.patch, pair, patch_id, comment_id);
                        return null;
                    }
                    if (!params.only(&.{.start})) return null;
                    return repoThreadCommentRoute(.patch, pair, patch_id, comment_id, params.start() orelse return null);
                }
            }
            const word = params.scanTail(&segments) catch return null;
            if (word) |tail| {
                if (std.mem.eql(u8, tail, "new")) return if (params.only(&.{})) repoThreadCommentNewRoute(.patch, pair, patch_id, "") else null;
                if (std.mem.eql(u8, tail, "edit")) return if (params.only(&.{})) repoThreadEditRoute(.patch, pair, patch_id) else null;
                if (std.mem.eql(u8, tail, "publish")) return if (params.only(&.{})) repoPatchPublishRoute(pair, patch_id) else null;
                if (std.mem.eql(u8, tail, "merge")) return if (params.only(&.{})) repoPatchMergeRoute(pair, patch_id) else null;
                if (std.mem.eql(u8, tail, "remove")) return if (params.only(&.{.attachment})) repoThreadRemoveRoute(.patch, pair, patch_id, "", params.values.get(.attachment) orelse "") else null;
                if (std.mem.eql(u8, tail, "description")) return if (params.only(&.{})) repoThreadDescriptionRoute(.patch, pair, patch_id) else null;
                if (std.mem.eql(u8, tail, "resolve")) {
                    if (!params.only(&.{.theirs})) return null;
                    return repoPatchesResolveRoute(pair, patch_id, params.values.get(.theirs) orelse "");
                }
                return null;
            }
            if (!params.only(&.{ .start, .search })) return null;
            return withEncodedSearch(repoThreadCommentsRoute(.patch, pair, patch_id, params.start() orelse return null), params.values.get(.search) orelse "");
        }
        if (std.mem.startsWith(u8, tab, discuss_seg)) {
            const discussion_id = tab[discuss_seg.len..];
            if (discussion_id.len == 0) return null;
            if (segments.peek()) |tail| {
                if (std.mem.startsWith(u8, tail, comment_seg)) {
                    _ = segments.next();
                    const comment_id = tail[comment_seg.len..];
                    if (comment_id.len == 0) return null;
                    const word = params.scanTail(&segments) catch return null;
                    if (word) |last| {
                        if (std.mem.eql(u8, last, "remove")) return if (params.only(&.{.attachment})) repoThreadRemoveRoute(.discuss, pair, discussion_id, comment_id, params.values.get(.attachment) orelse "") else null;
                        if (!params.only(&.{})) return null;
                        if (std.mem.eql(u8, last, "new")) return repoThreadCommentNewRoute(.discuss, pair, discussion_id, comment_id);
                        if (std.mem.eql(u8, last, "edit")) return repoThreadCommentEditRoute(.discuss, pair, discussion_id, comment_id);
                        return null;
                    }
                    if (!params.only(&.{.start})) return null;
                    return repoThreadCommentRoute(.discuss, pair, discussion_id, comment_id, params.start() orelse return null);
                }
            }
            const word = params.scanTail(&segments) catch return null;
            if (word) |tail| {
                if (std.mem.eql(u8, tail, "new")) return if (params.only(&.{})) repoThreadCommentNewRoute(.discuss, pair, discussion_id, "") else null;
                if (std.mem.eql(u8, tail, "edit")) return if (params.only(&.{})) repoThreadEditRoute(.discuss, pair, discussion_id) else null;
                if (std.mem.eql(u8, tail, "remove")) return if (params.only(&.{.attachment})) repoThreadRemoveRoute(.discuss, pair, discussion_id, "", params.values.get(.attachment) orelse "") else null;
                if (std.mem.eql(u8, tail, "description")) return if (params.only(&.{})) repoThreadDescriptionRoute(.discuss, pair, discussion_id) else null;
                return null;
            }
            if (!params.only(&.{ .start, .search })) return null;
            return withEncodedSearch(repoThreadCommentsRoute(.discuss, pair, discussion_id, params.start() orelse return null), params.values.get(.search) orelse "");
        }
        if (std.mem.eql(u8, tab, "issues")) {
            // the word is a list view; a filter with neither is never emitted.
            const word = params.scanTail(&segments) catch return null;
            const w = word orelse return if (params.only(&.{})) repoIssuesRoute(pair, .open, "") else null;
            // the conflicts list windows by an issue id, not a number, so it
            // reads the start param raw
            if (std.mem.eql(u8, w, "conflicts")) {
                if (!params.only(&.{.start})) return null;
                return repoIssuesConflictsRoute(pair, params.values.get(.start) orelse "");
            }
            if (!params.only(&.{ .search, .start })) return null;
            const search_value = params.values.get(.search) orelse "";
            const start = params.values.get(.start) orelse "";
            if (std.meta.stringToEnum(evt.Issue.Status, w)) |status| return withEncodedSearch((repoIssuesRoute(pair, status, "") orelse return null).startingAt(start), search_value);
            if (start.len != 0) return null;
            if (std.mem.eql(u8, w, "labels")) return withEncodedSearch(repoThreadLabelsRoute(.issue, pair), search_value);
            if (std.mem.eql(u8, w, "new")) return if (search_value.len == 0) repoThreadNewRoute(.issue, pair) else null;
            return null;
        }
        if (std.mem.eql(u8, tab, "patches")) {
            const word = params.scanTail(&segments) catch return null;
            const view = word orelse return if (params.only(&.{})) repoPatchesRoute(pair, .open, "") else null;
            if (std.mem.eql(u8, view, "conflicts")) {
                if (!params.only(&.{.start})) return null;
                return repoPatchesConflictsRoute(pair, params.values.get(.start) orelse "");
            }
            if (!params.only(&.{ .search, .start })) return null;
            const search_value = params.values.get(.search) orelse "";
            const start = params.values.get(.start) orelse "";
            if (std.meta.stringToEnum(evt.Patch.StatusKind, view)) |status| return withEncodedSearch((repoPatchesRoute(pair, status, "") orelse return null).startingAt(start), search_value);
            if (std.mem.eql(u8, view, "drafts")) return if (search_value.len == 0) (repoPatchesDraftsRoute(pair) orelse return null).startingAt(start) else null;
            if (start.len != 0) return null;
            if (std.mem.eql(u8, view, "labels")) return withEncodedSearch(repoThreadLabelsRoute(.patch, pair), search_value);
            if (std.mem.eql(u8, view, "new")) return if (search_value.len == 0) repoThreadNewRoute(.patch, pair) else null;
            return null;
        }
        if (std.mem.eql(u8, tab, "discussions")) {
            const word = params.scanTail(&segments) catch return null;
            const view = word orelse return if (params.only(&.{})) repoDiscussionsRoute(pair, "") else null;
            if (!params.only(&.{ .search, .start })) return null;
            const search_value = params.values.get(.search) orelse "";
            const start = params.values.get(.start) orelse "";
            if (std.mem.eql(u8, view, "recent")) return withEncodedSearch((repoDiscussionsRoute(pair, "") orelse return null).startingAt(start), search_value);
            if (start.len != 0) return null;
            if (std.mem.eql(u8, view, "labels")) return withEncodedSearch(repoThreadLabelsRoute(.discuss, pair), search_value);
            if (std.mem.eql(u8, view, "new")) return if (search_value.len == 0) repoThreadNewRoute(.discuss, pair) else null;
            return null;
        }
        if (std.mem.eql(u8, tab, "undo")) {
            const word = segments.next();
            if (segments.next() != null) return null;
            const value = word orelse return repoUndoRoute(pair, null);
            return repoUndoRoute(pair, std.fmt.parseInt(u64, value, 10) catch return null);
        }
        if (std.mem.eql(u8, tab, "events")) {
            const word = params.scanTail(&segments) catch return null;
            if (!params.only(&.{.moment})) return null;
            const view = if (word) |value| std.meta.stringToEnum(EventsView, value) orelse return null else .active;
            return repoEventsRoute(pair, view, null, "", params.moment() catch return null);
        }
        if (std.mem.startsWith(u8, tab, "event:")) {
            const event_id = tab["event:".len..];
            const kind_segment = segments.next() orelse return null;
            if (!std.mem.startsWith(u8, kind_segment, "kind:")) return null;
            const kind = std.meta.stringToEnum(evt.EventKind, kind_segment["kind:".len..]) orelse return null;
            if (event_id.len == 0) return null;
            params.scanPairs(&segments) catch return null;
            if (!params.only(&.{.moment}) or segments.next() != null) return null;
            return repoEventsRoute(pair, .active, kind, event_id, params.moment() catch return null);
        }
        if (std.mem.eql(u8, tab, files_seg) or std.mem.eql(u8, tab, blame_seg)) {
            const line_history = std.mem.eql(u8, tab, blame_seg);
            params.scanPairs(&segments) catch return null;
            if (params.values.get(.patchrev)) |id| {
                // a patch revision's tree has no line history
                if (line_history or !params.only(&.{ .line, .patchrev })) return null;
                const file = pathValue(segments.rest()) orelse return null;
                return repoPatchRevFilesRoute(pair, id, file.slice(), params.line() orelse return null);
            }
            if (!params.only(&.{ .line, .branch, .tag, .object, .find })) return null;
            const line = params.line() orelse return null;
            const dir = pathValue(segments.rest()) orelse return null;
            // only a file has line history
            if (line_history and dir.len == 0) return null;
            const find = params.values.get(.find) orelse "";
            const ref = params.ref() catch return null;
            // a find route's `path` names the selected result, so unlike a
            // directory path it doesn't need a ref beside it
            var route = if (ref) |r|
                repoFilesRoute(pair, r.kind, r.value, dir.slice(), line) orelse return null
            else if (dir.len == 0 or find.len != 0)
                repoFilesRoute(pair, null, "", "", line) orelse return null
            else
                return null;
            if (find.len != 0) {
                route.repo_files.find = Array(find_route_max_len).from(find) orelse return null;
                route.repo_files.path = dir;
            }
            route.repo_files.line_history = line_history;
            return route;
        }
        if (std.mem.eql(u8, tab, commits_seg)) {
            params.scanPairs(&segments) catch return null;
            if (params.values.get(.merge)) |oid| {
                if (!params.only(&.{.merge}) or segments.next() != null) return null;
                return repoCommitsMergeRoute(pair, oid);
            }
            if (!params.only(&.{ .branch, .tag, .object, .base, .search, .from })) return null;
            const base_oid = params.values.get(.base) orelse "";
            const search = params.values.get(.search) orelse "";
            const from = params.values.get(.from) orelse "";
            const ref = (params.ref() catch return null) orelse {
                if (search.len != 0 or from.len != 0 or segments.rest().len != 0) return null;
                return repoCommitsRoute(pair, null, "", base_oid);
            };
            // the index covers branch and tag tips, so only they can be
            // searched or paged by commit; an object roots the list itself
            if ((search.len != 0 or from.len != 0) and ref.kind == .object) return null;
            const rest = segments.rest();
            var route = if (std.mem.eql(u8, rest, message_seg))
                repoCommitMessageRoute(pair, ref.kind, ref.value, base_oid) orelse return null
            else if (rest.len == 0)
                repoCommitsRoute(pair, ref.kind, ref.value, base_oid) orelse return null
            else if (search.len == 0 and base_oid.len == 0) blk: {
                const file = pathValue(rest) orelse return null;
                break :blk repoHistoryRoute(pair, ref.kind, ref.value, file.slice()) orelse return null;
            } else return null;
            if (search.len != 0) route.repo_commits.search = Array(search_route_max_len).from(search) orelse return null;
            if (from.len != 0) route.repo_commits.from = Array(ref_route_max_len).from(from) orelse return null;
            return route;
        }
        if (std.mem.eql(u8, tab, "diff")) {
            params.scanPairs(&segments) catch return null;
            if (params.values.get(.patchrev)) |id| {
                if (!params.only(&.{ .start, .patchrev })) return null;
                const file = pathValue(segments.rest()) orelse return null;
                return repoPatchRevDiffRoute(pair, id, params.start() orelse return null, file.slice());
            }
            if (!params.only(&.{ .start, .branch, .tag, .object, .base })) return null;
            const base_oid = params.values.get(.base) orelse return null;
            const start = params.start() orelse return null;
            const ref = params.ref() catch return null;
            const file = pathValue(segments.rest()) orelse return null;
            return repoDiffRoute(pair, if (ref) |r| r.kind else null, if (ref) |r| r.value else "", start, file.slice(), base_oid);
        }
        return null; // unknown sub-path
    }

    pub fn eql(a: RoutablePage, b: RoutablePage) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .home_users => |a_u| a_u.start == b.home_users.start and std.mem.eql(u8, a_u.search.slice(), b.home_users.search.slice()),
            .home_user => |a_t| a_t.eql(b.home_user),
            .user_repos => |a_u| std.mem.eql(u8, a_u.name.slice(), b.user_repos.name.slice()) and a_u.start == b.user_repos.start and std.mem.eql(u8, a_u.search.slice(), b.user_repos.search.slice()),
            .user_forks => |a_u| std.mem.eql(u8, a_u.name.slice(), b.user_forks.name.slice()) and a_u.start == b.user_forks.start,
            .user_repo_new => |a_name| std.mem.eql(u8, a_name.slice(), b.user_repo_new.slice()),
            .user_user_new => |a_name| std.mem.eql(u8, a_name.slice(), b.user_user_new.slice()),
            .user_user => |a_u| std.mem.eql(u8, a_u.name.slice(), b.user_user.name.slice()) and a_u.tab.eql(b.user_user.tab),
            .repo_files => |a_f| std.mem.eql(u8, a_f.name.slice(), b.repo_files.name.slice()) and
                a_f.ref_kind == b.repo_files.ref_kind and
                std.mem.eql(u8, a_f.ref_value.slice(), b.repo_files.ref_value.slice()) and
                std.mem.eql(u8, a_f.patchrev_id.slice(), b.repo_files.patchrev_id.slice()) and
                std.mem.eql(u8, a_f.find.slice(), b.repo_files.find.slice()) and
                std.mem.eql(u8, a_f.path.slice(), b.repo_files.path.slice()) and
                a_f.line == b.repo_files.line and
                a_f.line_history == b.repo_files.line_history,
            .repo_commits => |a_c| std.mem.eql(u8, a_c.name.slice(), b.repo_commits.name.slice()) and
                a_c.ref_or_oid == b.repo_commits.ref_or_oid and
                std.mem.eql(u8, a_c.value.slice(), b.repo_commits.value.slice()) and
                std.mem.eql(u8, a_c.base_oid.slice(), b.repo_commits.base_oid.slice()) and
                std.mem.eql(u8, a_c.search.slice(), b.repo_commits.search.slice()) and
                std.mem.eql(u8, a_c.from.slice(), b.repo_commits.from.slice()) and
                std.mem.eql(u8, a_c.merge.slice(), b.repo_commits.merge.slice()) and
                a_c.message == b.repo_commits.message and
                std.mem.eql(u8, a_c.path.slice(), b.repo_commits.path.slice()),
            .repo_diff => |a_d| std.mem.eql(u8, a_d.name.slice(), b.repo_diff.name.slice()) and
                a_d.ref_or_oid == b.repo_diff.ref_or_oid and
                std.mem.eql(u8, a_d.value.slice(), b.repo_diff.value.slice()) and
                std.mem.eql(u8, a_d.base_oid.slice(), b.repo_diff.base_oid.slice()) and
                std.mem.eql(u8, a_d.patchrev_id.slice(), b.repo_diff.patchrev_id.slice()) and
                a_d.start == b.repo_diff.start and std.mem.eql(u8, a_d.path.slice(), b.repo_diff.path.slice()),
            .repo_refs => |a_r| std.mem.eql(u8, a_r.name.slice(), b.repo_refs.name.slice()) and a_r.kind == b.repo_refs.kind and std.mem.eql(u8, a_r.from.slice(), b.repo_refs.from.slice()) and std.mem.eql(u8, a_r.search.slice(), b.repo_refs.search.slice()),
            .repo_issues => |a_i| std.mem.eql(u8, a_i.name.slice(), b.repo_issues.name.slice()) and
                std.mem.eql(u8, a_i.search.slice(), b.repo_issues.search.slice()) and
                std.mem.eql(u8, a_i.selected.slice(), b.repo_issues.selected.slice()) and
                std.mem.eql(u8, a_i.theirs.slice(), b.repo_issues.theirs.slice()) and
                a_i.view == b.repo_issues.view and
                a_i.comments_start == b.repo_issues.comments_start and
                std.mem.eql(u8, a_i.comment.slice(), b.repo_issues.comment.slice()) and
                a_i.start == b.repo_issues.start,
            .repo_discussions => |a_t| std.mem.eql(u8, a_t.name.slice(), b.repo_discussions.name.slice()) and
                std.mem.eql(u8, a_t.search.slice(), b.repo_discussions.search.slice()) and
                std.mem.eql(u8, a_t.selected.slice(), b.repo_discussions.selected.slice()) and
                a_t.view == b.repo_discussions.view and
                a_t.comments_start == b.repo_discussions.comments_start and
                std.mem.eql(u8, a_t.comment.slice(), b.repo_discussions.comment.slice()) and
                a_t.start == b.repo_discussions.start,
            .repo_patches => |a_p| std.mem.eql(u8, a_p.name.slice(), b.repo_patches.name.slice()) and
                std.mem.eql(u8, a_p.search.slice(), b.repo_patches.search.slice()) and
                std.mem.eql(u8, a_p.selected.slice(), b.repo_patches.selected.slice()) and
                std.mem.eql(u8, a_p.theirs.slice(), b.repo_patches.theirs.slice()) and
                a_p.view == b.repo_patches.view and
                a_p.comments_start == b.repo_patches.comments_start and
                std.mem.eql(u8, a_p.comment.slice(), b.repo_patches.comment.slice()) and
                a_p.start == b.repo_patches.start,
            .repo_undo => |a_u| std.mem.eql(u8, a_u.name.slice(), b.repo_undo.name.slice()) and
                a_u.index == b.repo_undo.index,
            .repo_events => |a_e| std.mem.eql(u8, a_e.name.slice(), b.repo_events.name.slice()) and
                a_e.view == b.repo_events.view and
                a_e.moment == b.repo_events.moment and
                a_e.kind == b.repo_events.kind and
                std.mem.eql(u8, a_e.selected.slice(), b.repo_events.selected.slice()),
            .repo_repo_new => |a_name| std.mem.eql(u8, a_name.slice(), b.repo_repo_new.slice()),
            .repo_user_new => |a_name| std.mem.eql(u8, a_name.slice(), b.repo_user_new.slice()),
            .repo_settings => |a_name| std.mem.eql(u8, a_name.slice(), b.repo_settings.slice()),
            .repo_members => |a_r| std.mem.eql(u8, a_r.name.slice(), b.repo_members.name.slice()) and
                a_r.start == b.repo_members.start and
                std.mem.eql(u8, a_r.user.slice(), b.repo_members.user.slice()) and
                a_r.confirm == b.repo_members.confirm,
            .repo_branches => |a_b| std.mem.eql(u8, a_b.name.slice(), b.repo_branches.name.slice()) and
                std.mem.eql(u8, a_b.branch.slice(), b.repo_branches.branch.slice()),
            .repo_delete => |a_name| std.mem.eql(u8, a_name.slice(), b.repo_delete.slice()),
            .repo_user => |a_u| std.mem.eql(u8, a_u.name.slice(), b.repo_user.name.slice()) and a_u.tab.eql(b.repo_user.tab),
            .fork_patch => |a_f| std.mem.eql(u8, a_f.name.slice(), b.fork_patch.name.slice()) and std.mem.eql(u8, a_f.id.slice(), b.fork_patch.id.slice()),
            .fork_diff => |a_d| std.mem.eql(u8, a_d.fork.name.slice(), b.fork_diff.fork.name.slice()) and
                std.mem.eql(u8, a_d.fork.id.slice(), b.fork_diff.fork.id.slice()) and
                std.mem.eql(u8, a_d.oid.slice(), b.fork_diff.oid.slice()) and
                std.mem.eql(u8, a_d.base_oid.slice(), b.fork_diff.base_oid.slice()) and
                a_d.start == b.fork_diff.start and std.mem.eql(u8, a_d.path.slice(), b.fork_diff.path.slice()),
            .fork_files => |a_f| std.mem.eql(u8, a_f.fork.name.slice(), b.fork_files.fork.name.slice()) and
                std.mem.eql(u8, a_f.fork.id.slice(), b.fork_files.fork.id.slice()) and
                std.mem.eql(u8, a_f.oid.slice(), b.fork_files.oid.slice()) and
                std.mem.eql(u8, a_f.find.slice(), b.fork_files.find.slice()) and
                std.mem.eql(u8, a_f.path.slice(), b.fork_files.path.slice()) and
                a_f.line == b.fork_files.line,
            .fork_commits => |a_c| std.mem.eql(u8, a_c.fork.name.slice(), b.fork_commits.fork.name.slice()) and
                std.mem.eql(u8, a_c.fork.id.slice(), b.fork_commits.fork.id.slice()) and
                std.mem.eql(u8, a_c.oid.slice(), b.fork_commits.oid.slice()) and
                a_c.message == b.fork_commits.message,
            .fork_delete => |a_f| std.mem.eql(u8, a_f.name.slice(), b.fork_delete.name.slice()) and std.mem.eql(u8, a_f.id.slice(), b.fork_delete.id.slice()),
            .fork_repo_new => |a_f| std.mem.eql(u8, a_f.name.slice(), b.fork_repo_new.name.slice()) and std.mem.eql(u8, a_f.id.slice(), b.fork_repo_new.id.slice()),
            .fork_user_new => |a_f| std.mem.eql(u8, a_f.name.slice(), b.fork_user_new.name.slice()) and std.mem.eql(u8, a_f.id.slice(), b.fork_user_new.id.slice()),
            .fork_user => |a_u| std.mem.eql(u8, a_u.fork.name.slice(), b.fork_user.fork.name.slice()) and
                std.mem.eql(u8, a_u.fork.id.slice(), b.fork_user.fork.id.slice()) and
                a_u.tab.eql(b.fork_user.tab),
            else => true,
        };
    }

    // true when following a link from `b` to `a` (both repo routes) should reload
    // rather than stay in page
    pub fn repoPageChanged(a: RoutablePage, b: RoutablePage) bool {
        if (a.parent() != .repo or b.parent() != .repo) return false;
        if (std.meta.activeTag(a) == .repo_refs and std.meta.activeTag(b) == .repo_refs and
            a.repo_refs.from.len == 0 and b.repo_refs.from.len == 0)
            return !std.mem.eql(u8, a.repo_refs.name.slice(), b.repo_refs.name.slice());
        return !a.eql(b);
    }

    pub fn forkPageChanged(a: RoutablePage, b: RoutablePage) bool {
        return a.parent() == .fork and b.parent() == .fork and !a.eql(b);
    }

    // true when `a` and `b` are different users' pages, different tabs of one
    // user's page, or the same list paginated to a different window or search.
    // the header's tab switches are in-page `ai:` links, which never ask this.
    pub fn userPageChanged(a: RoutablePage, b: RoutablePage) bool {
        if (a.userPageName()) |a_name| if (b.userPageName()) |b_name| {
            if (!std.mem.eql(u8, a_name, b_name) or std.meta.activeTag(a) != std.meta.activeTag(b)) return true;
        };
        return switch (a) {
            .user_repos => |aa| switch (b) {
                .user_repos => |bb| std.mem.eql(u8, aa.name.slice(), bb.name.slice()) and !a.eql(b),
                else => false,
            },
            .user_forks => |aa| switch (b) {
                .user_forks => |bb| std.mem.eql(u8, aa.name.slice(), bb.name.slice()) and aa.start != bb.start,
                else => false,
            },
            .user_user => |aa| switch (b) {
                .user_user => |bb| std.mem.eql(u8, aa.name.slice(), bb.name.slice()) and !a.eql(b),
                else => false,
            },
            else => false,
        };
    }

    // the user a user page belongs to, or null for any other page
    fn userPageName(self: *const RoutablePage) ?[]const u8 {
        return switch (self.*) {
            .user_repos => |*page| page.name.slice(),
            .user_forks => |*page| page.name.slice(),
            .user_user => |*page| page.name.slice(),
            .user_repo_new, .user_user_new => |*name| name.slice(),
            else => null,
        };
    }

    // true when `a` and `b` are the same home list tab paginated to a different
    // window or search. switching tabs is in-page, so only a changed `start` or
    // search on the same tab navigates.
    pub fn homePageChanged(a: RoutablePage, b: RoutablePage) bool {
        return switch (a) {
            .home_users => switch (b) {
                .home_users => !a.eql(b),
                else => false,
            },
            .home_user => switch (b) {
                .home_user => !a.eql(b),
                else => false,
            },
            else => false,
        };
    }
};

// a `RefOrOid` resolved against an on-disk repo to the commit oid it points at
fn isUnreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~';
}

// percent-encode a ref name for use as a single url path segment.
pub fn urlEncodeRef(allocator: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try std.Uri.Component.percentEncode(&out.writer, raw, isUnreserved);
    return try out.toOwnedSlice();
}

// a resolved ref/oid for a repo opened with `repo_kind`/`repo_opts`
pub fn ResolvedRefOrOid(comptime repo_kind: rp.RepoKind, comptime repo_opts: rp.RepoOpts(repo_kind)) type {
    return struct {
        pub const hex_len = hash.hexLen(repo_opts.hash);

        // the concrete ref/oid (a null request resolves to the default branch)
        ref_or_oid: RoutablePage.RefOrOid,
        // its branch/tag name or oid, url-encoded (ref names may contain '/', so
        // the route layer — which splits on '/' — stores them encoded). duped
        // into `aa`.
        value: []const u8,
        // the commit oid it points at
        oid: [hex_len]u8,

        const Self = @This();

        // resolve a requested ref/oid (null = the repo's default branch) to a
        // concrete ref/oid plus the commit oid it points at. `requested_value` is
        // the url-encoded form (as it appears in the route). null when it doesn't
        // resolve (an unknown branch/tag, or a malformed/unknown oid).
        pub fn init(
            repo: *rp.Repo(repo_kind, repo_opts),
            io: std.Io,
            aa: std.mem.Allocator,
            requested_ref_or_oid: ?RoutablePage.RefOrOid,
            requested_value: []const u8,
        ) !?Self {
            var ref_or_oid: RoutablePage.RefOrOid = requested_ref_or_oid orelse .branch;
            // the decoded ref name / oid to look up. a named ref arrives url-encoded.
            var value: []const u8 = if (requested_ref_or_oid == null)
                requested_value
            else
                std.Uri.percentDecodeInPlace(try aa.dupe(u8, requested_value));
            // no ref named: fall back to HEAD's branch (or its oid when detached).
            var head_buf: [rf.MAX_REF_CONTENT_SIZE]u8 = undefined;
            if (requested_ref_or_oid == null) {
                if (repo.head(io, &head_buf)) |head| switch (head) {
                    .ref => |r| {
                        ref_or_oid = .branch;
                        value = r.name;
                    },
                    .oid => |o| {
                        ref_or_oid = .object;
                        value = o;
                    },
                } else |_| {}
            }

            var oid: [hex_len]u8 = undefined;
            switch (ref_or_oid) {
                .object => {
                    if (value.len != hex_len) return null;
                    @memcpy(&oid, value);
                },
                .branch, .tag => {
                    const ref_kind: rf.RefKind = if (ref_or_oid == .branch) .head else .tag;
                    oid = (repo.readRef(io, .{ .kind = ref_kind, .name = value }) catch null) orelse return null;
                },
            }
            // store url-encoded so the route layer can hold the value verbatim.
            return .{ .ref_or_oid = ref_or_oid, .value = try urlEncodeRef(aa, value), .oid = oid };
        }
    };
}

// who a repo page is built for, which picks the actions it shows
pub const Viewer = struct {
    role: evt.Repo.Role,
    email: []const u8,

    // the session's viewer of a repo it holds `role` in, or null when logged
    // out. local mode owns everything.
    pub fn init(session: *Session, arena: *std.heap.ArenaAllocator, role: evt.Repo.Role) !?Viewer {
        if (session.data.host_kind == .local) return .{ .role = .owner, .email = "" };
        const user_id = session.userId() orelse return null;
        const moment = session.haxy_moment orelse unreachable;
        const user = (try activeUser(moment, arena, user_id)) orelse return null;
        return .{ .role = role, .email = user.event.email };
    }
};

// a repo a page shows, and what its viewer may do there
pub const RepoHandle = struct {
    location: RoutablePage.RepoLocation,
    viewer: ?Viewer = null,
    // only a public repo can be cloned over http
    read_access: evt.Repo.Access = .private,
    // the default branch tip has a torrent
    torrent: bool = false,

    pub fn dupe(self: RepoHandle, allocator: std.mem.Allocator) !RepoHandle {
        var copy = self;
        copy.location = try self.location.dupe(allocator);
        return copy;
    }

    // pushing, and seeing the events and undo tabs. local mode is always owner.
    pub fn canWrite(self: RepoHandle) bool {
        const viewer = self.viewer orelse return false;
        return viewer.role.atLeast(.write);
    }

    pub fn canUndo(self: RepoHandle) bool {
        const viewer = self.viewer orelse return false;
        return viewer.role == .owner;
    }
};

// where a repo page reads its on-disk repo from
pub const RepoSource = struct {
    path: []const u8,
    repo_kind: rp.RepoKind,
    // the user's global git config, so local mode picks up their identity and
    // their signing and ssh settings. null on the server paths, which must not
    // read whoever runs the server.
    global_config_path: ?[]const u8 = null,
    // where scratch databases go, or null for the repo's dir
    temp_path: ?[]const u8 = null,

    // snapshots can be read from any website, so they must not reveal where repos live on disk
    pub fn jsonStringify(self: RepoSource, jw: anytype) !void {
        try jw.write(.{ .path = "", .repo_kind = self.repo_kind });
    }

    pub fn localInitOpts(self: RepoSource) rp.InitOpts {
        return .{ .path = self.path, .global_config_path = self.global_config_path, .temp_path = self.temp_path };
    }

    pub fn hasBranch(self: RepoSource, io: std.Io, allocator: std.mem.Allocator, branch: []const u8) !bool {
        if (!xit.ref.validateName(branch)) return false;
        return switch (self.repo_kind) {
            inline else => |repo_kind| blk: {
                var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, self.localInitOpts());
                defer any_repo.deinit(io, allocator);
                break :blk switch (any_repo) {
                    inline else => |*repo| (try repo.readRef(io, .{ .kind = .head, .name = branch })) != null,
                };
            },
        };
    }

    // whether the actor may change the event `id` names
    pub fn canModify(
        self: RepoSource,
        io: std.Io,
        allocator: std.mem.Allocator,
        actor: Actor,
        kind: evt.EventKind,
        id: *const [evt.event_id_size]u8,
    ) !bool {
        // a role that may change an event with no author needs no read
        if (actor.role.canModify(actor.author.email, null)) return true;

        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        return switch (self.repo_kind) {
            inline else => |repo_kind| blk: {
                var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, self.localInitOpts());
                defer any_repo.deinit(io, allocator);
                break :blk switch (any_repo) {
                    inline else => |*repo| actor.role.canModify(actor.author.email, try evt.readAuthorEmail(repo_kind, repo.self_repo_opts, io, allocator, &arena, repo, kind, id)),
                };
            },
        };
    }
};

// who a write acts as and the role they hold in its repo
// the thread button that changes the viewer's notifications, named by its label
pub const NotifyAction = enum { subscribe, mute };

pub const Actor = struct {
    author: evt.CommitAuthor,
    // local mode has no accounts, so it has no user id
    user_id: ?[evt.event_id_size]u8 = null,
    role: evt.Repo.Role,
    // the repo owner's id, which local mode lacks
    repo_user_id: ?[evt.event_id_size]u8 = null,
};

pub const Authorization = union(enum) {
    actor: Actor,
    login_required,
    repo_not_found,
    forbidden,
};

// the account `user_id` names, or null once it has been removed. a user id is
// checked here wherever one enters, so the role lookups can trust theirs.
pub fn activeUser(
    moment: evt.AdminDB.HashMap(.read_only),
    arena: *std.heap.ArenaAllocator,
    user_id: [evt.event_id_size]u8,
) !?evt.User.Record {
    const user = (try evt.User.readById(evt.AdminDB, evt.admin_repo_opts.hash, moment, arena, &user_id)) orelse return null;
    return if (user.removed) null else user;
}

// what the typed assignee resolves to
pub const AssigneeLookup = union(enum) {
    email: []const u8,
    failure: Session.FormFeedback.AssignmentFailure,
};

// the email `text` assigns: itself when it holds an @, else the email of the
// user it names. a null moment is local mode, which has no users to look up.
pub fn assigneeEmail(moment_maybe: ?evt.AdminDB.HashMap(.read_only), arena: *std.heap.ArenaAllocator, text: []const u8) !AssigneeLookup {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (std.mem.indexOfScalar(u8, trimmed, '@') != null) return .{ .email = trimmed };
    const moment = moment_maybe orelse return .{ .failure = .not_an_email };
    const user_id = (try evt.User.readIdByName(evt.AdminDB, evt.admin_repo_opts.hash, moment, trimmed)) orelse return .{ .failure = .not_found };
    const user = (try activeUser(moment, arena, user_id)) orelse return .{ .failure = .not_found };
    return .{ .email = user.event.email };
}

// whether the user may write to the repo `identity` names with at least
// `min_role`, and to the `thread_kind` tab when there is one
pub fn authorizeUser(
    io: std.Io,
    moment: evt.AdminDB.HashMap(.read_only),
    arena: *std.heap.ArenaAllocator,
    users_path: []const u8,
    user_id: [evt.event_id_size]u8,
    identity: []const u8,
    min_role: evt.Repo.Role,
    thread_kind: ?evt.EventKind,
) !Authorization {
    const user = (try activeUser(moment, arena, user_id)) orelse return .login_required;

    const owner_repo = evt.parseOwnerRepoPath(identity) orelse return .repo_not_found;
    const repo = (try evt.readRepoByOwnerAndName(io, arena.child_allocator, arena, moment, users_path, owner_repo.owner, owner_repo.name, user_id)) orelse return .repo_not_found;
    // a repo the user can't read doesn't exist to them
    const role = repo.role orelse return .repo_not_found;
    if (!role.atLeast(min_role)) return .forbidden;
    if (thread_kind) |kind| {
        // a tab that is off doesn't exist
        const tab_role = repo.repo.event.threadRole(kind) orelse return .repo_not_found;
        if (!role.atLeast(tab_role)) return .forbidden;
    }
    return .{ .actor = .{
        .author = .{ .name = user.event.name, .email = user.event.email },
        .user_id = user_id,
        .role = role,
        .repo_user_id = try evt.parseEventId(&repo.repo.event.user_id),
    } };
}

// events created in local mode have no account behind them, so the commit
// author comes from the repo's config, which the global config feeds into.
pub const local_author_fallback = evt.CommitAuthor{ .name = "haxy", .email = "user@haxy" };

pub fn localAuthor(
    src: RepoSource,
    io: std.Io,
    allocator: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
) !evt.CommitAuthor {
    switch (src.repo_kind) {
        inline else => |repo_kind| {
            var any_repo = rp.AnyRepo(repo_kind, .{}).open(io, allocator, src.localInitOpts()) catch return local_author_fallback;
            defer any_repo.deinit(io, allocator);

            switch (any_repo) {
                inline else => |*repo| {
                    var config = try repo.listConfig(io, allocator);
                    defer config.deinit();

                    const user = config.sections.get("user") orelse return local_author_fallback;
                    const name = user.get("name") orelse return local_author_fallback;
                    const email = user.get("email") orelse return local_author_fallback;
                    return .{
                        .name = try arena.allocator().dupe(u8, name),
                        .email = try arena.allocator().dupe(u8, email),
                    };
                },
            }
        },
    }
}

// per-connection mutable state. each SSH session / web session / local TUI
// run gets its own.
pub const Session = struct {
    data: Data = .{},
    // session-lifetime allocations: login/user_id, persisted prefs, queued
    // actions. lives as long as the connection.
    arena: *std.heap.ArenaAllocator,
    // current page's allocations: page data and the page-scoped strings widgets
    // build (form actions, links). owned by Nav, swapped on each navigation, so
    // it doesn't accumulate over a long-lived session. on the web/wasm paths,
    // where a render is one-shot, this points at the same arena as `arena`.
    page_arena: *std.heap.ArenaAllocator,
    haxy_moment: ?evt.AdminDB.HashMap(.read_only) = null, // db cursor (null on the wasm side)
    // filesystem io and the path to <server>/repos, for opening on-disk repos
    // during page construction. both null on wasm, which has no filesystem and
    // rebuilds pages from the serialized snapshot rather than from disk.
    io: ?std.Io = null,
    admin_repo: ?*rp.Repo(.xit, evt.admin_repo_opts) = null,
    users_path: ?[]const u8 = null,
    // where repos opened on the server paths put their scratch databases
    temp_path: ?[]const u8 = null,
    // the single on-disk repo this session views, when running in local mode
    // (haxy invoked with no arguments inside a repo). null on the server paths,
    // which resolve repos from the admin db instead.
    local: ?RepoSource = null,
    // focus id -> the live TextInput, refreshed each frame by the views that own
    // inputs. web/wasm form handling looks widgets up here by focus id.
    text_inputs: std.AutoHashMapUnmanaged(usize, *wgt.TextInput) = .empty,
    // focus id -> the url a search box's form posts to, so browsers without js can search
    search_actions: std.AutoHashMapUnmanaged(usize, []const u8) = .empty,
    // a narrow list-detail view's way back to its list, set by its build. the
    // web presses it on the browser's back button.
    list_back: ?usize = null,
    back: enum { unavailable, available, requested } = .unavailable,
    refresh_requested: bool = false, // set by input (ctrl+r)
    // a requested forward navigation. set this (via navigate) to move to a new
    // page; Nav.sync builds it and then copies it into current_page, clearing
    // this back to null. setting current_page directly only updates the url and
    // does not navigate.
    next_page: ?RoutablePage = null,
    is_terminal: bool = false, // true on remote SSH and local TUI
    color: bool = true, // false when NO_COLOR is set, which also hides the art
    // the terminal's reported default background, which the art blends toward
    terminal_background: ?Grid.Color.Rgb = null,
    // the web UI's url, for the TUI/SSH footer. null on the web itself (no
    // footer there).
    web_url: ?[]const u8 = null,
    // the authorized_keys line of the key an ssh session connected with
    ssh_key: ?[]const u8 = null,
    // where an ssh session logs its logins and signups
    server_log: ?ServerLog = null,
    // a host operation requested by a widget
    host_request: ?HostRequest = null,
    quit_requested: bool = false,

    pub const HostRequest = union(enum) {
        show_copyable_text: []const u8,
        sync_events,
        undo: RoutablePage.RepoUndoRoute,
    };

    pub const FormFeedback = union(enum) {
        pub const LoginFailure = enum { unknown_user, wrong_password };
        pub const ThreadFailure = enum { required_title };
        pub const PatchFailure = enum {
            required_title,
            invalid_target_branch,
            invalid_source_branch,
            same_branch,
            unrelated_branches,

            pub fn fromError(err: anyerror) ?PatchFailure {
                return switch (err) {
                    error.InvalidTargetBranch => .invalid_target_branch,
                    error.InvalidSourceBranch => .invalid_source_branch,
                    error.SameBranch => .same_branch,
                    error.UnrelatedBranches => .unrelated_branches,
                    else => null,
                };
            }
        };

        pub const RepoFailure = enum {
            required_name,
            invalid_name,
            name_taken,
            invalid_copy,

            pub fn fromError(err: anyerror) ?RepoFailure {
                return switch (err) {
                    error.NameEmpty => .required_name,
                    error.NameTooLong, error.InvalidName => .invalid_name,
                    error.NameTaken => .name_taken,
                    error.InvalidCopySource => .invalid_copy,
                    else => null,
                };
            }
        };

        pub const MembersFailure = enum { not_found, already_added };

        pub const BranchesFailure = enum {
            not_found,
            already_added,
            too_many,
            too_long,

            pub fn fromError(err: anyerror) ?BranchesFailure {
                return switch (err) {
                    error.BranchProtected => .already_added,
                    error.TooManyProtectedBranches => .too_many,
                    else => null,
                };
            }
        };

        pub const AssignmentFailure = enum { not_found, not_an_email, already_assigned };

        pub const DeleteFailure = enum { wrong_confirm, wrong_password };

        pub const KeyFailure = enum {
            invalid,
            unsupported,
            already_added,
            too_many,

            pub fn fromError(err: anyerror) ?KeyFailure {
                return switch (err) {
                    error.InvalidKey => .invalid,
                    error.UnsupportedKey => .unsupported,
                    error.KeyAdded => .already_added,
                    error.TooManyKeys => .too_many,
                    else => null,
                };
            }
        };

        pub const UserFailure = enum {
            required_name,
            invalid_name,
            name_taken,
            required_email,
            email_taken,
            required_password,
            password_mismatch,
            wrong_password,

            pub fn fromError(err: anyerror) ?UserFailure {
                return switch (err) {
                    error.NameEmpty => .required_name,
                    error.NameTooShort, error.NameTooLong, error.InvalidName => .invalid_name,
                    error.NameTaken => .name_taken,
                    error.EmailEmpty => .required_email,
                    error.EmailTaken => .email_taken,
                    error.PasswordEmpty => .required_password,
                    error.PasswordMismatch => .password_mismatch,
                    error.WrongPassword => .wrong_password,
                    else => null,
                };
            }
        };

        login: struct {
            failure: LoginFailure,
            username: []const u8,
        },
        user: struct {
            failure: UserFailure,
            // passwords are never retained
            fields: struct {
                name: []const u8,
                email: []const u8,
            },
        },
        user_settings: struct {
            failure: UserFailure,
            // passwords are never retained
            fields: struct { email: []const u8 },
        },
        user_keys: struct {
            failure: KeyFailure,
            key: []const u8,
        },
        repo: struct {
            failure: RepoFailure,
            fields: struct {
                name: []const u8,
                description: []const u8,
                hash: hash.HashKind,
                access: evt.Repo.Access,
                copy: []const u8,
            },
        },
        repo_settings: struct {
            failure: RepoFailure,
            fields: struct {
                name: []const u8,
                description: []const u8,
                access: evt.Repo.Access,
                discuss_role: ?evt.Repo.Role,
                issue_role: ?evt.Repo.Role,
                patch_role: ?evt.Repo.Role,
            },
        },
        repo_members: struct {
            failure: MembersFailure,
            name: []const u8,
        },
        repo_branches: struct {
            failure: BranchesFailure,
            name: []const u8,
            // whether it came from the default branch form, not the protect form
            default: bool = false,
        },
        assignment: struct {
            failure: AssignmentFailure,
            text: []const u8,
        },
        delete: struct {
            failure: DeleteFailure,
            // a page can hold two delete forms, so this names the failed one
            target: std.meta.Tag(Delete.Target),
            // the password is never retained
            confirm: []const u8,
        },
        issue: struct {
            failure: ThreadFailure,
            fields: ?struct {
                title: []const u8,
                labels: []const u8,
                description: []const u8,
            } = null,
        },
        patch: struct {
            failure: PatchFailure,
            fields: ?struct {
                title: []const u8,
                labels: []const u8,
                description: []const u8,
                target_branch: []const u8,
                source_branch: []const u8 = "",
                source_kind: Repo.Patches.Source.Kind = .fork,
            } = null,
        },
        discussion: struct {
            failure: ThreadFailure,
            fields: ?struct {
                title: []const u8,
                labels: []const u8,
                description: []const u8,
            } = null,
        },
    };

    const Self = @This();

    // serializable data sent down to web client
    pub const Data = struct {
        // the server's reference time for relative timestamps on this page.
        now: i64 = 0,
        user_id: ?[]const u8 = null,
        // the logged-in user's name and email, for the views that show them
        user_name: ?[]const u8 = null,
        user_email: ?[]const u8 = null,
        // the logged-in user's unread notifications, refreshed on each page build
        unread_notifs: u64 = 0,
        // a failed form retained long enough to render it for correction
        form_feedback: ?FormFeedback = null,
        // a transient local event-sync error
        sync_failure: ?[]const u8 = null,
        // a failed terminal undo retained on the current tab
        undo_failure: ?[]const u8 = null,
        current_page: RoutablePage = .default,
        // the selected ANSI art. the server serializes one image for WASM so
        // the browser does not need the whole build-generated collection.
        ansi_art: []const u8 = "",
        // where git clones and pushes go. absent in local mode, where remote
        // urls are not shown.
        git_http_url: ?[]const u8 = null,
        git_ssh_url: ?[]const u8 = null,
        git_ssh_prefix: []const u8 = "",
        // whether this session views a local repo or the server. unlike `local`
        // (the host-side filesystem source) this travels in the snapshot, so
        // the wasm side also parses elided link urls and hides the multi-user
        // chrome.
        host_kind: evt.HostKind = .server,
    };

    pub fn init(
        arena: *std.heap.ArenaAllocator,
        repo: *rp.Repo(.xit, evt.admin_repo_opts),
        data: Data,
    ) !Self {
        var session = Self{
            .data = data,
            .arena = arena,
            // until a host swaps in a page-scoped arena (Nav does this), page
            // allocations land in the session arena. on the web path that's the
            // intended behavior, since the whole arena is per-request.
            .page_arena = arena,
            .admin_repo = repo,
            .haxy_moment = try evt.currentMoment(evt.admin_repo_opts, repo),
        };
        try session.loadUser();
        return session;
    }

    // web views share the page's reference time; terminals use the live clock.
    pub fn nowSeconds(self: *const Self) !i64 {
        if (builtin.target.cpu.arch == .wasm32 or !self.is_terminal) return self.data.now;
        const io = self.io orelse return error.NoClock;
        return std.math.cast(i64, std.Io.Timestamp.now(io, .real).toSeconds()) orelse error.TimestampOutOfRange;
    }

    // load the logged-in user's name and persisted preferences from the db
    pub fn loadUser(self: *Self) !void {
        const user_id = self.userId() orelse return;
        const moment = self.haxy_moment orelse return;
        const user = (try activeUser(moment, self.arena, user_id)) orelse return self.logOut();
        self.data.user_name = user.event.name;
        self.data.user_email = user.event.email;
    }

    pub const ServerLog = struct {
        writer: *std.Io.Writer,
        // the client's address
        peer: []const u8,
    };

    // a login or signup in the server log, on hosts that keep one
    pub fn logServer(self: *const Self, comptime event: []const u8, comptime fmt: []const u8, args: anytype) void {
        const server_log = self.server_log orelse return;
        const io = self.io orelse return;
        serve_common.logError(io, server_log.writer, "ssh tui " ++ event ++ ": ip={s} " ++ fmt ++ "\n", .{server_log.peer} ++ args);
    }

    // forget the logged-in user, on a logout or once their account is removed
    pub fn logOut(self: *Self) void {
        self.data.user_id = null;
        self.data.user_name = null;
        self.data.user_email = null;
    }

    // log in as the account the session's ssh key last logged into with a
    // password, while that account still holds the key
    pub fn logInWithSshKey(self: *Self) !void {
        const key = self.ssh_key orelse return;
        const admin_repo = self.admin_repo orelse return;
        const moment = self.haxy_moment orelse return;
        const fingerprint = evt.User.fingerprintOfKey(key) orelse return;
        const user_id = (try evt.readLoginKeyUser(try admin_repo.core.latestMoment(), &fingerprint)) orelse return;
        if (!try evt.User.holdsKey(evt.AdminDB, evt.admin_repo_opts.hash, moment, &user_id, &fingerprint)) return;
        self.data.user_id = try self.arena.allocator().dupe(u8, &user_id);
        try self.loadUser();
        self.logServer("login", "user={s} via=key", .{self.data.user_name orelse "-"});
    }

    // add the session's ssh key to the user who just logged in with a
    // password, which proves they hold it, and let it log them in from now on
    pub fn rememberSshKey(self: *Self) !void {
        if (builtin.target.cpu.arch == .wasm32) return;
        const key = self.ssh_key orelse return;
        const io = self.io orelse return;
        const users_path = self.users_path orelse return;
        const admin_repo = self.admin_repo orelse return;
        const user_id = self.userId() orelse return;
        const fingerprint = evt.User.fingerprintOfKey(key) orelse return;
        const allocator = self.arena.child_allocator;

        const day = (std.time.epoch.EpochSeconds{ .secs = @intCast(std.Io.Timestamp.now(io, .real).toSeconds()) }).getEpochDay().calculateYearDay();
        const month = day.calculateMonthDay();
        const line = try std.fmt.allocPrint(allocator, "{s} added {d:0>4}-{d:0>2}-{d:0>2} via login", .{ key, day.year, month.month.numeric(), month.day_index + 1 });
        defer allocator.free(line);
        evt.addUserKey(io, allocator, users_path, admin_repo, &user_id, line) catch |err| switch (err) {
            // it's already there, or there's no room for it
            error.KeyAdded, error.TooManyKeys => {},
            else => return err,
        };
        try evt.setLoginKey(io, admin_repo, &fingerprint, &user_id, .trust);
        self.haxy_moment = try evt.currentMoment(evt.admin_repo_opts, admin_repo);
    }

    // stop the session's ssh key logging the user in, on a logout
    pub fn forgetSshKey(self: *Self) !void {
        if (builtin.target.cpu.arch == .wasm32) return;
        const key = self.ssh_key orelse return;
        const io = self.io orelse return;
        const admin_repo = self.admin_repo orelse return;
        const user_id = self.userId() orelse return;
        const fingerprint = evt.User.fingerprintOfKey(key) orelse return;
        try evt.setLoginKey(io, admin_repo, &fingerprint, &user_id, .forget);
    }

    pub fn userId(self: *const Self) ?[evt.event_id_size]u8 {
        const bytes = self.data.user_id orelse return null;
        if (bytes.len != evt.event_id_size) return null;
        var id: [evt.event_id_size]u8 = undefined;
        @memcpy(&id, bytes);
        return id;
    }

    pub fn formFeedback(self: *const Self, comptime tag: std.meta.Tag(FormFeedback)) ?@FieldType(FormFeedback, @tagName(tag)) {
        const feedback = self.data.form_feedback orelse return null;
        if (std.meta.activeTag(feedback) != tag) return null;
        return @field(feedback, @tagName(tag));
    }

    pub fn clearFormFeedback(self: *Self) void {
        self.data.form_feedback = null;
    }

    // the actor for a write to the repo `identity` names, or null when the
    // session may not write there with at least `min_role` or in the
    // `thread_kind` tab. local mode always writes.
    pub fn authorize(self: *Self, identity: []const u8, min_role: evt.Repo.Role, thread_kind: ?evt.EventKind) !?Actor {
        if (self.data.host_kind == .local) {
            const author = blk: {
                const src = self.local orelse break :blk local_author_fallback;
                const io = self.io orelse break :blk local_author_fallback;
                break :blk try localAuthor(src, io, self.page_arena.child_allocator, self.page_arena);
            };
            return .{ .author = author, .role = .owner };
        }
        const user_id = self.userId() orelse return null;
        // the session's moment predates this input, so read the roles afresh
        const admin_repo = self.admin_repo orelse return null;
        const io = self.io orelse return null;
        const users_path = self.users_path orelse return null;
        const moment = try evt.currentMoment(evt.admin_repo_opts, admin_repo);
        return switch (try authorizeUser(io, moment, self.page_arena, users_path, user_id, identity, min_role, thread_kind)) {
            .actor => |actor| actor,
            .login_required, .repo_not_found, .forbidden => null,
        };
    }

    // where this session's event writes go. a server session always has a users dir and an admin repo
    pub fn eventHost(self: *const Self) evt.Host {
        return switch (self.data.host_kind) {
            .local => .local,
            .server => .{ .server = .{
                .users_path = self.users_path orelse unreachable,
                .admin_repo_path = (self.admin_repo orelse unreachable).core.work_path,
            } },
        };
    }

    // reload the moment from the admin repo and log out a removed user
    pub fn reloadMoment(self: *Self, allocator: std.mem.Allocator, repo: *rp.Repo(.xit, evt.admin_repo_opts)) !void {
        const moment = try evt.currentMoment(evt.admin_repo_opts, repo);
        self.haxy_moment = moment;

        const user_id = self.userId() orelse return;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        if (try activeUser(moment, &arena, user_id) == null) self.logOut();
    }

    // request a forward navigation to `route`; the host consumes next_page
    // (Nav.sync on the terminal, the wasm tick on the web).
    pub fn navigate(self: *Session, route: RoutablePage) !void {
        self.clearFormFeedback();
        self.next_page = route;
    }
};

pub fn run(io: std.Io, allocator: std.mem.Allocator, session: *Session, repo_maybe: ?*rp.Repo(.xit, evt.admin_repo_opts)) !void {
    var nav = try Nav.init(allocator, session);
    defer nav.deinit(allocator);

    var terminal = try term.Terminal.init(io, allocator);
    terminal.render_state.no_color = !session.color;
    var terminal_live = true;
    defer if (terminal_live) terminal.deinit(io);

    // set term as active so it will be properly cooked
    // when a panic/segfault happens
    term.setActive(&terminal);
    defer term.setActive(null);

    try terminal.queryBackground();

    while (!terminal.shouldQuit()) {
        const grid_changed = try terminal.render(&nav.root);

        // process any inputs.
        //
        // if the grid didn't change, then first do a blocking
        // read, so the thread will sleep until further input.
        // after that, all remaining reads are non-blocking so
        // we can process the rest of the queued inputs.
        //
        // if the grid *did* change, then only do non-blocking
        // reads. we do not want to sleep the thread because
        // there may be an animation that requires more looping.
        var blocking = !grid_changed;
        while (try terminal.readKey(io, blocking)) |key| {
            blocking = false;
            try inputKey(allocator, &nav.root, key, session);
        }

        if (session.host_request) |request| {
            session.host_request = null;
            switch (request) {
                .show_copyable_text => |copyable_text| {
                    term.setActive(null);
                    terminal.deinit(io);
                    terminal_live = false;
                    showCopyableText(io, copyable_text) catch |show_err| {
                        terminal = try term.Terminal.init(io, allocator);
                        terminal_live = true;
                        term.setActive(&terminal);
                        return show_err;
                    };
                    terminal = try term.Terminal.init(io, allocator);
                    terminal.render_state.no_color = !session.color;
                    terminal_live = true;
                    term.setActive(&terminal);
                },
                .undo => |target| Repo.Undo.handleRequest(allocator, session, target),
                .sync_events => {
                    try nav.root.build(allocator, .{
                        .min_size = .{ .width = null, .height = null },
                        .max_size = .{ .width = terminal.size.width, .height = terminal.size.height },
                    }, nav.root.getFocus());
                    _ = try terminal.render(&nav.root);
                    try Repo.Events.performSync(allocator, session);
                },
            }
        }

        // reload so the next navigation builds its page from the current moment
        if (repo_maybe) |repo| try session.reloadMoment(allocator, repo);

        // reconcile navigation: forward to a new page, or back on escape.
        // the terminal background can change at any time, so recheck it on each page
        if (try nav.sync(allocator, session)) try terminal.queryBackground();

        // the quit button (on the quit tab) asks the host to tear down.
        if (session.quit_requested) terminal.requestQuit();

        try nav.root.build(allocator, .{
            .min_size = .{ .width = null, .height = null },
            .max_size = .{ .width = terminal.size.width, .height = terminal.size.height },
        }, nav.root.getFocus());
    }
}

fn showCopyableText(io: std.Io, copyable_text: []const u8) !void {
    const tty: ?std.Io.File = if (builtin.target.os.tag == .windows)
        null
    else
        try std.Io.Dir.cwd().openFile(io, "/dev/tty", .{ .mode = .read_write });
    defer if (tty) |file| file.close(io);

    const input = if (tty) |file| file else std.Io.File.stdin();
    const output = if (tty) |file| file else std.Io.File.stdout();

    var write_buf: [1024]u8 = undefined;
    var writer = output.writer(io, &write_buf);
    try writer.interface.print("\x1b[2J\x1b[Hcopy the following text and then press enter to go back:\r\n\r\n{s}\r\n", .{copyable_text});
    try writer.interface.flush();

    var read_buf: [1]u8 = undefined;
    var reader = input.reader(io, &read_buf);
    while (true) {
        const byte = try reader.interface.takeByte();
        if (byte == '\r' or byte == '\n') return;
    }
}

pub fn inputKey(allocator: std.mem.Allocator, root: *Widget, key: Key, session: *Session) !void {
    const root_focus = root.getFocus();
    const focused_before = root_focus.grandchild_id;
    var activate_in_page_link = false;
    switch (key) {
        // request a navigation pop; the host's Nav.sync goes back a page, or
        // quits when there's no history left.
        .escape => {
            session.back = .requested;
            return;
        },
        .ctrl => |letter| switch (letter) {
            'r' => {
                session.refresh_requested = true;
                return;
            },
            else => try root.input(allocator, key, root_focus),
        },
        .enter => {
            if (root_focus.grandchild_id) |gid| {
                // follow a cross-page link
                if (crossPageLink(root_focus, gid, session.data)) |route| {
                    return session.navigate(route);
                }
                if (rawLink(root_focus, gid)) |url| return requestRawLink(session, url);
            }
            activate_in_page_link = true;
            try root.input(allocator, key, root_focus);
        },
        .mouse => |mouse| {
            if (mouse.button == .left) {
                if (root.getGrid()) |grid| if (cellPageLink(grid, mouse.x, mouse.y, session.data)) |route| return session.navigate(route);
                if (root_focus.hitTest(mouse.x, mouse.y)) |hit| {
                    const focus_id = hit.id;
                    if (hit.kind == .background) {
                        root_focus.setFocus(focus_id);
                        return;
                    }
                    if (widget.isBackButton((root_focus.children.get(focus_id) orelse return).focus)) {
                        if (session.back == .available) session.back = .requested;
                        return;
                    }
                    // follow a cross-page link
                    if (crossPageLink(root_focus, focus_id, session.data)) |route| {
                        return session.navigate(route);
                    }
                    if (currentPageLink(root_focus, focus_id, session.data)) return;
                    if (rawLink(root_focus, focus_id)) |url| {
                        if (!mouse.ctrl) try requestRawLink(session, url);
                        return;
                    }
                    root_focus.setFocus(focus_id);
                    activate_in_page_link = true;
                }
                // forward the press into the widget tree so buttons (and any
                // future click-aware widgets) can react. widgets that don't
                // care about presses ignore it.
                try root.input(allocator, key, root_focus);
            } else {
                try root.input(allocator, key, root_focus);
            }
        },
        .event => |event| switch (event) {
            .background => |rgb| session.terminal_background = rgb,
            .resize => try root.input(allocator, key, root_focus),
        },
        // a scroll tick goes to the pane under the pointer, focusing it first.
        // from outside any pane (the tabs, a sub-header) or from a text input
        // it moves like the arrows instead, so scrolling up from a search box
        // reaches the header and stops there.
        .scroll_up, .scroll_down => |position| {
            if (focusedPane(root_focus)) |pane| if (scrollUnder(root_focus, position)) |under| {
                if (under != pane) root_focus.setFocus(under);
            };
            try root.input(allocator, key, root_focus);
        },
        else => try root.input(allocator, key, root_focus),
    }

    const focused_after = root_focus.grandchild_id;
    if (!activate_in_page_link and focused_before == focused_after) return;
    const focus_id = focused_after orelse return;
    if (inPageLink(root_focus, focus_id, session.data)) |route| session.data.current_page = route;
}

// the innermost vertically scrolling widget laid out under `position`
fn scrollUnder(root_focus: *const Focus, position: xitui.input.Position) ?usize {
    var found: ?usize = null;
    var found_area: usize = std.math.maxInt(usize);
    var iter = root_focus.children.iterator();
    while (iter.next()) |entry| {
        const info = entry.value_ptr.focus.scroll orelse continue;
        if (info.direction == .horiz) continue;
        const r = entry.value_ptr.rect;
        if (position.x < r.x or position.y < r.y or position.x >= r.x + r.size.width or position.y >= r.y + r.size.height) continue;
        // a nested scroll lies within its parent, so the smallest is innermost
        const area = r.size.width * r.size.height;
        if (area < found_area) {
            found = entry.key_ptr.*;
            found_area = area;
        }
    }
    return found;
}

// the innermost vertically scrolling widget the focus lies in, unless the
// focused widget is a text input
fn focusedPane(root_focus: *const Focus) ?usize {
    var current = root_focus.grandchild_id orelse return null;
    switch ((root_focus.children.get(current) orelse return null).focus.kind) {
        .text_input, .text_input_password, .text_area => return null,
        else => {},
    }
    while (root_focus.children.get(current)) |child| {
        if (child.focus.scroll) |info| if (info.direction != .horiz) return current;
        current = child.parent_id;
    }
    return null;
}

// a link to bytes the server serves directly rather than to a page route, so
// it never resolves to a RoutablePage
pub const raw_link_prefix = "ax:";

// a route already loaded into the current page; focusing it changes the url
// without rebuilding the page
pub const in_page_link_prefix = "ai:";

// an in-page tab's base route, or the exact current route when it is selected
pub fn inPageTabLink(session: *Session, route: RoutablePage, selected: bool) ![]const u8 {
    const target = if (selected) session.data.current_page else route;
    return session.page_arena.allocator().print("{s}{s}", .{ in_page_link_prefix, try target.toUrl(session.page_arena) });
}

// a button the web renderer covers with a file picker that posts the chosen
// file to the url after the prefix
pub const file_input_prefix = "file:";

// a submit button that overrides its enclosing form's action
pub const submit_action_prefix = "submit:";

// one option of a radio field, as `radio:<name>=<value>`
pub const radio_prefix = "radio:";

// the url an `ax:` link points at, or null for anything else. a host that
// suppresses the anchor's own navigation needs this to follow the link.
pub fn rawLink(root_focus: *Focus, focus_id: usize) ?[]const u8 {
    const child = root_focus.children.get(focus_id) orelse return null;
    const custom = switch (child.focus.kind) {
        .custom => |c| c,
        else => return null,
    };
    if (!std.mem.startsWith(u8, custom, raw_link_prefix)) return null;
    return custom[raw_link_prefix.len..];
}

fn requestRawLink(session: *Session, url: []const u8) !void {
    session.host_request = .{ .show_copyable_text = try terminalWebUrl(session.page_arena.allocator(), session, url) };
}

pub fn terminalWebUrl(allocator: std.mem.Allocator, session: *const Session, path: []const u8) ![]const u8 {
    // an absolute url is already complete
    if (!std.mem.startsWith(u8, path, "/")) return path;
    return if (session.web_url) |web_url|
        try allocator.print("{s}{s}", .{ web_url, path })
    else
        path;
}

// if the focus target at focus_id is an `a:` link that should navigate (a
// different parent page, or a different files directory within the repo page),
// return its route; otherwise null. lets a host turn a click / enter on such a
// link into a navigation rather than a focus change.
pub fn crossPageLink(root_focus: *Focus, focus_id: usize, data: Session.Data) ?RoutablePage {
    const current = data.current_page;
    const route = pageLink(root_focus, focus_id, data, "a:") orelse return null;
    // a link to a different parent page always navigates; within a page, a
    // files-directory / commits-page / list-window change navigates while tab
    // links stay in-page.
    if (route.parent() != current.parent() or RoutablePage.repoPageChanged(route, current) or RoutablePage.forkPageChanged(route, current) or RoutablePage.homePageChanged(route, current) or RoutablePage.userPageChanged(route, current)) return route;
    return null;
}

// the page the clicked cell links to, from a link inside a text box's content
pub fn cellPageLink(grid: Grid, x: usize, y: usize, data: Session.Data) ?RoutablePage {
    const cell = grid.cell(x, y) catch return null;
    const link = grid.cellLink(cell.*) orelse return null;
    if (link.len == 0 or link[0] != '/') return null;
    return if (data.host_kind == .local) RoutablePage.fromUrlLocal(link) else RoutablePage.fromUrl(link);
}

// whether the `a:` focus target links to the page already shown, which a click
// leaves alone rather than focusing
pub fn currentPageLink(root_focus: *Focus, focus_id: usize, data: Session.Data) bool {
    const route = pageLink(root_focus, focus_id, data, "a:") orelse return false;
    return route.eql(data.current_page);
}

// the route carried by an `ai:` focus target, or null for any other target
pub fn inPageLink(root_focus: *Focus, focus_id: usize, data: Session.Data) ?RoutablePage {
    return pageLink(root_focus, focus_id, data, in_page_link_prefix);
}

fn pageLink(root_focus: *Focus, focus_id: usize, data: Session.Data, prefix: []const u8) ?RoutablePage {
    const child = root_focus.children.get(focus_id) orelse return null;
    const custom = switch (child.focus.kind) {
        .custom => |c| c,
        else => return null,
    };
    if (!std.mem.startsWith(u8, custom, prefix)) return null;
    const path = custom[prefix.len..];
    // local sessions build (and parse) links with the repo identity elided
    return if (data.host_kind == .local) RoutablePage.fromUrlLocal(path) else RoutablePage.fromUrl(path);
}

// an assignee as the detail view shows it: the stored email, and the name of
// the user holding it on this instance when there is one
pub const Assignee = struct {
    email: []const u8,
    name: ?[]const u8 = null,

    pub fn display(self: Assignee) []const u8 {
        return self.name orelse self.email;
    }
};

// a display author, resolved against the admin db at read time
pub const Author = union(enum) {
    unknown,
    email: []const u8, // an email no user matches
    user_name: []const u8,

    // the commit author line's email, resolved like initFromEmail
    pub fn init(
        haxy_moment: ?evt.AdminDB.HashMap(.read_only),
        arena: *std.heap.ArenaAllocator,
        author_line: []const u8,
    ) !Author {
        return initFromEmail(haxy_moment, arena, evt.authorEmail(author_line));
    }

    // from a record's stored author email: it resolves to the user currently
    // holding it, else stays the email. the result is allocated in `arena`,
    // so the email may borrow transient memory.
    pub fn initFromEmail(
        haxy_moment: ?evt.AdminDB.HashMap(.read_only),
        arena: *std.heap.ArenaAllocator,
        author_email: ?[]const u8,
    ) !Author {
        const email = author_email orelse return .unknown;
        if (haxy_moment) |moment| {
            if (try evt.User.readByEmail(evt.AdminDB, evt.admin_repo_opts.hash, moment, arena, email)) |user| {
                return .{ .user_name = user.name };
            }
        }
        return .{ .email = try arena.allocator().dupe(u8, email) };
    }
};

// the "a:" link to user `name`'s page.
pub fn userLink(page_arena: *std.heap.ArenaAllocator, name: []const u8) ![]const u8 {
    const parsed = RoutablePage.Array(evt.User.name_max_len).from(name) orelse return error.RouteTooLong;
    const url = try (RoutablePage{ .user_repos = .{ .name = parsed } }).toUrl(page_arena);
    return page_arena.allocator().print("a:{s}", .{url});
}

// a focusable " author " box showing `author`, linking to their user page
// when it is a known user
pub fn authorBox(allocator: std.mem.Allocator, page_arena: *std.heap.ArenaAllocator, author: Author) !wgt.TextBox {
    const text = switch (author) {
        .unknown => "",
        .email, .user_name => |t| t,
    };
    var tb = try wgt.TextBox.init(allocator, text, .{ .border = .single, .round_corners = true, .wrap_kind = .none, .top_label = .{ .text = " author " } });
    errdefer tb.deinit(allocator);
    tb.getFocus().mode = .all;
    switch (author) {
        .user_name => |name| tb.getFocus().kind = .{ .custom = try userLink(page_arena, name) },
        else => {},
    }
    return tb;
}

// native-TUI navigation
pub const Nav = struct {
    root: Widget,
    // backs the current page (its Page data and the page-scoped strings its
    // widgets build). owned here, swapped on each navigation. session.page_arena
    // tracks whichever of these is current so widgets allocate into it.
    arena: *std.heap.ArenaAllocator,
    // the login the current root was built for
    user_id: ?[evt.event_id_size]u8,
    history: std.ArrayList(Entry),

    // each retained page keeps its own arena, freed when the page leaves the
    // stack (popped on back, evicted at cap, or on deinit). this is what keeps a
    // long-lived session from accumulating every page it ever visited.
    const Entry = struct { root: Widget, route: RoutablePage, arena: *std.heap.ArenaAllocator, user_id: ?[evt.event_id_size]u8 };

    // cap on retained back-history so the chain can't grow memory without bound
    const max_history: usize = 16;

    pub fn init(allocator: std.mem.Allocator, session: *Session) !Nav {
        session.back = .unavailable;
        const arena = try allocator.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(allocator);
        errdefer {
            arena.deinit();
            allocator.destroy(arena);
        }

        return .{
            .root = try initCurrentRoot(allocator, arena, session),
            .arena = arena,
            .user_id = session.userId(),
            .history = .empty,
        };
    }

    pub fn deinit(self: *Nav, allocator: std.mem.Allocator) void {
        self.root.deinit(allocator);
        freeArena(allocator, self.arena);
        for (self.history.items) |*entry| {
            entry.root.deinit(allocator);
            freeArena(allocator, entry.arena);
        }
        self.history.deinit(allocator);
    }

    // rebuild the current page in place from a current moment
    fn rebuild(self: *Nav, allocator: std.mem.Allocator, session: *Session) !void {
        if (session.haxy_moment == null and session.local == null) return;
        const arena = try allocator.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(allocator);
        errdefer freeArena(allocator, arena);

        const new_root = try initCurrentRoot(allocator, arena, session);

        self.root.deinit(allocator);
        freeArena(allocator, self.arena);
        self.root = new_root;
        self.arena = arena;
        self.user_id = session.userId();
    }

    // build the current page's root in `arena`, or the not-found page's when
    // the route names nothing
    fn initCurrentRoot(allocator: std.mem.Allocator, arena: *std.heap.ArenaAllocator, session: *Session) !Widget {
        session.page_arena = arena;
        const page = try arena.allocator().create(Page);
        page.* = Page.init(arena, session, session.data.current_page) catch |err| switch (err) {
            error.NotFound => blk: {
                session.data.current_page = .not_found;
                break :blk .not_found;
            },
            else => |e| return e,
        };
        return initRoot(allocator, page, session);
    }

    fn freeArena(allocator: std.mem.Allocator, arena: *std.heap.ArenaAllocator) void {
        arena.deinit();
        allocator.destroy(arena);
    }

    // reconcile the displayed root with the session's navigation state. a
    // forward nav (current_page moved to a different parent page) pushes the
    // current root and builds the new page in a fresh arena; a back request
    // frees the current page and restores the previous one. when escape is
    // pressed with no history left we switch to the quit tab instead of quitting.
    // returns whether the root was replaced.
    pub fn sync(self: *Nav, allocator: std.mem.Allocator, session: *Session) !bool {
        // refresh: rebuild the current page in place from a current moment
        if (session.refresh_requested) {
            session.refresh_requested = false;
            try self.rebuild(allocator, session);
            return true;
        }

        if (session.back == .requested) {
            if (self.history.pop()) |entry| {
                session.back = if (self.history.items.len == 0) .unavailable else .available;
                self.root.deinit(allocator);
                freeArena(allocator, self.arena);
                self.root = entry.root;
                self.arena = entry.arena;
                self.user_id = entry.user_id;
                session.page_arena = entry.arena;
                session.data.current_page = entry.route;
                // a page built under another login is rebuilt rather than restored
                if (!std.meta.eql(entry.user_id, session.userId())) {
                    try self.rebuild(allocator, session);
                    return true;
                }
                chooseAnsiArtForNavigation(session);
                return true;
            }
            session.back = .unavailable;
            // nothing to go back to; switch to the quit confirmation
            const root_focus = self.root.getFocus();
            var iter = root_focus.children.iterator();
            while (iter.next()) |entry| {
                switch (entry.value_ptr.focus.kind) {
                    .custom => |custom| if (std.mem.eql(u8, custom, Quit.tab_kind)) {
                        root_focus.setFocus(entry.key_ptr.*);
                        // a Stack only builds its selected child, so the quit
                        // button isn't in the focus tree until a build runs with
                        // the quit tab selected. build once, then send a
                        // synthetic arrow_down to drop focus from the tab onto
                        // the button so it's ready to confirm.
                        try self.root.build(allocator, .{
                            .min_size = .{ .width = null, .height = 40 },
                            .max_size = .{ .width = 80, .height = null },
                        }, root_focus);
                        try self.root.input(allocator, .arrow_down, root_focus);
                        break;
                    },
                    else => {},
                }
            }
            return false;
        }

        // forward navigation: navigate() set next_page to the page to move to (a
        // cross-page link or tab change crossing pages)
        if (session.next_page) |route| {
            session.next_page = null;
            if (session.haxy_moment == null and session.local == null) return false;
            const previous_route = session.data.current_page;
            // the page we navigated to becomes the current page
            session.data.current_page = route;
            session.back = .available;

            const arena = try allocator.create(std.heap.ArenaAllocator);
            arena.* = std.heap.ArenaAllocator.init(allocator);
            errdefer freeArena(allocator, arena);

            const new_root = try initCurrentRoot(allocator, arena, session);

            try self.history.append(allocator, .{ .root = self.root, .route = previous_route, .arena = self.arena, .user_id = self.user_id });
            // drop the oldest entry (freeing its widget tree and arena) once over cap
            if (self.history.items.len > max_history) {
                var oldest = self.history.orderedRemove(0);
                oldest.root.deinit(allocator);
                freeArena(allocator, oldest.arena);
            }
            self.root = new_root;
            self.arena = arena;
            self.user_id = session.userId();
            return true;
        }
        return false;
    }
};

pub fn initRoot(allocator: std.mem.Allocator, page: *const Page, session: *Session) !Widget {
    const page_widget: Widget = switch (page.*) {
        .home => |*p| .{ .home = try .init(allocator, p, session) },
        .user => |*p| .{ .user = try .init(allocator, p, session) },
        .repo => |*p| .{ .repo = try .init(allocator, p, session) },
        .fork => |*p| .{ .fork = try .init(allocator, p, session) },
        .not_found => .{ .not_found = try .init(allocator, session) },
    };

    chooseAnsiArtForNavigation(session);

    // on the TUI/SSH, the page sits above a one-row footer showing its web
    // url, when there's a web UI to point at
    var root = if (session.is_terminal) blk: {
        var box = try wgt.Box(Widget).init(allocator, .{ .border = null, .direction = .vert });
        errdefer box.deinit(allocator);
        const bg_id = bg_blk: {
            var background = try widget.AnsiBackground.init(allocator, page_widget, session);
            errdefer background.deinit(allocator);
            const id = background.getFocus().id;
            try box.children.put(allocator, id, .{ .widget = .{ .background = background }, .rect = null, .min_size = null });
            break :bg_blk id;
        };
        if (session.web_url != null) {
            var footer = try widget.Footer.init(allocator, session);
            errdefer footer.deinit(allocator);
            try box.children.put(allocator, footer.getFocus().id, .{ .widget = .{ .footer = footer }, .rect = null, .min_size = .{ .width = null, .height = 1 } });
        }
        box.getFocus().child_id = bg_id;
        break :blk Widget{ .box = box };
    } else Widget{ .background = try widget.AnsiBackground.init(allocator, page_widget, session) };
    errdefer root.deinit(allocator);

    // input-owning views build their TextInputs in init, so reset their
    // registrations here
    session.text_inputs.clearRetainingCapacity();
    session.search_actions.clearRetainingCapacity();

    // without js the server's html shows this build as is. a min height would
    // stretch some child to fill it, so the page is only as tall as its content.
    try root.build(allocator, .{
        .min_size = .{ .width = null, .height = null },
        .max_size = .{ .width = 100, .height = null },
    }, root.getFocus());

    return root;
}

// native and server-side sessions choose from the embedded collection. WASM
// keeps the art serialized by the server instead.
fn chooseAnsiArtForNavigation(session: *Session) void {
    if (comptime ansi_art.art.len == 0) return;
    if (session.data.current_page == .not_found) {
        session.data.ansi_art = ansi_art.not_found;
        return;
    }
    const io = session.io orelse return;
    var random: usize = undefined;
    io.random(std.mem.asBytes(&random));
    session.data.ansi_art = ansi_art.art[random % ansi_art.art.len];
}
