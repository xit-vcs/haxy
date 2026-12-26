const std = @import("std");
const xit = @import("xit");
const rp = xit.repo;
const hash = xit.hash;
const mrg = xit.merge;
const obj = xit.object;
const rf = xit.ref;
const pch = @import("patch.zig");
const copy = @import("copy.zig");
const notify = @import("notify.zig");
const popularity = @import("popularity.zig");

pub const User = @import("event/User.zig");
pub const Repo = @import("event/Repo.zig");
pub const Fork = @import("event/Fork.zig");
pub const Grant = @import("event/Grant.zig");
pub const Notify = @import("event/Notify.zig");
pub const Discussion = @import("event/Discussion.zig");
pub const Issue = @import("event/Issue.zig");
pub const Comment = @import("event/Comment.zig");
pub const Attachment = @import("event/Attachment.zig");
pub const Assignment = @import("event/Assignment.zig");
pub const Patch = @import("event/Patch.zig");
pub const PatchRev = @import("event/PatchRev.zig");

// the most bytes an event's serialized form may hold
pub const max_event_size: usize = 100 * 1024;

// the branch haxy events are committed to before being consumed
pub const events_ref: rf.Ref = .{ .kind = .head, .name = "haxy/events" };

pub const history_key = "haxy/history";
pub const last_object_id_key = "haxy/last-object-id";

// options + db type for the admin repo
pub const admin_repo_opts: rp.RepoOpts(.xit) = .{};
pub const AdminDB = rp.Repo(.xit, admin_repo_opts).DB;

// options + db type for a user repo, which holds its user's repo, fork and grant events
pub const user_repo_opts: rp.RepoOpts(.xit) = .{};
pub const UserDB = rp.Repo(.xit, user_repo_opts).DB;

// the admin repo's file the home page renders
pub const admin_about_path = "ABOUT.md";

// create the admin repo with a master branch holding the default about page.
// pushes to master update its work dir.
pub fn initAdminRepo(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !rp.Repo(.xit, admin_repo_opts) {
    var repo = try rp.Repo(.xit, admin_repo_opts).init(io, allocator, .{ .path = path });
    errdefer repo.deinit(io, allocator);
    try repo.addConfig(io, allocator, .{ .name = "receive.denycurrentbranch", .value = "updateInstead" });
    {
        const file = try repo.core.work_dir.createFile(io, admin_about_path, .{});
        defer file.close(io);
        try file.writeStreamingAll(io, "# HAXY\n\nWelcome to your Haxy instance!\n\nEdit `admin/ABOUT.md` in the server dir to change what this page says.");
    }
    try repo.add(io, allocator, &.{admin_about_path});
    const init_oid_hex = try repo.commit(io, allocator, .{ .author = "haxy <haxy@localhost>", .message = "init" });

    // an empty haxy state on the init commit, so pages render before the first
    // event. that event's root commit is unrelated to init, so consume treats
    // it as rebased to the beginning and discards this state.
    {
        var init_oid: [hash.byteLen(admin_repo_opts.hash)]u8 = undefined;
        _ = try std.fmt.hexToBytes(&init_oid, &init_oid_hex);

        const Ctx = struct {
            init_oid: *const [hash.byteLen(admin_repo_opts.hash)]u8,

            pub fn run(ctx: @This(), cursor: *AdminDB.Cursor(.read_write)) !void {
                const moment = try AdminDB.HashMap(.read_write).init(cursor.*);
                try moment.put(hash.hashInt(admin_repo_opts.hash, last_object_id_key), .{ .bytes = ctx.init_oid });
                const haxy_history = try AdminDB.ArrayList(.read_write).init(try moment.putCursor(hash.hashInt(admin_repo_opts.hash, history_key)));
                const haxy_moments = try AdminDB.HashMap(.read_write).init(try haxy_history.appendCursor());
                const haxy_moment = try AdminDB.HashMap(.read_write).init(try haxy_moments.putCursor(hash.bytesToInt(admin_repo_opts.hash, ctx.init_oid)));
                try haxy_moment.put(hash.hashInt(admin_repo_opts.hash, moment_index_key), .{ .uint = 0 });
            }
        };

        try repo.core.db_file.lock(io, .exclusive);
        defer repo.core.db_file.unlock(io);

        const history = try AdminDB.ArrayList(.read_write).init(repo.core.db.rootCursor());
        try history.appendContext(.{ .slot = try history.getSlot(-1) }, Ctx{ .init_oid = &init_oid });
    }

    return repo;
}

// create a user's bare repo. its events branch starts with the first consume.
pub fn initUserRepo(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !rp.Repo(.xit, user_repo_opts) {
    return try rp.Repo(.xit, user_repo_opts).init(io, allocator, .{ .bare = true, .path = path });
}

// a user repo's path, inside the user's dir
pub fn userRepoPath(allocator: std.mem.Allocator, users_path: []const u8, user_id: *const [event_id_size]u8) ![]u8 {
    return try std.Io.Dir.path.join(allocator, &.{ users_path, &std.fmt.bytesToHex(user_id.*, .lower), "user" });
}

// a repo's path, inside its owner's dir
pub fn repoPath(allocator: std.mem.Allocator, users_path: []const u8, owner_id: *const [event_id_size]u8, repo_id: *const [event_id_size]u8) ![]u8 {
    return try std.Io.Dir.path.join(allocator, &.{ users_path, &std.fmt.bytesToHex(owner_id.*, .lower), "repos", &std.fmt.bytesToHex(repo_id.*, .lower) });
}

// the ids a repo path names, or null for a path `repoPath` didn't build
pub fn parseRepoPath(users_path: []const u8, path: []const u8) ?RepoLocation {
    const repos_dir = std.Io.Dir.path.dirname(path) orelse return null;
    if (!std.mem.eql(u8, std.Io.Dir.path.basename(repos_dir), "repos")) return null;
    const owner_dir = std.Io.Dir.path.dirname(repos_dir) orelse return null;
    if (!std.mem.eql(u8, std.Io.Dir.path.dirname(owner_dir) orelse return null, users_path)) return null;
    return .{
        .owner_id = parseEventId(std.Io.Dir.path.basename(owner_dir)) catch return null,
        .repo_id = parseEventId(std.Io.Dir.path.basename(path)) catch return null,
    };
}

// the owner's repos newest activity first, as order keys
pub const recent_repo_id_set_key = "haxy/recent-repo-id-set";
// each repo's activity time in that set
const repo_activity_time_key = "haxy/repo-id->activity-time";

// a repo's activity time is rewritten at most once per window
pub const repo_activity_window_secs = 5 * 60;

// move a repo to `timestamp` in its owner's activity index, unless it moved within the window
pub fn bumpRepoActivity(
    io: std.Io,
    allocator: std.mem.Allocator,
    users_path: []const u8,
    owner_id: *const [event_id_size]u8,
    repo_id: *const [event_id_size]u8,
    timestamp: u64,
) !void {
    const hash_kind = user_repo_opts.hash;
    var user_repo = (try openUserRepo(io, allocator, users_path, owner_id)) orelse return;
    defer user_repo.deinit(io, allocator);

    // a recent bump skips the transaction
    if (try readActivityTime(try user_repo.core.latestMoment(), repo_id)) |time| {
        if (timestamp -| time < repo_activity_window_secs) return;
    }

    const Ctx = struct {
        repo_id: *const [event_id_size]u8,
        timestamp: u64,

        pub fn run(ctx: @This(), cursor: *UserDB.Cursor(.read_write)) !void {
            const moment = try UserDB.HashMap(.read_write).init(cursor.*);
            // reread so a concurrent bump can't leave its key behind
            const old_time = try readActivityTime(moment.readOnly(), ctx.repo_id);
            if (old_time) |time| {
                if (ctx.timestamp -| time < repo_activity_window_secs) return error.CancelTransaction;
            }
            const recent = try UserDB.SortedSet(.read_write).init(try moment.putCursor(hash.hashInt(hash_kind, recent_repo_id_set_key)));
            if (old_time) |time| _ = try recent.remove(&orderKeyDesc(time, ctx.repo_id));
            try recent.put(&orderKeyDesc(ctx.timestamp, ctx.repo_id));
            const times = try UserDB.HashMap(.read_write).init(try moment.putCursor(hash.hashInt(hash_kind, repo_activity_time_key)));
            try times.put(hash.hashInt(hash_kind, ctx.repo_id), .{ .uint = ctx.timestamp });
        }
    };

    try user_repo.core.db_file.lock(io, .exclusive);
    defer user_repo.core.db_file.unlock(io);

    const history = try UserDB.ArrayList(.read_write).init(user_repo.core.db.rootCursor());
    history.appendContext(.{ .slot = try history.getSlot(-1) }, Ctx{ .repo_id = repo_id, .timestamp = timestamp }) catch |err| switch (err) {
        error.CancelTransaction => {},
        else => |e| return e,
    };
}

// bump the repo at `repo_path` to now, logging rather than returning a failure
pub fn bumpRepoActivityAt(io: std.Io, allocator: std.mem.Allocator, server: Host.Server, repo_path: []const u8) void {
    const location = parseRepoPath(server.users_path, repo_path) orelse return;
    const now: u64 = @intCast(std.Io.Timestamp.now(io, .real).toSeconds());
    bumpRepoActivity(io, allocator, server.users_path, &location.owner_id, &location.repo_id, now) catch |err| {
        std.log.warn("failed to record repo activity: {s}", .{@errorName(err)});
    };
}

fn readActivityTime(moment: UserDB.HashMap(.read_only), repo_id: *const [event_id_size]u8) !?u64 {
    const times_cursor = try moment.getCursor(hash.hashInt(user_repo_opts.hash, repo_activity_time_key)) orelse return null;
    const times = try UserDB.HashMap(.read_only).init(times_cursor);
    const time_cursor = try times.getCursor(hash.hashInt(user_repo_opts.hash, repo_id)) orelse return null;
    return try time_cursor.readUint();
}

// the account each ssh key last logged into with a password, which the key
// logs into from then on. this instance's own state, so it lives outside the
// events, in the admin repo.
const login_key_to_user_id_key = "haxy/login-key->user-id";

pub const LoginKeyChange = enum { trust, forget };

// let the key with `fingerprint` log `user_id` in, or stop it doing so
pub fn setLoginKey(
    io: std.Io,
    admin_repo: *rp.Repo(.xit, admin_repo_opts),
    fingerprint: *const [User.fingerprint_len]u8,
    user_id: *const [event_id_size]u8,
    change: LoginKeyChange,
) !void {
    const hash_kind = admin_repo_opts.hash;
    const Ctx = struct {
        fingerprint: *const [User.fingerprint_len]u8,
        user_id: *const [event_id_size]u8,
        change: LoginKeyChange,

        pub fn run(ctx: @This(), cursor: *AdminDB.Cursor(.read_write)) !void {
            const moment = try AdminDB.HashMap(.read_write).init(cursor.*);
            const keys = try AdminDB.HashMap(.read_write).init(try moment.putCursor(hash.hashInt(hash_kind, login_key_to_user_id_key)));
            const key = hash.hashInt(hash_kind, ctx.fingerprint);
            switch (ctx.change) {
                .trust => try keys.put(key, .{ .bytes = ctx.user_id }),
                // a later login to another account keeps its trust
                .forget => {
                    const trusted_cursor = try keys.getCursor(key) orelse return error.CancelTransaction;
                    var trusted_id: [event_id_size]u8 = undefined;
                    _ = try trusted_cursor.readBytes(&trusted_id);
                    if (!std.mem.eql(u8, &trusted_id, ctx.user_id)) return error.CancelTransaction;
                    _ = try keys.remove(key);
                },
            }
        }
    };

    try admin_repo.core.db_file.lock(io, .exclusive);
    defer admin_repo.core.db_file.unlock(io);

    const history = try AdminDB.ArrayList(.read_write).init(admin_repo.core.db.rootCursor());
    history.appendContext(.{ .slot = try history.getSlot(-1) }, Ctx{ .fingerprint = fingerprint, .user_id = user_id, .change = change }) catch |err| switch (err) {
        error.CancelTransaction => {},
        else => |e| return e,
    };
}

// the account the key with `fingerprint` logs into, from the admin repo's moment
pub fn readLoginKeyUser(moment: AdminDB.HashMap(.read_only), fingerprint: *const [User.fingerprint_len]u8) !?[event_id_size]u8 {
    const keys_cursor = try moment.getCursor(hash.hashInt(admin_repo_opts.hash, login_key_to_user_id_key)) orelse return null;
    const keys = try AdminDB.HashMap(.read_only).init(keys_cursor);
    const user_id_cursor = try keys.getCursor(hash.hashInt(admin_repo_opts.hash, fingerprint)) orelse return null;
    var user_id: [event_id_size]u8 = undefined;
    _ = try user_id_cursor.readBytes(&user_id);
    return user_id;
}

// open a user's repo, or null when it's missing
pub fn openUserRepo(io: std.Io, allocator: std.mem.Allocator, users_path: []const u8, user_id: *const [event_id_size]u8) !?rp.Repo(.xit, user_repo_opts) {
    const path = try userRepoPath(allocator, users_path, user_id);
    defer allocator.free(path);
    return rp.Repo(.xit, user_repo_opts).open(io, allocator, .{ .path = path, .require_repo_root = true }) catch |err| switch (err) {
        error.RepoNotFound, error.FileNotFound => null,
        else => |e| e,
    };
}

// a user repo's moment, or null before its first event
pub fn userMoment(repo: *rp.Repo(.xit, user_repo_opts)) !?UserDB.HashMap(.read_only) {
    return currentMoment(user_repo_opts, repo) catch |err| switch (err) {
        error.NotFound => null,
        else => |e| e,
    };
}

// read a repo by its owner's name and its name, from the owner's user repo,
// with the role `viewer_id` holds in it. a null viewer is logged out.
pub fn readRepoByOwnerAndName(
    io: std.Io,
    allocator: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    admin_moment: AdminDB.HashMap(.read_only),
    users_path: []const u8,
    owner_name: []const u8,
    repo_name: []const u8,
    viewer_id: ?[event_id_size]u8,
) !?Repo.RepoWithRole {
    const owner_id = (try User.readIdByName(AdminDB, admin_repo_opts.hash, admin_moment, owner_name)) orelse return null;
    var user_repo = (try openUserRepo(io, allocator, users_path, &owner_id)) orelse return null;
    defer user_repo.deinit(io, allocator);
    const moment = (try userMoment(&user_repo)) orelse return null;
    const found = (try Repo.readByName(UserDB, user_repo_opts.hash, moment, arena, repo_name)) orelse return null;
    return .{
        .repo = found.repo,
        .event_id = found.event_id,
        .role = try Repo.roleOf(UserDB, user_repo_opts.hash, moment, arena, found.repo, &found.event_id, viewer_id),
    };
}

// read a repo by its owner's id and its id, from the owner's user repo, with
// the role `viewer_id` holds in it. a null viewer is logged out.
pub fn readRepoById(
    io: std.Io,
    allocator: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    users_path: []const u8,
    owner_id: *const [event_id_size]u8,
    repo_id: *const [event_id_size]u8,
    viewer_id: ?[event_id_size]u8,
) !?Repo.RepoWithRole {
    var user_repo = (try openUserRepo(io, allocator, users_path, owner_id)) orelse return null;
    defer user_repo.deinit(io, allocator);
    const moment = (try userMoment(&user_repo)) orelse return null;
    const repo = (try Repo.readById(UserDB, user_repo_opts.hash, moment, arena, repo_id)) orelse return null;
    return .{
        .repo = repo,
        .event_id = repo_id.*,
        .role = try Repo.roleOf(UserDB, user_repo_opts.hash, moment, arena, repo, repo_id, viewer_id),
    };
}

// a repo's active grants, from its owner's user repo
pub fn readRepoGrants(
    io: std.Io,
    allocator: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    users_path: []const u8,
    owner_id: *const [event_id_size]u8,
    repo_id: *const [event_id_size]u8,
) ![]const Grant {
    var user_repo = (try openUserRepo(io, allocator, users_path, owner_id)) orelse return &.{};
    defer user_repo.deinit(io, allocator);
    const moment = (try userMoment(&user_repo)) orelse return &.{};
    return try Grant.readByTarget(UserDB, user_repo_opts.hash, moment, arena, repo_id);
}

// read a fork by its forker's id and its id, from the forker's user repo
pub fn readForkById(
    io: std.Io,
    allocator: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    users_path: []const u8,
    forker_id: *const [event_id_size]u8,
    fork_id: *const [event_id_size]u8,
) !?Fork.Record {
    var user_repo = (try openUserRepo(io, allocator, users_path, forker_id)) orelse return null;
    defer user_repo.deinit(io, allocator);
    const moment = (try userMoment(&user_repo)) orelse return null;
    return try Fork.readById(UserDB, user_repo_opts.hash, moment, arena, fork_id);
}

// the xitdb type events are stored in. it only depends on the hash kind, so
// this matches the db of any xit repo using that hash kind.
pub fn EventDB(comptime hash_kind: hash.HashKind) type {
    return rp.Repo(.xit, .{ .hash = hash_kind }).DB;
}

// the email between a commit author line's angle brackets, or null
pub fn authorEmail(author_line: []const u8) ?[]const u8 {
    const open_bracket = std.mem.indexOfScalar(u8, author_line, '<') orelse return null;
    const close_bracket = std.mem.indexOfScalarPos(u8, author_line, open_bracket + 1, '>') orelse return null;
    return author_line[open_bracket + 1 .. close_bracket];
}

// build a `T` by copying its fields, by name, out of `source`
pub fn project(comptime T: type, source: anytype) T {
    var result: T = undefined;
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        @field(result, name) = @field(source, name);
    }
    return result;
}

pub const EventKind = enum {
    user,
    repo,
    fork,
    grant,
    notify,
    discuss,
    issue,
    comment,
    attach,
    assign,
    patchrev,
    patch,
};

pub const RepoRole = enum {
    admin,
    user,
    repo,
    fork,

    fn allows(self: RepoRole, kind: EventKind) bool {
        return switch (self) {
            .admin => kind == .user,
            .user => switch (kind) {
                .repo, .fork, .grant, .notify => true,
                else => false,
            },
            .repo => switch (kind) {
                .discuss, .issue, .comment, .attach, .assign, .patchrev, .patch => true,
                else => false,
            },
            .fork => switch (kind) {
                .patchrev, .patch => true,
                else => false,
            },
        };
    }
};

// every logical event's kind and update-ordered active/removed id sets
pub const event_index_key = "event-id->kind";
pub const active_event_id_set_key = "active-event-id-set";
pub const removed_event_id_set_key = "removed-event-id-set";
const event_order_key = "event-order";

pub fn titleValid(title: []const u8) bool {
    return std.mem.trim(u8, title, " \t\r\n").len != 0;
}

// a null payload removes the record
pub const Event = union(EventKind) {
    user: ?User,
    repo: ?Repo,
    fork: ?Fork,
    grant: ?Grant,
    notify: ?Notify,
    discuss: ?Discussion,
    issue: ?Issue,
    comment: ?Comment,
    attach: ?Attachment,
    assign: ?Assignment,
    patchrev: ?PatchRev,
    patch: ?Patch,
};

// a file committed alongside its event
pub const Blob = struct {
    name: []const u8,
    size: u64,
    reader: *std.Io.Reader,
};

// an entry in the fresh tree carried by one event commit
pub const EventTreeEntry = union(enum) {
    blob: Blob,
    tree: struct {
        name: []const u8,
        oid: []const u8,
    },
};

pub const HostKind = enum {
    local,
    server,
};

// where events are written, with the context only a server has
pub const Host = union(HostKind) {
    local,
    server: Server,

    pub const Server = struct {
        users_path: []const u8,
        // where repo writes resolve their participants and recipients, null where they notify nobody
        admin_repo_path: ?[]const u8 = null,
    };
};

// who a commit is attributed to
pub const CommitAuthor = struct {
    name: []const u8,
    email: []const u8,
};

pub const event_id_size: usize = 16;

pub fn parseEventId(id: []const u8) ![event_id_size]u8 {
    var bytes: [event_id_size]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, id);
    if (!std.mem.eql(u8, id, &std.fmt.bytesToHex(bytes, .lower))) return error.InvalidEventId;
    return bytes;
}

