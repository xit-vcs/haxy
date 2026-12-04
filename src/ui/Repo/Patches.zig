const std = @import("std");
const builtin = @import("builtin");
const evt = @import("../../event.zig");
const ui = @import("../../ui.zig");
const xit = @import("xit");
const rp = xit.repo;
const hash = xit.hash;
const xitui = xit.xitui;
const wgt = xitui.widget;
const diff3 = @import("../../diff3.zig");
const Comment = @import("Comment.zig");
const Attachment = @import("Attachment.zig");
const thread = ui.widget.thread;
const srch_thrd = @import("../../search_thread.zig");
const fork = @import("../../fork.zig");
const pch = @import("../../patch.zig");

const wasm = builtin.target.cpu.arch == .wasm32;

pub const Source = struct {
    box: wgt.Box(ui.Widget),
    session: *ui.Session,
    selectors: std.enums.EnumMap(Kind, usize),

    pub const Kind = enum { fork, branch };

    pub fn init(allocator: std.mem.Allocator, session: *ui.Session, initial: []const u8, initial_kind: Kind) !Source {
        var box = try wgt.Box(ui.Widget).init(allocator, .{ .border = null, .direction = .horiz });
        errdefer box.deinit(allocator);
        const selected: Kind = if (session.data.host_kind == .local) .branch else initial_kind;
        var selectors: std.enums.EnumMap(Kind, usize) = .{};
        if (session.data.host_kind != .local) {
            for (std.enums.values(Kind)) |kind| {
                const label = switch (kind) {
                    .fork => "from a new fork",
                    .branch => "from an existing branch",
                };
                var selector = try wgt.TextBox.init(allocator, label, .{ .border = .single, .round_corners = true, .wrap_kind = .none });
                errdefer selector.deinit(allocator);
                selector.getFocus().mode = .all;
                try box.children.put(allocator, selector.getFocus().id, .{ .widget = .{ .text_box = selector }, .rect = null, .min_size = .{ .width = label.len + 2, .height = 3 } });
                selectors.put(kind, selector.getFocus().id);
            }
        }
        var input_box = try wgt.TextInput.init(allocator, .{ .top_label = .{ .text = " source branch " }, .name = "source_branch", .round_corners = true, .visible_width = null, .render_content = session.is_terminal });
        errdefer input_box.deinit(allocator);
        input_box.getFocus().mode = .all;
        try input_box.setContent(allocator, initial);
        try box.children.put(allocator, input_box.getFocus().id, .{ .widget = .{ .text_input = input_box }, .rect = null, .min_size = .{ .width = 15, .height = 3 } });
        box.getFocus().child_id = selectors.get(selected) orelse input_box.getFocus().id;
        return .{ .box = box, .session = session, .selectors = selectors };
    }

    pub fn field(self: *Source) *wgt.TextInput {
        for (self.box.children.values()) |*child| switch (child.widget) {
            .text_input => |*text_input| return text_input,
            else => {},
        };
        unreachable;
    }

    // the selection is whichever selector focus last landed on, like every
    // other selection in the ui, so a click (which only moves focus on the
    // web) selects. the branch text input is only reachable while branch is
    // selected, so focus on it means branch too.
    pub fn selectedKind(self: *Source) Kind {
        const current = self.box.getFocus().child_id orelse return .branch;
        var iter = self.selectors.iterator();
        while (iter.next()) |selector| {
            if (selector.value.* == current) return selector.key;
        }
        return .branch;
    }

    pub fn deinit(self: *Source, allocator: std.mem.Allocator) void {
        self.box.deinit(allocator);
    }

    pub fn clearGrid(self: *Source) void {
        self.box.clearGrid();
    }

    pub fn getGrid(self: Source) ?xitui.grid.Grid {
        return self.box.getGrid();
    }

    pub fn getFocus(self: *Source) *xitui.focus.Focus {
        return self.box.getFocus();
    }

    pub fn build(self: *Source, allocator: std.mem.Allocator, constraint: xitui.layout.Constraint, root_focus: *xitui.focus.Focus) !void {
        self.clearGrid();
        const selected = self.selectedKind();
        for (self.box.children.keys(), self.box.children.values()) |id, *child| switch (child.widget) {
            .text_input => child.hidden = selected == .fork,
            .text_box => |*selector| selector.options.border = if (id == self.selectors.get(selected)) .single else .hidden,
            else => {},
        };
        try self.box.build(allocator, constraint, root_focus);
        if (!self.session.is_terminal) {
            try self.session.text_inputs.put(self.session.arena.allocator(), self.field().getFocus().id, self.field());
        }
    }

    pub fn input(self: *Source, allocator: std.mem.Allocator, key: xitui.input.Key, root_focus: *xitui.focus.Focus) !void {
        const current = self.box.getFocus().child_id orelse return;
        const text_input = self.field();
        if (current == text_input.getFocus().id) {
            if (key == .arrow_left) {
                if (self.selectors.get(.branch)) |id| {
                    root_focus.setFocus(id);
                    return;
                }
            }
            return text_input.input(allocator, key, root_focus);
        }

        var iter = self.selectors.iterator();
        var previous: ?Kind = null;
        while (iter.next()) |selector| {
            if (selector.value.* == current) break;
            previous = selector.key;
        } else return;
        switch (key) {
            .arrow_left => if (previous) |kind| root_focus.setFocus(self.selectors.get(kind) orelse return),
            // past the last selector (branch) lies its text input
            .arrow_right => if (iter.next()) |next| root_focus.setFocus(next.value.*) else root_focus.setFocus(text_input.getFocus().id),
            .enter => if (self.selectedKind() == .branch) root_focus.setFocus(text_input.getFocus().id),
            else => {},
        }
    }
};

// how many patches one window shows before a "next" link appears.
pub const page_size = 20;

// how many labels the labels view shows at most.
pub const max_labels = 1000;

