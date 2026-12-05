const std = @import("std");
const xit = @import("xit");
const rp = xit.repo;
const hash = xit.hash;
const rf = xit.ref;
const tr = xit.tree;
const obj = xit.object;
const evt = @import("./event.zig");
const progress = @import("./progress.zig");

const Sha1 = std.crypto.hash.Sha1;

// every torrent's piece length, fixed so versions of a repo share aligned files
pub const piece_len = 4 * 1024 * 1024;

// a file larger than this is one the hf client downloads in parallel pieces,
// and a repo holding one at its default branch tip has a torrent
pub const large_file_size = 64 * 1024 * 1024;

// the repo moment key holding one entry per branch tip, keyed by the tip's
// commit oid. an entry's value is the tip's version: a map from a blob oid to
// that aligned file's piece hashes, its last piece zero-padded to piece_len.
// an entry's key slot holds the piece hashes of the tip's small-file run, the
// last piece short. the key slot is written only for a tip with a torrent, so
// an unwritten one means the tip has none, and its value is unwritten too.
pub const index_key = "haxy/torrent";

fn File(comptime hash_kind: hash.HashKind) type {
    return struct {
        path: []const u8,
        oid: [hash.byteLen(hash_kind)]u8,
        size: u64,
    };
}

// the piece hashes of files laid one after another
const Pieces = struct {
    sha1: Sha1 = .init(.{}),
    // bytes hashed into the current piece
    filled: u64 = 0,
    hashes: std.ArrayList(u8) = .empty,
};

fn pieceCount(size: u64) u64 {
    return (size + piece_len - 1) / piece_len;
}

// whether HEAD's tip has a torrent
pub fn available(
    comptime repo_opts: rp.RepoOpts(.xit),
    repo: *rp.Repo(.xit, repo_opts),
    io: std.Io,
) !bool {
    // an empty repo has no moment, and so no torrent
    var moment = repo.core.latestMoment() catch return false;
    const state = rp.Repo(.xit, repo_opts).State(.read_only){ .core = &repo.core, .extra = .{ .moment = &moment } };
    return try headVersion(repo_opts, state, io) != null;
}

// HEAD's tip with its small-file run's hashes and its version, or null when
// the tip has no torrent
fn headVersion(
    comptime repo_opts: rp.RepoOpts(.xit),
    state: rp.Repo(.xit, repo_opts).State(.read_only),
    io: std.Io,
) !?struct {
    tip: [hash.hexLen(repo_opts.hash)]u8,
    run: rp.Repo(.xit, repo_opts).DB.Cursor(.read_only),
    version: rp.Repo(.xit, repo_opts).DB.HashMap(.read_only),
} {
    const DB = rp.Repo(.xit, repo_opts).DB;
    const tip = try headTip(repo_opts, state, io) orelse return null;
    const tip_key = try hash.hexToInt(repo_opts.hash, &tip);
    const index = try DB.HashMap(.read_only).init(try state.extra.moment.getCursor(hash.hashInt(repo_opts.hash, index_key)) orelse return null);
    const pair = (try index.getKeyValuePair(tip_key)) orelse return null;
    // an unwritten key slot is empty
    if ((try pair.key_cursor.slot()).empty()) return null;
    return .{ .tip = tip, .run = pair.key_cursor, .version = try DB.HashMap(.read_only).init(pair.value_cursor) };
}

