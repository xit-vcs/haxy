const std = @import("std");
const evt = @import("../../event.zig");
const ui = @import("../../ui.zig");
const xit = @import("xit");
const rp = xit.repo;
const tr = xit.tree;
const obj = xit.object;
const df = xit.diff;
const xitui = xit.xitui;
const wgt = xitui.widget;
const layout = xitui.layout;
const Key = xitui.input.Key;
const Grid = xitui.grid.Grid;
const Focus = xitui.focus.Focus;
const inp = @import("../input.zig");
const fnd = @import("../../find.zig");
const torrent = @import("../../torrent.zig");
const archive = @import("../../archive.zig");
const md = @import("../../markdown.zig");
const Markdown = @import("Markdown.zig");

// the most lines of a file's content one window shows before a "next" link.
const file_page = 5000;

// the most cells one window's content may take, as its line count times its
// longest line, since the content grid is that wide for every line.
const max_window_cells = 1_000_000;

// a longer markdown file shows as numbered source rather than rendered.
const max_markdown_lines = 2000;

// budget for the total bytes of file content preloaded (windowed) per page,
// so selecting a preloaded file shows its contents without a reload.
const max_preloaded_bytes = 256 * 1024;

// minimum preload budget charged per preloaded file, so directories full of
// small binary files (which emit 0 lines) still stop preloading promptly.
const min_preload_file_cost = 4096;

// how many rows a listing holds, for a directory and for search results alike.
const max_list_entries = 1000;

// the columns of a line history label.
const label_width = 24;

// the most of a commit message read for its line history label.
const label_read_size = 256;

// one entry in the directory currently being viewed.
pub const Entry = struct {
    name: []const u8,
    is_dir: bool,
    // a file's content window split into lines (each without its trailing
    // newline); empty for directories and for binary or empty files.
    lines: []const []const u8 = &.{},
    // true when xit's line iterator flagged the file as binary, so the detail
    // pane shows a placeholder rather than its bytes.
    is_binary: bool = false,
    // the line index this window starts at (0 = the first window). non-zero only
    // for the route's selected file, paginated by the url's `line`.
    window_start: usize = 0,
    // whether more lines exist after this window.
    has_more: bool = false,
    // whether this file's content was read; unloaded files load via their
    // "a:" link.
    loaded: bool = false,
    // whether the file is larger than torrent.large_file_size
    is_large: bool = false,
    // whether the window shows each line's commit, which only the route's
    // selected file can. its commits and their labels are parallel to `lines`.
    line_history: bool = false,
    line_commits: []const []const u8 = &.{},
    line_labels: []const []const u8 = &.{},
};

// where links and clone commands for this repository are rooted, and who views it.
handle: ui.RepoHandle,
// the resolved ref this listing is read at (the default branch when the route
// didn't name one), so the view's directory links stay pinned to it.
ref_or_oid: ui.RoutablePage.RefOrOid,
ref_or_oid_value: []const u8,
patchrev_id: ?[]const u8 = null,
// the directory being viewed, relative to the repo root ("" at the root).
dir: []const u8,
// a file within `dir` to start selected (so its contents show and the url
// carries it), or null to fall back to a README / the first row. set when the
// route's path named a file rather than a directory.
selected_file: ?[]const u8 = null,
entries: []const Entry,
// true when the listing stopped at max_list_entries.
capped: bool = false,
// the decoded search term this listing holds the results of, or null for a
// plain directory listing.
find: ?[]const u8 = null,
// whether the viewed tree has a file index, so the search box shows and a
// find: route resolves. travels in the page json for the wasm view.
find_available: bool = false,
// the viewed branch or tag downloads as a tar.gz
archive_available: bool = false,
// the repo's default branch has no commit yet, so the tab shows a placeholder
no_commits: bool = false,
// whether the viewed commit has patch data, so a file links to its history
history: bool = false,

const Self = @This();

pub fn initPatchRev(
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    arena: *std.heap.ArenaAllocator,
    repo: *rp.Repo(repo_kind, repo_opts),
    io: std.Io,
    gpa: std.mem.Allocator,
    handle: ui.RepoHandle,
    id_hex: []const u8,
    path: []const u8,
    line: usize,
) !Self {
    const id = evt.parseEventId(id_hex) catch return error.NotFound;
    const record = (try evt.readFromRepo(evt.PatchRev, repo_kind, repo_opts, io, gpa, arena, repo, &id)) orelse return error.NotFound;
    if (record.removed) return error.NotFound;
    var data = try init(repo_kind, repo_opts, arena, repo, io, gpa, handle, .object, record.head_tree_oid, path, line, "", false);
    data.patchrev_id = try arena.allocator().dupe(u8, id_hex);
    return data;
}

pub fn filesRoute(self: *const Self, path: []const u8, line: usize) ?ui.RoutablePage {
    if (self.patchrev_id) |id| return switch (self.handle.location) {
        .repo => |identity| ui.RoutablePage.repoPatchRevFilesRoute(identity, id, path, line),
        .fork => null,
    };
    const route = self.handle.location.filesRoute(self.ref_or_oid, self.ref_or_oid_value, path, line) orelse return null;
    return route.withFind(self.find orelse return route);
}

// an empty root listing, which shows the empty message
fn isEmpty(self: *const Self) bool {
    return self.entries.len == 0 and self.dir.len == 0;
}