// one patch from the repo's consumed event database, with its hex event id
// (the id lives in the event envelope, not the payload).
pub const PatchWithId = struct {
    id: []const u8,
    record: evt.Patch.Record,
    // the creation commit's author
    author: ui.Author = .unknown,
    // whether the patch has an unresolved merge conflict
    conflicted: bool = false,
    comments: Comment.Window = .empty,
    attachments: []const Attachment.WithId = &.{},
    assignees: []const ui.Assignee = &.{},
    // whether the viewer may change the thread, computed here so the web ui has it
    can_modify: bool = false,
    // the viewer's notify button, null when hidden
    notify_action: ?ui.NotifyAction = null,
    draft: bool = false,
    revision_oid: []const u8 = "",
    base_oid: []const u8 = "",
    commit_count: ?u64 = null,
    no_changes: bool = false,
    fork_exists: bool = false,
    // the url identity of the fork backing the patch: its forker and the repo name it was forked under
    fork_identity: []const u8 = "",
    // whether the fork's target is gone, which leaves the fork fetchable but not pushable
    target_deleted: bool = false,
    mergeability: pch.Mergeability = .{},
};

pub const Entry = PatchWithId;

// one side of a conflicted field: its value and who set it
pub const Side = struct {
    text: []const u8,
    author: ui.Author = .unknown,
};

pub const FieldConflict = struct {
    ours: Side,
    theirs: Side,
};

// the selected patch's conflict, read for the resolve view. ours is the live
// record; the chunks split the description against the merge base.
pub const Conflict = struct {
    title: ?FieldConflict = null,
    labels: ?FieldConflict = null,
    status: ?FieldConflict = null,
    revision: ?FieldConflict = null,
    target_branch: ?FieldConflict = null,
    description: ?struct {
        chunks: []const diff3.Chunk,
        ours_author: ui.Author = .unknown,
        theirs_author: ui.Author = .unknown,
    } = null,
};

// one status's windowed listing.
pub const Window = struct {
    items: []const PatchWithId,
    // the id of the previous window's first patch, or null when this window
    // is already the first.
    prev_id: ?[]const u8,
    // the id of the next window's first patch, or null when this is the last
    // window.
    next_id: ?[]const u8,
    // how many patches the listing holds across all windows.
    count: usize,
    // whether a search stopped counting at its cap, so `count` is a floor.
    more: bool = false,

    pub const empty: Window = .{ .items = &.{}, .prev_id = null, .next_id = null, .count = 0 };
};

// "owner:name", so the view can build /owner:name/patches/... links.
identity: []const u8,
default_target_branch: []const u8 = "",
// the decoded query the lists are filtered to, or null when unfiltered.
search: ?[]const u8 = null,
// the hex event id of the patch its status's window is rooted at ("" = the
// first window), mirrored into the url.
selected_id: []const u8,
// the comment shown in the selected patch's detail pane.
comment_id: []const u8,
// the selected patch's comment window (0 = the first window).
comments_start: usize,
// the selected comment and its immediate replies.
comment_page: ?Comment.Permalink = null,
// who the page is built for, null when logged out
viewer: ?ui.Viewer = null,
open: Window,
closed: Window,
merged: Window,
drafts: Window,
// the conflicted patches' listing; its count also gates the conflicts tab.
conflicts: Window,
// the selected patch's conflict, set when the page shows the resolve view.
conflict: ?Conflict = null,
// the resolve view's comma-separated fields prefilled from their side,
// mirrored from the url.
theirs_picks: []const u8 = "",
// the view the page shows initially (a selected patch's status overrides the route's)
view: ui.RoutablePage.PatchesView,
// the /description page: the detail pane shows the selected patch's whole
// description behind a back link.
description_page: bool = false,
// every label in the repo, in sorted order, for the labels view.
labels: []const []const u8,
// the on-disk repo this page was read from, for the terminal submit path
// (the web posts the new-patch form to the patch route instead).
repo_source: ?ui.RepoSource = null,
repo_id: ?[evt.event_id_size]u8 = null,

const Self = @This();

pub const Event = evt.Patch;
pub const Status = evt.Patch.StatusKind;
pub const ViewKind = ui.RoutablePage.PatchesView;
pub const thread_name = "patch";
pub const header_widget_name = "repo_patches_header";

pub fn statusKind(event: Event) Status {
    return event.status.kind();
}

pub fn listRoute(identity: []const u8, status: Status, selected: []const u8) ?ui.RoutablePage {
    return ui.RoutablePage.repoPatchesRoute(identity, status, selected);
}

pub fn commitsRoute(identity: []const u8, entry: PatchWithId) !?ui.RoutablePage {
    if (entry.fork_exists and entry.record.event.status.kind() != .merged)
        return ui.RoutablePage.forkCommitsRoute(entry.fork_identity, entry.id, "") orelse error.RouteTooLong;
    if (entry.revision_oid.len == 0 or entry.base_oid.len == 0) return null;
    return ui.RoutablePage.repoCommitsRoute(identity, .object, entry.revision_oid, entry.base_oid) orelse error.RouteTooLong;
}

pub fn diffRoute(identity: []const u8, entry: PatchWithId) !?ui.RoutablePage {
    const patch = entry.record.event;
    const revision_id = switch (patch.status) {
        // merged patches show what actually landed, including conflict resolutions
        .merged => |merged| merged.patchrev_id,
        .open, .closed => blk: {
            if (entry.fork_exists) return ui.RoutablePage.forkDiffRoute(entry.fork_identity, entry.id, "", "", 0, "") orelse error.RouteTooLong;
            if (patch.source_branch == null) return null;
            break :blk (patch.revision orelse return null).id;
        },
    };
    return ui.RoutablePage.repoPatchRevDiffRoute(identity, &revision_id, 0, "") orelse error.RouteTooLong;
}

pub fn draftsRoute(identity: []const u8) ?ui.RoutablePage {
    return ui.RoutablePage.repoPatchesDraftsRoute(identity);
}

pub fn conflictsRoute(identity: []const u8, selected: []const u8) ?ui.RoutablePage {
    return ui.RoutablePage.repoPatchesConflictsRoute(identity, selected);
}

pub fn resolveRoute(identity: []const u8, selected: []const u8, picks: []const u8) ?ui.RoutablePage {
    return ui.RoutablePage.repoPatchesResolveRoute(identity, selected, picks);
}

pub fn publishRoute(identity: []const u8, selected: []const u8) ?ui.RoutablePage {
    return ui.RoutablePage.repoPatchPublishRoute(identity, selected);
}

pub fn mergeRoute(identity: []const u8, selected: []const u8) ?ui.RoutablePage {
    return ui.RoutablePage.repoPatchMergeRoute(identity, selected);
}

