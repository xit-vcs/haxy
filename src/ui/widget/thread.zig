const std = @import("std");
const builtin = @import("builtin");
const pch = @import("../../patch.zig");
const evt = @import("../../event.zig");
const notify = @import("../../notify.zig");
const ui = @import("../../ui.zig");
const widget = @import("../widget.zig");
const xit = @import("xit");
const rp = xit.repo;
const hash = xit.hash;
const xitui = xit.xitui;
const wgt = xitui.widget;
const layout = xitui.layout;
const Key = xitui.input.Key;
const Grid = xitui.grid.Grid;
const Focus = xitui.focus.Focus;
const inp = @import("../input.zig");
const srch_thrd = @import("../../search_thread.zig");
const srch = @import("../../search.zig");
const diff3 = @import("../../diff3.zig");
const Comment = @import("../Repo/Comment.zig");
const Attachment = @import("../Repo/Attachment.zig");
const Markdown = @import("../Repo/Markdown.zig");

const Widget = widget.Widget;
const WordFlow = widget.WordFlow;
const Center = widget.Center;
const SubmitButton = widget.SubmitButton;
const Spacer = widget.Spacer;
const SectionLabel = widget.SectionLabel;
const moveRowFocus = widget.moveRowFocus;
const wasm = builtin.target.cpu.arch == .wasm32;

fn mergeBottomLabel(status: pch.Mergeability.Status) []const u8 {
    return switch (status) {
        .clean => "",
        .conflict => " conflict ",
        .unknown => " unavailable ",
    };
}

// read the selected thread's conflicted fields and attribute each side to its
// event commit author
pub fn readConflict(
    comptime Data: type,
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    arena: *std.heap.ArenaAllocator,
    repo: *rp.Repo(repo_kind, repo_opts),
    io: std.Io,
    admin_moment: ?evt.AdminDB.HashMap(.read_only),
    haxy_moment: evt.EventDB(repo_opts.hash).HashMap(.read_only),
    id_bytes: *const [evt.event_id_size]u8,
    ours: Data.Event.Record,
    conflict_entry: evt.EventDB(repo_opts.hash).HashMap(.read_only),
) !Data.Conflict {
    const Event = Data.Event;
    const DB = evt.EventDB(repo_opts.hash);
    const aa = arena.allocator();

    const fields_cursor = (try conflict_entry.getCursor(hash.hashInt(repo_opts.hash, evt.conflicted_fields_key))) orelse return error.NotFound;
    const conflicted_fields = try fields_cursor.readBytesAlloc(aa, null);
    const their_cursor = (try conflict_entry.getCursor(hash.hashInt(repo_opts.hash, evt.their_record_key))) orelse return error.NotFound;
    const theirs = try evt.read(Event.Record, DB, repo_opts.hash, arena, try DB.HashMap(.read_only).init(their_cursor));

    // absent when both sides created the thread independently
    var base: ?Event.Record = null;
    if (try conflict_entry.getCursor(hash.hashInt(repo_opts.hash, evt.base_record_key))) |base_cursor| {
        base = try evt.read(Event.Record, DB, repo_opts.hash, arena, try DB.HashMap(.read_only).init(base_cursor));
    }

    var their_field_oids: ?DB.SortedMap(.read_only) = null;
    if (try conflict_entry.getCursor(hash.hashInt(repo_opts.hash, evt.their_field_to_oid_key))) |cursor|
        their_field_oids = try DB.SortedMap(.read_only).init(cursor);
    var our_field_oids: ?DB.SortedMap(.read_only) = null;
    if (try haxy_moment.getCursor(hash.hashInt(repo_opts.hash, Event.id_to_field_to_oid_key))) |map_cursor| {
        const id_to_field_to_oid = try DB.HashMap(.read_only).init(map_cursor);
        if (try id_to_field_to_oid.getCursor(hash.hashInt(repo_opts.hash, id_bytes))) |cursor|
            our_field_oids = try DB.SortedMap(.read_only).init(cursor);
    }

    var conflict = Data.Conflict{};
    var field_iter = std.mem.splitScalar(u8, conflicted_fields, ' ');
    while (field_iter.next()) |field| {
        const our_author = try oidAuthor(repo_kind, repo_opts, arena, repo, io, admin_moment, try readFieldOid(repo_opts.hash, our_field_oids, field));
        const their_author = try oidAuthor(repo_kind, repo_opts, arena, repo, io, admin_moment, try readFieldOid(repo_opts.hash, their_field_oids, field));
        if (std.mem.eql(u8, field, "title")) {
            conflict.title = .{
                .ours = .{ .text = ours.event.title, .author = our_author },
                .theirs = .{ .text = theirs.event.title, .author = their_author },
            };
        } else if (std.mem.eql(u8, field, "labels")) {
            conflict.labels = .{
                .ours = .{ .text = ours.event.labels, .author = our_author },
                .theirs = .{ .text = theirs.event.labels, .author = their_author },
            };
        } else if (std.mem.eql(u8, field, "description")) {
            conflict.description = .{
                .chunks = try diff3.chunks(arena.child_allocator, arena, if (base) |b| b.event.description else "", ours.event.description, theirs.event.description),
                .ours_author = our_author,
                .theirs_author = their_author,
            };
        } else if (comptime @hasField(Data.Conflict, "status")) {
            if (std.mem.eql(u8, field, "status")) {
                conflict.status = .{
                    .ours = .{ .text = @tagName(Data.statusKind(ours.event)), .author = our_author },
                    .theirs = .{ .text = @tagName(Data.statusKind(theirs.event)), .author = their_author },
                };
            } else if (std.mem.eql(u8, field, "revision")) {
                conflict.revision = .{
                    .ours = .{ .text = try revisionSummary(aa, ours.event.revision), .author = our_author },
                    .theirs = .{ .text = try revisionSummary(aa, theirs.event.revision), .author = their_author },
                };
            } else if (std.mem.eql(u8, field, "target_branch")) {
                conflict.target_branch = .{
                    .ours = .{ .text = ours.event.target_branch, .author = our_author },
                    .theirs = .{ .text = theirs.event.target_branch, .author = their_author },
                };
            }
        }
    }
    return conflict;
}

fn revisionSummary(allocator: std.mem.Allocator, revision_maybe: ?evt.Patch.Revision) ![]const u8 {
    const revision = revision_maybe orelse return "(none)";
    return allocator.print("squash {s}\nsource {s}", .{ revision.squash_oid, revision.source_oid });
}

fn readFieldOid(
    comptime hash_kind: hash.HashKind,
    field_oids_maybe: ?evt.EventDB(hash_kind).SortedMap(.read_only),
    field: []const u8,
) !?[hash.byteLen(hash_kind)]u8 {
    const field_oids = field_oids_maybe orelse return null;
    const cursor = (try field_oids.getCursor(field)) orelse return null;
    var oid: [hash.byteLen(hash_kind)]u8 = undefined;
    _ = try cursor.readBytes(&oid);
    return oid;
}

fn oidAuthor(
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    arena: *std.heap.ArenaAllocator,
    repo: *rp.Repo(repo_kind, repo_opts),
    io: std.Io,
    admin_moment: ?evt.AdminDB.HashMap(.read_only),
    oid_maybe: ?[hash.byteLen(repo_opts.hash)]u8,
) !ui.Author {
    const oid = oid_maybe orelse return .unknown;
    const gpa = arena.child_allocator;
    var start_oids = [_][hash.hexLen(repo_opts.hash)]u8{std.fmt.bytesToHex(oid, .lower)};
    var commit_iter = repo.log(io, gpa, .{ .start_oids = start_oids[0..1] }) catch return .unknown;
    defer commit_iter.deinit();
    const commit_object = (commit_iter.next(gpa) catch return .unknown) orelse return .unknown;
    defer commit_object.deinit();
    return try ui.Author.init(admin_moment, arena, commit_object.content.commit.metadata.author orelse "");
}

fn statusSet(
    comptime Data: type,
    comptime DB: type,
    statuses: DB.SortedMap(.read_only),
    status: Data.Status,
) !?DB.SortedSet(.read_only) {
    const cursor = (try statuses.getCursor(@tagName(status))) orelse return null;
    return try DB.SortedSet(.read_only).init(cursor);
}

fn labelStatusSet(
    comptime Data: type,
    comptime DB: type,
    label_statuses: DB.SortedMap(.read_only),
    label: []const u8,
    status: Data.Status,
) !?DB.SortedSet(.read_only) {
    var key_buffer: Data.Event.LabelStatusKey = undefined;
    const key = Data.Event.labelStatusKey(&key_buffer, label, status) catch return null;
    const cursor = (try label_statuses.getCursor(key)) orelse return null;
    return try DB.SortedSet(.read_only).init(cursor);
}

// the sets `status`'s listing intersects: each label's set for the status (each
// within the status set, which joins only without labels), then `extra`. none
// when one is missing, which lists nothing.
pub fn statusSets(
    comptime Data: type,
    comptime hash_kind: hash.HashKind,
    aa: std.mem.Allocator,
    haxy_moment: evt.EventDB(hash_kind).HashMap(.read_only),
    labels: []const []const u8,
    // null when one of them is missing
    extra: ?[]const evt.EventDB(hash_kind).SortedSet(.read_only),
    status: Data.Status,
) ![]const evt.EventDB(hash_kind).SortedSet(.read_only) {
    const DB = evt.EventDB(hash_kind);
    var sets: std.ArrayList(DB.SortedSet(.read_only)) = .empty;
    if (labels.len == 0) {
        const cursor = try haxy_moment.getCursor(hash.hashInt(hash_kind, Data.Event.status_to_id_set_key)) orelse return &.{};
        try sets.append(aa, (try statusSet(Data, DB, try DB.SortedMap(.read_only).init(cursor), status)) orelse return &.{});
    } else {
        const cursor = try haxy_moment.getCursor(hash.hashInt(hash_kind, Data.Event.label_status_to_id_set_key)) orelse return &.{};
        const label_statuses = try DB.SortedMap(.read_only).init(cursor);
        for (labels) |label| try sets.append(aa, (try labelStatusSet(Data, DB, label_statuses, label, status)) orelse return &.{});
    }
    try sets.appendSlice(aa, extra orelse return &.{});
    return sets.items;
}

// whether `order_key` is in every one of `sets`, and there is at least one
pub fn inEverySet(comptime DB: type, sets: []const DB.SortedSet(.read_only), order_key: []const u8) !bool {
    if (sets.len == 0) return false;
    for (sets) |set| {
        if (!try set.contains(order_key)) return false;
    }
    return true;
}

pub fn loadLabels(
    comptime Data: type,
    comptime hash_kind: hash.HashKind,
    arena: *std.heap.ArenaAllocator,
    haxy_moment: evt.EventDB(hash_kind).HashMap(.read_only),
) ![]const []const u8 {
    const aa = arena.allocator();
    const DB = evt.EventDB(hash_kind);
    const cursor = try haxy_moment.getCursor(hash.hashInt(hash_kind, Data.Event.label_status_to_id_set_key)) orelse return &.{};
    const label_statuses = try DB.SortedMap(.read_only).init(cursor);
    var labels: std.ArrayList([]const u8) = .empty;
    var iter = try label_statuses.iterator();
    while (try iter.next()) |pair_cursor| {
        if (labels.items.len == Data.max_labels) break;
        var entry_cursor = pair_cursor;
        const pair = try entry_cursor.readKeyValuePair();
        const key = try pair.key_cursor.readBytesAlloc(aa, null);
        const space = std.mem.indexOfScalar(u8, key, ' ') orelse continue;
        const label = key[0..space];
        if (labels.last()) |last| {
            if (std.mem.eql(u8, last, label)) continue;
        }
        try labels.append(aa, label);
    }
    return labels.items;
}

// the key a list set (and the search index) stores a thread under
const OrderKey = [@sizeOf(u64) + evt.event_id_size]u8;

// a search result's bytes as an order key
fn resultKey(key: []const u8) !OrderKey {
    if (key.len != @sizeOf(u64) + evt.event_id_size) return error.InvalidSearchIndex;
    var order_key: OrderKey = undefined;
    @memcpy(&order_key, key);
    return order_key;
}

// the hex event id an order key ends with
fn keyIdHex(order_key: *const OrderKey) [evt.event_id_size * 2]u8 {
    return std.fmt.bytesToHex(order_key[@sizeOf(u64)..].*, .lower);
}

pub fn loadWindow(
    comptime Data: type,
    comptime kind: evt.EventKind,
    comptime hash_kind: hash.HashKind,
    arena: *std.heap.ArenaAllocator,
    admin_moment: ?evt.AdminDB.HashMap(.read_only),
    haxy_moment: evt.EventDB(hash_kind).HashMap(.read_only),
    records: evt.EventDB(hash_kind).HashMap(.read_only),
    // the sets the listing intersects, all keyed alike; none lists nothing
    sets: []const evt.EventDB(hash_kind).SortedSet(.read_only),
    root_key: ?[]const u8,
    conflict_set: ?evt.EventDB(hash_kind).SortedSet(.read_only),
    selected_id: []const u8,
    comments_start: usize,
    // the words the listing is narrowed to, "" for none
    words: []const u8,
    viewer: ?ui.Viewer,
) !Data.Window {
    if (sets.len == 0) return .empty;
    if (sets.len > 1 or words.len != 0) return loadSearchWindow(Data, kind, hash_kind, arena, admin_moment, haxy_moment, records, sets, root_key, conflict_set, selected_id, comments_start, words, viewer);
    const set = sets[0];
    const aa = arena.allocator();

    var prev_id: ?[]const u8 = null;
    var iter = if (root_key) |key| blk: {
        const rank = try set.rank(key);
        if (rank > 0 and rank <= Data.page_size) {
            prev_id = "";
        } else if (rank > Data.page_size) {
            const pair = try set.getIndexKeyValuePair(@intCast(rank - Data.page_size)) orelse return error.NotFound;
            var previous: OrderKey = undefined;
            _ = try pair.key_cursor.readBytes(&previous);
            prev_id = try aa.dupe(u8, &keyIdHex(&previous));
        }
        break :blk try set.iteratorFrom(key);
    } else try set.iteratorFromIndex(0);

    var items: std.ArrayList(Data.Entry) = .empty;
    var next_id: ?[]const u8 = null;
    while (try iter.next()) |cursor_value| {
        var cursor = cursor_value;
        const pair = try cursor.readKeyValuePair();
        var order_key: OrderKey = undefined;
        _ = try pair.key_cursor.readBytes(&order_key);
        if (items.items.len == Data.page_size) {
            next_id = try aa.dupe(u8, &keyIdHex(&order_key));
            break;
        }
        const entry = (try loadEntry(Data, hash_kind, arena, admin_moment, haxy_moment, records, &order_key, conflict_set, selected_id, comments_start, viewer)) orelse continue;
        try items.append(aa, entry);
    }

    return .{
        .items = items.items,
        .prev_id = prev_id,
        .next_id = next_id,
        .count = @intCast(try set.count()),
    };
}

// how many matches one search counts before the count is marked as capped
const max_search_results = 1000;

// the intersection of `sets` narrowed to `words`, windowed like `loadWindow`.
// one pass yields the window, its neighbours' roots and the match count, which
// stops at the cap.
fn loadSearchWindow(
    comptime Data: type,
    comptime kind: evt.EventKind,
    comptime hash_kind: hash.HashKind,
    arena: *std.heap.ArenaAllocator,
    admin_moment: ?evt.AdminDB.HashMap(.read_only),
    haxy_moment: evt.EventDB(hash_kind).HashMap(.read_only),
    records: evt.EventDB(hash_kind).HashMap(.read_only),
    sets: []const evt.EventDB(hash_kind).SortedSet(.read_only),
    root_key: ?[]const u8,
    conflict_set: ?evt.EventDB(hash_kind).SortedSet(.read_only),
    selected_id: []const u8,
    comments_start: usize,
    words: []const u8,
    viewer: ?ui.Viewer,
) !Data.Window {
    const DB = evt.EventDB(hash_kind);
    const aa = arena.allocator();
    const root = root_key orelse "";

    // the matching list keys, in list order. the cap bounds the count, not the
    // paging: past it a pass goes on only until the window and its "next" link
    // are known.
    var keys: std.ArrayList(OrderKey) = .empty;
    if (comptime kind == .discuss) {
        // discussions list by activity but are indexed by creation, so the
        // word matches are gathered by id and the listed sets' intersection is
        // walked in its order until every one has been found
        // words too short to index narrow nothing, as on the other tabs
        var matches: ?std.AutoHashMapUnmanaged([evt.event_id_size]u8, void) = null;
        if (words.len != 0) {
            var results = try srch_thrd.query(DB, hash_kind, kind, haxy_moment, aa, words);
            if (results.terms.items.len != 0) {
                var found: std.AutoHashMapUnmanaged([evt.event_id_size]u8, void) = .empty;
                while (try results.next()) |key| try found.put(aa, (try resultKey(key))[@sizeOf(u64)..].*, {});
                matches = found;
            }
        }

        var listed: srch.Query(DB) = .{ .terms = .empty };
        for (sets) |set| try listed.require(aa, set);
        while (true) {
            if (matches) |found| if (found.count() == 0) break;
            const order_key = try resultKey((try listed.next()) orelse break);
            if (matches) |*found| if (!found.remove(order_key[@sizeOf(u64)..].*)) continue;
            try keys.append(aa, order_key);
            if (windowKnown(Data, keys.items, root)) break;
        }
    } else {
        // issues and patches list in the index's own order, so the listed sets
        // narrow the query and the results stream out already sorted
        var results: srch.Query(DB) = if (words.len == 0) .{ .terms = .empty } else try srch_thrd.query(DB, hash_kind, kind, haxy_moment, aa, words);
        for (sets) |set| try results.require(aa, set);
        while (try results.next()) |key| {
            try keys.append(aa, try resultKey(key));
            if (windowKnown(Data, keys.items, root)) break;
        }
    }

    // the window starts at the first key at or after the root
    var first: usize = 0;
    while (first < keys.items.len and std.mem.order(u8, &keys.items[first], root) == .lt) first += 1;

    var items: std.ArrayList(Data.Entry) = .empty;
    const last = @min(first + Data.page_size, keys.items.len);
    for (keys.items[first..last]) |*order_key| {
        const entry = (try loadEntry(Data, hash_kind, arena, admin_moment, haxy_moment, records, order_key, conflict_set, selected_id, comments_start, viewer)) orelse continue;
        try items.append(aa, entry);
    }

    return .{
        .items = items.items,
        // the page a window back, which is the first one when it holds the root
        .prev_id = if (first == 0) null else if (first <= Data.page_size) "" else try aa.dupe(u8, &keyIdHex(&keys.items[first - Data.page_size])),
        .next_id = if (last < keys.items.len) try aa.dupe(u8, &keyIdHex(&keys.items[last])) else null,
        .count = @min(keys.items.len, max_search_results),
        .more = keys.items.len > max_search_results,
    };
}

// whether a search pass can stop: the count is capped, and the window rooted at
// `root` and the key after it have been collected
fn windowKnown(comptime Data: type, keys: []const OrderKey, root: []const u8) bool {
    if (keys.len <= max_search_results) return false;
    return std.mem.order(u8, &keys[keys.len - 1 - Data.page_size], root) != .lt;
}

