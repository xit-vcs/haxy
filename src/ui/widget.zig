const std = @import("std");
const ui = @import("../ui.zig");
const xit = @import("xit");
const xitui = xit.xitui;
const wgt = xitui.widget;
const layout = xitui.layout;
const Key = xitui.input.Key;
const Grid = xitui.grid.Grid;
const Focus = xitui.focus.Focus;
const inp = @import("input.zig");

pub const thread = @import("widget/thread.zig");

pub const Widget = union(enum) {
    text: wgt.Text,
    box: wgt.Box(Widget),
    text_box: wgt.TextBox,
    text_input: wgt.TextInput,
    scroll: wgt.Scroll(Widget),
    stack: wgt.Stack(Widget),
    flow_box: FlowBox,
    flow_box_scroll: FlowBox.Scroll,
    word_flow: WordFlow,
    rich_text: RichText,
    spacer: Spacer,
    center: Center,
    section_label: SectionLabel,
    submit_button: SubmitButton,
    background: AnsiBackground,
    home: ui.Home.View,
    user: ui.User.View,
    repo: ui.Repo.View,
    fork: ui.Fork.View,
    quit: ui.Quit.View,
    unauthorized: ui.Unauthorized.View,
    not_found: ui.NotFound.View,
    title: ui.Title.View,
    home_header: ui.Home.Header.View,
    user_header: ui.User.Header.View,
    user_repos: ui.User.ReposView,
    repo_header: ui.Repo.Header.View,
    fork_header: ui.Fork.Header.View,
    search_box: SearchBox,
    radio: Radio,
    search_header: SearchHeader,
    header_scroll: HeaderScroll,
    repo_issues_header: ui.Repo.Issues.Header,
    repo_patches_header: ui.Repo.Patches.Header,
    repo_discussions_header: ui.Repo.Discussions.Header,
    repo_files: ui.Repo.Files.View,
    markdown: ui.Repo.Markdown.View,
    markdown_heading: ui.Repo.Markdown.Heading,
    markdown_gutter: ui.Repo.Markdown.Gutter,
    markdown_frame: ui.Repo.Markdown.Frame,
    repo_commits: ui.Repo.Commits.View,
    diff_view: ui.Repo.Diff.View,
    repo_refs: ui.Repo.Refs.View,
    repo_issues: ui.Repo.Issues.View,
    repo_patches: ui.Repo.Patches.View,
    repo_discussions: ui.Repo.Discussions.View,
    repo_issue_detail: ui.Repo.Issues.Detail,
    repo_patch_detail: ui.Repo.Patches.Detail,
    repo_discussion_detail: ui.Repo.Discussions.Detail,
    repo_events_header: ui.Repo.Events.Header.View,
    repo_events: ui.Repo.Events.View,
    repo_undo: ui.Repo.Undo.View,
    repo_settings: ui.Repo.Settings.View,
    repo_settings_form: ui.Repo.Settings.Form,
    repo_members: ui.Repo.Members.View,
    repo_branches: ui.Repo.Branches.View,
    repo_comment: ui.Repo.Comment.Item,
    copyable_text: CopyableText,
    patch_source: ui.Repo.Patches.Source,
    home_about: ui.Home.About.View,
    home_users: ui.Home.Users.View,
    new_repo: ui.NewRepo.View,
    new_user: ui.NewUser.View,
    user_login: ui.UserLogin.View,
    user_settings: ui.UserSettings.View,
    user_keys: ui.UserKeys.View,
    user_notifications: ui.UserNotifications.View,
    delete_form: ui.Delete.View,
    footer: Footer,

    pub fn deinit(self: *Widget, allocator: std.mem.Allocator) void {
        switch (self.*) {
            inline else => |*case| case.deinit(allocator),
        }
    }

    pub fn build(self: *Widget, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) anyerror!void {
        switch (self.*) {
            inline else => |*case| try case.build(allocator, constraint, root_focus),
        }
    }

    pub fn input(self: *Widget, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) anyerror!void {
        switch (self.*) {
            inline else => |*case| try case.input(allocator, key, root_focus),
        }
    }

    pub fn clearGrid(self: *Widget) void {
        switch (self.*) {
            inline else => |*case| case.clearGrid(),
        }
    }

    pub fn getGrid(self: Widget) ?Grid {
        switch (self) {
            inline else => |*case| return case.getGrid(),
        }
    }

    pub fn getFocus(self: *Widget) *Focus {
        switch (self.*) {
            inline else => |*case| return case.getFocus(),
        }
    }

    // whether moving up should return to the page header
    pub fn atTop(self: *Widget, root_focus: *Focus) bool {
        return switch (self.*) {
            inline .home_about, .home_users, .user_repos, .flow_box_scroll, .new_repo, .new_user, .user_login, .user_notifications, .quit, .repo_files, .repo_commits, .diff_view, .repo_refs, .repo_issues, .repo_patches, .repo_discussions, .repo_events, .repo_undo, .repo_settings, .repo_settings_form, .repo_members, .repo_branches, .user_keys => |*view| view.atTop(),
            inline .repo_patch_detail, .user_settings, .delete_form => |*view| view.atTop(root_focus),
            else => false,
        };
    }
};

// whether `mouse` is a left click on the selected row of `list`. the host
// selects a clicked row before forwarding the press.
pub fn clickOnSelectedRow(list: *wgt.Box(Widget), root_focus: *Focus, mouse: xitui.input.Mouse) bool {
    const cid = list.getFocus().child_id orelse return false;
    return inp.leftClickOn(root_focus, cid, mouse);
}

// a detail pane's way back to a list that isn't shown beside it. it leads the
// pane's frame, above the pane's content, hidden while the list shows.
const list_back_index = 0;
pub const list_pane_index = 1;

pub fn addListBack(allocator: std.mem.Allocator, frame: *wgt.Box(Widget), label: []const u8) !void {
    var back = try wgt.TextBox.init(allocator, label, .{ .border = .single, .round_corners = true, .wrap_kind = .none });
    errdefer back.deinit(allocator);
    back.getFocus().mode = .all;
    try frame.children.put(allocator, back.getFocus().id, .{ .widget = .{ .text_box = back }, .rect = null, .min_size = null, .hidden = true });
}

// point the way back at the shown list row's in-page link, so both hosts hand
// its press and enter to the view instead of navigating
pub fn setListBackLink(frame: *wgt.Box(Widget), link: []const u8) void {
    frame.children.values()[list_back_index].widget.text_box.getFocus().kind = .{ .custom = link };
}

pub fn showListBack(frame: *wgt.Box(Widget), shown: bool) void {
    frame.children.values()[list_back_index].hidden = !shown;
    if (!shown and frame.getFocus().child_id == frame.children.keys()[list_back_index])
        frame.getFocus().child_id = frame.children.keys()[list_pane_index];
}

// the way back's focus id while it shows
pub fn listBackId(frame: *wgt.Box(Widget)) ?usize {
    return if (frame.children.values()[list_back_index].hidden) null else frame.children.keys()[list_back_index];
}

// enter the pane on the way back. selecting it (then focusing the frame) also
// handles the too-narrow case where the pane isn't laid out yet.
pub fn focusListBack(frame: *wgt.Box(Widget), root_focus: *Focus) void {
    frame.getFocus().child_id = frame.children.keys()[list_back_index];
    root_focus.setFocus(frame.getFocus().id);
}

pub const back_button_width = 3;
const back_button_height = 3;
const back_kind = "back";

// draw a text box as the selected one of its group: bordered and inverted,
// while the rest stay borderless
pub fn markSelected(text_box: *wgt.TextBox, selected: bool) void {
    text_box.options.border = if (selected) .single else .hidden;
    text_box.options.invert = selected;
}

// explanatory text atop a view's rows: a frame that takes focus like a row, so
// the arrows scroll it into view, then a blank line
pub fn initAbout(allocator: std.mem.Allocator, spans: []const RichText.Span) !wgt.Box(Widget) {
    var row = try wgt.Box(Widget).init(allocator, .{ .border = null, .direction = .vert });
    errdefer row.deinit(allocator);
    {
        var frame = try wgt.Box(Widget).init(allocator, .{ .border = .single, .round_corners = true, .direction = .vert, .top_label = .{ .text = " note " } });
        errdefer frame.deinit(allocator);
        frame.getFocus().mode = .all;
        {
            var text = try RichText.init(allocator, spans);
            errdefer text.deinit(allocator);
            try frame.children.put(allocator, text.getFocus().id, .{ .widget = .{ .rich_text = text }, .rect = null, .min_size = null });
        }
        row.getFocus().child_id = frame.getFocus().id;
        try row.children.put(allocator, frame.getFocus().id, .{ .widget = .{ .box = frame }, .rect = null, .min_size = null });
    }
    {
        var blank = try wgt.Text.init(allocator, " ");
        errdefer blank.deinit(allocator);
        try row.children.put(allocator, blank.getFocus().id, .{ .widget = .{ .text = blank }, .rect = null, .min_size = null });
    }
    return row;
}

// double the about frame's border while it has focus
pub fn markAboutFocused(row: *wgt.Box(Widget), root_focus: *const Focus) void {
    const frame = &row.children.values()[0].widget.box;
    frame.options.border = if (root_focus.grandchild_id == frame.getFocus().id) .double else .single;
}

pub fn addBackButton(allocator: std.mem.Allocator, box: *wgt.Box(Widget), session: *ui.Session) !void {
    if (!session.is_terminal) return;
    var back = try wgt.TextBox.init(allocator, "←", .{ .border = .hidden, .wrap_kind = .none });
    errdefer back.deinit(allocator);
    back.getFocus().kind = .{ .custom = back_kind };
    back.getFocus().mode = .mouse;
    try box.children.put(allocator, back.getFocus().id, .{
        .widget = .{ .text_box = back },
        .rect = null,
        .min_size = .{ .width = back_button_width, .height = back_button_height },
        .max_size = .{ .width = back_button_width, .height = back_button_height },
        .hidden = session.back != .available,
    });
}

pub fn addHomeButton(allocator: std.mem.Allocator, box: *wgt.Box(Widget), session: *ui.Session) !usize {
    if (session.data.host_kind != .server) return 0;
    var home = try wgt.TextBox.init(allocator, "⌂", .{ .border = .hidden, .wrap_kind = .none });
    errdefer home.deinit(allocator);
    home.getFocus().kind = .{ .custom = "a:/" };
    home.getFocus().mode = .all;
    try box.children.put(allocator, home.getFocus().id, .{
        .widget = .{ .text_box = home },
        .rect = null,
        .min_size = .{ .width = back_button_width, .height = back_button_height },
        .max_size = .{ .width = back_button_width, .height = back_button_height },
    });
    return back_button_width;
}

pub fn setBackButtonVisible(box: *wgt.Box(Widget), visible: bool) void {
    for (box.children.values()) |*child| {
        if (isBackButton(child.widget.getFocus())) {
            child.hidden = !visible;
            continue;
        }
        switch (child.widget) {
            .box => |*nested| setBackButtonVisible(nested, visible),
            else => {},
        }
    }
}

pub fn isBackButton(focus: *Focus) bool {
    return switch (focus.kind) {
        .custom => |kind| std.mem.eql(u8, kind, back_kind),
        else => false,
    };
}