// build the listing for an opened repo. generic over the repo's backend and
// hash kind so the tree/diff types it threads through match the repo's opts.
// reads with the arena's backing allocator (transient); the listing is built
// into the page arena so it outlives the repo handle.
pub fn init(
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    arena: *std.heap.ArenaAllocator,
    repo: *rp.Repo(repo_kind, repo_opts),
    io: std.Io,
    gpa: std.mem.Allocator,
    handle: ui.RepoHandle,
    requested_ref_or_oid: ?ui.RoutablePage.RefOrOid,
    requested_value: []const u8,
    path: []const u8,
    line: usize,
    find: []const u8,
    line_history: bool,
) !Self {
    const aa = arena.allocator();
    const term: ?[]const u8 = if (find.len == 0) null else std.Uri.percentDecodeInPlace(try aa.dupe(u8, find));

    // resolve the requested ref (or the default branch) to the object oid whose
    // tree we list. a ref the route named explicitly that doesn't resolve is a
    // bad url (NotFound -> 404); the default-branch path falls through to empty.
    const resolved = (try ui.ResolvedRefOrOid(repo_kind, repo_opts).init(repo, io, aa, requested_ref_or_oid, requested_value)) orelse {
        if (requested_ref_or_oid != null or term != null) return error.NotFound;
        var data = try emptyResult(aa, handle, .branch, requested_value, path);
        data.no_commits = true;
        return data;
    };

    // read just the viewed directory of that tree or commit. building the
    // read-only state mirrors what repo.status does internally, but for an
    // arbitrary commit rather than HEAD. a path that doesn't exist in the tree
    // is a bad url (404).
    var moment = repo.core.latestMoment() catch return emptyResult(aa, handle, resolved.ref_or_oid, resolved.value, path);
    const state = rp.Repo(repo_kind, repo_opts).State(.read_only){ .core = &repo.core, .extra = .{ .moment = &moment } };

    var entries: std.ArrayList(Entry) = .empty;
    // parallel to `entries`, null where a row has nothing to preload
    var objects: std.ArrayList(?FileObject(repo_opts.hash)) = .empty;
    var capped = false;
    var find_available = false;

    // stats exist for every commit with a snapshot, so they mark the history.
    // this is the commit it's read at, with tags peeled.
    const history_oid: ?@TypeOf(resolved.oid) = if (comptime repo_kind == .xit) history: {
        if (handle.location != .repo) break :history null;
        var commit = obj.Object(.xit, repo_opts).initCommit(state, io, gpa, &resolved.oid) catch break :history null;
        defer commit.deinit();
        if (try xit.patch.readCommitStats(repo_opts, &moment, &commit.oid) == null) break :history null;
        break :history commit.oid;
    } else null;
    const line_history_oid = if (line_history) history_oid orelse return error.NotFound else null;
    const archive_available = (comptime repo_kind == .xit) and handle.location == .repo and resolved.ref_or_oid != .object and
        try archive.available(repo_opts, repo, io, gpa, &resolved.oid);

    // the index covers branch tips only, so any other view gets no search box
    // and refuses a find: url.
    if (comptime repo_kind == .xit) index: {
        if (resolved.ref_or_oid != .branch) break :index;
        const branch = std.Uri.percentDecodeInPlace(try aa.dupe(u8, resolved.value));
        const files = (try fnd.lookup(repo_opts, moment, branch, &resolved.oid)) orelse break :index;
        find_available = true;
        const value = term orelse break :index;
        // a result's name is its full path, so the listing has no directory and
        // the selected row is named in full.
        const selected: ?[]const u8 = if (path.len == 0) null else try aa.dupe(u8, path);
        const results = try fnd.search(repo_opts, files, aa, value, max_list_entries);
        capped = results.capped;
        var found = false;
        for (results.matches) |match| {
            if (selected) |sf| found = found or std.mem.eql(u8, sf, match.path);
            try appendFile(repo_kind, repo_opts, state, io, gpa, aa, &entries, &objects, match.path, &match.oid, null);
        }
        // the cap can cut off the row the url names, so bring it back
        if (capped and !found) {
            if (selected) |sf| if (try fnd.get(repo_opts, files, aa, sf)) |*oid| {
                try appendFile(repo_kind, repo_opts, state, io, gpa, aa, &entries, &objects, sf, oid, null);
            };
        }
        try preload(repo_kind, repo_opts, state, io, gpa, aa, "", entries.items, objects.items, selected, true, line);
        if (line_history_oid) |*oid| try loadLineHistory(repo_opts, state, io, gpa, aa, oid, path, entries.items, path);
        return .{
            .handle = try handle.dupe(aa),
            .ref_or_oid = resolved.ref_or_oid,
            .ref_or_oid_value = resolved.value,
            .dir = "",
            .selected_file = selected,
            .entries = entries.items,
            .capped = capped,
            .find = value,
            .find_available = true,
            .archive_available = archive_available,
            .history = history_oid != null,
        };
    }
    if (term != null) return error.NotFound;

    var tree_dir = tr.TreeDir(repo_kind, repo_opts).init(state, io, gpa, &resolved.oid, path) catch |err| switch (err) {
        error.TreeEntryNotFound => return error.NotFound,
        else => return emptyResult(aa, handle, resolved.ref_or_oid, resolved.value, path),
    };
    defer tree_dir.deinit();

    // when `path` named a file, the listing is its parent directory with that
    // file selected.
    var dir = path;
    var selected_file: ?[]const u8 = null;
    if (tree_dir.file_name != null) {
        const slash = std.mem.lastIndexOfScalar(u8, path, '/');
        selected_file = try aa.dupe(u8, if (slash) |s| path[s + 1 ..] else path);
        dir = if (slash) |s| path[0..s] else "";
    }

    // tree objects store their entries in name order, so the listing is
    // already sorted. group directories before files, keeping that order
    // within each group, and dupe into the page arena.
    try entries.ensureTotalCapacity(aa, @min(tree_dir.entries.count(), max_list_entries));
    for ([_]bool{ true, false }) |want_dir| {
        for (tree_dir.entries.keys(), tree_dir.entries.values()) |name, tree_entry| {
            if (tree_entry.isTree() != want_dir) continue;
            if (want_dir) {
                if (entries.items.len >= max_list_entries) {
                    capped = true;
                    continue;
                }
                try entries.append(aa, .{ .name = try aa.dupe(u8, name), .is_dir = true });
                try objects.append(aa, null);
            } else {
                // the rows the route and the default selection need are exempt
                // from the cap, so a url naming a file always gets its row.
                const exempt = isReadme(name) or (if (selected_file) |sf| std.mem.eql(u8, sf, name) else false);
                if (entries.items.len >= max_list_entries and !exempt) {
                    capped = true;
                    continue;
                }
                try appendFile(repo_kind, repo_opts, state, io, gpa, aa, &entries, &objects, name, &tree_entry.oid, tree_entry.mode);
            }
        }
    }
    try preload(repo_kind, repo_opts, state, io, gpa, aa, dir, entries.items, objects.items, selected_file, false, line);
    if (comptime repo_kind == .xit) if (line_history_oid) |*oid| {
        try loadLineHistory(repo_opts, state, io, gpa, aa, oid, path, entries.items, selected_file orelse return error.NotFound);
    };

    return .{
        .handle = try handle.dupe(aa),
        .ref_or_oid = resolved.ref_or_oid,
        .ref_or_oid_value = resolved.value,
        .dir = try aa.dupe(u8, dir),
        .selected_file = selected_file,
        .entries = entries.items,
        .capped = capped,
        .find_available = find_available,
        .archive_available = archive_available,
        .history = history_oid != null,
    };
}

// fill the route's file `name` with each window line's commit and label,
// reading each commit once. a 404 when it has no line history.
fn loadLineHistory(
    comptime repo_opts: rp.RepoOpts(.xit),
    state: rp.Repo(.xit, repo_opts).State(.read_only),
    io: std.Io,
    gpa: std.mem.Allocator,
    aa: std.mem.Allocator,
    commit_oid: *const [xit.hash.hexLen(repo_opts.hash)]u8,
    path: []const u8,
    entries: []Entry,
    name: []const u8,
) !void {
    const entry = for (entries) |*e| {
        if (!e.is_dir and !e.is_binary and std.mem.eql(u8, e.name, name)) break e;
    } else return error.NotFound;
    const oids = (try xit.patch.lineCommits(repo_opts, state.extra.moment, gpa, commit_oid, path, entry.window_start, entry.lines.len)) orelse return error.NotFound;
    defer gpa.free(oids);
    if (oids.len != entry.lines.len) return error.InvalidLineList;

    const Commit = struct { oid: []const u8, label: []const u8 };
    var seen: std.AutoHashMapUnmanaged([xit.hash.hexLen(repo_opts.hash)]u8, Commit) = .empty;
    defer seen.deinit(gpa);
    const commits = try aa.alloc([]const u8, oids.len);
    const labels = try aa.alloc([]const u8, oids.len);
    for (oids, commits, labels) |*oid, *commit, *label| {
        const found = try seen.getOrPut(gpa, oid.*);
        if (!found.found_existing) {
            var object = try obj.Object(.xit, repo_opts).initCommit(state, io, gpa, oid);
            defer object.deinit();
            var message: std.ArrayList(u8) = .empty;
            defer message.deinit(gpa);
            object.readMessage(gpa, &message, .limited(label_read_size)) catch |err| switch (err) {
                error.StreamTooLong => {},
                else => |e| return e,
            };
            found.value_ptr.* = .{ .oid = try aa.dupe(u8, oid), .label = try lineLabel(aa, message.items) };
        }
        commit.* = found.value_ptr.oid;
        label.* = found.value_ptr.label;
    }
    entry.line_history = true;
    entry.line_commits = commits;
    entry.line_labels = labels;
}

// a commit message's first line in at most label_width columns, cut with ".."
// when longer. it ends early at malformed text, which a partial read can leave.
fn lineLabel(aa: std.mem.Allocator, message: []const u8) ![]const u8 {
    const text = std.mem.trimStart(u8, message, " \t\r\n");
    var label: std.ArrayList(u8) = .empty;
    var width: usize = 0;
    // where the label ends when a cut needs room for the ".."
    var cut: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch break;
        if (i + len > text.len) break;
        const rune = std.unicode.utf8Decode(text[i..][0..len]) catch break;
        if (rune == '\n') break;
        const rune_width = xitui.width.cellWidth(rune);
        if (width + rune_width > label_width) {
            label.shrinkRetainingCapacity(cut);
            try label.appendSlice(aa, "..");
            break;
        }
        // a tab would move the columns after it
        if (rune < ' ') try label.append(aa, ' ') else try label.appendSlice(aa, text[i..][0..len]);
        width += rune_width;
        if (width <= label_width - 2) cut = label.items.len;
        i += len;
    }
    return std.mem.trimEnd(u8, label.items, " ");
}