pub const EventWithId = struct {
    id: [event_id_size * 2]u8,
    event: Event,
    timestamp: u64 = 0, // not serialized, because it comes from the commit timestamp
    author: CommitAuthor, // not serialized, because it goes in the commit author line
    tree_entries: []const EventTreeEntry = &.{}, // not serialized, because they go in the commit tree

    pub fn jsonStringify(self: EventWithId, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(self.id);
        try jw.objectField("kind");
        try jw.write(@tagName(self.event));
        try jw.objectField("data");
        switch (self.event) {
            inline else => |event_maybe| try jw.write(event_maybe),
        }
        try jw.endObject();
    }

    fn fromString(arena: *std.heap.ArenaAllocator, message: []const u8) !EventWithId {
        const JsonEvent = struct {
            id: [event_id_size * 2]u8,
            kind: EventKind,
            data: ?std.json.Value = null,
        };
        const json_event = try std.json.parseFromSliceLeaky(JsonEvent, arena.allocator(), message, .{ .ignore_unknown_fields = true });
        return .{
            .id = json_event.id,
            // unused when reading; the author lives in the commit
            .author = .{ .name = "", .email = "" },
            .event = switch (json_event.kind) {
                .user => .{
                    .user = if (json_event.data) |value|
                        try std.json.parseFromValueLeaky(User, arena.allocator(), value, .{ .ignore_unknown_fields = true })
                    else
                        null,
                },
                .repo => .{
                    .repo = if (json_event.data) |value|
                        try std.json.parseFromValueLeaky(Repo, arena.allocator(), value, .{ .ignore_unknown_fields = true })
                    else
                        null,
                },
                .fork => .{
                    .fork = if (json_event.data) |value|
                        try std.json.parseFromValueLeaky(Fork, arena.allocator(), value, .{ .ignore_unknown_fields = true })
                    else
                        null,
                },
                .grant => .{
                    .grant = if (json_event.data) |value|
                        try std.json.parseFromValueLeaky(Grant, arena.allocator(), value, .{ .ignore_unknown_fields = true })
                    else
                        null,
                },
                .notify => .{
                    .notify = if (json_event.data) |value|
                        try std.json.parseFromValueLeaky(Notify, arena.allocator(), value, .{ .ignore_unknown_fields = true })
                    else
                        null,
                },
                .discuss => .{
                    .discuss = if (json_event.data) |value|
                        try std.json.parseFromValueLeaky(Discussion, arena.allocator(), value, .{ .ignore_unknown_fields = true })
                    else
                        null,
                },
                .issue => .{
                    .issue = if (json_event.data) |value|
                        try std.json.parseFromValueLeaky(Issue, arena.allocator(), value, .{ .ignore_unknown_fields = true })
                    else
                        null,
                },
                .comment => .{
                    .comment = if (json_event.data) |value|
                        try std.json.parseFromValueLeaky(Comment, arena.allocator(), value, .{ .ignore_unknown_fields = true })
                    else
                        null,
                },
                .attach => .{
                    .attach = if (json_event.data) |value|
                        try std.json.parseFromValueLeaky(Attachment, arena.allocator(), value, .{ .ignore_unknown_fields = true })
                    else
                        null,
                },
                .assign => .{
                    .assign = if (json_event.data) |value|
                        try std.json.parseFromValueLeaky(Assignment, arena.allocator(), value, .{ .ignore_unknown_fields = true })
                    else
                        null,
                },
                .patch => .{
                    .patch = if (json_event.data) |value|
                        try std.json.parseFromValueLeaky(Patch, arena.allocator(), value, .{ .ignore_unknown_fields = true })
                    else
                        null,
                },
                .patchrev => .{
                    .patchrev = if (json_event.data) |value|
                        try std.json.parseFromValueLeaky(PatchRev, arena.allocator(), value, .{ .ignore_unknown_fields = true })
                    else
                        null,
                },
            },
        };
    }

    pub fn randomId(random: std.Random) [event_id_size]u8 {
        var id_bytes: [event_id_size]u8 = undefined;
        random.bytes(&id_bytes);
        return id_bytes;
    }
};

// remove an event by emitting a null payload
pub fn remove(
    host: Host,
    comptime role: RepoRole,
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    io: std.Io,
    allocator: std.mem.Allocator,
    repo: *rp.Repo(repo_kind, repo_opts),
    id: *const [event_id_size]u8,
    kind: EventKind,
    author: CommitAuthor,
) !void {
    const DB = EventDB(repo_opts.hash);
    var event_db_maybe: ?LocalEventDB(repo_opts.hash) = if (repo_kind == .git) try LocalEventDB(repo_opts.hash).openReadOnly(io, allocator, repo.core.repo_dir) else null;
    defer if (event_db_maybe) |*event_db| event_db.deinit(io, allocator);
    const moment = (if (event_db_maybe) |*event_db|
        currentMomentFromDb(repo_opts.hash, event_db.db)
    else if (repo_kind == .git)
        return error.EventNotFound
    else
        currentMoment(repo_opts, repo)) catch return error.EventNotFound;
    const kind_map_cursor = try moment.getCursor(hash.hashInt(repo_opts.hash, event_index_key)) orelse return error.EventNotFound;
    const kind_map = try DB.HashMap(.read_only).init(kind_map_cursor);
    const stored_kind = (try readEventKind(repo_opts.hash, kind_map, id)) orelse return error.EventNotFound;
    if (stored_kind != kind) return error.EventNotFound;
    if (event_db_maybe) |*event_db| event_db.deinit(io, allocator);
    event_db_maybe = null;

    const event: Event = switch (kind) {
        .user => .{ .user = null },
        .repo => .{ .repo = null },
        .fork => .{ .fork = null },
        .grant => .{ .grant = null },
        .notify => .{ .notify = null },
        .discuss => .{ .discuss = null },
        .issue => .{ .issue = null },
        .comment => .{ .comment = null },
        .attach => .{ .attach = null },
        .assign => .{ .assign = null },
        .patchrev => .{ .patchrev = null },
        .patch => .{ .patch = null },
    };
    try consume(host, role, repo_kind, repo_opts, io, allocator, repo, events_ref, &.{.{
        .id = std.fmt.bytesToHex(id.*, .lower),
        .timestamp = @intCast(std.Io.Timestamp.now(io, .real).toSeconds()),
        .author = author,
        .event = event,
    }});
}

pub const undo_action = "haxy/events";
pub const merge_undo_action = "haxy/merge-events";

// index that tracks the events consumed in a given haxy moment
pub const moment_index_to_event_id_set_key = "moment-index->event-id-set";

// a haxy moment's own position in the haxy history
pub const moment_index_key = "moment-index";

// a moment's key in the set map
fn momentIndexKey(comptime hash_kind: hash.HashKind, moment_index: u64) hash.HashInt(hash_kind) {
    var buffer: [@sizeOf(u64)]u8 = undefined;
    std.mem.writeInt(u64, &buffer, moment_index, .big);
    return hash.hashInt(hash_kind, &buffer);
}

// the ids of the events a moment wrote, newest first, or null when it wrote none
pub fn momentEventIds(
    comptime DB: type,
    comptime hash_kind: hash.HashKind,
    haxy_moment: DB.HashMap(.read_only),
    moment_index: u64,
) !?DB.SortedSet(.read_only) {
    const sets_cursor = try haxy_moment.getCursor(hash.hashInt(hash_kind, moment_index_to_event_id_set_key)) orelse return null;
    const sets = try DB.HashMap(.read_only).init(sets_cursor);
    const ids_cursor = try sets.getCursor(momentIndexKey(hash_kind, moment_index)) orelse return null;
    return try DB.SortedSet(.read_only).init(ids_cursor);
}

// commit `events` (if any) as JSON commit messages on `ref`, then consume the
// events on `ref` into the db the repo's views read: the repo's own db for a
// xit repo, or the standalone event db next to a git repo. for a xit repo the
// commits and the consume run in one transaction, which also saves the
// mergeability of the patches the events touched.
pub fn consume(
    host: Host,
    comptime role: RepoRole,
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    io: std.Io,
    allocator: std.mem.Allocator,
    repo: *rp.Repo(repo_kind, repo_opts),
    ref: rf.Ref,
    events: []const EventWithId,
) !void {
    for (events) |event| {
        if (!role.allows(std.meta.activeTag(event.event))) return error.EventKindNotAllowed;
    }

    var resolved_remote_name: ?[]u8 = null;
    defer if (resolved_remote_name) |name| allocator.free(name);

    // the moment index a xit repo's transaction consumed into
    var moment_index: ?u64 = null;

    // a branch that only exists on a remote is consumed from its remote-tracking
    // ref, while commits go on the local branch, continuing from the remote tip
    // so a cloned repo's local branch stays connected to the server history
    const resolved_ref: rf.Ref, const first_parent_oids: ?[1][hash.hexLen(repo_opts.hash)]u8 = blk: {
        if (null != try repo.readRef(io, ref)) break :blk .{ ref, null };
        var remotes = try repo.listRemotes(io, allocator);
        defer remotes.deinit();
        for (remotes.sections.keys()) |remote_name| {
            const remote_ref: rf.Ref = .{ .kind = .{ .remote = remote_name }, .name = ref.name };
            if (try repo.readRef(io, remote_ref)) |oid| {
                if (events.len > 0) break :blk .{ ref, .{oid} };
                const name = try allocator.dupe(u8, remote_name);
                resolved_remote_name = name;
                break :blk .{ rf.Ref{ .kind = .{ .remote = name }, .name = ref.name }, null };
            }
        }
        if (events.len > 0) break :blk .{ ref, null };
        // the branch is gone (or never existed): drop any db from a previous
        // sync rather than serving its issues indefinitely
        if (repo_kind == .git) try LocalEventDB(repo_opts.hash).delete(io, repo.core.repo_dir);
        return;
    };

    switch (repo_kind) {
        .git => {
            try commitEvents(.git, repo_opts, .{ .core = &repo.core, .extra = .{} }, io, allocator, ref, events, first_parent_oids);

            var event_db = try LocalEventDB(repo_opts.hash).open(io, allocator, repo.core.repo_dir);
            defer event_db.deinit(io, allocator);

            try event_db.consume(repo_kind, repo_opts, io, allocator, repo, resolved_ref);
        },
        .xit => {
            const DB = rp.Repo(.xit, repo_opts).DB;
            const State = rp.Repo(.xit, repo_opts).State;
            // the patches these events write are checked in their transaction
            var patch_ids: std.ArrayList([event_id_size]u8) = .empty;
            defer patch_ids.deinit(allocator);
            if (role == .repo and host == .server) for (events) |event| {
                if (event.event == .patch and event.event.patch != null) try patch_ids.append(allocator, try parseEventId(&event.id));
            };

            const Ctx = struct {
                core: *rp.Repo(.xit, repo_opts).Core,
                io: std.Io,
                allocator: std.mem.Allocator,
                ref: rf.Ref,
                events: []const EventWithId,
                users_path: []const u8,
                patch_ids: []const [event_id_size]u8,
                first_parent_oids: ?[1][hash.hexLen(repo_opts.hash)]u8,
                moment_index: *?u64,

                pub fn run(ctx: @This(), cursor: *DB.Cursor(.read_write)) !void {
                    var moment = try DB.HashMap(.read_write).init(cursor.*);
                    const state = State(.read_write){ .core = ctx.core, .extra = .{ .moment = &moment } };

                    try commitEvents(.xit, repo_opts, state, ctx.io, ctx.allocator, ctx.ref, ctx.events, ctx.first_parent_oids);
                    ctx.moment_index.* = try consumeInTransaction(role, .xit, repo_opts, state, &moment, ctx.io, ctx.allocator, ctx.ref);
                    _ = try pch.updateMergeChecks(repo_opts, state, ctx.io, ctx.allocator, ctx.users_path, ctx.patch_ids, null);
                    try xit.undo.write(repo_opts, state, std.Io.Timestamp.now(ctx.io, .real).toSeconds(), .{ .custom = .{ .action_kind = undo_action } });
                }
            };

            try repo.core.db_file.lock(io, .exclusive);
            defer repo.core.db_file.unlock(io);

            const history = try DB.ArrayList(.read_write).init(repo.core.db.rootCursor());
            history.appendContext(.{ .slot = try history.getSlot(-1) }, Ctx{
                .core = &repo.core,
                .io = io,
                .allocator = allocator,
                .ref = resolved_ref,
                .events = events,
                .users_path = if (host == .server) host.server.users_path else "",
                .patch_ids = patch_ids.items,
                .first_parent_oids = first_parent_oids,
                .moment_index = &moment_index,
            }) catch |err| switch (err) {
                error.CancelTransaction => return,
                else => |e| return e,
            };
        },
    }

    if (role == .repo and host == .server and events.len > 0) {
        // before delivering, so a new assignee hears of their assignment
        notify.subscribeParticipants(io, allocator, host.server, repo.core.work_path, events);
        if (repo_kind == .xit) notify.deliverTransaction(io, allocator, host.server, repo_opts, repo, moment_index orelse unreachable, null, null);
        bumpRepoActivityAt(io, allocator, host.server, repo.core.work_path);
    }
}