// move the focused row in `box` by `delta`, clamped to the ends, scrolling
// `scroll` to keep it visible. in the terminal, a row taller than the view is
// scrolled through before focus leaves it.
pub fn moveRowFocus(box: *wgt.Box(Widget), scroll: *wgt.Scroll(Widget), root_focus: *Focus, delta: isize) void {
    const keys = box.children.keys();
    if (keys.len == 0) return;
    const cur_id = box.getFocus().child_id orelse return;
    const cur: isize = @intCast(box.children.getIndex(cur_id) orelse return);
    // home and end jump straight to the ends
    if (@abs(delta) < keys.len) if (box.children.values()[@intCast(cur)].rect) |rect| if (scrollThroughRow(scroll, rect, delta)) return;
    const last: isize = @intCast(keys.len - 1);
    const next: usize = @intCast(std.math.clamp(cur + delta, 0, last));
    if (next == @as(usize, @intCast(cur))) return;
    root_focus.setFocus(keys[next]);
    if (box.children.values()[next].rect) |rect| scrollToEnteredRow(scroll, rect, delta > 0);
}

// bring `rect`, a row in `scroll`'s content just entered from above (`down`)
// or below, into view. a row taller than the view keeps the view while the
// edge it was entered from is in it, so the following steps scroll through it,
// and otherwise shows that edge.
pub fn scrollToEnteredRow(scroll: *wgt.Scroll(Widget), rect: layout.IRect, down: bool) void {
    const viewport = scroll.viewport orelse return;
    // a row wider than the view keeps the horizontal position
    const target: layout.IRect = if (rect.size.width > viewport.width) .{ .x = scroll.x, .y = rect.y, .size = .{ .width = 0, .height = rect.size.height } } else rect;
    const h: isize = @intCast(viewport.height);
    if (@as(isize, @intCast(rect.size.height)) <= h) return scroll.scrollToRect(target);
    const edge = if (down) rect.y else rectBottom(rect) - 1;
    if (edge >= scroll.y and edge < scroll.y + h) return;
    scroll.y = if (down) rect.y else rectBottom(rect) - h;
}

// step across the boxes of `box`'s selected row, false when it isn't a row or
// has no box that way.
pub fn moveInSelectedRow(box: *wgt.Box(Widget), root_focus: *Focus, right: bool) bool {
    const selected = box.getFocus().child_id orelse return false;
    return switch ((box.children.getPtr(selected) orelse return false).widget) {
        .box => |*row| moveInRow(row, root_focus, right),
        .word_flow => |*flow| moveInFlow(flow, root_focus, right),
        else => false,
    };
}

// scroll a step through `rect`, a row in `scroll`'s content, when it extends
// past the view in `delta`'s direction. false when it doesn't, and on the web,
// where scrollFocusedWidget in script.js handles scrolling.
pub fn scrollThroughRow(scroll: *wgt.Scroll(Widget), rect: layout.IRect, delta: isize) bool {
    const step_lines = 3; // how far a step scrolls (see stepLines in script.js for the web equivalent)
    const h = viewHeight(scroll) orelse return false;
    const hidden = if (delta > 0) rectBottom(rect) - (scroll.y + h) else scroll.y - rect.y;
    if (hidden <= 0) return false;
    scroll.y += std.math.clamp(delta * step_lines, -hidden, hidden);
    return true;
}

// the terminal view's height, or null on the web
fn viewHeight(scroll: *wgt.Scroll(Widget)) ?isize {
    if (scroll.options.web_native) return null;
    const viewport = scroll.viewport orelse return null;
    return @intCast(viewport.height);
}

fn rectBottom(rect: layout.IRect) isize {
    return rect.y + @as(isize, @intCast(rect.size.height));
}

// focus the box beside the selected one in `row`, false when there is none that way.
pub fn moveInRow(row: *wgt.Box(Widget), root_focus: *Focus, right: bool) bool {
    const selected = row.getFocus().child_id orelse return false;
    const index = row.children.getIndex(selected) orelse return false;
    const target = if (right) index + 1 else index -| 1;
    if (target == index or target >= row.children.count()) return false;
    root_focus.setFocus(row.children.keys()[target]);
    return true;
}

// focus the item beside the selected one in `flow`, false when there is none that way.
fn moveInFlow(flow: *WordFlow, root_focus: *Focus, right: bool) bool {
    const index = flow.indexOfFocusId(flow.focus.child_id orelse return false) orelse return false;
    const target = if (right) index + 1 else index -| 1;
    if (target == index or target >= flow.text_boxes.items.len) return false;
    root_focus.setFocus(flow.text_boxes.items[target].getFocus().id);
    return true;
}

// a repo tab's placeholder while the repo has no commits, with the remote to
// push to for a viewer who can
pub fn initNoCommits(allocator: std.mem.Allocator, session: *ui.Session, handle: ui.RepoHandle) !Center {
    var box = try wgt.Box(Widget).init(allocator, .{ .border = null, .direction = .vert });
    errdefer box.deinit(allocator);

    // built first so the text can center over it
    var remote_maybe: ?CopyableText = if (session.data.host_kind == .server and handle.canWrite()) if (session.data.git_ssh_url) |ssh_url| blk: {
        // only repo pages flag a repo without commits
        const identity = switch (handle.location) {
            .repo => |identity| identity,
            .fork => unreachable,
        };
        const aa = session.page_arena.allocator();
        const url = try aa.print("{s}/{s}", .{ ssh_url, identity });
        break :blk try CopyableText.init(allocator, session, &.{.{
            .text = url,
            .copyable_text = try aa.print("git remote add origin {s}", .{url}),
            .label = " git remote add origin ",
        }}, 0);
    } else null else null;
    errdefer if (remote_maybe) |*remote| remote.deinit(allocator);

    {
        var text_widget: Widget = blk: {
            var text_box = try wgt.TextBox.init(allocator, "no commits yet", .{ .border = null, .wrap_kind = .none });
            errdefer text_box.deinit(allocator);
            break :blk if (remote_maybe != null) .{ .center = try Center.init(allocator, .{ .text_box = text_box }) } else .{ .text_box = text_box };
        };
        errdefer text_widget.deinit(allocator);
        // over the remote widget, the text centers across its width
        const size: ?layout.MaybeSize = if (remote_maybe) |*remote| .{ .width = remote.minWidth(), .height = 1 } else null;
        try box.children.put(allocator, text_widget.getFocus().id, .{ .widget = text_widget, .rect = null, .min_size = size, .max_size = size });
    }

    if (remote_maybe) |*remote| {
        {
            var gap = try wgt.Text.init(allocator, " ");
            errdefer gap.deinit(allocator);
            try box.children.put(allocator, gap.getFocus().id, .{ .widget = .{ .text = gap }, .rect = null, .min_size = null });
        }
        const min_width = remote.minWidth();
        box.getFocus().child_id = remote.getFocus().id;
        try box.children.put(allocator, remote.getFocus().id, .{ .widget = .{ .copyable_text = remote.* }, .rect = null, .min_size = .{ .width = min_width, .height = 3 }, .max_size = .{ .width = min_width, .height = 3 } });
        // the box owns it now
        remote_maybe = null;
    }

    return Center.init(allocator, .{ .box = box });
}

const empty_label = "nothing to see here";

// the message a list or tab shows in place of its empty first window
pub fn initEmpty(allocator: std.mem.Allocator) !Center {
    var text_box = try wgt.TextBox.init(allocator, empty_label, .{ .border = null, .wrap_kind = .none });
    errdefer text_box.deinit(allocator);
    return Center.init(allocator, .{ .text_box = text_box });
}

pub const ConfirmationButton = struct {
    label: []const u8,
    bottom_label: []const u8 = "",
    action: []const u8 = "submit",
};

// "are you sure?" over the buttons, in a form posting to `action`
pub fn initConfirmationForm(allocator: std.mem.Allocator, action: []const u8, buttons: []const ConfirmationButton) !Center {
    var box = try wgt.Box(Widget).init(allocator, .{ .border = null, .round_corners = true, .direction = .vert });
    errdefer box.deinit(allocator);
    box.getFocus().kind = .{ .custom = action };

    var prompt = try wgt.Text.init(allocator, "are you sure?");
    errdefer prompt.deinit(allocator);
    try box.children.put(allocator, prompt.getFocus().id, .{ .widget = .{ .text = prompt }, .rect = null, .min_size = null });

    for (buttons, 0..) |options, index| {
        var button = try wgt.TextBox.init(allocator, options.label, .{ .border = .single, .round_corners = true, .wrap_kind = .none, .bottom_label = .{ .text = options.bottom_label } });
        errdefer button.deinit(allocator);
        button.getFocus().mode = .all;
        button.getFocus().kind = .{ .custom = options.action };
        try box.children.put(allocator, button.getFocus().id, .{ .widget = .{ .text_box = button }, .rect = null, .min_size = null });
        if (index == 0) box.getFocus().child_id = button.getFocus().id;
    }

    return Center.init(allocator, .{ .box = box });
}

