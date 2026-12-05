const std = @import("std");
const xit = @import("xit");
const rp = xit.repo;
const hash = xit.hash;
const mrg = xit.merge;
const obj = xit.object;
const rf = xit.ref;
const evt = @import("event.zig");
const pch = @import("patch.zig");
const find = @import("find.zig");
const srch_cmmt = @import("search_commit.zig");
const torrent = @import("torrent.zig");
const fork = @import("fork.zig");
const serve_common = @import("serve_common.zig");
const ssh = @import("serve_ssh_protocol.zig");
const progress = @import("./progress.zig");
const notify = @import("notify.zig");

// prepare all reachable commits, including history received before patch
// generation was enabled. this shares the receive-pack transaction.
pub fn writeReceivedPatches(
    comptime repo_opts: rp.RepoOpts(.xit),
    state: rp.Repo(.xit, repo_opts).State(.read_write),
    io: std.Io,
    allocator: std.mem.Allocator,
    response: *xit.net_server_receive_pack.Response,
    writer: *std.Io.Writer,
) !void {
    var config = try xit.config.Config(.xit, repo_opts).init(state.readOnly(), io, allocator);
    defer config.deinit();
    try config.add(state, io, .{ .name = "merge.algorithm", .value = "patch" });

    // every ref is a tip
    var tips: std.ArrayList([hash.hexLen(repo_opts.hash)]u8) = .empty;
    defer tips.deinit(allocator);
    var refs = try rf.AllRefIterator(.xit, repo_opts).init(state.readOnly(), allocator);
    defer refs.deinit();
    while (try refs.next()) |ref| {
        if (try rf.readRecur(.xit, repo_opts, state.readOnly(), io, .{ .ref = ref })) |oid| try tips.append(allocator, oid);
    }
    var sideband = progress.Sideband{ .response = response, .writer = writer };
    try xit.patch.writePatches(repo_opts, state, io, allocator, tips.items, &sideband);
}

// the action a received push records
pub const undo_action = "haxy/push";

// deleting this ref, as a push's only update, clears the undo history. it
// never exists, so a push has to name it in full.
pub const clear_undo_ref = "refs/haxy/undo";