// one list entry: the record `order_key` names, with its author, comments,
// attachments and assignees. null when the record is gone.
fn loadEntry(
    comptime Data: type,
    comptime hash_kind: hash.HashKind,
    arena: *std.heap.ArenaAllocator,
    admin_moment: ?evt.AdminDB.HashMap(.read_only),
    haxy_moment: evt.EventDB(hash_kind).HashMap(.read_only),
    records: evt.EventDB(hash_kind).HashMap(.read_only),
    order_key: *const OrderKey,
    conflict_set: ?evt.EventDB(hash_kind).SortedSet(.read_only),
    selected_id: []const u8,
    comments_start: usize,
    viewer: ?ui.Viewer,
) !?Data.Entry {
    const DB = evt.EventDB(hash_kind);
    const aa = arena.allocator();
    const id = order_key[@sizeOf(u64)..];
    const id_hex = keyIdHex(order_key);
    const record_cursor = try records.getCursor(hash.hashInt(hash_kind, id)) orelse return null;
    const record = try evt.read(Data.Event.Record, DB, hash_kind, arena, try DB.HashMap(.read_only).init(record_cursor));
    var entry: Data.Entry = .{
        .id = try aa.dupe(u8, &id_hex),
        .record = record,
        .author = try ui.Author.initFromEmail(admin_moment, arena, record.author_email),
        .comments = try Comment.loadWindow(
            hash_kind,
            arena,
            admin_moment,
            haxy_moment,
            evt.Comment.thread_id_to_comment_id_set_key,
            id,
            if (std.mem.eql(u8, &id_hex, selected_id)) comments_start else 0,
            viewer,
        ),
        .attachments = try Attachment.load(hash_kind, arena, haxy_moment, id),
        .assignees = try loadAssignees(hash_kind, arena, admin_moment, haxy_moment, id),
        .can_modify = if (viewer) |v| v.role.canModify(v.email, record.author_email) else false,
    };
    if (comptime @hasField(Data.Entry, "conflicted")) {
        entry.conflicted = if (conflict_set) |conflicts| try conflicts.contains(order_key) else false;
    }
    return entry;
}

// a thread's assignees, each named after the user holding its email when one does
fn loadAssignees(
    comptime hash_kind: hash.HashKind,
    arena: *std.heap.ArenaAllocator,
    admin_moment: ?evt.AdminDB.HashMap(.read_only),
    haxy_moment: evt.EventDB(hash_kind).HashMap(.read_only),
    thread_id: *const [evt.event_id_size]u8,
) ![]const ui.Assignee {
    const emails = try evt.Assignment.load(hash_kind, arena, haxy_moment, thread_id);
    const assignees = try arena.allocator().alloc(ui.Assignee, emails.len);
    for (assignees, emails) |*assignee, email| {
        const user = if (admin_moment) |moment| try evt.User.readByEmail(evt.AdminDB, evt.admin_repo_opts.hash, moment, arena, email) else null;
        assignee.* = .{ .email = email, .name = if (user) |u| u.name else null };
    }
    return assignees;
}

// a tab link's route, carrying the page's query when it has one
pub fn searchRoute(route_maybe: ?ui.RoutablePage, search: ?[]const u8) !ui.RoutablePage {
    const route = route_maybe orelse return error.RouteTooLong;
    const query = search orelse return route;
    return route.withSearch(query) orelse error.RouteTooLong;
}

// a status tab's bottom label: its listing's count, marked when a search capped it
pub fn countLabel(session: *ui.Session, win: anytype) ![]const u8 {
    return session.page_arena.allocator().print("({d}{s})", .{ win.count, if (win.more) "+" else "" });
}

// the common sub-header used by each thread page: the search box, then the
// tab strip
pub const Header = struct {
    scroll: widget.HeaderScroll,
    // focus id -> semantic stack index; some pages omit unavailable tabs
    tab_ids: std.AutoArrayHashMapUnmanaged(usize, usize),
    // the tab whose view the stack shows. focus lands on the search box too,
    // so the selection is remembered rather than read off the focus chain.
    selected_tab: ?usize = null,

    // the search box's place in the box, ahead of the tabs
    const search_index: usize = 0;

    pub fn init(allocator: std.mem.Allocator, session: *ui.Session, search: ?[]const u8, search_label: []const u8, action: ui.RoutablePage) !Header {
        var scroll = try widget.HeaderScroll.init(allocator, session);
        errdefer scroll.deinit(allocator);
        const box = scroll.row();

        {
            var search_box = try widget.SearchBox.init(allocator, session, search_label, search, action);
            errdefer search_box.deinit(allocator);
            box.getFocus().child_id = search_box.getFocus().id;
            try box.children.put(allocator, search_box.getFocus().id, .{ .widget = .{ .search_box = search_box }, .rect = null, .min_size = widget.SearchBox.min_size });
        }

        return .{ .scroll = scroll, .tab_ids = .empty };
    }

    pub fn addTab(self: *Header, allocator: std.mem.Allocator, label: []const u8, bottom_label: []const u8, link: []const u8, view_index: usize) !void {
        var text_box = try wgt.TextBox.init(allocator, label, .{ .border = .single, .round_corners = true, .wrap_kind = .none, .bottom_label = .{ .text = bottom_label } });
        errdefer text_box.deinit(allocator);
        text_box.getFocus().mode = .all;
        text_box.getFocus().kind = .{ .custom = link };
        try self.tab_ids.put(allocator, text_box.getFocus().id, view_index);
        try self.scroll.row().children.put(allocator, text_box.getFocus().id, .{
            .widget = .{ .text_box = text_box },
            .rect = null,
            .min_size = .{ .width = @max(label.len, bottom_label.len) + 2, .height = null },
        });
    }

    pub fn select(self: *Header, view_index: usize) void {
        for (self.tab_ids.values(), 0..) |index, tab| {
            if (index == view_index) {
                self.selected_tab = tab;
                return;
            }
        }
    }

    pub fn deinit(self: *Header, allocator: std.mem.Allocator) void {
        self.scroll.deinit(allocator);
        self.tab_ids.deinit(allocator);
    }

    pub fn build(self: *Header, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
        self.clearGrid();
        // the search box takes focus without changing the view, so the tab it
        // was last on stays selected
        if (self.currentTabIndex()) |tab| self.selected_tab = tab;
        // only the selected tab shows its border
        const selected_id = if (self.selectedTab()) |tab| self.tab_ids.keys()[tab] else null;
        const row = self.scroll.row();
        for (row.children.keys(), row.children.values()) |id, *child| {
            switch (child.widget) {
                .text_box => |*tb| widget.markSelected(tb, selected_id == id),
                else => {},
            }
        }
        // a row taller than the tabs, leaving a blank line beneath them. the
        // parent sets no min, which would make it lay the focused content out first.
        var header_constraint = constraint;
        header_constraint.min_size.height = @max(constraint.min_size.height orelse 0, 4);
        try self.scroll.build(allocator, header_constraint, root_focus);
    }

    pub fn input(self: *Header, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
        const search_box = self.searchBox();
        if (self.scroll.row().getFocus().child_id == search_box.getFocus().id) {
            // tab, and right-arrow past the last character, step to the tabs
            if (key == .tab or (key == .arrow_right and search_box.atEnd())) {
                root_focus.setFocus(self.tab_ids.keys()[0]);
                return;
            }
            return search_box.input(allocator, key, root_focus);
        }
        const current_tab = self.currentTabIndex() orelse return;
        if (key == .back_tab or (key == .arrow_left and current_tab == 0)) {
            // remembered here as well as in build, which may not run between keys
            self.selected_tab = current_tab;
            root_focus.setFocus(search_box.getFocus().id);
            return;
        }
        if (inp.moveTab(key, current_tab, self.tab_ids.count())) |new_tab| {
            root_focus.setFocus(self.tab_ids.keys()[new_tab]);
        }
    }

    // the typed query when enter should submit it: the box holds focus. the
    // caller owns the returned text.
    pub fn submittedText(self: *Header, allocator: std.mem.Allocator) !?[]u8 {
        const search_box = self.searchBox();
        if (self.scroll.row().getFocus().child_id != search_box.getFocus().id) return null;
        return try search_box.text(allocator);
    }

    fn searchBox(self: *Header) *widget.SearchBox {
        return &self.scroll.row().children.values()[search_index].widget.search_box;
    }

    pub fn clearGrid(self: *Header) void {
        self.scroll.clearGrid();
    }

    pub fn getGrid(self: Header) ?Grid {
        return self.scroll.getGrid();
    }

    pub fn getFocus(self: *Header) *Focus {
        return self.scroll.getFocus();
    }

    pub fn getSelectedIndex(self: Header) ?usize {
        const tab = self.selectedTab() orelse return null;
        return self.tab_ids.values()[tab];
    }

    // the focused tab, or the one focus last left behind
    fn selectedTab(self: Header) ?usize {
        return self.currentTabIndex() orelse self.selected_tab;
    }

    fn currentTabIndex(self: Header) ?usize {
        const child_id = self.scroll.row().focus.child_id orelse return null;
        return self.tab_ids.getIndex(child_id);
    }
};

// the selected thread's scrollable contents, shared by repo and fork views
// the assignee row's form action, which also identifies the row
const assign_suffix = "/assign";

// an input that assigns on enter, in a form of its own
fn appendAssigneeRow(allocator: std.mem.Allocator, box: *wgt.Box(Widget), session: *ui.Session, thread_url: []const u8) !void {
    const pa = session.page_arena.allocator();
    var row = try wgt.Box(Widget).init(allocator, .{ .border = null, .direction = .horiz });
    errdefer row.deinit(allocator);
    row.getFocus().kind = .{ .custom = try pa.print("form:{s}" ++ assign_suffix, .{thread_url}) };

    var text_input = try wgt.TextInput.init(allocator, .{ .name = "assignee", .visible_width = 30, .round_corners = true, .render_content = session.is_terminal });
    errdefer text_input.deinit(allocator);
    text_input.getFocus().mode = .all;
    if (session.formFeedback(.assignment)) |saved| try text_input.setContent(allocator, saved.text);
    row.getFocus().child_id = text_input.getFocus().id;
    try row.children.put(allocator, text_input.getFocus().id, .{ .widget = .{ .text_input = text_input }, .rect = null, .min_size = .{ .width = null, .height = 3 } });

    try box.children.put(allocator, row.getFocus().id, .{ .widget = .{ .box = row }, .rect = null, .min_size = null });
}

const unassign_suffix = "/unassign";
const assignee_seg = "/assignee:";

// one row per assignee: its name or email, linking to the issues assigned to
// it, and for an editor a ✕ that unassigns
fn appendAssignedRows(
    allocator: std.mem.Allocator,
    box: *wgt.Box(Widget),
    session: *ui.Session,
    thread_url: []const u8,
    assignees: []const ui.Assignee,
    links: []const []const u8,
    can_modify: bool,
) !void {
    const pa = session.page_arena.allocator();
    for (assignees, links) |assignee, link| {
        var row = try wgt.Box(Widget).init(allocator, .{ .border = null, .direction = .horiz });
        errdefer row.deinit(allocator);

        var tb = try wgt.TextBox.init(allocator, assignee.display(), .{ .border = .single, .round_corners = true, .wrap_kind = .none, .top_label = .{ .text = " assigned " } });
        errdefer tb.deinit(allocator);
        tb.getFocus().mode = .all;
        tb.getFocus().kind = .{ .custom = link };
        try row.children.put(allocator, tb.getFocus().id, .{ .widget = .{ .text_box = tb }, .rect = null, .min_size = null });

        if (can_modify) {
            const action = try pa.print("{s}" ++ assignee_seg ++ "{s}" ++ unassign_suffix, .{ thread_url, try ui.urlEncodeRef(pa, assignee.email) });
            // the web renders a submit button only inside a form
            row.getFocus().kind = .{ .custom = try pa.print("form:{s}", .{action}) };
            var remove = try wgt.TextBox.init(allocator, "✕", .{ .border = .single, .round_corners = true, .wrap_kind = .none });
            errdefer remove.deinit(allocator);
            remove.getFocus().mode = .all;
            remove.getFocus().kind = .{ .custom = try pa.print("{s}{s}", .{ ui.submit_action_prefix, action }) };
            try row.children.put(allocator, remove.getFocus().id, .{ .widget = .{ .text_box = remove }, .rect = null, .min_size = .{ .width = 3, .height = null } });
        }

        row.getFocus().child_id = row.children.keys()[0];
        try box.children.put(allocator, row.getFocus().id, .{ .widget = .{ .box = row }, .rect = null, .min_size = null });
    }
}

// the url-encoded email an assignee row's ✕ unassigns
fn unassignEmail(row: *wgt.Box(Widget)) ?[]const u8 {
    if (row.children.count() < 2) return null;
    const action = switch (row.children.values()[1].widget.getFocus().kind) {
        .custom => |custom| custom,
        else => return null,
    };
    if (!std.mem.startsWith(u8, action, ui.submit_action_prefix) or !std.mem.endsWith(u8, action, unassign_suffix)) return null;
    const at = std.mem.lastIndexOf(u8, action, assignee_seg) orelse return null;
    return action[at + assignee_seg.len .. action.len - unassign_suffix.len];
}

// whether `row` is the assignee row
fn isAssigneeRow(row: *wgt.Box(Widget)) bool {
    const action = switch (row.getFocus().kind) {
        .custom => |custom| custom,
        else => return false,
    };
    return std.mem.startsWith(u8, action, "form:") and std.mem.endsWith(u8, action, assign_suffix);
}

// label the row's input for this frame and register it for the web form
// handling
fn buildAssigneeRow(row: *wgt.Box(Widget), session: *ui.Session, root_focus: *Focus) !void {
    const text_input = &row.children.values()[0].widget.text_input;
    const local = session.data.host_kind == .local;
    const failure = if (session.formFeedback(.assignment)) |saved| saved.failure else null;
    text_input.options.top_label.text = if (failure) |value| switch (value) {
        .not_found => " assign by name or email (not found) ",
        .not_an_email => if (local) " assign by email (not an email) " else " assign by name or email (not an email) ",
        .already_assigned => if (local) " assign by email (already assigned) " else " assign by name or email (already assigned) ",
    } else if (local) " assign by email " else " assign by name or email ";
    text_input.options.bottom_label.text = if (root_focus.grandchild_id == text_input.getFocus().id) " press enter " else "";
    try session.text_inputs.put(session.arena.allocator(), text_input.getFocus().id, text_input);
}