pub const FlowBox = struct {
    focus: *Focus,
    grid: ?Grid,
    text_boxes: std.ArrayList(wgt.TextBox),
    // backs each link item's `.custom` focus kind (e.g. "a:/user/foo"). reset
    // wholesale on each setItems so there's no per-string ownership to track.
    arena: std.heap.ArenaAllocator,
    // column count from the last build — FlowBox.Scroll.input uses it so arrow
    // up/down can step by a row's worth of items.
    last_cols: usize,
    // cell size from the last build: narrower than the options in a narrow
    // window, and as tall as the tallest item
    last_cell: layout.Size,
    options: Options,

    // the hidden border around each cell
    const border_size: usize = 2;

    pub const Options = struct {
        cell_width: usize = 40,
        cell_height: usize = 3,
    };

    pub fn init(allocator: std.mem.Allocator, options: Options) !FlowBox {
        return .{
            .focus = try Focus.create(allocator, .container),
            .grid = null,
            .text_boxes = .empty,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .last_cols = 1,
            .last_cell = .{ .width = options.cell_width, .height = options.cell_height + border_size },
            .options = options,
        };
    }

    pub fn deinit(self: *FlowBox, allocator: std.mem.Allocator) void {
        self.focus.destroy(allocator);
        if (self.grid) |*grid| {
            grid.deinit();
            self.grid = null;
        }
        for (self.text_boxes.items) |*tb| tb.deinit(allocator);
        self.text_boxes.deinit(allocator);
        self.arena.deinit();
    }

    // one flow item: its display text plus an optional link and bottom label. a
    // non-empty `link` sets the item's focus kind such as `.{ .custom = "a:/user/foo" }`,
    // which the web renderer turns into an anchor. `bold` covers the text and the label.
    pub const Item = struct { text: []const u8, link: []const u8 = "", bottom_label: []const u8 = "", bold: bool = false };

    // the text box copies the item text; links and bottom labels are copied into
    // the arena, so the caller's slices needn't outlive this call.
    pub fn setItems(self: *FlowBox, allocator: std.mem.Allocator, items: []const Item) !void {
        for (self.text_boxes.items) |*tb| tb.deinit(allocator);
        self.text_boxes.clearAndFree(allocator);

        // the old text boxes and their borrowed links are gone now, so the link
        // arena can be reclaimed.
        _ = self.arena.reset(.retain_capacity);
        const aa = self.arena.allocator();

        self.focus.clear();
        self.focus.child_id = null;

        for (items) |item| {
            const style: Grid.Style = .{ .bold = item.bold };
            var text_box = try wgt.TextBox.init(allocator, item.text, .{ .border = .hidden, .round_corners = true, .wrap_kind = .word, .bottom_label = .{ .text = try aa.dupe(u8, item.bottom_label), .style = style }, .style = style });
            errdefer text_box.deinit(allocator);
            text_box.getFocus().mode = .all;

            if (item.link.len > 0) {
                text_box.getFocus().kind = .{ .custom = try aa.dupe(u8, item.link) };
            }

            try self.text_boxes.append(allocator, text_box);
        }

        if (self.text_boxes.items.len > 0) {
            self.focus.child_id = self.text_boxes.items[0].getFocus().id;
        }
    }

    pub fn build(self: *FlowBox, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
        self.clearGrid();
        self.focus.clear();

        const max_width = constraint.max_size.width orelse self.options.cell_width;
        // a window narrower than one cell narrows the cells to fit
        const cell_width = @min(self.options.cell_width, max_width);
        const cols = if (cell_width == 0) 1 else @max(1, max_width / cell_width);
        // narrower cells may grow lines to keep the text area, rounding up
        const inner_width = cell_width -| border_size;
        const max_lines = if (inner_width == 0) self.options.cell_height else (self.options.cell_height * (self.options.cell_width -| border_size) + inner_width - 1) / inner_width;
        self.last_cols = cols;

        const count = self.text_boxes.items.len;
        if (count == 0) return;

        // every row is as tall as the tallest text box, but no shorter than the options
        var slot_height = self.options.cell_height + border_size;
        for (self.text_boxes.items) |*tb| {
            tb.options.border = if (root_focus.grandchild_id == tb.getFocus().id) .double else .hidden;
            try tb.build(allocator, .{
                .min_size = .{ .width = cell_width, .height = null },
                .max_size = .{ .width = cell_width, .height = max_lines + border_size },
            }, root_focus);
            if (tb.getGrid()) |tb_grid| slot_height = @max(slot_height, tb_grid.size.height);
        }
        self.last_cell = .{ .width = cell_width, .height = slot_height };

        const rows = (count + cols - 1) / cols;
        const content_height = rows * slot_height;
        const total_width = cols * cell_width;
        if (total_width == 0 or content_height == 0) return;

        var grid = try Grid.init(allocator, .{ .width = total_width, .height = content_height });
        errdefer grid.deinit();

        for (self.text_boxes.items, 0..) |*tb, i| {
            const tb_grid = tb.getGrid() orelse continue;
            const col = i % cols;
            const row = i / cols;
            const cell_x = col * cell_width;
            const cell_y = row * slot_height;
            try self.focus.addChild(allocator, tb.getFocus(), tb_grid.size, cell_x, cell_y);
            try grid.drawGrid(tb_grid, cell_x, cell_y);
        }

        self.grid = grid;
    }

    pub fn input(self: *FlowBox, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
        _ = self;
        _ = allocator;
        _ = key;
        _ = root_focus;
    }

    pub fn clearGrid(self: *FlowBox) void {
        if (self.grid) |*grid| {
            grid.deinit();
            self.grid = null;
        }
        for (self.text_boxes.items) |*tb| tb.clearGrid();
    }

    pub fn getGrid(self: FlowBox) ?Grid {
        return self.grid;
    }

    pub fn getFocus(self: *FlowBox) *Focus {
        return self.focus;
    }

    pub fn cellRect(self: FlowBox, index: usize) ?layout.IRect {
        if (self.last_cols == 0 or index >= self.text_boxes.items.len) return null;
        const col = index % self.last_cols;
        const row = index / self.last_cols;
        return .{
            .x = @intCast(col * self.last_cell.width),
            .y = @intCast(row * self.last_cell.height),
            .size = self.last_cell,
        };
    }

    pub fn indexOfFocusId(self: FlowBox, focus_id: usize) ?usize {
        for (self.text_boxes.items, 0..) |tb, i| {
            if (tb.focus.id == focus_id) return i;
        }
        return null;
    }

    pub const Scroll = struct {
        scroll: wgt.Scroll(Widget),

        pub fn init(allocator: std.mem.Allocator, options: FlowBox.Options, web_native: bool) !Scroll {
            var layout_inner = try FlowBox.init(allocator, options);
            errdefer layout_inner.deinit(allocator);
            var scroll = try wgt.Scroll(Widget).init(allocator, .{ .flow_box = layout_inner }, .{ .direction = .vert, .web_native = web_native });
            errdefer scroll.deinit(allocator);
            return .{ .scroll = scroll };
        }

        pub fn deinit(self: *Scroll, allocator: std.mem.Allocator) void {
            self.scroll.deinit(allocator);
        }

        pub fn setItems(self: *Scroll, allocator: std.mem.Allocator, items: []const Item) !void {
            self.scroll.x = 0;
            self.scroll.y = 0;
            try self.inner().setItems(allocator, items);
        }

        pub fn build(self: *Scroll, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
            try self.scroll.build(allocator, constraint, root_focus);
        }

        pub fn input(self: *Scroll, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
            _ = allocator;
            const in = self.inner();
            const child_id = in.focus.child_id orelse return;
            const current_index = in.indexOfFocusId(child_id) orelse return;
            const count = in.text_boxes.items.len;
            if (count == 0) return;
            const cols = in.last_cols;
            const slot_height = in.last_cell.height;

            var index = current_index;
            switch (key) {
                .arrow_up => index -|= cols,
                .arrow_down => if (index + cols < count) {
                    index += cols;
                },
                .arrow_left => index -|= 1,
                .arrow_right => if (index + 1 < count) {
                    index += 1;
                },
                .home => index = 0,
                .end => index = count - 1,
                .page_up => {
                    if (self.scroll.viewport) |viewport| if (slot_height > 0) {
                        const rows_per_page = viewport.height / slot_height;
                        index -|= rows_per_page * cols;
                    };
                },
                .page_down => {
                    if (self.scroll.viewport) |viewport| if (slot_height > 0) {
                        const rows_per_page = viewport.height / slot_height;
                        index = @min(index + rows_per_page * cols, count - 1);
                    };
                },
                // scroll wheel moves the focused cell by a full row so the
                // viewport (via scrollToRect) follows in row-sized steps,
                // matching how a scroll wheel feels in a grid view.
                .scroll_up => index -|= cols,
                .scroll_down => if (index + cols < count) {
                    index += cols;
                },
                else => {},
            }

            if (index != current_index) {
                root_focus.setFocus(in.text_boxes.items[index].getFocus().id);
                if (in.cellRect(index)) |rect| {
                    self.scroll.scrollToRect(rect);
                }
            }
        }

        pub fn clearGrid(self: *Scroll) void {
            self.scroll.clearGrid();
        }

        pub fn getGrid(self: Scroll) ?Grid {
            return self.scroll.getGrid();
        }

        pub fn getFocus(self: *Scroll) *Focus {
            return self.scroll.getFocus();
        }

        pub fn atTop(self: Scroll) bool {
            const in = self.scroll.child.flow_box;
            const child_id = in.focus.child_id orelse return false;
            return in.indexOfFocusId(child_id) == 0;
        }

        fn inner(self: *Scroll) *FlowBox {
            return &self.scroll.child.flow_box;
        }
    };
};