pub fn canMerge(entry: Entry, session: *const ui.Session) bool {
    return !entry.draft and
        (entry.fork_exists or entry.record.event.source_branch != null) and
        !entry.conflicted and
        entry.record.event.revision != null and
        entry.record.event.status.kind() == .open and
        session.data.host_kind == .server;
}

pub fn create(
    data: *const Self,
    session: *ui.Session,
    allocator: std.mem.Allocator,
    actor: ui.Actor,
    title: []const u8,
    labels: []const u8,
    description: []const u8,
    target_branch: []const u8,
    source_branch: ?[]const u8,
) ![evt.event_id_size * 2]u8 {
    if (!evt.Patch.fieldsValid(title, labels)) return error.InvalidFields;
    const io = session.io orelse return error.NotFound;
    const repo_source = data.repo_source orelse return error.NotFound;
    var id_bytes: [evt.event_id_size]u8 = undefined;
    io.random(&id_bytes);
    const id = std.fmt.bytesToHex(id_bytes, .lower);
    if (source_branch) |branch| {
        switch (repo_source.repo_kind) {
            inline else => |repo_kind| {
                var any_repo = try rp.AnyRepo(repo_kind, .{}).open(io, allocator, repo_source.localInitOpts());
                defer any_repo.deinit(io, allocator);
                switch (any_repo) {
                    inline else => |*repo| try pch.writeBranchPatch(session.eventHost(), repo_kind, repo.self_repo_opts, io, allocator, repo, id, .{
                        .title = title,
                        .labels = labels,
                        .description = description,
                        .target_branch = target_branch,
                        .source_branch = branch,
                    }, null, actor.author),
                }
            },
        }
        return id;
    }
    if (session.data.host_kind == .local) return error.InvalidSourceBranch;
    const users_path = session.users_path orelse return error.NotFound;
    const user_id = actor.user_id orelse return error.NotFound;
    const repo_id = data.repo_id orelse return error.NotFound;
    const repo_user_id = actor.repo_user_id orelse return error.NotFound;
    const identity = ui.RoutablePage.RepoIdentity.parse(data.identity) orelse return error.NotFound;
    if (!evt.Patch.branchValid(target_branch) or !try repo_source.hasBranch(io, allocator, target_branch)) return error.InvalidTargetBranch;
    const fork_path = try fork.create(.{}, io, allocator, users_path, .{
        .id = id,
        .user_id = user_id,
        .repo_id = repo_id,
        .repo_user_id = repo_user_id,
        .repo_name = identity.name,
        .title = title,
        .description = description,
        .labels = labels,
        .target_branch = target_branch,
        .author = actor.author,
        .timestamp = @intCast(std.Io.Timestamp.now(io, .real).toSeconds()),
    });
    allocator.free(fork_path);
    return id;
}

pub fn publishDraft(data: *const Self, session: *ui.Session, allocator: std.mem.Allocator, author: evt.CommitAuthor, id: []const u8) !void {
    const io = session.io orelse return error.NotFound;
    const server = switch (session.eventHost()) {
        .server => |server| server,
        .local => return error.NotFound,
    };
    const admin_repo = session.admin_repo orelse return error.NotFound;
    const repo_source = data.repo_source orelse return error.NotFound;
    const repo_id = data.repo_id orelse return error.NotFound;
    const user_id = session.userId() orelse return error.NotFound;
    const patch_id = evt.parseEventId(id) catch return error.NotFound;

    const id_hex = std.fmt.bytesToHex(patch_id, .lower);
    var target_repo = try rp.AnyRepo(.xit, .{}).open(io, allocator, repo_source.localInitOpts());
    defer target_repo.deinit(io, allocator);
    switch (target_repo) {
        inline else => |*repo| try pch.publish(repo.self_repo_opts, io, allocator, server, admin_repo, repo, .{
            .id = id_hex,
            .user_id = user_id,
            .repo_id = repo_id,
            .author = author,
            .timestamp = @intCast(std.Io.Timestamp.now(io, .real).toSeconds()),
        }),
    }
}

pub fn mergePatch(data: *const Self, session: *ui.Session, allocator: std.mem.Allocator, author: evt.CommitAuthor, id: []const u8, revision: evt.Patch.MergeRevision) !void {
    const io = session.io orelse return error.NotFound;
    const server = switch (session.eventHost()) {
        .server => |server| server,
        .local => return error.NotFound,
    };
    const repo_source = data.repo_source orelse return error.NotFound;
    if (repo_source.repo_kind != .xit) return error.NotFound;
    const patch_id = evt.parseEventId(id) catch return error.NotFound;

    const id_hex = std.fmt.bytesToHex(patch_id, .lower);
    var target_repo = try rp.AnyRepo(.xit, .{}).open(io, allocator, repo_source.localInitOpts());
    defer target_repo.deinit(io, allocator);
    switch (target_repo) {
        inline else => |*repo| try pch.mergeAndRemoveFork(repo.self_repo_opts, io, allocator, server, repo, .{
            .id = id_hex,
            .revision = revision,
            .author = author,
            .timestamp = @intCast(std.Io.Timestamp.now(io, .real).toSeconds()),
        }),
    }
}

pub fn editDraft(
    data: *const Self,
    session: *ui.Session,
    allocator: std.mem.Allocator,
    author: evt.CommitAuthor,
    id: []const u8,
    title: []const u8,
    labels: []const u8,
    description: []const u8,
    target_branch: []const u8,
) !void {
    const io = session.io orelse return error.NotFound;
    const users_path = session.users_path orelse return error.NotFound;
    const admin_repo = session.admin_repo orelse return error.NotFound;
    const repo_id = data.repo_id orelse return error.NotFound;
    const repo_source = data.repo_source orelse return error.NotFound;
    const user_id = session.userId() orelse return error.NotFound;
    const patch_id = evt.parseEventId(id) catch return error.NotFound;
    if (!evt.Patch.branchValid(target_branch) or !try repo_source.hasBranch(io, allocator, target_branch)) return error.InvalidTargetBranch;

    const id_hex = std.fmt.bytesToHex(patch_id, .lower);
    if (!try pch.editDraft(.{}, io, allocator, users_path, admin_repo, .{
        .id = id_hex,
        .user_id = user_id,
        .repo_id = repo_id,
        .title = title,
        .labels = labels,
        .description = description,
        .target_branch = target_branch,
        .author = author,
        .timestamp = @intCast(std.Io.Timestamp.now(io, .real).toSeconds()),
    })) return error.NotFound;
}