// reconcile the versions with the branch tips inside the caller's
// transaction. reports whether anything was written, so a caller that owns an
// otherwise empty transaction can cancel it
pub fn refreshInTransaction(
    comptime repo_opts: rp.RepoOpts(.xit),
    state: rp.Repo(.xit, repo_opts).State(.read_write),
    moment: *rp.Repo(.xit, repo_opts).DB.HashMap(.read_write),
    io: std.Io,
    allocator: std.mem.Allocator,
    progress_ctx_maybe: ?repo_opts.ProgressCtx,
) !bool {
    const DB = rp.Repo(.xit, repo_opts).DB;
    const HashInt = hash.HashInt(repo_opts.hash);
    const Oid = [hash.hexLen(repo_opts.hash)]u8;
    const index_hash = hash.hashInt(repo_opts.hash, index_key);
    const read_state = state.readOnly();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    // every branch tip but the events branch's, each commit once
    var tips: std.AutoArrayHashMapUnmanaged(HashInt, Oid) = .empty;
    {
        var branches = try rf.RefIterator(.xit, repo_opts).init(read_state, io, allocator, .head, .beginning);
        defer branches.deinit();
        while (try branches.next()) |ref| {
            if (std.mem.eql(u8, ref.name, evt.events_ref.name)) continue;
            const oid = (try rf.readRecur(.xit, repo_opts, read_state, io, .{ .ref = .{ .kind = .head, .name = ref.name } })) orelse continue;
            try tips.put(aa, try hash.hexToInt(repo_opts.hash, &oid), oid);
        }
    }

    // the versions held now, which the new ones share blob hashes from.
    // `tips` is left with the tips that have no entry.
    var sources: std.ArrayList(DB.HashMap(.read_only)) = .empty;
    var gone: std.ArrayList(HashInt) = .empty;
    if (try moment.getCursor(index_hash)) |index_cursor| {
        var iter = try (try DB.HashMap(.read_only).init(index_cursor)).iterator();
        while (try iter.next()) |cursor| {
            const pair = try cursor.readKeyValuePair();
            try sources.append(aa, try DB.HashMap(.read_only).init(pair.value_cursor));
            if (!tips.swapRemove(pair.hash)) try gone.append(aa, pair.hash);
        }
    }
    if (tips.count() == 0 and gone.items.len == 0) return false;

    const index = try DB.HashMap(.read_write).init(try moment.putCursor(index_hash));
    const zeros: [64 * 1024]u8 = @splat(0);
    for (tips.keys(), tips.values()) |tip_key, *tip| {
        const entry = try index.putCursor(tip_key);

        // a tree no bigger than a large file holds none, so it isn't walked
        if (try xit.patch.readCommitStats(repo_opts, read_state.extra.moment, tip)) |stats| {
            if (stats.tree_bytes <= large_file_size) continue;
        }

        var files_arena = std.heap.ArenaAllocator.init(allocator);
        defer files_arena.deinit();
        const fa = files_arena.allocator();
        const files = try collectFiles(repo_opts, read_state, io, allocator, fa, tip, progress_ctx_maybe);
        const has_torrent = for (files) |file| {
            if (file.size > large_file_size) break true;
        } else false;
        // the bare entry keeps the tip from being walked again
        if (!has_torrent) continue;
        const version = try DB.HashMap(.read_write).init(entry);

        // each aligned blob once: shared from a version that has it, or
        // marked for hashing
        var to_hash: std.AutoArrayHashMapUnmanaged(HashInt, File(repo_opts.hash)) = .empty;
        var piece_total: u64 = 0;
        var run_size: u64 = 0;
        for (files) |file| {
            if (file.size < piece_len) {
                run_size += file.size;
                continue;
            }
            const key = hash.bytesToInt(repo_opts.hash, &file.oid);
            if ((try version.getSlot(key)) != null or to_hash.contains(key)) continue;
            const shared = for (sources.items) |source| {
                if (try source.getSlot(key)) |slot| break slot;
            } else null;
            if (shared) |slot| {
                try version.put(key, .{ .slot = slot });
            } else {
                try to_hash.put(fa, key, file);
                piece_total += pieceCount(file.size);
            }
        }
        piece_total += pieceCount(run_size);

        if (piece_total > 0) {
            progress.report(repo_opts, io, progress_ctx_maybe, .{ .text = "Hashing torrent pieces" });
            progress.report(repo_opts, io, progress_ctx_maybe, .{ .start = .{ .kind = .writing_patch, .estimated_total_items = piece_total } });
        }
        for (to_hash.keys(), to_hash.values()) |key, file| {
            var blob: Pieces = .{};
            try hashBlob(repo_opts, read_state, io, allocator, fa, &blob, &file.oid, file.size, progress_ctx_maybe);
            // the last piece is padded with zeros, as the pad file after it is
            if (blob.filled > 0) {
                var left = piece_len - blob.filled;
                while (left > 0) {
                    const len: usize = @intCast(@min(zeros.len, left));
                    blob.sha1.update(zeros[0..len]);
                    left -= len;
                }
                try blob.hashes.appendSlice(fa, &blob.sha1.finalResult());
                progress.report(repo_opts, io, progress_ctx_maybe, .{ .complete_one = .writing_patch });
            }
            try version.put(key, .{ .bytes = blob.hashes.items });
        }

        var run: Pieces = .{};
        for (files) |file| {
            if (file.size >= piece_len) continue;
            try hashBlob(repo_opts, read_state, io, allocator, fa, &run, &file.oid, file.size, progress_ctx_maybe);
        }
        if (run.filled > 0) {
            try run.hashes.appendSlice(fa, &run.sha1.finalResult());
            progress.report(repo_opts, io, progress_ctx_maybe, .{ .complete_one = .writing_patch });
        }
        if (piece_total > 0) progress.report(repo_opts, io, progress_ctx_maybe, .{ .end = .writing_patch });
        // writing the key slot is what gives the tip a torrent
        try index.putKey(tip_key, .{ .bytes = run.hashes.items });

        // later tips share from this one too
        try sources.append(aa, version.readOnly());
    }

    // gone last, so a moved branch's old version was there to share from
    for (gone.items) |key| _ = try index.remove(key);
    return true;
}