// a left-to-right flow of variable-width focusable items that wraps at the
// available width, like words in a paragraph. unlike FlowBox there is no cell
// grid: each item is as wide as its text. selection movement is driven by the
// owning view via indexOfFocusId/verticalNeighbor.
pub const WordFlow = struct {
    focus: *Focus,
    grid: ?Grid,
    text_boxes: std.ArrayList(wgt.TextBox),
    // last build's item rects (content space), for vertical navigation and
    // scroll-into-view.
    rects: std.ArrayList(layout.IRect),
    // backs each link item's `.custom` focus kind.
    arena: std.heap.ArenaAllocator,

    pub const Item = struct { text: []const u8, link: []const u8 = "", top_label: []const u8 = "", bottom_label: []const u8 = "" };

    pub fn init(allocator: std.mem.Allocator) !WordFlow {
        return .{
            .focus = try Focus.create(allocator, .container),
            .grid = null,
            .text_boxes = .empty,
            .rects = .empty,
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *WordFlow, allocator: std.mem.Allocator) void {
        self.focus.destroy(allocator);
        if (self.grid) |*grid| {
            grid.deinit();
            self.grid = null;
        }
        for (self.text_boxes.items) |*tb| tb.deinit(allocator);
        self.text_boxes.deinit(allocator);
        self.rects.deinit(allocator);
        self.arena.deinit();
    }

    // the text box copies the item text; links and labels are copied into the
    // arena, so the caller's slices needn't outlive this call.
    pub fn setItems(self: *WordFlow, allocator: std.mem.Allocator, items: []const Item) !void {
        for (self.text_boxes.items) |*tb| tb.deinit(allocator);
        self.text_boxes.clearAndFree(allocator);

        _ = self.arena.reset(.retain_capacity);
        const aa = self.arena.allocator();

        self.focus.clear();
        self.focus.child_id = null;

        for (items) |item| {
            var text_box = try wgt.TextBox.init(allocator, item.text, .{
                .border = .single,
                .round_corners = true,
                .wrap_kind = .none,
                .top_label = .{ .text = try aa.dupe(u8, item.top_label) },
                .bottom_label = .{ .text = try aa.dupe(u8, item.bottom_label) },
            });
            errdefer text_box.deinit(allocator);
            text_box.getFocus().mode = .all;

            if (item.link.len > 0) {
                text_box.getFocus().kind = .{ .custom = try aa.dupe(u8, item.link) };
            }

            try self.text_boxes.append(allocator, text_box);
        }

        if (self.text_boxes.items.len > 0) {
            self.focus.child_id = self.text_boxes.items[0].getFocus().id;
        }
    }

    pub fn build(self: *WordFlow, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
        self.clearGrid();
        self.focus.clear();

        if (self.text_boxes.items.len == 0) return;
        const max_width = constraint.max_size.width orelse 80;
        if (max_width == 0) return;

        // lay the items out left to right, wrapping to a new row when the next
        // one wouldn't fit.
        self.rects.clearRetainingCapacity();
        var x: usize = 0;
        var y: usize = 0;
        var row_height: usize = 0;
        var total_width: usize = 0;
        for (self.text_boxes.items) |*tb| {
            try tb.build(allocator, .{
                .min_size = .{ .width = null, .height = null },
                .max_size = .{ .width = max_width, .height = null },
            }, root_focus);
            const tb_grid_maybe = tb.getGrid();
            const w: usize = if (tb_grid_maybe) |g| g.size.width else 0;
            const h: usize = if (tb_grid_maybe) |g| g.size.height else 0;
            if (x > 0 and x + w > max_width) {
                x = 0;
                y += row_height;
                row_height = 0;
            }
            try self.rects.append(allocator, .{ .x = @intCast(x), .y = @intCast(y), .size = .{ .width = w, .height = h } });
            if (h > row_height) row_height = h;
            x += w;
            if (x > total_width) total_width = x;
        }

        const total_height = y + row_height;
        if (total_width == 0 or total_height == 0) return;

        var grid = try Grid.init(allocator, .{ .width = total_width, .height = total_height });
        errdefer grid.deinit();

        for (self.text_boxes.items, self.rects.items) |*tb, rect| {
            const tb_grid = tb.getGrid() orelse continue;
            try self.focus.addChild(allocator, tb.getFocus(), tb_grid.size, @intCast(rect.x), @intCast(rect.y));
            try grid.drawGrid(tb_grid, @intCast(rect.x), @intCast(rect.y));
        }

        self.grid = grid;
    }

    pub fn input(self: *WordFlow, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
        _ = self;
        _ = allocator;
        _ = key;
        _ = root_focus;
    }

    pub fn clearGrid(self: *WordFlow) void {
        if (self.grid) |*grid| {
            grid.deinit();
            self.grid = null;
        }
        for (self.text_boxes.items) |*tb| tb.clearGrid();
    }

    pub fn getGrid(self: WordFlow) ?Grid {
        return self.grid;
    }

    pub fn getFocus(self: *WordFlow) *Focus {
        return self.focus;
    }

    pub fn indexOfFocusId(self: WordFlow, focus_id: usize) ?usize {
        for (self.text_boxes.items, 0..) |tb, i| {
            if (tb.focus.id == focus_id) return i;
        }
        return null;
    }

    // the first item of the row below (when `downward`) or above, or null at
    // the flow's edge. items are laid out in order, so y is nondecreasing.
    pub fn rowStep(self: WordFlow, index: usize, downward: bool) ?usize {
        const rects = self.rects.items;
        if (index >= rects.len) return null;
        const cur_y = rects[index].y;
        if (downward) {
            for (rects[index + 1 ..], index + 1..) |r, i| {
                if (r.y > cur_y) return i;
            }
            return null;
        }
        // walk the earlier rows; the last one visited is the row above.
        var prev_first: ?usize = null;
        var i: usize = 0;
        while (i < rects.len and rects[i].y < cur_y) {
            prev_first = i;
            const y = rects[i].y;
            while (i < rects.len and rects[i].y == y) i += 1;
        }
        return prev_first;
    }
};

// a word-wrapped paragraph of styled runs. each line a link touches is a
// focusable piece, and a focused link draws all its pieces inverted.
pub const RichText = struct {
    focus: *Focus,
    grid: ?Grid,
    // backs the decoded content and the link targets
    arena: std.heap.ArenaAllocator,
    runes: []const u21,
    // each rune's span
    span_of: []const usize,
    styles: []const Grid.Style,
    // each span's link index, null outside a link
    span_links: []const ?usize,
    links: []const []const u8,
    // each link's piece focuses in line order, kept across builds so a link
    // keeps its ids when the text rewraps
    link_focuses: []std.ArrayList(*Focus),
    lines: std.ArrayList(wgt.Line),
    // scratch for each build's link pieces
    pieces: std.ArrayList(Piece),
    // center each line in the width
    center: bool = false,
    // keep spaces and clip long lines instead of wrapping, for preformatted text
    pre: bool = false,

    pub const Span = struct {
        text: []const u8,
        style: Grid.Style = .{},
        // the focus kind a click or enter follows; empty for plain text
        link: []const u8 = "",
    };

    const Piece = struct {
        link: usize,
        rect: layout.URect,
    };

    pub fn init(allocator: std.mem.Allocator, spans: []const Span) !RichText {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const aa = arena.allocator();

        var runes: std.ArrayList(u21) = .empty;
        var span_of: std.ArrayList(usize) = .empty;
        const styles = try aa.alloc(Grid.Style, spans.len);
        const span_links = try aa.alloc(?usize, spans.len);
        var links: std.ArrayList([]const u8) = .empty;
        for (spans, 0..) |span, i| {
            styles[i] = span.style;
            span_links[i] = null;
            if (span.link.len > 0) {
                // adjacent spans with the same target are one link
                const same = i > 0 and spans[i - 1].link.len > 0 and std.mem.eql(u8, spans[i - 1].link, span.link);
                if (!same) try links.append(aa, try aa.dupe(u8, span.link));
                span_links[i] = links.items.len - 1;
            }
            var utf8 = (try std.unicode.Utf8View.init(span.text)).iterator();
            while (utf8.nextCodepoint()) |codepoint| {
                try runes.append(aa, codepoint);
                try span_of.append(aa, i);
            }
        }

        const link_focuses = try aa.alloc(std.ArrayList(*Focus), links.items.len);
        @memset(link_focuses, .empty);

        return .{
            .focus = try Focus.create(allocator, .container),
            .grid = null,
            .arena = arena,
            .runes = runes.items,
            .span_of = span_of.items,
            .styles = styles,
            .span_links = span_links,
            .links = links.items,
            .link_focuses = link_focuses,
            .lines = .empty,
            .pieces = .empty,
        };
    }

    pub fn deinit(self: *RichText, allocator: std.mem.Allocator) void {
        self.focus.destroy(allocator);
        self.clearGrid();
        for (self.link_focuses) |*focuses| {
            for (focuses.items) |focus| focus.destroy(allocator);
            focuses.deinit(allocator);
        }
        self.pieces.deinit(allocator);
        self.lines.deinit(allocator);
        self.arena.deinit();
    }

    // the url a terminal can open for a link: raw links to absolute urls
    fn terminalLink(link: []const u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, link, ui.raw_link_prefix)) return null;
        const url = link[ui.raw_link_prefix.len..];
        return if (std.mem.startsWith(u8, url, "/")) null else url;
    }

    // the link one of whose pieces has focus id `id`
    fn linkOf(self: *const RichText, id: ?usize) ?usize {
        for (self.link_focuses, 0..) |focuses, l| {
            for (focuses.items) |focus| if (focus.id == id) return l;
        }
        return null;
    }

    pub fn build(self: *RichText, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
        self.clearGrid();
        self.focus.clear();
        const max_width = constraint.max_size.width;
        if (max_width == 0 or constraint.max_size.height == 0) return;
        const focused_link = self.linkOf(root_focus.grandchild_id);

        try wgt.wrapLines(allocator, &self.lines, self.runes, if (self.pre) .none else .word, max_width, 0);
        const visible = @min(self.lines.items.len, constraint.max_size.height orelse self.lines.items.len);
        var width: usize = 1;
        for (self.lines.items[0..visible]) |line| width = @max(width, line.width);
        if (max_width) |w| width = if (self.center) w else @min(width, w);

        var grid = try Grid.init(allocator, .{ .width = width, .height = visible });
        errdefer grid.deinit();
        self.pieces.clearRetainingCapacity();
        for (self.lines.items[0..visible], 0..) |line, y| {
            var x: usize = if (self.center) (width -| line.width) / 2 else 0;
            for (self.runes[line.start..line.end], line.start..) |rune, i| {
                const rune_width = xitui.width.cellWidth(rune);
                if (x + rune_width > width) break;
                const link = self.span_links[self.span_of[i]];
                const cell = try grid.cell(x, y);
                cell.style = self.styles[self.span_of[i]];
                if (link) |l| {
                    if (terminalLink(self.links[l])) |url| cell.link = try grid.addLink(url);
                    if (l == focused_link) cell.style.inverted = true;
                    // extend this line's piece of the link, or start one
                    const items = self.pieces.items;
                    if (items.len > 0 and items[items.len - 1].link == l and items[items.len - 1].rect.y == y) {
                        items[items.len - 1].rect.size.width += rune_width;
                    } else {
                        try self.pieces.append(allocator, .{ .link = l, .rect = .{ .x = x, .y = y, .size = .{ .width = rune_width, .height = 1 } } });
                    }
                }
                try grid.setRune(x, y, rune);
                x += rune_width;
            }
        }

        // a link's pieces are consecutive, since its runes are
        var piece_index: usize = 0;
        for (self.pieces.items, 0..) |piece, i| {
            piece_index = if (i > 0 and self.pieces.items[i - 1].link == piece.link) piece_index + 1 else 0;
            const focuses = &self.link_focuses[piece.link];
            if (piece_index == focuses.items.len) {
                const focus = try Focus.create(allocator, .{ .custom = self.links[piece.link] });
                errdefer focus.destroy(allocator);
                focus.mode = .all;
                try focuses.append(allocator, focus);
            }
            try self.focus.addChild(allocator, focuses.items[piece_index], piece.rect.size, piece.rect.x, piece.rect.y);
        }

        // focus rests on a link's first piece, which stays while the link shows
        if (focused_link) |l| if (self.link_focuses[l].items.len > 0) {
            const first = self.link_focuses[l].items[0].id;
            if (self.focus.children.contains(first)) {
                root_focus.grandchild_id = first;
                self.focus.child_id = first;
            }
        };

        self.grid = grid;
    }

    pub fn input(self: *RichText, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
        _ = self;
        _ = allocator;
        _ = key;
        _ = root_focus;
    }

    pub fn clearGrid(self: *RichText) void {
        if (self.grid) |*grid| {
            grid.deinit();
            self.grid = null;
        }
    }

    pub fn getGrid(self: RichText) ?Grid {
        return self.grid;
    }

    pub fn getFocus(self: *RichText) *Focus {
        return self.focus;
    }
};

// an invisible widget that fills the horizontal space granted by its parent.
// used inside Box(horiz) with a min_size so the box reserves space for the
// children that follow, pushing them to the right.
pub const Spacer = struct {
    focus: *Focus,
    grid: ?Grid,

    pub fn init(allocator: std.mem.Allocator) !Spacer {
        return .{
            .focus = try Focus.create(allocator, .container),
            .grid = null,
        };
    }

    pub fn deinit(self: *Spacer, allocator: std.mem.Allocator) void {
        self.focus.destroy(allocator);
        if (self.grid) |*grid| {
            grid.deinit();
            self.grid = null;
        }
    }

    pub fn build(self: *Spacer, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
        _ = root_focus;
        self.clearGrid();
        const width = constraint.max_size.width orelse return;
        if (width == 0) return;
        self.grid = try Grid.init(allocator, .{ .width = width, .height = 1 });
    }

    pub fn input(self: *Spacer, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
        _ = self;
        _ = allocator;
        _ = key;
        _ = root_focus;
    }

    pub fn clearGrid(self: *Spacer) void {
        if (self.grid) |*grid| {
            grid.deinit();
            self.grid = null;
        }
    }

    pub fn getGrid(self: Spacer) ?Grid {
        return self.grid;
    }

    pub fn getFocus(self: *Spacer) *Focus {
        return self.focus;
    }
};

// a sub-header's search box: a labeled text input whose enter the owning view
// turns into a navigation. shared by the files, commits and thread tabs.
pub const SearchBox = struct {
    text_input: wgt.TextInput,
    session: *ui.Session,
    // where a browser without js posts the text. a url, since a route is too big
    // to keep in a widget on the wasm stack.
    action: []const u8,

    // the text width, narrowed toward the minimum when the row is tight
    const min_width = 18;
    const max_width = 30;

    // the room the box asks its row for
    pub const min_size: layout.MaybeSize = .{ .width = min_width + 2, .height = 3 };

    pub fn init(allocator: std.mem.Allocator, session: *ui.Session, label: []const u8, text_value: ?[]const u8, route: ui.RoutablePage) !SearchBox {
        var text_input = try wgt.TextInput.init(allocator, .{ .top_label = .{ .text = label }, .name = "search", .round_corners = true, .visible_width = max_width, .render_content = session.is_terminal });
        errdefer text_input.deinit(allocator);
        text_input.getFocus().mode = .all;
        if (text_value) |value| try text_input.setContent(allocator, value);
        const action = if (session.is_terminal) "" else try route.toUrl(session.page_arena);
        return .{ .text_input = text_input, .session = session, .action = action };
    }

    pub fn deinit(self: *SearchBox, allocator: std.mem.Allocator) void {
        self.text_input.deinit(allocator);
    }

    pub fn build(self: *SearchBox, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
        // the row leaves room for its other children's minimums, so this is what can be spared
        const room = (constraint.max_size.width orelse max_width + 2) -| 2;
        self.text_input.options.visible_width = std.math.clamp(room, min_width, max_width);
        self.text_input.options.bottom_label.text = if (root_focus.grandchild_id == self.getFocus().id) " press enter " else "";
        try self.text_input.build(allocator, constraint, root_focus);
        if (!self.session.is_terminal) {
            try self.session.text_inputs.put(self.session.arena.allocator(), self.getFocus().id, &self.text_input);
            try self.session.search_actions.put(self.session.arena.allocator(), self.getFocus().id, self.action);
        }
    }

    pub fn input(self: *SearchBox, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
        try self.text_input.input(allocator, key, root_focus);
    }

    // the typed text; the caller owns it
    pub fn text(self: *SearchBox, allocator: std.mem.Allocator) ![]u8 {
        return self.text_input.text(allocator);
    }

    // whether the cursor sits past the last character, where right-arrow leaves
    // the box rather than moving within it
    pub fn atEnd(self: *SearchBox) bool {
        return self.text_input.cursor == self.text_input.content.items.len;
    }

    pub fn clearGrid(self: *SearchBox) void {
        self.text_input.clearGrid();
    }

    pub fn getGrid(self: SearchBox) ?Grid {
        return self.text_input.getGrid();
    }

    pub fn getFocus(self: *SearchBox) *Focus {
        return self.text_input.getFocus();
    }
};