pub fn removeDraft(session: *ui.Session, allocator: std.mem.Allocator, author: evt.CommitAuthor, id: *const [evt.event_id_size]u8) !void {
    const io = session.io orelse return error.NotFound;
    const users_path = session.users_path orelse return error.NotFound;
    const user_id = session.userId() orelse return error.NotFound;

    const id_hex = std.fmt.bytesToHex(id.*, .lower);
    try fork.remove(io, allocator, users_path, &user_id, &id_hex, author);
}

// `status`'s windowed listing.
pub fn window(self: *const Self, status: Status) *const Window {
    return switch (status) {
        .open => &self.open,
        .closed => &self.closed,
        .merged => &self.merged,
    };
}

// whether `field` (a field name or "d<n>" hunk name) is listed in the url's
// theirs: picks.
pub fn theirsPicked(self: *const Self, field: []const u8) bool {
    var it = std.mem.splitScalar(u8, self.theirs_picks, ',');
    while (it.next()) |pick| {
        if (std.mem.eql(u8, pick, field)) return true;
    }
    return false;
}

// the patch `selected_id` names, in whichever window holds it.
pub fn selectedThread(self: *const Self) ?*const PatchWithId {
    if (self.selected_id.len == 0) return null;
    for ([_]*const Window{ &self.open, &self.closed, &self.merged, &self.drafts }) |win| {
        for (win.items) |*entry| {
            if (std.mem.eql(u8, entry.id, self.selected_id)) return entry;
        }
    }
    return null;
}

// an empty listing, for the wasm / no-repo paths.
pub fn emptyResult(aa: std.mem.Allocator, identity: []const u8, search: []const u8, selected_id: []const u8, comment_id: []const u8, comments_start: usize, theirs_picks: []const u8, view: ui.RoutablePage.PatchesView) !Self {
    return .{
        .identity = try aa.dupe(u8, identity),
        .default_target_branch = "",
        .search = if (search.len == 0) null else std.Uri.percentDecodeInPlace(try aa.dupe(u8, search)),
        .selected_id = try aa.dupe(u8, selected_id),
        .comment_id = try aa.dupe(u8, comment_id),
        .comments_start = comments_start,
        .open = .empty,
        .closed = .empty,
        .merged = .empty,
        .drafts = .empty,
        .conflicts = .empty,
        .theirs_picks = try aa.dupe(u8, theirs_picks),
        // a description url shows a status list, the patch's own status
        // picking it once the patch is read; conflicts and resolve urls also
        // start there, upgraded by init when the conflict data exists.
        .view = switch (view) {
            .description, .conflicts, .resolve => .open,
            else => view,
        },
        .description_page = view == .description,
        .labels = &.{},
    };
}

pub fn detailResult(aa: std.mem.Allocator, identity: []const u8, entry: PatchWithId) !Self {
    var result = try emptyResult(aa, identity, "", entry.id, "", 0, "", .open);
    const items = try aa.dupe(PatchWithId, &.{entry});
    const detail_window = Window{ .items = items, .prev_id = null, .next_id = null, .count = 1 };
    if (entry.draft) {
        result.drafts = detail_window;
        result.view = .drafts;
    } else switch (entry.record.event.status) {
        .open => result.open = detail_window,
        .closed => {
            result.closed = detail_window;
            result.view = .closed;
        },
        .merged => {
            result.merged = detail_window;
            result.view = .merged;
        },
    }
    return result;
}