// write the bencoded torrent of HEAD's tip, or return false when it has none.
// `repo_url` is the collection, and the web seed serves its files at the tip.
pub fn writeMetainfo(
    comptime repo_opts: rp.RepoOpts(.xit),
    state: rp.Repo(.xit, repo_opts).State(.read_only),
    io: std.Io,
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    name: []const u8,
    repo_url: []const u8,
) !bool {
    const head = try headVersion(repo_opts, state, io) orelse return false;
    const tip = head.tip;
    const map = head.version;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const aa = arena.allocator();

    const files = try collectFiles(repo_opts, state, io, allocator, aa, &tip, null);
    var pieces: std.ArrayList(u8) = .empty;
    for (files) |file| {
        if (file.size < piece_len) continue;
        const cursor = (try map.getCursor(hash.bytesToInt(repo_opts.hash, &file.oid))) orelse return error.InvalidTorrentIndex;
        const value = try cursor.readBytesAlloc(aa, null);
        if (value.len != pieceCount(file.size) * Sha1.digest_length) return error.InvalidTorrentIndex;
        try pieces.appendSlice(aa, value);
    }
    try pieces.appendSlice(aa, try head.run.readBytesAlloc(aa, null));

    try writer.writeAll("d");
    try writer.writeAll("11:collectionsl");
    try writeString(writer, repo_url);
    try writer.writeAll("e");

    try writer.writeAll("4:infod");
    try writer.writeAll("5:filesl");
    for (files) |file| {
        if (file.size < piece_len) continue;
        try writeFile(writer, file.path, file.size);
        if (file.size % piece_len != 0) {
            const pad = piece_len - file.size % piece_len;
            try writer.print("d4:attr1:p6:lengthi{d}e4:pathl4:.pad{d}:{d}ee", .{ pad, std.fmt.count("{d}", .{pad}), pad });
        }
    }
    for (files) |file| {
        if (file.size >= piece_len) continue;
        try writeFile(writer, file.path, file.size);
    }
    try writer.writeAll("e");
    try writer.writeAll("4:name");
    try writeString(writer, name);
    try writer.print("12:piece lengthi{d}e", .{piece_len});
    try writer.writeAll("6:pieces");
    try writeString(writer, pieces.items);
    try writer.writeAll("e");

    try writer.writeAll("8:url-list");
    try writeString(writer, try aa.print("{s}/torrent/{s}/", .{ repo_url, tip }));
    try writer.writeAll("e");
    return true;
}

fn writeString(writer: *std.Io.Writer, bytes: []const u8) !void {
    try writer.print("{d}:", .{bytes.len});
    try writer.writeAll(bytes);
}

fn writeFile(writer: *std.Io.Writer, path: []const u8, size: u64) !void {
    try writer.print("d6:lengthi{d}e4:pathl", .{size});
    var components = std.mem.splitScalar(u8, path, '/');
    while (components.next()) |component| try writeString(writer, component);
    try writer.writeAll("ee");
}

// the tip of the branch HEAD names, or null when it names none that exists.
// the events branch never has a torrent, so it counts as none.
fn headTip(
    comptime repo_opts: rp.RepoOpts(.xit),
    state: rp.Repo(.xit, repo_opts).State(.read_only),
    io: std.Io,
) !?[hash.hexLen(repo_opts.hash)]u8 {
    var head_buffer: [rf.MAX_REF_CONTENT_SIZE]u8 = undefined;
    const head = (rf.readHead(.xit, repo_opts, state, io, &head_buffer) catch null) orelse return null;
    return switch (head) {
        .ref => |ref| if (std.mem.eql(u8, ref.name, evt.events_ref.name))
            null
        else
            try rf.readRecur(.xit, repo_opts, state, io, .{ .ref = .{ .kind = .head, .name = ref.name } }),
        .oid => null,
    };
}