// a wrapping row of bordered options posted as one form field. the selection
// is the focused option, so a click selects on the web too.
pub const Radio = struct {
    // holds the options' flow, framed under the label when there is one
    box: wgt.Box(Widget),
    name: []const u8,
    values: []const []const u8,

    pub fn init(allocator: std.mem.Allocator, session: *ui.Session, name: []const u8, values: []const []const u8, initial: []const u8, label: ?[]const u8) !Radio {
        var box = try wgt.Box(Widget).init(allocator, .{
            .border = if (label != null) .single else null,
            .round_corners = true,
            .direction = .vert,
            .top_label = .{ .text = label orelse "" },
        });
        errdefer box.deinit(allocator);

        var flow = try WordFlow.init(allocator);
        errdefer flow.deinit(allocator);
        const pa = session.page_arena.allocator();
        const items = try pa.alloc(WordFlow.Item, values.len);
        for (items, values) |*item, value| item.* = .{ .text = value, .link = try pa.print(ui.radio_prefix ++ "{s}={s}", .{ name, value }) };
        try flow.setItems(allocator, items);
        for (flow.text_boxes.items, values) |*option, value| {
            if (std.mem.eql(u8, value, initial)) flow.focus.child_id = option.getFocus().id;
        }

        box.getFocus().child_id = flow.getFocus().id;
        try box.children.put(allocator, flow.getFocus().id, .{ .widget = .{ .word_flow = flow }, .rect = null, .min_size = null });
        return .{ .box = box, .name = name, .values = values };
    }

    pub fn deinit(self: *Radio, allocator: std.mem.Allocator) void {
        self.box.deinit(allocator);
    }

    fn optionFlow(self: *Radio) *WordFlow {
        return &self.box.children.values()[0].widget.word_flow;
    }

    // the focused option's value
    pub fn selected(self: *Radio) []const u8 {
        const options = self.optionFlow();
        return self.values[options.indexOfFocusId(options.focus.child_id orelse unreachable) orelse unreachable];
    }

    pub fn build(self: *Radio, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
        self.clearGrid();
        const options = self.optionFlow();
        const selected_id = options.focus.child_id;
        for (options.text_boxes.items) |*option| {
            option.options.border = if (option.getFocus().id == selected_id) .single else .hidden;
        }
        try self.box.build(allocator, constraint, root_focus);
    }

    // left and right step through the options in order, however they wrap
    pub fn input(self: *Radio, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
        _ = allocator;
        const options = self.optionFlow();
        const index = options.indexOfFocusId(options.focus.child_id orelse return) orelse return;
        const option_boxes = options.text_boxes.items;
        switch (key) {
            .arrow_left => if (index > 0) root_focus.setFocus(option_boxes[index - 1].getFocus().id),
            .arrow_right => if (index + 1 < option_boxes.len) root_focus.setFocus(option_boxes[index + 1].getFocus().id),
            else => {},
        }
    }

    pub fn clearGrid(self: *Radio) void {
        self.box.clearGrid();
    }

    pub fn getGrid(self: Radio) ?Grid {
        return self.box.getGrid();
    }

    pub fn getFocus(self: *Radio) *Focus {
        return self.box.getFocus();
    }
};

// a sub-header or tool row, which scrolls sideways once its children's minimum widths
// outgrow the window, like the page header: natively on the web, following the
// focused child in the terminal
pub const HeaderScroll = struct {
    scroll: wgt.Scroll(Widget),

    // an empty row, which the caller fills through `row`
    pub fn init(allocator: std.mem.Allocator, session: *const ui.Session) !HeaderScroll {
        // the outer box hands the row a max width, which the scroll alone can't
        var outer = try wgt.Box(Widget).init(allocator, .{ .border = null, .direction = .horiz });
        errdefer outer.deinit(allocator);
        {
            var row_box = try wgt.Box(Widget).init(allocator, .{ .border = null, .direction = .horiz });
            errdefer row_box.deinit(allocator);
            try outer.children.put(allocator, row_box.getFocus().id, .{ .widget = .{ .box = row_box }, .rect = null, .min_size = null });
            outer.getFocus().child_id = row_box.getFocus().id;
        }
        return .{ .scroll = try wgt.Scroll(Widget).init(allocator, .{ .box = outer }, .{ .direction = .horiz, .show_bar = false, .web_native = !session.is_terminal }) };
    }

    pub fn deinit(self: *HeaderScroll, allocator: std.mem.Allocator) void {
        self.scroll.deinit(allocator);
    }

    fn rowChild(self: *const HeaderScroll) *wgt.Box(Widget).Child {
        return &self.scroll.child.box.children.values()[0];
    }

    pub fn row(self: *const HeaderScroll) *wgt.Box(Widget) {
        return &self.rowChild().widget.box;
    }

    pub fn build(self: *HeaderScroll, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
        self.clearGrid();
        const row_box = self.row();
        // an empty row takes no space
        if (row_box.children.count() == 0) return;
        // bring the focused child into view at this build's width, which a parent
        // scroll narrows for its bar. one wider than the window shows its start,
        // so it doesn't scroll back and forth.
        if (!self.scroll.options.web_native) if (constraint.max_size.width) |view_width| if (row_box.getFocus().child_id) |id| if (row_box.children.get(id)) |child| if (child.rect) |rect| {
            const view: isize = @intCast(view_width);
            const right = rect.x + @min(@as(isize, @intCast(rect.size.width)), view);
            self.scroll.x = std.math.clamp(self.scroll.x, right - view, rect.x);
        };

        // the window's width, or the children's minimums when they need more.
        // only a max, since a min would stretch the row's last laid out child.
        const width: ?usize = if (constraint.max_size.width) |viewport| blk: {
            var needed: usize = 0;
            for (row_box.children.values()) |child| {
                if (child.min_size) |min_size| needed += min_size.width orelse 0;
            }
            break :blk @max(viewport, needed);
        } else null;
        self.rowChild().max_size = .{ .width = width, .height = null };
        try self.scroll.build(allocator, constraint, root_focus);
    }

    pub fn input(self: *HeaderScroll, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
        try self.scroll.input(allocator, key, root_focus);
    }

    pub fn clearGrid(self: *HeaderScroll) void {
        self.scroll.clearGrid();
    }

    pub fn getGrid(self: HeaderScroll) ?Grid {
        return self.scroll.getGrid();
    }

    pub fn getFocus(self: *HeaderScroll) *Focus {
        return self.scroll.getFocus();
    }
};

// a tab's sub-header: an optional search box and link on the left, then a
// spacer, then the clone url on the right. the owning view turns a submitted
// query into a route, so route building stays with the tab that knows its own url.
pub const SearchHeader = struct {
    scroll: HeaderScroll,
    session: *ui.Session,

    // a box following `url`, which carries its link prefix
    pub const Link = struct {
        text: []const u8,
        url: []const u8,
    };

    pub fn init(
        allocator: std.mem.Allocator,
        session: *ui.Session,
        handle: ui.RepoHandle,
        label: []const u8,
        text: ?[]const u8,
        show_input: bool,
        action: ui.RoutablePage,
        link: ?Link,
        // where the viewed branch or tag downloads from as a tar.gz
        tar_url: ?[]const u8,
    ) !SearchHeader {
        var scroll = try HeaderScroll.init(allocator, session);
        errdefer scroll.deinit(allocator);
        const box = scroll.row();

        // the search box only appears where an index can serve it.
        if (show_input) {
            var search_box = try SearchBox.init(allocator, session, label, text, action);
            errdefer search_box.deinit(allocator);
            box.getFocus().child_id = search_box.getFocus().id;
            try box.children.put(allocator, search_box.getFocus().id, .{ .widget = .{ .search_box = search_box }, .rect = null, .min_size = SearchBox.min_size });
        }

        if (link) |value| {
            var link_box = try wgt.TextBox.init(allocator, value.text, .{ .border = .single, .round_corners = true, .wrap_kind = .none });
            errdefer link_box.deinit(allocator);
            link_box.getFocus().mode = .all;
            link_box.getFocus().kind = .{ .custom = value.url };
            const size: layout.MaybeSize = .{ .width = try xitui.width.displayWidth(value.text) + 2, .height = 3 };
            if (box.getFocus().child_id == null) box.getFocus().child_id = link_box.getFocus().id;
            try box.children.put(allocator, link_box.getFocus().id, .{ .widget = .{ .text_box = link_box }, .rect = null, .min_size = size, .max_size = size });
        }

        // the spacer pushes the clone url to the right edge.
        {
            var spacer = try Spacer.init(allocator);
            errdefer spacer.deinit(allocator);
            try box.children.put(allocator, spacer.getFocus().id, .{ .widget = .{ .spacer = spacer }, .rect = null, .min_size = null, .flex = .grow });
        }

        if (session.data.host_kind == .server) {
            if (try CopyableText.initClone(allocator, session, handle, tar_url)) |value| {
                var clone_url = value;
                errdefer clone_url.deinit(allocator);
                const min_width = clone_url.minWidth();
                if (box.getFocus().child_id == null) box.getFocus().child_id = clone_url.getFocus().id;
                try box.children.put(allocator, clone_url.getFocus().id, .{ .widget = .{ .copyable_text = clone_url }, .rect = null, .min_size = .{ .width = min_width, .height = 3 }, .max_size = .{ .width = min_width, .height = 3 } });
            }
        }

        return .{ .scroll = scroll, .session = session };
    }

    pub fn deinit(self: *SearchHeader, allocator: std.mem.Allocator) void {
        self.scroll.deinit(allocator);
    }

    pub fn build(self: *SearchHeader, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
        self.clearGrid();
        try self.scroll.build(allocator, constraint, root_focus);
    }

    pub fn input(self: *SearchHeader, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
        const current = self.scroll.row().getFocus().child_id orelse return;
        if (self.searchBox()) |search_box| {
            if (current == search_box.getFocus().id) {
                // tab, and right-arrow past the last character, step to the
                // clone url beside the box
                if (key == .tab or (key == .arrow_right and search_box.atEnd())) {
                    if (self.cloneUrl()) |clone_url| {
                        root_focus.setFocus(clone_url.getFocus().id);
                        return;
                    }
                }
                return search_box.input(allocator, key, root_focus);
            }
        }
        const clone_url = self.cloneUrl() orelse return;
        // the link steps right to the clone url
        if (current != clone_url.getFocus().id) {
            if (key == .tab or key == .arrow_right) root_focus.setFocus(clone_url.getFocus().id);
            return;
        }
        if (key == .back_tab or (key == .arrow_left and clone_url.selected == 0)) {
            if (self.leading()) |focus| {
                root_focus.setFocus(focus.id);
                return;
            }
        }
        try clone_url.input(allocator, key, root_focus);
    }

    // the typed query when enter should submit it: the box exists and holds
    // focus. the caller owns the returned text.
    pub fn submittedText(self: *SearchHeader, allocator: std.mem.Allocator) !?[]u8 {
        const search_box = self.searchBox() orelse return null;
        if (self.scroll.row().getFocus().child_id != search_box.getFocus().id) return null;
        return try search_box.text(allocator);
    }

    // enter the header, preferring the box on the left.
    pub fn focusHeader(self: *SearchHeader, root_focus: *Focus) bool {
        const focus = self.leading() orelse (self.cloneUrl() orelse return false).getFocus();
        root_focus.setFocus(focus.id);
        return true;
    }

    pub fn hasFocusable(self: *SearchHeader) bool {
        return self.cloneUrl() != null or self.leading() != null;
    }

    // the search box, or the link
    fn leading(self: *SearchHeader) ?*Focus {
        for (self.scroll.row().children.values()) |*child| switch (child.widget) {
            .search_box => |*search_box| return search_box.getFocus(),
            .text_box => |*link_box| return link_box.getFocus(),
            else => {},
        };
        return null;
    }

    fn cloneUrl(self: *SearchHeader) ?*CopyableText {
        for (self.scroll.row().children.values()) |*child| switch (child.widget) {
            .copyable_text => |*copyable_text| return copyable_text,
            else => {},
        };
        return null;
    }

    fn searchBox(self: *SearchHeader) ?*SearchBox {
        for (self.scroll.row().children.values()) |*child| switch (child.widget) {
            .search_box => |*search_box| return search_box,
            else => {},
        };
        return null;
    }

    pub fn clearGrid(self: *SearchHeader) void {
        self.scroll.clearGrid();
    }

    pub fn getGrid(self: SearchHeader) ?Grid {
        return self.scroll.getGrid();
    }

    pub fn getFocus(self: *SearchHeader) *Focus {
        return self.scroll.getFocus();
    }
};