pub fn Detail(comptime kind: evt.EventKind, comptime Data: type) type {
    const Entry = Data.Entry;
    const Event = Data.Event;
    const Status = Data.Status;
    const has_status = @hasField(Event, "status");
    const supports_conflicts = Event.merge_policy == .field_conflicts;
    const supports_drafts = @hasField(Data, "drafts");
    const supports_forks = @hasField(Entry, "fork_exists");
    const supports_merge = @hasDecl(Data, "mergeRoute");
    return struct {
        const This = @This();
        const thread_name = Data.thread_name;

        pub const Exit = enum { none, list, header };
        // `actions` shows the tool row's buttons that change the thread, right of its links
        pub const Options = struct { actions: bool = true };

        scroll: wgt.Scroll(Widget),
        data: *const Data,
        session: *ui.Session,
        entry: ?Entry,
        title_id: ?usize,
        description_id: ?usize,
        author_id: ?usize,
        actions: bool,
        exit: Exit,

        const tool_row_index: usize = 0;

        pub fn init(allocator: std.mem.Allocator, data: *const Data, session: *ui.Session, entry: ?Entry, options: Options) !This {
            var content = try wgt.Box(Widget).init(allocator, .{ .border = null, .direction = .vert });
            errdefer content.deinit(allocator);
            var detail_scroll = try wgt.Scroll(Widget).init(allocator, .{ .box = content }, .{ .direction = .vert, .web_native = !session.is_terminal, .fill = true });
            errdefer detail_scroll.deinit(allocator);

            var self: This = .{
                .scroll = detail_scroll,
                .data = data,
                .session = session,
                .entry = null,
                .title_id = null,
                .description_id = null,
                .author_id = null,
                .actions = options.actions,
                .exit = .none,
            };
            if (entry) |value| try self.setEntry(allocator, value);
            return self;
        }

        pub fn deinit(self: *This, allocator: std.mem.Allocator) void {
            self.scroll.deinit(allocator);
        }

        pub fn build(self: *This, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
            self.clearGrid();
            if (kind == .issue) {
                for (self.inner().children.values()) |*child| switch (child.widget) {
                    .box => |*row| if (isAssigneeRow(row)) try buildAssigneeRow(row, self.session, root_focus),
                    else => {},
                };
            }
            try self.scroll.build(allocator, constraint, root_focus);
        }

        pub fn input(self: *This, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
            _ = try self.inputWithExit(allocator, key, root_focus);
        }

        pub fn clearGrid(self: *This) void {
            self.scroll.clearGrid();
        }

        pub fn getGrid(self: This) ?Grid {
            return self.scroll.getGrid();
        }

        pub fn getFocus(self: *This) *Focus {
            return self.scroll.getFocus();
        }

        fn inner(self: *This) *wgt.Box(Widget) {
            return &self.scroll.child.box;
        }

        fn toolRow(self: *This) *wgt.Box(Widget) {
            return self.inner().children.values()[tool_row_index].widget.header_scroll.row();
        }

        fn entryConflicted(entry: Entry) bool {
            return if (supports_conflicts) entry.conflicted else false;
        }

        fn entryStatus(entry: Entry) Status {
            if (comptime has_status) return Data.statusKind(entry.record.event);
            return @fromBackingInt(@intCast(0));
        }

        fn entryDraft(entry: Entry) bool {
            return if (supports_drafts) entry.draft else false;
        }

        const StatusChange = struct {
            action: []const u8,
            status: Status,
        };

        fn statusChange(status: Status) ?StatusChange {
            const name = @tagName(status);
            if (std.mem.eql(u8, name, "open")) return .{
                .action = "close",
                .status = std.meta.stringToEnum(Status, "closed") orelse return null,
            };
            if (std.mem.eql(u8, name, "closed")) return .{
                .action = "open",
                .status = std.meta.stringToEnum(Status, "open") orelse return null,
            };
            return null;
        }

        fn listRoute(identity: []const u8, status: Status, selected: []const u8) ?ui.RoutablePage {
            return Data.listRoute(identity, status, selected);
        }

        fn draftsRoute(identity: []const u8) ?ui.RoutablePage {
            return if (supports_drafts) Data.draftsRoute(identity) else null;
        }

        fn publishRoute(identity: []const u8, selected: []const u8) ?ui.RoutablePage {
            return if (supports_drafts) Data.publishRoute(identity, selected) else null;
        }

        fn mergeRoute(identity: []const u8, selected: []const u8) ?ui.RoutablePage {
            return if (supports_merge) Data.mergeRoute(identity, selected) else null;
        }

        fn resolveRoute(identity: []const u8, selected: []const u8, picks: []const u8) ?ui.RoutablePage {
            return if (supports_conflicts) Data.resolveRoute(identity, selected, picks) else null;
        }

        // a list link keeps the search the page carries
        fn listLink(page_arena: *std.heap.ArenaAllocator, identity: []const u8, status: Status, id: []const u8, search: []const u8) ![]const u8 {
            var route = listRoute(identity, status, id) orelse return error.RouteTooLong;
            if (search.len != 0) route = route.withSearch(search) orelse return error.RouteTooLong;
            return page_arena.allocator().print("a:{s}", .{try route.toUrl(page_arena)});
        }

        fn addToolButton(allocator: std.mem.Allocator, row: *wgt.Box(Widget), label: []const u8, bottom_label: []const u8, action: []const u8) !void {
            var button = try wgt.TextBox.init(allocator, label, .{ .border = .single, .round_corners = true, .wrap_kind = .none, .bottom_label = .{ .text = bottom_label } });
            errdefer button.deinit(allocator);
            button.getFocus().mode = .all;
            button.getFocus().kind = .{ .custom = action };
            try row.children.put(allocator, button.getFocus().id, .{ .widget = .{ .text_box = button }, .rect = null, .min_size = .{ .width = @max(try xitui.width.displayWidth(label), try xitui.width.displayWidth(bottom_label)) + 2, .height = null } });
        }

        pub fn setEntry(self: *This, allocator: std.mem.Allocator, entry: Entry) !void {
            const inner_box = self.inner();
            const description_page = self.data.description_page and std.mem.eql(u8, entry.id, self.data.selected_id);
            const comment_page = if (std.mem.eql(u8, entry.id, self.data.selected_id)) self.data.comment_page else null;

            for (inner_box.children.values()) |*child| child.widget.deinit(allocator);
            inner_box.children.clearAndFree(allocator);
            inner_box.getFocus().child_id = null;
            self.entry = entry;
            self.title_id = null;
            self.author_id = null;

            {
                var tool_row = try widget.HeaderScroll.init(allocator, self.session);
                errdefer tool_row.deinit(allocator);
                try inner_box.children.put(allocator, tool_row.getFocus().id, .{ .widget = .{ .header_scroll = tool_row }, .rect = null, .min_size = null });
            }
            if (!description_page and comment_page == null) tools: {
                const row = self.toolRow();
                const pa = self.session.page_arena.allocator();

                if (supports_forks and self.session.data.current_page.parent() == .fork) {
                    // the fork page's own tabs show the diff and commits
                    const route = ui.RoutablePage.repoPatchesRoute(self.data.identity, .open, entry.id) orelse return error.RouteTooLong;
                    try addToolButton(allocator, row, "view on target repo", "", try pa.print("a:{s}", .{try route.toUrl(self.session.page_arena)}));
                } else if (supports_forks) {
                    if (try Data.diffRoute(self.data.identity, entry)) |route| {
                        try addToolButton(allocator, row, "view diff", "", try pa.print("a:{s}", .{try route.toUrl(self.session.page_arena)}));
                    }
                    if (try Data.commitsRoute(self.data.identity, entry)) |route| {
                        const label = if (entry.commit_count) |count| try pa.print("view commits ({d})", .{count}) else "view commits";
                        try addToolButton(allocator, row, label, "", try pa.print("a:{s}", .{try route.toUrl(self.session.page_arena)}));
                    }
                }

                {
                    var spacer = try Spacer.init(allocator);
                    errdefer spacer.deinit(allocator);
                    try row.children.put(allocator, spacer.getFocus().id, .{ .widget = .{ .spacer = spacer }, .rect = null, .min_size = null });
                }

                if (!self.actions) break :tools;

                if (comptime supports_merge) {
                    if (Data.canMerge(entry, self.session)) {
                        const route = mergeRoute(self.data.identity, entry.id) orelse return error.RouteTooLong;
                        try addToolButton(allocator, row, "merge", mergeBottomLabel(entry.mergeability.status()), try pa.print("a:{s}", .{try route.toUrl(self.session.page_arena)}));
                    }
                }

                if (supports_drafts and entryDraft(entry)) {
                    const route = publishRoute(self.data.identity, entry.id) orelse return error.RouteTooLong;
                    try addToolButton(allocator, row, "publish", "", try pa.print("a:{s}", .{try route.toUrl(self.session.page_arena)}));
                    const edit_route = ui.RoutablePage.repoThreadEditRoute(kind, self.data.identity, entry.id) orelse return error.RouteTooLong;
                    try addToolButton(allocator, row, "edit", "", try pa.print("a:{s}", .{try edit_route.toUrl(self.session.page_arena)}));
                    const remove_route = ui.RoutablePage.repoThreadRemoveRoute(kind, self.data.identity, entry.id, "", "") orelse return error.RouteTooLong;
                    try addToolButton(allocator, row, "✕", "", try pa.print("a:{s}", .{try remove_route.toUrl(self.session.page_arena)}));
                } else {
                    if (!self.session.is_terminal and !entryConflicted(entry)) {
                        const label = "add attachment";
                        const action = if (self.data.identity.len == 0)
                            try pa.print("{s}/{s}:{s}/attach", .{ ui.file_input_prefix, @tagName(kind), entry.id })
                        else
                            try pa.print("{s}/{s}/{s}:{s}/attach", .{ ui.file_input_prefix, self.data.identity, @tagName(kind), entry.id });
                        try addToolButton(allocator, row, label, "", action);
                    }

                    const conflicted = supports_conflicts and entryConflicted(entry);
                    if (conflicted) {
                        const route = resolveRoute(self.data.identity, entry.id, "") orelse return error.RouteTooLong;
                        try addToolButton(allocator, row, "resolve", " conflicts ", try pa.print("a:{s}", .{try route.toUrl(self.session.page_arena)}));
                    } else if (has_status) {
                        if (statusChange(entryStatus(entry))) |change| {
                            const route = ui.RoutablePage.repoThreadCommentsRoute(kind, self.data.identity, entry.id, 0) orelse return error.RouteTooLong;
                            row.getFocus().kind = .{ .custom = try pa.print("form:{s}/{s}", .{ try route.toUrl(self.session.page_arena), change.action }) };
                            try addToolButton(allocator, row, change.action, "", "submit");
                        }
                    }

                    if (entry.notify_action) |mode| {
                        const route = ui.RoutablePage.repoThreadCommentsRoute(kind, self.data.identity, entry.id, 0) orelse return error.RouteTooLong;
                        const action = try pa.print("{s}/{s}", .{ try route.toUrl(self.session.page_arena), @tagName(mode) });
                        // a status change already made the row a form, which the button's own action overrides
                        if (row.getFocus().kind != .custom) row.getFocus().kind = .{ .custom = try pa.print("form:{s}", .{action}) };
                        const label = switch (mode) {
                            .subscribe => "subscribe to",
                            .mute => "mute",
                        };
                        try addToolButton(allocator, row, label, " notifications ", try pa.print("{s}{s}", .{ ui.submit_action_prefix, action }));
                    }

                    if (!conflicted) {
                        const route = ui.RoutablePage.repoThreadEditRoute(kind, self.data.identity, entry.id) orelse return error.RouteTooLong;
                        try addToolButton(allocator, row, "edit", "", try pa.print("a:{s}", .{try route.toUrl(self.session.page_arena)}));
                    }

                    const route = ui.RoutablePage.repoThreadRemoveRoute(kind, self.data.identity, entry.id, "", "") orelse return error.RouteTooLong;
                    try addToolButton(allocator, row, "✕", "", try pa.print("a:{s}", .{try route.toUrl(self.session.page_arena)}));
                }
            }

            if (supports_drafts and !description_page and comment_page == null)
                try self.data.appendDetails(allocator, inner_box, self.session, entry);

            if (comment_page) |comment_view| {
                var back_label_buf: ["← back to ".len + thread_name.len]u8 = undefined;
                const back_label = try std.fmt.bufPrint(&back_label_buf, "← back to {s}", .{thread_name});
                var back = try Comment.linkBox(allocator, self.session, back_label, ui.RoutablePage.repoThreadCommentsRoute(kind, self.data.identity, entry.id, 0) orelse return error.RouteTooLong);
                errdefer back.deinit(allocator);
                try inner_box.children.put(allocator, back.getFocus().id, .{ .widget = .{ .text_box = back }, .rect = null, .min_size = null });

                try Comment.appendComment(allocator, inner_box, self.session, self.data.identity, kind, self.data.viewer != null, comment_view.selected);
                try Comment.appendCount(allocator, inner_box, comment_view.replies.count, "reply", "replies");
                for (comment_view.replies.comments) |comment| try Comment.appendComment(allocator, inner_box, self.session, self.data.identity, kind, self.data.viewer != null, comment);
                try Comment.appendWindowNav(allocator, inner_box, self.session, self.data.identity, kind, &comment_view.selected.comment.event.thread_id, &comment_view.selected.id, comment_view.replies);

                var spacer = try Spacer.init(allocator);
                errdefer spacer.deinit(allocator);
                try inner_box.children.put(allocator, spacer.getFocus().id, .{ .widget = .{ .spacer = spacer }, .rect = null, .min_size = null });

                inner_box.getFocus().child_id = inner_box.children.keys()[tool_row_index + 1];
                self.resetScroll();
                return;
            }

            if (description_page) {
                var back_label_buf: ["← back to ".len + thread_name.len]u8 = undefined;
                const back_label = try std.fmt.bufPrint(&back_label_buf, "← back to {s}", .{thread_name});
                var text_box = try wgt.TextBox.init(allocator, back_label, .{ .border = .single, .round_corners = true, .wrap_kind = .none });
                errdefer text_box.deinit(allocator);
                text_box.getFocus().mode = .all;
                text_box.getFocus().kind = .{ .custom = try listLink(self.session.page_arena, self.data.identity, entryStatus(entry), entry.id, self.data.search orelse "") };
                try inner_box.children.put(allocator, text_box.getFocus().id, .{ .widget = .{ .text_box = text_box }, .rect = null, .min_size = null });
                self.title_id = text_box.getFocus().id;
            } else {
                var title = try wgt.TextBox.initSpans(allocator, &.{.{ .text = entry.record.event.title, .style = .{ .bold = true } }}, .{ .border = .single, .round_corners = true, .wrap_kind = .word, .top_label = .{ .text = " title " } });
                errdefer title.deinit(allocator);
                title.getFocus().mode = .all;
                try inner_box.children.put(allocator, title.getFocus().id, .{ .widget = .{ .text_box = title }, .rect = null, .min_size = null });
                self.title_id = title.getFocus().id;

                {
                    var row = try wgt.Box(Widget).init(allocator, .{ .border = null, .direction = .horiz });
                    errdefer row.deinit(allocator);
                    var author = try ui.authorBox(allocator, self.session.page_arena, entry.author);
                    errdefer author.deinit(allocator);
                    try row.children.put(allocator, author.getFocus().id, .{ .widget = .{ .text_box = author }, .rect = null, .min_size = null });
                    const timestamp = try ui.timestamp.format(self.session.page_arena.allocator(), std.math.cast(i64, entry.record.created_timestamp) orelse -1, try self.session.nowSeconds());
                    var time = try wgt.TextBox.init(allocator, timestamp.relative, .{ .border = .single, .round_corners = true, .wrap_kind = .none, .bottom_label = .{ .text = timestamp.exact } });
                    errdefer time.deinit(allocator);
                    time.getFocus().mode = .all;
                    try row.children.put(allocator, time.getFocus().id, .{ .widget = .{ .text_box = time }, .rect = null, .min_size = null });
                    row.getFocus().child_id = author.getFocus().id;
                    self.author_id = row.getFocus().id;
                    try inner_box.children.put(allocator, row.getFocus().id, .{ .widget = .{ .box = row }, .rect = null, .min_size = null });
                }

                var items: std.ArrayList(WordFlow.Item) = .empty;
                defer items.deinit(allocator);
                var label_iter = Event.labelIterator(entry.record.event.labels);
                while (label_iter.next()) |label| {
                    if (label.len == 0) continue;
                    const search = try srch_thrd.withFilter(self.session.page_arena.allocator(), self.data.search orelse "", srch_thrd.label_prefix, label);
                    try items.append(allocator, .{ .text = label, .link = try listLink(self.session.page_arena, self.data.identity, entryStatus(entry), "", search), .top_label = " label " });
                }
                if (items.items.len > 0) {
                    var labels = try WordFlow.init(allocator);
                    errdefer labels.deinit(allocator);
                    try labels.setItems(allocator, items.items);
                    try inner_box.children.put(allocator, labels.getFocus().id, .{ .widget = .{ .word_flow = labels }, .rect = null, .min_size = null });
                }
            }

            if (kind == .issue) {
                const pa = self.session.page_arena.allocator();
                const parent_route = ui.RoutablePage.repoThreadCommentsRoute(kind, self.data.identity, entry.id, 0) orelse return error.RouteTooLong;
                const thread_url = try parent_route.toUrl(self.session.page_arena);
                if (entry.can_modify) try appendAssigneeRow(allocator, inner_box, self.session, thread_url);
                // every viewer gets each assignee as a link to the issues assigned to it
                const links = try pa.alloc([]const u8, entry.assignees.len);
                for (links, entry.assignees) |*link, assignee| {
                    const search = try srch_thrd.withFilter(pa, self.data.search orelse "", srch_thrd.assignee_prefix, assignee.display());
                    link.* = try listLink(self.session.page_arena, self.data.identity, entryStatus(entry), "", search);
                }
                try appendAssignedRows(allocator, inner_box, self.session, thread_url, entry.assignees, links, entry.can_modify);
            }

            const whole = entry.record.event.description;
            const preview_end = if (description_page) null else ui.detailPreviewEnd(whole);
            const shown = if (preview_end) |end|
                std.mem.trimEnd(u8, whole[0..end], " \t\r\n")
            else if (whole.len == 0)
                "(no description)"
            else
                whole;
            var description = try Markdown.Frame.init(allocator, self.session, shown, " description ", if (preview_end != null) " click or press enter to see more " else "");
            errdefer description.deinit(allocator);
            if (preview_end != null) {
                const route = ui.RoutablePage.repoThreadDescriptionRoute(kind, self.data.identity, entry.id) orelse return error.RouteTooLong;
                description.body().kind = .{ .custom = try self.session.page_arena.allocator().print("a:{s}", .{try route.toUrl(self.session.page_arena)}) };
            }
            try inner_box.children.put(allocator, description.getFocus().id, .{ .widget = .{ .markdown_frame = description }, .rect = null, .min_size = null });
            self.description_id = description.getFocus().id;

            if (!supports_drafts or !entryDraft(entry)) {
                const parent_route = ui.RoutablePage.repoThreadCommentsRoute(kind, self.data.identity, entry.id, 0) orelse return error.RouteTooLong;
                const parent_url = try parent_route.toUrl(self.session.page_arena);
                try Attachment.appendRows(allocator, inner_box, self.session, self.data.identity, parent_url, entry.attachments);

                if (!description_page) {
                    if (self.data.viewer != null) {
                        var reply = try Comment.linkBox(allocator, self.session, "new comment", ui.RoutablePage.repoThreadCommentNewRoute(kind, self.data.identity, entry.id, "") orelse return error.RouteTooLong);
                        errdefer reply.deinit(allocator);
                        try inner_box.children.put(allocator, reply.getFocus().id, .{ .widget = .{ .text_box = reply }, .rect = null, .min_size = null });
                    }

                    try Comment.appendCount(allocator, inner_box, entry.comments.count, "comment", "comments");
                    for (entry.comments.comments) |comment| try Comment.appendComment(allocator, inner_box, self.session, self.data.identity, kind, self.data.viewer != null, comment);
                    try Comment.appendWindowNav(allocator, inner_box, self.session, self.data.identity, kind, entry.id, null, entry.comments);
                }
            }

            if (!description_page) {
                var spacer = try Spacer.init(allocator);
                errdefer spacer.deinit(allocator);
                try inner_box.children.put(allocator, spacer.getFocus().id, .{ .widget = .{ .spacer = spacer }, .rect = null, .min_size = null });
            }

            _ = self.focusFirst(null);
            self.resetScroll();
        }

        fn resetScroll(self: *This) void {
            const detail_scroll = &self.scroll;
            detail_scroll.x = 0;
            detail_scroll.y = 0;
            detail_scroll.getFocus().version +%= 1;
        }

        pub fn inputWithExit(self: *This, allocator: std.mem.Allocator, raw_key: Key, root_focus: *Focus) !Exit {
            self.exit = .none;
            const key: Key = switch (raw_key) {
                .scroll_up => .arrow_up,
                .scroll_down => .arrow_down,
                else => raw_key,
            };

            // a focused assignee input keeps its editing keys
            if (key == .home or key == .end) if (self.focusedAssigneeInput(root_focus)) |text_input| {
                try text_input.input(allocator, key, root_focus);
                return self.exit;
            };

            switch (key) {
                .page_up => self.pageDetail(root_focus, -10),
                .page_down => self.pageDetail(root_focus, 10),
                .home => self.jump(root_focus, false),
                .end => self.jump(root_focus, true),
                // tab steps between the links of a focused description or
                // comment; the web leaves it to the browser
                .tab, .back_tab => if (self.session.is_terminal) if (self.focusedChild(root_focus)) |index| if (self.focusedFrame(index)) |frame| {
                    try frame.frame.stepLink(allocator, root_focus, &self.scroll, frame.x, frame.y, key == .tab);
                },
                else => {
                    const entry = self.entry orelse return self.exit;
                    if (self.data.comment_page != null and std.mem.eql(u8, entry.id, self.data.selected_id)) {
                        self.commentInput(key, root_focus);
                    } else if (self.toolRowFocused(root_focus)) {
                        try self.toolRowInput(allocator, key, root_focus);
                    } else {
                        try self.childInput(allocator, key, root_focus);
                    }
                },
            }
            return self.exit;
        }

        // the assignee row's input, when it holds focus
        fn focusedAssigneeInput(self: *This, root_focus: *Focus) ?*wgt.TextInput {
            const child_index = self.focusedChild(root_focus) orelse return null;
            const child = &self.inner().children.values()[child_index].widget;
            if (child.* != .box or !isAssigneeRow(&child.box)) return null;
            const text_input = &child.box.children.values()[0].widget.text_input;
            return if (root_focus.grandchild_id == text_input.getFocus().id) text_input else null;
        }

        fn childInput(self: *This, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
            const child_index = self.focusedChild(root_focus) orelse return;
            const inner_box = self.inner();
            const child_id = inner_box.children.keys()[child_index];
            const row_widget = &inner_box.children.values()[child_index].widget;
            // past the tool row, a scrolling row holds a patch's copyable text
            const child = if (row_widget.* == .header_scroll) &row_widget.header_scroll.row().children.values()[0].widget else row_widget;

            if (child_id == self.title_id) {
                switch (key) {
                    .arrow_left => self.exit = .list,
                    .arrow_up => if (!self.moveVertical(root_focus, false)) {
                        self.exit = .header;
                    },
                    .arrow_down => _ = self.moveVertical(root_focus, true),
                    else => {},
                }
                return;
            }
            if (child_id == self.author_id) {
                switch (key) {
                    .arrow_left => if (!self.moveHorizontal(root_focus, false)) {
                        self.exit = .list;
                    },
                    .arrow_right => _ = self.moveHorizontal(root_focus, true),
                    .arrow_up => _ = self.moveVertical(root_focus, false),
                    .arrow_down => _ = self.moveVertical(root_focus, true),
                    else => {},
                }
                return;
            }
            // a code block in a description or comment body takes enter and clicks
            if (self.focusedFrame(child_index)) |frame| try frame.frame.input(allocator, key, root_focus);
            if (child_id == self.description_id) {
                self.descriptionInput(key, root_focus);
                return;
            }

            switch (child.*) {
                .word_flow => |*labels| self.labelsInput(child_index, labels, key, root_focus),
                .copyable_text => |*copyable| switch (key) {
                    .arrow_up => if (!self.moveVertical(root_focus, false)) {
                        self.exit = .header;
                    },
                    .arrow_down => _ = self.moveVertical(root_focus, true),
                    .arrow_left => if (copyable.selected == 0) {
                        self.exit = .list;
                    } else try copyable.input(allocator, key, root_focus),
                    else => try copyable.input(allocator, key, root_focus),
                },
                .box => |*row| if (isAssigneeRow(row)) {
                    try self.assigneeInput(allocator, row, key, root_focus);
                } else if (Attachment.isRow(row)) {
                    _ = self.removableRowInput(row, key, root_focus);
                } else if (unassignEmail(row)) |encoded| {
                    if (self.removableRowInput(row, key, root_focus)) try self.unassign(allocator, std.Uri.percentDecodeInPlace(try self.session.page_arena.allocator().dupe(u8, encoded)));
                } else self.commentInput(key, root_focus),
                else => self.commentInput(key, root_focus),
            }
        }

        fn toolRowInput(self: *This, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
            const row = self.toolRow();
            const child_id = row.getFocus().child_id orelse return;
            const cur = row.children.getIndex(child_id) orelse return;
            const action: []const u8 = switch (row.children.values()[cur].widget.getFocus().kind) {
                .custom => |custom| custom,
                else => "",
            };
            const on_primary = std.mem.eql(u8, action, "submit");
            // the notify button is the row's only one with its own action
            const on_notify = std.mem.startsWith(u8, action, ui.submit_action_prefix);
            switch (key) {
                .arrow_left => {
                    var previous = cur;
                    while (previous > 0) {
                        previous -= 1;
                        if (row.children.values()[previous].widget.getFocus().mode != .all) continue;
                        root_focus.setFocus(row.children.keys()[previous]);
                        return;
                    }
                    self.exit = .list;
                },
                .arrow_right => {
                    var next = cur + 1;
                    while (next < row.children.count()) : (next += 1) {
                        if (row.children.values()[next].widget.getFocus().mode != .all) continue;
                        root_focus.setFocus(row.children.keys()[next]);
                        return;
                    }
                },
                .arrow_up => self.exit = .header,
                .arrow_down => _ = self.moveVertical(root_focus, true),
                .enter => if (on_primary) {
                    try self.primaryAction(allocator);
                } else if (on_notify) try self.changeNotify(allocator),
                .mouse => |mouse| if (inp.leftClickOn(root_focus, child_id, mouse)) {
                    if (on_primary) {
                        try self.primaryAction(allocator);
                    } else if (on_notify) try self.changeNotify(allocator);
                },
                else => {},
            }
        }

        fn primaryAction(self: *This, allocator: std.mem.Allocator) !void {
            try self.toggleStatus(allocator);
        }

        fn descriptionInput(self: *This, key: Key, root_focus: *Focus) void {
            switch (key) {
                .arrow_left => self.exit = .list,
                .arrow_up => _ = self.moveVertical(root_focus, false),
                .arrow_down => _ = self.moveVertical(root_focus, true),
                else => {},
            }
        }

        fn commentInput(self: *This, key: Key, root_focus: *Focus) void {
            switch (key) {
                .arrow_left => if (!self.moveHorizontal(root_focus, false)) {
                    self.exit = .list;
                },
                .arrow_right => _ = self.moveHorizontal(root_focus, true),
                .arrow_up => _ = self.moveVertical(root_focus, false),
                .arrow_down => _ = self.moveVertical(root_focus, true),
                else => {},
            }
        }

        fn pageDetail(self: *This, root_focus: *Focus, delta: isize) void {
            if (!self.session.is_terminal) return;
            const detail_scroll = &self.scroll;
            detail_scroll.y += delta;
            detail_scroll.clampToContent();
            self.focusVisible(root_focus, delta > 0);
        }

        fn jump(self: *This, root_focus: *Focus, to_end: bool) void {
            if (self.session.is_terminal) {
                const detail_scroll = &self.scroll;
                detail_scroll.y = if (to_end) std.math.maxInt(isize) else 0;
                detail_scroll.clampToContent();
                self.focusVisible(root_focus, to_end);
            } else {
                const focus = self.inner().getFocus();
                var chosen: ?usize = null;
                for (focus.children.keys(), focus.children.values()) |id, child| {
                    if (child.focus.mode != .all) continue;
                    chosen = id;
                    if (!to_end) break;
                }
                if (chosen) |id| root_focus.setFocus(id);
            }
        }

        fn rectVisible(self: *This, rect: layout.IRect) bool {
            const detail_scroll = &self.scroll;
            const viewport = detail_scroll.viewport orelse return false;
            const top = detail_scroll.y;
            const bottom = top + @as(isize, @intCast(viewport.height));
            return rect.y + @as(isize, @intCast(rect.size.height)) > top and rect.y < bottom;
        }

        fn focusVisible(self: *This, root_focus: *Focus, last: bool) void {
            const inner_box = self.inner();
            var offset: usize = 0;
            while (offset < inner_box.children.count()) : (offset += 1) {
                const child_index = if (last) inner_box.children.count() - 1 - offset else offset;
                if (self.focusVisibleChild(child_index, root_focus, last)) return;
            }
        }

        fn focusVisibleChild(self: *This, child_index: usize, root_focus: *Focus, last: bool) bool {
            const inner_box = self.inner();
            const child = &inner_box.children.values()[child_index];
            const child_rect = child.rect orelse return false;
            var chosen: ?usize = null;
            if (child.widget.getFocus().mode == .all and self.rectVisible(child_rect)) {
                const id = inner_box.children.keys()[child_index];
                chosen = id;
                if (!last) {
                    root_focus.setFocus(id);
                    return true;
                }
            }

            for (child.widget.getFocus().children.keys(), child.widget.getFocus().children.values()) |id, focus_child| {
                if (focus_child.focus.mode != .all) continue;
                const rect: layout.IRect = .{
                    .x = child_rect.x + @as(isize, @intCast(focus_child.rect.x)),
                    .y = child_rect.y + @as(isize, @intCast(focus_child.rect.y)),
                    .size = focus_child.rect.size,
                };
                if (!self.rectVisible(rect)) continue;
                chosen = id;
                if (!last) break;
            }
            if (chosen) |id| {
                root_focus.setFocus(id);
                return true;
            }
            return false;
        }

        // the markdown frame focused in child `child_index`, placed in the scroll's
        // content
        fn focusedFrame(self: *This, child_index: usize) ?struct { frame: *Markdown.Frame, x: isize, y: isize } {
            const child = &self.inner().children.values()[child_index];
            const rect = child.rect orelse return null;
            switch (child.widget) {
                .markdown_frame => |*frame| return .{ .frame = frame, .x = rect.x, .y = rect.y },
                .repo_comment => |*comment| {
                    if (!comment.bodyFocused()) return null;
                    const row = comment.rowRect(true) orelse return null;
                    return .{ .frame = comment.body(), .x = rect.x + row.x, .y = rect.y + row.y };
                },
                else => return null,
            }
        }

        fn focusedChild(self: *This, root_focus: *Focus) ?usize {
            const inner_box = self.inner();
            var id = root_focus.grandchild_id orelse return null;
            while (inner_box.getFocus().children.get(id)) |child| {
                if (child.parent_id == inner_box.getFocus().id) return inner_box.children.getIndex(id);
                id = child.parent_id;
            }
            return null;
        }

        fn childFocusable(self: *This, child_index: usize) bool {
            const focus = self.inner().children.values()[child_index].widget.getFocus();
            if (focus.mode == .all) return true;
            for (focus.children.values()) |item| {
                if (item.focus.mode == .all) return true;
            }
            return false;
        }

        // focus child `child_index`, its last part when `last`, entered from above
        // when `down`
        fn focusChild(self: *This, child_index: usize, last: bool, down: bool, root_focus: *Focus) void {
            const inner_box = self.inner();
            const child = &inner_box.children.values()[child_index];
            var rect = child.rect orelse return;
            switch (child.widget) {
                .repo_comment => |*comment| {
                    if (comment.rowRect(last)) |row_rect| {
                        rect.x += row_rect.x;
                        rect.y += row_rect.y;
                        rect.size = row_rect.size;
                    }
                    if (last) comment.focusBody(root_focus) else comment.focusMetadata(root_focus);
                },
                // a row enters on its first cell from either direction
                .box => |*box| if (box.children.count() > 0) root_focus.setFocus(box.children.keys()[0]),
                // the tool row lands on the cell it was on
                else => root_focus.setFocus(inner_box.children.keys()[child_index]),
            }
            widget.scrollToEnteredRow(&self.scroll, rect, down);
        }

        fn moveVertical(self: *This, root_focus: *Focus, down: bool) bool {
            const inner_box = self.inner();
            const current = self.focusedChild(root_focus) orelse return false;
            // a tall description or comment body is scrolled through before focus
            // leaves it
            if (self.focusedRect(current)) |rect| if (widget.scrollThroughRow(&self.scroll, rect, if (down) 1 else -1)) return true;
            if (inner_box.children.values()[current].widget == .repo_comment) {
                const comment = &inner_box.children.values()[current].widget.repo_comment;
                if (down and !comment.bodyFocused()) {
                    self.focusChild(current, true, true, root_focus);
                    return true;
                }
                if (!down and comment.bodyFocused()) {
                    self.focusChild(current, false, false, root_focus);
                    return true;
                }
            }

            var next = current;
            while (true) {
                if (down) {
                    next += 1;
                    if (next >= inner_box.children.count()) return false;
                } else {
                    if (next == 0) return false;
                    next -= 1;
                }
                if (!self.childFocusable(next)) continue;
                self.focusChild(next, !down, down, root_focus);
                return true;
            }
        }

        // the focused part of child `child_index`, in the scroll's content: a
        // comment's metadata or body row, else the whole child
        fn focusedRect(self: *This, child_index: usize) ?layout.IRect {
            const child = &self.inner().children.values()[child_index];
            var rect = child.rect orelse return null;
            if (child.widget == .repo_comment) {
                const comment = &child.widget.repo_comment;
                const row = comment.rowRect(comment.bodyFocused()) orelse return null;
                rect.x += row.x;
                rect.y += row.y;
                rect.size = row.size;
            }
            return rect;
        }

        fn moveHorizontal(self: *This, root_focus: *Focus, right: bool) bool {
            const inner_box = self.inner();
            const current = self.focusedChild(root_focus) orelse return false;
            const child = &inner_box.children.values()[current];
            if (child.widget == .repo_comment) {
                const moved = child.widget.repo_comment.moveHorizontal(root_focus, right);
                if (moved) if (child.rect) |rect| self.scroll.scrollToRect(rect);
                return moved;
            }
            const row = switch (child.widget) {
                .box => |*box| box,
                else => return false,
            };
            if (!widget.moveInRow(row, root_focus, right)) return false;
            if (child.rect) |rect| self.scroll.scrollToRect(rect);
            return true;
        }

        // the input takes typing and assigns on enter
        fn assigneeInput(self: *This, allocator: std.mem.Allocator, row: *wgt.Box(Widget), key: Key, root_focus: *Focus) !void {
            const text_input = &row.children.values()[0].widget.text_input;
            switch (key) {
                .arrow_up => _ = self.moveVertical(root_focus, false),
                .arrow_down => _ = self.moveVertical(root_focus, true),
                .arrow_left => if (text_input.cursor == 0) {
                    self.exit = .list;
                } else try text_input.input(allocator, key, root_focus),
                .enter => {
                    const text = try text_input.text(allocator);
                    defer allocator.free(text);
                    try self.assign(allocator, text);
                },
                else => try text_input.input(allocator, key, root_focus),
            }
        }

        // arrows move along a row that ends in a ✕. returns whether enter or a
        // click hit the ✕.
        fn removableRowInput(self: *This, row: *wgt.Box(Widget), key: Key, root_focus: *Focus) bool {
            const remove_id = row.children.keys()[row.children.count() - 1];
            switch (key) {
                .arrow_left => if (!self.moveHorizontal(root_focus, false)) {
                    self.exit = .list;
                },
                .arrow_right => _ = self.moveHorizontal(root_focus, true),
                .arrow_up => _ = self.moveVertical(root_focus, false),
                .arrow_down => _ = self.moveVertical(root_focus, true),
                .enter => return row.getFocus().child_id == remove_id,
                .mouse => |mouse| return inp.leftClickOn(root_focus, remove_id, mouse),
                else => {},
            }
            return false;
        }

        fn labelsInput(self: *This, child_index: usize, labels: *WordFlow, key: Key, root_focus: *Focus) void {
            const child_id = labels.focus.child_id orelse return;
            const cur = labels.indexOfFocusId(child_id) orelse return;
            const count = labels.text_boxes.items.len;
            switch (key) {
                .arrow_left => if (cur > 0) self.focusLabel(child_index, labels, root_focus, cur - 1) else {
                    self.exit = .list;
                },
                .arrow_right => if (cur + 1 < count) self.focusLabel(child_index, labels, root_focus, cur + 1),
                .arrow_up => if (labels.rowStep(cur, false)) |index| {
                    self.focusLabel(child_index, labels, root_focus, index);
                } else {
                    _ = self.moveVertical(root_focus, false);
                },
                .arrow_down => if (labels.rowStep(cur, true)) |index| {
                    self.focusLabel(child_index, labels, root_focus, index);
                } else {
                    _ = self.moveVertical(root_focus, true);
                },
                .home => self.focusLabel(child_index, labels, root_focus, 0),
                .end => self.focusLabel(child_index, labels, root_focus, count - 1),
                else => {},
            }
        }

        fn focusLabel(self: *This, child_index: usize, labels: *WordFlow, root_focus: *Focus, item: usize) void {
            root_focus.setFocus(labels.text_boxes.items[item].getFocus().id);
            if (self.session.is_terminal and item < labels.rects.items.len) {
                if (self.inner().children.values()[child_index].rect) |flow_rect| {
                    var rect = labels.rects.items[item];
                    rect.x += flow_rect.x;
                    rect.y += flow_rect.y;
                    self.scroll.scrollToRect(rect);
                }
            }
        }

        fn toolRowFocused(self: *This, root_focus: *Focus) bool {
            return self.focusedChild(root_focus) == tool_row_index;
        }

        pub fn focusFirst(self: *This, root_focus: ?*Focus) bool {
            const inner_box = self.inner();
            for (inner_box.children.values(), 0..) |*child, child_index| {
                const row: ?*wgt.Box(Widget) = switch (child.widget) {
                    .box => |*box| box,
                    // a later one holds a copyable text, which takes focus as a whole
                    .header_scroll => |*tool_row| if (child_index == tool_row_index) tool_row.row() else null,
                    else => null,
                };
                if (row) |box| {
                    for (box.children.keys(), box.children.values()) |id, *item| {
                        if (item.widget.getFocus().mode != .all) continue;
                        box.getFocus().child_id = id;
                        break;
                    } else continue;
                } else if (!self.childFocusable(child_index)) continue;
                if (root_focus) |focus|
                    self.focusChild(child_index, false, true, focus)
                else
                    inner_box.getFocus().child_id = inner_box.children.keys()[child_index];
                return true;
            }
            return false;
        }

        pub fn atTop(self: *This, root_focus: *Focus) bool {
            const focused = self.focusedChild(root_focus) orelse return false;
            for (0..self.inner().children.count()) |child_index| {
                if (!self.childFocusable(child_index)) continue;
                return focused == child_index;
            }
            return false;
        }

        fn removeEvent(self: *This, allocator: std.mem.Allocator, event_kind: evt.EventKind, id: [evt.event_id_size]u8) !void {
            if (comptime wasm) return;
            const actor = (try self.session.authorize(self.data.identity, .read, kind)) orelse return;
            const author = actor.author;

            if (comptime supports_drafts) {
                const entry = self.entry orelse return;
                if (event_kind == kind and entryDraft(entry)) {
                    try Data.removeDraft(self.session, allocator, author, &id);
                    const route = draftsRoute(self.data.identity) orelse return;
                    try self.session.navigate(route);
                    return;
                }
            }

            const io = self.session.io orelse return;
            const source = self.data.repo_source orelse return;
            if (!try source.canModify(io, allocator, actor, event_kind, &id)) return;
            const thread_id = evt.parseEventId((self.entry orelse return).id) catch return;

            switch (source.repo_kind) {
                inline else => |repo_kind| {
                    var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, source.localInitOpts());
                    defer any_repo.deinit(io, allocator);
                    switch (any_repo) {
                        inline else => |*repo| try evt.removeInThread(self.session.eventHost(), repo_kind, repo.self_repo_opts, io, allocator, repo, kind, &thread_id, event_kind, &id, author),
                    }
                },
            }

            // back to the thread, or to its list when the thread itself was removed
            const entry = self.entry orelse return;
            const route = listRoute(self.data.identity, entryStatus(entry), if (event_kind == kind) "" else entry.id) orelse return;
            try self.session.navigate(route);
        }

        // assign the typed email, or the email of the user the text names
        fn assign(self: *This, allocator: std.mem.Allocator, text: []const u8) !void {
            if (comptime wasm) return;
            const entry = self.entry orelse return;
            const io = self.session.io orelse return;
            const source = self.data.repo_source orelse return;
            const actor = (try self.session.authorize(self.data.identity, .read, kind)) orelse return;
            const thread_id = try evt.parseEventId(entry.id);
            if (!try source.canModify(io, allocator, actor, kind, &thread_id)) return;

            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const failure: ?ui.Session.FormFeedback.AssignmentFailure = blk: {
                const moment = if (self.session.data.host_kind == .local) null else self.session.haxy_moment;
                const email = switch (try ui.assigneeEmail(moment, &arena, text)) {
                    .email => |email| email,
                    .failure => |value| break :blk value,
                };
                const thread_id_hex = std.fmt.bytesToHex(thread_id, .lower);
                switch (source.repo_kind) {
                    inline else => |repo_kind| {
                        var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, source.localInitOpts());
                        defer any_repo.deinit(io, allocator);
                        switch (any_repo) {
                            inline else => |*repo| _ = evt.Assignment.create(self.session.eventHost(), repo_kind, repo.self_repo_opts, io, allocator, repo, kind, &thread_id_hex, email, actor.author) catch |err| switch (err) {
                                error.AlreadyAssigned => break :blk .already_assigned,
                                error.InvalidFields => break :blk .not_an_email,
                                else => |e| return e,
                            },
                        }
                    },
                }
                break :blk null;
            };
            if (failure) |value| {
                self.session.data.form_feedback = .{ .assignment = .{ .failure = value, .text = try self.session.arena.allocator().dupe(u8, text) } };
                return;
            }
            try self.session.navigate(ui.RoutablePage.repoThreadCommentsRoute(kind, self.data.identity, entry.id, 0) orelse return error.RouteTooLong);
        }

        fn unassign(self: *This, allocator: std.mem.Allocator, email: []const u8) !void {
            if (comptime wasm) return;
            const entry = self.entry orelse return;
            const io = self.session.io orelse return;
            const source = self.data.repo_source orelse return;
            const actor = (try self.session.authorize(self.data.identity, .read, kind)) orelse return;
            const thread_id = try evt.parseEventId(entry.id);
            if (!try source.canModify(io, allocator, actor, kind, &thread_id)) return;

            switch (source.repo_kind) {
                inline else => |repo_kind| {
                    var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, source.localInitOpts());
                    defer any_repo.deinit(io, allocator);
                    switch (any_repo) {
                        inline else => |*repo| evt.removeInThread(self.session.eventHost(), repo_kind, repo.self_repo_opts, io, allocator, repo, kind, &thread_id, .assign, &evt.Assignment.idOf(&thread_id, email), actor.author) catch |err| switch (err) {
                            // a stale button; the refresh below shows the row as it is
                            error.EventNotFound => {},
                            else => |e| return e,
                        },
                    }
                },
            }
            try self.session.navigate(ui.RoutablePage.repoThreadCommentsRoute(kind, self.data.identity, entry.id, 0) orelse return error.RouteTooLong);
        }

        // subscribe to the thread or mute it, as its button says
        fn changeNotify(self: *This, allocator: std.mem.Allocator) !void {
            if (comptime wasm) return;
            const entry = self.entry orelse return;
            const mode = entry.notify_action orelse return;
            const io = self.session.io orelse return;
            const users_path = self.session.users_path orelse return;
            const source = self.data.repo_source orelse return;
            const actor = (try self.session.authorize(self.data.identity, .read, null)) orelse return;
            // a server actor always has both ids
            const user_id = actor.user_id orelse unreachable;
            const location: evt.RepoLocation = .{
                .owner_id = actor.repo_user_id orelse unreachable,
                .repo_id = try evt.parseEventId(std.Io.Dir.path.basename(source.path)),
            };
            const thread_id = try evt.parseEventId(entry.id);
            switch (mode) {
                .subscribe => try notify.subscribe(io, allocator, users_path, &user_id, location, &thread_id, actor.author),
                .mute => try notify.mute(io, allocator, users_path, &user_id, location, &thread_id, actor.author),
            }
            try self.session.navigate(ui.RoutablePage.repoThreadCommentsRoute(kind, self.data.identity, entry.id, 0) orelse return error.RouteTooLong);
        }

        fn toggleStatus(self: *This, allocator: std.mem.Allocator) !void {
            if (comptime (!has_status or wasm)) return;
            const entry = self.entry orelse return;
            const io = self.session.io orelse return;
            const source = self.data.repo_source orelse return;
            const actor = (try self.session.authorize(self.data.identity, .read, kind)) orelse return;
            const author = actor.author;
            const status = (statusChange(entryStatus(entry)) orelse return).status;
            const id = try evt.parseEventId(entry.id);
            if (!try source.canModify(io, allocator, actor, kind, &id)) return;

            switch (source.repo_kind) {
                inline else => |repo_kind| {
                    var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, source.localInitOpts());
                    defer any_repo.deinit(io, allocator);
                    switch (any_repo) {
                        inline else => |*repo| try Event.update(self.session.eventHost(), repo_kind, repo.self_repo_opts, io, allocator, repo, &id, .{ .status = status }, author),
                    }
                },
            }

            const route = listRoute(self.data.identity, status, entry.id) orelse return;
            try self.session.navigate(route);
        }
    };
}