// read one window per status of an opened repo's patches (filtered to the
// search when set), ordered by creation (newest first). the window of the patch
// `selected_id` names starts at it ("" = the beginning). a git repo reads the
// event db next to it (synced from the events branch on each page build); a
// xit repo reads its own db.
pub fn init(
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    arena: *std.heap.ArenaAllocator,
    repo: *rp.Repo(repo_kind, repo_opts),
    io: std.Io,
    // the admin db's moment, for resolving author emails to user names (null
    // in local mode, which has no users)
    admin_moment: ?evt.AdminDB.HashMap(.read_only),
    session: *ui.Session,
    repo_id_maybe: ?[evt.event_id_size]u8,
    identity: []const u8,
    target_branch: []const u8,
    search: []const u8,
    selected_id: []const u8,
    comment_id: []const u8,
    comments_start: usize,
    theirs_picks: []const u8,
    view: ui.RoutablePage.PatchesView,
    viewer: ?ui.Viewer,
) !Self {
    const allowed_view: ui.RoutablePage.PatchesView = if (session.local != null and view == .drafts) .open else view;
    var empty = try emptyResult(arena.allocator(), identity, search, selected_id, comment_id, comments_start, theirs_picks, allowed_view);
    empty.default_target_branch = try arena.allocator().dupe(u8, target_branch);
    // the early returns below still let the viewer write
    empty.viewer = viewer;

    const aa = arena.allocator();
    const DB = evt.EventDB(repo_opts.hash);
    const rooted = empty.selected_id.len != 0;
    const drafts_window = if (admin_moment) |admin|
        if (repo_id_maybe) |repo_id|
            if (session.data.user_id != null and session.users_path != null)
                try loadDraftWindow(repo_kind, repo_opts, arena, session, admin, &repo_id, empty.selected_id, repo)
            else
                Window.empty
        else
            Window.empty
    else
        Window.empty;
    var draft_selected = false;
    if (rooted) for (drafts_window.items) |item| {
        if (std.mem.eql(u8, item.id, empty.selected_id)) {
            draft_selected = true;
            break;
        }
    };
    empty.drafts = drafts_window;
    if (draft_selected and view != .edit and view != .publish and view != .remove) empty.view = .drafts;

    // an explicitly named published patch that doesn't exist is a bad url
    // (NotFound -> 404); drafts, labels, and bare routes can use the empty fallback.
    const strict = rooted and !draft_selected;

    // a repo with no consumed events has no moment yet.
    const gpa = arena.child_allocator;
    var event_db_maybe: ?evt.LocalEventDB(repo_opts.hash) = if (repo_kind == .git) try evt.LocalEventDB(repo_opts.hash).openReadOnly(io, gpa, repo.core.repo_dir) else null;
    defer if (event_db_maybe) |*event_db| event_db.deinit(io, gpa);
    const haxy_moment = (if (event_db_maybe) |*event_db|
        evt.currentMomentFromDb(repo_opts.hash, event_db.db)
    else if (repo_kind == .git)
        return empty
    else
        evt.currentMoment(repo_opts, repo)) catch {
        if (strict) return error.NotFound;
        return empty;
    };

    // each status's listing intersects every label's set.
    // patches have no assignees, so an assignee term lists nothing.
    const filters = try srch_thrd.parseFilters(aa, empty.search orelse "");
    const extra_sets: ?[]const DB.SortedSet(.read_only) = if (filters.assignees.len == 0) &.{} else null;
    const open_sets = try thread.statusSets(Self, repo_opts.hash, aa, haxy_moment, filters.labels, extra_sets, .open);
    const closed_sets = try thread.statusSets(Self, repo_opts.hash, aa, haxy_moment, filters.labels, extra_sets, .closed);
    const merged_sets = try thread.statusSets(Self, repo_opts.hash, aa, haxy_moment, filters.labels, extra_sets, .merged);

    const event_id_to_patch_cursor = try haxy_moment.getCursor(hash.hashInt(repo_opts.hash, evt.Patch.record_map_key)) orelse {
        if (strict) return error.NotFound;
        return empty;
    };
    const event_id_to_patch = try DB.HashMap(.read_only).init(event_id_to_patch_cursor);

    // the conflicted patches' container: a set view for membership and
    // windowing, a map view for the resolve entry, over the same cursor.
    var conflict_set: ?DB.SortedSet(.read_only) = null;
    var conflicts_map: ?DB.SortedMap(.read_only) = null;
    if (try haxy_moment.getCursor(hash.hashInt(repo_opts.hash, evt.Patch.conflicts_key))) |cursor| {
        conflict_set = try DB.SortedSet(.read_only).init(cursor);
        conflicts_map = try DB.SortedMap(.read_only).init(cursor);
    }

    // a named patch roots its own status's window at itself (the conflicts
    // view's window instead); the other windows start at the beginning.
    var resolved_view = empty.view;
    var open_root: ?[]const u8 = null;
    var closed_root: ?[]const u8 = null;
    var merged_root: ?[]const u8 = null;
    var conflicts_root: ?[]const u8 = null;
    var conflict_data: ?Conflict = null;
    if (rooted and !draft_selected) {
        const id_bytes = evt.parseEventId(empty.selected_id) catch return error.NotFound;
        const patch_cursor = try event_id_to_patch.getCursor(hash.hashInt(repo_opts.hash, &id_bytes)) orelse return error.NotFound;
        const patch_map = try DB.HashMap(.read_only).init(patch_cursor);
        const patch_event = try evt.read(evt.Patch.Record, DB, repo_opts.hash, arena, patch_map);
        const order_key = try aa.dupe(u8, &evt.orderKeyDesc(patch_event.created_order, &id_bytes));

        if (view == .conflicts) {
            // the id roots the conflicts window, so it must be conflicted
            const set = conflict_set orelse return error.NotFound;
            if (!try set.contains(order_key)) return error.NotFound;
            conflicts_root = order_key;
        } else {
            // the named patch must be in every set its window intersects (a
            // filtered url can name a patch the filters leave out).
            const sets = switch (patch_event.event.status) {
                .open => open_sets,
                .closed => closed_sets,
                .merged => merged_sets,
            };
            if (!try thread.inEverySet(DB, sets, order_key)) return error.NotFound;

            switch (patch_event.event.status) {
                .open => open_root = order_key,
                .closed => closed_root = order_key,
                .merged => merged_root = order_key,
            }
            // form urls keep their view; otherwise the patch's status picks it.
            if (view != .edit and view != .merge and view != .new_comment and view != .edit_comment and view != .remove) resolved_view = switch (patch_event.event.status) {
                .open => .open,
                .closed => .closed,
                .merged => .merged,
            };

            // a resolve url shows the resolve view only while the patch still
            // has a conflict entry; otherwise the status list stands. the
            // wasm client renders from the snapshot, so the diff machinery
            // this pulls in is gated out of its build.
            if (comptime !wasm) {
                if (view == .resolve) {
                    if (conflicts_map) |map| {
                        if (try map.getCursor(order_key)) |conflict_cursor| {
                            const conflict_entry = try DB.HashMap(.read_only).init(conflict_cursor);
                            conflict_data = try thread.readConflict(Self, repo_kind, repo_opts, arena, repo, io, admin_moment, haxy_moment, &id_bytes, patch_event, conflict_entry);
                            resolved_view = .resolve;
                        }
                    }
                }
            }
        }
    }
    const thread_comments_start = if (empty.comment_id.len == 0) comments_start else 0;
    var open_window = try thread.loadWindow(Self, .patch, repo_opts.hash, arena, admin_moment, haxy_moment, event_id_to_patch, open_sets, open_root, conflict_set, empty.selected_id, thread_comments_start, filters.words, viewer);
    var closed_window = try thread.loadWindow(Self, .patch, repo_opts.hash, arena, admin_moment, haxy_moment, event_id_to_patch, closed_sets, closed_root, conflict_set, empty.selected_id, thread_comments_start, filters.words, viewer);
    var merged_window = try thread.loadWindow(Self, .patch, repo_opts.hash, arena, admin_moment, haxy_moment, event_id_to_patch, merged_sets, merged_root, conflict_set, empty.selected_id, thread_comments_start, filters.words, viewer);
    var conflicts_window = try thread.loadWindow(Self, .patch, repo_opts.hash, arena, admin_moment, haxy_moment, event_id_to_patch, if (conflict_set) |*set| set[0..1] else &.{}, conflicts_root, conflict_set, empty.selected_id, thread_comments_start, "", viewer);
    try setPatchDetails(repo_kind, repo_opts, io, arena, admin_moment, session.users_path, haxy_moment, repo, &open_window);
    try setPatchDetails(repo_kind, repo_opts, io, arena, admin_moment, session.users_path, haxy_moment, repo, &closed_window);
    try setPatchDetails(repo_kind, repo_opts, io, arena, admin_moment, session.users_path, haxy_moment, repo, &merged_window);
    try setPatchDetails(repo_kind, repo_opts, io, arena, admin_moment, session.users_path, haxy_moment, repo, &conflicts_window);
    if (view == .conflicts and conflicts_window.count > 0) resolved_view = .conflicts;

    const comment_page = if (empty.comment_id.len == 0)
        null
    else
        try Comment.init(repo_opts.hash, arena, admin_moment, haxy_moment, empty.selected_id, empty.comment_id, comments_start, viewer);

    const labels = try thread.loadLabels(Self, repo_opts.hash, arena, haxy_moment);

    return .{
        .identity = empty.identity,
        .default_target_branch = empty.default_target_branch,
        .search = empty.search,
        .selected_id = empty.selected_id,
        .comment_id = empty.comment_id,
        .comments_start = comments_start,
        .comment_page = comment_page,
        .viewer = viewer,
        .open = open_window,
        .closed = closed_window,
        .merged = merged_window,
        .drafts = drafts_window,
        .conflicts = conflicts_window,
        .conflict = conflict_data,
        .theirs_picks = empty.theirs_picks,
        .view = resolved_view,
        .description_page = empty.description_page,
        .labels = labels,
    };
}