// a one-row, non-focusable status bar showing the current page's url
pub const Footer = struct {
    focus: *Focus,
    grid: ?Grid,
    session: *ui.Session,
    arena: std.heap.ArenaAllocator,
    url: []const u8 = "",
    url_width: usize = 0,

    pub fn init(allocator: std.mem.Allocator, session: *ui.Session) !Footer {
        return .{
            .focus = try Focus.create(allocator, .container),
            .grid = null,
            .session = session,
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *Footer, allocator: std.mem.Allocator) void {
        self.focus.destroy(allocator);
        if (self.grid) |*grid| grid.deinit();
        self.arena.deinit();
    }

    pub fn build(self: *Footer, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
        _ = root_focus;
        self.clearGrid();
        const width = constraint.max_size.width orelse return;
        if (width == 0) return;

        _ = self.arena.reset(.retain_capacity);
        self.url = "";
        self.url_width = 0;
        const aa = self.arena.allocator();
        const path = self.session.data.current_page.toUrl(&self.arena) catch return;
        const text = ui.terminalWebUrl(aa, self.session, path) catch return;
        self.url = text;

        var grid = try Grid.init(allocator, .{ .width = width, .height = 1 });
        errdefer grid.deinit();
        var utf8 = (std.unicode.Utf8View.init(text) catch return).iterator();
        // a terminal hyperlink to the page
        const link = try grid.addLink(text);
        var i: usize = 0;
        while (utf8.nextCodepoint()) |ch| {
            const rune_width = xitui.width.cellWidth(ch);
            if (i + rune_width > width) break;
            (try grid.cell(i, 0)).link = link;
            try grid.setRune(i, 0, ch);
            i += rune_width;
        }
        self.url_width = i;
        self.grid = grid;
    }

    pub fn input(self: *Footer, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
        _ = allocator;
        switch (key) {
            .mouse => |mouse| {
                if (mouse.ctrl or !inp.leftClickOn(root_focus, self.getFocus().id, mouse)) return;
                const rect = (root_focus.children.get(self.getFocus().id) orelse return).rect;
                if (mouse.x < rect.x + self.url_width) self.session.host_request = .{ .show_copyable_text = self.url };
            },
            else => {},
        }
    }

    pub fn clearGrid(self: *Footer) void {
        if (self.grid) |*grid| {
            grid.deinit();
            self.grid = null;
        }
    }

    pub fn getGrid(self: Footer) ?Grid {
        return self.grid;
    }

    pub fn getFocus(self: *Footer) *Focus {
        return self.focus;
    }
};

// a single-child wrapper that builds the child at its natural size and
// positions its grid in the middle of the area granted by the parent
// a bordered label, indented past the content it precedes
pub const SectionLabel = struct {
    box: wgt.Box(Widget),

    pub fn init(allocator: std.mem.Allocator, content: []const u8) !SectionLabel {
        var box = try wgt.Box(Widget).init(allocator, .{ .border = null, .direction = .horiz });
        errdefer box.deinit(allocator);

        {
            var gap = try wgt.Text.init(allocator, "  ");
            errdefer gap.deinit(allocator);
            try box.children.put(allocator, gap.getFocus().id, .{ .widget = .{ .text = gap }, .rect = null, .min_size = null });
        }

        {
            var tb = try wgt.TextBox.init(allocator, content, .{ .border = .single, .round_corners = true, .wrap_kind = .none });
            errdefer tb.deinit(allocator);
            tb.getFocus().mode = .all;
            try box.children.put(allocator, tb.getFocus().id, .{ .widget = .{ .text_box = tb }, .rect = null, .min_size = null });
        }

        box.getFocus().child_id = box.children.keys()[1];
        return .{ .box = box };
    }

    pub fn deinit(self: *SectionLabel, allocator: std.mem.Allocator) void {
        self.box.deinit(allocator);
    }

    pub fn build(self: *SectionLabel, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
        try self.box.build(allocator, constraint, root_focus);
    }

    pub fn input(self: *SectionLabel, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
        _ = self;
        _ = allocator;
        _ = key;
        _ = root_focus;
    }

    pub fn clearGrid(self: *SectionLabel) void {
        self.box.clearGrid();
    }

    pub fn getGrid(self: SectionLabel) ?Grid {
        return self.box.getGrid();
    }

    pub fn getFocus(self: *SectionLabel) *Focus {
        return self.box.getFocus();
    }
};

// a submit button, indented past its form's content. the web form POSTs
// the button's form; terminal hosts detect presses through `buttonId`.
pub const SubmitButton = struct {
    box: wgt.Box(Widget),

    pub fn init(allocator: std.mem.Allocator) !SubmitButton {
        return initLabeled(allocator, "submit");
    }

    pub fn initLabeled(allocator: std.mem.Allocator, label: []const u8) !SubmitButton {
        var box = try wgt.Box(Widget).init(allocator, .{ .border = null, .direction = .horiz });
        errdefer box.deinit(allocator);

        {
            var gap = try wgt.Text.init(allocator, "  ");
            errdefer gap.deinit(allocator);
            try box.children.put(allocator, gap.getFocus().id, .{ .widget = .{ .text = gap }, .rect = null, .min_size = null });
        }

        {
            var button = try wgt.TextBox.init(allocator, label, .{ .border = .single, .round_corners = true, .wrap_kind = .none });
            errdefer button.deinit(allocator);
            button.getFocus().mode = .all;
            // the renderer distinguishes plain clickables from buttons that
            // should POST to a server route by this kind.
            button.getFocus().kind = .{ .custom = "submit" };
            try box.children.put(allocator, button.getFocus().id, .{ .widget = .{ .text_box = button }, .rect = null, .min_size = .{ .width = label.len + 2, .height = null } });
        }

        box.getFocus().child_id = box.children.keys()[1];
        return .{ .box = box };
    }

    pub fn deinit(self: *SubmitButton, allocator: std.mem.Allocator) void {
        self.box.deinit(allocator);
    }

    pub fn setLabel(self: *SubmitButton, allocator: std.mem.Allocator, label: []const u8) !void {
        const button = &self.box.children.values()[1];
        try button.widget.text_box.setContent(allocator, label);
        button.min_size = .{ .width = label.len + 2, .height = null };
    }

    pub fn setBorder(self: *SubmitButton, border: wgt.Border) void {
        self.box.children.values()[1].widget.text_box.options.border = border;
    }

    pub fn build(self: *SubmitButton, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
        try self.box.build(allocator, constraint, root_focus);
    }

    pub fn input(self: *SubmitButton, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
        _ = self;
        _ = allocator;
        _ = key;
        _ = root_focus;
    }

    pub fn clearGrid(self: *SubmitButton) void {
        self.box.clearGrid();
    }

    pub fn getGrid(self: SubmitButton) ?Grid {
        return self.box.getGrid();
    }

    pub fn getFocus(self: *SubmitButton) *Focus {
        return self.box.getFocus();
    }

    // the button's focus id, for click hit-testing
    pub fn buttonId(self: *const SubmitButton) usize {
        return self.box.children.keys()[1];
    }
};

// keep `rect`, in a centered widget's space, in view within its scroll
pub fn scrollToCenteredRect(scroll: *wgt.Scroll(Widget), rect: layout.IRect) void {
    const center = &scroll.child.center;
    // where the last build placed the child, which outlives the grids
    const placed = center.focus.children.get(center.child.getFocus().id) orelse return;
    scroll.scrollToRect(.{ .x = rect.x, .y = rect.y + @as(isize, @intCast(placed.rect.y)), .size = rect.size });
}

pub const Center = struct {
    focus: *Focus,
    grid: ?Grid,
    child: *Widget,
    // caps the child's width, so a wider window centers it
    max_width: ?usize = null,

    pub fn init(allocator: std.mem.Allocator, child_widget: Widget) !Center {
        const child = try allocator.create(Widget);
        errdefer allocator.destroy(child);
        child.* = child_widget;
        return .{
            .focus = try Focus.create(allocator, .container),
            .grid = null,
            .child = child,
        };
    }

    pub fn deinit(self: *Center, allocator: std.mem.Allocator) void {
        self.focus.destroy(allocator);
        if (self.grid) |*grid| {
            grid.deinit();
            self.grid = null;
        }
        self.child.deinit(allocator);
        allocator.destroy(self.child);
    }

    pub fn build(self: *Center, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
        self.clearGrid();
        self.getFocus().clear();

        // build the child without forcing it to fill min_size; it sizes
        // itself to its content within the available max.
        const max_width = if (self.max_width) |cap| @min(cap, constraint.max_size.width orelse cap) else constraint.max_size.width;
        try self.child.build(allocator, .{
            .min_size = .{ .width = null, .height = null },
            .max_size = .{ .width = max_width, .height = constraint.max_size.height },
        }, root_focus);

        const child_grid = self.child.getGrid() orelse return;

        // prefer max when given; otherwise grow to max(min, child) so that
        // when only a min is set (e.g. the wasm path passes viewport rows
        // as min_height with no max), we can still vertically center while
        // letting taller content extend past the min.
        const width = if (constraint.max_size.width) |w| w else if (constraint.min_size.width) |min_w| @max(min_w, child_grid.size.width) else child_grid.size.width;
        const height = if (constraint.max_size.height) |h| h else if (constraint.min_size.height) |min_h| @max(min_h, child_grid.size.height) else child_grid.size.height;
        if (width == 0 or height == 0) return;

        const offset_x: usize = (width -| child_grid.size.width) / 2;
        const offset_y: usize = (height -| child_grid.size.height) / 2;

        var grid = try Grid.init(allocator, .{ .width = width, .height = height });
        errdefer grid.deinit();
        try grid.drawGrid(child_grid, offset_x, offset_y);
        try self.getFocus().addChild(allocator, self.child.getFocus(), child_grid.size, offset_x, offset_y);
        self.getFocus().child_id = self.child.getFocus().id;

        self.grid = grid;
    }

    pub fn input(self: *Center, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
        try self.child.input(allocator, key, root_focus);
    }

    pub fn clearGrid(self: *Center) void {
        if (self.grid) |*grid| {
            grid.deinit();
            self.grid = null;
        }
        self.child.clearGrid();
    }

    pub fn getGrid(self: Center) ?Grid {
        return self.grid;
    }

    pub fn getFocus(self: *Center) *Focus {
        return self.focus;
    }
};

// renders truecolor ANSI art
pub const AnsiArt = struct {
    focus: *Focus,
    grid: ?Grid,
    content: []const u8,

    pub fn init(allocator: std.mem.Allocator, content: []const u8) !AnsiArt {
        return .{
            .focus = try Focus.create(allocator, .container),
            .grid = null,
            .content = content,
        };
    }

    pub fn deinit(self: *AnsiArt, allocator: std.mem.Allocator) void {
        self.focus.destroy(allocator);
        if (self.grid) |*grid| {
            grid.deinit();
            self.grid = null;
        }
    }

    pub fn build(self: *AnsiArt, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
        _ = root_focus;
        self.clearGrid();

        // parse into rows of cells, then copy into a rectangular grid
        var rows: std.ArrayList(std.ArrayList(Grid.Cell)) = .empty;
        defer {
            for (rows.items) |*row| row.deinit(allocator);
            rows.deinit(allocator);
        }
        var row: std.ArrayList(Grid.Cell) = .empty;
        errdefer row.deinit(allocator);

        var style: Grid.Style = .{};
        var width: usize = 0;
        const content = self.content;
        var i: usize = 0;
        while (i < content.len) {
            const byte = content[i];
            if (byte == '\n') {
                width = @max(width, row.items.len);
                try rows.append(allocator, row);
                row = .empty;
                i += 1;
            } else if (byte == '\r') {
                // git may checkout the ansi art with crlf line endings on windows
                i += 1;
            } else if (byte == 0x1B and i + 1 < content.len and content[i + 1] == '[') {
                // CSI: scan to the final byte (0x40..0x7E); apply it if it's 'm'
                var j = i + 2;
                while (j < content.len and !(content[j] >= 0x40 and content[j] <= 0x7E)) j += 1;
                if (j >= content.len) {
                    i = content.len; // malformed trailing escape; stop
                } else {
                    if (content[j] == 'm') applySgr(&style, content[i + 2 .. j]);
                    i = j + 1;
                }
            } else {
                const len = std.unicode.utf8ByteSequenceLength(byte) catch 1;
                const end = @min(content.len, i + len);
                const rune = content[i..end];
                const codepoint = std.unicode.utf8Decode(rune) catch '�';
                // a foreground color does not make a space visible. only an
                // effective background makes it opaque; foreground state often
                // remains active through the padding at the end of a row.
                const effective_background = if (style.inverted) style.fg else style.bg;
                const transparent = end - i == 1 and rune[0] == ' ' and effective_background.kind == .none;
                try row.append(allocator, .{
                    .rune = if (transparent) 0 else codepoint,
                    .style = style,
                });
                if (!transparent and xitui.width.cellWidth(codepoint) == 2) {
                    try row.append(allocator, .{ .style = style, .continuation = true });
                }
                i = end;
            }
        }
        // a trailing row with content but no closing newline
        if (row.items.len > 0) {
            width = @max(width, row.items.len);
            try rows.append(allocator, row);
        } else {
            row.deinit(allocator);
        }
        row = .empty; // ownership moved into rows (or freed); keep errdefer safe

        const height = rows.items.len;
        if (width == 0 or height == 0) return;

        const clamped_w = @min(width, constraint.max_size.width orelse width);
        const clamped_h = @min(height, constraint.max_size.height orelse height);

        var grid = try Grid.init(allocator, .{ .width = clamped_w, .height = clamped_h });
        errdefer grid.deinit();
        for (rows.items[0..clamped_h], 0..) |r, y| {
            const n = @min(r.items.len, clamped_w);
            for (r.items[0..n], 0..) |cell, x| {
                if (cell.continuation) continue;
                (try grid.cell(x, y)).style = cell.style;
                try grid.setRune(x, y, cell.rune);
            }
        }
        self.grid = grid;
    }

    pub fn clearGrid(self: *AnsiArt) void {
        if (self.grid) |*grid| {
            grid.deinit();
            self.grid = null;
        }
    }

    pub fn getGrid(self: AnsiArt) ?Grid {
        return self.grid;
    }

    pub fn getFocus(self: *AnsiArt) *Focus {
        return self.focus;
    }

    fn applySgr(style: *Grid.Style, params: []const u8) void {
        var nums: [16]u32 = undefined;
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, params, ';');
        while (it.next()) |tok| {
            if (n >= nums.len) break;
            // an empty parameter (e.g. bare "\x1b[m") means 0
            nums[n] = std.fmt.parseInt(u32, tok, 10) catch 0;
            n += 1;
        }
        if (n == 0) {
            style.* = .{};
            return;
        }
        var i: usize = 0;
        while (i < n) : (i += 1) {
            switch (nums[i]) {
                0 => style.* = .{},
                7 => style.inverted = true,
                27 => style.inverted = false,
                39 => style.fg = .none,
                49 => style.bg = .none,
                38, 48 => {
                    // truecolor form: 38;2;r;g;b — anything else is ignored
                    if (i + 4 < n and nums[i + 1] == 2) {
                        const c: Grid.Color = .rgb(.{
                            .r = @truncate(nums[i + 2]),
                            .g = @truncate(nums[i + 3]),
                            .b = @truncate(nums[i + 4]),
                        });
                        if (nums[i] == 38) style.fg = c else style.bg = c;
                        i += 4;
                    }
                },
                else => {},
            }
        }
    }
};