// merge the remote events ref into the local events ref without touching head,
// the index, or the worktree, and consume the result. with `fetch_opts` the
// remote ref is fetched first. events that can't be consumed leave both refs
// where they were, since reads fall back to the remote ref without a local one.
pub fn mergeEvents(
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    io: std.Io,
    allocator: std.mem.Allocator,
    repo: *rp.Repo(repo_kind, repo_opts),
    remote_ref: rf.Ref,
    fetch_opts: ?xit.net.Opts(repo_opts.ProgressCtx),
) !void {
    switch (repo_kind) {
        .git => {
            const state: rp.Repo(.git, repo_opts).State(.read_write) = .{ .core = &repo.core, .extra = .{} };
            const fetched_before = try rf.readRecur(.git, repo_opts, state.readOnly(), io, .{ .ref = remote_ref });
            if (fetch_opts) |opts| try fetchEvents(.git, repo_opts, state, io, allocator, remote_ref, opts);

            // its exclusive lock keeps readers out until the refs are consumed or moved back
            var event_db = try LocalEventDB(repo_opts.hash).open(io, allocator, repo.core.repo_dir);
            defer event_db.deinit(io, allocator);

            const before = try rf.readRecur(.git, repo_opts, state.readOnly(), io, .{ .ref = events_ref });
            if (!try mergeEventsInTransaction(.git, repo_opts, state, io, allocator, remote_ref)) return;
            event_db.consume(.git, repo_opts, io, allocator, repo, events_ref) catch |err| {
                // git has no transactions, so the refs are put back by hand
                try setRef(.git, repo_opts, state, io, events_ref, if (before) |*oid| oid else null);
                try setRef(.git, repo_opts, state, io, remote_ref, if (fetched_before) |*oid| oid else null);
                return err;
            };
        },
        .xit => {
            const DB = rp.Repo(.xit, repo_opts).DB;
            const State = rp.Repo(.xit, repo_opts).State;

            const Ctx = struct {
                core: *rp.Repo(.xit, repo_opts).Core,
                io: std.Io,
                allocator: std.mem.Allocator,
                remote_ref: rf.Ref,
                fetch_opts: ?xit.net.Opts(repo_opts.ProgressCtx),

                pub fn run(ctx: @This(), cursor: *DB.Cursor(.read_write)) !void {
                    var moment = try DB.HashMap(.read_write).init(cursor.*);
                    const state = State(.read_write){ .core = ctx.core, .extra = .{ .moment = &moment } };
                    if (ctx.fetch_opts) |opts| try fetchEvents(.xit, repo_opts, state, ctx.io, ctx.allocator, ctx.remote_ref, opts);
                    // with nothing to merge, the local ref already has whatever was fetched
                    if (!try mergeEventsInTransaction(.xit, repo_opts, state, ctx.io, ctx.allocator, ctx.remote_ref)) return error.CancelTransaction;
                    // a tip that was consumed before cancels only the consume
                    _ = consumeInTransaction(.repo, .xit, repo_opts, state, &moment, ctx.io, ctx.allocator, events_ref) catch |err| switch (err) {
                        error.CancelTransaction => {},
                        else => |e| return e,
                    };
                    try xit.undo.write(repo_opts, state, std.Io.Timestamp.now(ctx.io, .real).toSeconds(), .{ .custom = .{ .action_kind = merge_undo_action } });
                }
            };

            try repo.core.db_file.lock(io, .exclusive);
            defer repo.core.db_file.unlock(io);

            const history = try DB.ArrayList(.read_write).init(repo.core.db.rootCursor());
            history.appendContext(.{ .slot = try history.getSlot(-1) }, Ctx{
                .core = &repo.core,
                .io = io,
                .allocator = allocator,
                .remote_ref = remote_ref,
                .fetch_opts = fetch_opts,
            }) catch |err| switch (err) {
                error.CancelTransaction => {},
                else => |e| return e,
            };
        },
    }
}

fn fetchEvents(
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    state: rp.Repo(repo_kind, repo_opts).State(.read_write),
    io: std.Io,
    allocator: std.mem.Allocator,
    remote_ref: rf.Ref,
    opts: xit.net.Opts(repo_opts.ProgressCtx),
) !void {
    const remote_name = switch (remote_ref.kind) {
        .remote => |name| name,
        else => unreachable,
    };
    var remote = try xit.net.Remote(repo_kind, repo_opts).open(state.readOnly(), io, allocator, remote_name);
    defer remote.deinit(io, allocator);
    try xit.net.fetch(repo_kind, repo_opts, state, io, allocator, &remote, opts);
}

fn setRef(
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    state: rp.Repo(repo_kind, repo_opts).State(.read_write),
    io: std.Io,
    ref: rf.Ref,
    oid: ?*const [hash.hexLen(repo_opts.hash)]u8,
) !void {
    var ref_path_buffer: [rf.MAX_REF_CONTENT_SIZE]u8 = undefined;
    const ref_path = try ref.toPath(&ref_path_buffer);
    if (oid) |value| return rf.write(repo_kind, repo_opts, state, io, ref_path, .{ .oid = value });
    rf.remove(repo_kind, repo_opts, state, io, ref_path) catch |err| switch (err) {
        error.RefNotFound => {},
        else => |e| return e,
    };
}

fn mergeEventsInTransaction(
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    state: rp.Repo(repo_kind, repo_opts).State(.read_write),
    io: std.Io,
    allocator: std.mem.Allocator,
    remote_ref: rf.Ref,
) !bool {
    const remote_oid = (try rf.readRecur(repo_kind, repo_opts, state.readOnly(), io, .{ .ref = remote_ref })) orelse return false;
    const local_oid_maybe = try rf.readRecur(repo_kind, repo_opts, state.readOnly(), io, .{ .ref = events_ref });

    var ref_path_buffer: [rf.MAX_REF_CONTENT_SIZE]u8 = undefined;
    const ref_path = try events_ref.toPath(&ref_path_buffer);
    const local_oid = local_oid_maybe orelse {
        try rf.write(repo_kind, repo_opts, state, io, ref_path, .{ .oid = &remote_oid });
        return true;
    };
    if (std.mem.eql(u8, &local_oid, &remote_oid)) return false;

    const ancestor_maybe: ?[hash.hexLen(repo_opts.hash)]u8 = mrg.commonAncestor(repo_kind, repo_opts, state.readOnly(), io, allocator, &local_oid, &remote_oid) catch |err| switch (err) {
        error.NoCommonAncestor => null,
        else => return err,
    };
    if (ancestor_maybe) |ancestor| {
        if (std.mem.eql(u8, &ancestor, &remote_oid)) return false;
        if (std.mem.eql(u8, &ancestor, &local_oid)) {
            try rf.write(repo_kind, repo_opts, state, io, ref_path, .{ .oid = &remote_oid });
            return true;
        }
    }

    const parent_oids = [_][hash.hexLen(repo_opts.hash)]u8{ local_oid, remote_oid };
    var tree = try obj.Tree.init(allocator);
    defer tree.deinit();
    _ = try obj.writeCommit(repo_kind, repo_opts, state, io, allocator, .{
        .message = "merge events",
        .parent_oids = &parent_oids,
    }, &tree, events_ref);
    return true;
}

// the file an attach event carries: the one entry in its commit's tree. the
// name and oid are allocated in `arena`.
fn attachedFile(
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    state: rp.Repo(repo_kind, repo_opts).State(.read_only),
    io: std.Io,
    allocator: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    tree_oid: *const [hash.hexLen(repo_opts.hash)]u8,
) !struct { name: []const u8, oid: []const u8 } {
    var tree_object = try obj.Object(repo_kind, repo_opts).init(state, io, allocator, tree_oid);
    defer tree_object.deinit();

    const entries = switch (tree_object.content) {
        .tree => |tree| tree.entries,
        else => return error.InvalidAttachment,
    };
    if (entries.count() != 1) return error.InvalidAttachment;
    const entry = entries.values()[0];
    if (entry.isTree()) return error.InvalidAttachment;
    const name = entries.keys()[0];
    if (!Attachment.nameValid(name)) return error.InvalidAttachment;

    const oid = std.fmt.bytesToHex(entry.oid, .lower);
    var object_reader = try obj.ObjectReader(repo_kind, repo_opts).init(state, io, allocator, &oid);
    defer object_reader.deinit();
    if (object_reader.header().kind != .blob) return error.InvalidAttachment;

    return .{
        .name = try arena.allocator().dupe(u8, name),
        .oid = try arena.allocator().dupe(u8, &oid),
    };
}

fn commitIdentity(line: []const u8) ![]const u8 {
    const close = std.mem.indexOfScalar(u8, line, '>') orelse return error.AuthorNotFound;
    return line[0 .. close + 1];
}

// commit each event as a JSON commit message on `ref` through `state`, so a
// xit repo can write them inside an already-open transaction
pub fn commitEvents(
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    state: rp.Repo(repo_kind, repo_opts).State(.read_write),
    io: std.Io,
    allocator: std.mem.Allocator,
    ref: rf.Ref,
    events: []const EventWithId,
    first_parent_oids: ?[1][hash.hexLen(repo_opts.hash)]u8,
) !void {
    var parent_oids: ?[]const [hash.hexLen(repo_opts.hash)]u8 = if (first_parent_oids) |*oids| oids else null;

    var json: std.Io.Writer.Allocating = .init(allocator);
    defer json.deinit();

    for (events) |event| {
        json.clearRetainingCapacity();
        try std.json.Stringify.value(event, .{}, &json.writer);
        if (json.written().len > max_event_size) return error.EventTooLarge;
        const author = try allocator.print("{s} <{s}>", .{ event.author.name, event.author.email });
        defer allocator.free(author);

        // every event gets a fresh tree
        var tree = try obj.Tree.init(allocator);
        defer tree.deinit();
        for (event.tree_entries) |entry| {
            switch (entry) {
                .blob => |blob| {
                    var oid_bytes: [hash.byteLen(repo_opts.hash)]u8 = @splat(0);
                    try obj.writeObject(repo_kind, repo_opts, state, io, allocator, blob.reader, .{ .kind = .blob, .size = blob.size }, &oid_bytes);
                    try tree.addBlobEntry(.{ .content = .{ .unix_permission = 0o644, .object_type = .regular_file } }, blob.name, &oid_bytes);
                },
                .tree => |nested| {
                    var oid_bytes: [hash.byteLen(repo_opts.hash)]u8 = undefined;
                    _ = try std.fmt.hexToBytes(&oid_bytes, nested.oid);
                    if (!std.mem.eql(u8, nested.oid, &std.fmt.bytesToHex(oid_bytes, .lower))) return error.InvalidTreeObject;
                    try tree.addTreeEntry(nested.name, &oid_bytes);
                },
            }
        }

        _ = try obj.writeCommit(repo_kind, repo_opts, state, io, allocator, .{
            .author = author,
            .message = json.written(),
            .timestamp = event.timestamp,
            .parent_oids = parent_oids,
            .allow_empty = true,
        }, &tree, ref);
        // later events parent on the ref's new tip
        parent_oids = null;
    }
}

// a standalone event db holding events consumed from a local repo's events
// branch. it lives inside the repo dir but is not part of the repo's own data,
// so viewing a repo never mutates it.
pub fn LocalEventDB(comptime hash_kind: hash.HashKind) type {
    return struct {
        file: std.Io.File,
        buffer: *std.Io.Writer.Allocating,
        db: *EventDB(hash_kind),

        const db_name = "haxy";
        const Self = @This();

        // open the db in `repo_dir` for writing, creating it if it doesn't exist
        pub fn open(io: std.Io, allocator: std.mem.Allocator, repo_dir: std.Io.Dir) !Self {
            const file = try repo_dir.createFile(io, db_name, .{ .truncate = false, .read = true, .lock = .exclusive });
            return fromFile(io, allocator, file);
        }

        // open the db in `repo_dir` for reading, or null if it doesn't exist
        pub fn openReadOnly(io: std.Io, allocator: std.mem.Allocator, repo_dir: std.Io.Dir) !?Self {
            const file = repo_dir.openFile(io, db_name, .{ .mode = .read_write, .lock = .shared }) catch |err| switch (err) {
                error.FileNotFound => return null,
                else => |e| return e,
            };
            return try fromFile(io, allocator, file);
        }

        // remove the db from `repo_dir`, so a repo whose events branch
        // disappeared doesn't keep showing stale issues
        pub fn delete(io: std.Io, repo_dir: std.Io.Dir) !void {
            repo_dir.deleteFile(io, db_name) catch |err| switch (err) {
                error.FileNotFound => {},
                else => |e| return e,
            };
        }

        fn fromFile(io: std.Io, allocator: std.mem.Allocator, file: std.Io.File) !Self {
            errdefer file.close(io);

            const buffer = try allocator.create(std.Io.Writer.Allocating);
            errdefer allocator.destroy(buffer);
            buffer.* = std.Io.Writer.Allocating.init(allocator);
            errdefer buffer.deinit();

            const db = try allocator.create(EventDB(hash_kind));
            errdefer allocator.destroy(db);
            db.* = try EventDB(hash_kind).init(io, .{ .file = file, .buffer = buffer });

            return .{ .file = file, .buffer = buffer, .db = db };
        }

        pub fn deinit(self: *Self, io: std.Io, allocator: std.mem.Allocator) void {
            self.file.close(io);
            self.buffer.deinit();
            allocator.destroy(self.buffer);
            allocator.destroy(self.db);
        }

        // consume the events on `repo`'s `ref` into this db. the db must come
        // from `open`, whose handle holds the exclusive lock guarding the
        // transaction.
        pub fn consume(
            self: *Self,
            comptime repo_kind: rp.RepoKind,
            comptime repo_opts: rp.RepoOpts(repo_kind),
            io: std.Io,
            allocator: std.mem.Allocator,
            repo: *rp.Repo(repo_kind, repo_opts),
            ref: rf.Ref,
        ) !void {
            comptime if (repo_opts.hash != hash_kind) @compileError("the repo must use the db's hash kind");
            const DB = EventDB(hash_kind);

            const Ctx = struct {
                repo: *rp.Repo(repo_kind, repo_opts),
                db: *DB,
                io: std.Io,
                allocator: std.mem.Allocator,
                ref: rf.Ref,

                pub fn run(ctx: @This(), cursor: *DB.Cursor(.read_write)) !void {
                    var moment = try DB.HashMap(.read_write).init(cursor.*);
                    const state = rp.Repo(repo_kind, repo_opts).State(.read_write){ .core = &ctx.repo.core, .extra = .{} };
                    _ = try consumeInTransaction(.repo, repo_kind, repo_opts, state, &moment, ctx.io, ctx.allocator, ctx.ref);
                }
            };

            const history = try DB.ArrayList(.read_write).init(self.db.rootCursor());
            history.appendContext(.{ .slot = try history.getSlot(-1) }, Ctx{
                .repo = repo,
                .db = self.db,
                .io = io,
                .allocator = allocator,
                .ref = ref,
            }) catch |err| switch (err) {
                error.CancelTransaction => {},
                else => |e| return e,
            };
        }
    };
}

// consume the events on `ref` into the db `moment` writes to, returning the
// moment index they landed in, or null when it only rewound to a tip consumed
// before. a tip already consumed cancels the transaction. events are read
// from `state`'s repo, which needn't be the repo backing the db — that's how
// a local (possibly git-backed) repo's events land in a standalone db.
pub fn consumeInTransaction(
    comptime role: RepoRole,
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    state: rp.Repo(repo_kind, repo_opts).State(.read_write),
    moment: *EventDB(repo_opts.hash).HashMap(.read_write),
    io: std.Io,
    allocator: std.mem.Allocator,
    ref: rf.Ref,
) !?u64 {
    const TempDB = CommitIterator(repo_kind, repo_opts).TempDB;
    const db_name = CommitIterator(repo_kind, repo_opts).db_name;

    // the commit iterator keeps its state in a scratch db, which is
    // written in one transaction so its writes aren't each committed
    const db_file = try state.core.repo_dir.createFile(io, db_name, .{ .truncate = true, .lock = .exclusive, .read = true });
    defer {
        db_file.close(io);
        state.core.repo_dir.deleteFile(io, db_name) catch {};
    }
    var buffer = std.Io.Writer.Allocating.init(allocator);
    defer buffer.deinit();
    // the db is scratch state that gets deleted after iteration, so
    // there is nothing worth fsyncing
    var temp_db = try TempDB.init(io, .{ .file = db_file, .buffer = &buffer, .fsync = false });

    var result: ?u64 = null;
    const Ctx = struct {
        state: rp.Repo(repo_kind, repo_opts).State(.read_write),
        moment: *EventDB(repo_opts.hash).HashMap(.read_write),
        io: std.Io,
        allocator: std.mem.Allocator,
        ref: rf.Ref,
        result: *?u64,

        pub fn run(ctx: @This(), cursor: *TempDB.Cursor(.read_write)) !void {
            ctx.result.* = try consumeWithScratch(role, repo_kind, repo_opts, ctx.state, ctx.moment, ctx.io, ctx.allocator, ctx.ref, cursor.*);
        }
    };
    try temp_db.runContext(Ctx{
        .state = state,
        .moment = moment,
        .io = io,
        .allocator = allocator,
        .ref = ref,
        .result = &result,
    });
    return result;
}