// a file row's object, kept so the preload pass can read the rows it picks.
fn FileObject(comptime hash_kind: xit.hash.HashKind) type {
    return struct {
        oid: [xit.hash.byteLen(hash_kind)]u8,
        // null for a search result, which the index only holds files for
        mode: ?xit.fs.Mode,
        // null for a gitlink, which has no object to read
        size: ?u64,
    };
}

// append one file's row, unloaded, with its object for the preload pass.
fn appendFile(
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    state: rp.Repo(repo_kind, repo_opts).State(.read_only),
    io: std.Io,
    gpa: std.mem.Allocator,
    aa: std.mem.Allocator,
    entries: *std.ArrayList(Entry),
    objects: *std.ArrayList(?FileObject(repo_opts.hash)),
    name: []const u8,
    oid: *const [xit.hash.byteLen(repo_opts.hash)]u8,
    mode: ?xit.fs.Mode,
) !void {
    var entry: Entry = .{ .name = try aa.dupe(u8, name), .is_dir = false };
    const is_gitlink = if (mode) |m| m.content.object_type == .gitlink else false;
    // an unreadable object never loads
    const object: ?FileObject(repo_opts.hash) = if (is_gitlink) .{ .oid = oid.*, .mode = mode, .size = null } else object: {
        const oid_hex = std.fmt.bytesToHex(oid, .lower);
        var reader = obj.ObjectReader(repo_kind, repo_opts).init(state, io, gpa, &oid_hex) catch break :object null;
        defer reader.deinit();
        entry.is_large = reader.header().size > torrent.large_file_size;
        break :object .{ .oid = oid.*, .mode = mode, .size = reader.header().size };
    };
    try entries.append(aa, entry);
    try objects.append(aa, object);
}

// read the content windows of the default selection and of the rows around
// it, nearest first, within the preload budget, so moving the selection a row
// likely shows a file without a reload. only the route's selected file
// paginates; the rest show their first window.
fn preload(
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    state: rp.Repo(repo_kind, repo_opts).State(.read_only),
    io: std.Io,
    gpa: std.mem.Allocator,
    aa: std.mem.Allocator,
    dir: []const u8,
    entries: []Entry,
    objects: []const ?FileObject(repo_opts.hash),
    selected_file: ?[]const u8,
    is_search: bool,
    line: usize,
) !void {
    if (entries.len == 0) return;
    const anchor = defaultIndex(entries, selected_file, is_search) orelse 0;
    var preloaded_bytes: usize = 0;
    // the default selection always loads, since it shows first
    if (objects[anchor]) |*object| {
        const is_selected = if (selected_file) |sf| std.mem.eql(u8, sf, entries[anchor].name) else false;
        // the url's `line` is 1-based (0 = unset); the window index is 0-based.
        const window_start = if (is_selected) line -| 1 else 0;
        try loadFile(repo_kind, repo_opts, state, io, gpa, aa, dir, &entries[anchor], object, window_start, &preloaded_bytes);
    }
    var distance: usize = 1;
    while (distance <= anchor or anchor + distance < entries.len) : (distance += 1) {
        // a row before the first wraps past the end
        for ([_]usize{ anchor + distance, anchor -% distance }) |i| {
            if (i >= entries.len) continue;
            if (preloaded_bytes >= max_preloaded_bytes) return;
            const object = &(objects[i] orelse continue);
            // skip files larger than the remaining budget
            if (object.size) |size| if (size > max_preloaded_bytes - preloaded_bytes) continue;
            try loadFile(repo_kind, repo_opts, state, io, gpa, aa, dir, &entries[i], object, 0, &preloaded_bytes);
        }
    }
}

// read one file's content window from `window_start` into its row.
fn loadFile(
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    state: rp.Repo(repo_kind, repo_opts).State(.read_only),
    io: std.Io,
    gpa: std.mem.Allocator,
    aa: std.mem.Allocator,
    dir: []const u8,
    entry: *Entry,
    object: *const FileObject(repo_opts.hash),
    window_start: usize,
    preloaded_bytes: *usize,
) !void {
    const file_path = try childDir(aa, dir, entry.name);
    const content = readFileContent(repo_kind, repo_opts, state, io, gpa, aa, file_path, &object.oid, object.mode, window_start) catch
        FileContent{ .lines = &.{} };
    var line_bytes: usize = 0;
    for (content.lines) |l| line_bytes += l.len;
    preloaded_bytes.* += @max(min_preload_file_cost, line_bytes);
    entry.lines = content.lines;
    entry.is_binary = content.is_binary;
    entry.window_start = window_start;
    entry.has_more = content.has_more;
    entry.loaded = true;
}

const FileContent = struct {
    lines: []const []const u8,
    is_binary: bool = false,
    has_more: bool = false,
};

// read the window of a committed file's contents from `start`, capped by
// file_page and max_window_cells, into `arena`-owned lines, flagging whether
// more follow. xit's line iterator flags binary files (its source becomes
// `.binary`), in which case we report no lines and let the view show a
// placeholder.
fn readFileContent(
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    state: rp.Repo(repo_kind, repo_opts).State(.read_only),
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    path: []const u8,
    oid: *const [xit.hash.byteLen(repo_opts.hash)]u8,
    mode: ?xit.fs.Mode,
    start: usize,
) !FileContent {
    var line_iter = try df.LineIterator(repo_kind, repo_opts).initFromOid(state, io, gpa, path, oid, mode);
    defer line_iter.deinit();
    if (line_iter.source == .binary) return .{ .lines = &.{}, .is_binary = true };

    // init reads through the file to validate it (and buffer it in memory), so
    // the line count is known and a window can be sliced out of the buffer.
    const total = line_iter.count();
    const end = @min(start +| file_page, total);

    var lines: std.ArrayList([]const u8) = .empty;
    var widest: usize = 0;
    var i = start;
    while (i < end) : (i += 1) {
        const line = try line_iter.get(i);
        widest = @max(widest, widthBound(line));
        // the first line always goes in; xit's max_line_size bounds it
        if (lines.items.len > 0 and (lines.items.len + 1) * widest > max_window_cells) break;
        try lines.append(arena, try arena.dupe(u8, line));
    }
    return .{
        .lines = try lines.toOwnedSlice(arena),
        .has_more = i < total,
    };
}

// an empty listing pinned to a ref, for the wasm / no-repo / unresolved paths.
pub fn emptyResult(aa: std.mem.Allocator, handle: ui.RepoHandle, ref_or_oid: ui.RoutablePage.RefOrOid, ref_or_oid_value: []const u8, dir: []const u8) !Self {
    return .{
        .handle = try handle.dupe(aa),
        .ref_or_oid = ref_or_oid,
        .ref_or_oid_value = try aa.dupe(u8, ref_or_oid_value),
        .dir = try aa.dupe(u8, dir),
        .entries = &.{},
    };
}