// a full-screen wrapper that renders ANSI art behind whatever page it wraps
pub const AnsiBackground = struct {
    grid: ?Grid,
    child: *Widget,
    art: AnsiArt,
    session: *ui.Session,

    pub fn init(allocator: std.mem.Allocator, child_widget: Widget, session: *ui.Session) !AnsiBackground {
        var cw = child_widget;
        const child = allocator.create(Widget) catch |e| {
            cw.deinit(allocator);
            return e;
        };
        child.* = cw;
        errdefer {
            child.deinit(allocator);
            allocator.destroy(child);
        }
        return .{ .grid = null, .child = child, .art = try AnsiArt.init(allocator, session.data.ansi_art), .session = session };
    }

    pub fn deinit(self: *AnsiBackground, allocator: std.mem.Allocator) void {
        if (self.grid) |*grid| grid.deinit();
        self.art.deinit(allocator);
        self.child.deinit(allocator);
        allocator.destroy(self.child);
    }

    pub fn build(self: *AnsiBackground, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
        self.clearGrid();

        // make the wrapped page fill the whole available area
        try self.child.build(allocator, .{
            .min_size = .{
                .width = constraint.max_size.width orelse constraint.min_size.width,
                .height = constraint.max_size.height orelse constraint.min_size.height,
            },
            .max_size = constraint.max_size,
        }, root_focus);

        const foreground = self.child.getGrid() orelse return;
        if (!self.session.color) return;
        // terminals show the art only once they report a background to fade it toward
        const backdrop: ?Grid.Color.Rgb = if (self.session.is_terminal) self.session.terminal_background orelse return else null;
        self.art.content = self.session.data.ansi_art;
        try self.art.build(allocator, .{
            .min_size = .{ .width = null, .height = null },
            .max_size = .{ .width = foreground.size.width, .height = foreground.size.height },
        }, root_focus);
        // the web fades the art with css opacity instead
        const art_backdrop = backdrop orelse return;
        if (self.art.grid) |*art_grid| {
            for (art_grid.cells) |*cell| {
                cell.style.fg = fadeColor(cell.style.fg, art_backdrop);
                cell.style.bg = fadeColor(cell.style.bg, art_backdrop);
            }
            self.grid = try artBehind(allocator, foreground, art_grid.*);
        }
    }

    pub fn input(self: *AnsiBackground, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
        try self.child.input(allocator, key, root_focus);
    }

    pub fn clearGrid(self: *AnsiBackground) void {
        if (self.grid) |*grid| {
            grid.deinit();
            self.grid = null;
        }
        self.child.clearGrid();
        self.art.clearGrid();
    }

    pub fn getGrid(self: AnsiBackground) ?Grid {
        return self.grid orelse self.child.getGrid();
    }

    pub fn getFocus(self: *AnsiBackground) *Focus {
        return self.child.getFocus();
    }

    // a foreground cell counts as blank if it's empty or a bare space without styling
    fn cellIsBlank(cell: Grid.Cell) bool {
        if (cell.continuation) return false;
        if (cell.rune == 0) return true;
        return cell.rune == ' ' and
            cell.style.fg.kind == .none and cell.style.bg.kind == .none and !cell.style.inverted;
    }

    // the art is faded toward the background at this opacity so foreground
    // text stays legible over it
    pub const art_opacity = 15; // percent

    // the art parser only emits truecolor, so a palette color never occurs
    fn artRgb(color: Grid.Color) ?Grid.Color.Rgb {
        return if (color.kind == .rgb) color.toRgb() else null;
    }

    fn fadeColor(color: Grid.Color, backdrop: Grid.Color.Rgb) Grid.Color {
        const v = artRgb(color) orelse return color;
        const blend = struct {
            fn f(c: u8, b: u8) u8 {
                return @intCast((@as(u16, c) * art_opacity + @as(u16, b) * (100 - art_opacity)) / 100);
            }
        }.f;
        return .rgb(.{ .r = blend(v.r, backdrop.r), .g = blend(v.g, backdrop.g), .b = blend(v.b, backdrop.b) });
    }

    // terminals that don't support truecolor misparse a "38;2;r;g;b"/"48;2;…"
    // SGR as a list of plain SGR codes, so any channel value in 1..9 turns on
    // a text attribute (5/6 = blink, 7 = inverse, 8 = conceal, …).
    // snap such channels clear of that range so the backdrop doesn't blink or
    // hide text there; the ≤9/255 shift is imperceptible on terminals that
    // actually render truecolor.
    fn sgrSafe(color: Grid.Color) Grid.Color {
        const v = artRgb(color) orelse return color;
        const snap = struct {
            fn f(c: u8) u8 {
                return if (c >= 1 and c <= 9) 10 else c;
            }
        }.f;
        return .rgb(.{ .r = snap(v.r), .g = snap(v.g), .b = snap(v.b) });
    }

    // composites ANSI art behind a foreground grid
    fn artBehind(allocator: std.mem.Allocator, foreground: Grid, art_grid: Grid) !Grid {
        var out = try Grid.initFromGrid(allocator, foreground, foreground.size, 0, 0);
        errdefer out.deinit();

        const anchor_x = foreground.size.width -| art_grid.size.width;
        for (0..art_grid.size.height) |y| {
            for (0..art_grid.size.width) |x| {
                const src = (try art_grid.cell(x, y)).*;
                if (src.rune == 0) continue;
                const dst = try out.cell(anchor_x + x, y);
                const wide = x + 1 < art_grid.size.width and (try art_grid.cell(x + 1, y)).continuation;
                const next_dst = if (wide) try out.cell(anchor_x + x + 1, y) else null;
                // blank cells take the art; occupied cells take its background
                if (cellIsBlank(dst.*) and (if (next_dst) |next| cellIsBlank(next.*) else true)) {
                    dst.style = src.style;
                    dst.style.fg = sgrSafe(dst.style.fg);
                    dst.style.bg = sgrSafe(dst.style.bg);
                    try out.setRune(anchor_x + x, y, src.rune);
                } else {
                    const art_bg = sgrSafe(if (src.style.bg.kind == .none) src.style.fg else src.style.bg);
                    dst.style.bg = art_bg;
                    if (next_dst) |next| next.style.bg = art_bg;
                }
            }
        }
        return out;
    }
};