// the rest of consumeInTransaction, with the root of the commit iterator's scratch db
fn consumeWithScratch(
    comptime role: RepoRole,
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    state: rp.Repo(repo_kind, repo_opts).State(.read_write),
    moment: *EventDB(repo_opts.hash).HashMap(.read_write),
    io: std.Io,
    allocator: std.mem.Allocator,
    ref: rf.Ref,
    scratch_cursor: CommitIterator(repo_kind, repo_opts).TempDB.Cursor(.read_write),
) !?u64 {
    const DB = EventDB(repo_opts.hash);
    const read_state = state.readOnly();

    // the last_object_id represents the object id that was last consumed
    var last_object_id_maybe: ?[hash.byteLen(repo_opts.hash)]u8 = null;
    if (try moment.getCursor(hash.hashInt(repo_opts.hash, last_object_id_key))) |last_object_id_cursor| {
        var last_object_id_buffer: [hash.byteLen(repo_opts.hash)]u8 = undefined;
        _ = try last_object_id_cursor.readBytes(&last_object_id_buffer);
        last_object_id_maybe = last_object_id_buffer;
    }

    // the tip was already consumed, so there is nothing to do
    if (last_object_id_maybe) |*last_object_id| {
        const tip_hex = (try rf.readRecur(repo_kind, repo_opts, read_state, io, .{ .ref = ref })) orelse return error.OidNotFound;
        var tip: [hash.byteLen(repo_opts.hash)]u8 = undefined;
        _ = try std.fmt.hexToBytes(&tip, &tip_hex);
        if (std.mem.eql(u8, last_object_id, &tip)) return error.CancelTransaction;
    }

    // the list with all of haxy's state, including materialized views.
    // the reason it is a list is so we can keep every previous haxy
    // state, making it easy to revert to an older state if the user
    // rebases some of the past commits.
    const haxy_history_cursor = try moment.putCursor(hash.hashInt(repo_opts.hash, history_key));
    const haxy_history = try DB.ArrayList(.read_write).init(haxy_history_cursor);

    // add a new item to the haxy history list created above.
    // we call the item haxy_moments. it is a map of object id to haxy moment.
    // in other words, it maps each object id to a hash map containing the
    // state that the database was in when that object id was consumed.
    var haxy_moments_cursor = try haxy_history.appendCursor();
    // use the previous haxy_moments as the basis for this one if it exists
    if (try haxy_history.getCursor(-2)) |last_haxy_moments_cursor| {
        try haxy_moments_cursor.write(.{ .slot = try last_haxy_moments_cursor.slot() });
        // freeze so changes copy the previous haxy_moments instead of mutating it
        try haxy_moments_cursor.freeze();
    }
    var haxy_moments = try DB.HashMap(.read_write).init(haxy_moments_cursor);

    var commit_iter = try CommitIterator(repo_kind, repo_opts).init(read_state, io, allocator, scratch_cursor, haxy_moments.readOnly(), ref);

    // if there are no events to process, look at the oid at HEAD and update
    // the last_object_id to point to it. this is important in situations
    // where we do a merge and then force-push to remove the merge. see the
    // merge test for an example.
    if (commit_iter.newest_object_id == null) {
        const head_oid_hex = (try rf.readRecur(repo_kind, repo_opts, read_state, io, .{ .ref = ref })) orelse return error.OidNotFound;
        var head_oid: [hash.byteLen(repo_opts.hash)]u8 = undefined;
        _ = try std.fmt.hexToBytes(&head_oid, &head_oid_hex);

        const haxy_moment_cursor = try haxy_moments.getCursor(hash.bytesToInt(repo_opts.hash, &head_oid)) orelse return error.CursorNotFound;
        const haxy_moment = try DB.HashMap(.read_only).init(haxy_moment_cursor);

        const moment_index_cursor = try haxy_moment.getCursor(hash.hashInt(repo_opts.hash, moment_index_key)) orelse return error.CursorNotFound;
        const moment_index = try moment_index_cursor.readUint();

        try haxy_history.slice(moment_index + 1);
        try moment.put(hash.hashInt(repo_opts.hash, last_object_id_key), .{ .bytes = &head_oid });
        return null;
    }

    // if this branch was rebased and force pushed, we need to detect that and
    // properly revert the haxy state to the last valid state. we detect this
    // by simply asking if the last event is a descendent of the last event
    // we consumed. if it isn't, then we know the haxy state needs to be reverted.
    if (last_object_id_maybe) |*last_object_id| {
        var is_rebased = false;
        const newest_object_id = commit_iter.newest_object_id orelse return error.OidNotFound;

        _ = mrg.getDescendent(
            repo_kind,
            repo_opts,
            read_state,
            io,
            allocator,
            &std.fmt.bytesToHex(last_object_id, .lower),
            &std.fmt.bytesToHex(&newest_object_id, .lower),
        ) catch |err| switch (err) {
            error.DescendentNotFound => is_rebased = true,
            else => |e| return e,
        };

        if (is_rebased) {
            const oldest_object_id = commit_iter.oldest_object_id orelse return error.OidNotFound;
            var oldest_object = try obj.Object(repo_kind, repo_opts).init(read_state, io, allocator, &std.fmt.bytesToHex(oldest_object_id, .lower));
            defer oldest_object.deinit();

            const parent_oids = oldest_object.content.commit.metadata.parent_oids orelse return error.ParentOidsNotFound;
            switch (parent_oids.len) {
                0 => {
                    // the branch was rebased all the way to the very beginning.
                    // we have a repo event with no parent, which means it is now
                    // the very first event. all we need to do is set the haxy
                    // history list to be empty and make a new haxy_moments map
                    // to work with. a new admin repo's first event lands here
                    // too, discarding the empty state initAdminRepo wrote.

                    try haxy_history.slice(0);
                    haxy_moments_cursor = try haxy_history.appendCursor();
                    haxy_moments = try DB.HashMap(.read_write).init(haxy_moments_cursor);

                    last_object_id_maybe = null;
                },
                1 => {
                    var oid: [hash.byteLen(repo_opts.hash)]u8 = undefined;
                    _ = try std.fmt.hexToBytes(&oid, &parent_oids[0]);

                    const old_moment_cursor = try haxy_moments.getCursor(hash.bytesToInt(repo_opts.hash, &oid)) orelse return error.CursorNotFound;
                    const old_moment = try DB.HashMap(.read_only).init(old_moment_cursor);

                    const old_moment_index_cursor = try old_moment.getCursor(hash.hashInt(repo_opts.hash, moment_index_key)) orelse return error.CursorNotFound;
                    const old_moment_index = try old_moment_index_cursor.readUint();

                    // resize the haxy history list so we truncate all the
                    // moments that were created after the parent_oid was consumed
                    try haxy_history.slice(old_moment_index + 1);

                    // make a new haxy moment and set its initial value to the last haxy moment
                    haxy_moments_cursor = try haxy_history.appendCursor();
                    const old_haxy_moments_cursor = try haxy_history.getCursor(old_moment_index) orelse return error.CursorNotFound;
                    try haxy_moments_cursor.write(.{ .slot = try old_haxy_moments_cursor.slot() });
                    // freeze so changes copy the old haxy_moments instead of mutating it
                    try haxy_moments_cursor.freeze();
                    haxy_moments = try DB.HashMap(.read_write).init(haxy_moments_cursor);

                    last_object_id_maybe = oid;
                },
                else => return error.UnexpectedParentCount,
            }
        }
    }

    while (try commit_iter.next()) |repo_event_oid| {
        var commit_object = try obj.Object(repo_kind, repo_opts).init(read_state, io, allocator, &std.fmt.bytesToHex(repo_event_oid, .lower));
        defer commit_object.deinit();

        const parent_oids = commit_object.content.commit.metadata.parent_oids orelse return error.ParentOidsNotFound;

        // create a moment for this object id
        var haxy_moment_cursor = try haxy_moments.putCursor(hash.bytesToInt(repo_opts.hash, &repo_event_oid));

        // if there was a previous object id, set this haxy moment's initial value to it.
        // this efficiently "clones" the map so we make further modifications based on it.
        if (parent_oids.len > 0) {
            var first_parent_oid: [hash.byteLen(repo_opts.hash)]u8 = undefined;
            _ = try std.fmt.hexToBytes(&first_parent_oid, &parent_oids[0]);

            const first_parent_haxy_moment_cursor = try haxy_moments.getCursor(hash.bytesToInt(repo_opts.hash, &first_parent_oid)) orelse return error.CursorNotFound;
            try haxy_moment_cursor.write(.{ .slot = try first_parent_haxy_moment_cursor.slot() });
            // freeze so changes copy the parent's haxy moment instead of mutating it
            try haxy_moment_cursor.freeze();
        }

        const haxy_moment = try DB.HashMap(.read_write).init(haxy_moment_cursor);

        // graph generation gives every event a causal order independent of
        // commit timestamps. concurrent events tie-break by id in their index.
        var event_order: u64 = 1;
        for (parent_oids) |*parent_oid| {
            var parent_id: [hash.byteLen(repo_opts.hash)]u8 = undefined;
            _ = try std.fmt.hexToBytes(&parent_id, parent_oid);
            const parent_cursor = try haxy_moments.getCursor(hash.bytesToInt(repo_opts.hash, &parent_id)) orelse return error.CursorNotFound;
            const parent = try DB.HashMap(.read_only).init(parent_cursor);
            const parent_order_cursor = try parent.getCursor(hash.hashInt(repo_opts.hash, event_order_key)) orelse return error.CursorNotFound;
            const parent_order = try parent_order_cursor.readUint();
            event_order = @max(event_order, parent_order +| 1);
        }
        try haxy_moment.put(hash.hashInt(repo_opts.hash, event_order_key), .{ .uint = event_order });

        // merge changes from every parent after the first parent. the common
        // ancestor is the baseline, so a later parent only contributes records
        // it changed relative to the merge base. only the record maps are
        // merged; every other view is derived from them, and each kind's
        // `consume` re-derives its own as the winning records are written.
        if (parent_oids.len > 1) {
            for (parent_oids[1..]) |*parent_oid| {
                var oid: [hash.byteLen(repo_opts.hash)]u8 = undefined;
                _ = try std.fmt.hexToBytes(&oid, parent_oid);

                const parent_haxy_moment_cursor = try haxy_moments.getCursor(hash.bytesToInt(repo_opts.hash, &oid)) orelse return error.CursorNotFound;
                const parent_haxy_moment = try DB.HashMap(.read_only).init(parent_haxy_moment_cursor);

                // histories that began on two hosts before they first synced share no baseline
                const baseline_oid_hex_maybe: ?[hash.hexLen(repo_opts.hash)]u8 = mrg.commonAncestor(repo_kind, repo_opts, read_state, io, allocator, &parent_oids[0], parent_oid) catch |err| switch (err) {
                    error.NoCommonAncestor => null,
                    else => |e| return e,
                };
                var baseline_haxy_moment: ?DB.HashMap(.read_only) = null;
                if (baseline_oid_hex_maybe) |baseline_oid_hex| {
                    var baseline_oid: [hash.byteLen(repo_opts.hash)]u8 = undefined;
                    _ = try std.fmt.hexToBytes(&baseline_oid, &baseline_oid_hex);
                    const baseline_haxy_moment_cursor = try haxy_moments.getCursor(hash.bytesToInt(repo_opts.hash, &baseline_oid)) orelse return error.CursorNotFound;
                    baseline_haxy_moment = try DB.HashMap(.read_only).init(baseline_haxy_moment_cursor);
                }

                inline for (@typeInfo(Event).@"union".field_types) |field_type| {
                    const T = @typeInfo(field_type).optional.child;
                    try merge(T, DB, repo_opts.hash, allocator, haxy_moment, parent_haxy_moment, baseline_haxy_moment);
                }
            }
        }

        // associate this moment with the index it will first appear at in the
        // haxy history list. this will be important later so we can truncate
        // that list if the user ever rebases starting at this object id.
        const moment_index = try haxy_history.count() - 1;
        try haxy_moment.put(hash.hashInt(repo_opts.hash, moment_index_key), .{ .uint = moment_index });

        // consume the event unless it's a merge commit
        if (parent_oids.len <= 1) {
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();

            // read the message from the commit
            var message: std.ArrayList(u8) = .empty;
            try commit_object.readMessage(arena.allocator(), &message, .limited(max_event_size));

            const event_with_id = try EventWithId.fromString(&arena, message.items);
            if (!role.allows(std.meta.activeTag(event_with_id.event))) return error.EventKindNotAllowed;

            const current_event_id = try parseEventId(&event_with_id.id);

            // associate the transaction with the events it writes. this is
            // used by the undo tab to link the events that were affected
            // by a given transaction.
            {
                const sets = try DB.HashMap(.read_write).init(try haxy_moment.putCursor(hash.hashInt(repo_opts.hash, moment_index_to_event_id_set_key)));
                const ids = try DB.SortedSet(.read_write).init(try sets.putCursor(momentIndexKey(repo_opts.hash, moment_index)));
                try ids.put(&orderKeyDesc(event_order, &current_event_id));
            }

            // wrap the payload into the record `consume` stores, with its
            // commit-derived fields; on update, `consume` preserves the
            // existing record's
            switch (event_with_id.event) {
                .user => |event_maybe| {
                    const record_maybe: ?User.Record = if (event_maybe) |event| .{ .event = event, .created_order = event_order, .updated_order = event_order } else null;
                    try User.consume(DB, repo_opts.hash, haxy_moment, &current_event_id, record_maybe, &arena, &repo_event_oid);
                },
                .repo => |event_maybe| {
                    const record_maybe: ?Repo.Record = if (event_maybe) |event| .{ .event = event, .created_order = event_order, .updated_order = event_order } else null;
                    try Repo.consume(DB, repo_opts.hash, haxy_moment, &current_event_id, record_maybe, &arena, &repo_event_oid);
                },
                .fork => |event_maybe| {
                    const record_maybe: ?Fork.Record = if (event_maybe) |event| .{ .event = event, .created_order = event_order, .updated_order = event_order } else null;
                    try Fork.consume(DB, repo_opts.hash, haxy_moment, &current_event_id, record_maybe, &arena, &repo_event_oid);
                },
                .grant => |event_maybe| {
                    const record_maybe: ?Grant.Record = if (event_maybe) |event| .{ .event = event, .created_order = event_order, .updated_order = event_order } else null;
                    try Grant.consume(DB, repo_opts.hash, haxy_moment, &current_event_id, record_maybe, &arena, &repo_event_oid);
                },
                .notify => |event_maybe| {
                    const record_maybe: ?Notify.Record = if (event_maybe) |event| .{ .event = event, .created_order = event_order, .updated_order = event_order } else null;
                    try Notify.consume(DB, repo_opts.hash, haxy_moment, &current_event_id, record_maybe, &arena, &repo_event_oid);
                },
                .discuss => |event_maybe| {
                    const record_maybe: ?Discussion.Record = if (event_maybe) |event| .{
                        .event = event,
                        .author_email = authorEmail(commit_object.content.commit.metadata.author orelse ""),
                        .created_timestamp = commit_object.content.commit.metadata.timestamp,
                        .created_order = event_order,
                        .updated_order = event_order,
                    } else null;
                    try Discussion.consume(DB, repo_opts.hash, haxy_moment, &current_event_id, record_maybe, &arena, &repo_event_oid);
                },
                .issue => |event_maybe| {
                    const record_maybe: ?Issue.Record = if (event_maybe) |event| .{
                        .event = event,
                        .author_email = authorEmail(commit_object.content.commit.metadata.author orelse ""),
                        .created_timestamp = commit_object.content.commit.metadata.timestamp,
                        .created_order = event_order,
                        .updated_order = event_order,
                    } else null;
                    try Issue.consume(DB, repo_opts.hash, haxy_moment, &current_event_id, record_maybe, &arena, &repo_event_oid);
                },
                .comment => |event_maybe| {
                    const record_maybe: ?Comment.Record = if (event_maybe) |event| .{
                        .event = event,
                        .author_email = authorEmail(commit_object.content.commit.metadata.author orelse ""),
                        .created_timestamp = commit_object.content.commit.metadata.timestamp,
                        .created_order = event_order,
                        .updated_order = event_order,
                    } else null;
                    try Comment.consume(DB, repo_opts.hash, haxy_moment, &current_event_id, record_maybe, &arena, &repo_event_oid);
                },
                .attach => |event_maybe| {
                    const record_maybe: ?Attachment.Record = if (event_maybe) |event| blk: {
                        const entry = try attachedFile(repo_kind, repo_opts, read_state, io, allocator, &arena, &commit_object.content.commit.tree);
                        break :blk .{
                            .event = event,
                            .author_email = authorEmail(commit_object.content.commit.metadata.author orelse ""),
                            .created_order = event_order,
                            .updated_order = event_order,
                            .name = entry.name,
                            .blob_oid = entry.oid,
                        };
                    } else null;
                    try Attachment.consume(DB, repo_opts.hash, haxy_moment, &current_event_id, record_maybe, &arena, &repo_event_oid);
                },
                .assign => |event_maybe| {
                    const record_maybe: ?Assignment.Record = if (event_maybe) |event| .{
                        .event = event,
                        .author_email = authorEmail(commit_object.content.commit.metadata.author orelse ""),
                        .created_order = event_order,
                        .updated_order = event_order,
                    } else null;
                    try Assignment.consume(DB, repo_opts.hash, haxy_moment, &current_event_id, record_maybe, &arena, &repo_event_oid);
                },
                .patchrev => |event_maybe| {
                    const record_maybe: ?PatchRev.Record = if (event_maybe) |event| blk: {
                        const trees = try PatchRev.readTrees(repo_kind, repo_opts, read_state, io, allocator, &commit_object.content.commit.tree);
                        const existing_maybe = try PatchRev.readById(DB, repo_opts.hash, haxy_moment.readOnly(), &arena, &current_event_id);
                        const event_oid = std.fmt.bytesToHex(repo_event_oid, .lower);

                        var patch_oid: [hash.hexLen(repo_opts.hash)]u8 = undefined;
                        if (existing_maybe) |existing| {
                            if (existing.patch_oid.len != patch_oid.len) return error.InvalidPatch;
                            @memcpy(&patch_oid, existing.patch_oid);
                        } else {
                            const author = try commitIdentity(commit_object.content.commit.metadata.author orelse return error.AuthorNotFound);
                            const committer = try commitIdentity(commit_object.content.commit.metadata.committer orelse author);
                            patch_oid = try PatchRev.writeSquashCommit(
                                repo_kind,
                                repo_opts,
                                state,
                                io,
                                allocator,
                                event,
                                &trees.head,
                                author,
                                committer,
                                commit_object.content.commit.metadata.timestamp,
                            );
                        }

                        break :blk .{
                            .event = event,
                            .author_email = authorEmail(commit_object.content.commit.metadata.author orelse ""),
                            .created_order = event_order,
                            .updated_order = event_order,
                            .event_oid = &event_oid,
                            .base_tree_oid = &trees.base,
                            .head_tree_oid = &trees.head,
                            .patch_oid = &patch_oid,
                            .commit_count = PatchRev.commitCount(repo_kind, repo_opts, read_state, io, allocator, event.base_oid, event.source_oid) catch null,
                        };
                    } else null;
                    try PatchRev.consume(DB, repo_opts.hash, haxy_moment, &current_event_id, record_maybe, &arena, &repo_event_oid);
                },
                .patch => |event_maybe| {
                    const record_maybe: ?Patch.Record = if (event_maybe) |event| .{
                        .event = event,
                        .author_email = authorEmail(commit_object.content.commit.metadata.author orelse ""),
                        .created_timestamp = commit_object.content.commit.metadata.timestamp,
                        .created_order = event_order,
                        .updated_order = event_order,
                    } else null;
                    try Patch.consume(DB, repo_opts.hash, haxy_moment, &current_event_id, record_maybe, &arena, &repo_event_oid);
                },
            }
        }

        // the current object id is now the last one
        last_object_id_maybe = repo_event_oid;
    }

    // the moments share data with earlier ones, and later writes in this
    // transaction, such as saved merge checks, reach them through cursors
    // that aren't frozen
    try moment.cursor.db.freeze();

    if (last_object_id_maybe) |*last_object_id| {
        try moment.put(hash.hashInt(repo_opts.hash, last_object_id_key), .{ .bytes = last_object_id });
    }

    return try haxy_history.count() - 1;
}