fn setPatchDetails(
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    io: std.Io,
    arena: *std.heap.ArenaAllocator,
    admin_moment: ?evt.AdminDB.HashMap(.read_only),
    users_path: ?[]const u8,
    haxy_moment: evt.EventDB(repo_opts.hash).HashMap(.read_only),
    repo: *rp.Repo(repo_kind, repo_opts),
    target: *Window,
) !void {
    if (target.items.len == 0) return;
    var config = try repo.listConfig(io, arena.child_allocator);
    defer config.deinit();
    const items = try arena.allocator().dupe(PatchWithId, target.items);
    for (items) |*item| {
        const id = try evt.parseEventId(item.id);
        const status = item.record.event.status.kind();
        // a fork-backed patch's fork lives in its forker's user repo
        if (admin_moment) |moment| if (users_path) |dir| if (item.record.event.source_branch == null) {
            if (try fork.readForkerId(&config.sections, &id)) |forker_id| {
                if (try evt.readForkById(io, arena.child_allocator, arena, dir, &forker_id, &id)) |record| if (!record.removed) {
                    if (try evt.User.readById(evt.AdminDB, evt.admin_repo_opts.hash, moment, arena, &forker_id)) |forker| {
                        item.fork_exists = true;
                        item.fork_identity = try arena.allocator().print("{s}:{s}", .{ forker.event.name, record.event.repo_name });
                    }
                };
            }
        };
        const target_branch = item.record.event.target_branch;
        const revision = item.record.event.revision orelse continue;
        item.commit_count = revision.commit_count;
        const merge_revision: evt.Patch.MergeRevision = switch (item.record.event.status) {
            .merged => |merged| merged.revision,
            else => .source,
        };
        item.revision_oid = switch (merge_revision) {
            .source => revision.source_oid,
            .squash => revision.squash_oid,
        };
        if (!item.fork_exists or status == .merged) {
            const revision_id = try evt.parseEventId(&revision.id);
            if (try evt.PatchRev.readById(evt.EventDB(repo_opts.hash), repo_opts.hash, haxy_moment, arena, &revision_id)) |record| {
                item.base_oid = record.event.base_oid;
            }
        }
        if (status == .merged) {
            if (merge_revision == .squash) item.commit_count = 1;
            continue;
        }
        if (comptime repo_kind == .xit) {
            var moment = try repo.core.latestMoment();
            const state = rp.Repo(.xit, repo_opts).State(.read_only){ .core = &repo.core, .extra = .{ .moment = &moment } };
            item.mergeability = pch.readMergeability(repo_opts, state, io, arena, &id, item.record.event) catch .{};
        }
        const target_oid = try repo.readRef(io, .{ .kind = .head, .name = target_branch });
        item.no_changes = if (target_oid) |oid| std.mem.eql(u8, &oid, revision.source_oid) else false;
    }
    target.items = items;
}

fn loadDraftWindow(
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    arena: *std.heap.ArenaAllocator,
    session: *ui.Session,
    admin_moment: evt.AdminDB.HashMap(.read_only),
    repo_id: *const [evt.event_id_size]u8,
    selected_id: []const u8,
    target_repo: *rp.Repo(repo_kind, repo_opts),
) !Window {
    const user_id = session.userId() orelse return .empty;
    const user_name = session.data.user_name orelse return .empty;
    const users_path = session.users_path orelse return .empty;
    const io = session.io orelse return .empty;

    // the viewer's drafts live in their user repo
    var user_repo = (try evt.openUserRepo(io, arena.child_allocator, users_path, &user_id)) orelse return .empty;
    defer user_repo.deinit(io, arena.child_allocator);
    const user_moment = (try evt.userMoment(&user_repo)) orelse return .empty;
    const drafts_cursor = try user_moment.getCursor(hash.hashInt(evt.user_repo_opts.hash, evt.Fork.repo_to_draft_id_set_key)) orelse return .empty;
    const drafts = try evt.UserDB.HashMap(.read_only).init(drafts_cursor);
    const set_cursor = try drafts.getCursor(hash.hashInt(evt.user_repo_opts.hash, repo_id)) orelse return .empty;
    const set = try evt.UserDB.SortedSet(.read_only).init(set_cursor);
    const aa = arena.allocator();

    var root_key: ?[]const u8 = null;
    if (selected_id.len != 0) {
        const id = evt.parseEventId(selected_id) catch return error.NotFound;
        if (try evt.Fork.readById(evt.UserDB, evt.user_repo_opts.hash, user_moment, arena, &id)) |record| {
            if (!record.removed and record.event.stage == .draft) {
                const order_key = try aa.dupe(u8, &evt.orderKeyDesc(record.created_order, &id));
                if (!try set.contains(order_key)) return error.NotFound;
                root_key = order_key;
            }
        }
    }

    var prev_id: ?[]const u8 = null;
    var iter = if (root_key) |root| blk: {
        const rank = try set.rank(root);
        if (rank > 0 and rank <= page_size) {
            prev_id = "";
        } else if (rank > page_size) {
            const pair = try set.getIndexKeyValuePair(@intCast(rank - page_size)) orelse return error.NotFound;
            var previous: [@sizeOf(u64) + evt.event_id_size]u8 = undefined;
            _ = try pair.key_cursor.readBytes(&previous);
            const hex = std.fmt.bytesToHex(previous[@sizeOf(u64)..].*, .lower);
            prev_id = try aa.dupe(u8, &hex);
        }
        break :blk try set.iteratorFrom(root);
    } else try set.iteratorFromIndex(0);

    var items: std.ArrayList(PatchWithId) = .empty;
    var next_id: ?[]const u8 = null;
    while (try iter.next()) |cursor| {
        const id = try evt.readOrderKeyId(evt.UserDB, cursor);
        const id_hex = std.fmt.bytesToHex(id, .lower);
        if (items.items.len == page_size) {
            next_id = try aa.dupe(u8, &id_hex);
            break;
        }
        const path = try fork.forkPath(aa, users_path, &user_id, &id);
        // a fork shares its target's hash kind
        var fork_repo = rp.Repo(.xit, .{ .hash = repo_opts.hash }).open(io, arena.child_allocator, .{ .path = path, .require_repo_root = true }) catch continue;
        defer fork_repo.deinit(io, arena.child_allocator);
        const record = (try evt.Fork.readById(evt.UserDB, evt.user_repo_opts.hash, user_moment, arena, &id)) orelse continue;
        const fork_identity = try aa.print("{s}:{s}", .{ user_name, record.event.repo_name });
        const entry = (try loadDraftEntry(repo_kind, repo_opts, arena, io, admin_moment, &fork_repo, target_repo, id, fork_identity)) orelse continue;
        try items.append(aa, entry);
    }
    return .{
        .items = items.items,
        .prev_id = prev_id,
        .next_id = next_id,
        .count = @intCast(try set.count()),
    };
}