pub const CopyableText = struct {
    pub const Choice = struct {
        selector: []const u8 = "",
        text: []const u8,
        copyable_text: ?[]const u8 = null,
        label: []const u8 = "",
        bottom_label: []const u8 = "",
        // whether the text is cut off at the other choices' width instead of widening the widget
        clipped: bool = false,
        // the download button right of the text
        download: ?Download = null,
    };

    pub const Download = struct {
        label: []const u8,
        // the raw link the button follows
        link: []const u8,
    };

    box: wgt.Box(Widget),
    session: *ui.Session,
    choices: []Choice,
    selected: usize = 0,
    // zero when no choice has a download
    download_width: usize,

    pub fn init(allocator: std.mem.Allocator, session: *ui.Session, choices: []const Choice, initial: usize) !CopyableText {
        if (choices.len == 0) return error.MissingCopyableText;

        const owned_choices = try allocator.dupe(Choice, choices);
        errdefer allocator.free(owned_choices);

        var box = try wgt.Box(Widget).init(allocator, .{ .border = null, .direction = .horiz });
        errdefer box.deinit(allocator);

        if (choices.len > 1) for (choices) |choice| {
            var selector_box = try wgt.TextBox.init(allocator, choice.selector, .{ .border = .hidden, .round_corners = true, .wrap_kind = .none });
            errdefer selector_box.deinit(allocator);
            selector_box.getFocus().mode = .all;
            try box.children.put(allocator, selector_box.getFocus().id, .{ .widget = .{ .text_box = selector_box }, .rect = null, .min_size = .{ .width = choice.selector.len + 2, .height = 3 } });
        };

        {
            var text_input = try wgt.TextInput.init(allocator, .{
                .border = .single_dashed,
                .round_corners = true,
                .top_label = .{ .text = choices[initial].label },
                .bottom_label = .{ .text = choices[initial].bottom_label },
                .read_only = true,
                .render_content = session.is_terminal,
                .visible_width = null,
                .multiline = std.mem.indexOfScalar(u8, choices[initial].text, '\n') != null,
                .wrap = false,
            });
            errdefer text_input.deinit(allocator);
            text_input.getFocus().mode = .all;
            try text_input.setContent(allocator, choices[initial].text);
            box.getFocus().child_id = text_input.getFocus().id;
            try box.children.put(allocator, text_input.getFocus().id, .{ .widget = .{ .text_input = text_input }, .rect = null, .min_size = null, .flex = .shrink });
        }

        // the text input takes this space when the selected choice has no download
        var download_width: usize = 0;
        for (choices) |choice| {
            // rounded up to odd so the arrow can be centered
            if (choice.download) |download| download_width = @max(download_width, (download.label.len + 2) | 1);
        }
        if (download_width > 0) {
            const text = try session.page_arena.allocator().print("{s:>[1]}↓", .{ "", (download_width - 3) / 2 });
            var download = try wgt.TextBox.init(allocator, text, .{ .border = .single, .round_corners = true, .wrap_kind = .none });
            errdefer download.deinit(allocator);
            download.getFocus().mode = .all;
            try box.children.put(allocator, download.getFocus().id, .{ .widget = .{ .text_box = download }, .rect = null, .min_size = .{ .width = download_width, .height = 3 } });
        }

        return .{ .box = box, .session = session, .choices = owned_choices, .selected = initial, .download_width = download_width };
    }

    pub fn initClone(allocator: std.mem.Allocator, session: *ui.Session, handle: ui.RepoHandle, tar_url: ?[]const u8) !?CopyableText {
        const aa = session.page_arena.allocator();
        var choices: [4]Choice = undefined;
        var count: usize = 0;
        switch (handle.location) {
            .repo => |identity| {
                // the web serves the tar.gz, so the ssh choice of a private repo offers it too
                const tar_download: ?Download = if (tar_url) |tar| .{ .label = "tar.gz", .link = try aa.print(ui.raw_link_prefix ++ "{s}", .{tar}) } else null;
                if (session.data.git_ssh_url) |ssh_url| {
                    const url = try aa.print("{s}/{s}", .{ ssh_url, identity });
                    choices[count] = .{
                        .selector = "ssh",
                        .text = url,
                        .copyable_text = try aa.print("{s}git clone {s}", .{ session.data.git_ssh_prefix, url }),
                        .label = " clone with git ",
                        .download = tar_download,
                    };
                    count += 1;
                }
                const http_url = if (handle.read_access == .public) session.data.git_http_url else null;
                if (http_url) |base| {
                    const url = try aa.print("{s}/{s}", .{ base, identity });
                    choices[count] = .{
                        .selector = "http",
                        .text = url,
                        .copyable_text = try aa.print("git clone {s}", .{url}),
                        .label = " clone with git ",
                        .download = tar_download,
                    };
                    count += 1;
                    // the hf client, which reads public repos, names one owner/name.
                    // without a local dir it downloads into its own cache instead of a
                    // directory named after the repo, which is what git clone makes
                    const repo = try aa.dupe(u8, identity);
                    std.mem.replaceScalar(u8, repo, ':', '/');
                    choices[count] = .{
                        .selector = "hf",
                        .text = try aa.print("HF_ENDPOINT={s} hf download {s} --local-dir {s}", .{ base, repo, std.Io.Dir.path.basename(repo) }),
                        .label = " download with hf ",
                        .clipped = true,
                        .download = tar_download,
                    };
                    count += 1;
                    if (handle.torrent) {
                        choices[count] = .{
                            .selector = "torrent",
                            .text = try aa.print("{s}/{s}/torrent", .{ base, identity }),
                            .label = " download torrent ",
                            .clipped = true,
                            .download = .{ .label = "torrent", .link = try aa.print(ui.raw_link_prefix ++ "/{s}/torrent", .{identity}) },
                        };
                        count += 1;
                    }
                }
            },
            .fork => |f| if (session.data.git_ssh_url) |ssh_url| {
                const url = try aa.print("{s}/{s}+{s}", .{ ssh_url, f.identity, f.id });
                choices[count] = .{
                    .text = url,
                    .copyable_text = try aa.print("{s}git clone {s}", .{ session.data.git_ssh_prefix, url }),
                    .label = " clone with git ",
                };
                count += 1;
            },
        }
        if (count == 0) return null;
        return @as(?CopyableText, try init(allocator, session, choices[0..count], 0));
    }

    pub fn minWidth(self: *const CopyableText) usize {
        var width = maxWidth(self.choices) + 2;
        if (self.choices.len > 1) {
            for (self.choices) |choice| width += choice.selector.len + 2;
        }
        return width + self.download_width;
    }

    pub fn deinit(self: *CopyableText, allocator: std.mem.Allocator) void {
        self.box.deinit(allocator);
        allocator.free(self.choices);
    }

    pub fn build(self: *CopyableText, allocator: std.mem.Allocator, constraint: layout.Constraint, root_focus: *Focus) !void {
        self.clearGrid();

        if (self.choices.len > 1) {
            if (root_focus.grandchild_id) |id| {
                for (0..self.choices.len) |i| {
                    if (id != self.selector(i).getFocus().id) continue;
                    if (i != self.selected) try self.select(allocator, i);
                    root_focus.setFocus(self.textInput().getFocus().id);
                    break;
                }
            }

            const focused = root_focus.grandchild_id == self.textInput().getFocus().id;
            for (0..self.choices.len) |i| {
                self.selector(i).options.border = if (i == self.selected)
                    (if (focused) .double else .single)
                else
                    .hidden;
            }
        }
        if (self.downloadButton()) |child| {
            const download = self.choices[self.selected].download;
            child.hidden = download == null;
            if (download) |value| {
                child.widget.text_box.options.bottom_label.text = value.label;
                child.widget.text_box.getFocus().kind = .{ .custom = value.link };
            }
        }
        self.textInput().cursor = 0;
        self.textInput().scroll_offset = 0;
        try self.box.build(allocator, constraint, root_focus);

        if (!self.session.is_terminal) {
            const aa = self.session.arena.allocator();
            const id = self.textInput().getFocus().id;
            try self.session.text_inputs.put(aa, id, self.textInput());
        }
    }

    pub fn input(self: *CopyableText, allocator: std.mem.Allocator, key: Key, root_focus: *Focus) !void {
        switch (key) {
            .arrow_left => if (self.selected > 0) try self.select(allocator, self.selected - 1),
            .arrow_right => if (self.selected + 1 < self.choices.len) try self.select(allocator, self.selected + 1),
            .enter => if (self.session.is_terminal) self.show(),
            .mouse => |mouse| {
                if (self.choices.len > 1) for (0..self.choices.len) |i| {
                    if (!inp.leftClickOn(root_focus, self.selector(i).getFocus().id, mouse)) continue;
                    try self.select(allocator, i);
                    root_focus.setFocus(self.textInput().getFocus().id);
                    return;
                };
                if (self.session.is_terminal and !mouse.ctrl and inp.leftClickOn(root_focus, self.textInput().getFocus().id, mouse)) self.show();
            },
            else => {},
        }
    }

    fn select(self: *CopyableText, allocator: std.mem.Allocator, selected: usize) !void {
        self.selected = selected;
        const choice = self.choices[selected];
        const text_input = self.textInput();
        text_input.options.top_label.text = choice.label;
        text_input.options.bottom_label.text = choice.bottom_label;
        try text_input.setContent(allocator, choice.text);
    }

    fn show(self: *CopyableText) void {
        const choice = self.choices[self.selected];
        self.session.host_request = .{ .show_copyable_text = choice.copyable_text orelse choice.text };
    }

    pub fn textInput(self: *CopyableText) *wgt.TextInput {
        return &self.box.children.values()[if (self.choices.len > 1) self.choices.len else 0].widget.text_input;
    }

    fn selector(self: *CopyableText, index: usize) *wgt.TextBox {
        return &self.box.children.values()[index].widget.text_box;
    }

    // the child after the text input, there when any choice has a download
    fn downloadButton(self: *CopyableText) ?*wgt.Box(Widget).Child {
        const children = self.box.children.values();
        const index = (if (self.choices.len > 1) self.choices.len else 0) + 1;
        return if (index < children.len) &children[index] else null;
    }

    fn maxWidth(choices: []const Choice) usize {
        var width: usize = 0;
        for (choices) |choice| width = @max(width, if (choice.clipped) 0 else choice.text.len, choice.label.len, choice.bottom_label.len);
        return width;
    }

    pub fn clearGrid(self: *CopyableText) void {
        self.box.clearGrid();
    }

    pub fn getGrid(self: CopyableText) ?Grid {
        return self.box.getGrid();
    }

    pub fn getFocus(self: *CopyableText) *Focus {
        return self.box.getFocus();
    }
};