// the conflicted records of one kind, keyed by the same order key its id set
// uses, so this doubles as the index the conflicts view lists and counts. every
// value under an entry is a slot reference to a structure that already exists:
//
//   <order key> -> conflict entry
//     conflicted-fields        the conflicting field names, space separated
//     base-record              the merge base's whole record
//     their-record             the merged-in side's whole record
//     their-field->oid         that side's field name to commit map
//
// our own value is the live record and our commit is in the kind's oid map, so
// neither is repeated here.
pub const conflicted_fields_key = "conflicted-fields";
pub const base_record_key = "base-record";
pub const their_record_key = "their-record";
pub const their_field_to_oid_key = "their-field->oid";

// record the commit against every field this event changes. a merge passes no
// oid, since each field's winner may come from a different side.
pub fn writeOid(
    comptime T: type,
    comptime DB: type,
    comptime hash_kind: hash.HashKind,
    id_to_field_to_oid: DB.HashMap(.read_write),
    record_key: hash.HashInt(hash_kind),
    existing_maybe: ?T,
    event: T,
    event_oid: ?[]const u8,
) !void {
    const oid = event_oid orelse return;

    // created only once a field actually changes
    var field_oids: ?DB.SortedMap(.read_write) = null;

    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types) |field_name, field_type| {
        const changed = if (existing_maybe) |existing|
            !fieldEqual(field_type, @field(existing, field_name), @field(event, field_name))
        else
            true;
        if (changed) {
            if (field_oids == null) {
                field_oids = try DB.SortedMap(.read_write).init(try id_to_field_to_oid.putCursor(record_key));
            }
            if (field_oids) |map| try map.put(field_name, .{ .bytes = oid });
        }
    }
}

// the whole field list, space separated, is the longest it can get
fn conflictedFieldsMaxLen(comptime T: type) usize {
    var len: usize = 0;
    for (@typeInfo(T).@"struct".field_names) |name| len += name.len + 1;
    return len;
}

pub const MergePolicy = enum {
    field_conflicts,
    target_wins,
};

// what a three-way merge did with a field
pub const FieldMerge = enum {
    // the target's value stands, because neither side changed it, both made the
    // same change, or only the target changed it
    kept,
    parent,
    conflicted,
};

// three-way merge each field. one only the parent changed takes the parent's
// value; one both sides changed differently keeps the target's. a missing
// baseline makes every differing field a conflict.
fn mergeFields(
    comptime T: type,
    baseline_maybe: ?T,
    target: T,
    parent: T,
    outcome: *[@typeInfo(T).@"struct".field_names.len]FieldMerge,
) T {
    var merged = target;

    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types, 0..) |field_name, field_type, i| {
        const target_value = @field(target, field_name);
        const parent_value = @field(parent, field_name);

        if (!fieldEqual(field_type, target_value, parent_value)) {
            outcome[i] = if (baseline_maybe) |baseline| blk: {
                const baseline_value = @field(baseline, field_name);
                if (fieldEqual(field_type, target_value, baseline_value)) {
                    @field(merged, field_name) = parent_value;
                    break :blk .parent;
                }
                // only the target changed it
                if (fieldEqual(field_type, parent_value, baseline_value)) break :blk .kept;
                break :blk .conflicted;
            } else .conflicted;
        }
    }

    return merged;
}