pub const View = struct {
    // a vertical stack: the search box and clone url on top, then a horizontal
    // split with the file/directory list on the left and a detail pane on the
    // right showing the selected file's contents.
    box: wgt.Box(ui.Widget), // vert: [header_index] = header row, [content_index] = split
    data: *const Self,
    session: *ui.Session,
    // what the detail pane was last filled for: the selected list row, and
    // whether the window was too narrow to show the list beside it
    shown: Shown = .{ .index = null, .narrow = false },
    // the detail's way back to a list that isn't shown beside it
    back_id: ?usize = null,
    // the list's width: its widest row, at most list_max_width
    list_width: usize = list_max_width,

    const Shown = struct { index: ?usize, narrow: bool };

    // the sub-header leads the box where there is one; local mode has none
    const header_index: usize = 0;
    // indices within the content box (the horizontal split).
    const list_index: usize = 0;
    const detail_index: usize = 1;
    // indices within the detail pane frame (nav box above the content scroll).
    const detail_nav_index: usize = 0;
    const detail_scroll_index: usize = 1;
    const list_max_width: usize = 35;
    const detail_min_width: usize = 40;
    // a list row's height: one text line inside its (hidden) border.
    const row_height: usize = 3;

    pub fn init(allocator: std.mem.Allocator, data: *const Self, session: *ui.Session) !View {
        var outer = try wgt.Box(ui.Widget).init(allocator, .{ .border = null, .direction = .vert });
        errdefer outer.deinit(allocator);

        if (data.no_commits) {
            var center = try ui.widget.initNoCommits(allocator, session, data.handle);
            errdefer center.deinit(allocator);
            outer.getFocus().child_id = center.getFocus().id;
            try outer.children.put(allocator, center.getFocus().id, .{ .widget = .{ .center = center }, .rect = null, .min_size = null });
            return .{ .box = outer, .data = data, .session = session };
        }

        // the search box and the clone url at the top. local mode has neither.
        if (session.data.host_kind == .server) {
            var header_view = try ui.widget.SearchHeader.init(allocator, session, data.handle, " find file ", data.find, data.find_available, data.filesRoute("", 0) orelse return error.RouteTooLong, null, if (data.archive_available) try data.handle.location.tarUrl(session.page_arena, data.ref_or_oid, data.ref_or_oid_value) else null);
            errdefer header_view.deinit(allocator);
            try outer.children.put(allocator, header_view.getFocus().id, .{ .widget = .{ .search_header = header_view }, .rect = null, .min_size = .{ .width = null, .height = ui.widget.SearchBox.min_size.height } });
        }

        // an empty root listing shows the empty message in place of the split
        if (data.isEmpty()) {
            var center = try ui.widget.initEmpty(allocator);
            errdefer center.deinit(allocator);
            try outer.children.put(allocator, center.getFocus().id, .{ .widget = .{ .center = center }, .rect = null, .min_size = null });
            // with nothing below to focus, focus rests on the sub-header
            outer.getFocus().child_id = outer.children.keys()[header_index];
            return .{ .box = outer, .data = data, .session = session };
        }

        var box = try wgt.Box(ui.Widget).init(allocator, .{ .border = null, .direction = .horiz });
        errdefer box.deinit(allocator);

        var shows_file = false;
        var list_width: usize = 0;

        // the directory listing on the left (one focusable row each).
        {
            var list_scroll = blk: {
                var list_box = try wgt.Box(ui.Widget).init(allocator, .{ .border = null, .direction = .vert, .stretch = true });
                errdefer list_box.deinit(allocator);

                // link kinds are borrowed by the rows, so they live in the page
                // arena (as long as this page's widget tree). row labels are
                // copied by their text boxes.
                const aa = session.page_arena.allocator();
                if (data.dir.len != 0) {
                    try addRow(allocator, &list_box, &list_width, "..", "", try dirLink(session.page_arena, data, parentDir(data.dir)));
                }
                for (data.entries) |entry| {
                    const path = try childDir(aa, data.dir, entry.name);
                    // a search result shows its file name, with its directory
                    // in the bottom label.
                    const label = if (data.find != null)
                        std.Io.Dir.path.basenamePosix(entry.name)
                    else if (entry.is_dir)
                        try aa.print("{s}/", .{entry.name})
                    else
                        entry.name;
                    const bottom_label = if (data.find != null) try resultDirLabel(aa, entry.name) else "";
                    const link = if (entry.is_dir)
                        try dirLink(session.page_arena, data, path)
                    else
                        try fileLink(session.page_arena, data, path, entry, lineNumber(entry.window_start));
                    try addRow(allocator, &list_box, &list_width, label, bottom_label, link);
                }
                if (data.capped) try addRow(allocator, &list_box, &list_width, "(list truncated)", "", "");
                // select the file the route named, else prefer a README so its
                // contents greet the visitor in the detail pane, else the first
                // row. a non-root directory has a leading ".." row, so the entry
                // index is offset by one there. search results have no README
                // default: the term decides what matters.
                var sel: usize = 0;
                if (list_box.children.count() > 0) {
                    const base: usize = if (data.dir.len != 0) 1 else 0;
                    const entry_idx = defaultIndex(data.entries, data.selected_file, data.find != null);
                    sel = if (entry_idx) |i| i + base else 0;
                    list_box.getFocus().child_id = list_box.children.keys()[sel];
                    shows_file = sel >= base and sel - base < data.entries.len and !data.entries[sel - base].is_dir;
                }
                var sc = try wgt.Scroll(ui.Widget).init(allocator, .{ .box = list_box }, .{ .direction = .vert, .web_native = !session.is_terminal, .fill = true });
                // start scrolled so the selected row begins at the top of the
                // viewport. rows are a fixed height, so no layout pass is
                // needed; a too-far offset near the end of the list is clamped
                // in build (the browser clamps its own scrolling natively).
                sc.y = @intCast(sel * row_height);
                break :blk sc;
            };
            errdefer list_scroll.deinit(allocator);
            // the terminal's scrollbar takes a column
            if (session.is_terminal) list_width += 1;
            list_width = @min(list_width, list_max_width);
            try box.children.put(allocator, list_scroll.getFocus().id, .{ .widget = .{ .scroll = list_scroll }, .rect = null, .min_size = .{ .width = list_width, .height = null } });
        }

        // the detail pane on the right — a "next" nav box above a scroll of the
        // selected file's content window. both are repopulated per selection by
        // populateDetail.
        {
            var detail_outer = blk: {
                var frame = try wgt.Box(ui.Widget).init(allocator, .{ .border = null, .direction = .vert });
                errdefer frame.deinit(allocator);

                {
                    // scrolls sideways when a narrow screen cuts the buttons off
                    var nav_scroll = try ui.widget.HeaderScroll.init(allocator, session);
                    errdefer nav_scroll.deinit(allocator);
                    try frame.children.put(allocator, nav_scroll.getFocus().id, .{ .widget = .{ .header_scroll = nav_scroll }, .rect = null, .min_size = null });
                }
                {
                    // the content scroll wrapped in a bordered box; build sets the
                    // border single normally and double when the content is focused
                    // (the content box itself is borderless).
                    var scroll_frame = blk2: {
                        var detail_scroll = blk3: {
                            var detail_inner = try wgt.Box(ui.Widget).init(allocator, .{ .border = null, .direction = .vert });
                            errdefer detail_inner.deinit(allocator);
                            break :blk3 try wgt.Scroll(ui.Widget).init(allocator, .{ .box = detail_inner }, .{ .direction = .both, .web_native = !session.is_terminal, .fill = true });
                        };
                        errdefer detail_scroll.deinit(allocator);
                        var sf = try wgt.Box(ui.Widget).init(allocator, .{ .border = .single, .round_corners = true, .direction = .vert });
                        errdefer sf.deinit(allocator);
                        // the wrapper's selected child is its scroll, so the focus
                        // chain reaches the content box (populateDetail points the
                        // scroll's inner box at it).
                        sf.getFocus().child_id = detail_scroll.getFocus().id;
                        try sf.children.put(allocator, detail_scroll.getFocus().id, .{ .widget = .{ .scroll = detail_scroll }, .rect = null, .min_size = null });
                        break :blk2 sf;
                    };
                    errdefer scroll_frame.deinit(allocator);
                    // entering the detail pane lands on the content scroll (focus
                    // recovery descends the frame's selected child). the nav links
                    // above are reached by scrolling to the top, then up.
                    frame.getFocus().child_id = scroll_frame.getFocus().id;
                    // shrink, so the fill scroll yields the nav box's row
                    // instead of consuming the frame's whole height.
                    try frame.children.put(allocator, scroll_frame.getFocus().id, .{ .widget = .{ .box = scroll_frame }, .rect = null, .min_size = null, .flex = .shrink });
                }
                break :blk frame;
            };
            errdefer detail_outer.deinit(allocator);
            detail_outer.getFocus().mode = .mouse;
            try box.children.put(allocator, detail_outer.getFocus().id, .{ .widget = .{ .box = detail_outer }, .rect = null, .min_size = .{ .width = detail_min_width, .height = null } });
        }

        box.getFocus().child_id = box.children.keys()[if (shows_file) detail_index else list_index];
        try outer.children.put(allocator, box.getFocus().id, .{ .widget = .{ .box = box }, .rect = null, .min_size = null });

        // focus lives in the split, except that search results start in the
        // search box so the term can be refined right away.
        outer.getFocus().child_id = outer.children.keys()[if (data.find != null) header_index else outer.children.count() - 1];
        return .{ .box = outer, .data = data, .session = session, .list_width = list_width };
    }

    // `widest` grows to the row's width, its labels plus the border's two columns
    fn addRow(allocator: std.mem.Allocator, box: *wgt.Box(ui.Widget), widest: *usize, label: []const u8, bottom_label: []const u8, link: []const u8) !void {
        widest.* = @max(widest.*, 2 + @max(try xitui.width.displayWidth(label), try xitui.width.displayWidth(bottom_label)));
        var row = try wgt.TextBox.init(allocator, label, .{ .border = .hidden, .round_corners = true, .wrap_kind = .none, .bottom_label = .{ .text = bottom_label } });
        errdefer row.deinit(allocator);
        row.getFocus().mode = .all;
        if (link.len != 0) row.getFocus().kind = .{ .custom = link };
        try box.children.put(allocator, row.getFocus().id, .{ .widget = .{ .text_box = row }, .rect = null, .min_size = null });
    }

    // the selected file's contents as a single focusable multi-line text box.
    // it's borderless — the border lives on the surrounding scroll frame, which
    // doubles when this content is focused. a non-empty `link` makes activating
    // the box follow it, like addRow.
    fn addContentBox(self: *View, allocator: std.mem.Allocator, box: *wgt.Box(ui.Widget), spans: []const wgt.Span, link: []const u8, tab_start: usize) !void {
        _ = self;
        var tb = try wgt.TextBox.initSpans(allocator, spans, .{ .border = null, .wrap_kind = .none, .tab_start = tab_start });
        errdefer tb.deinit(allocator);
        tb.getFocus().mode = .all;
        if (link.len != 0) tb.getFocus().kind = .{ .custom = link };
        try box.children.put(allocator, tb.getFocus().id, .{ .widget = .{ .text_box = tb }, .rect = null, .min_size = null });
    }

    pub fn deinit(self: *View, allocator: std.mem.Allocator) void {
        self.box.deinit(allocator);
    }

    // the split is last, after the sub-header where there is one
    fn contentIndex(self: *View) usize {
        return self.box.children.count() - 1;
    }

    fn contentBox(self: *View) *wgt.Box(ui.Widget) {
        return &self.box.children.values()[self.contentIndex()].widget.box;
    }

    fn header(self: *View) ?*ui.widget.SearchHeader {
        switch (self.box.children.values()[header_index].widget) {
            .search_header => |*header_view| return header_view,
            else => return null,
        }
    }

    fn headerActive(self: *View) bool {
        const header_view = self.header() orelse return false;
        return self.box.getFocus().child_id == header_view.getFocus().id;
    }

    fn listScroll(self: *View) *wgt.Scroll(ui.Widget) {
        return &self.contentBox().children.values()[list_index].widget.scroll;
    }

    fn listBox(self: *View) *wgt.Box(ui.Widget) {
        return &self.listScroll().child.box;
    }

    fn detailOuter(self: *View) *wgt.Box(ui.Widget) {
        return &self.contentBox().children.values()[detail_index].widget.box;
    }

    // the nav row's focus id in the detail pane, which focus moves select
    fn navId(self: *View) usize {
        return self.detailOuter().children.keys()[detail_nav_index];
    }

    fn navBox(self: *View) *wgt.Box(ui.Widget) {
        return self.detailOuter().children.values()[detail_nav_index].widget.header_scroll.row();
    }

    // the bordered box wrapping the content scroll (border toggles with focus).
    fn detailScrollFrame(self: *View) *wgt.Box(ui.Widget) {
        return &self.detailOuter().children.values()[detail_scroll_index].widget.box;
    }

    fn detailScroll(self: *View) *wgt.Scroll(ui.Widget) {
        return &self.detailScrollFrame().children.values()[0].widget.scroll;
    }

    fn detailInner(self: *View) *wgt.Box(ui.Widget) {
        return &self.detailScroll().child.box;
    }

    fn detailActive(self: *View) bool {
        const content = self.contentBox();
        const cid = content.getFocus().child_id orelse return false;
        return content.children.getIndex(cid) == detail_index;
    }

    // the selected list row's index, or null when nothing is focused.
    fn selectedRowIndex(self: *View) ?usize {
        const lb = self.listBox();
        const cid = lb.getFocus().child_id orelse return null;
        return lb.children.getIndex(cid);
    }

    // the entry the selected row points at, or null for the ".." row (which
    // isn't an entry). directory rows return their entry too, though they carry
    // no contents.
    fn selectedEntry(self: *View) ?Entry {
        const idx = self.selectedRowIndex() orelse return null;
        const base: usize = if (self.data.dir.len != 0) 1 else 0; // skip the ".." row
        if (idx < base) return null;
        const e = idx - base;
        if (e >= self.data.entries.len) return null;
        return self.data.entries[e];
    }

    pub fn build(self: *View, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
        self.clearGrid();
        if (self.data.no_commits or self.data.isEmpty()) return self.box.build(allocator, constraint, root_focus);

        // whether the detail pane fits beside the list, which decides the list
        // cap below and whether the detail carries a way back to the list
        const both_panes_fit = if (constraint.max_size.width) |w| w >= self.list_width + detail_min_width else true;

        // swap the detail pane to the selected entry when the selection changes.
        try self.refreshDetail(allocator, !both_panes_fit);
        if (self.back_id) |id| self.session.list_back = id;

        // the selected list row shows a border (the focused TextBox upgrades it
        // to a double border itself); the rest stay borderless.
        const lb = self.listBox();
        for (lb.children.keys(), lb.children.values()) |id, *child| {
            switch (child.widget) {
                .text_box => |*tb| ui.widget.markSelected(tb, lb.getFocus().child_id == id),
                else => {},
            }
        }

        // the content scroll's border is single normally and double when the
        // content is focused (the content box itself is borderless).
        const has_content = self.detailInner().children.count() > 0;
        self.detailScrollFrame().options.border = if (!has_content) null else if (self.focusOnContent(root_focus)) .double else .single;

        // cap the list at list_width only while the detail pane fits beside
        // it. the box drops the detail pane when the width can't hold both
        // minimums, so when it's that narrow we lift the cap and let the list
        // fill the whole width.
        self.contentBox().children.values()[list_index].max_size = if (both_panes_fit) .{ .width = self.list_width, .height = null } else null;

        // stretch the detail pane and its bordered scroll frame across the rest
        // of the width so the pane fills the area rather than shrinking to its
        // content, like the refs view's columns. the content scroll inside keeps
        // its natural width: forcing it to the full inner width would make it one
        // column too wide whenever the vertical scrollbar appears, leaving a
        // phantom horizontal scroll. (height fills via the scroll clipping to the
        // viewport.)
        if (constraint.max_size.width) |w| {
            const detail_w = if (both_panes_fit) w - self.list_width else w;
            self.contentBox().children.values()[detail_index].min_size = .{ .width = detail_w, .height = null };
            self.detailOuter().children.values()[detail_scroll_index].min_size = .{ .width = detail_w, .height = null };
        } else {
            self.contentBox().children.values()[detail_index].min_size = .{ .width = detail_min_width, .height = null };
            self.detailOuter().children.values()[detail_scroll_index].min_size = null;
        }

        // crossing panes only re-selects the content box's child (focusList /
        // focusDetail); when the window is too narrow to show both, the pane that
        // was holding focus is dropped here. the framework recovers focus after
        // the top-level build by re-deriving it down the selected-child chain, so
        // there's nothing to fix up afterward.
        try self.box.build(allocator, constraint, root_focus);

        // clamp the list's initial offset (a selected row near the end of the
        // list) against this build's grids, for the next frame. initRoot's
        // pre-sizing build is unbounded — its full-content "viewport" would
        // clamp the offset to zero, so only a bounded build counts.
        if (constraint.max_size.height != null) self.listScroll().clampToContent();
    }

    fn refreshDetail(self: *View, allocator: std.mem.Allocator, narrow: bool) !void {
        const next: Shown = .{ .index = self.selectedRowIndex(), .narrow = narrow };
        if (std.meta.eql(next, self.shown)) return;
        try self.populateDetail(allocator, narrow);
        self.shown = next;
    }

    fn populateDetail(self: *View, allocator: std.mem.Allocator, narrow: bool) !void {
        const nav_box = self.navBox();
        const inner = self.detailInner();

        for (nav_box.children.values()) |*child| child.widget.deinit(allocator);
        nav_box.children.clearAndFree(allocator);
        nav_box.getFocus().child_id = null;
        for (inner.children.values()) |*child| child.widget.deinit(allocator);
        inner.children.clearAndFree(allocator);
        inner.getFocus().child_id = null;
        self.back_id = null;

        // only files have contents to show; directories and the ".." row leave
        // the pane empty.
        var markdown = false;
        self.detailScrollFrame().options.top_label.text = "";
        if (self.selectedEntry()) |entry| {
            if (!entry.is_dir) {
                const path = try childDir(self.session.page_arena.allocator(), self.data.dir, entry.name);
                // the frame around the contents is labeled with the file's name
                self.detailScrollFrame().options.top_label.text = try self.session.page_arena.allocator().print(" {s} ", .{entry.name});
                // with the list hidden beside it, the detail leads with the way
                // back. an in-page link to this very page, so both hosts hand
                // its press and enter to detailInput instead of navigating.
                if (narrow) {
                    const page_arena = self.session.page_arena;
                    const link = try page_arena.allocator().print("ai:{s}", .{try self.session.data.current_page.toUrl(page_arena)});
                    self.back_id = try addNavButton(allocator, nav_box, "← back to file list", link);
                }
                // the download leads the links, so it stays put as they come and go
                if (try self.data.handle.location.rawUrl(self.session.page_arena, self.data.ref_or_oid, self.data.ref_or_oid_value, path)) |url| {
                    _ = try addNavButton(allocator, nav_box, "download file", try self.session.page_arena.allocator().print(ui.raw_link_prefix ++ "{s}", .{url}));
                    // the hf client reads public repos, and names a commit but not the tree a patch revision shows
                    if (entry.is_large and self.data.handle.read_access == .public and self.data.ref_or_oid != .object) if (self.session.data.git_http_url) |web_url| {
                        const aa = self.session.page_arena.allocator();
                        const repo = try aa.dupe(u8, self.data.handle.location.repo);
                        std.mem.replaceScalar(u8, repo, ':', '/');
                        // a path or a ref can hold anything, so the shell gets each one quoted
                        const command = try aa.print("HF_ENDPOINT={s} hf download {s} '{s}' --revision '{s}' --local-dir .", .{
                            web_url,
                            repo,
                            try std.mem.replaceOwned(u8, aa, path, "'", "'\\''"),
                            try std.mem.replaceOwned(u8, aa, std.Uri.percentDecodeInPlace(try aa.dupe(u8, self.data.ref_or_oid_value)), "'", "'\\''"),
                        });
                        var hf = try ui.widget.CopyableText.init(allocator, self.session, &.{.{ .text = command, .label = " download file with hf " }}, 0);
                        errdefer hf.deinit(allocator);
                        // a fixed width, like the buttons, so the row scrolls sideways when it is short
                        // of room. the command is longer and scrolls inside its box.
                        const size: layout.MaybeSize = .{ .width = 50, .height = row_height };
                        try nav_box.children.put(allocator, hf.getFocus().id, .{ .widget = .{ .copyable_text = hf }, .rect = null, .min_size = size, .max_size = size });
                    };
                }
                // the window links sit above the scroll, so they stay put
                // while the content scrolls.
                if (entry.window_start > 0) try self.addNavLink(allocator, nav_box, "scroll to top", entry, 0);
                if (entry.has_more) try self.addNavLink(allocator, nav_box, "next lines →", entry, lineNumber(entry.window_start + entry.lines.len));
                // the history links sit at the right edge, past a spacer
                if (self.data.history) {
                    var spacer = try ui.widget.Spacer.init(allocator);
                    errdefer spacer.deinit(allocator);
                    try nav_box.children.put(allocator, spacer.getFocus().id, .{ .widget = .{ .spacer = spacer }, .rect = null, .min_size = null });
                    const history_route = self.data.handle.location.historyRoute(self.data.ref_or_oid, self.data.ref_or_oid_value, path) orelse return error.RouteTooLong;
                    _ = try addNavButton(allocator, nav_box, "commit history", try self.session.page_arena.allocator().print("a:{s}", .{try history_route.toUrl(self.session.page_arena)}));
                    // toggles the file's line history, keeping its window
                    if (entry.loaded and !entry.is_binary) {
                        var route = self.data.filesRoute(path, lineNumber(entry.window_start)) orelse return error.RouteTooLong;
                        route.repo_files.line_history = !entry.line_history;
                        const link = try self.session.page_arena.allocator().print("a:{s}", .{try route.toUrl(self.session.page_arena)});
                        _ = try addNavButton(allocator, nav_box, if (entry.line_history) "hide line history" else "line history", link);
                    }
                }
                if (!entry.loaded) {
                    // the placeholder carries the file's "a:" link, so enter
                    // (or a click) here loads the file like on its list row.
                    const link = try fileLink(self.session.page_arena, self.data, path, entry, 0);
                    try self.addContentBox(allocator, inner, &.{.{ .text = "(press enter to load this file)" }}, link, 0);
                } else if (entry.is_binary) {
                    try self.addContentBox(allocator, inner, &.{.{ .text = "(binary file)" }}, "", 0);
                } else if (isMarkdown(entry.name) and !entry.line_history and entry.window_start == 0 and !entry.has_more and entry.lines.len <= max_markdown_lines) {
                    const page_arena = self.session.page_arena;
                    const doc = try md.parse(page_arena.allocator(), entry.lines);
                    var view = try Markdown.View.init(allocator, self.session, doc, self.data, path, Markdown.readable_width);
                    errdefer view.deinit(allocator);
                    try inner.children.put(allocator, view.getFocus().id, .{ .widget = .{ .markdown = view }, .rect = null, .min_size = null });
                    markdown = true;
                } else {
                    const content = try numberedContent(self.session.page_arena, self.data, path, entry);
                    try self.addContentBox(allocator, inner, content.spans, "", content.gutter);
                }
            }
        }
        // point each box at its first child so focus can descend into it, and
        // the pane at its nav row when it has one, else at the content
        if (nav_box.children.count() > 0) nav_box.getFocus().child_id = nav_box.children.keys()[0];
        if (inner.children.count() > 0) inner.getFocus().child_id = inner.children.keys()[0];
        self.detailOuter().getFocus().child_id = if (nav_box.children.count() > 0) self.navId() else self.detailScrollFrame().getFocus().id;

        // reserve the nav row's height (the shrink scroll frame yields it).
        self.detailOuter().children.values()[detail_nav_index].min_size =
            if (nav_box.children.count() > 0) .{ .width = null, .height = row_height } else null;

        // rendered markdown wraps to the pane's width, so it only scrolls down
        const sc = self.detailScroll();
        sc.options.direction = if (markdown) .vert else .both;

        // reset the scroll to the top for the newly-shown file: directly on the
        // terminal (the wasm offset), and via a version bump on the web (so the
        // renderer's scroll id changes and JS drops the preserved position).
        sc.x = 0;
        sc.y = 0;
        sc.getFocus().version +%= 1;
    }

    // a focusable "next" link above the content. it's an `a:` link to the
    // selected file at `target_start`, so activating it (the host follows the
    // link) reloads the page on the next window.
    fn addNavLink(self: *View, allocator: std.mem.Allocator, box: *wgt.Box(ui.Widget), label: []const u8, entry: Entry, target_start: usize) !void {
        const page_arena = self.session.page_arena;
        const path = try childDir(page_arena.allocator(), self.data.dir, entry.name);
        const route = entryRoute(self.data, entry, path, target_start) orelse return error.RouteTooLong;
        const link = try page_arena.allocator().print("a:{s}", .{try route.toUrl(page_arena)});
        _ = try addNavButton(allocator, box, label, link);
    }

    // a bordered button in the nav row carrying `link`, returning its focus id.
    // its size is fixed, so the row's spacer takes the rest.
    fn addNavButton(allocator: std.mem.Allocator, box: *wgt.Box(ui.Widget), label: []const u8, link: []const u8) !usize {
        var tb = try wgt.TextBox.init(allocator, label, .{ .border = .single, .round_corners = true, .wrap_kind = .none });
        errdefer tb.deinit(allocator);
        tb.getFocus().mode = .all;
        tb.getFocus().kind = .{ .custom = link };
        const size: layout.MaybeSize = .{ .width = try xitui.width.displayWidth(label) + 2, .height = row_height };
        try box.children.put(allocator, tb.getFocus().id, .{ .widget = .{ .text_box = tb }, .rect = null, .min_size = size, .max_size = size });
        return tb.getFocus().id;
    }

    pub fn input(self: *View, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
        if (self.data.no_commits) return self.box.input(allocator, key, root_focus);
        // scrolling crosses the sub header boundary the same way arrows do
        const direction = inp.vertDirection(key);
        if (self.headerActive()) {
            // active means there is one
            const header_view = self.header() orelse unreachable;
            if (direction == .down) {
                // the empty message has nothing to focus
                if (!self.data.isEmpty()) root_focus.setFocus(self.contentBox().getFocus().id);
                return;
            }
            if (key == .enter) if (try header_view.submittedText(allocator)) |term| {
                defer allocator.free(term);
                return self.submit(term);
            };
            return header_view.input(allocator, key, root_focus);
        }
        if (direction == .up and self.contentAtTop() and self.focusHeader(root_focus)) return;
        if (self.detailActive()) {
            try self.detailInput(allocator, key, root_focus);
        } else {
            try self.listInput(allocator, key, root_focus);
        }
    }

    // navigate to the typed term's results, pinned to the listing's ref. an
    // empty term leaves the results for the plain listing.
    fn submit(self: *View, term: []const u8) !void {
        if (term.len == 0 and self.data.find == null) return;
        const route = self.data.filesRoute("", 0) orelse return;
        try self.session.navigate(route.withFind(term) orelse return);
    }

    fn listInput(self: *View, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
        // up/down (and the scroll wheel) move the selection; page up/down jump a
        // fixed amount. right/Enter cross into the detail pane. Enter/clicks on a
        // directory (or "..") row are turned into navigation by the host
        // (crossPageLink) before reaching here.
        if (inp.rowDelta(key, @intCast(self.listBox().children.count()))) |delta| {
            ui.widget.moveRowFocus(self.listBox(), self.listScroll(), root_focus, delta);
            return;
        }
        switch (key) {
            .enter, .arrow_right => try self.focusDetail(root_focus),
            // when the window is too narrow to lay out the detail pane beside
            // the list, a click on a row opens it like enter. the row was just
            // selected, so the detail is swapped to it ahead of the build.
            .mouse => |mouse| if (self.contentBox().children.values()[detail_index].rect == null and ui.widget.clickOnSelectedRow(self.listBox(), root_focus, mouse)) {
                try self.refreshDetail(allocator, true);
                try self.focusDetail(root_focus);
            },
            else => {},
        }
    }

    // whether focus is on the content box (vs. a "previous"/"next" nav link).
    fn focusOnContent(self: *View, root_focus: *Focus) bool {
        const g = root_focus.grandchild_id orelse return false;
        if (self.markdownView()) |view| return view.owns(g);
        return self.detailInner().children.contains(g);
    }

    // the rendered markdown in the detail pane, if that's what it shows
    fn markdownView(self: *View) ?*Markdown.View {
        const inner = self.detailInner();
        if (inner.children.count() == 0) return null;
        return switch (inner.children.values()[0].widget) {
            .markdown => |*view| view,
            else => null,
        };
    }

    fn detailInput(self: *View, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
        // the way back to the list, by enter or a click
        if (self.back_id) |id| {
            if (inp.activated(root_focus, id, key)) return self.focusList(root_focus);
        }
        // the hf command opens for copying, by enter or a click
        for (self.navBox().children.values()) |*child| if (child.widget == .copyable_text) {
            const hf = &child.widget.copyable_text;
            if (inp.activated(root_focus, hf.textInput().getFocus().id, key)) return hf.input(allocator, key, root_focus);
        };
        const sc = self.detailScroll();
        const on_content = self.focusOnContent(root_focus);
        if (on_content) if (self.markdownView()) |view| try view.input(allocator, key, root_focus);
        // the "next" link sits above the content scroll. on the link, left returns
        // to the file list and down drops into the content. in the content, the
        // terminal scrolls by offset (the wheel five rows at a time) and reaching
        // the top then pressing up crosses back up to the link; on the web
        // vertical scrolling is the browser's job so up just crosses to the link.
        const step: isize = switch (key) {
            .scroll_up, .scroll_down => 5,
            else => 1,
        };
        switch (inp.vertDirection(key)) {
            .up => {
                if (!on_content) return;
                if (self.session.is_terminal and sc.y > 0) {
                    sc.y -= step;
                    self.detailScroll().clampToContent();
                } else self.focusNav(root_focus);
                return;
            },
            .down => {
                if (!on_content) return self.focusContent(root_focus);
                if (self.session.is_terminal) {
                    sc.y += step;
                    self.detailScroll().clampToContent();
                }
                return;
            },
            .none => {},
        }
        switch (key) {
            .arrow_left => {
                if (on_content) {
                    if (sc.x > 0) {
                        sc.x -= 1;
                        self.detailScroll().clampToContent();
                    } else try self.focusList(root_focus);
                } else if (!self.moveNav(root_focus, -1)) {
                    try self.focusList(root_focus);
                }
            },
            .arrow_right => {
                if (on_content) {
                    sc.x += 1;
                    self.detailScroll().clampToContent();
                } else _ = self.moveNav(root_focus, 1);
            },
            .page_up => if (on_content and self.session.is_terminal) {
                sc.y -= 10;
                self.detailScroll().clampToContent();
            },
            .page_down => if (on_content and self.session.is_terminal) {
                sc.y += 10;
                self.detailScroll().clampToContent();
            },
            .home => if (on_content and self.session.is_terminal) {
                sc.y = 0;
                self.detailScroll().clampToContent();
            },
            .end => if (on_content and self.session.is_terminal) {
                sc.y = std.math.maxInt(isize);
                self.detailScroll().clampToContent();
            },
            // step between the rendered markdown's links; the web leaves tab to the browser
            .tab, .back_tab => if (on_content and self.session.is_terminal) if (self.markdownView()) |view| {
                try view.stepLink(allocator, root_focus, sc, 0, 0, key == .tab);
            },
            else => {},
        }
    }

    // focus the first (left-most) nav link; a no-op when there are none, leaving
    // focus on the content.
    fn focusNav(self: *View, root_focus: *Focus) void {
        const nav_box = self.navBox();
        if (nav_box.children.count() == 0) return;
        root_focus.setFocus(nav_box.children.keys()[0]);
    }

    fn focusContent(self: *View, root_focus: *Focus) void {
        if (self.markdownView()) |view| return root_focus.setFocus(view.body.id);
        const inner = self.detailInner();
        const id = inner.getFocus().child_id orelse (if (inner.children.count() > 0) inner.children.keys()[0] else return);
        root_focus.setFocus(id);
    }

    // move focus `delta` rows within the nav box; returns false (without moving)
    // when that would step off either end.
    fn moveNav(self: *View, root_focus: *Focus, delta: isize) bool {
        const nav_box = self.navBox();
        const keys = nav_box.children.keys();
        const cur_id = nav_box.getFocus().child_id orelse return false;
        const cur: isize = @intCast(nav_box.children.getIndex(cur_id) orelse return false);
        var target = cur + delta;
        while (target >= 0 and target < @as(isize, @intCast(keys.len))) : (target += delta) {
            // the spacer between the buttons takes no focus
            if (nav_box.children.values()[@intCast(target)].widget == .spacer) continue;
            root_focus.setFocus(keys[@intCast(target)]);
            return true;
        }
        return false;
    }

    // enter the detail pane, landing on the nav row when there is one (so
    // right-arrow reaches it), else on the content. a directory or ".." row has
    // neither, so there's nothing to enter. selecting the frame's child (then
    // focusing the frame) also handles the too-narrow case where the pane isn't
    // laid out yet — focus lands inside it after the next build.
    fn focusDetail(self: *View, root_focus: *Focus) !void {
        const frame = self.detailOuter();
        if (self.navBox().children.count() > 0) {
            frame.getFocus().child_id = self.navId();
        } else if (self.detailInner().children.count() > 0) {
            frame.getFocus().child_id = self.detailScrollFrame().getFocus().id;
        } else return;
        root_focus.setFocus(frame.getFocus().id);
    }

    // return to the list.
    fn focusList(self: *View, root_focus: *Focus) !void {
        root_focus.setFocus(self.listScroll().getFocus().id);
    }

    pub fn clearGrid(self: *View) void {
        self.box.clearGrid();
    }

    pub fn getGrid(self: View) ?Grid {
        return self.box.getGrid();
    }

    pub fn getFocus(self: *View) *Focus {
        return self.box.getFocus();
    }

    fn contentAtTop(self: *View) bool {
        if (self.detailActive()) {
            if (self.detailOuter().getFocus().child_id == self.navId()) return true;
            return self.navBox().children.count() == 0 and
                (!self.session.is_terminal or self.detailScroll().y == 0);
        }
        const lb = self.listBox();
        const cid = lb.getFocus().child_id orelse return true;
        return lb.children.getIndex(cid) == 0;
    }

    // only the header's own row sits directly below the repository header.
    pub fn atTop(self: *View) bool {
        if (self.data.no_commits or self.data.isEmpty()) return true;
        const focusable = if (self.header()) |header_view| header_view.hasFocusable() else false;
        return self.headerActive() or (!focusable and self.contentAtTop());
    }

    pub fn focusHeader(self: *View, root_focus: *Focus) bool {
        const header_view = self.header() orelse return false;
        return header_view.focusHeader(root_focus);
    }
};