// the fixture records a stand-in push with this too, so both write one shape
pub fn writeUndo(
    comptime repo_opts: rp.RepoOpts(.xit),
    state: rp.Repo(.xit, repo_opts).State(.read_write),
    io: std.Io,
    allocator: std.mem.Allocator,
    author: evt.CommitAuthor,
    updates: []const xit.net_server_receive_pack.AppliedRefUpdate,
    // the moment before the push, or null when there was none
    before: ?rp.Repo(.xit, repo_opts).DB.HashMap(.read_only),
) !void {
    // what the payload may take up: the record holds a timestamp and the
    // action kind in the same fixed buffer
    const payload_max_len = repo_opts.max_read_size - @sizeOf(i64) - undo_action.len - 1;
    const hex_len = comptime hash.hexLen(repo_opts.hash);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const author_json: std.json.ObjectMap = try .init(aa, &.{ "username", "email" }, &.{ .{ .string = author.name }, .{ .string = author.email } });
    var payload: std.json.ObjectMap = try .init(aa, &.{"author"}, &.{.{ .object = author_json }});

    // where each ref landed, so the undo tab can say what the push did to it.
    // an oid of all zeros means the ref has no side there, which is how a
    // create and a remove are told apart
    var refs: std.json.Array = .init(aa);
    for (updates) |update| {
        var entry: std.json.ObjectMap = try .init(aa, &.{ "name", "old", "new" }, &.{
            .{ .string = update.ref_name },
            .{ .string = if (zeroOid(update.old_oid)) "" else update.old_oid },
            .{ .string = if (zeroOid(update.new_oid)) "" else update.new_oid },
        });

        // a force pushed branch records the range its link shows: the commits
        // the server did not have, or the ones it dropped when it brought none
        if (before) |before_moment| if (std.mem.startsWith(u8, update.ref_name, "refs/heads/") and !zeroOid(update.old_oid) and !zeroOid(update.new_oid)) {
            const old_oid = update.old_oid[0..hex_len];
            const new_oid = update.new_oid[0..hex_len];
            const fast_forward = if (mrg.getDescendent(.xit, repo_opts, state.readOnly(), io, allocator, old_oid, new_oid)) |descendent|
                std.mem.eql(u8, &descendent, new_oid)
            else |err| switch (err) {
                error.DescendentNotFound => false,
                else => |e| return e,
            };
            if (!fast_forward) {
                var moment = before_moment;
                const before_state = rp.Repo(.xit, repo_opts).State(.read_only){ .core = state.core, .extra = .{ .moment = &moment } };
                const known = try firstKnownCommit(repo_opts, state.readOnly(), before_state, io, allocator, new_oid);
                const dropped = if (known) |oid| std.mem.eql(u8, &oid, new_oid) else false;
                const base = if (!dropped) known else mrg.commonAncestor(.xit, repo_opts, state.readOnly(), io, allocator, old_oid, new_oid) catch |err| switch (err) {
                    error.NoCommonAncestor, error.MultipleMergeBases => null,
                    else => |e| return e,
                };
                try entry.put(aa, "forced", .{ .bool = true });
                try entry.put(aa, "dropped", .{ .bool = dropped });
                try entry.put(aa, "base", .{ .string = if (base) |oid| try aa.dupe(u8, &oid) else "" });
            }
        };
        try refs.append(.{ .object = entry });
        try payload.put(aa, "refs", .{ .array = refs });

        // the record is written into one fixed buffer, so a ref that no
        // longer fits is left out rather than failing the push
        if (try payloadLen(payload) > payload_max_len) {
            _ = refs.pop();
            break;
        }
    }

    // the array is stored by value, so the one the payload holds still counts
    // the entry that was popped until it is replaced here
    try payload.put(aa, "refs", .{ .array = refs });

    try xit.undo.write(repo_opts, state, std.Io.Timestamp.now(io, .real).toSeconds(), .{ .custom = .{ .action_kind = undo_action, .payload = payload } });
}

// the first commit on `new_oid`'s first-parent chain that the server held
// before the push, or null when the push brought every one of them
fn firstKnownCommit(
    comptime repo_opts: rp.RepoOpts(.xit),
    state: rp.Repo(.xit, repo_opts).State(.read_only),
    before: rp.Repo(.xit, repo_opts).State(.read_only),
    io: std.Io,
    allocator: std.mem.Allocator,
    new_oid: *const [hash.hexLen(repo_opts.hash)]u8,
) !?[hash.hexLen(repo_opts.hash)]u8 {
    var oid = new_oid.*;
    while (true) {
        known: {
            var reader = obj.ObjectReader(.xit, repo_opts).init(before, io, allocator, &oid) catch |err| switch (err) {
                error.ObjectNotFound => break :known,
                else => |e| return e,
            };
            reader.deinit();
            return oid;
        }
        var commit = try obj.Object(.xit, repo_opts).initCommit(state, io, allocator, &oid);
        defer commit.deinit();
        const parent_oids = commit.content.commit.metadata.parent_oids orelse return null;
        if (parent_oids.len == 0) return null;
        oid = parent_oids[0];
    }
}

// the oid a ref update sends when it has no side: all zeros
// point HEAD at a pushed branch while the branch it names doesn't exist, so a
// repo whose first push is only `main` shows it rather than an empty `master`
fn adoptPushedBranch(
    comptime repo_opts: rp.RepoOpts(.xit),
    state: rp.Repo(.xit, repo_opts).State(.read_write),
    io: std.Io,
    updates: []const xit.net_server_receive_pack.AppliedRefUpdate,
) !void {
    var head_buffer: [rf.MAX_REF_CONTENT_SIZE]u8 = undefined;
    const head_ref = switch ((try rf.readHead(.xit, repo_opts, state.readOnly(), io, &head_buffer)) orelse return) {
        .ref => |ref| ref,
        .oid => return,
    };
    if (null != try rf.readRecur(.xit, repo_opts, state.readOnly(), io, .{ .ref = head_ref })) return;
    for (updates) |update| {
        if (zeroOid(update.new_oid)) continue;
        const ref = rf.Ref.initFromPath(update.ref_name, null) orelse continue;
        // the events branch holds haxy's metadata, not the project
        if (ref.kind != .head or std.mem.eql(u8, ref.name, evt.events_ref.name)) continue;
        return rf.replaceHead(.xit, repo_opts, state, io, .{ .ref = ref });
    }
}