// three-way merge of one kind's records from a merge parent. kinds that expose
// conflicts merge field by field; the others take one whole record. the result
// goes through the kind's `consume`, which re-derives the indexes from it. a
// removal carries over unless the other side changed the record, so a merge
// never fails.
pub fn merge(
    comptime T: type,
    comptime DB: type,
    comptime hash_kind: hash.HashKind,
    allocator: std.mem.Allocator,
    haxy_moment: DB.HashMap(.read_write),
    parent_moment: DB.HashMap(.read_only),
    // null when the histories share no merge base
    baseline_moment_maybe: ?DB.HashMap(.read_only),
) !void {
    const parent_set_cursor = try parent_moment.getCursor(hash.hashInt(hash_kind, T.all_id_set_key)) orelse return;
    const parent_set = try DB.SortedSet(.read_only).init(parent_set_cursor);

    const parent_records_cursor = try parent_moment.getCursor(hash.hashInt(hash_kind, T.record_map_key)) orelse return;
    const parent_records = try DB.HashMap(.read_only).init(parent_records_cursor);

    var baseline_records: ?DB.HashMap(.read_only) = null;
    if (baseline_moment_maybe) |baseline_moment| if (try baseline_moment.getCursor(hash.hashInt(hash_kind, T.record_map_key))) |cursor| {
        baseline_records = try DB.HashMap(.read_only).init(cursor);
    };

    var parent_conflicts: ?DB.SortedMap(.read_only) = null;
    var baseline_conflicts: ?DB.SortedMap(.read_only) = null;
    var parent_id_to_field_to_oid: ?DB.HashMap(.read_only) = null;
    switch (comptime T.merge_policy) {
        .field_conflicts => {
            if (try parent_moment.getCursor(hash.hashInt(hash_kind, T.conflicts_key))) |cursor| {
                parent_conflicts = try DB.SortedMap(.read_only).init(cursor);
            }
            if (baseline_moment_maybe) |baseline_moment| if (try baseline_moment.getCursor(hash.hashInt(hash_kind, T.conflicts_key))) |cursor| {
                baseline_conflicts = try DB.SortedMap(.read_only).init(cursor);
            };
            if (try parent_moment.getCursor(hash.hashInt(hash_kind, T.id_to_field_to_oid_key))) |cursor| {
                parent_id_to_field_to_oid = try DB.HashMap(.read_only).init(cursor);
            }
        },
        .target_wins => {},
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var iter = try parent_set.iteratorFromIndex(0);
    while (try iter.next()) |kv_pair_cursor| {
        const event_id = try readOrderKeyId(DB, kv_pair_cursor);
        const record_key = hash.hashInt(hash_kind, &event_id);

        _ = arena.reset(.retain_capacity);

        const parent_record_cursor = try parent_records.getCursor(record_key) orelse continue;
        const parent_slot = try parent_record_cursor.slot();
        const baseline_slot = if (baseline_records) |map| try map.getSlot(record_key) else null;

        // the parent left this record alone
        if (baseline_slot) |slot| {
            if (slot.eql(parent_slot)) continue;
        }

        const parent_record = try read(T.Record, DB, hash_kind, &arena, try DB.HashMap(.read_only).init(parent_record_cursor));

        // re-derived every iteration, since `consume` writes through its own
        // handles
        const target_records_cursor = try haxy_moment.putCursor(hash.hashInt(hash_kind, T.record_map_key));
        const target_records = try DB.HashMap(.read_write).init(target_records_cursor);

        // a record the target doesn't have arrives wholesale from the parent
        var outcome: [@typeInfo(T).@"struct".field_names.len]FieldMerge = @splat(.parent);
        var merged = parent_record;

        if (try target_records.getCursor(record_key)) |target_record_cursor| {
            // both sides share the change
            if ((try target_record_cursor.slot()).eql(parent_slot)) continue;

            const target_record = try read(T.Record, DB, hash_kind, &arena, try DB.HashMap(.read_only).init(target_record_cursor));

            var baseline_record: ?T.Record = null;
            if (baseline_records) |map| {
                if (try map.getCursor(record_key)) |baseline_record_cursor| {
                    baseline_record = try read(T.Record, DB, hash_kind, &arena, try DB.HashMap(.read_only).init(baseline_record_cursor));
                }
            }

            switch (comptime T.merge_policy) {
                .field_conflicts => {
                    outcome = @splat(.kept);
                    merged = target_record;
                    merged.event = mergeFields(T, if (baseline_record) |baseline| baseline.event else null, target_record.event, parent_record.event, &outcome);
                    merged.updated_order = @max(target_record.updated_order, parent_record.updated_order);
                    if (comptime @hasDecl(T, "resolveMerge")) {
                        T.resolveMerge(target_record.event, parent_record.event, &merged.event, &outcome);
                    }

                    // merge the removed state separately from serialized fields. removal
                    // carries over an unchanged record, while an edit or restoration
                    // keeps it active.
                    merged.removed = if (target_record.removed == parent_record.removed)
                        target_record.removed
                    else if (baseline_record) |baseline| blk: {
                        const active = if (!target_record.removed) target_record else parent_record;
                        if (active.removed != baseline.removed) break :blk false;
                        if (!fieldsEqual(T, active.event, baseline.event)) break :blk false;
                        break :blk true;
                    } else false;
                },
                .target_wins => {
                    // an uncontested parent change carries over. if both sides
                    // changed the record, the target wins as a whole, except that
                    // an edit or restoration wins over a removal.
                    const target_changed = if (baseline_slot) |slot|
                        !(try target_record_cursor.slot()).eql(slot)
                    else
                        true;
                    merged = if (!target_changed)
                        parent_record
                    else if (target_record.removed != parent_record.removed)
                        if (target_record.removed) parent_record else target_record
                    else
                        target_record;
                },
            }
        }

        // the index is unique, so a key the target gave to a different record
        // leaves this one out rather than stranding that one behind a name it
        // no longer owns
        if (!merged.removed and @hasDecl(T, "name_index_key")) {
            const name_index_cursor = try haxy_moment.putCursor(hash.hashInt(hash_kind, T.name_index_key));
            const name_index = try DB.SortedMap(.read_write).init(name_index_cursor);
            if (try name_index.getCursor(merged.event.name)) |owner_cursor| {
                var owner_id: [event_id_size]u8 = undefined;
                _ = try owner_cursor.readBytes(&owner_id);
                if (!std.mem.eql(u8, &owner_id, &event_id)) continue;
            }
        }

        // `consume` sets no oids, since each field's winner may come from
        // a different side
        try T.consume(DB, hash_kind, haxy_moment, &event_id, merged, &arena, null);

        switch (comptime T.merge_policy) {
            .field_conflicts => {},
            .target_wins => continue,
        }

        // removed records do not carry field conflicts
        if (merged.removed) continue;

        const conflicts_cursor = try haxy_moment.putCursor(hash.hashInt(hash_kind, T.conflicts_key));
        const conflicts = try DB.SortedMap(.read_write).init(conflicts_cursor);
        const id_to_field_to_oid_cursor = try haxy_moment.putCursor(hash.hashInt(hash_kind, T.id_to_field_to_oid_key));
        const id_to_field_to_oid = try DB.HashMap(.read_write).init(id_to_field_to_oid_cursor);
        const merged_key = orderKeyDesc(merged.created_order, &event_id);

        var parent_field_oids: ?DB.SortedMap(.read_only) = null;
        if (parent_id_to_field_to_oid) |map| {
            if (try map.getCursor(record_key)) |field_oids_cursor| {
                parent_field_oids = try DB.SortedMap(.read_only).init(field_oids_cursor);
            }
        }
        // created only once a field actually comes from the parent
        var field_oids: ?DB.SortedMap(.read_write) = null;

        // the fields both sides changed differently, space separated
        var conflicted_fields: [conflictedFieldsMaxLen(T)]u8 = undefined;
        var conflicted_len: usize = 0;

        inline for (@typeInfo(T).@"struct".field_names, 0..) |field_name, i| {
            switch (outcome[i]) {
                // the target's value stands, so its oid does too
                .kept => {},
                // the parent set this value, so its commit takes the field. a
                // parent with no oid took its own value from a merge, leaving
                // the field unattributed rather than crediting the target's
                // commit for a value it no longer holds.
                .parent => {
                    if (field_oids == null) {
                        field_oids = try DB.SortedMap(.read_write).init(try id_to_field_to_oid.putCursor(record_key));
                    }
                    const map = field_oids orelse unreachable;
                    const parent_oid = if (parent_field_oids) |parent_map| try parent_map.getCursor(field_name) else null;
                    if (parent_oid) |oid_cursor| {
                        try map.put(field_name, .{ .slot = try oid_cursor.slot() });
                    } else {
                        _ = try map.remove(field_name);
                    }
                },
                .conflicted => {
                    if (conflicted_len > 0) {
                        conflicted_fields[conflicted_len] = ' ';
                        conflicted_len += 1;
                    }
                    @memcpy(conflicted_fields[conflicted_len..][0..field_name.len], field_name);
                    conflicted_len += field_name.len;
                },
            }
        }

        if (conflicted_len > 0) {
            // each side's whole record is stored by reference, so the view can
            // show any of them or take theirs wholesale
            _ = try conflicts.remove(&merged_key);
            const conflict = try DB.HashMap(.read_write).init(try conflicts.putCursor(&merged_key));
            try conflict.put(hash.hashInt(hash_kind, conflicted_fields_key), .{ .bytes = conflicted_fields[0..conflicted_len] });
            try conflict.put(hash.hashInt(hash_kind, base_record_key), .{ .slot = baseline_slot });
            try conflict.put(hash.hashInt(hash_kind, their_record_key), .{ .slot = parent_slot });
            if (parent_field_oids) |map| {
                try conflict.put(hash.hashInt(hash_kind, their_field_to_oid_key), .{ .slot = try map.slot() });
            }
            continue;
        }

        // created_order never changes, so the parent keys this record's conflict
        // identically, and it carries over when the target has none, unless the
        // parent's entry is unchanged from the baseline, meaning the target
        // inherited it too and resolving it removed it here.
        if (parent_conflicts) |map| {
            if (null == try conflicts.getCursor(&merged_key)) {
                if (try map.getSlot(&merged_key)) |conflict_slot| {
                    const baseline_conflict_slot = if (baseline_conflicts) |baseline_map| try baseline_map.getSlot(&merged_key) else null;
                    const resolved = if (baseline_conflict_slot) |slot| slot.eql(conflict_slot) else false;
                    if (!resolved) try conflicts.put(&merged_key, .{ .slot = conflict_slot });
                }
            }
        }
    }
}

// a comment, attachment or assignment a write names under a thread
pub const ThreadChild = union(enum) {
    comment: *const [event_id_size]u8,
    attach: *const [event_id_size]u8,
    assign: *const [event_id_size]u8,
};

// whether `thread_id` names a thread of `thread_kind` in the repo's events, and
// `child`, when given, belongs to it. a caller's url can claim any kind for any
// id, so every write under a thread checks its claim here first.
pub fn threadHolds(
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    io: std.Io,
    allocator: std.mem.Allocator,
    repo: *rp.Repo(repo_kind, repo_opts),
    thread_kind: EventKind,
    thread_id: *const [event_id_size]u8,
    child_maybe: ?ThreadChild,
) !bool {
    const DB = EventDB(repo_opts.hash);
    var event_db_maybe: ?LocalEventDB(repo_opts.hash) = if (repo_kind == .git) try LocalEventDB(repo_opts.hash).openReadOnly(io, allocator, repo.core.repo_dir) else null;
    defer if (event_db_maybe) |*event_db| event_db.deinit(io, allocator);
    const moment = (if (event_db_maybe) |*event_db|
        currentMomentFromDb(repo_opts.hash, event_db.db)
    else if (repo_kind == .git)
        return false
    else
        currentMoment(repo_opts, repo)) catch return false;

    // only these kinds are threads
    switch (thread_kind) {
        .discuss, .issue, .patch => {},
        else => return false,
    }
    const kinds_cursor = try moment.getCursor(hash.hashInt(repo_opts.hash, event_index_key)) orelse return false;
    const kinds = try DB.HashMap(.read_only).init(kinds_cursor);
    if ((try readEventKind(repo_opts.hash, kinds, thread_id)) != thread_kind) return false;

    const child = child_maybe orelse return true;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const thread_id_hex = std.fmt.bytesToHex(thread_id.*, .lower);
    switch (child) {
        .comment => |id| {
            const comment = (try readRecordSubset(Comment, struct { event: struct { thread_id: [event_id_size * 2]u8 } }, DB, repo_opts.hash, moment, &arena, id)) orelse return false;
            return std.mem.eql(u8, &comment.event.thread_id, &thread_id_hex);
        },
        .attach => |id| {
            const attachment = (try readRecordSubset(Attachment, struct { event: struct { target_id: [event_id_size * 2]u8 } }, DB, repo_opts.hash, moment, &arena, id)) orelse return false;
            return std.mem.eql(u8, &attachment.event.target_id, &thread_id_hex);
        },
        // only an active assignment can be removed
        .assign => |id| {
            const assignment = (try readRecordSubset(Assignment, struct { removed: bool, event: struct { thread_id: [event_id_size * 2]u8 } }, DB, repo_opts.hash, moment, &arena, id)) orelse return false;
            return !assignment.removed and std.mem.eql(u8, &assignment.event.thread_id, &thread_id_hex);
        },
    }
}

// remove an event a thread's page names: the thread itself, or a comment,
// attachment or assignment, which must belong to it
pub fn removeInThread(
    host: Host,
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    io: std.Io,
    allocator: std.mem.Allocator,
    repo: *rp.Repo(repo_kind, repo_opts),
    thread_kind: EventKind,
    thread_id: *const [event_id_size]u8,
    kind: EventKind,
    id: *const [event_id_size]u8,
    author: CommitAuthor,
) !void {
    const child_maybe: ?ThreadChild = switch (kind) {
        .comment => .{ .comment = id },
        .attach => .{ .attach = id },
        .assign => .{ .assign = id },
        else => null,
    };
    if (child_maybe) |child| {
        if (!try threadHolds(repo_kind, repo_opts, io, allocator, repo, thread_kind, thread_id, child)) return error.EventNotFound;
    }
    try remove(host, .repo, repo_kind, repo_opts, io, allocator, repo, id, kind, author);
}

pub fn readFromRepo(
    comptime T: type,
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    io: std.Io,
    allocator: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    repo: *rp.Repo(repo_kind, repo_opts),
    id: *const [event_id_size]u8,
) !?T.Record {
    var event_db_maybe: ?LocalEventDB(repo_opts.hash) = if (repo_kind == .git) try LocalEventDB(repo_opts.hash).openReadOnly(io, allocator, repo.core.repo_dir) else null;
    defer if (event_db_maybe) |*event_db| event_db.deinit(io, allocator);
    const moment = (if (event_db_maybe) |*event_db|
        currentMomentFromDb(repo_opts.hash, event_db.db)
    else if (repo_kind == .git)
        return null
    else
        currentMoment(repo_opts, repo)) catch return null;
    return T.readById(EventDB(repo_opts.hash), repo_opts.hash, moment, arena, id);
}

pub fn currentMoment(
    comptime repo_opts: rp.RepoOpts(.xit),
    repo: *rp.Repo(.xit, repo_opts),
) !rp.Repo(.xit, repo_opts).DB.HashMap(.read_only) {
    return currentMomentFromDb(repo_opts.hash, &repo.core.db);
}

pub fn currentMomentFromDb(
    comptime hash_kind: hash.HashKind,
    db: *EventDB(hash_kind),
) !EventDB(hash_kind).HashMap(.read_only) {
    const DB = EventDB(hash_kind);
    const history = try DB.ArrayList(.read_only).init(db.rootCursor().readOnly());
    const moment_cursor = try history.getCursor(-1) orelse return error.NotFound;
    const moment = try DB.HashMap(.read_only).init(moment_cursor);
    return try currentMomentFromRepoMoment(hash_kind, moment);
}

pub fn currentMomentFromRepoMoment(
    comptime hash_kind: hash.HashKind,
    moment: EventDB(hash_kind).HashMap(.read_only),
) !EventDB(hash_kind).HashMap(.read_only) {
    const DB = EventDB(hash_kind);
    const last_object_id_cursor = try moment.getCursor(hash.hashInt(hash_kind, last_object_id_key)) orelse return error.NotFound;
    var last_object_id: [hash.byteLen(hash_kind)]u8 = undefined;
    _ = try last_object_id_cursor.readBytes(&last_object_id);
    const haxy_history_cursor = try moment.getCursor(hash.hashInt(hash_kind, history_key)) orelse return error.NotFound;
    const haxy_history = try DB.ArrayList(.read_only).init(haxy_history_cursor);
    const haxy_moments_cursor = try haxy_history.getCursor(-1) orelse return error.NotFound;
    const haxy_moments = try DB.HashMap(.read_only).init(haxy_moments_cursor);
    const haxy_moment_cursor = try haxy_moments.getCursor(hash.bytesToInt(hash_kind, &last_object_id)) orelse return error.NotFound;
    return try DB.HashMap(.read_only).init(haxy_moment_cursor);
}

// build a sorted-set key from an order and event id. big-endian order makes
// byte order match numeric order; the event id breaks ties.
pub fn orderKey(order: u64, event_id: *const [event_id_size]u8) [@sizeOf(u64) + event_id_size]u8 {
    var key: [@sizeOf(u64) + event_id_size]u8 = undefined;
    std.mem.writeInt(u64, key[0..@sizeOf(u64)], order, .big);
    @memcpy(key[@sizeOf(u64)..], event_id);
    return key;
}

pub fn orderKeyDesc(order: u64, event_id: *const [event_id_size]u8) [@sizeOf(u64) + event_id_size]u8 {
    return orderKey(std.math.maxInt(u64) - order, event_id);
}

pub fn removedRecord(
    comptime T: type,
    comptime DB: type,
    comptime hash_kind: hash.HashKind,
    haxy_moment: DB.HashMap(.read_only),
    existing_maybe: ?T,
) !T {
    var record = existing_maybe orelse return error.EventNotFound;
    record.removed = true;
    const order_cursor = try haxy_moment.getCursor(hash.hashInt(hash_kind, event_order_key)) orelse return error.CursorNotFound;
    record.updated_order = try order_cursor.readUint();
    return record;
}

// add or refresh one entry in the global logical-event index
pub fn indexEvent(
    comptime DB: type,
    comptime hash_kind: hash.HashKind,
    haxy_moment: DB.HashMap(.read_write),
    event_id: *const [event_id_size]u8,
    kind: EventKind,
    existing_maybe: anytype,
    record: anytype,
) !void {
    const event_key = hash.hashInt(hash_kind, event_id);
    const kind_map_cursor = try haxy_moment.putCursor(hash.hashInt(hash_kind, event_index_key));
    const kind_map = try DB.HashMap(.read_write).init(kind_map_cursor);
    try kind_map.put(event_key, .{ .bytes = @tagName(kind) });

    const active_cursor = try haxy_moment.putCursor(hash.hashInt(hash_kind, active_event_id_set_key));
    const active = try DB.SortedSet(.read_write).init(active_cursor);
    const removed_cursor = try haxy_moment.putCursor(hash.hashInt(hash_kind, removed_event_id_set_key));
    const removed_set = try DB.SortedSet(.read_write).init(removed_cursor);

    if (existing_maybe) |existing| {
        const old_key = orderKeyDesc(existing.updated_order, event_id);
        _ = try active.remove(&old_key);
        _ = try removed_set.remove(&old_key);
    }

    const order_key = orderKeyDesc(record.updated_order, event_id);
    if (record.removed) {
        try removed_set.put(&order_key);
    } else {
        try active.put(&order_key);
    }
}

pub fn touchThread(
    comptime DB: type,
    comptime hash_kind: hash.HashKind,
    haxy_moment: DB.HashMap(.read_write),
    thread_id: *const [event_id_size]u8,
    order: u64,
    arena: *std.heap.ArenaAllocator,
) !void {
    const kind_map_cursor = try haxy_moment.getCursor(hash.hashInt(hash_kind, event_index_key)) orelse return;
    const kind_map = try DB.HashMap(.read_only).init(kind_map_cursor);
    const kind = (try readEventKind(hash_kind, kind_map, thread_id)) orelse return;
    switch (kind) {
        .discuss => try Discussion.touch(DB, hash_kind, haxy_moment, thread_id, order, arena),
        else => {},
    }
}

pub fn readEventKind(
    comptime hash_kind: hash.HashKind,
    kind_map: anytype,
    id: *const [event_id_size]u8,
) !?EventKind {
    const cursor = try kind_map.getCursor(hash.hashInt(hash_kind, id)) orelse return null;
    var buffer: [64]u8 = undefined;
    return std.meta.stringToEnum(EventKind, try cursor.readBytes(&buffer)) orelse error.InvalidEventKind;
}

// the email of the event's author, or null when the id names no authored event
// of this kind
pub fn readAuthorEmail(
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    io: std.Io,
    allocator: std.mem.Allocator,
    arena: *std.heap.ArenaAllocator,
    repo: *rp.Repo(repo_kind, repo_opts),
    kind: EventKind,
    id: *const [event_id_size]u8,
) !?[]const u8 {
    const record_map_key = switch (kind) {
        .discuss => Discussion.record_map_key,
        .issue => Issue.record_map_key,
        .comment => Comment.record_map_key,
        .attach => Attachment.record_map_key,
        .assign => Assignment.record_map_key,
        .patchrev => PatchRev.record_map_key,
        .patch => Patch.record_map_key,
        .user, .repo, .fork, .grant, .notify => return null,
    };

    const DB = EventDB(repo_opts.hash);
    var event_db_maybe: ?LocalEventDB(repo_opts.hash) = if (repo_kind == .git) try LocalEventDB(repo_opts.hash).openReadOnly(io, allocator, repo.core.repo_dir) else null;
    defer if (event_db_maybe) |*event_db| event_db.deinit(io, allocator);
    const moment = (if (event_db_maybe) |*event_db|
        currentMomentFromDb(repo_opts.hash, event_db.db)
    else if (repo_kind == .git)
        return null
    else
        currentMoment(repo_opts, repo)) catch return null;

    const records_cursor = (try moment.getCursor(hash.hashInt(repo_opts.hash, record_map_key))) orelse return null;
    const records = try DB.HashMap(.read_only).init(records_cursor);
    const record_cursor = (try records.getCursor(hash.hashInt(repo_opts.hash, id))) orelse return null;
    const record = try DB.HashMap(.read_only).init(record_cursor);
    return try readField(?[]const u8, DB, repo_opts.hash, arena, try record.getCursor(hash.hashInt(repo_opts.hash, "author_email")));
}

// the event id embedded in a set entry's order key
pub fn readOrderKeyId(comptime DB: type, kv_pair_cursor: DB.Cursor(.read_only)) ![event_id_size]u8 {
    var cursor = kv_pair_cursor;
    const kv_pair = try cursor.readKeyValuePair();
    var order_key: [@sizeOf(u64) + event_id_size]u8 = undefined;
    _ = try kv_pair.key_cursor.readBytes(&order_key);
    return order_key[@sizeOf(u64)..][0..event_id_size].*;
}

// split a pushed "<owner>:<repo>" path into its two components, or null if it
// isn't exactly two non-empty parts with no "/".
pub fn parseOwnerRepoPath(path: []const u8) ?struct { owner: []const u8, name: []const u8 } {
    if (std.mem.indexOfScalar(u8, path, '/') != null) return null;
    var it = std.mem.splitScalar(u8, path, ':');
    const owner = it.next() orelse return null;
    const name = it.next() orelse return null;
    if (it.next() != null) return null;
    if (owner.len == 0 or name.len == 0) return null;

    return .{ .owner = owner, .name = name };
}

pub const CreateRepoOptions = struct {
    read_access: Repo.Access = .private,
};

// the ids that locate a repo's on-disk directory
pub const RepoLocation = struct {
    owner_id: [event_id_size]u8,
    repo_id: [event_id_size]u8,
};

// resolve a pushed `<owner>:<repo>` to the ids that locate its on-disk directory
pub fn resolveOrCreateRepo(
    io: std.Io,
    allocator: std.mem.Allocator,
    users_path: []const u8,
    admin_repo_path: []const u8,
    owner_name: []const u8,
    repo_name: []const u8,
    create_options_maybe: ?CreateRepoOptions,
) !?RepoLocation {
    var admin_repo = rp.Repo(.xit, admin_repo_opts).open(io, allocator, .{ .path = admin_repo_path }) catch |err| switch (err) {
        error.RepoNotFound => return null,
        else => |e| return e,
    };
    defer admin_repo.deinit(io, allocator);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const admin_moment = try currentMoment(admin_repo_opts, &admin_repo);

    // an unknown owner can't own a repo, so the push is rejected
    const owner_user_id = (try User.readIdByName(AdminDB, admin_repo_opts.hash, admin_moment, owner_name)) orelse return null;
    var user_repo = (try openUserRepo(io, allocator, users_path, &owner_user_id)) orelse return null;
    defer user_repo.deinit(io, allocator);

    // an already-registered repo reuses its event id, so a re-push (or a clone)
    // lands in the same repo
    if (try userMoment(&user_repo)) |moment| {
        if (try Repo.readByName(UserDB, user_repo_opts.hash, moment, &arena, repo_name)) |found| {
            return .{ .owner_id = owner_user_id, .repo_id = found.event_id };
        }
    }

    const create_options = create_options_maybe orelse return null;

    const owner = (try User.readById(AdminDB, admin_repo_opts.hash, admin_moment, &arena, &owner_user_id)) orelse unreachable;

    var id_bytes: [event_id_size]u8 = undefined;
    io.random(&id_bytes);
    try writeRepoEvent(io, allocator, users_path, &user_repo, &owner_user_id, .{ .name = owner.event.name, .email = owner.event.email }, &id_bytes, repo_name, "", create_options.read_access);
    return .{ .owner_id = owner_user_id, .repo_id = id_bytes };
}

// the `<owner>:<repo>` path of a repo a new repo copies
pub const CopySource = struct {
    admin_moment: AdminDB.HashMap(.read_only),
    path: []const u8,
};

// the on-disk path of the repo `source` names, which `viewer_id` must be able to read
fn copySourcePath(io: std.Io, allocator: std.mem.Allocator, users_path: []const u8, source: CopySource, viewer_id: *const [event_id_size]u8) ![]u8 {
    const parsed = parseOwnerRepoPath(source.path) orelse return error.InvalidCopySource;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const found = (try readRepoByOwnerAndName(io, allocator, &arena, source.admin_moment, users_path, parsed.owner, parsed.name, viewer_id.*)) orelse return error.InvalidCopySource;
    if (found.role == null) return error.InvalidCopySource;
    return try repoPath(allocator, users_path, &try parseEventId(&found.repo.event.user_id), &found.event_id);
}

// create a bare repo with `hash_kind`, or a copy of `copy_from` with its hash
// kind, and register it in its owner's user repo
pub fn createRepo(
    io: std.Io,
    allocator: std.mem.Allocator,
    users_path: []const u8,
    owner_id: *const [event_id_size]u8,
    owner: CommitAuthor,
    name: []const u8,
    description: []const u8,
    read_access: Repo.Access,
    hash_kind: hash.HashKind,
    copy_from: ?CopySource,
) !RepoLocation {
    try Repo.validateName(name);
    var user_repo = (try openUserRepo(io, allocator, users_path, owner_id)) orelse return error.NotFound;
    defer user_repo.deinit(io, allocator);
    if (try userMoment(&user_repo)) |moment| {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        if (try Repo.readByName(UserDB, user_repo_opts.hash, moment, &arena, name) != null) return error.NameTaken;
    }
    const source_path = if (copy_from) |source| try copySourcePath(io, allocator, users_path, source, owner_id) else null;
    defer if (source_path) |path| allocator.free(path);

    var id_bytes: [event_id_size]u8 = undefined;
    io.random(&id_bytes);

    // the directory comes first so a listed repo always has one
    {
        const path = try repoPath(allocator, users_path, owner_id, &id_bytes);
        defer allocator.free(path);
        if (source_path) |source| try copy.create(io, allocator, source, path) else switch (hash_kind) {
            inline else => |kind| {
                var repo = try rp.Repo(.xit, .{ .hash = kind }).init(io, allocator, .{ .path = path, .bare = true });
                defer repo.deinit(io, allocator);
            },
        }
    }

    try writeRepoEvent(io, allocator, users_path, &user_repo, owner_id, owner, &id_bytes, name, description, read_access);
    return .{ .owner_id = owner_id.*, .repo_id = id_bytes };
}

// change the name, description, read access, and tab roles of the repo
// named `old_name` in its owner's user repo
pub fn updateRepo(
    io: std.Io,
    allocator: std.mem.Allocator,
    users_path: []const u8,
    owner_id: *const [event_id_size]u8,
    author: CommitAuthor,
    old_name: []const u8,
    name: []const u8,
    description: []const u8,
    read_access: Repo.Access,
    discuss_role: ?Repo.Role,
    issue_role: ?Repo.Role,
    patch_role: ?Repo.Role,
) !void {
    try Repo.validateName(name);
    var user_repo = (try openUserRepo(io, allocator, users_path, owner_id)) orelse return error.NotFound;
    defer user_repo.deinit(io, allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const moment = (try userMoment(&user_repo)) orelse return error.NotFound;
    const found = (try Repo.readByName(UserDB, user_repo_opts.hash, moment, &arena, old_name)) orelse return error.NotFound;
    if (try Repo.readByName(UserDB, user_repo_opts.hash, moment, &arena, name)) |taken| {
        if (!std.mem.eql(u8, &taken.event_id, &found.event_id)) return error.NameTaken;
    }

    var event = found.repo.event;
    event.name = name;
    event.description = description;
    event.read_access = read_access;
    event.discuss_role = discuss_role;
    event.issue_role = issue_role;
    event.patch_role = patch_role;
    try consume(.{ .server = .{ .users_path = users_path } }, .user, .xit, user_repo_opts, io, allocator, &user_repo, events_ref, &[_]EventWithId{.{
        .id = std.fmt.bytesToHex(found.event_id, .lower),
        .timestamp = @intCast(std.Io.Timestamp.now(io, .real).toSeconds()),
        .author = author,
        .event = .{ .repo = event },
    }});
}

// remove the repo `repo_id` from its owner's user repo, then its dir. tombstone
// first so a missing repo never remains visible
pub fn deleteRepo(
    io: std.Io,
    allocator: std.mem.Allocator,
    users_path: []const u8,
    owner_id: *const [event_id_size]u8,
    repo_id: *const [event_id_size]u8,
    author: CommitAuthor,
) !void {
    {
        var user_repo = (try openUserRepo(io, allocator, users_path, owner_id)) orelse return error.NotFound;
        defer user_repo.deinit(io, allocator);
        try remove(.{ .server = .{ .users_path = users_path } }, .user, .xit, user_repo_opts, io, allocator, &user_repo, repo_id, .repo, author);
    }
    const path = try repoPath(allocator, users_path, owner_id, repo_id);
    defer allocator.free(path);
    try std.Io.Dir.cwd().deleteTree(io, path);
}

// grant `user_id` `role` on the repo `repo_id` in its owner's user repo,
// replacing any role they held
pub fn grantRole(
    io: std.Io,
    allocator: std.mem.Allocator,
    users_path: []const u8,
    owner_id: *const [event_id_size]u8,
    repo_id: *const [event_id_size]u8,
    user_id: *const [event_id_size]u8,
    role: Repo.Role,
    author: CommitAuthor,
) !void {
    var user_repo = (try openUserRepo(io, allocator, users_path, owner_id)) orelse return error.NotFound;
    defer user_repo.deinit(io, allocator);
    try consume(.{ .server = .{ .users_path = users_path } }, .user, .xit, user_repo_opts, io, allocator, &user_repo, events_ref, &[_]EventWithId{.{
        .id = std.fmt.bytesToHex(Grant.idOf(repo_id, user_id), .lower),
        .timestamp = @intCast(std.Io.Timestamp.now(io, .real).toSeconds()),
        .author = author,
        .event = .{ .grant = .{ .target_id = std.fmt.bytesToHex(repo_id.*, .lower), .user_id = std.fmt.bytesToHex(user_id.*, .lower), .role = role } },
    }});
}

// revoke `user_id`'s grant on the repo `repo_id` in its owner's user repo
pub fn revokeRole(
    io: std.Io,
    allocator: std.mem.Allocator,
    users_path: []const u8,
    owner_id: *const [event_id_size]u8,
    repo_id: *const [event_id_size]u8,
    user_id: *const [event_id_size]u8,
    author: CommitAuthor,
) !void {
    var user_repo = (try openUserRepo(io, allocator, users_path, owner_id)) orelse return error.NotFound;
    defer user_repo.deinit(io, allocator);
    // a revoked grant stays in the kind index, which is all `remove` checks
    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const moment = (try userMoment(&user_repo)) orelse return error.EventNotFound;
        if (try Grant.readRole(UserDB, user_repo_opts.hash, moment, &arena, repo_id, user_id) == null) return error.EventNotFound;
    }
    try remove(.{ .server = .{ .users_path = users_path } }, .user, .xit, user_repo_opts, io, allocator, &user_repo, &Grant.idOf(repo_id, user_id), .grant, author);
}

// add `branch` to the protected branches of the repo `repo_id` in its owner's
// user repo, or take it out when `protect` is false. taking out a branch that
// isn't protected writes nothing.
pub fn protectBranch(
    io: std.Io,
    allocator: std.mem.Allocator,
    users_path: []const u8,
    owner_id: *const [event_id_size]u8,
    repo_id: *const [event_id_size]u8,
    branch: []const u8,
    protect: bool,
    author: CommitAuthor,
) !void {
    var user_repo = (try openUserRepo(io, allocator, users_path, owner_id)) orelse return error.NotFound;
    defer user_repo.deinit(io, allocator);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();
    const moment = (try userMoment(&user_repo)) orelse return error.NotFound;
    const repo = (try Repo.readById(UserDB, user_repo_opts.hash, moment, &arena, repo_id)) orelse return error.NotFound;
    if (repo.removed) return error.NotFound;

    var branches: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    var held = false;
    for (try repo.event.protectedBranchNames(aa)) |name| {
        if (std.mem.eql(u8, name, branch)) {
            held = true;
            if (!protect) continue;
        }
        if (branches.items.len > 0) try branches.append(aa, '\n');
        try branches.appendSlice(aa, name);
        count += 1;
    }
    if (protect) {
        if (held) return error.BranchProtected;
        if (count >= Repo.protected_branch_max_count) return error.TooManyProtectedBranches;
        if (branches.items.len > 0) try branches.append(aa, '\n');
        try branches.appendSlice(aa, branch);
    } else if (!held) return;

    var event = repo.event;
    event.protected_branches = branches.items;
    try consume(.{ .server = .{ .users_path = users_path } }, .user, .xit, user_repo_opts, io, allocator, &user_repo, events_ref, &[_]EventWithId{.{
        .id = std.fmt.bytesToHex(repo_id.*, .lower),
        .timestamp = @intCast(std.Io.Timestamp.now(io, .real).toSeconds()),
        .author = author,
        .event = .{ .repo = event },
    }});
}

// create a user and their user repo, returning the new user's id
pub fn createUser(
    io: std.Io,
    allocator: std.mem.Allocator,
    users_path: []const u8,
    admin_repo: *rp.Repo(.xit, admin_repo_opts),
    name: []const u8,
    email: []const u8,
    password: []const u8,
    password_again: []const u8,
) ![event_id_size]u8 {
    try User.validateName(name);
    if (email.len == 0) return error.EmailEmpty;
    if (password.len == 0) return error.PasswordEmpty;
    if (!std.mem.eql(u8, password, password_again)) return error.PasswordMismatch;
    // a fresh admin repo has no moment until its first event
    if (currentMoment(admin_repo_opts, admin_repo)) |moment| {
        if (try User.readIdByName(AdminDB, admin_repo_opts.hash, moment, name) != null) return error.NameTaken;
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        if (try User.readByEmail(AdminDB, admin_repo_opts.hash, moment, &arena, email) != null) return error.EmailTaken;
    } else |err| switch (err) {
        error.NotFound => {},
        else => |e| return e,
    }

    var password_hash_buf: [User.password_hash_max_len]u8 = undefined;
    const password_hash = try User.hashPassword(password, &password_hash_buf, io);

    var id_bytes: [event_id_size]u8 = undefined;
    io.random(&id_bytes);

    // the user repo comes first so a listed user can always create repos
    {
        const path = try userRepoPath(allocator, users_path, &id_bytes);
        defer allocator.free(path);
        var user_repo = try initUserRepo(io, allocator, path);
        defer user_repo.deinit(io, allocator);
    }

    try consume(.{ .server = .{ .users_path = users_path } }, .admin, .xit, admin_repo_opts, io, allocator, admin_repo, events_ref, &[_]EventWithId{.{
        .id = std.fmt.bytesToHex(id_bytes, .lower),
        .timestamp = @intCast(std.Io.Timestamp.now(io, .real).toSeconds()),
        .author = .{ .name = name, .email = email },
        .event = .{ .user = .{ .name = name, .email = email, .password_hash = password_hash } },
    }});
    popularity.addUser(io, allocator, users_path, &id_bytes);
    return id_bytes;
}

// change a user's email, and their password when the password fields are
// filled in
pub fn updateUser(
    io: std.Io,
    allocator: std.mem.Allocator,
    users_path: []const u8,
    admin_repo: *rp.Repo(.xit, admin_repo_opts),
    user_id: *const [event_id_size]u8,
    email: []const u8,
    current_password: []const u8,
    new_password: []const u8,
    new_password_again: []const u8,
) !void {
    if (email.len == 0) return error.EmailEmpty;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const moment = try currentMoment(admin_repo_opts, admin_repo);
    const user = (try User.readById(AdminDB, admin_repo_opts.hash, moment, &arena, user_id)) orelse return error.NotFound;
    if (user.removed) return error.NotFound;
    if (!std.mem.eql(u8, email, user.event.email) and try User.readByEmail(AdminDB, admin_repo_opts.hash, moment, &arena, email) != null) return error.EmailTaken;

    var event = user.event;
    event.email = email;
    var password_hash_buf: [User.password_hash_max_len]u8 = undefined;
    if (current_password.len + new_password.len + new_password_again.len > 0) {
        if (!User.verifyPassword(user.event.password_hash, current_password)) return error.WrongPassword;
        if (new_password.len == 0) return error.PasswordEmpty;
        if (!std.mem.eql(u8, new_password, new_password_again)) return error.PasswordMismatch;
        event.password_hash = try User.hashPassword(new_password, &password_hash_buf, io);
    }

    try consume(.{ .server = .{ .users_path = users_path } }, .admin, .xit, admin_repo_opts, io, allocator, admin_repo, events_ref, &[_]EventWithId{.{
        .id = std.fmt.bytesToHex(user_id.*, .lower),
        .timestamp = @intCast(std.Io.Timestamp.now(io, .real).toSeconds()),
        .author = .{ .name = event.name, .email = email },
        .event = .{ .user = event },
    }});
}

// remove a user from the admin repo and the users list, then their dir with
// every repo and fork in it. tombstone first so a missing user never remains visible
pub fn deleteUser(
    io: std.Io,
    allocator: std.mem.Allocator,
    users_path: []const u8,
    admin_repo: *rp.Repo(.xit, admin_repo_opts),
    user_id: *const [event_id_size]u8,
    author: CommitAuthor,
) !void {
    try remove(.{ .server = .{ .users_path = users_path } }, .admin, .xit, admin_repo_opts, io, allocator, admin_repo, user_id, .user, author);
    popularity.removeUser(io, allocator, users_path, user_id);
    const path = try std.Io.Dir.path.join(allocator, &.{ users_path, &std.fmt.bytesToHex(user_id.*, .lower) });
    defer allocator.free(path);
    try std.Io.Dir.cwd().deleteTree(io, path);
}

// add an authorized_keys line to the user's ssh keys
pub fn addUserKey(
    io: std.Io,
    allocator: std.mem.Allocator,
    users_path: []const u8,
    admin_repo: *rp.Repo(.xit, admin_repo_opts),
    user_id: *const [event_id_size]u8,
    key_text: []const u8,
) !void {
    const key = std.mem.trim(u8, key_text, " \t\r");
    // the keys are stored one per line
    if (std.mem.indexOfScalar(u8, key, '\n') != null) return error.InvalidKey;
    const fingerprint = User.fingerprintOfKey(key) orelse return error.InvalidKey;
    // the key types the ssh server verifies
    const key_type = std.mem.sliceTo(key, ' ');
    const supported = [_][]const u8{ "ssh-ed25519", "ssh-rsa", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "sk-ssh-ed25519@openssh.com", "sk-ecdsa-sha2-nistp256@openssh.com", "ssh-mldsa44-ed25519" };
    for (supported) |name| {
        if (std.mem.eql(u8, key_type, name)) break;
    } else return error.UnsupportedKey;
    try writeUserKeys(io, allocator, users_path, admin_repo, user_id, &fingerprint, key);
}

// remove the user's ssh key with this fingerprint. removing a key they don't
// hold writes nothing.
pub fn removeUserKey(
    io: std.Io,
    allocator: std.mem.Allocator,
    users_path: []const u8,
    admin_repo: *rp.Repo(.xit, admin_repo_opts),
    user_id: *const [event_id_size]u8,
    fingerprint: *const [User.fingerprint_len]u8,
) !void {
    try writeUserKeys(io, allocator, users_path, admin_repo, user_id, fingerprint, null);
}

// rewrite the user's ssh keys with `added` appended, or without the key with
// `fingerprint` when nothing is added
fn writeUserKeys(
    io: std.Io,
    allocator: std.mem.Allocator,
    users_path: []const u8,
    admin_repo: *rp.Repo(.xit, admin_repo_opts),
    user_id: *const [event_id_size]u8,
    fingerprint: *const [User.fingerprint_len]u8,
    added: ?[]const u8,
) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const moment = try currentMoment(admin_repo_opts, admin_repo);
    const user = (try User.readById(AdminDB, admin_repo_opts.hash, moment, &arena, user_id)) orelse return error.NotFound;
    if (user.removed) return error.NotFound;

    var keys: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    var held = false;
    var lines = std.mem.splitScalar(u8, user.event.ssh_keys, '\n');
    while (lines.next()) |line| {
        const line_fingerprint = User.fingerprintOfKey(line) orelse continue;
        if (std.mem.eql(u8, &line_fingerprint, fingerprint)) {
            held = true;
            if (added == null) continue;
        }
        if (keys.items.len > 0) try keys.append(arena.allocator(), '\n');
        try keys.appendSlice(arena.allocator(), line);
        count += 1;
    }
    if (added) |key| {
        if (held) return error.KeyAdded;
        if (count >= User.ssh_key_max_count) return error.TooManyKeys;
        if (keys.items.len > 0) try keys.append(arena.allocator(), '\n');
        try keys.appendSlice(arena.allocator(), key);
    } else if (!held) return;

    var event = user.event;
    event.ssh_keys = keys.items;
    try consume(.{ .server = .{ .users_path = users_path } }, .admin, .xit, admin_repo_opts, io, allocator, admin_repo, events_ref, &[_]EventWithId{.{
        .id = std.fmt.bytesToHex(user_id.*, .lower),
        .timestamp = @intCast(std.Io.Timestamp.now(io, .real).toSeconds()),
        .author = .{ .name = event.name, .email = event.email },
        .event = .{ .user = event },
    }});
}