// the entry's window lines as spans, each prefixed with its 1-based file line
// number (right-aligned in a column wide enough for the last number, then a
// space), like the diffs view. each number links to the window starting at its
// line, and numbers continue across paginated windows. line history adds a
// column of commit labels after the numbers, each linking to its commit and
// shown on the first line of its commit's run. the gutter is the cells before
// each line's text.
fn numberedContent(page_arena: *std.heap.ArenaAllocator, data: *const Self, path: []const u8, entry: Entry) !struct { spans: []const wgt.Span, gutter: usize } {
    const arena = page_arena.allocator();
    const lines = entry.lines;
    const width = std.fmt.count("{d}", .{entry.window_start + lines.len});
    const label_column: usize = if (entry.line_history) 1 + label_width else 0;
    const blank: [1 + label_width]u8 = @splat(' ');
    var spans: std.ArrayList(wgt.Span) = .empty;
    for (lines, 0..) |line, i| {
        const number = entry.window_start + i + 1;
        const route = entryRoute(data, entry, path, number) orelse return error.RouteTooLong;
        try spans.append(arena, .{ .text = try arena.print("{d: >[1]}", .{ number, width }), .link = try route.toUrl(page_arena) });
        var padding = label_column;
        if (entry.line_history and (i == 0 or !std.mem.eql(u8, entry.line_commits[i], entry.line_commits[i - 1]))) {
            const label = entry.line_labels[i];
            const commit_route = data.handle.location.commitsRoute(.object, entry.line_commits[i], "") orelse return error.RouteTooLong;
            try spans.append(arena, .{ .text = " " });
            // styled like a markdown link
            try spans.append(arena, .{ .text = label, .style = .{ .fg = .ansi(.cyan), .underline = true }, .link = try commit_route.toUrl(page_arena) });
            padding -= 1 + try xitui.width.displayWidth(label);
        }
        try spans.append(arena, .{ .text = try std.mem.concat(arena, u8, &.{ blank[0..padding], " ", line, if (i + 1 < lines.len) "\n" else "" }) });
    }
    return .{ .spans = try spans.toOwnedSlice(arena), .gutter = width + label_column + 1 };
}