pub fn loadDraftEntry(
    comptime repo_kind: rp.RepoKind,
    comptime repo_opts: rp.RepoOpts(repo_kind),
    arena: *std.heap.ArenaAllocator,
    io: std.Io,
    admin_moment: ?evt.AdminDB.HashMap(.read_only),
    fork_repo: *rp.Repo(.xit, .{ .hash = repo_opts.hash }),
    target_repo: *rp.Repo(repo_kind, repo_opts),
    id: [evt.event_id_size]u8,
    fork_identity: []const u8,
) !?PatchWithId {
    const aa = arena.allocator();
    const id_hex = std.fmt.bytesToHex(id, .lower);
    const fork_oid = (try fork_repo.readRef(io, fork.ref)) orelse return null;
    const moment = evt.currentMoment(.{ .hash = repo_opts.hash }, fork_repo) catch return null;
    const patch = (try evt.Patch.readById(evt.EventDB(repo_opts.hash), repo_opts.hash, moment, arena, &id)) orelse return null;
    const target_branch = patch.event.target_branch;
    const target_oid = try target_repo.readRef(io, .{ .kind = .head, .name = target_branch });
    const commit_count: ?u64 = blk: {
        const newest = evt.PatchRev.readNewest(evt.EventDB(repo_opts.hash), repo_opts.hash, moment, arena) catch break :blk null;
        break :blk if (newest) |revision| revision.record.commit_count else 0;
    };
    return .{
        .id = try aa.dupe(u8, &id_hex),
        .record = patch,
        .author = try ui.Author.initFromEmail(admin_moment, arena, patch.author_email),
        .draft = true,
        .revision_oid = try aa.dupe(u8, &fork_oid),
        .commit_count = commit_count,
        .no_changes = if (target_oid) |oid| std.mem.eql(u8, &oid, &fork_oid) else false,
        .fork_exists = true,
        .fork_identity = try aa.dupe(u8, fork_identity),
    };
}

pub const View = thread.View(.patch, Self);
pub const Detail = thread.Detail(.patch, Self);
pub const detail_widget_name = "repo_patch_detail";

pub const Header = thread.Header;

const open_tab_label = "open";
const closed_tab_label = "closed";
const merged_tab_label = "merged";
const labels_tab_label = "labels";
const edit_tab_label = "edit";
const publish_tab_label = "publish";
const merge_tab_label = "merge";
const reply_tab_label = "reply";
const remove_tab_label = "remove";
const resolve_tab_label = "resolve";
const new_tab_label = "new";
const drafts_tab_label = "drafts";
const conflicts_tab_label = "conflicts";

pub fn appendDetails(_: *const Self, allocator: std.mem.Allocator, box: *wgt.Box(ui.Widget), session: *ui.Session, entry: Entry) !void {
    const aa = session.page_arena.allocator();
    const status_kind = entry.record.event.status.kind();
    const target_branch = entry.record.event.target_branch;

    if (status_kind != .merged and entry.fork_exists) if (session.data.git_ssh_url) |ssh_url| {
        const url = try aa.print("{s}/{s}+{s}", .{ ssh_url, entry.fork_identity, entry.id });
        const push_command = try aa.print("git push {s} HEAD:patch", .{url});
        const clone_command = try aa.print("git clone {s}", .{url});
        const merge_command = try aa.print("git fetch '{s}' refs/heads/patch && git merge FETCH_HEAD", .{url});
        const choices = [_]ui.widget.CopyableText.Choice{
            .{
                .selector = "push",
                .text = push_command,
                .copyable_text = try aa.print("{s}{s}", .{ session.data.git_ssh_prefix, push_command }),
                .label = " push to this patch from existing repo ",
            },
            .{
                .selector = "clone",
                .text = clone_command,
                .copyable_text = try aa.print("{s}{s}", .{ session.data.git_ssh_prefix, clone_command }),
                .label = " clone this patch ",
            },
            .{
                .selector = "merge",
                .text = merge_command,
                .copyable_text = try aa.print("{s}{s}", .{ session.data.git_ssh_prefix, merge_command }),
                .label = " merge this patch locally ",
            },
        };
        try addCopyableText(allocator, box, session, if (entry.target_deleted) choices[1..] else &choices);
    };
    if (entry.record.event.source_branch) |branch| {
        var source = try wgt.TextBox.init(allocator, branch, .{ .top_label = .{ .text = " source branch " }, .border = .single, .round_corners = true, .wrap_kind = .none });
        errdefer source.deinit(allocator);
        source.getFocus().mode = .all;
        try box.children.put(allocator, source.getFocus().id, .{ .widget = .{ .text_box = source }, .rect = null, .min_size = null });
    }
    const fields = [_]ui.widget.CopyableText.Choice{
        .{
            .selector = "from",
            .text = entry.revision_oid,
            .label = if (entry.no_changes) " object id of this patch (no changes) " else " object id of this patch ",
        },
        .{
            .selector = "to",
            .text = target_branch,
            .label = if (status_kind == .merged) " target branch this patch was merged into " else " target branch this patch will go to ",
        },
    };
    try addCopyableText(allocator, box, session, fields[@intFromBool(entry.revision_oid.len == 0)..]);
}