// consume a new repo's event into its owner's user repo and mark it active
fn writeRepoEvent(
    io: std.Io,
    allocator: std.mem.Allocator,
    users_path: []const u8,
    user_repo: *rp.Repo(.xit, user_repo_opts),
    owner_id: *const [event_id_size]u8,
    owner: CommitAuthor,
    id_bytes: *const [event_id_size]u8,
    name: []const u8,
    description: []const u8,
    read_access: Repo.Access,
) !void {
    const timestamp: u64 = @intCast(std.Io.Timestamp.now(io, .real).toSeconds());
    try consume(.{ .server = .{ .users_path = users_path } }, .user, .xit, user_repo_opts, io, allocator, user_repo, events_ref, &[_]EventWithId{.{
        .id = std.fmt.bytesToHex(id_bytes.*, .lower),
        .timestamp = timestamp,
        .author = owner,
        .event = .{ .repo = .{
            .user_id = std.fmt.bytesToHex(owner_id.*, .lower),
            .name = name,
            .description = description,
            .read_access = read_access,
        } },
    }});
    bumpRepoActivity(io, allocator, users_path, owner_id, id_bytes, timestamp) catch |err| {
        std.log.warn("failed to record repo activity: {s}", .{@errorName(err)});
    };
}

//
// reading from xitdb
//

// read just `Fields`, a subset of `T.Record`, from the record with event id
// `id`, or null when there is none
pub fn readRecordSubset(
    comptime T: type,
    comptime Fields: type,
    comptime DB: type,
    comptime hash_kind: hash.HashKind,
    haxy_moment: DB.HashMap(.read_only),
    arena: *std.heap.ArenaAllocator,
    id: []const u8,
) !?Fields {
    comptime assertFieldSubset(Fields, T.Record);
    const records_cursor = try haxy_moment.getCursor(hash.hashInt(hash_kind, T.record_map_key)) orelse return null;
    const records = try DB.HashMap(.read_only).init(records_cursor);
    const record_cursor = try records.getCursor(hash.hashInt(hash_kind, id)) orelse return null;
    return try read(Fields, DB, hash_kind, arena, try DB.HashMap(.read_only).init(record_cursor));
}

fn assertFieldSubset(comptime Sub: type, comptime Full: type) void {
    const info = @typeInfo(Sub).@"struct";
    for (info.field_names, info.field_types) |field_name, field_type| {
        if (!@hasField(Full, field_name)) @compileError(@typeName(Full) ++ " has no field " ++ field_name);
        const FullField = @FieldType(Full, field_name);
        if (@typeInfo(field_type) == .@"struct") {
            assertFieldSubset(field_type, FullField);
        } else if (field_type != FullField) {
            @compileError(@typeName(Full) ++ "." ++ field_name ++ " is a " ++ @typeName(FullField));
        }
    }
}

pub fn read(
    comptime T: type,
    comptime DB: type,
    comptime hash_kind: hash.HashKind,
    arena: *std.heap.ArenaAllocator,
    map: DB.HashMap(.read_only),
) !T {
    var event: T = undefined;
    switch (@typeInfo(T)) {
        .@"struct" => |struct_info| {
            inline for (struct_info.field_names, struct_info.field_types) |field_name, field_type| {
                const cursor = try map.getCursor(hash.hashInt(hash_kind, field_name));
                @field(event, field_name) = try readField(field_type, DB, hash_kind, arena, cursor);
            }
        },
        else => @compileError("read expects a struct"),
    }
    return event;
}