pub fn View(comptime kind: evt.EventKind, comptime Data: type) type {
    const Self = Data;
    const HeaderType = Data.Header;
    const Window = Data.Window;
    const Entry = Data.Entry;
    const Event = Data.Event;
    const feedback_tag: std.meta.Tag(ui.Session.FormFeedback) = switch (kind) {
        .issue => .issue,
        .patch => .patch,
        .discuss => .discussion,
        else => unreachable,
    };
    const FeedbackFailure = if (kind == .patch) ui.Session.FormFeedback.PatchFailure else ui.Session.FormFeedback.ThreadFailure;
    const Status = Data.Status;
    const has_status = @hasField(Event, "status");
    const supports_conflicts = Event.merge_policy == .field_conflicts;
    const supports_drafts = @hasField(Self, "drafts");
    const supports_merge = @hasDecl(Data, "mergeRoute");
    const FieldConflict = if (supports_conflicts) Data.FieldConflict else void;
    const ViewKind = Data.ViewKind;
    const thread_name = Data.thread_name;
    const DetailType = Data.Detail;

    return struct {
        const This = @This();
        // a vertical box: the header tabs on top, then a stack holding a
        // master-detail split (thread list + description pane) per status list,
        // plus the labels view.
        box: wgt.Box(Widget), // vert: [header_index] = tabs, [stack_index] = stack
        data: *const Self,
        session: *ui.Session,

        const header_index: usize = 0;
        const stack_index: usize = 1;
        // indices within the stack, 1:1 with the header tabs.
        const status_count = @typeInfo(Status).@"enum".field_names.len;
        const labels_view_index: usize = status_count;
        // the new-thread form, or the edit, comment, or resolve form when the page was
        // loaded at one of their urls.
        const form_view_index: usize = labels_view_index + 1;
        // the conflicts split; the tab and stack child exist only when the repo
        // has conflicted threads.
        const drafts_view_index: usize = form_view_index + 1;
        const conflict_view_index: usize = drafts_view_index + @intFromBool(supports_drafts);
        const view_count: usize = conflict_view_index + @intFromBool(supports_conflicts);
        // indices within a split (the horizontal box inside the stack).
        const list_index: usize = 0;
        const detail_index: usize = 1;
        const list_max_width: usize = 35;
        const detail_min_width: usize = 40;

        pub fn viewIndex(view: ViewKind) usize {
            const name = @tagName(view);
            if (std.mem.eql(u8, name, "labels")) return labels_view_index;
            if (std.mem.eql(u8, name, "new") or std.mem.eql(u8, name, "edit") or std.mem.eql(u8, name, "publish") or std.mem.eql(u8, name, "merge") or std.mem.eql(u8, name, "new_comment") or std.mem.eql(u8, name, "edit_comment") or std.mem.eql(u8, name, "remove") or std.mem.eql(u8, name, "resolve")) return form_view_index;
            if (std.mem.eql(u8, name, "conflicts")) return conflict_view_index;
            if (std.mem.eql(u8, name, "drafts")) return drafts_view_index;
            if (std.mem.eql(u8, name, "description")) unreachable;
            inline for (@typeInfo(Status).@"enum".field_names, 0..) |status_name, index| {
                if (std.mem.eql(u8, name, status_name)) return index;
            }
            unreachable;
        }

        const Confirmation = enum { remove, publish, merge };

        fn confirmation(view: ViewKind) ?Confirmation {
            if (view == .remove) return .remove;
            if (supports_drafts and std.mem.eql(u8, @tagName(view), "publish")) return .publish;
            if (supports_merge and std.mem.eql(u8, @tagName(view), "merge")) return .merge;
            return null;
        }

        // the status a status split lists; the conflicts split has none (its
        // threads carry their own).
        fn splitStatus(index: usize) Status {
            return @fromBackingInt(@intCast(index));
        }

        // the list a search narrows: the status split at `index`, or the first one
        pub fn searchListRoute(identity: []const u8, index: usize) ?ui.RoutablePage {
            const status: Status = if (index < status_count) splitStatus(index) else @fromBackingInt(@intCast(0));
            return listRoute(identity, status, "");
        }

        fn entryConflicted(entry: Entry) bool {
            return if (supports_conflicts) entry.conflicted else false;
        }

        fn entryStatus(entry: Entry) Status {
            if (comptime has_status) return Data.statusKind(entry.record.event);
            return @fromBackingInt(@intCast(0));
        }

        fn entryDraft(entry: Entry) bool {
            return if (supports_drafts) entry.draft else false;
        }

        fn listRoute(identity: []const u8, status: Status, selected: []const u8) ?ui.RoutablePage {
            return Data.listRoute(identity, status, selected);
        }

        fn draftsRoute(identity: []const u8) ?ui.RoutablePage {
            return if (supports_drafts) Data.draftsRoute(identity) else null;
        }

        fn publishRoute(identity: []const u8, selected: []const u8) ?ui.RoutablePage {
            return if (supports_drafts) Data.publishRoute(identity, selected) else null;
        }

        fn mergeRoute(identity: []const u8, selected: []const u8) ?ui.RoutablePage {
            return if (supports_merge) Data.mergeRoute(identity, selected) else null;
        }

        fn conflictsRoute(identity: []const u8, selected: []const u8) ?ui.RoutablePage {
            return if (supports_conflicts) Data.conflictsRoute(identity, selected) else null;
        }

        fn resolveRoute(identity: []const u8, selected: []const u8, picks: []const u8) ?ui.RoutablePage {
            return if (supports_conflicts) Data.resolveRoute(identity, selected, picks) else null;
        }

        // a list link keeps the search the page carries
        fn listLink(page_arena: *std.heap.ArenaAllocator, identity: []const u8, status: Status, id: []const u8, search: []const u8) ![]const u8 {
            var route = listRoute(identity, status, id) orelse return error.RouteTooLong;
            if (search.len != 0) route = route.withSearch(search) orelse return error.RouteTooLong;
            return page_arena.allocator().print("a:{s}", .{try route.toUrl(page_arena)});
        }

        fn rowLink(page_arena: *std.heap.ArenaAllocator, data: *const Self, id: []const u8) ![]const u8 {
            const selected = std.mem.eql(u8, id, data.selected_id);
            const route = (if (selected and data.description_page)
                ui.RoutablePage.repoThreadDescriptionRoute(kind, data.identity, id)
            else if (selected)
                if (data.comment_page) |page|
                    ui.RoutablePage.repoThreadCommentRoute(kind, data.identity, id, &page.selected.id, page.replies.start)
                else
                    ui.RoutablePage.repoThreadCommentsRoute(kind, data.identity, id, data.comments_start)
            else
                ui.RoutablePage.repoThreadCommentsRoute(kind, data.identity, id, 0)) orelse return error.RouteTooLong;
            return page_arena.allocator().print("ai:{s}", .{try route.toUrl(page_arena)});
        }

        fn windowLink(page_arena: *std.heap.ArenaAllocator, data: *const Self, status_maybe: ?Status, drafts: bool, id: []const u8) ![]const u8 {
            if (supports_conflicts and status_maybe == null and !drafts) {
                const route = conflictsRoute(data.identity, id) orelse return error.RouteTooLong;
                return page_arena.allocator().print("a:{s}", .{try route.toUrl(page_arena)});
            }
            if (drafts and id.len == 0) {
                const route = draftsRoute(data.identity) orelse return error.RouteTooLong;
                return page_arena.allocator().print("a:{s}", .{try route.toUrl(page_arena)});
            }
            return listLink(page_arena, data.identity, status_maybe orelse @fromBackingInt(@intCast(0)), id, data.search orelse "");
        }

        pub fn init(allocator: std.mem.Allocator, data: *const Self, session: *ui.Session) !This {
            var outer = try wgt.Box(Widget).init(allocator, .{ .border = null, .direction = .vert });
            errdefer outer.deinit(allocator);

            // the tabs at the top.
            {
                var hdr = try Data.initHeader(allocator, session, data);
                errdefer hdr.deinit(allocator);
                try outer.children.put(allocator, hdr.getFocus().id, .{ .widget = @unionInit(Widget, Data.header_widget_name, hdr), .rect = null, .min_size = null });
            }

            // the stack enters `outer` before its children enter it, so an error
            // frees each child exactly once.
            {
                var stack = try wgt.Stack(Widget).init(allocator);
                errdefer stack.deinit(allocator);
                try outer.children.put(allocator, stack.getFocus().id, .{ .widget = .{ .stack = stack }, .rect = null, .min_size = null });
            }
            const stack = &outer.children.values()[stack_index].widget.stack;

            inline for (@typeInfo(Status).@"enum".field_values) |value| {
                var split = try initSplit(allocator, session, data, @fromBackingInt(@intCast(value)), false);
                errdefer split.deinit(allocator);
                try stack.children.put(allocator, split.getFocus().id, split);
            }

            // the labels view, or the empty message without labels
            if (labelsEmpty(data)) {
                var center = try widget.initEmpty(allocator);
                errdefer center.deinit(allocator);
                try stack.children.put(allocator, center.getFocus().id, .{ .center = center });
            } else {
                var tf = try WordFlow.init(allocator);
                errdefer tf.deinit(allocator);
                var items: std.ArrayList(WordFlow.Item) = .empty;
                defer items.deinit(allocator);
                for (data.labels) |label| {
                    const search = try srch_thrd.withFilter(session.page_arena.allocator(), data.search orelse "", srch_thrd.label_prefix, label);
                    try items.append(allocator, .{ .text = label, .link = try listLink(session.page_arena, data.identity, @fromBackingInt(@intCast(0)), "", search) });
                }
                try tf.setItems(allocator, items.items);
                try stack.children.put(allocator, tf.getFocus().id, .{ .word_flow = tf });
            }

            // the new-thread form, or — on an edit, comment, or resolve url — that form in
            // its place, prefilled with the selected thread's content. a viewer
            // who can't write in this tab gets the unauthorized view instead,
            // while local mode always writes.
            if (session.data.host_kind == .local or data.viewer != null) {
                if (confirmation(data.view)) |confirmation_kind| {
                    const aa = session.page_arena.allocator();
                    // an attachment's ✕ links here with the attachment in the route
                    const attachment_id = session.data.current_page.threadAttachment();
                    const route = switch (confirmation_kind) {
                        .remove => ui.RoutablePage.repoThreadRemoveRoute(kind, data.identity, data.selected_id, data.comment_id, attachment_id),
                        .publish => publishRoute(data.identity, data.selected_id),
                        .merge => mergeRoute(data.identity, data.selected_id),
                    } orelse return error.RouteTooLong;
                    const page_url = try route.toUrl(session.page_arena);
                    const action = try aa.print("form:{s}", .{page_url});
                    const event_name = if (attachment_id.len != 0) "attachment" else if (data.comment_id.len == 0) thread_name else "comment";
                    var label_buf: ["remove ".len + @max(thread_name.len, "attachment".len)]u8 = undefined;
                    var buttons: [2]widget.ConfirmationButton = undefined;
                    buttons[0] = .{ .label = switch (confirmation_kind) {
                        .remove => try std.fmt.bufPrint(&label_buf, "remove {s}", .{event_name}),
                        .publish => "publish patch",
                        .merge => "merge patch",
                    } };
                    var button_count: usize = 1;
                    if (confirmation_kind == .merge) {
                        if (comptime supports_merge) {
                            const availability = if (data.selectedThread()) |entry|
                                if (Data.canMerge(entry.*, session)) entry.mergeability else pch.Mergeability{}
                            else
                                pch.Mergeability{};
                            buttons[0].bottom_label = mergeBottomLabel(availability.source);
                            if (availability.source != .clean) buttons[0].action = "";
                            buttons[1] = .{
                                .label = "squash and merge patch",
                                .bottom_label = mergeBottomLabel(availability.squash),
                                .action = if (availability.squash == .clean) try aa.print("{s}{s}/squash", .{ ui.submit_action_prefix, page_url }) else "",
                            };
                            button_count += 1;
                        } else unreachable;
                    }
                    var center = try widget.initConfirmationForm(allocator, action, buttons[0..button_count]);
                    errdefer center.deinit(allocator);
                    try stack.children.put(allocator, center.getFocus().id, .{ .center = center });
                } else if (data.view == .new_comment or data.view == .edit_comment) {
                    const editing = data.view == .edit_comment;
                    const route = if (editing)
                        ui.RoutablePage.repoThreadCommentEditRoute(kind, data.identity, data.selected_id, data.comment_id) orelse return error.RouteTooLong
                    else
                        ui.RoutablePage.repoThreadCommentNewRoute(kind, data.identity, data.selected_id, data.comment_id) orelse return error.RouteTooLong;
                    const page_url = try route.toUrl(session.page_arena);
                    const action = try session.page_arena.allocator().print("form:{s}", .{page_url});
                    const page = data.comment_page;
                    const top_level = if (page) |p| std.mem.eql(u8, &p.selected.comment.event.parent_id, &p.selected.comment.event.thread_id) else false;
                    const parent_route = if (editing)
                        if (top_level)
                            ui.RoutablePage.repoThreadCommentsRoute(kind, data.identity, data.selected_id, 0)
                        else if (page) |p|
                            ui.RoutablePage.repoThreadCommentRoute(kind, data.identity, data.selected_id, &p.selected.comment.event.parent_id, 0)
                        else
                            null
                    else if (page) |p|
                        ui.RoutablePage.repoThreadCommentRoute(kind, data.identity, data.selected_id, &p.selected.id, 0)
                    else
                        ui.RoutablePage.repoThreadCommentsRoute(kind, data.identity, data.selected_id, 0);
                    const parent_author: ui.Author = if (editing)
                        if (top_level)
                            if (data.selectedThread()) |entry| entry.author else .unknown
                        else if (page) |p|
                            p.selected.parent_author orelse .unknown
                        else
                            .unknown
                    else if (page) |p|
                        p.selected.author
                    else if (data.selectedThread()) |entry|
                        entry.author
                    else
                        .unknown;
                    const initial_body: ?[]const u8 = if (editing) if (page) |p| p.selected.comment.event.body else null else null;
                    var form = try initCommentForm(allocator, session, action, parent_author, parent_route orelse return error.RouteTooLong, initial_body);
                    errdefer form.deinit(allocator);
                    try stack.children.put(allocator, form.getFocus().id, .{ .box = form });
                } else if (supports_conflicts and data.view == .resolve) {
                    // on the web the page grows to the form's height and the
                    // browser scrolls it; the terminal scrolls the form itself
                    var form_widget: Widget = blk: {
                        var form = try initResolveForm(allocator, session, data);
                        errdefer form.deinit(allocator);
                        break :blk if (session.is_terminal)
                            .{ .scroll = try wgt.Scroll(Widget).init(allocator, .{ .box = form }, .{ .direction = .vert }) }
                        else
                            .{ .box = form };
                    };
                    errdefer form_widget.deinit(allocator);
                    try stack.children.put(allocator, form_widget.getFocus().id, form_widget);
                } else {
                    const aa = session.page_arena.allocator();
                    const route = if (data.view == .edit)
                        ui.RoutablePage.repoThreadEditRoute(kind, data.identity, data.selected_id) orelse return error.RouteTooLong
                    else
                        ui.RoutablePage.repoThreadNewRoute(kind, data.identity) orelse return error.RouteTooLong;
                    const action = try aa.print("form:{s}", .{try route.toUrl(session.page_arena)});
                    const record = if (data.view == .edit)
                        (if (data.selectedThread()) |entry| &entry.record else null)
                    else
                        null;
                    var form = try initThreadForm(allocator, session, data, action, record);
                    errdefer form.deinit(allocator);
                    try stack.children.put(allocator, form.getFocus().id, .{ .box = form });
                }
            } else {
                var message = try ui.Unauthorized.View.init(allocator);
                errdefer message.deinit(allocator);
                try stack.children.put(allocator, message.getFocus().id, .{ .unauthorized = message });
            }

            if (supports_drafts) {
                var split = try initSplit(allocator, session, data, null, true);
                errdefer split.deinit(allocator);
                try stack.children.put(allocator, split.getFocus().id, split);
            }

            // the conflicts split; its tab exists only when the repo has
            // conflicts, so skip the child too to keep the stack 1:1 with the
            // tabs.
            if (supports_conflicts and data.conflicts.count > 0) {
                var split = try initSplit(allocator, session, data, null, false);
                errdefer split.deinit(allocator);
                try stack.children.put(allocator, split.getFocus().id, split);
            }

            // the stack starts on the page's view.
            stack.getFocus().child_id = stack.children.keys()[viewIndex(data.view)];

            // focus entering the view lands on the tabs first.
            outer.getFocus().child_id = outer.children.keys()[header_index];

            return .{
                .box = outer,
                .data = data,
                .session = session,
            };
        }

        // the master-detail split showing `status`'s window, or the conflicts
        // window when null. an empty first window shows the empty message instead.
        fn initSplit(allocator: std.mem.Allocator, session: *ui.Session, data: *const Self, status_maybe: ?Status, drafts: bool) !Widget {
            const win = if (status_maybe) |status| data.window(status) else if (drafts and supports_drafts) &data.drafts else if (supports_conflicts) &data.conflicts else unreachable;
            if (windowEmpty(win)) return .{ .center = try widget.initEmpty(allocator) };

            var box = try wgt.Box(Widget).init(allocator, .{ .border = null, .direction = .horiz });
            errdefer box.deinit(allocator);

            // the thread list (one focusable row per title), plus a "next" link that
            // reloads the page rooted at the following thread.
            {
                var list_scroll = blk: {
                    var list_box = try wgt.Box(Widget).init(allocator, .{ .border = null, .direction = .vert, .stretch = true });
                    errdefer list_box.deinit(allocator);
                    if (win.prev_id) |prev|
                        try addRow(allocator, &list_box, "← previous", "", try windowLink(session.page_arena, data, status_maybe, drafts, prev));
                    for (win.items) |entry| {
                        const label: []const u8 = if (entry.comments.count > 0)
                            try session.page_arena.allocator().print(" {d} comments ", .{entry.comments.count})
                        else
                            "";
                        try addRow(allocator, &list_box, entry.record.event.title, label, try rowLink(session.page_arena, data, entry.id));
                    }
                    if (win.next_id) |next|
                        try addRow(allocator, &list_box, "next →", "", try windowLink(session.page_arena, data, status_maybe, drafts, next));
                    // select the window's first thread (past a leading "previous"
                    // row) so its description shows on load.
                    if (win.items.len > 0)
                        list_box.getFocus().child_id = list_box.children.keys()[if (win.prev_id != null) 1 else 0]
                    else if (list_box.children.count() > 0)
                        list_box.getFocus().child_id = list_box.children.keys()[0];
                    break :blk try wgt.Scroll(Widget).init(allocator, .{ .box = list_box }, .{ .direction = .vert, .web_native = !session.is_terminal });
                };
                errdefer list_scroll.deinit(allocator);
                try box.children.put(allocator, list_scroll.getFocus().id, .{ .widget = .{ .scroll = list_scroll }, .rect = null, .min_size = .{ .width = list_max_width, .height = null }, .max_size = .{ .width = list_max_width, .height = null } });
            }

            // frame the detail pane inside the master-detail split, below the
            // way back to the list, shown only while the list is hidden
            {
                var frame = try wgt.Box(Widget).init(allocator, .{ .border = .hidden, .direction = .vert });
                errdefer frame.deinit(allocator);
                frame.getFocus().mode = .mouse;
                try widget.addListBack(allocator, &frame, "← back to " ++ thread_name ++ " list");
                var detail_view = try DetailType.init(allocator, data, session, null, .{});
                errdefer detail_view.deinit(allocator);
                frame.getFocus().child_id = detail_view.getFocus().id;
                try frame.children.put(allocator, detail_view.getFocus().id, .{ .widget = @unionInit(Widget, Data.detail_widget_name, detail_view), .rect = null, .min_size = null });
                try box.children.put(allocator, frame.getFocus().id, .{ .widget = .{ .box = frame }, .rect = null, .min_size = .{ .width = detail_min_width, .height = null } });
            }

            // the page opens on the list, unless the url names a thread
            box.getFocus().child_id = box.children.keys()[if (data.selected_id.len > 0) detail_index else list_index];
            return .{ .box = box };
        }

        // a thread form, plus the target branch for patches, prefilled from
        // `record` when given. its form: subtree makes the web renderer POST
        // the inputs to `action`'s route.
        fn initThreadForm(allocator: std.mem.Allocator, session: *ui.Session, data: *const Self, action: []const u8, record: ?*const Event.Record) !wgt.Box(Widget) {
            var box = try wgt.Box(Widget).init(allocator, .{ .border = null, .direction = .vert });
            errdefer box.deinit(allocator);
            box.getFocus().kind = .{ .custom = action };

            const saved_form = session.formFeedback(feedback_tag);
            const saved_fields = if (saved_form) |saved| saved.fields else null;

            {
                var title = try wgt.TextInput.init(allocator, .{ .top_label = .{ .text = " title " }, .name = "title", .visible_width = null, .round_corners = true, .render_content = session.is_terminal });
                errdefer title.deinit(allocator);
                title.getFocus().mode = .all;
                if (saved_fields) |saved|
                    try title.setContent(allocator, saved.title)
                else if (record) |r|
                    try title.setContent(allocator, r.event.title);
                try box.children.put(allocator, title.getFocus().id, .{ .widget = .{ .text_input = title }, .rect = null, .min_size = .{ .width = null, .height = 3 } });
                box.getFocus().child_id = title.getFocus().id;
            }

            {
                var labels = try wgt.TextInput.init(allocator, .{ .top_label = .{ .text = " labels (separate with spaces) " }, .name = "labels", .visible_width = null, .round_corners = true, .render_content = session.is_terminal });
                errdefer labels.deinit(allocator);
                labels.getFocus().mode = .all;
                if (saved_fields) |saved|
                    try labels.setContent(allocator, saved.labels)
                else if (record) |r|
                    try labels.setContent(allocator, r.event.labels);
                try box.children.put(allocator, labels.getFocus().id, .{ .widget = .{ .text_input = labels }, .rect = null, .min_size = .{ .width = null, .height = 3 } });
            }

            {
                var description = try wgt.TextInput.init(allocator, .{ .top_label = .{ .text = " description (markdown supported) " }, .name = "description", .visible_width = null, .round_corners = true, .render_content = session.is_terminal, .multiline = true, .scroll = .{ .fill = true } });
                errdefer description.deinit(allocator);
                description.getFocus().mode = .all;
                if (saved_fields) |saved|
                    try description.setContent(allocator, saved.description)
                else if (record) |r|
                    try description.setContent(allocator, r.event.description);
                try box.children.put(allocator, description.getFocus().id, .{ .widget = .{ .text_input = description }, .rect = null, .min_size = null });
            }

            if (supports_drafts and record == null) {
                var source = try Data.Source.init(allocator, session, if (saved_fields) |saved| saved.source_branch else "", if (saved_fields) |saved| saved.source_kind else .fork);
                errdefer source.deinit(allocator);
                try box.children.put(allocator, source.getFocus().id, .{ .widget = .{ .patch_source = source }, .rect = null, .min_size = .{ .width = null, .height = 3 } });
            }

            if (supports_drafts) {
                var target = try wgt.TextInput.init(allocator, .{ .top_label = .{ .text = " target branch " }, .name = "target_branch", .visible_width = null, .round_corners = true, .render_content = session.is_terminal });
                errdefer target.deinit(allocator);
                target.getFocus().mode = .all;
                const content = if (saved_fields) |saved| saved.target_branch else if (record) |r| r.event.target_branch else data.default_target_branch;
                try target.setContent(allocator, content);
                try box.children.put(allocator, target.getFocus().id, .{ .widget = .{ .text_input = target }, .rect = null, .min_size = .{ .width = null, .height = 3 } });
            }

            try addSubmitButtonLabeled(allocator, &box, if (supports_drafts and record == null) "submit draft" else "submit");

            return box;
        }

        fn initCommentForm(allocator: std.mem.Allocator, session: *ui.Session, action: []const u8, author: ui.Author, parent_route: ui.RoutablePage, initial_body: ?[]const u8) !wgt.Box(Widget) {
            var box = try wgt.Box(Widget).init(allocator, .{ .border = null, .direction = .vert });
            errdefer box.deinit(allocator);
            box.getFocus().kind = .{ .custom = action };

            {
                var parent = try ui.authorBox(allocator, session.page_arena, author);
                errdefer parent.deinit(allocator);
                parent.options.top_label.text = " replying to ";
                parent.getFocus().kind = .{ .custom = try session.page_arena.allocator().print("a:{s}", .{try parent_route.toUrl(session.page_arena)}) };
                try box.children.put(allocator, parent.getFocus().id, .{ .widget = .{ .text_box = parent }, .rect = null, .min_size = .{ .width = null, .height = 3 } });
                box.getFocus().child_id = parent.getFocus().id;
            }

            {
                var body = try wgt.TextInput.init(allocator, .{
                    .top_label = .{ .text = " comment (markdown supported) " },
                    .name = "body",
                    .visible_width = null,
                    .round_corners = true,
                    .render_content = session.is_terminal,
                    .multiline = true,
                    .visible_height = 5,
                    .scroll = .{ .fill = true },
                });
                errdefer body.deinit(allocator);
                body.getFocus().mode = .all;
                if (initial_body) |text| try body.setContent(allocator, text);
                try box.children.put(allocator, body.getFocus().id, .{ .widget = .{ .text_input = body }, .rect = null, .min_size = null });
            }

            try addSubmitButtonLabeled(allocator, &box, "submit");
            return box;
        }

        // a form's submit button, then a spacer absorbing the leftover
        // min-height the box hands its last child, so the button keeps its
        // natural height
        fn addSubmitButtonLabeled(allocator: std.mem.Allocator, box: *wgt.Box(Widget), label: []const u8) !void {
            {
                var submit = try SubmitButton.initLabeled(allocator, label);
                errdefer submit.deinit(allocator);
                try box.children.put(allocator, submit.getFocus().id, .{ .widget = .{ .submit_button = submit }, .rect = null, .min_size = .{ .width = null, .height = 3 } });
            }
            {
                var spacer = try Spacer.init(allocator);
                errdefer spacer.deinit(allocator);
                try box.children.put(allocator, spacer.getFocus().id, .{ .widget = .{ .spacer = spacer }, .rect = null, .min_size = null });
            }
        }

        // the conflict resolve form. the "use this" links are navigations that
        // flip the url's theirs: pick, reloading the prefills; one submit
        // settles every conflict. the form: subtree makes the web renderer POST
        // to the resolve route.
        fn initResolveForm(allocator: std.mem.Allocator, session: *ui.Session, data: *const Self) !wgt.Box(Widget) {
            const aa = session.page_arena.allocator();
            // init only picks the resolve view once it has read the conflict
            const conflict = if (data.conflict) |*c| c else unreachable;

            var box = try wgt.Box(Widget).init(allocator, .{ .border = null, .direction = .vert });
            errdefer box.deinit(allocator);
            const route = resolveRoute(data.identity, data.selected_id, data.theirs_picks) orelse return error.RouteTooLong;
            box.getFocus().kind = .{ .custom = try aa.print("form:{s}/resolve", .{try route.toUrl(session.page_arena)}) };

            if (conflict.title) |*fc| {
                try addLabel(allocator, &box, "title conflict:");
                try addFieldConflict(allocator, &box, session, data, "title", fc);
            }
            if (conflict.labels) |*fc| {
                try addLabel(allocator, &box, "labels conflict:");
                try addFieldConflict(allocator, &box, session, data, "labels", fc);
            }
            if (comptime @hasField(Data.Conflict, "status")) {
                if (conflict.status) |*fc| {
                    try addLabel(allocator, &box, "status conflict:");
                    try addAtomicConflict(allocator, &box, session, data, "status", fc);
                }
            }
            if (comptime @hasField(Data.Conflict, "revision")) {
                if (conflict.revision) |*fc| {
                    try addLabel(allocator, &box, "revision conflict:");
                    try addAtomicConflict(allocator, &box, session, data, "revision", fc);
                }
                if (conflict.target_branch) |*fc| {
                    try addLabel(allocator, &box, "target branch conflict:");
                    try addAtomicConflict(allocator, &box, session, data, "target_branch", fc);
                }
            }

            if (conflict.description) |*desc| {
                try addLabel(allocator, &box, "description conflict:");
                var hunk_index: usize = 0;
                for (desc.chunks, 0..) |*chunk, chunk_index| {
                    switch (chunk.*) {
                        .same => |text| {
                            var tb = try wgt.TextBox.init(allocator, text, .{ .border = .single, .round_corners = true, .wrap_kind = .word });
                            errdefer tb.deinit(allocator);
                            tb.getFocus().mode = .all;
                            try box.children.put(allocator, tb.getFocus().id, .{ .widget = .{ .text_box = tb }, .rect = null, .min_size = null });
                        },
                        // an auto-resolved chunk: only one side changed it, so its
                        // version stands, shown distinctly with its author
                        .auto => |auto| {
                            const author = if (auto.theirs) desc.theirs_author else desc.ours_author;
                            const verb: []const u8 = if (auto.text == null) "removed" else "edited";
                            const label = switch (author) {
                                .user_name, .email => |name| try aa.print(" {s} by {s} ", .{ verb, name }),
                                .unknown => try aa.print(" {s} by {s} ", .{ verb, if (auto.theirs) @as([]const u8, "them") else "us" }),
                            };
                            var tb = try wgt.TextBox.init(allocator, auto.text orelse "(removed)", .{ .border = .single, .round_corners = true, .wrap_kind = .word, .top_label = .{ .text = label } });
                            errdefer tb.deinit(allocator);
                            tb.getFocus().mode = .all;
                            try box.children.put(allocator, tb.getFocus().id, .{ .widget = .{ .text_box = tb }, .rect = null, .min_size = null });
                        },
                        .conflict => |hunk| {
                            // a blank row on each side sets the group apart from
                            // the flowing shared and auto-resolved chunks
                            if (chunk_index > 0) try addGap(allocator, &box);
                            const name = try aa.print("d{d}", .{hunk_index});
                            hunk_index += 1;
                            const picked_theirs = data.theirsPicked(name);
                            try addVersionRow(allocator, &box, try sideLabel(aa, desc.ours_author, true), hunk.ours orelse "", try useThisLink(session, data, name, false));
                            try addVersionRow(allocator, &box, try sideLabel(aa, desc.theirs_author, false), hunk.theirs orelse "", try useThisLink(session, data, name, true));
                            var resolution_input = try wgt.TextInput.init(allocator, .{ .top_label = .{ .text = " resolution " }, .name = name, .visible_width = null, .round_corners = true, .render_content = session.is_terminal, .multiline = true });
                            errdefer resolution_input.deinit(allocator);
                            resolution_input.getFocus().mode = .all;
                            try resolution_input.setContent(allocator, (if (picked_theirs) hunk.theirs else hunk.ours) orelse "");
                            try box.children.put(allocator, resolution_input.getFocus().id, .{ .widget = .{ .text_input = resolution_input }, .rect = null, .min_size = null });
                            if (chunk_index + 1 < desc.chunks.len) try addGap(allocator, &box);
                        },
                    }
                }
            }

            try addSubmitButtonLabeled(allocator, &box, "submit");

            box.getFocus().child_id = box.children.keys()[0];
            return box;
        }

        // one conflicted scalar field: both sides' version rows, then the
        // resolution input prefilled from the picked side.
        fn addFieldConflict(allocator: std.mem.Allocator, box: *wgt.Box(Widget), session: *ui.Session, data: *const Self, comptime name: []const u8, fc: *const FieldConflict) !void {
            const aa = session.page_arena.allocator();
            try addVersionRow(allocator, box, try sideLabel(aa, fc.ours.author, true), fc.ours.text, try useThisLink(session, data, name, false));
            try addVersionRow(allocator, box, try sideLabel(aa, fc.theirs.author, false), fc.theirs.text, try useThisLink(session, data, name, true));

            var resolution_input = try wgt.TextInput.init(allocator, .{ .top_label = .{ .text = " resolution " }, .name = name, .visible_width = null, .round_corners = true, .render_content = session.is_terminal });
            errdefer resolution_input.deinit(allocator);
            resolution_input.getFocus().mode = .all;
            try resolution_input.setContent(allocator, if (data.theirsPicked(name)) fc.theirs.text else fc.ours.text);
            try box.children.put(allocator, resolution_input.getFocus().id, .{ .widget = .{ .text_input = resolution_input }, .rect = null, .min_size = null });
        }

        // atomic fields can only pick one complete side
        fn addAtomicConflict(allocator: std.mem.Allocator, box: *wgt.Box(Widget), session: *ui.Session, data: *const Self, comptime name: []const u8, fc: *const FieldConflict) !void {
            const aa = session.page_arena.allocator();
            try addVersionRow(allocator, box, try sideLabel(aa, fc.ours.author, true), fc.ours.text, try useThisLink(session, data, name, false));
            try addVersionRow(allocator, box, try sideLabel(aa, fc.theirs.author, false), fc.theirs.text, try useThisLink(session, data, name, true));
            var selected = try wgt.TextBox.init(allocator, if (data.theirsPicked(name)) fc.theirs.text else fc.ours.text, .{
                .border = .single,
                .round_corners = true,
                .wrap_kind = .word,
                .top_label = .{ .text = " resolution " },
            });
            errdefer selected.deinit(allocator);
            selected.getFocus().mode = .all;
            try box.children.put(allocator, selected.getFocus().id, .{ .widget = .{ .text_box = selected }, .rect = null, .min_size = null });
        }

        // a blank row setting a conflict group apart from its neighbors
        fn addGap(allocator: std.mem.Allocator, box: *wgt.Box(Widget)) !void {
            var text = try wgt.Text.init(allocator, " ");
            errdefer text.deinit(allocator);
            try box.children.put(allocator, text.getFocus().id, .{ .widget = .{ .text = text }, .rect = null, .min_size = null });
        }

        fn addLabel(allocator: std.mem.Allocator, box: *wgt.Box(Widget), content: []const u8) !void {
            var label = try SectionLabel.init(allocator, content);
            errdefer label.deinit(allocator);
            try box.children.put(allocator, label.getFocus().id, .{ .widget = .{ .section_label = label }, .rect = null, .min_size = null });
        }

        // one side of a conflict: the "use this" link on the left, the version
        // itself as a labeled read-only box.
        fn addVersionRow(allocator: std.mem.Allocator, box: *wgt.Box(Widget), label: []const u8, text: []const u8, link: []const u8) !void {
            var row = try wgt.Box(Widget).init(allocator, .{ .border = null, .direction = .horiz });
            errdefer row.deinit(allocator);

            {
                const use_label = "use this";
                var use = try wgt.TextBox.init(allocator, use_label, .{ .border = .single, .round_corners = true, .wrap_kind = .none });
                errdefer use.deinit(allocator);
                use.getFocus().mode = .all;
                use.getFocus().kind = .{ .custom = link };
                try row.children.put(allocator, use.getFocus().id, .{
                    .widget = .{ .text_box = use },
                    .rect = null,
                    .min_size = .{ .width = use_label.len + 2, .height = null },
                    .max_size = .{ .width = use_label.len + 2, .height = null },
                });
            }

            {
                var tb = try wgt.TextBox.init(allocator, if (text.len > 0) text else "(removed)", .{ .border = .single, .round_corners = true, .wrap_kind = .word, .top_label = .{ .text = label } });
                errdefer tb.deinit(allocator);
                tb.getFocus().mode = .all;
                try row.children.put(allocator, tb.getFocus().id, .{ .widget = .{ .text_box = tb }, .rect = null, .min_size = null });
            }

            row.getFocus().child_id = row.children.keys()[0];
            try box.children.put(allocator, row.getFocus().id, .{ .widget = .{ .box = row }, .rect = null, .min_size = null });
        }

        // the label of one side's version box, naming its author
        fn sideLabel(aa: std.mem.Allocator, author: ui.Author, ours: bool) ![]const u8 {
            return switch (author) {
                .user_name, .email => |name| try aa.print(" edited by {s} ", .{name}),
                .unknown => if (ours) " current version " else " their version ",
            };
        }

        // the a: link that reloads the resolve page with `name` picked from ours
        // or theirs, reprefilling its resolution input
        fn useThisLink(session: *ui.Session, data: *const Self, name: []const u8, theirs: bool) ![]const u8 {
            const aa = session.page_arena.allocator();
            var picks: std.ArrayList(u8) = .empty;
            var it = std.mem.splitScalar(u8, data.theirs_picks, ',');
            while (it.next()) |pick| {
                if (pick.len == 0 or std.mem.eql(u8, pick, name)) continue;
                if (picks.items.len > 0) try picks.append(aa, ',');
                try picks.appendSlice(aa, pick);
            }
            if (theirs) {
                if (picks.items.len > 0) try picks.append(aa, ',');
                try picks.appendSlice(aa, name);
            }
            const route = resolveRoute(data.identity, data.selected_id, picks.items) orelse return error.RouteTooLong;
            return aa.print("a:{s}", .{try route.toUrl(session.page_arena)});
        }

        fn addRow(allocator: std.mem.Allocator, box: *wgt.Box(Widget), text: []const u8, bottom_label: []const u8, link: []const u8) !void {
            var row = try wgt.TextBox.init(allocator, text, .{ .border = .hidden, .round_corners = true, .wrap_kind = .word, .bottom_label = .{ .text = bottom_label } });
            errdefer row.deinit(allocator);
            row.getFocus().mode = .all;
            if (link.len != 0) row.getFocus().kind = .{ .custom = link };
            try box.children.put(allocator, row.getFocus().id, .{ .widget = .{ .text_box = row }, .rect = null, .min_size = null, .max_size = .{ .width = null, .height = 5 } });
        }

        pub fn deinit(self: *This, allocator: std.mem.Allocator) void {
            self.box.deinit(allocator);
        }

        fn header(self: *This) *HeaderType {
            return &@field(self.box.children.values()[header_index].widget, Data.header_widget_name);
        }

        fn viewStack(self: *This) *wgt.Stack(Widget) {
            return &self.box.children.values()[stack_index].widget.stack;
        }

        // `index`'s master-detail split inside the stack.
        fn resultsBox(self: *This, index: usize) *wgt.Box(Widget) {
            return &self.viewStack().children.values()[index].box;
        }

        // the labels view's flow inside the stack.
        fn labelsView(self: *This) *WordFlow {
            return &self.viewStack().children.values()[labels_view_index].word_flow;
        }

        // no labels, which shows the empty message
        fn labelsEmpty(data: *const Self) bool {
            return data.labels.len == 0;
        }

        // the non-confirmation form inside the stack
        fn formBox(self: *This) ?*wgt.Box(Widget) {
            return switch (self.viewStack().children.values()[form_view_index]) {
                .box => |*box| box,
                // the resolve form sits inside a scroll on the terminal
                .scroll => |*scroll| &scroll.child.box,
                else => null,
            };
        }

        fn threadForm(self: *This) ?*wgt.Box(Widget) {
            if (supports_conflicts and self.data.view == .resolve) return null;
            return switch (self.data.view) {
                .new_comment, .edit_comment => null,
                else => self.formBox(),
            };
        }

        fn formField(form: *wgt.Box(Widget), name: []const u8) !*wgt.TextInput {
            for (form.children.values()) |*child| switch (child.widget) {
                .text_input => |*text_input| if (std.mem.eql(u8, text_input.options.name, name)) return text_input,
                else => {},
            };
            return error.MissingFormField;
        }

        fn formWidget(form: *wgt.Box(Widget), comptime widget_kind: std.meta.Tag(Widget)) ?*@FieldType(Widget, @tagName(widget_kind)) {
            for (form.children.values()) |*child| {
                if (child.widget == widget_kind) return &@field(child.widget, @tagName(widget_kind));
            }
            return null;
        }

        fn confirmationForm(self: *This) ?*wgt.Box(Widget) {
            return switch (self.viewStack().children.values()[form_view_index]) {
                .center => |*center| switch (center.child.*) {
                    .box => |*box| box,
                    else => null,
                },
                else => null,
            };
        }

        // the resolve form's scroll on the terminal (the web page scrolls itself)
        fn resolveScroll(self: *This) ?*wgt.Scroll(Widget) {
            return switch (self.viewStack().children.values()[form_view_index]) {
                .scroll => |*scroll| scroll,
                else => null,
            };
        }

        fn listScroll(self: *This, index: usize) *wgt.Scroll(Widget) {
            return &self.resultsBox(index).children.values()[list_index].widget.scroll;
        }

        fn listBox(self: *This, index: usize) *wgt.Box(Widget) {
            return &self.listScroll(index).child.box;
        }

        fn detailFrame(self: *This, index: usize) *wgt.Box(Widget) {
            return &self.resultsBox(index).children.values()[detail_index].widget.box;
        }

        fn detail(self: *This, index: usize) *DetailType {
            return &@field(self.detailFrame(index).children.values()[widget.list_pane_index].widget, Data.detail_widget_name);
        }

        fn window(self: *This, index: usize) *const Window {
            if (supports_conflicts and index == conflict_view_index) return &self.data.conflicts;
            if (supports_drafts and index == drafts_view_index) return &self.data.drafts;
            return self.data.window(splitStatus(index));
        }

        // an empty first window, which shows the empty message
        fn windowEmpty(win: *const Window) bool {
            return win.items.len == 0 and win.prev_id == null;
        }

        fn stackSelectedIndex(self: *This) ?usize {
            const stack = self.viewStack();
            const cid = stack.getFocus().child_id orelse return null;
            return stack.children.getIndex(cid);
        }

        // the stack's selected master-detail split (null when the labels view, the
        // new-thread form, or the empty message shows).
        fn selectedSplitIndex(self: *This) ?usize {
            const idx = self.stackSelectedIndex() orelse return null;
            const split = idx < status_count or (supports_drafts and idx == drafts_view_index) or idx == conflict_view_index;
            return if (split and !windowEmpty(self.window(idx))) idx else null;
        }

        fn detailActive(self: *This, index: usize) bool {
            const rb = self.resultsBox(index);
            const cid = rb.getFocus().child_id orelse return false;
            return rb.children.getIndex(cid) == detail_index;
        }

        fn headerActive(self: *This) bool {
            const cid = self.box.getFocus().child_id orelse return false;
            return self.box.children.getIndex(cid) == header_index;
        }

        fn labelsViewActive(self: *This) bool {
            if (self.headerActive()) return false;
            return self.stackSelectedIndex() == labels_view_index;
        }

        fn formViewActive(self: *This) bool {
            if (self.headerActive()) return false;
            return self.stackSelectedIndex() == form_view_index;
        }

        // the selected thread's index, or null when a window-navigation row is
        // selected (a leading "previous" row shifts the thread rows down by one).
        fn selectedThreadIndex(self: *This, index: usize) ?usize {
            const lb = self.listBox(index);
            const cid = lb.getFocus().child_id orelse return null;
            const idx = lb.children.getIndex(cid) orelse return null;
            const win = self.window(index);
            const lead: usize = if (win.prev_id != null) 1 else 0;
            if (idx < lead or idx - lead >= win.items.len) return null;
            return idx - lead;
        }

        // swap the detail pane to the selected thread when it changes
        fn refreshDetail(self: *This, allocator: std.mem.Allocator, index: usize) !void {
            const selected = self.selectedThreadIndex(index) orelse return;
            const entry = self.window(index).items[selected];
            const changed = if (self.detail(index).entry) |current| !std.mem.eql(u8, current.id, entry.id) else true;
            if (!changed) return;
            try self.detail(index).setEntry(allocator, entry);
            widget.setListBackLink(self.detailFrame(index), try rowLink(self.session.page_arena, self.data, entry.id));
        }

        pub fn build(self: *This, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
            self.clearGrid();

            // each header tab maps 1:1 to a stack child by position
            if (self.header().getSelectedIndex()) |index| {
                const stack = self.viewStack();
                stack.getFocus().child_id = stack.children.keys()[index];
            }

            if (self.selectedSplitIndex()) |i| {
                // whether the detail pane fits beside the list, which decides
                // the list cap below and whether the detail carries a way back
                const both_panes_fit = if (constraint.max_size.width) |w| w >= list_max_width + detail_min_width else true;
                try self.refreshDetail(allocator, i);
                widget.showListBack(self.detailFrame(i), !both_panes_fit);
                if (widget.listBackId(self.detailFrame(i))) |id| self.session.list_back = id;

                // the selected list row shows a border (the focused TextBox
                // upgrades it to a double border itself); the rest stay borderless.
                const lb = self.listBox(i);
                for (lb.children.keys(), lb.children.values()) |id, *child| {
                    switch (child.widget) {
                        .text_box => |*tb| widget.markSelected(tb, lb.getFocus().child_id == id),
                        else => {},
                    }
                }

                // cap the list at list_max_width only while the detail pane fits
                // beside it. the box drops the detail when the width can't hold
                // both minimums, so when it's that narrow we lift the cap and let
                // the list fill the whole width.
                self.resultsBox(i).children.values()[list_index].max_size = if (both_panes_fit) .{ .width = list_max_width, .height = null } else null;

                // stretch the detail pane across the rest of the width so it fills
                // the area rather than shrinking to its content; its scroll fills
                // the pane.
                if (constraint.max_size.width) |w| {
                    self.resultsBox(i).children.values()[detail_index].min_size = .{ .width = if (both_panes_fit) w - list_max_width else w, .height = null };
                } else {
                    self.resultsBox(i).children.values()[detail_index].min_size = .{ .width = detail_min_width, .height = null };
                }
            }

            // refresh the form inputs' entries in the session's focus-id -> input
            // map with this frame's addresses, so the web/wasm form handling can
            // find them by focus id
            if (self.threadForm()) |form| {
                const failure = if (self.session.formFeedback(feedback_tag)) |saved| saved.failure else null;
                (try formField(form, "title")).options.top_label.text = if (failure == .required_title) " title (required) " else " title ";
                if (comptime supports_drafts) {
                    if (formWidget(form, .patch_source)) |source| {
                        source.field().options.top_label.text = if (failure == .invalid_source_branch) " source branch (not found) " else if (failure == .same_branch) " source branch (same as target) " else if (failure == .unrelated_branches) " source branch (unrelated) " else " source branch ";
                        const submit = formWidget(form, .submit_button) orelse return error.MissingFormField;
                        try submit.setLabel(allocator, switch (source.selectedKind()) {
                            .fork => "submit draft",
                            .branch => "submit patch",
                        });
                    }
                    (try formField(form, "target_branch")).options.top_label.text =
                        if (failure == .invalid_target_branch) " target branch (invalid) " else if (self.data.view == .edit and failure == .same_branch) " target branch (same as source) " else if (self.data.view == .edit and failure == .unrelated_branches) " target branch (unrelated to source) " else if (self.data.view == .edit and failure == .invalid_source_branch) " target branch (source branch not found) " else " target branch ";
                }
            }
            if (self.formBox()) |form| {
                const inputs_arena = self.session.arena.allocator();
                for (form.children.values()) |*child| switch (child.widget) {
                    .text_input => |*ti| try self.session.text_inputs.put(inputs_arena, ti.getFocus().id, ti),
                    else => {},
                };
            }

            try self.box.build(allocator, constraint, root_focus);
        }

        pub fn input(self: *This, allocator: std.mem.Allocator, raw_key: Key, root_focus: *Focus) !void {
            // wheel input moves focus like the arrows
            const key: Key = switch (raw_key) {
                .scroll_up => .arrow_up,
                .scroll_down => .arrow_down,
                else => raw_key,
            };

            if (self.headerActive()) {
                // down from the sub-header re-enters the stack if the selected
                // view has something to focus; enter in the search box submits
                // the query; other keys move within the sub-header.
                if (inp.vertDirection(key) == .down) {
                    const enterable = if (self.stackSelectedIndex()) |idx|
                        if (idx == labels_view_index)
                            !labelsEmpty(self.data)
                        else if (idx == form_view_index)
                            // nothing focusable in the unauthorized view
                            self.viewStack().children.values()[idx] != .unauthorized
                        else
                            !windowEmpty(self.window(idx))
                    else
                        false;
                    if (enterable) root_focus.setFocus(self.box.children.keys()[stack_index]);
                } else if (key == .enter) {
                    if (try self.header().submittedText(allocator)) |text| {
                        defer allocator.free(text);
                        try self.submitSearch(text);
                    }
                } else {
                    try self.header().input(allocator, key, root_focus);
                }
                return;
            }
            if (self.labelsViewActive()) {
                self.labelsViewInput(key, root_focus);
                return;
            }
            if (self.formViewActive()) {
                if (confirmation(self.data.view) != null) {
                    try self.confirmationFormInput(allocator, key, root_focus);
                } else if (supports_conflicts and self.data.view == .resolve) {
                    try self.resolveInput(allocator, key, root_focus);
                } else {
                    try self.formInput(allocator, key, root_focus);
                }
                return;
            }
            const i = self.selectedSplitIndex() orelse return;
            if (self.detailActive(i)) {
                // the way back to the list, by enter or a click
                if (widget.listBackId(self.detailFrame(i))) |id| {
                    if (inp.activated(root_focus, id, key)) return self.focusList(i, root_focus);
                    if (root_focus.grandchild_id == id) return switch (key) {
                        .arrow_left => self.focusList(i, root_focus),
                        .arrow_up => self.focusHeader(root_focus),
                        .arrow_down => _ = self.detail(i).focusFirst(root_focus),
                        else => {},
                    };
                }
                switch (try self.detail(i).inputWithExit(allocator, key, root_focus)) {
                    .none => {},
                    .list => self.focusList(i, root_focus),
                    .header => if (widget.listBackId(self.detailFrame(i))) |id| root_focus.setFocus(id) else self.focusHeader(root_focus),
                }
            } else {
                try self.listInput(allocator, i, key, root_focus);
            }
        }

        // navigate to the typed query's results, keeping the status list the
        // page shows. an empty box clears a filtered page and does nothing on
        // any other one.
        fn submitSearch(self: *This, text: []const u8) !void {
            if (text.len == 0 and self.data.search == null) return;
            const route = searchListRoute(self.data.identity, self.header().getSelectedIndex() orelse 0) orelse return;
            try self.session.navigate(route.withSearch(text) orelse return);
        }

        // arrow keys move the label selection; up from the top row crosses to the
        // header tabs.
        fn labelsViewInput(self: *This, key: Key, root_focus: *Focus) void {
            const tf = self.labelsView();
            const cid = tf.focus.child_id orelse return;
            const cur = tf.indexOfFocusId(cid) orelse return;
            const count = tf.text_boxes.items.len;
            switch (key) {
                .arrow_left => if (cur > 0) root_focus.setFocus(tf.text_boxes.items[cur - 1].getFocus().id),
                .arrow_right => if (cur + 1 < count) root_focus.setFocus(tf.text_boxes.items[cur + 1].getFocus().id),
                .arrow_up => if (tf.rowStep(cur, false)) |i| root_focus.setFocus(tf.text_boxes.items[i].getFocus().id) else self.focusHeader(root_focus),
                .arrow_down => if (tf.rowStep(cur, true)) |i| root_focus.setFocus(tf.text_boxes.items[i].getFocus().id),
                .home => root_focus.setFocus(tf.text_boxes.items[0].getFocus().id),
                .end => root_focus.setFocus(tf.text_boxes.items[count - 1].getFocus().id),
                else => {},
            }
        }

        fn listInput(self: *This, allocator: std.mem.Allocator, index: usize, key: Key, root_focus: *Focus) !void {
            // up/down (and the scroll wheel) move the selection a row; page up/down
            // jump a fixed amount. right/Enter cross into the detail pane. up from
            // the top row crosses into the header tabs.
            if (inp.rowDelta(key, @intCast(self.listBox(index).children.count()))) |delta| {
                const lb = self.listBox(index);
                const at_top = if (lb.getFocus().child_id) |cid| lb.children.getIndex(cid) == 0 else true;
                if (delta < 0 and at_top) return self.focusHeader(root_focus);
                moveRowFocus(lb, self.listScroll(index), root_focus, delta);
                return;
            }
            switch (key) {
                .enter, .arrow_right => self.focusDetail(index, root_focus),
                // when the window is too narrow to lay out the detail pane beside
                // the list, a click on a row opens it like enter. the row was just
                // selected, so the detail is swapped to it ahead of the build.
                .mouse => |mouse| if (self.resultsBox(index).children.values()[detail_index].rect == null and widget.clickOnSelectedRow(self.listBox(index), root_focus, mouse)) {
                    try self.refreshDetail(allocator, index);
                    self.focusDetail(index, root_focus);
                },
                else => {},
            }
        }

        fn formInput(self: *This, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
            const form = self.formBox() orelse return;
            const cid = form.getFocus().child_id orelse return;
            const cur = form.children.getIndex(cid) orelse return;
            const child = &form.children.values()[cur];

            if (child.widget == .text_input) {
                const text_input = &child.widget.text_input;
                if (text_input.options.multiline and try multilineKeepsKey(text_input, allocator, key))
                    return child.widget.input(allocator, key, root_focus);
            }

            const on_submit = child.widget == .submit_button;
            switch (key) {
                .arrow_up, .back_tab => return if (formStep(form, cur, false)) |i|
                    root_focus.setFocus(form.children.keys()[i])
                else
                    self.focusHeader(root_focus),
                .arrow_down, .tab => return if (formStep(form, cur, true)) |i| root_focus.setFocus(form.children.keys()[i]),
                .enter => if (on_submit) return self.submitForm(allocator),
                .mouse => |mouse| if (on_submit) {
                    if (inp.leftClickOn(root_focus, child.widget.submit_button.buttonId(), mouse)) return self.submitForm(allocator);
                },
                else => {},
            }
            try child.widget.input(allocator, key, root_focus);
        }

        fn confirmationFormInput(self: *This, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
            const form = self.confirmationForm() orelse return;
            const child_id = form.getFocus().child_id orelse return;
            const index = form.children.getIndex(child_id) orelse return;
            switch (key) {
                .arrow_up, .back_tab => if (index > 1)
                    root_focus.setFocus(form.children.keys()[index - 1])
                else
                    self.focusHeader(root_focus),
                .arrow_down, .tab => if (index + 1 < form.children.count()) root_focus.setFocus(form.children.keys()[index + 1]),
                .enter => try self.submitConfirmation(allocator, index),
                .mouse => |mouse| for (form.children.keys()[1..], 1..) |button_id, button_index| {
                    if (inp.leftClickOn(root_focus, button_id, mouse)) {
                        try self.submitConfirmation(allocator, button_index);
                        break;
                    }
                },
                else => {},
            }
        }

        // the multiline hunk inputs keep enter and any up/down that has a row to
        // move to; enter on a "use this" link is a navigation the host follows
        // before this runs.
        fn resolveInput(self: *This, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
            const form = self.formBox() orelse return;
            const cid = form.getFocus().child_id orelse return;
            const cur = form.children.getIndex(cid) orelse return;
            const child = &form.children.values()[cur];

            if (child.widget == .text_input) {
                const ti = &child.widget.text_input;
                if (ti.options.multiline and try multilineKeepsKey(ti, allocator, key))
                    return child.widget.input(allocator, key, root_focus);
            }

            const on_submit = child.widget == .submit_button;

            switch (key) {
                .arrow_up, .back_tab => if (formStep(form, cur, false)) |i| self.focusResolveChild(form, i, root_focus) else self.focusHeader(root_focus),
                .arrow_down, .tab => if (formStep(form, cur, true)) |i| self.focusResolveChild(form, i, root_focus),
                .arrow_left, .arrow_right => switch (child.widget) {
                    .box => |*row| _ = widget.moveInRow(row, root_focus, key == .arrow_right),
                    else => try child.widget.input(allocator, key, root_focus),
                },
                .enter => if (on_submit) try self.submitResolution(allocator),
                .mouse => |mouse| if (on_submit) {
                    if (inp.leftClickOn(root_focus, child.widget.submit_button.buttonId(), mouse)) try self.submitResolution(allocator);
                },
                else => try child.widget.input(allocator, key, root_focus),
            }
        }

        // a multiline input keeps enter and any up/down that has a row to move to
        fn multilineKeepsKey(text_input: *wgt.TextInput, allocator: std.mem.Allocator, key: Key) !bool {
            return switch (key) {
                .enter => true,
                .arrow_up => !try text_input.cursorOnFirstRow(allocator),
                .arrow_down => !try text_input.cursorOnLastRow(allocator),
                else => false,
            };
        }

        // the neighboring form control, skipping spacers and blank rows
        fn formStep(form: *wgt.Box(Widget), cur: usize, down: bool) ?usize {
            var i = cur;
            while (true) {
                if (down) {
                    i += 1;
                    if (i >= form.children.count()) return null;
                } else {
                    if (i == 0) return null;
                    i -= 1;
                }
                const child = &form.children.values()[i];
                if (child.hidden) continue;
                switch (child.widget) {
                    .spacer, .text => continue,
                    else => return i,
                }
            }
        }

        // focus the resolve-form child at `i` (a version row focuses its selected
        // child) and keep it visible on the terminal
        fn focusResolveChild(self: *This, form: *wgt.Box(Widget), i: usize, root_focus: *Focus) void {
            const child = &form.children.values()[i];
            switch (child.widget) {
                .box => |*row| root_focus.setFocus(row.getFocus().child_id orelse form.children.keys()[i]),
                else => root_focus.setFocus(form.children.keys()[i]),
            }
            if (self.session.is_terminal) {
                if (self.resolveScroll()) |sc| {
                    if (child.rect) |rect| sc.scrollToRect(rect);
                }
            }
        }

        // re-emit the conflicted thread's event with the resolved content; any
        // event on the thread settles its conflict entry. this is the terminal
        // path; the web posts the form to the resolve route.
        fn submitResolution(self: *This, allocator: std.mem.Allocator) !void {
            if (comptime wasm) return;
            const io = self.session.io orelse return;
            const src = self.data.repo_source orelse return;
            const entry = self.data.selectedThread() orelse return;
            const author = ((try self.session.authorize(self.data.identity, .write, kind)) orelse return).author;
            const form = self.formBox() orelse return;

            // gather the inputs by name; the d<n> hunk inputs appear in chunk order
            var title: ?[]u8 = null;
            var labels: ?[]u8 = null;
            var hunks: std.ArrayList([]const u8) = .empty;
            defer {
                if (title) |t| allocator.free(t);
                if (labels) |t| allocator.free(t);
                for (hunks.items) |h| allocator.free(h);
                hunks.deinit(allocator);
            }
            for (form.children.values()) |*child| switch (child.widget) {
                .text_input => |*ti| {
                    const text = try ti.text(allocator);
                    errdefer allocator.free(text);
                    if (std.mem.eql(u8, ti.options.name, "title")) {
                        title = text;
                    } else if (std.mem.eql(u8, ti.options.name, "labels")) {
                        labels = text;
                    } else {
                        try hunks.append(allocator, text);
                    }
                },
                else => {},
            };

            const id_bytes = try evt.parseEventId(entry.id);

            switch (src.repo_kind) {
                inline else => |repo_kind| {
                    var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, src.localInitOpts());
                    defer any_repo.deinit(io, allocator);
                    switch (any_repo) {
                        inline else => |*repo| {
                            var resolution: Event.Resolve = .{
                                .title = title,
                                .labels = labels,
                                .hunks = hunks.items,
                            };
                            if (comptime @hasField(Event.Resolve, "theirs")) resolution.theirs = self.data.theirs_picks;
                            const change = Event.Update{ .resolve = resolution };
                            Event.update(self.session.eventHost(), repo_kind, repo.self_repo_opts, io, allocator, repo, &id_bytes, change, author) catch |err| switch (err) {
                                // leave the form up for correction
                                error.InvalidFields => return,
                                else => |e| return e,
                            };
                        },
                    }
                },
            }

            const route = listRoute(self.data.identity, entryStatus(entry.*), entry.id) orelse return;
            try self.session.navigate(route);
        }

        // commit a new or edited comment and navigate to its permalink. this is the
        // terminal path; the web posts the form to its comment route.
        fn submitComment(self: *This, allocator: std.mem.Allocator) !void {
            if (comptime wasm) return;
            const io = self.session.io orelse return;
            const src = self.data.repo_source orelse return;
            const actor = (try self.session.authorize(self.data.identity, .read, kind)) orelse return;
            const author = actor.author;
            const form = self.formBox() orelse return;
            const body_input = try formField(form, "body");
            const body = try body_input.text(allocator);
            defer allocator.free(body);
            if (!evt.Comment.fieldsValid(body)) return;

            var thread_id: [evt.event_id_size * 2]u8 = undefined;
            @memcpy(&thread_id, self.data.selected_id);
            const parent_id = if (self.data.comment_id.len == 0) thread_id else blk: {
                var parent: [evt.event_id_size * 2]u8 = undefined;
                @memcpy(&parent, self.data.comment_id);
                break :blk parent;
            };
            var event_id_hex: [evt.event_id_size * 2]u8 = undefined;
            const editing = self.data.view == .edit_comment;
            if (editing) {
                const comment_id = evt.parseEventId(self.data.comment_id) catch return;
                if (!try src.canModify(io, allocator, actor, .comment, &comment_id)) return;
            }
            switch (src.repo_kind) {
                inline else => |repo_kind| {
                    var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, src.localInitOpts());
                    defer any_repo.deinit(io, allocator);
                    switch (any_repo) {
                        inline else => |*repo| if (editing) {
                            const comment_id = evt.parseEventId(self.data.comment_id) catch return;
                            try evt.Comment.update(self.session.eventHost(), repo_kind, repo.self_repo_opts, io, allocator, repo, kind, &thread_id, &comment_id, body, author);
                            event_id_hex = std.fmt.bytesToHex(comment_id, .lower);
                        } else {
                            event_id_hex = try evt.Comment.create(self.session.eventHost(), repo_kind, repo.self_repo_opts, io, allocator, repo, kind, &thread_id, &parent_id, body, author);
                        },
                    }
                },
            }

            body_input.clear(allocator);
            const route = ui.RoutablePage.repoThreadCommentRoute(kind, self.data.identity, &thread_id, &event_id_hex, 0) orelse return;
            try self.session.navigate(route);
        }

        // terminal form submissions; the web posts to the forms' routes instead
        fn submitForm(self: *This, allocator: std.mem.Allocator) !void {
            switch (self.data.view) {
                .new_comment, .edit_comment => try self.submitComment(allocator),
                .edit => try self.submitEditedThread(allocator),
                else => try self.submitNewThread(allocator),
            }
        }

        // commit the new thread to the repo's events branch and navigate to it.
        // this is the terminal path; the web posts the form to the thread route,
        // so the wasm side never runs (or compiles) the repo access below.
        fn submitNewThread(self: *This, allocator: std.mem.Allocator) !void {
            if (comptime wasm) return;
            const io = self.session.io orelse return;
            const src = self.data.repo_source orelse return;
            const actor = (try self.session.authorize(self.data.identity, .read, kind)) orelse return;

            const form = self.threadForm() orelse return;
            const title_input = try formField(form, "title");
            const labels_input = try formField(form, "labels");
            const description_input = try formField(form, "description");

            const title = try title_input.text(allocator);
            defer allocator.free(title);
            const labels = try labels_input.text(allocator);
            defer allocator.free(labels);
            const description = try description_input.text(allocator);
            defer allocator.free(description);
            const target_branch = if (comptime supports_drafts) try (try formField(form, "target_branch")).text(allocator) else "";
            defer if (comptime supports_drafts) allocator.free(target_branch);

            if (!Event.fieldsValid(title, labels)) {
                if (!evt.titleValid(title)) try self.rememberThreadFeedback(.required_title, title, labels, description, target_branch);
                return;
            }

            if (comptime supports_drafts) {
                const source = formWidget(form, .patch_source) orelse return error.MissingFormField;
                const source_branch = switch (source.selectedKind()) {
                    .fork => null,
                    .branch => try source.field().text(allocator),
                };
                defer if (source_branch) |branch| allocator.free(branch);
                const event_id_hex = Data.create(self.data, self.session, allocator, actor, title, labels, description, target_branch, source_branch) catch |err| {
                    const failure = FeedbackFailure.fromError(err) orelse return err;
                    try self.rememberThreadFeedback(failure, title, labels, description, target_branch);
                    return;
                };
                title_input.clear(allocator);
                labels_input.clear(allocator);
                description_input.clear(allocator);
                (try formField(form, "target_branch")).clear(allocator);
                const route = ui.RoutablePage.repoThreadCommentsRoute(kind, self.data.identity, &event_id_hex, 0) orelse return;
                try self.session.navigate(route);
                return;
            }

            var id_bytes: [evt.event_id_size]u8 = undefined;
            io.random(&id_bytes);
            const event_id_hex = std.fmt.bytesToHex(id_bytes, .lower);

            const event = evt.EventWithId{
                .id = event_id_hex,
                .timestamp = @intCast(std.Io.Timestamp.now(io, .real).toSeconds()),
                .author = actor.author,
                .event = @unionInit(evt.Event, @tagName(kind), Event{
                    .title = title,
                    .description = description,
                    .labels = labels,
                }),
            };

            switch (src.repo_kind) {
                inline else => |repo_kind| {
                    var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, src.localInitOpts());
                    defer any_repo.deinit(io, allocator);
                    switch (any_repo) {
                        inline else => |*repo| try evt.consume(self.session.eventHost(), .repo, repo_kind, repo.self_repo_opts, io, allocator, repo, evt.events_ref, &.{event}),
                    }
                },
            }

            // wipe the form so a return visit starts fresh
            title_input.clear(allocator);
            labels_input.clear(allocator);
            description_input.clear(allocator);

            const route = listRoute(self.data.identity, @fromBackingInt(@intCast(0)), &event_id_hex) orelse return;
            try self.session.navigate(route);
        }

        // re-emit the selected thread's event with the form's content (status
        // preserved), then reload the thread's page. this is the terminal path;
        // the web posts the form to the edit route.
        fn submitEditedThread(self: *This, allocator: std.mem.Allocator) !void {
            if (comptime wasm) return;
            const io = self.session.io orelse return;
            const entry = self.data.selectedThread() orelse return;
            const actor = (try self.session.authorize(self.data.identity, .read, kind)) orelse return;
            const author = actor.author;

            const form = self.threadForm() orelse return;
            const title_input = try formField(form, "title");
            const labels_input = try formField(form, "labels");
            const description_input = try formField(form, "description");

            const title = try title_input.text(allocator);
            defer allocator.free(title);
            const labels = try labels_input.text(allocator);
            defer allocator.free(labels);
            const description = try description_input.text(allocator);
            defer allocator.free(description);
            const target_branch = if (comptime supports_drafts) try (try formField(form, "target_branch")).text(allocator) else "";
            defer if (comptime supports_drafts) allocator.free(target_branch);

            if (!Event.fieldsValid(title, labels)) {
                if (!evt.titleValid(title)) try self.rememberThreadFeedback(.required_title, title, labels, description, target_branch);
                return;
            }
            const src = self.data.repo_source orelse return;

            if (comptime supports_drafts) {
                if (entryDraft(entry.*)) {
                    self.data.editDraft(self.session, allocator, author, entry.id, title, labels, description, target_branch) catch |err| {
                        const failure = FeedbackFailure.fromError(err) orelse return err;
                        try self.rememberThreadFeedback(failure, title, labels, description, target_branch);
                        return;
                    };
                    const route = listRoute(self.data.identity, entryStatus(entry.*), entry.id) orelse return;
                    try self.session.navigate(route);
                    return;
                }
            }

            const id_bytes = try evt.parseEventId(entry.id);
            if (!try src.canModify(io, allocator, actor, kind, &id_bytes)) return;

            switch (src.repo_kind) {
                inline else => |repo_kind| {
                    var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, src.localInitOpts());
                    defer any_repo.deinit(io, allocator);
                    switch (any_repo) {
                        inline else => |*repo| if (supports_drafts) {
                            Event.update(self.session.eventHost(), repo_kind, repo.self_repo_opts, io, allocator, repo, &id_bytes, .{ .fields = .{
                                .title = title,
                                .labels = labels,
                                .description = description,
                                .target_branch = target_branch,
                            } }, author) catch |err| {
                                const failure = FeedbackFailure.fromError(err) orelse return err;
                                try self.rememberThreadFeedback(failure, title, labels, description, target_branch);
                                return;
                            };
                        } else if (has_status)
                            try Event.update(self.session.eventHost(), repo_kind, repo.self_repo_opts, io, allocator, repo, &id_bytes, .{ .fields = .{
                                .title = title,
                                .labels = labels,
                                .description = description,
                            } }, author)
                        else
                            try Event.update(self.session.eventHost(), repo_kind, repo.self_repo_opts, io, allocator, repo, &id_bytes, title, labels, description, author),
                    }
                },
            }

            const route = listRoute(self.data.identity, entryStatus(entry.*), entry.id) orelse return;
            try self.session.navigate(route);
        }

        fn rememberThreadFeedback(self: *This, failure: FeedbackFailure, title: []const u8, labels: []const u8, description: []const u8, target_branch: []const u8) !void {
            const aa = self.session.arena.allocator();
            const source = if (supports_drafts) blk: {
                const form = self.threadForm() orelse break :blk null;
                break :blk formWidget(form, .patch_source);
            } else null;
            self.session.data.form_feedback = @unionInit(ui.Session.FormFeedback, @tagName(feedback_tag), .{
                .failure = failure,
                .fields = if (comptime supports_drafts) .{
                    .title = try aa.dupe(u8, title),
                    .labels = try aa.dupe(u8, labels),
                    .description = try aa.dupe(u8, description),
                    .target_branch = try aa.dupe(u8, target_branch),
                    .source_branch = if (source) |value| try value.field().text(aa) else "",
                    .source_kind = if (source) |value| value.selectedKind() else .fork,
                } else .{
                    .title = try aa.dupe(u8, title),
                    .labels = try aa.dupe(u8, labels),
                    .description = try aa.dupe(u8, description),
                },
            });
        }

        fn submitConfirmation(self: *This, allocator: std.mem.Allocator, button_index: usize) !void {
            switch (confirmation(self.data.view) orelse return) {
                .publish => if (comptime supports_drafts) {
                    if (comptime wasm) return;
                    const entry = self.data.selectedThread() orelse return;
                    if (!entryDraft(entry.*)) return;
                    const author = ((try self.session.authorize(self.data.identity, .read, kind)) orelse return).author;
                    try self.data.publishDraft(self.session, allocator, author, entry.id);
                    const route = listRoute(self.data.identity, @fromBackingInt(@intCast(0)), entry.id) orelse return;
                    try self.session.navigate(route);
                } else unreachable,
                .merge => if (comptime supports_merge) {
                    if (comptime wasm) return;
                    const entry = self.data.selectedThread() orelse return;
                    const revision: evt.Patch.MergeRevision = if (button_index > 1) .squash else .source;
                    if (!Data.canMerge(entry.*, self.session) or entry.mergeability.get(revision) != .clean) return;
                    const author = ((try self.session.authorize(self.data.identity, .write, kind)) orelse return).author;
                    self.data.mergePatch(self.session, allocator, author, entry.id, revision) catch |err| switch (err) {
                        error.MergeConflict, error.MergeCheckUnavailable, error.PatchOutOfDate, error.PatchDataUnavailable => {
                            const route = listRoute(self.data.identity, entryStatus(entry.*), entry.id) orelse return;
                            try self.session.navigate(route);
                            return;
                        },
                        else => return err,
                    };
                    const merged = std.meta.stringToEnum(Status, "merged") orelse return;
                    const route = listRoute(self.data.identity, merged, entry.id) orelse return;
                    try self.session.navigate(route);
                } else unreachable,
                .remove => try self.submitRemove(allocator),
            }
        }

        fn submitRemove(self: *This, allocator: std.mem.Allocator) !void {
            const attachment_id = self.session.data.current_page.threadAttachment();
            if (attachment_id.len != 0) return self.removeEvent(allocator, .attach, evt.parseEventId(attachment_id) catch return);
            const comment = self.data.comment_id.len != 0;
            const event_id = if (comment) self.data.comment_id else self.data.selected_id;
            const id = evt.parseEventId(event_id) catch return;
            try self.removeEvent(allocator, if (comment) .comment else kind, id);
        }

        fn removeEvent(self: *This, allocator: std.mem.Allocator, event_kind: evt.EventKind, id: [evt.event_id_size]u8) !void {
            if (comptime wasm) return;
            const actor = (try self.session.authorize(self.data.identity, .read, kind)) orelse return;
            const author = actor.author;

            if (comptime supports_drafts) {
                const selected = self.data.selectedThread() orelse return;
                if (event_kind == kind and entryDraft(selected.*)) {
                    try Data.removeDraft(self.session, allocator, author, &id);
                    const route = draftsRoute(self.data.identity) orelse return;
                    try self.session.navigate(route);
                    return;
                }
            }

            const io = self.session.io orelse return;
            const src = self.data.repo_source orelse return;
            if (!try src.canModify(io, allocator, actor, event_kind, &id)) return;
            const thread_id = evt.parseEventId(self.data.selected_id) catch return;

            switch (src.repo_kind) {
                inline else => |repo_kind| {
                    var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, src.localInitOpts());
                    defer any_repo.deinit(io, allocator);
                    switch (any_repo) {
                        inline else => |*repo| try evt.removeInThread(self.session.eventHost(), repo_kind, repo.self_repo_opts, io, allocator, repo, kind, &thread_id, event_kind, &id, author),
                    }
                },
            }

            // back to the thread, or to its list when the thread itself was removed
            const selected = self.data.selectedThread() orelse return;
            const route = listRoute(self.data.identity, entryStatus(selected.*), if (event_kind == kind) "" else self.data.selected_id) orelse return;
            try self.session.navigate(route);
        }

        // enter the detail pane, landing on the way back to the list when it shows
        fn focusDetail(self: *This, index: usize, root_focus: *Focus) void {
            if (widget.listBackId(self.detailFrame(index)) != null) return widget.focusListBack(self.detailFrame(index), root_focus);
            _ = self.detail(index).focusFirst(root_focus);
        }

        // return to the list.
        fn focusList(self: *This, index: usize, root_focus: *Focus) void {
            root_focus.setFocus(self.listScroll(index).getFocus().id);
        }

        // cross to the header tabs above the stack.
        fn focusHeader(self: *This, root_focus: *Focus) void {
            root_focus.setFocus(self.box.children.keys()[header_index]);
        }

        pub fn clearGrid(self: *This) void {
            self.box.clearGrid();
        }

        pub fn getGrid(self: This) ?Grid {
            return self.box.getGrid();
        }

        pub fn getFocus(self: *This) *Focus {
            return self.box.getFocus();
        }

        // for the parent's "scroll up at the top jumps to the header" check: at the
        // top only while the header tabs hold focus, so up from the split
        // crosses into the tabs first.
        pub fn atTop(self: *This) bool {
            return self.headerActive();
        }
    };
}