// a copyable text in a row of its own, which scrolls sideways in a pane narrower than it
fn addCopyableText(allocator: std.mem.Allocator, box: *wgt.Box(ui.Widget), session: *ui.Session, choices: []const ui.widget.CopyableText.Choice) !void {
    var scroll = try ui.widget.HeaderScroll.init(allocator, session);
    errdefer scroll.deinit(allocator);
    {
        var copyable_text = try ui.widget.CopyableText.init(allocator, session, choices, 0);
        errdefer copyable_text.deinit(allocator);
        const min_width = copyable_text.minWidth();
        const row = scroll.row();
        row.getFocus().child_id = copyable_text.getFocus().id;
        try row.children.put(allocator, copyable_text.getFocus().id, .{ .widget = .{ .copyable_text = copyable_text }, .rect = null, .min_size = .{ .width = min_width, .height = 3 }, .max_size = .{ .width = min_width, .height = 3 } });
    }
    try box.children.put(allocator, scroll.getFocus().id, .{ .widget = .{ .header_scroll = scroll }, .rect = null, .min_size = null });
}

// tabs switching between the patches page's views
pub fn initHeader(allocator: std.mem.Allocator, session: *ui.Session, data: *const Self) !Header {
    const selected_index = View.viewIndex(data.view);
    const action = View.searchListRoute(data.identity, selected_index) orelse return error.RouteTooLong;
    var header = try Header.init(allocator, session, data.search, " search ", action);
    errdefer header.deinit(allocator);
    const page_selected = std.meta.activeTag(session.data.current_page) == .repo_patches;

    // a list tab per status, labeled with its listing's patch count
    const status_labels = [_][]const u8{ open_tab_label, closed_tab_label, merged_tab_label };
    for ([_]Status{ .open, .closed, .merged }, status_labels, 0..) |status, status_label, index| {
        const route = try thread.searchRoute(ui.RoutablePage.repoPatchesRoute(data.identity, status, ""), data.search);
        const link = try ui.inPageTabLink(session, route, page_selected and selected_index == index);
        try header.addTab(allocator, status_label, try thread.countLabel(session, data.window(status).*), link, index);
    }

    // labels tab
    {
        const labels_route = try thread.searchRoute(ui.RoutablePage.repoThreadLabelsRoute(.patch, data.identity), data.search);
        const labels_link = try ui.inPageTabLink(session, labels_route, page_selected and selected_index == View.viewIndex(.labels));
        try header.addTab(allocator, labels_tab_label, "", labels_link, View.viewIndex(.labels));
    }

    // new-patch tab; an edit or resolve url shows its tab in this place
    {
        const route = switch (data.view) {
            .edit => ui.RoutablePage.repoThreadEditRoute(.patch, data.identity, data.selected_id) orelse return error.RouteTooLong,
            .publish => ui.RoutablePage.repoPatchPublishRoute(data.identity, data.selected_id) orelse return error.RouteTooLong,
            .merge => ui.RoutablePage.repoPatchMergeRoute(data.identity, data.selected_id) orelse return error.RouteTooLong,
            .new_comment => ui.RoutablePage.repoThreadCommentNewRoute(.patch, data.identity, data.selected_id, data.comment_id) orelse return error.RouteTooLong,
            .edit_comment => ui.RoutablePage.repoThreadCommentEditRoute(.patch, data.identity, data.selected_id, data.comment_id) orelse return error.RouteTooLong,
            .remove => ui.RoutablePage.repoThreadRemoveRoute(.patch, data.identity, data.selected_id, data.comment_id, "") orelse return error.RouteTooLong,
            .resolve => ui.RoutablePage.repoPatchesResolveRoute(data.identity, data.selected_id, data.theirs_picks) orelse return error.RouteTooLong,
            else => ui.RoutablePage.repoThreadNewRoute(.patch, data.identity) orelse return error.RouteTooLong,
        };
        const link = try ui.inPageTabLink(session, route, page_selected and selected_index == View.viewIndex(.new));
        const label: []const u8 = switch (data.view) {
            .edit => edit_tab_label,
            .publish => publish_tab_label,
            .merge => merge_tab_label,
            .new_comment => reply_tab_label,
            .edit_comment => edit_tab_label,
            .remove => remove_tab_label,
            .resolve => resolve_tab_label,
            else => new_tab_label,
        };
        try header.addTab(allocator, label, "", link, View.viewIndex(.new));
    }

    // drafts belong to the logged-in user and are not available locally
    if (session.data.host_kind != .local) {
        const route = ui.RoutablePage.repoPatchesDraftsRoute(data.identity) orelse return error.RouteTooLong;
        const link = try ui.inPageTabLink(session, route, page_selected and selected_index == View.viewIndex(.drafts));
        try header.addTab(allocator, drafts_tab_label, try session.page_arena.allocator().print("({d})", .{data.drafts.count}), link, View.viewIndex(.drafts));
    }

    // conflicts tab, labeled with the conflict count
    if (data.conflicts.count > 0) {
        const route = ui.RoutablePage.repoPatchesConflictsRoute(data.identity, "") orelse return error.RouteTooLong;
        const link = try ui.inPageTabLink(session, route, page_selected and selected_index == View.viewIndex(.conflicts));
        try header.addTab(allocator, conflicts_tab_label, try session.page_arena.allocator().print("({d})", .{data.conflicts.count}), link, View.viewIndex(.conflicts));
    }

    header.select(View.viewIndex(data.view));
    return header;
}