fn zeroOid(oid: []const u8) bool {
    for (oid) |char| if (char != '0') return false;
    return true;
}

// how long the record's payload would be, to keep it within the buffer
fn payloadLen(payload: std.json.ObjectMap) !u64 {
    var discarding = std.Io.Writer.Discarding.init(&.{});
    try std.json.Stringify.value(std.json.Value{ .object = payload }, .{}, &discarding.writer);
    return discarding.fullCount();
}

// serve a receive-pack and consume any events it pushed to the events branch,
// all in one transaction: the push and the views derived from it commit
// atomically, and a failed consume cancels the push
pub fn receivePackAndConsume(
    comptime repo_opts: rp.RepoOpts(.xit),
    io: std.Io,
    allocator: std.mem.Allocator,
    repo: *rp.Repo(.xit, repo_opts),
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    options: xit.net_server_receive_pack.Options,
    author: evt.CommitAuthor,
    pusher_id: *const [evt.event_id_size]u8,
    server: evt.Host.Server,
    max_repo_size: ?u64,
    error_writer: *std.Io.Writer,
    sess: ?*ssh.SessionCtx,
) !void {
    const DB = rp.Repo(.xit, repo_opts).DB;
    const State = rp.Repo(.xit, repo_opts).State;

    var response = xit.net_server_receive_pack.Response.init(allocator);
    defer response.deinit();

    var updates = xit.net_server_receive_pack.AppliedRefUpdates.init(allocator);
    defer updates.deinit();

    var sideband = progress.Sideband{
        .response = &response,
        .writer = writer,
        .sess = sess,
    };
    // the moment index the pushed events were consumed into
    var moment_index: ?u64 = null;
    const Ctx = struct {
        updates: *xit.net_server_receive_pack.AppliedRefUpdates,
        core: *rp.Repo(.xit, repo_opts).Core,
        io: std.Io,
        allocator: std.mem.Allocator,
        reader: *std.Io.Reader,
        writer: *std.Io.Writer,
        options: xit.net_server_receive_pack.Options,
        author: evt.CommitAuthor,
        response: *xit.net_server_receive_pack.Response,
        server: evt.Host.Server,
        error_writer: *std.Io.Writer,
        sideband: *progress.Sideband,
        moment_index: *?u64,
        before: ?DB.HashMap(.read_only),

        pub fn run(ctx: @This(), cursor: *DB.Cursor(.read_write)) !void {
            var moment = try DB.HashMap(.read_write).init(cursor.*);
            const state = State(.read_write){ .core = ctx.core, .extra = .{ .moment = &moment } };

            // a push that fails gives back what it appended to the segments.
            // an error from here means the transaction can't commit, and the
            // push still holds its lock, so nothing names those records.
            const segments = try xit.chunk.listSegments(ctx.io, ctx.allocator, ctx.core.repo_dir);
            defer ctx.allocator.free(segments);
            errdefer xit.chunk.truncateSegments(&ctx.core.segment_files, ctx.io, ctx.allocator, ctx.core.repo_dir, segments) catch {};

            var receive_options = ctx.options;
            receive_options.applied_ref_updates = ctx.updates;
            receive_options.deferred_response = ctx.response;
            // the refs were advertised before the lock
            receive_options.is_stateless = true;
            try xit.net_server_receive_pack.run(.xit, repo_opts, state, ctx.io, ctx.allocator, ctx.reader, ctx.writer, receive_options, ctx.sideband);
            // receive-pack refuses the clear ref alongside any other update.
            // clearing writes nothing here, and runs once this transaction
            // lets go of the lock.
            const applied = ctx.updates.items.items;
            // a push that changed no ref, because each was refused or none was
            // sent, leaves nothing behind: no transaction, no undo entry, and
            // none of what its pack stored
            if (applied.len == 0) return error.CancelTransaction;
            if (applied.len == 1 and std.mem.eql(u8, applied[0].ref_name, clear_undo_ref)) return error.ClearUndoHistory;
            try adoptPushedBranch(repo_opts, state, ctx.io, applied);
            try writeReceivedPatches(repo_opts, state, ctx.io, ctx.allocator, ctx.response, ctx.writer);
            if (ctx.sideband.gone) return error.ClientGone;

            // a repo without an events branch has no events to consume. a
            // no-op consume must not cancel here, since the push shares the
            // transaction and must commit regardless.
            if (null != try rf.readRecur(.xit, repo_opts, state.readOnly(), ctx.io, .{ .ref = evt.events_ref })) {
                ctx.moment_index.* = evt.consumeInTransaction(.repo, .xit, repo_opts, state, &moment, ctx.io, ctx.allocator, evt.events_ref) catch |err| switch (err) {
                    error.CancelTransaction => null,
                    else => |e| return e,
                };
                try pch.detectMerged(repo_opts, state, &moment, ctx.io, ctx.allocator, ctx.server.users_path, ctx.updates.items.items, ctx.error_writer);

                // the revisions the pushed branches cause belong to the push
                _ = try pch.refreshBranchesInTransaction(.{ .server = ctx.server }, repo_opts, state, &moment, ctx.io, ctx.allocator, ctx.updates.items.items, null, ctx.sideband);
                _ = try pch.updateStaleMergeChecks(repo_opts, state, ctx.io, ctx.allocator, ctx.server.users_path, ctx.sideband);
            }

            if (ctx.sideband.gone) return error.ClientGone;

            // the indexes the pushed refs invalidate belong to the push too
            _ = try find.refreshInTransaction(repo_opts, state, &moment, ctx.io, ctx.allocator, ctx.sideband);
            var moves: std.ArrayList(srch_cmmt.Move) = .empty;
            defer moves.deinit(ctx.allocator);
            for (ctx.updates.items.items) |update| try moves.append(ctx.allocator, .{ .old_oid = update.old_oid, .new_oid = update.new_oid });
            _ = try srch_cmmt.refreshInTransaction(repo_opts, state, &moment, ctx.io, ctx.allocator, moves.items, ctx.sideband);
            _ = try torrent.refreshInTransaction(repo_opts, state, &moment, ctx.io, ctx.allocator, ctx.sideband);

            try writeUndo(repo_opts, state, ctx.io, ctx.allocator, ctx.author, ctx.updates.items.items, ctx.before);
            // the indexes count against the limit too
            try ctx.sideband.checkSize(ctx.io);
        }
    };

    // the advertisement goes out ahead of the lock, unless the caller sent its own
    if (!options.is_stateless) try advertiseAndAwait(repo_opts, io, allocator, repo, reader, writer, options, sess);

    const result = blk: {
        try lockForPush(io, repo.core.db_file, sess);
        defer repo.core.db_file.unlock(io);
        if (max_repo_size) |max| sideband.size_limit = try .init(io, allocator, repo.core.db_file, repo.core.repo_dir, &repo.core.segment_files, max);
        // the limit was measured under this lock, so it ends with it. the gc of
        // an undo push then runs without one, as it only shrinks the repo.
        defer {
            sideband.size_limit = null;
            repo.core.segment_files.append_limit = null;
        }

        // read under the lock, so no other push lands in between
        const before = repo.core.latestMoment() catch |err| switch (err) {
            error.DatabaseIsEmpty => null,
            else => |e| return e,
        };
        const history = try DB.ArrayList(.read_write).init(repo.core.db.rootCursor());
        break :blk history.appendContext(
            .{ .slot = try history.getSlot(-1) },
            Ctx{
                .updates = &updates,
                .core = &repo.core,
                .io = io,
                .allocator = allocator,
                .reader = reader,
                .writer = writer,
                .options = options,
                .author = author,
                .response = &response,
                .server = server,
                .error_writer = error_writer,
                .sideband = &sideband,
                .moment_index = &moment_index,
                .before = before,
            },
        );
    };
    result catch |err| switch (err) {
        // a refused push has already written the report saying why
        error.CancelTransaction => return response.finish(writer, null),
        error.ClearUndoHistory => {
            clearUndoHistory(repo_opts, io, allocator, repo, &sideband) catch |clear_err| {
                response.finish(writer, @errorName(clear_err)) catch {};
                return clear_err;
            };
            return response.finish(writer, null);
        },
        else => {
            response.finish(writer, @errorName(err)) catch {};
            return err;
        },
    };
    if (moment_index) |index| notify.deliverTransaction(io, allocator, server, repo_opts, repo, index, pusher_id, &sideband);
    evt.bumpRepoActivityAt(io, allocator, server, repo.core.work_path);
    try response.finish(writer, null);
}

