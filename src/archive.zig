const std = @import("std");
const xit = @import("xit");
const rp = xit.repo;
const hash = xit.hash;
const tr = xit.tree;
const obj = xit.object;

// the largest tree served as an archive, which bounds the time spent compressing
pub const max_tree_bytes = 256 * 1024 * 1024;

// whether the commit, or the commit a tag names, is small enough to archive.
// one without stats isn't archived.
pub fn available(
    comptime repo_opts: rp.RepoOpts(.xit),
    repo: *rp.Repo(.xit, repo_opts),
    io: std.Io,
    allocator: std.mem.Allocator,
    oid: *const [hash.hexLen(repo_opts.hash)]u8,
) !bool {
    const stats = (try repo.commitStats(io, allocator, .{ .oid = oid })) orelse return false;
    return stats.tree_bytes <= max_tree_bytes;
}

// write the tree as a gzipped tar that unpacks into the directory `root`
pub fn writeTarGz(
    comptime repo_opts: rp.RepoOpts(.xit),
    state: rp.Repo(.xit, repo_opts).State(.read_only),
    io: std.Io,
    allocator: std.mem.Allocator,
    writer: *std.Io.Writer,
    tree_oid: *const [hash.hexLen(repo_opts.hash)]u8,
    root: []const u8,
    mtime: u64,
) !void {
    const window = try allocator.alloc(u8, std.compress.flate.max_window_len);
    defer allocator.free(window);
    var gzip = try std.compress.flate.Compress.init(writer, window, .gzip, .default);
    var tar: std.tar.Writer = .{ .underlying_writer = &gzip.writer };
    try tar.writeDir(root, .{ .mtime = mtime });
    tar.prefix = root;
    try writeTree(repo_opts, state, io, allocator, &tar, "", tree_oid, mtime, 0);
    try tar.finishPedantically();
    try gzip.finish();
}

// add the files and symlinks under `oid` (a tree), leaving out submodules
fn writeTree(
    comptime repo_opts: rp.RepoOpts(.xit),
    state: rp.Repo(.xit, repo_opts).State(.read_only),
    io: std.Io,
    allocator: std.mem.Allocator,
    tar: *std.tar.Writer,
    prefix: []const u8,
    oid: *const [hash.hexLen(repo_opts.hash)]u8,
    mtime: u64,
    depth: usize,
) !void {
    if (depth > tr.max_tree_depth) return error.TreeTooDeep;
    var object = try obj.Object(.xit, repo_opts).init(state, io, allocator, oid);
    defer object.deinit();
    const tree = switch (object.content) {
        .tree => |tree| tree,
        else => return error.ObjectInvalid,
    };
    for (tree.entries.keys(), tree.entries.values()) |name, *tree_entry| {
        const path = if (prefix.len == 0) try allocator.dupe(u8, name) else try std.fmt.allocPrint(allocator, "{s}/{s}", .{ prefix, name });
        defer allocator.free(path);
        const entry_oid = std.fmt.bytesToHex(tree_entry.oid, .lower);
        switch (tree_entry.mode.content.object_type) {
            .tree => try writeTree(repo_opts, state, io, allocator, tar, path, &entry_oid, mtime, depth + 1),
            .regular_file => {
                var reader = try obj.ObjectReader(.xit, repo_opts).init(state, io, allocator, &entry_oid);
                defer reader.deinit();
                const executable = tree_entry.mode.content.unix_permission & 0o100 != 0;
                try tar.writeFileStream(path, reader.header().size, &reader.interface, .{ .mode = if (executable) 0o755 else 0o644, .mtime = mtime });
            },
            .symbolic_link => {
                var reader = try obj.ObjectReader(.xit, repo_opts).init(state, io, allocator, &entry_oid);
                defer reader.deinit();
                // a symlink's blob is its target
                var target_buffer: [4096]u8 = undefined;
                const size = reader.header().size;
                if (size > target_buffer.len) return error.NameTooLong;
                const target = target_buffer[0..@intCast(size)];
                try reader.interface.readSliceAll(target);
                try tar.writeLink(path, target, .{ .mtime = mtime });
            },
            .gitlink => {},
        }
    }
}