fn readField(
    comptime Field: type,
    comptime DB: type,
    comptime hash_kind: hash.HashKind,
    arena: *std.heap.ArenaAllocator,
    cursor_maybe: ?DB.Cursor(.read_only),
) !Field {
    if (@typeInfo(Field) == .optional) {
        // a missing key or a null union payload is null
        const cursor = cursor_maybe orelse return null;
        if ((try cursor.slot()).tag == .none) return null;
        return try readField(@typeInfo(Field).optional.child, DB, hash_kind, arena, cursor);
    }
    const cursor = cursor_maybe orelse return error.NotFound;
    switch (@typeInfo(Field)) {
        .pointer => |pointer_info| {
            if (pointer_info.size != .slice or pointer_info.child != u8 or !pointer_info.attrs.@"const") {
                @compileError("unsupported read field type: " ++ @typeName(Field));
            }
            return try cursor.readBytesAlloc(arena.allocator(), null);
        },
        .array => |array_info| {
            if (array_info.child != u8) @compileError("unsupported read field type: " ++ @typeName(Field));
            var bytes: Field = undefined;
            if ((try cursor.readBytes(&bytes)).len != bytes.len) return error.InvalidByteArrayLength;
            return bytes;
        },
        .bool => {
            var buffer: [5]u8 = undefined;
            const bytes = try cursor.readBytesObject(&buffer);
            const format_tag = bytes.format_tag orelse return error.InvalidFormatTag;
            if (!std.mem.eql(u8, &format_tag, "bl")) return error.InvalidFormatTag;
            if (std.mem.eql(u8, bytes.value, "true")) return true;
            if (std.mem.eql(u8, bytes.value, "false")) return false;
            return error.InvalidBool;
        },
        .int => |int_info| return switch (int_info.signedness) {
            .unsigned => @intCast(try cursor.readUint()),
            .signed => @intCast(try cursor.readInt()),
        },
        .@"enum" => return std.meta.stringToEnum(Field, try cursor.readBytesAlloc(arena.allocator(), null)) orelse error.InvalidEnumTag,
        .@"union" => |union_info| {
            if (union_info.tag_type == null) @compileError("unsupported read field type: " ++ @typeName(Field));
            switch ((try cursor.slot()).tag) {
                .bytes, .short_bytes => {
                    const name = try cursor.readBytesAlloc(arena.allocator(), null);
                    inline for (union_info.field_names, union_info.field_types) |variant_name, variant_type| {
                        if (variant_type == void and std.mem.eql(u8, name, variant_name)) {
                            return @unionInit(Field, variant_name, {});
                        }
                    }
                    return error.InvalidUnion;
                },
                .hash_map => {
                    const variants = try DB.HashMap(.read_only).init(cursor);
                    var iter = try variants.iterator();
                    const entry = (try iter.next()) orelse return error.InvalidUnion;
                    const pair = try entry.readKeyValuePair();
                    if (try iter.next() != null) return error.InvalidUnion;
                    inline for (union_info.field_names, union_info.field_types) |variant_name, variant_type| {
                        if (variant_type != void and pair.hash == hash.hashInt(hash_kind, variant_name)) {
                            return @unionInit(Field, variant_name, try readField(variant_type, DB, hash_kind, arena, pair.value_cursor));
                        }
                    }
                    return error.InvalidUnion;
                },
                else => return error.InvalidUnion,
            }
        },
        .@"struct" => return try read(Field, DB, hash_kind, arena, try DB.HashMap(.read_only).init(cursor)),
        else => @compileError("unsupported read field type: " ++ @typeName(Field)),
    }
}

// whether two events carry the same data
fn fieldsEqual(comptime T: type, a: T, b: T) bool {
    switch (@typeInfo(T)) {
        .@"struct" => |struct_info| {
            inline for (struct_info.field_names, struct_info.field_types) |field_name, field_type| {
                if (!fieldEqual(field_type, @field(a, field_name), @field(b, field_name))) return false;
            }
        },
        else => @compileError("fieldsEqual expects a struct"),
    }

    return true;
}

pub fn fieldEqual(comptime Field: type, a: Field, b: Field) bool {
    switch (@typeInfo(Field)) {
        .pointer => |pointer_info| {
            if (pointer_info.size == .slice and pointer_info.child == u8) {
                return std.mem.eql(u8, a, b);
            } else {
                @compileError("unsupported field type: " ++ @typeName(Field));
            }
        },
        .array => |array_info| {
            if (array_info.child == u8) {
                return std.mem.eql(u8, &a, &b);
            } else {
                @compileError("unsupported field type: " ++ @typeName(Field));
            }
        },
        .void => return true,
        .bool, .int, .@"enum" => return a == b,
        .@"union" => {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            return switch (a) {
                inline else => |value, tag| fieldEqual(@TypeOf(value), value, @field(b, @tagName(tag))),
            };
        },
        .@"struct" => return fieldsEqual(Field, a, b),
        .optional => |optional_info| {
            if (a) |a_value| {
                if (b) |b_value| return fieldEqual(optional_info.child, a_value, b_value);
                return false;
            }
            return b == null;
        },
        else => @compileError("unsupported field type: " ++ @typeName(Field)),
    }
}

//
// writing to xitdb
//

pub fn upsert(
    comptime T: type,
    comptime DB: type,
    comptime hash_kind: hash.HashKind,
    map: DB.HashMap(.read_write),
    event: T,
) !void {
    switch (@typeInfo(T)) {
        .@"struct" => |struct_info| {
            inline for (struct_info.field_names, struct_info.field_types) |field_name, field_type| {
                try upsertField(DB, hash_kind, map, field_name, field_type, @field(event, field_name));
            }
        },
        else => @compileError("upsert expects a struct"),
    }
}

fn upsertField(
    comptime DB: type,
    comptime hash_kind: hash.HashKind,
    map: DB.HashMap(.read_write),
    comptime field_name: []const u8,
    comptime Field: type,
    value: Field,
) !void {
    const key = hash.hashInt(hash_kind, field_name);

    switch (@typeInfo(Field)) {
        .pointer => |pointer_info| {
            if (pointer_info.size == .slice and pointer_info.child == u8) {
                try upsertBytes(DB, hash_kind, map, key, value);
            } else {
                @compileError("unsupported upsert field type: " ++ @typeName(Field));
            }
        },
        .array => |array_info| {
            if (array_info.child == u8) {
                try upsertBytes(DB, hash_kind, map, key, &value);
            } else {
                @compileError("unsupported upsert field type: " ++ @typeName(Field));
            }
        },
        .int => |int_info| switch (int_info.signedness) {
            .unsigned => {
                if (try map.getCursor(key)) |value_cursor| {
                    if (try value_cursor.readUint() == value) {
                        return;
                    }
                }

                try map.put(key, .{ .uint = value });
            },
            .signed => {
                if (try map.getCursor(key)) |value_cursor| {
                    if (try value_cursor.readInt() == value) {
                        return;
                    }
                }

                try map.put(key, .{ .int = value });
            },
        },
        .bool => {
            const bytes = if (value) "true" else "false";
            if (try map.getCursor(key)) |value_cursor| {
                var buffer: [5]u8 = undefined;
                const existing = try value_cursor.readBytesObject(&buffer);
                if (existing.format_tag) |format_tag| {
                    if (std.mem.eql(u8, &format_tag, "bl") and std.mem.eql(u8, existing.value, bytes)) {
                        return;
                    }
                }
            }

            try map.put(key, .{ .bytes_object = .{ .value = bytes, .format_tag = "bl".* } });
        },
        .@"enum" => try upsertBytes(DB, hash_kind, map, key, @tagName(value)),
        .@"union" => switch (value) {
            inline else => |payload, tag| {
                if (@TypeOf(payload) == void) {
                    try upsertBytes(DB, hash_kind, map, key, @tagName(tag));
                } else {
                    const tag_key = hash.hashInt(hash_kind, @tagName(tag));
                    if (try map.getCursor(key)) |cursor| {
                        switch ((try cursor.slot()).tag) {
                            .hash_map => {
                                const variants = try DB.HashMap(.read_only).init(cursor);
                                if (try variants.getCursor(tag_key) == null) try map.put(key, .{ .slot = null });
                            },
                            else => try map.put(key, .{ .slot = null }),
                        }
                    }
                    const variants = try DB.HashMap(.read_write).init(try map.putCursor(key));
                    if (@typeInfo(@TypeOf(payload)) == .optional) {
                        // keep the variant even when its payload is null
                        if (payload == null) return try variants.put(tag_key, .{ .slot = null });
                    }
                    if (try variants.getCursor(tag_key)) |cursor| {
                        if ((try cursor.slot()).tag == .none) _ = try variants.remove(tag_key);
                    }
                    try upsertField(DB, hash_kind, variants, @tagName(tag), @TypeOf(payload), payload);
                }
            },
        },
        .optional => |optional_info| {
            // a missing key is null
            if (value) |child| {
                try upsertField(DB, hash_kind, map, field_name, optional_info.child, child);
            } else {
                _ = try map.remove(key);
            }
        },
        .@"struct" => try upsert(
            Field,
            DB,
            hash_kind,
            try DB.HashMap(.read_write).init(try map.putCursor(key)),
            value,
        ),
        else => @compileError("unsupported upsert field type: " ++ @typeName(Field)),
    }
}

fn upsertBytes(
    comptime DB: type,
    comptime hash_kind: hash.HashKind,
    map: DB.HashMap(.read_write),
    key: hash.HashInt(hash_kind),
    value: []const u8,
) !void {
    var existing_cursor_maybe = try map.getCursor(key);
    if (existing_cursor_maybe) |*existing_cursor| {
        if (try bytesEqual(DB, existing_cursor, value)) {
            return;
        }
    }

    try map.put(key, .{ .bytes = value });
}

fn bytesEqual(
    comptime DB: type,
    cursor: *DB.Cursor(.read_only),
    value: []const u8,
) !bool {
    switch ((try cursor.slot()).tag) {
        .bytes, .short_bytes => {},
        else => return false,
    }
    var read_buffer: [1024]u8 = undefined;
    var reader = try cursor.reader(&read_buffer);
    if (reader.size != value.len) {
        return false;
    }

    var chunk_buffer: [1024]u8 = undefined;
    var offset: usize = 0;
    while (offset < value.len) {
        const chunk_len = @min(chunk_buffer.len, value.len - offset);
        try reader.interface.readSliceAll(chunk_buffer[0..chunk_len]);
        if (!std.mem.eql(u8, chunk_buffer[0..chunk_len], value[offset .. offset + chunk_len])) {
            return false;
        }
        offset += chunk_len;
    }

    return true;
}

//
// CommitIterator
//
// differs from xit's ObjectIterator in a few ways:
//
// 1. iterates parents first, rather than children first
// 2. `next` only returns the object id, not the full Object
// 3. stores its temporary state in a file on disk to avoid OOMs
//

pub fn CommitIterator(comptime repo_kind: rp.RepoKind, comptime repo_opts: rp.RepoOpts(repo_kind)) type {
    return struct {
        const DB = EventDB(repo_opts.hash);
        // the scratch db (see consumeInTransaction)
        const TempDB = xit.xitdb.Database(.buffered_file, hash.HashInt(repo_opts.hash));
        const db_name = "haxy-repo-events.db";

        // map of each object id to its children
        parent_to_children: TempDB.HashMap(.read_write),
        // tracking pending parents is necessary because a child can only
        // be returned after all of its unconsumed parents have been returned
        child_to_pending_parents: TempDB.HashMap(.read_write),
        // queue of object ids that are ready to be returned from `next`
        ready_queue: TempDB.ArrayList(.read_write),
        ready_queue_index: u64,
        // the object id at the tip of this branch
        newest_object_id: ?[hash.byteLen(repo_opts.hash)]u8,
        // the object id furthest back in the history that hasn't been consumed
        oldest_object_id: ?[hash.byteLen(repo_opts.hash)]u8,

        pub fn init(
            state: rp.Repo(repo_kind, repo_opts).State(.read_only),
            io: std.Io,
            allocator: std.mem.Allocator,
            // the root of the scratch db
            scratch_cursor: TempDB.Cursor(.read_write),
            consumed_object_ids: DB.HashMap(.read_only),
            ref: rf.Ref,
        ) !CommitIterator(repo_kind, repo_opts) {
            const map = try TempDB.HashMap(.read_write).init(scratch_cursor);

            const parent_to_children_cursor = try map.putCursor(hash.hashInt(repo_opts.hash, "parent->children"));
            const parent_to_children = try TempDB.HashMap(.read_write).init(parent_to_children_cursor);

            const child_to_pending_parents_cursor = try map.putCursor(hash.hashInt(repo_opts.hash, "child->pending-parents"));
            const child_to_pending_parents = try TempDB.HashMap(.read_write).init(child_to_pending_parents_cursor);

            const ready_queue_cursor = try map.putCursor(hash.hashInt(repo_opts.hash, "ready-queue"));
            const ready_queue = try TempDB.ArrayList(.read_write).init(ready_queue_cursor);

            var self = CommitIterator(repo_kind, repo_opts){
                .parent_to_children = parent_to_children,
                .child_to_pending_parents = child_to_pending_parents,
                .ready_queue = ready_queue,
                .ready_queue_index = 0,
                .newest_object_id = null,
                .oldest_object_id = null,
            };
            try self.collect(state, io, allocator, map, consumed_object_ids, ref);

            return self;
        }

        pub fn next(self: *CommitIterator(repo_kind, repo_opts)) !?[hash.byteLen(repo_opts.hash)]u8 {
            if (self.ready_queue_index >= try self.ready_queue.count()) return null;

            const oid = try readOidFromList(self.ready_queue.readOnly(), self.ready_queue_index);
            self.ready_queue_index += 1;

            try self.enqueueChildren(&oid);
            return oid;
        }

        fn collect(
            self: *CommitIterator(repo_kind, repo_opts),
            state: rp.Repo(repo_kind, repo_opts).State(.read_only),
            io: std.Io,
            allocator: std.mem.Allocator,
            map: TempDB.HashMap(.read_write),
            consumed_object_ids: DB.HashMap(.read_only),
            ref: rf.Ref,
        ) !void {
            const walk_queue_cursor = try map.putCursor(hash.hashInt(repo_opts.hash, "walk-queue"));
            const walk_queue = try TempDB.ArrayList(.read_write).init(walk_queue_cursor);
            var walk_queue_index: u64 = 0;

            const seen_object_ids_cursor = try map.putCursor(hash.hashInt(repo_opts.hash, "seen-object-ids"));
            const seen_object_ids = try TempDB.HashSet(.read_write).init(seen_object_ids_cursor);

            const head_oid_hex = (try rf.readRecur(repo_kind, repo_opts, state, io, .{ .ref = ref })) orelse return error.OidNotFound;
            var head_oid: [hash.byteLen(repo_opts.hash)]u8 = undefined;
            _ = try std.fmt.hexToBytes(&head_oid, &head_oid_hex);
            try walk_queue.append(.{ .bytes = &head_oid });

            while (walk_queue_index < try walk_queue.count()) {
                const oid = try readOidFromList(walk_queue.readOnly(), walk_queue_index);
                const oid_int = hash.bytesToInt(repo_opts.hash, &oid);

                walk_queue_index += 1;

                // if we've seen this object id, skip it
                if (null != try seen_object_ids.getCursor(oid_int)) {
                    continue;
                }

                try seen_object_ids.put(oid_int, .{ .bytes = &oid });

                var commit_object = try obj.Object(repo_kind, repo_opts).init(state, io, allocator, &std.fmt.bytesToHex(oid, .lower));
                defer commit_object.deinit();

                // if this object id has already been consumed, skip it
                if (null != try consumed_object_ids.getCursor(oid_int)) {
                    continue;
                }

                if (self.newest_object_id == null) self.newest_object_id = oid;
                self.oldest_object_id = oid;

                const parent_oids = commit_object.content.commit.metadata.parent_oids orelse return error.ParentOidsNotFound;
                var pending_parent_count: u64 = 0;
                for (parent_oids) |*parent_oid| {
                    var parent_oid_bytes: [hash.byteLen(repo_opts.hash)]u8 = undefined;
                    _ = try std.fmt.hexToBytes(&parent_oid_bytes, parent_oid);
                    const parent_oid_int = hash.bytesToInt(repo_opts.hash, &parent_oid_bytes);

                    // if this object id has already been consumed, skip it
                    if (null != try consumed_object_ids.getCursor(parent_oid_int)) {
                        continue;
                    }

                    // if this object id hasn't already been seen, add it to the walk queue
                    if (null == try seen_object_ids.getCursor(parent_oid_int)) {
                        try walk_queue.append(.{ .bytes = &parent_oid_bytes });
                    }

                    const children_cursor = try self.parent_to_children.putCursor(parent_oid_int);
                    const children = try TempDB.HashSet(.read_write).init(children_cursor);
                    try children.put(oid_int, .{ .bytes = &oid });
                    pending_parent_count += 1;
                }

                if (pending_parent_count == 0) {
                    try self.ready_queue.append(.{ .bytes = &oid });
                } else {
                    try self.child_to_pending_parents.put(oid_int, .{ .uint = pending_parent_count });
                }
            }
        }

        fn enqueueChildren(self: *CommitIterator(repo_kind, repo_opts), oid: *const [hash.byteLen(repo_opts.hash)]u8) !void {
            const oid_int = hash.bytesToInt(repo_opts.hash, oid);
            const children_cursor = try self.parent_to_children.getCursor(oid_int) orelse return;
            const children = try TempDB.HashSet(.read_only).init(children_cursor);
            var children_iter = try children.iterator();

            while (try children_iter.next()) |*child_cursor| {
                const kv_pair = try child_cursor.readKeyValuePair();
                const child_oid_int = kv_pair.hash;
                const pending_parent_cursor = try self.child_to_pending_parents.getCursor(child_oid_int) orelse return error.CursorNotFound;
                const pending_parent_count = try pending_parent_cursor.readUint();

                if (pending_parent_count <= 1) {
                    _ = try self.child_to_pending_parents.remove(child_oid_int);
                    const child_oid = hash.intToBytes(hash.HashInt(repo_opts.hash), child_oid_int);
                    try self.ready_queue.append(.{ .bytes = &child_oid });
                } else {
                    try self.child_to_pending_parents.put(child_oid_int, .{ .uint = pending_parent_count - 1 });
                }
            }
        }

        fn readOidFromList(list: TempDB.ArrayList(.read_only), index: u64) ![hash.byteLen(repo_opts.hash)]u8 {
            const oid_cursor = try list.getCursor(index) orelse return error.CursorNotFound;
            var oid: [hash.byteLen(repo_opts.hash)]u8 = undefined;
            _ = try oid_cursor.readBytes(&oid);
            return oid;
        }
    };
}