// a client runs its pre-push hook before it sends its first command. the refs
// are advertised and that command awaited here, so no lock is held meanwhile.
fn advertiseAndAwait(
    comptime repo_opts: rp.RepoOpts(.xit),
    io: std.Io,
    allocator: std.mem.Allocator,
    repo: *rp.Repo(.xit, repo_opts),
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    options: xit.net_server_receive_pack.Options,
    sess: ?*ssh.SessionCtx,
) !void {
    // a change in progress is waited out first, so the refs are current and
    // the notice is the last thing the client sees before it blocks
    try lockForPush(io, repo.core.db_file, sess);
    repo.core.db_file.unlock(io);

    var moment = try repo.core.latestMoment();
    const state = rp.Repo(.xit, repo_opts).State(.read_only){ .core = &repo.core, .extra = .{ .moment = &moment } };
    try xit.net_server_receive_pack.advertise(.xit, repo_opts, state, io, allocator, writer, options);
    try writer.flush();
    _ = reader.peek(1) catch |err| switch (err) {
        // a client that hung up has nothing to push
        error.EndOfStream => {},
        else => |e| return e,
    };
}

// git shows nothing until the push gets the lock, so a wait behind another
// writer is announced
fn lockForPush(io: std.Io, file: std.Io.File, sess: ?*ssh.SessionCtx) !void {
    if (try file.tryLock(io, .exclusive)) return;
    if (sess) |s| s.writeStderr("haxy ssh: waiting for another change to this repo to finish\n") catch {};
    try file.lock(io, .exclusive);
}