// a line's display width is at most its byte length, with each tab a whole tab stop
pub fn widthBound(line: []const u8) usize {
    return line.len + std.mem.count(u8, line, "\t") * (wgt.tab_width - 1);
}

// the index of the "README"/"README.md" file entry (case-insensitive), or null
// if none. used to pick the default selection at the repo root.
fn readmeIndex(entries: []const Entry) ?usize {
    for (entries, 0..) |entry, i| {
        if (!entry.is_dir and isReadme(entry.name)) return i;
    }
    return null;
}

pub fn isMarkdown(name: []const u8) bool {
    const extension = std.Io.Dir.path.extension(name);
    return std.ascii.eqlIgnoreCase(extension, ".md") or std.ascii.eqlIgnoreCase(extension, ".markdown");
}

fn isReadme(name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(name, "README") or std.ascii.eqlIgnoreCase(name, "README.md");
}

// the index of the entry the listing starts selected: the file the route named,
// else a README outside search results, else null for the first row.
fn defaultIndex(entries: []const Entry, selected_file: ?[]const u8, is_search: bool) ?usize {
    if (selected_file) |name| for (entries, 0..) |entry, i| {
        if (!entry.is_dir and std.mem.eql(u8, entry.name, name)) return i;
    };
    return if (is_search) null else readmeIndex(entries);
}