// the files of a commit's tree in walk order, leaving out submodules and symlinks
fn collectFiles(
    comptime repo_opts: rp.RepoOpts(.xit),
    state: rp.Repo(.xit, repo_opts).State(.read_only),
    io: std.Io,
    allocator: std.mem.Allocator,
    aa: std.mem.Allocator,
    commit_oid: *const [hash.hexLen(repo_opts.hash)]u8,
    progress_ctx_maybe: ?repo_opts.ProgressCtx,
) ![]const File(repo_opts.hash) {
    const tree_oid = blk: {
        var commit = try obj.Object(.xit, repo_opts).initCommit(state, io, allocator, commit_oid);
        defer commit.deinit();
        break :blk commit.content.commit.tree;
    };
    var files: std.ArrayList(File(repo_opts.hash)) = .empty;
    try collectTree(repo_opts, state, io, allocator, aa, &files, "", &tree_oid, 0, progress_ctx_maybe);
    return files.items;
}

fn collectTree(
    comptime repo_opts: rp.RepoOpts(.xit),
    state: rp.Repo(.xit, repo_opts).State(.read_only),
    io: std.Io,
    allocator: std.mem.Allocator,
    aa: std.mem.Allocator,
    files: *std.ArrayList(File(repo_opts.hash)),
    prefix: []const u8,
    oid: *const [hash.hexLen(repo_opts.hash)]u8,
    depth: usize,
    progress_ctx_maybe: ?repo_opts.ProgressCtx,
) !void {
    if (depth > tr.max_tree_depth) return error.TreeTooDeep;
    var object = try obj.Object(.xit, repo_opts).init(state, io, allocator, oid);
    defer object.deinit();
    const tree = switch (object.content) {
        .tree => |tree| tree,
        else => return error.ObjectInvalid,
    };
    for (tree.entries.keys(), tree.entries.values()) |name, *tree_entry| {
        if (progress.cancelled(repo_opts, progress_ctx_maybe)) return error.ClientGone;
        const path = if (prefix.len == 0) try aa.dupe(u8, name) else try aa.print("{s}/{s}", .{ prefix, name });
        const entry_oid = std.fmt.bytesToHex(tree_entry.oid, .lower);
        switch (tree_entry.mode.content.object_type) {
            .tree => try collectTree(repo_opts, state, io, allocator, aa, files, path, &entry_oid, depth + 1, progress_ctx_maybe),
            .regular_file => {
                var reader = try obj.ObjectReader(.xit, repo_opts).init(state, io, allocator, &entry_oid);
                defer reader.deinit();
                try files.append(aa, .{ .path = path, .oid = tree_entry.oid, .size = reader.header().size });
            },
            .symbolic_link, .gitlink => {},
        }
    }
}

// feed a blob into `pieces`, keeping each piece's hash as it fills
fn hashBlob(
    comptime repo_opts: rp.RepoOpts(.xit),
    state: rp.Repo(.xit, repo_opts).State(.read_only),
    io: std.Io,
    allocator: std.mem.Allocator,
    aa: std.mem.Allocator,
    pieces: *Pieces,
    oid: *const [hash.byteLen(repo_opts.hash)]u8,
    size: u64,
    progress_ctx_maybe: ?repo_opts.ProgressCtx,
) !void {
    var reader = try obj.ObjectReader(.xit, repo_opts).init(state, io, allocator, &std.fmt.bytesToHex(oid.*, .lower));
    defer reader.deinit();
    var buffer: [64 * 1024]u8 = undefined;
    var left = size;
    while (left > 0) {
        const len: usize = @intCast(@min(buffer.len, left, piece_len - pieces.filled));
        try reader.interface.readSliceAll(buffer[0..len]);
        pieces.sha1.update(buffer[0..len]);
        pieces.filled += len;
        left -= len;
        if (pieces.filled == piece_len) {
            try pieces.hashes.appendSlice(aa, &pieces.sha1.finalResult());
            pieces.sha1 = .init(.{});
            pieces.filled = 0;
            progress.report(repo_opts, io, progress_ctx_maybe, .{ .complete_one = .writing_patch });
            if (progress.cancelled(repo_opts, progress_ctx_maybe)) return error.ClientGone;
        }
    }
}