// discard every earlier transaction by compacting the database. the patch
// revisions events point at are unreachable from the refs, so they are named
// as extra roots to survive the collection.
pub fn clearUndoHistory(comptime repo_opts: rp.RepoOpts(.xit), io: std.Io, allocator: std.mem.Allocator, repo: *rp.Repo(.xit, repo_opts), sideband: *progress.Sideband) !void {
    // a repo that has consumed no events has no revisions to protect
    const roots = if (evt.currentMoment(repo_opts, repo)) |moment|
        try evt.PatchRev.gcRoots(rp.Repo(.xit, repo_opts).DB, repo_opts.hash, allocator, moment)
    else |_|
        &.{};
    defer allocator.free(roots);
    const result = try repo.garbageCollect(io, allocator, .{ .extra_roots = roots }, sideband);
    // another open repo may still read the old segments
    if (result.size_waiting > 0) {
        var buffer: [128]u8 = undefined;
        sideband.send(try std.fmt.bufPrint(&buffer, "{Bi:.1} of old segments wait for a later gc, since the repo is open elsewhere\n", .{result.size_waiting})) catch {};
    }
}

pub fn receiveFork(
    comptime repo_opts: rp.RepoOpts(.xit),
    io: std.Io,
    allocator: std.mem.Allocator,
    fork_repo: *rp.Repo(.xit, repo_opts),
    target_repo: *rp.Repo(.xit, repo_opts),
    server: evt.Host.Server,
    id: *const [evt.event_id_size * 2]u8,
    author: evt.CommitAuthor,
    timestamp: u64,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    max_repo_size: ?u64,
    error_writer: *std.Io.Writer,
    sess: ?*ssh.SessionCtx,
) !void {
    const patch_id = try evt.parseEventId(id);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // ahead of the state below, so the push acts on what is current once the
    // client is ready
    try advertiseAndAwait(repo_opts, io, allocator, fork_repo, reader, writer, .{}, sess);

    // load the fork and target patch state
    const fork_moment = evt.currentMoment(repo_opts, fork_repo) catch return error.PatchDataUnavailable;
    const fork_patch = (try evt.Patch.readById(evt.EventDB(repo_opts.hash), repo_opts.hash, fork_moment, &arena, &patch_id)) orelse return error.PatchDataUnavailable;
    const target_moment = evt.currentMoment(repo_opts, target_repo) catch |err| switch (err) {
        error.NotFound => null,
        else => |other| return other,
    };
    const target_patch = if (target_moment) |moment|
        try evt.Patch.readById(evt.EventDB(repo_opts.hash), repo_opts.hash, moment, &arena, &patch_id)
    else
        null;
    if (fork_patch.removed and target_patch == null) return error.PatchDataUnavailable;
    if (target_patch) |patch| {
        if (!std.mem.eql(u8, patch.author_email orelse "", author.email)) return error.PatchDataUnavailable;
        if (patch.event.status.kind() == .merged) return error.PatchAlreadyMerged;
    }
    const published = target_patch != null;
    const active_patch = target_patch orelse fork_patch;
    const title = active_patch.event.title;

    // resolve the target and the newest fork revision
    const target_branch = active_patch.event.target_branch;
    const target_oid = (try target_repo.readRef(io, .{ .kind = .head, .name = target_branch })) orelse return error.TargetNotFound;
    const newest = try evt.PatchRev.readNewest(evt.EventDB(repo_opts.hash), repo_opts.hash, fork_moment, &arena);
    var revision_id_maybe: ?[evt.event_id_size]u8 = null;
    var response = xit.net_server_receive_pack.Response.init(allocator);
    defer response.deinit();
    var sideband = progress.Sideband{
        .response = &response,
        .writer = writer,
        .sess = sess,
    };

    // execute a transaction that receives the push and materializes its revision
    const result = blk: {
        const DB = rp.Repo(.xit, repo_opts).DB;
        const State = rp.Repo(.xit, repo_opts).State;
        const Ctx = struct {
            core: *rp.Repo(.xit, repo_opts).Core,
            target_core: *rp.Repo(.xit, repo_opts).Core,
            io: std.Io,
            allocator: std.mem.Allocator,
            reader: *std.Io.Reader,
            writer: *std.Io.Writer,
            response: *xit.net_server_receive_pack.Response,
            patch_id: [evt.event_id_size * 2]u8,
            patch: evt.Patch.Record,
            published: bool,
            target_oid: [hash.hexLen(repo_opts.hash)]u8,
            title: []const u8,
            author: evt.CommitAuthor,
            timestamp: u64,
            newest: ?evt.PatchRev.WithId,
            revision_id_maybe: *?[evt.event_id_size]u8,
            sideband: *progress.Sideband,

            pub fn run(ctx: @This(), cursor: *DB.Cursor(.read_write)) !void {
                var moment = try DB.HashMap(.read_write).init(cursor.*);
                const state = State(.read_write){ .core = ctx.core, .extra = .{ .moment = &moment } };

                // a push that fails gives back what it appended to the
                // segments, as a push to a repo does
                const segments = try xit.chunk.listSegments(ctx.io, ctx.allocator, ctx.core.repo_dir);
                defer ctx.allocator.free(segments);
                errdefer xit.chunk.truncateSegments(&ctx.core.segment_files, ctx.io, ctx.allocator, ctx.core.repo_dir, segments) catch {};

                // receive the branch update
                try xit.net_server_receive_pack.run(.xit, repo_opts, state, ctx.io, ctx.allocator, ctx.reader, ctx.writer, .{ .is_stateless = true, .allowed_ref = "refs/heads/" ++ fork.ref.name, .deferred_response = ctx.response }, ctx.sideband);
                try writeReceivedPatches(repo_opts, state, ctx.io, ctx.allocator, ctx.response, ctx.writer);
                if (ctx.sideband.gone) return error.ClientGone;

                // copy the target history needed to preserve the merge base,
                // skipping what the fork already holds
                const source_oid = (try rf.readRecur(.xit, repo_opts, state.readOnly(), ctx.io, .{ .ref = fork.ref })) orelse return error.CancelTransaction;
                var target_repo_moment = try ctx.target_core.latestMoment();
                const target_state = State(.read_only){ .core = ctx.target_core, .extra = .{ .moment = &target_repo_moment } };
                var objects = try obj.ObjectIterator(.xit, repo_opts).init(target_state, ctx.io, ctx.allocator, .{ .kind = .all });
                defer objects.deinit();
                try pch.includeMissing(repo_opts, &objects, state.readOnly(), target_state, ctx.io, ctx.allocator, &ctx.target_oid);
                try obj.copyFromObjectIterator(.xit, repo_opts, state, .xit, repo_opts, &objects, ctx.io, ctx.sideband);

                const base_oid = try mrg.commonAncestor(.xit, repo_opts, state.readOnly(), ctx.io, ctx.allocator, &ctx.target_oid, &source_oid);
                const existing_revision = if (ctx.newest) |latest|
                    if (std.mem.eql(u8, latest.record.event.base_oid, &base_oid) and
                        std.mem.eql(u8, latest.record.event.source_oid, &source_oid)) latest else null
                else
                    null;

                // reuse an identical revision or record a new one
                var revision_arena = std.heap.ArenaAllocator.init(ctx.allocator);
                defer revision_arena.deinit();
                var events: [2]evt.EventWithId = undefined;
                var event_count: usize = 0;
                if (existing_revision) |latest| {
                    if (ctx.published) ctx.revision_id_maybe.* = latest.id;
                } else {
                    const prepared = try evt.PatchRev.prepare(.xit, repo_opts, state, ctx.io, &revision_arena, &base_oid, &source_oid, ctx.title, ctx.author, ctx.timestamp);
                    events[event_count] = prepared.event;
                    event_count += 1;
                    ctx.revision_id_maybe.* = try evt.parseEventId(&prepared.event.id);

                    if (!ctx.published) {
                        var patch = ctx.patch.event;
                        patch.revision = prepared.revision;
                        events[event_count] = .{
                            .id = ctx.patch_id,
                            .timestamp = ctx.timestamp,
                            .author = ctx.author,
                            .event = .{ .patch = patch },
                        };
                        event_count += 1;
                    }
                }

                // published patches keep only revisions in the fork
                if (ctx.published and !ctx.patch.removed) {
                    events[event_count] = .{
                        .id = ctx.patch_id,
                        .timestamp = ctx.timestamp,
                        .author = ctx.author,
                        .event = .{ .patch = null },
                    };
                    event_count += 1;
                }

                // commit and index any new events
                if (event_count > 0) {
                    try evt.commitEvents(.xit, repo_opts, state, ctx.io, ctx.allocator, evt.events_ref, events[0..event_count], null);
                    _ = try evt.consumeInTransaction(.fork, .xit, repo_opts, state, &moment, ctx.io, ctx.allocator, evt.events_ref);
                }
                // the patch branch's file index lands with the push
                _ = try find.refreshInTransaction(repo_opts, state, &moment, ctx.io, ctx.allocator, ctx.sideband);

                // a fork push tracks no ref updates, so it records no ranges
                try writeUndo(repo_opts, state, ctx.io, ctx.allocator, ctx.author, &.{}, null);
                // the copied target history and the index count against the limit too
                try ctx.sideband.checkSize(ctx.io);
            }
        };

        try lockForPush(io, fork_repo.core.db_file, sess);
        defer fork_repo.core.db_file.unlock(io);
        if (max_repo_size) |max| sideband.size_limit = try .init(io, allocator, fork_repo.core.db_file, fork_repo.core.repo_dir, &fork_repo.core.segment_files, max);
        // the limit was measured under this lock, so it ends with it
        defer {
            sideband.size_limit = null;
            fork_repo.core.segment_files.append_limit = null;
        }

        const history = try DB.ArrayList(.read_write).init(fork_repo.core.db.rootCursor());
        break :blk history.appendContext(.{ .slot = try history.getSlot(-1) }, Ctx{
            .core = &fork_repo.core,
            .target_core = &target_repo.core,
            .io = io,
            .allocator = allocator,
            .reader = reader,
            .writer = writer,
            .response = &response,
            .patch_id = id.*,
            .patch = fork_patch,
            .published = published,
            .target_oid = target_oid,
            .title = title,
            .author = author,
            .timestamp = timestamp,
            .newest = newest,
            .revision_id_maybe = &revision_id_maybe,
            .sideband = &sideband,
        });
    };
    result catch |err| switch (err) {
        // a refused push has already written the report saying why
        error.CancelTransaction => return response.finish(writer, null),
        else => {
            response.finish(writer, @errorName(err)) catch {};
            return err;
        },
    };

    if (!published) return response.finish(writer, null);

    sideband.run(io, .{ .text = "Updating patches" }) catch {};
    sideband.run(io, .{ .start = .{ .kind = .writing_patch, .estimated_total_items = 1 } }) catch {};

    // best-effort update the published patch so it has the new revision
    var refreshed = false;
    update: {
        const revision_id = revision_id_maybe orelse break :update;
        var update_arena = std.heap.ArenaAllocator.init(allocator);
        defer update_arena.deinit();
        const target_update_moment = evt.currentMoment(repo_opts, target_repo) catch break :update;
        const published_patch = (evt.Patch.readById(evt.EventDB(repo_opts.hash), repo_opts.hash, target_update_moment, &update_arena, &patch_id) catch break :update) orelse break :update;
        if (published_patch.removed) break :update;
        const fork_update_moment = evt.currentMoment(repo_opts, fork_repo) catch break :update;
        const revision = (evt.PatchRev.readById(evt.EventDB(repo_opts.hash), repo_opts.hash, fork_update_moment, &update_arena, &revision_id) catch break :update) orelse break :update;
        if (revision.removed) break :update;
        const selected = evt.Patch.Revision.fromRecord(revision_id, revision);
        if (published_patch.event.revision) |current| {
            if (evt.fieldEqual(evt.Patch.Revision, current, selected)) break :update;
        }
        var patch = published_patch.event;
        patch.revision = selected;
        evt.consume(.{ .server = server }, .repo, .xit, repo_opts, io, allocator, target_repo, evt.events_ref, &.{.{
            .id = id.*,
            .timestamp = timestamp,
            .author = author,
            .event = .{ .patch = patch },
        }}) catch |update_err| {
            serve_common.logError(io, error_writer, "failed to update published patch {s}: {s}\n", .{ id, @errorName(update_err) });
            break :update;
        };
        // consume also refreshed mergeability
        refreshed = true;
    }

    if (!refreshed) pch.refreshMergeability(repo_opts, io, allocator, target_repo, server.users_path, patch_id);
    sideband.run(io, .{ .complete_one = .writing_patch }) catch {};
    sideband.run(io, .{ .end = .writing_patch }) catch {};

    // the client may read either repo as soon as it gets the final response.
    try response.finish(writer, null);
}