// an "a:" link to the files route at `path`, pinned to the listing's ref, so
// following it navigates to that directory's listing.
fn dirLink(page_arena: *std.heap.ArenaAllocator, data: *const Self, path: []const u8) ![]const u8 {
    const route = data.filesRoute(path, 0) orelse return error.RouteTooLong;
    return page_arena.allocator().print("a:{s}", .{try route.toUrl(page_arena)});
}

// a link to the file's route. a preloaded file gets an "ai:" link
// (crossPageLink ignores it, so a click selects the row in place and shows its
// contents); an unloaded file gets an "a:" link, so activating it reloads the
// page with that file selected and its content read.
fn fileLink(page_arena: *std.heap.ArenaAllocator, data: *const Self, path: []const u8, entry: Entry, line: usize) ![]const u8 {
    const route = entryRoute(data, entry, path, line) orelse return error.RouteTooLong;
    const prefix = if (entry.loaded) "ai:" else "a:";
    return page_arena.allocator().print("{s}{s}", .{ prefix, try route.toUrl(page_arena) });
}

// the file's route at `line`, keeping its line history
fn entryRoute(data: *const Self, entry: Entry, path: []const u8, line: usize) ?ui.RoutablePage {
    var route = data.filesRoute(path, line) orelse return null;
    if (entry.line_history) route.repo_files.line_history = true;
    return route;
}

// the url `line` value for a content window: its first line's 1-based number,
// except the first window, which serializes as unset (0).
fn lineNumber(window_start: usize) usize {
    return if (window_start == 0) 0 else window_start + 1;
}

// `dir`/`name`, or just `name` at the root.
pub fn childDir(arena: std.mem.Allocator, dir: []const u8, name: []const u8) ![]const u8 {
    return if (dir.len == 0) name else arena.print("{s}/{s}", .{ dir, name });
}

// `dir` with its last segment removed ("" when `dir` has a single segment).
fn parentDir(dir: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, dir, '/') orelse return "";
    return dir[0..slash];
}

// a search result's bottom label: the directory it sits in, empty at the root.
// a directory too wide for the list column is clipped from the left.
fn resultDirLabel(aa: std.mem.Allocator, path: []const u8) ![]const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "";
    // the row's border and the label's padding take two columns each
    return ui.startClippedLabel(aa, path[0..slash], View.list_max_width - 4);
}
