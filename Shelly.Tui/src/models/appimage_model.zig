//! Installed AppImage loading and browsing state. The UI polls worker completion.
const std = @import("std");
const UpdateType = @import("appimage.zig").UpdateType;
const AppImage = @import("appimage.zig").AppImage;
const shelly_cli = @import("../services/shelly_cli.zig");
const error_copy = @import("../i18n/error_copy.zig");
const ShellyCli = shelly_cli.ShellyCli;
const Allocator = std.mem.Allocator;
const Paths = @import("../services/appimage_paths.zig").AppImagePaths;
const operation_model = @import("operation_model.zig");
const runtime = @import("../runtime.zig");
const translations = @import("../services/translations.zig");

const LoadState = struct {
    result: ?std.json.Parsed([]AppImage) = null,
    failure: ?anyerror = null,
    failure_detail: ?[]u8 = null,
    done: std.atomic.Value(bool) = .init(false),
};

pub const State = struct {
    source_draft: ?*SourceDraft = null,
    source_open: bool = false,
    source_button: vxfw.Button = .{ .label = "", .onClick = commands.Mouse.configureSource },
    install_form: ?*Form = null,
    install_closing: ?*Form = null,
    refresh_after_operation: bool = false,
    details_scroll: @import("vaxis").vxfw.ScrollView = .{ .children = .{ .slice = &.{} } },
    list_view: @import("vaxis").vxfw.ListView = .{ .children = .{ .slice = &.{} } },
    widgets_initialized: bool = false,
    parsed: ?std.json.Parsed([]AppImage) = null,
    cursor: usize = 0,
    details_active: bool = false,
    details_cursor: ?u32 = null,
    list_active: bool = false,
    checked: bool = false,
    failure: ?anyerror = null,
    failure_detail: []const u8 = "",
    load: ?*LoadState = null,
    load_thread: ?std.Thread = null,
    refresh_pending: bool = false,
    link_regions: link_regions.LinkRegions = .{},
    details_ctx: link_regions.DetailsContext = undefined,

    pub fn items(self: *const State) []const AppImage {
        return if (self.parsed) |parsed| parsed.value else &.{};
    }

    pub fn selected(self: *const State) ?*const AppImage {
        const apps = self.items();
        return if (self.cursor < apps.len) &apps[self.cursor] else null;
    }

    pub fn deinit(self: *State, allocator: Allocator) void {
        if (self.source_draft) |draft| draft.deinit(allocator);
        if (self.install_form) |form| form.deinit(allocator);
        if (self.install_closing) |form| form.deinit(allocator);
        if (self.load_thread) |thread| thread.join();
        if (self.load) |load| {
            if (load.result) |result| result.deinit();
            if (load.failure_detail) |detail| std.heap.page_allocator.free(detail);
            allocator.destroy(load);
        }
        if (self.parsed) |parsed| parsed.deinit();
        if (self.failure_detail.len > 0) allocator.free(self.failure_detail);
        self.link_regions.allocator = allocator;
        self.link_regions.deinit();
        self.* = .{};
    }

    pub fn refresh(self: *State, allocator: Allocator) !void {
        if (self.load != null) {
            self.refresh_pending = true;
            return;
        }
        const load = try allocator.create(LoadState);
        errdefer allocator.destroy(load);
        load.* = .{};
        self.load_thread = try std.Thread.spawn(.{}, loadInstalled, .{load});
        self.load = load;
        self.failure = null;
        if (self.failure_detail.len > 0) allocator.free(self.failure_detail);
        self.failure_detail = "";
    }

    pub fn poll(self: *State, allocator: Allocator) !bool {
        const load = self.load orelse return false;
        if (!load.done.load(.acquire)) return false;
        if (self.load_thread) |thread| thread.join();
        self.load_thread = null;
        self.load = null;
        defer allocator.destroy(load);
        self.checked = true;
        self.failure = load.failure;
        if (load.failure_detail) |detail| {
            if (self.failure_detail.len > 0) allocator.free(self.failure_detail);
            self.failure_detail = allocator.dupe(u8, detail) catch "";
        }
        if (load.result) |result| {
            var cursor = @min(self.cursor, result.value.len -| 1);
            if (self.selected()) |previous| for (result.value, 0..) |app, index| {
                const matches = if (previous.Path) |path|
                    if (app.Path) |candidate| std.mem.eql(u8, path, candidate) else false
                else
                    std.mem.eql(u8, previous.Name, app.Name);
                if (matches) {
                    cursor = index;
                    break;
                }
            };
            if (self.parsed) |parsed| parsed.deinit();
            if (self.failure_detail.len > 0) allocator.free(self.failure_detail);
            self.parsed = result;
            self.cursor = cursor;
            self.list_view.item_count = @intCast(result.value.len);
            self.list_view.jumpToItem(@intCast(cursor));
            self.details_scroll.scroll = .{};
            self.details_cursor = null;
            if (result.value.len == 0) self.details_active = false;
        }
        if (self.refresh_pending) {
            self.refresh_pending = false;
            try self.refresh(allocator);
        }
        return true;
    }
};

fn loadInstalled(load: *LoadState) void {
    defer load.done.store(true, .release);
    const allocator = std.heap.page_allocator;
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const cli: ShellyCli = .{ .allocator = allocator, .io = threaded.io() };
    load.result = cli.get_installed_appimages() catch |err| {
        load.failure = err;
        load.failure_detail = shelly_cli.takeErrorDetail();
        return;
    };
}

test "refresh results preserve identity and failures retain owned data" {
    const allocator = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(allocator);
    state.parsed = try std.json.parseFromSlice([]AppImage, allocator, "[{\"Name\":\"Editor\",\"Path\":\"/apps/editor\"}]", .{ .allocate = .alloc_always });
    state.details_active = true;
    const load = try allocator.create(LoadState);
    load.* = .{ .result = try std.json.parseFromSlice([]AppImage, allocator, "[{\"Name\":\"Other\"},{\"Name\":\"Renamed\",\"Path\":\"/apps/editor\"}]", .{ .allocate = .alloc_always }), .done = .init(true) };
    state.load = load;
    try std.testing.expect(try state.poll(allocator));
    try std.testing.expectEqual(@as(usize, 1), state.cursor);
    try std.testing.expect(state.details_active);
    const failed = try allocator.create(LoadState);
    failed.* = .{ .failure = error.CommandFailed, .done = .init(true) };
    state.load = failed;
    try std.testing.expect(try state.poll(allocator));
    try std.testing.expectEqual(error.CommandFailed, state.failure.?);
    try std.testing.expectEqualStrings("Renamed", state.selected().?.Name);
    try std.testing.expect(!try state.poll(allocator));
}

test "refresh requests coalesce and completed empty results clear details" {
    const allocator = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(allocator);
    const load = try allocator.create(LoadState);
    load.* = .{};
    state.load = load;
    try state.refresh(allocator);
    try state.refresh(allocator);
    try std.testing.expect(state.load == load);
    try std.testing.expect(state.refresh_pending);
    try std.testing.expect(!try state.poll(allocator));
    state.refresh_pending = false;
    state.details_active = true;
    state.cursor = 10;
    load.result = try std.json.parseFromSlice([]AppImage, allocator, "[]", .{});
    load.done.store(true, .release);
    try std.testing.expect(try state.poll(allocator));
    try std.testing.expect(state.checked);
    try std.testing.expect(state.selected() == null);
    try std.testing.expect(!state.details_active);
    try std.testing.expectEqual(@as(usize, 0), state.cursor);
}

test "list and details builders terminate at bounds and follow the cursor" {
    const allocator = std.testing.allocator;
    var model = try Model.init(allocator);
    defer model.deinit();
    model.appimage_state.parsed = try std.json.parseFromSlice([]AppImage, allocator, "[{\"Name\":\"First\",\"Path\":\"/a\"},{\"Name\":\"Second\",\"Path\":\"/b\"}]", .{ .allocate = .alloc_always });
    const ptr: *const Model = @constCast(model);

    try std.testing.expect(buildRow(ptr, 0, 0) != null);
    try std.testing.expect(buildRow(ptr, 1, 0) != null);
    try std.testing.expect(buildRow(ptr, 2, 0) == null);

    model.appimage_state.cursor = 0;
    try std.testing.expect(buildDetails(ptr, 0, 0) != null);
    try std.testing.expect(buildDetails(ptr, 1, 0) != null);
    try std.testing.expect(buildDetails(ptr, 2, 0) == null);
    model.appimage_state.cursor = 1;
    try std.testing.expect(buildDetails(ptr, 0, 0) != null);
    try std.testing.expect(buildDetails(ptr, 1, 0) != null);
    try std.testing.expect(buildDetails(ptr, 2, 0) == null);

    model.appimage_state.parsed.?.deinit();
    model.appimage_state.parsed = null;
    try std.testing.expect(buildDetails(ptr, 0, 0) == null);
}

const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Model = @import("../model.zig").Model;
const commands = @import("../commands.zig");
const AppImageView = @import("../views/appimage_view.zig");
const link_regions = @import("../views/components/link_regions.zig");

pub fn ensureLoaded(self: *Model, ctx: *vxfw.EventContext) !void {
    try pollSourceSave(self);
    const had_form = self.appimage_state.install_form != null;
    try pollInstallForm(self);
    if (had_form and self.appimage_state.install_form == null) try ctx.requestFocus(self.widget());
    if (self.appimage_state.install_form) |form| {
        if (!form.editing_path) try ctx.requestFocus(self.widget());
    }
    if (self.appimage_state.refresh_after_operation) {
        self.appimage_state.refresh_after_operation = false;
        try self.appimage_state.refresh(self.gpa);
        try ctx.tick(100, self.widget());
    }
    if (self.active != .appimage or self.appimage_state.checked or self.appimage_state.load != null) return;
    try self.appimage_state.refresh(self.gpa);
    try ctx.tick(100, self.widget());
}

pub fn handleKey(self: *Model, ctx: *vxfw.EventContext, input: vaxis.Key) !bool {
    initializeWidgets(self);
    const state = &self.appimage_state;
    if (commands.matches(input, .install)) {
        try openInstall(self, ctx);
        return true;
    }
    syncSelection(state);
    if (commands.matches(input, .configure_updates)) {
        try openSource(self, ctx);
        return true;
    }
    if (commands.matches(input, .remove)) {
        try openRemoval(self, ctx);
        return true;
    }
    const key = commands.vimNavigationKey(input) orelse input;
    if (commands.matches(key, .refresh_list)) {
        try state.refresh(self.gpa);
        try ctx.tick(100, self.widget());
    } else if (commands.matches(key, .back) or (state.details_active and commands.matches(key, .close))) {
        state.details_active = false;
        state.source_button.focused = false;
        state.list_active = true;
    } else if (state.details_active and state.source_button.focused and commands.matches(key, .confirm)) {
        try openSource(self, ctx);
    } else if (commands.matches(key, .details) or commands.matches(key, .select)) {
        state.details_active = state.selected() != null;
        state.list_active = !state.details_active;
    } else if (state.details_active) {
        if (commands.matches(key, .next) and !state.details_scroll.scroll.has_more_vertical) {
            state.source_button.focused = true;
            state.details_scroll.cursor = 1;
            state.details_scroll.scroll.wants_cursor = true;
            ctx.consumeAndRedraw();
            return true;
        }
        if (commands.matches(key, .previous)) {
            state.source_button.focused = false;
            state.details_scroll.cursor = 0;
        }
        if (commands.scrollKey(key)) |canonical| {
            try state.details_scroll.handleEvent(ctx, .{ .key_press = canonical });
        } else return false;
    } else if (commands.scrollKey(key) != null) {
        state.list_active = true;
        if (state.items().len > 0) try state.list_view.handleEvent(ctx, .{ .key_press = commands.scrollKey(key).? });
        syncSelection(state);
    } else return false;
    ctx.consumeAndRedraw();
    return true;
}

fn openRemoval(self: *Model, ctx: *vxfw.EventContext) !void {
    if (self.operation_state.install_job != null or self.overlay != null or self.appimage_state.install_form != null) return;
    const app = self.appimage_state.selected() orelse return;
    const target = if (app.Path) |path| (if (path.len > 0) path else app.Name) else app.Name;
    if (app.Name.len == 0) return;
    const prompt = try self.gpa.create(operation_model.SudoPrompt);
    errdefer self.gpa.destroy(prompt);
    const name = try self.gpa.dupe(u8, app.Name);
    errdefer self.gpa.free(name);
    const review = try std.fmt.allocPrint(self.gpa, "Remove AppImage: {f}\n\nInstallation: {f}\n\nThe installed AppImage and its desktop integration will be removed. Application configuration files will be kept.", .{ @import("diagnostics").safe(app.Name), @import("diagnostics").safe(target) });
    errdefer self.gpa.free(review);
    try ctx.requestFocus(self.widget());
    prompt.* = .{ .name = name, .action = .remove, .backend = .appimage, .elevated = false, .review_text = review };
    self.overlay = .{ .sudo = prompt };
    ctx.consumeAndRedraw();
}

fn buildRow(ptr: *const anyopaque, index: usize, _: usize) ?vxfw.Widget {
    const self: *const Model = @ptrCast(@alignCast(ptr));
    const apps = self.appimage_state.items();
    if (index >= apps.len) return null;
    return .{ .userdata = @constCast(&apps[index]), .drawFn = AppImageView.drawRow };
}

fn buildDetails(ptr: *const anyopaque, index: usize, _: usize) ?vxfw.Widget {
    const self: *Model = @ptrCast(@alignCast(@constCast(ptr)));
    const app = self.appimage_state.selected() orelse return null;
    if (index > 1) return null;
    if (index == 1) {
        var widget = @constCast(&self.appimage_state.source_button).widget();
        widget.drawFn = AppImageView.drawConfigureButton;
        return widget;
    }
    self.appimage_state.link_regions.allocator = self.gpa;
    self.appimage_state.details_ctx = .{ .data = @constCast(app), .regions = &self.appimage_state.link_regions, .display = self.settings_state.file_size_display };
    return .{
        .userdata = &self.appimage_state.details_ctx,
        .drawFn = AppImageView.drawDetailsLinked,
        .eventHandler = link_regions.contextEvent,
    };
}

pub fn focusPane(self: *Model, ctx: *vxfw.EventContext, target: commands.Mouse.FocusTarget) !void {
    const state = &self.appimage_state;
    if (state.install_form != null) return;
    if (state.source_open) {
        if (target != .results or state.source_draft.?.save_job != null) return;
        discardSourceDraft(self);
    }
    if (target == .details) {
        if (state.selected() == null) return;
        state.details_active = true;
        state.list_active = false;
        try ctx.requestFocus(self.widget());
    } else {
        operation_model.closeOverlay(self);
        state.details_active = false;
        state.source_button.focused = false;
        state.list_active = target == .results;
        try ctx.requestFocus(self.widget());
    }
    ctx.redraw = true;
}

pub fn selectRow(self: *Model, ctx: *vxfw.EventContext, identity: *const AppImage) !void {
    const state = &self.appimage_state;
    if (self.active != .appimage or self.help_open or self.overlay != null or state.source_open or state.install_form != null) return;
    for (state.items(), 0..) |*item, index| {
        if (item == identity) {
            state.list_view.cursor = @intCast(index);
            state.list_active = true;
            state.details_active = false;
            syncSelection(state);
            try ctx.requestFocus(self.widget());
            ctx.consumeAndRedraw();
            return;
        }
    }
}

pub fn appImageView(self: *Model) AppImageView.View {
    const state = &self.appimage_state;
    syncSelection(state);
    if (state.details_cursor == null or state.details_cursor.? != @as(u32, @intCast(state.cursor))) {
        state.details_scroll.scroll = .{};
        state.details_cursor = @as(u32, @intCast(state.cursor));
    }
    return .{ .model = self, .result_list = @import("../views/components/result_list.zig").widget(self, .appimage), .state = state, .list_percent = self.list_percent.appimage, .help = if (self.help_open) &self.help_panel else null };
}

fn syncSelection(state: *State) void {
    const cursor = @min(state.list_view.cursor, state.items().len -| 1);
    if (state.cursor != cursor) {
        state.cursor = cursor;
        state.source_button.focused = false;
        state.details_scroll.scroll = .{};
        state.details_cursor = null;
    }
}

fn initializeWidgets(self: *Model) void {
    const state = &self.appimage_state;
    state.link_regions.allocator = self.gpa;
    if (!state.widgets_initialized) {
        state.list_view = .{ .item_count = @intCast(state.items().len), .children = .{ .builder = .{ .userdata = self, .buildFn = buildRow } } };
        state.list_view.jumpToItem(@intCast(state.cursor));
        const styles = @import("../views/components/styles.zig");
        state.source_button.label = translations._("[Configure update source]");
        state.source_button.userdata = self;
        state.source_button.style = styles.action_button;
        state.details_scroll = .{ .item_count = 2, .children = .{ .builder = .{ .userdata = self, .buildFn = buildDetails } } };
        state.widgets_initialized = true;
    }
    state.list_view.item_count = @intCast(state.items().len);
}

pub fn appendContent(self: *Model, ctx: vxfw.DrawContext, children: *std.ArrayList(vxfw.SubSurface)) Allocator.Error!void {
    if (self.appimage_state.install_form != null) return AppImageView.drawInstall(self.appimage_state.install_form.?, self.settings_state.settings.header_icons, ctx, children);
    initializeWidgets(self);
    try appImageView(self).appendContent(ctx, children);
}

test "optional AppImage page renders loaded and empty states and navigates details" {
    vxfw.DrawContext.init(.unicode);
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    const settings_model = @import("settings_model.zig");
    try std.testing.expect(!model.tabEnabled(.appimage));
    settings_model.applySettings(model, .{ .appimage_enabled = true });
    try std.testing.expect(model.tabEnabled(.appimage));
    model.active = .appimage;
    model.appimage_state.checked = true;
    model.appimage_state.parsed = try std.json.parseFromSlice([]AppImage, std.testing.allocator, "[{\"Name\":\"Editor\",\"Description\":\"An editor\",\"Path\":\"/tmp/Editor.AppImage\"}]", .{ .allocate = .alloc_always });
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer events.cmds.deinit(std.testing.allocator);
    try std.testing.expect(try handleKey(model, &events, commands.bindings.details));
    try std.testing.expect(model.appimage_state.details_active);
    for ([_]u16{ 1, 40, 100 }) |width| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        try appendContent(model, .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 24 }, .cell_size = .{ .width = 10, .height = 20 } }, &children);
        for (children.items) |child| {
            try std.testing.expect(child.origin.col + child.surface.size.width <= width);
            try std.testing.expect(child.origin.row + child.surface.size.height <= 24);
        }
    }
    try std.testing.expect(try handleKey(model, &events, commands.bindings.back));
    try std.testing.expect(!model.appimage_state.details_active);
    settings_model.applySettings(model, .{});
    try std.testing.expectEqual(@import("../model.zig").Tab.packages, model.active);
}

test "moving selection shows the correct app, resets details scroll, and stacks on narrow terminals" {
    const allocator = std.testing.allocator;
    var model = try Model.init(allocator);
    defer model.deinit();
    const settings_model = @import("settings_model.zig");
    try std.testing.expect(!model.tabEnabled(.appimage));
    settings_model.applySettings(model, .{ .appimage_enabled = true });
    model.active = .appimage;
    model.appimage_state.checked = true;
    model.appimage_state.parsed = try std.json.parseFromSlice([]AppImage, allocator, "[{\"Name\":\"First\",\"Path\":\"/a\"},{\"Name\":\"Second\",\"Path\":\"/b\"},{\"Name\":\"Third\",\"Path\":\"/c\"}]", .{ .allocate = .alloc_always });
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer events.cmds.deinit(std.testing.allocator);

    const collect = struct {
        fn text(alloc: Allocator, output: *std.ArrayList(u8), surface: vxfw.Surface) Allocator.Error!void {
            for (surface.buffer) |cell| try output.appendSlice(alloc, cell.char.grapheme);
            for (surface.children) |child| try text(alloc, output, child.surface);
        }
    };

    // Select the middle app and open its details on a wide terminal.
    try std.testing.expect(try handleKey(model, &events, commands.bindings.next));
    try std.testing.expectEqual(@as(usize, 1), model.appimage_state.cursor);
    try std.testing.expect(try handleKey(model, &events, commands.bindings.details));
    try std.testing.expect(model.appimage_state.details_active);

    var wide: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer wide.deinit();
    var wide_children: std.ArrayList(vxfw.SubSurface) = .empty;
    try appendContent(model, .{ .arena = wide.allocator(), .min = .{}, .max = .{ .width = 100, .height = 30 }, .cell_size = .{ .width = 10, .height = 20 } }, &wide_children);
    var rendered: std.ArrayList(u8) = .empty;
    try collect.text(wide.allocator(), &rendered, wide_children.items[1].surface);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "Second") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "First") == null);

    // Scrolling the details then moving selection resets the details scroll so
    // the newly selected app is shown from the top instead of stale content.
    model.appimage_state.details_scroll.scroll.top = 5;
    try std.testing.expect(try handleKey(model, &events, commands.bindings.back));
    try std.testing.expect(try handleKey(model, &events, commands.bindings.next));
    try std.testing.expectEqual(@as(usize, 2), model.appimage_state.cursor);
    var again: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer again.deinit();
    var again_children: std.ArrayList(vxfw.SubSurface) = .empty;
    try appendContent(model, .{ .arena = again.allocator(), .min = .{}, .max = .{ .width = 100, .height = 30 }, .cell_size = .{ .width = 10, .height = 20 } }, &again_children);
    try std.testing.expectEqual(@as(u32, 0), model.appimage_state.details_scroll.scroll.top);
    rendered.clearRetainingCapacity();
    try collect.text(again.allocator(), &rendered, again_children.items[1].surface);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "Third") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "Second") == null);

    // Mouse/widget navigation can change the ListView cursor outside handleKey.
    model.appimage_state.list_view.jumpToItem(0);
    _ = appImageView(model);
    try std.testing.expectEqualStrings("First", model.appimage_state.selected().?.Name);
    try std.testing.expectEqual(@as(u32, 0), model.appimage_state.details_scroll.scroll.top);

    // Narrow terminals keep the active pane within bounds.
    model.appimage_state.details_active = false;
    var narrow: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer narrow.deinit();
    var narrow_children: std.ArrayList(vxfw.SubSurface) = .empty;
    try appendContent(model, .{ .arena = narrow.allocator(), .min = .{}, .max = .{ .width = 40, .height = 24 }, .cell_size = .{ .width = 10, .height = 20 } }, &narrow_children);
    for (narrow_children.items) |child| {
        try std.testing.expect(child.origin.col + child.surface.size.width <= 40);
        try std.testing.expect(child.origin.row + child.surface.size.height <= 24);
    }
}

const PathJob = struct {
    arena: std.heap.ArenaAllocator,
    input: []const u8,
    cwd: []const u8,
    home: []const u8,
    validate: bool,
    show_hidden: bool,
    generation: usize,
    completion: ?Paths.Completion = null,
    directory: ?[]const u8 = null,
    browsing_directory: bool = false,
    path: ?[]const u8 = null,
    failure: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),
};

const BrowserPosition = struct { directory: []u8, selected: []u8, first_visible: usize };

pub const Form = struct {
    positions: std.ArrayList(BrowserPosition) = .empty,
    field: vxfw.TextField,
    cwd: [:0]const u8,
    home: []const u8,
    generation: usize = 0,
    failure: ?anyerror = null,
    job: ?*PathJob = null,
    pending_job: ?*PathJob = null,
    thread: ?std.Thread = null,
    completion: ?Paths.Completion = null,
    completion_index: usize = 0,
    editing_path: bool = false,
    show_hidden: bool = false,
    first_visible: usize = 0,
    directory: ?[]const u8 = null,
    has_parent: bool = false,

    pub fn deinit(self: *Form, allocator: std.mem.Allocator) void {
        if (self.thread) |thread| thread.join();
        if (self.job) |job| destroyPathJob(job);
        if (self.pending_job) |job| destroyPathJob(job);
        for (self.positions.items) |position| {
            allocator.free(position.directory);
            allocator.free(position.selected);
        }
        self.positions.deinit(allocator);
        self.field.deinit();
        if (self.completion) |completion| (Paths{ .allocator = allocator }).freeCompletion(completion);
        if (self.directory) |directory| allocator.free(directory);
        allocator.free(self.cwd);
        allocator.free(self.home);
        allocator.destroy(self);
    }
};

fn destroyPathJob(job: *PathJob) void {
    job.arena.deinit();
    std.heap.page_allocator.destroy(job);
}

pub fn openInstall(self: *Model, ctx: *vxfw.EventContext) !void {
    if (self.operation_state.install_job != null or self.overlay != null or self.appimage_state.install_form != null or self.appimage_state.install_closing != null) return;
    const form = try self.gpa.create(Form);
    errdefer self.gpa.destroy(form);
    const home = try browserHome(self.gpa, ctx.io, runtime.environ_map.get("HOME"));
    errdefer self.gpa.free(home);
    const cwd = try self.gpa.dupeSentinel(u8, home, 0);
    errdefer self.gpa.free(cwd);
    form.* = .{ .field = vxfw.TextField.init(self.gpa), .cwd = cwd, .home = home };
    self.appimage_state.install_form = form;
    errdefer {
        self.appimage_state.install_form = null;
        form.field.deinit();
    }
    try form.field.insertSliceAtCursor(home);
    if (!std.mem.endsWith(u8, home, "/")) try form.field.insertSliceAtCursor("/");
    try ctx.requestFocus(self.widget());
    try startPathJob(self, ctx, false);
    ctx.consumeAndRedraw();
}

fn resolvePathThread(job: *PathJob) void {
    defer job.done.store(true, .release);
    const allocator = job.arena.allocator();
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const paths: Paths = .{ .allocator = allocator, .show_hidden = job.show_hidden };
    const resolved = paths.resolve(job.input, job.cwd, job.home) catch |err| {
        job.failure = err;
        return;
    };
    const stat = std.Io.Dir.cwd().statFile(threaded.io(), resolved, .{}) catch null;
    if (stat != null and stat.?.kind == .directory) {
        job.directory = resolved;
        job.browsing_directory = true;
        const input = std.fmt.allocPrint(allocator, "{s}/", .{resolved}) catch |err| {
            job.failure = err;
            return;
        };
        const browser_paths: Paths = .{
            .allocator = allocator,
            .show_hidden = job.show_hidden,
            .max_entries_examined = std.math.maxInt(usize),
            .max_suggestions = std.math.maxInt(usize),
        };
        job.completion = browser_paths.complete(threaded.io(), input, job.cwd, job.home) catch |err| {
            job.failure = err;
            return;
        };
    } else if (job.validate) {
        job.path = paths.validate(threaded.io(), job.input, job.cwd, job.home) catch |err| {
            job.failure = err;
            return;
        };
    } else {
        job.directory = std.fs.path.dirname(resolved) orelse "/";
        job.completion = paths.complete(threaded.io(), job.input, job.cwd, job.home) catch |err| {
            job.failure = err;
            return;
        };
    }
}

fn startPathJob(self: *Model, ctx: *vxfw.EventContext, validate: bool) !void {
    const form = self.appimage_state.install_form.?;
    try rememberBrowserPosition(form);
    const input = try form.field.buf.dupe();
    defer self.gpa.free(input);
    const job = try std.heap.page_allocator.create(PathJob);
    errdefer std.heap.page_allocator.destroy(job);
    job.* = .{ .arena = .init(std.heap.page_allocator), .input = undefined, .cwd = undefined, .home = undefined, .validate = validate, .show_hidden = form.show_hidden, .generation = form.generation };
    errdefer job.arena.deinit();
    job.input = try job.arena.allocator().dupe(u8, input);
    job.cwd = try job.arena.allocator().dupe(u8, form.cwd);
    job.home = try job.arena.allocator().dupe(u8, form.home);
    try ctx.tick(100, self.widget());
    form.generation += 1;
    job.generation = form.generation;
    if (form.job != null) {
        if (form.pending_job) |pending| destroyPathJob(pending);
        form.pending_job = job;
        form.failure = null;
        return;
    }
    form.thread = try std.Thread.spawn(.{}, resolvePathThread, .{job});
    form.job = job;
    form.failure = null;
}

fn choosePath(form: *Form) !void {
    const completion = form.completion orelse return;
    if (completion.candidates.len == 0) return;
    const path = completion.candidates[form.completion_index % completion.candidates.len].path;
    form.field.clearRetainingCapacity();
    try form.field.insertSliceAtCursor(path);
    form.completion_index = form.completion_index % completion.candidates.len + 1;
    const validating = if (form.pending_job) |pending| pending.validate else if (form.job) |active| active.validate else false;
    if (validating) form.generation += 1;
}

pub fn activateInstallPath(form: *Form, index: usize) !void {
    form.editing_path = false;
    try selectInstallPath(form, index);
}

pub fn selectInstallPath(form: *Form, index: usize) !void {
    const completion = form.completion orelse return;
    if (index >= completion.candidates.len) return;
    try rememberBrowserPosition(form);
    form.completion_index = index;
    try choosePath(form);
}

pub fn moveInstallSelection(form: *Form, down: bool) !void {
    const completion = form.completion orelse return;
    const count = completion.candidates.len;
    if (count == 0) return;
    const current = form.completion_index -| 1;
    const index = if (form.completion_index == 0) @as(usize, 0) else if (down) @min(current + 1, count - 1) else current -| 1;
    try selectInstallPath(form, index);
}

pub fn captureInstall(self: *Model, ctx: *vxfw.EventContext, event: vxfw.Event) !bool {
    const form = self.appimage_state.install_form orelse return false;
    var edited = false;
    switch (event) {
        .key_press => |input| {
            const browsing = !form.editing_path;
            const key = if (browsing) commands.vimNavigationKey(input) orelse input else input;
            const directory_selected = if (form.completion) |completion|
                completion.candidates.len > 0 and form.completion_index > 0 and
                    completion.candidates[(form.completion_index - 1) % completion.candidates.len].is_directory
            else
                false;
            if (browsing and commands.matches(input, .toggle_hidden)) {
                if (form.job == null) {
                    try rememberBrowserPosition(form);
                    form.field.clearRetainingCapacity();
                    try form.field.insertSliceAtCursor(form.directory orelse form.cwd);
                    try form.field.insertSliceAtCursor("/");
                    form.generation += 1;
                    form.show_hidden = !form.show_hidden;
                    try startPathJob(self, ctx, false);
                }
            } else if (browsing and (key.matches('/', .{}) or key.matches(vaxis.Key.tab, .{}))) {
                form.editing_path = true;
                try ctx.requestFocus(form.field.widget());
            } else if (key.matches(vaxis.Key.escape, .{})) {
                try ctx.requestFocus(self.widget());
                if (form.editing_path) {
                    form.field.clearRetainingCapacity();
                    try form.field.insertSliceAtCursor(form.directory orelse form.cwd);
                    try startPathJob(self, ctx, false);
                    form.editing_path = false;
                } else {
                    form.generation += 1;
                    self.appimage_state.install_form = null;
                    if (form.job == null) {
                        form.deinit(self.gpa);
                    } else {
                        self.appimage_state.install_closing = form;
                        try ctx.tick(100, self.widget());
                    }
                }
            } else if (browsing and key.matches(vaxis.Key.left, .{})) {
                if (form.has_parent) {
                    try selectInstallPath(form, 0);
                    try startPathJob(self, ctx, false);
                }
            } else if (browsing and key.matches(vaxis.Key.right, .{})) {
                if (directory_selected) try startPathJob(self, ctx, false);
            } else if (key.matches(vaxis.Key.up, .{}) or key.matches(vaxis.Key.down, .{})) {
                form.editing_path = false;
                try ctx.requestFocus(self.widget());
                try moveInstallSelection(form, key.matches(vaxis.Key.down, .{}));
            } else if (key.matches(vaxis.Key.tab, .{})) {
                const fetch = if (form.completion) |completion|
                    completion.candidates.len == 1 and completion.candidates[0].is_directory
                else
                    true;
                if (fetch) try startPathJob(self, ctx, false) else try choosePath(form);
            } else if (key.matches(vaxis.Key.enter, .{})) {
                try startPathJob(self, ctx, !directory_selected);
            } else if (form.editing_path) {
                try form.field.handleEvent(ctx, event);
                edited = true;
            }
        },
        .paste => |text| {
            form.failure = null;
            form.editing_path = true;
            try ctx.requestFocus(form.field.widget());
            try form.field.insertSliceAtCursor(text);
            edited = true;
        },
        .mouse => |mouse| {
            const down = commands.Mouse.wheelDown(mouse) orelse return false;
            try commands.Mouse.movePath(form, down);
        },
        else => return false,
    }
    if (edited) {
        form.generation += 1;
        form.failure = null;
        if (form.completion) |completion| (Paths{ .allocator = self.gpa }).freeCompletion(completion);
        form.completion = null;
    }
    ctx.consumeAndRedraw();
    return true;
}

fn rememberBrowserPosition(form: *Form) !void {
    const directory = form.directory orelse return;
    const completion = form.completion orelse return;
    if (form.completion_index == 0 or (form.has_parent and form.completion_index == 1)) return;
    const path = completion.candidates[form.completion_index - 1].path;
    const allocator = form.field.buf.allocator;
    for (form.positions.items) |*position| {
        if (std.mem.eql(u8, position.directory, directory)) {
            const selected = try allocator.dupe(u8, path);
            allocator.free(position.selected);
            position.selected = selected;
            position.first_visible = form.first_visible;
            return;
        }
    }
    const owned_directory = try allocator.dupe(u8, directory);
    errdefer allocator.free(owned_directory);
    const selected = try allocator.dupe(u8, path);
    errdefer allocator.free(selected);
    if (form.positions.items.len == 32) {
        const old = form.positions.orderedRemove(0);
        allocator.free(old.directory);
        allocator.free(old.selected);
    }
    try form.positions.append(allocator, .{ .directory = owned_directory, .selected = selected, .first_visible = form.first_visible });
}

fn returningDirectoryIndex(
    previous: ?[]const u8,
    directory: []const u8,
    candidates: []const Paths.Candidate,
) usize {
    const child = previous orelse return 0;
    const parent = std.fs.path.dirname(child) orelse return 0;
    if (!std.mem.eql(u8, parent, directory)) return 0;

    for (candidates, 0..) |candidate, index| {
        if (candidate.is_directory and
            std.mem.eql(u8, std.mem.trimEnd(u8, candidate.path, "/"), child))
            return index;
    }
    return 0;
}

pub fn pollInstallForm(self: *Model) !void {
    if (self.appimage_state.install_closing) |form| {
        if (form.job == null or form.job.?.done.load(.acquire)) {
            form.deinit(self.gpa);
            self.appimage_state.install_closing = null;
        }
    }
    const form = self.appimage_state.install_form orelse return;
    const job = form.job orelse return;
    if (!job.done.load(.acquire)) return;
    if (form.thread) |thread| thread.join();
    form.thread = null;
    form.job = null;
    defer destroyPathJob(job);
    if (form.pending_job) |pending| {
        form.pending_job = null;
        if (pending.generation != form.generation) {
            destroyPathJob(pending);
            return;
        }
        form.thread = std.Thread.spawn(.{}, resolvePathThread, .{pending}) catch |err| {
            destroyPathJob(pending);
            form.failure = err;
            return;
        };
        form.job = pending;
        return;
    }
    if (job.generation != form.generation) return;
    form.failure = job.failure;
    if (job.failure != null) return;
    if (job.path) |path| {
        const prompt = try self.gpa.create(operation_model.SudoPrompt);
        errdefer self.gpa.destroy(prompt);
        const name = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(name);
        const review = try std.fmt.allocPrint(self.gpa, "Install from: {f}\n\nShelly executes this AppImage to extract its metadata. Only install files you trust. An existing installation may be replaced. The configured AppImage installation directory will be used.", .{@import("diagnostics").safe(path)});
        prompt.* = .{ .name = name, .backend = .appimage, .elevated = false, .review_text = review };
        self.overlay = .{ .sudo = prompt };
        self.appimage_state.install_form = null;
        form.deinit(self.gpa);
    } else if (job.completion) |completion| {
        const directory = try self.gpa.dupe(u8, job.directory.?);
        errdefer self.gpa.free(directory);
        const has_parent = job.browsing_directory and !std.mem.eql(u8, directory, "/");
        const candidates = try self.gpa.alloc(Paths.Candidate, completion.candidates.len + @intFromBool(has_parent));
        var count: usize = 0;
        errdefer {
            for (candidates[0..count]) |candidate| self.gpa.free(candidate.path);
            self.gpa.free(candidates);
        }
        if (has_parent) {
            candidates[0] = .{ .path = try std.fmt.allocPrint(self.gpa, "{s}/", .{std.fs.path.dirname(directory) orelse "/"}), .is_directory = true };
            count = 1;
        }
        for (completion.candidates) |source| {
            candidates[count] = .{ .path = try self.gpa.dupe(u8, source.path), .is_directory = source.is_directory };
            count += 1;
        }
        var selected_index: usize = 0;
        selected_index = returningDirectoryIndex(form.directory, directory, candidates);
        var first_visible: usize = 0;
        for (form.positions.items) |position| {
            if (!std.mem.eql(u8, position.directory, directory)) continue;
            for (candidates, 0..) |candidate, index| {
                if (std.mem.eql(u8, candidate.path, position.selected)) {
                    selected_index = index;
                    first_visible = position.first_visible;
                    break;
                }
            }
            break;
        }
        const cwd = try self.gpa.dupeSentinel(u8, directory, 0);
        errdefer self.gpa.free(cwd);
        if (job.browsing_directory) {
            form.field.clearRetainingCapacity();
            try form.field.insertSliceAtCursor(directory);
            if (!std.mem.endsWith(u8, directory, "/")) try form.field.insertSliceAtCursor("/");
        }
        self.gpa.free(form.cwd);
        form.cwd = cwd;
        if (form.completion) |old| (Paths{ .allocator = self.gpa }).freeCompletion(old);
        if (form.directory) |old| self.gpa.free(old);
        form.directory = directory;
        form.has_parent = has_parent;
        form.completion = .{ .candidates = candidates, .truncated = completion.truncated };
        form.completion_index = 0;
        form.first_visible = first_visible;
        if (job.browsing_directory) {
            form.editing_path = false;
            if (candidates.len > 0) try selectInstallPath(form, selected_index);
        }
    }
}

test "path validation opens a user-scoped confirmation and stale results are ignored" {
    vxfw.DrawContext.init(.unicode);
    const allocator = std.testing.allocator;
    const model = try Model.init(allocator);
    defer model.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    (try tmp.dir.createFile(std.testing.io, "Editor.AppImage", .{})).close(std.testing.io);
    (try tmp.dir.createFile(std.testing.io, "notes.txt", .{})).close(std.testing.io);
    try tmp.dir.createDir(std.testing.io, "Documents", .default_dir);
    try tmp.dir.createDir(std.testing.io, ".config", .default_dir);
    const cwd = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    const home = try browserHome(allocator, std.testing.io, cwd);
    defer allocator.free(home);
    try std.testing.expectEqualStrings(cwd, home);
    const form = try allocator.create(Form);
    form.* = .{ .field = vxfw.TextField.init(allocator), .cwd = cwd, .home = try allocator.dupe(u8, cwd) };
    model.appimage_state.install_form = form;
    try form.field.insertSliceAtCursor("Editor.AppImage");
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = allocator, .cmds = .empty };
    defer events.cmds.deinit(allocator);
    form.field.clearRetainingCapacity();
    try form.field.insertSliceAtCursor("./");
    try startPathJob(model, &events, false);
    form.thread.?.join();
    form.thread = null;
    try pollInstallForm(model);
    try std.testing.expectEqual(@as(usize, 3), form.completion.?.candidates.len);
    try std.testing.expect(form.has_parent);
    try std.testing.expect(form.completion.?.candidates[1].is_directory);
    try std.testing.expect(std.mem.endsWith(u8, form.completion.?.candidates[2].path, "Editor.AppImage"));
    try selectInstallPath(form, 1);
    form.first_visible = 1;
    try std.testing.expect(try captureInstall(model, &events, .{ .key_press = .{ .codepoint = vaxis.Key.enter } }));
    form.thread.?.join();
    form.thread = null;
    try pollInstallForm(model);
    try std.testing.expect(std.mem.endsWith(u8, form.cwd, "/Documents"));
    try std.testing.expectEqual(@as(usize, 1), form.completion.?.candidates.len);
    try selectInstallPath(form, 0);
    try std.testing.expect(try captureInstall(model, &events, .{ .key_press = .{ .codepoint = vaxis.Key.enter } }));
    form.thread.?.join();
    form.thread = null;
    try pollInstallForm(model);
    try std.testing.expectEqualStrings(home, form.cwd);
    const original_bindings = commands.bindings;
    defer commands.bindings = original_bindings;
    const config = try (@import("../services/keybindings.zig").Config{}).withBinding(.toggle_hidden, .{ .codepoint = vaxis.Key.f8 });
    commands.apply(config.resolve());
    for ([_]bool{ true, false }) |show_hidden| {
        try std.testing.expect(try captureInstall(model, &events, .{ .key_press = .{ .codepoint = vaxis.Key.f8 } }));
        form.thread.?.join();
        form.thread = null;
        try pollInstallForm(model);
        try std.testing.expectEqual(show_hidden, form.show_hidden);
        try std.testing.expectEqual(@as(usize, if (show_hidden) 4 else 3), form.completion.?.candidates.len);
    }

    try std.testing.expectEqual(@as(usize, 1), form.first_visible);
    try std.testing.expectEqual(@as(usize, 2), form.completion_index);
    try std.testing.expect(std.mem.endsWith(u8, form.completion.?.candidates[form.completion_index - 1].path, "/Documents/"));
    form.field.clearRetainingCapacity();
    try form.field.insertSliceAtCursor("Missing.AppImage");
    const previous_candidates = form.completion.?.candidates.ptr;
    try startPathJob(model, &events, true);
    form.thread.?.join();
    form.thread = null;
    try pollInstallForm(model);
    try std.testing.expectEqual(error.FileNotFound, form.failure.?);
    try std.testing.expect(form.completion.?.candidates.ptr == previous_candidates);
    const failed_input = try form.field.buf.dupe();
    defer allocator.free(failed_input);
    try std.testing.expectEqualStrings("Missing.AppImage", failed_input);
    form.field.clearRetainingCapacity();
    try std.testing.expect(try captureInstall(model, &events, .{ .paste = "Editor.AppImage" }));
    const pasted = try form.field.buf.dupe();
    defer allocator.free(pasted);
    try std.testing.expectEqualStrings("Editor.AppImage", pasted);
    try startPathJob(model, &events, true);
    form.thread.?.join();
    form.thread = null;
    form.generation += 1;
    try pollInstallForm(model);
    try std.testing.expect(model.overlay == null);
    try std.testing.expect(model.appimage_state.install_form != null);
    try startPathJob(model, &events, true);
    form.thread.?.join();
    form.thread = null;
    try pollInstallForm(model);
    try std.testing.expect(model.appimage_state.install_form == null);
    const prompt = model.overlay.?.sudo;
    try std.testing.expect(!prompt.elevated);
    try std.testing.expectEqual(@import("../services/shelly_operation.zig").Backend.appimage, prompt.backend);
    try std.testing.expect(std.mem.endsWith(u8, prompt.name, "/Editor.AppImage"));
    try std.testing.expect(model.operation_state.install_job == null);
}

test "path suggestions navigate in both directions and stop at the ends" {
    vxfw.DrawContext.init(.unicode);
    const allocator = std.testing.allocator;
    const model = try Model.init(allocator);
    defer model.deinit();
    const form = try allocator.create(Form);
    form.* = .{ .field = vxfw.TextField.init(allocator), .cwd = try allocator.dupeSentinel(u8, "/tmp", 0), .home = try allocator.dupe(u8, "/tmp") };
    model.appimage_state.install_form = form;
    const candidates = try allocator.alloc(Paths.Candidate, 2);
    candidates[0] = .{ .path = try allocator.dupe(u8, "/tmp/A.AppImage"), .is_directory = false };
    candidates[1] = .{ .path = try allocator.dupe(u8, "/tmp/B.AppImage"), .is_directory = false };
    form.completion = .{ .candidates = candidates, .truncated = false };
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = allocator, .cmds = .empty };
    defer events.cmds.deinit(allocator);
    for ([_]usize{ 1, 2, 2 }) |expected| {
        try std.testing.expect(try captureInstall(model, &events, .{ .key_press = .{ .codepoint = vaxis.Key.down } }));
        try std.testing.expectEqual(expected, form.completion_index);
    }
    try std.testing.expect(try captureInstall(model, &events, .{ .key_press = .{ .codepoint = vaxis.Key.up } }));
    try std.testing.expectEqual(@as(usize, 1), form.completion_index);
    const path = try form.field.buf.dupe();
    defer allocator.free(path);
    try std.testing.expectEqualStrings("/tmp/A.AppImage", path);
    try selectInstallPath(form, 0);
    try std.testing.expectEqual(@as(usize, 1), form.completion_index);
    try std.testing.expect(try captureInstall(model, &events, .{ .key_press = .{ .codepoint = 'j', .text = "j" } }));
    try std.testing.expectEqual(@as(usize, 2), form.completion_index);
    try std.testing.expect(try captureInstall(model, &events, .{ .key_press = .{ .codepoint = '/', .text = "/" } }));
    try std.testing.expect(form.editing_path);
    form.field.clearRetainingCapacity();
    try std.testing.expect(try captureInstall(model, &events, .{ .key_press = .{ .codepoint = 'j', .text = "j" } }));
    const typed = try form.field.buf.dupe();
    defer allocator.free(typed);
    try std.testing.expectEqualStrings("j", typed);
    try std.testing.expect(try captureInstall(model, &events, .{ .key_press = .{ .codepoint = vaxis.Key.escape } }));
    try std.testing.expect(!form.editing_path);
    try std.testing.expect(form.job != null);
    try std.testing.expect(model.appimage_state.install_form != null);
}

fn browserHome(allocator: Allocator, io: std.Io, configured: ?[]const u8) ![]u8 {
    if (configured) |home| {
        if (std.fs.path.isAbsolute(home)) {
            if (std.Io.Dir.openDirAbsolute(io, home, .{ .iterate = true })) |dir| {
                dir.close(io);
                return allocator.dupe(u8, home);
            } else |_| {}
        }
    }
    var buffer: [65536]u8 = undefined;
    var record: std.c.passwd = undefined;
    var result: ?*std.c.passwd = null;
    if (std.c.getpwuid_r(std.c.getuid(), &record, &buffer, buffer.len, &result) != 0 or result == null) return error.HomeDirectoryUnavailable;
    const home = std.mem.span(record.dir orelse return error.HomeDirectoryUnavailable);
    if (!std.fs.path.isAbsolute(home)) return error.HomeDirectoryUnavailable;
    const directory = try std.Io.Dir.openDirAbsolute(io, home, .{ .iterate = true });
    directory.close(io);
    return allocator.dupe(u8, home);
}

test "directory browsing reaches entries beyond autocomplete scan and result limits" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const entry_count = @import("../services/appimage_paths.zig").max_entries_examined + 1;
    for (0..entry_count) |index| {
        var buffer: [64]u8 = undefined;
        const name = try std.fmt.bufPrint(&buffer, "{d:0>5}.AppImage", .{index});
        (try temporary.dir.createFile(io, name, .{})).close(io);
    }
    const job = try std.heap.page_allocator.create(PathJob);
    job.* = .{ .arena = .init(allocator), .input = directory, .cwd = directory, .home = directory, .validate = false, .show_hidden = false, .generation = 0 };
    defer destroyPathJob(job);
    resolvePathThread(job);
    try std.testing.expect(job.failure == null);
    const completion = job.completion.?;
    try std.testing.expectEqual(entry_count, completion.candidates.len);
    try std.testing.expect(!completion.truncated);
    var last_buffer: [64]u8 = undefined;
    const last_name = try std.fmt.bufPrint(&last_buffer, "/{d:0>5}.AppImage", .{entry_count - 1});
    try std.testing.expect(std.mem.endsWith(u8, completion.candidates[entry_count - 1].path, last_name));
    const prefix = try std.fs.path.join(allocator, &.{ directory, "0" });
    defer allocator.free(prefix);
    const paths: Paths = .{ .allocator = allocator };
    const bounded = try paths.complete(io, prefix, directory, directory);
    defer paths.freeCompletion(bounded);
    try std.testing.expect(bounded.truncated);
    try std.testing.expectEqual(@import("../services/appimage_paths.zig").max_suggestions, bounded.candidates.len);
}

test "rapid browser requests retain only the latest destination despite selection changes" {
    vxfw.DrawContext.init(.unicode);
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const model = try Model.init(allocator);
    defer model.deinit();
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    for ([_][]const u8{ "A", "B", "C" }) |directory| try temporary.dir.createDir(io, directory, .default_dir);
    const cwd = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    const form = try allocator.create(Form);
    form.* = .{ .field = vxfw.TextField.init(allocator), .cwd = cwd, .home = try allocator.dupe(u8, cwd) };
    model.appimage_state.install_form = form;
    var events: vxfw.EventContext = .{ .io = io, .alloc = allocator, .cmds = .empty };
    defer events.cmds.deinit(allocator);
    for ([_][]const u8{ "A/", "B/", "C/" }) |path| {
        form.field.clearRetainingCapacity();
        try form.field.insertSliceAtCursor(path);
        try startPathJob(model, &events, false);
    }
    try std.testing.expectEqualStrings("C/", form.pending_job.?.input);
    const candidates = try allocator.alloc(Paths.Candidate, 1);
    candidates[0] = .{ .path = try std.fs.path.join(allocator, &.{ cwd, "A/" }), .is_directory = true };
    form.completion = .{ .candidates = candidates, .truncated = false };
    const generation = form.generation;
    try selectInstallPath(form, 0);
    try std.testing.expectEqual(generation, form.generation);
    form.thread.?.join();
    form.thread = null;
    try pollInstallForm(model);
    try std.testing.expect(form.directory == null);
    try std.testing.expect(form.pending_job == null);
    try std.testing.expectEqualStrings("C/", form.job.?.input);
    form.thread.?.join();
    form.thread = null;
    try pollInstallForm(model);
    try std.testing.expect(std.mem.endsWith(u8, form.directory.?, "/C"));
    try std.testing.expect(form.job == null);
}

test "AppImage removal confirms the selected name without elevation" {
    const allocator = std.testing.allocator;
    const model = try Model.init(allocator);
    defer model.deinit();
    model.active = .appimage;
    model.appimage_state.checked = true;
    model.appimage_state.parsed = try std.json.parseFromSlice([]AppImage, allocator, "[{\"Name\":\"Editor\",\"Path\":\"/tmp/first.AppImage\"},{\"Name\":\"Second Editor\",\"Path\":\"/tmp/second.AppImage\"}]", .{ .allocate = .alloc_always });
    initializeWidgets(model);
    model.appimage_state.list_view.cursor = 1;
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = allocator, .cmds = .empty };
    defer events.cmds.deinit(allocator);
    try std.testing.expect(model.commandContext().removable);
    try std.testing.expect(try handleKey(model, &events, commands.bindings.remove));
    const prompt = model.overlay.?.sudo;
    try std.testing.expectEqualStrings("Second Editor", prompt.name);
    try std.testing.expect(std.mem.indexOf(u8, prompt.review_text, "/tmp/second.AppImage") != null);
    try std.testing.expectEqual(.remove, prompt.action);
    try std.testing.expectEqual(.appimage, prompt.backend);
    try std.testing.expect(!prompt.elevated);
    try std.testing.expect(model.operation_state.install_job == null);
    try std.testing.expectEqual(commands.Mode.confirmation, model.commandContext().mode);
}

/// Owns its target and input independently of list refreshes.
pub const SourceDraft = struct {
    owner: *Model,
    name: []const u8,
    field: vxfw.TextField,
    update_type: UpdateType,
    prerelease: bool,
    selected: usize = 0,
    error_text: ?[]const u8 = null,
    error_text_owned: bool = false,
    save_job: ?*SourceSaveJob = null,
    save_thread: ?std.Thread = null,

    pub fn hosted(self: *const SourceDraft) bool {
        return switch (self.update_type) {
            .GitHub, .GitLab, .Codeberg, .Forgejo => true,
            else => false,
        };
    }

    fn deinit(self: *SourceDraft, allocator: Allocator) void {
        if (self.save_thread) |thread| thread.join();
        if (self.save_job) |job| job.deinit();
        if (self.error_text_owned) {
            if (self.error_text) |text| allocator.free(text);
        }
        self.field.deinit();
        allocator.free(self.name);
        allocator.destroy(self);
    }
};

fn openSource(self: *Model, ctx: *vxfw.EventContext) !void {
    if (self.overlay != null or self.operation_state.install_job != null or self.appimage_state.install_form != null) return;
    const app = self.appimage_state.selected() orelse return;
    const draft = try self.gpa.create(SourceDraft);
    errdefer self.gpa.destroy(draft);
    const name = try self.gpa.dupe(u8, app.Name);
    errdefer self.gpa.free(name);
    var field = vxfw.TextField.init(self.gpa);
    errdefer field.deinit();
    const source = switch (app.UpdateType) {
        .GitHub, .GitLab, .Codeberg => if (app.RepoOwner != null and app.RepoName != null) try std.fmt.allocPrint(self.gpa, "{s}/{s}", .{ app.RepoOwner.?, app.RepoName.? }) else try self.gpa.dupe(u8, app.UpdateURl),
        .None => try self.gpa.dupe(u8, ""),
        else => try self.gpa.dupe(u8, app.UpdateURl),
    };
    defer self.gpa.free(source);
    try field.insertSliceAtCursor(source);
    draft.* = .{ .owner = self, .name = name, .field = field, .update_type = app.UpdateType, .prerelease = app.AllowPrerelease };
    try ctx.requestFocus(self.widget());
    if (self.appimage_state.source_draft) |old| old.deinit(self.gpa);
    self.appimage_state.source_draft = draft;
    self.appimage_state.source_open = true;
    self.appimage_state.details_active = true;
    self.appimage_state.list_active = false;
    ctx.consumeAndRedraw();
}

fn discardSourceDraft(self: *Model) void {
    const draft = self.appimage_state.source_draft.?;
    self.appimage_state.source_open = false;
    self.appimage_state.source_draft = null;
    draft.deinit(self.gpa);
}

pub fn cancelSourceFromMouse(self: *Model, ctx: *vxfw.EventContext) !void {
    const draft = self.appimage_state.source_draft orelse return;
    if (!self.appimage_state.source_open or self.help_open or draft.save_job != null) return;
    try ctx.requestFocus(self.widget());
    discardSourceDraft(self);
    ctx.consumeAndRedraw();
}

pub fn activateSourceControl(draft: *SourceDraft, ctx: *vxfw.EventContext, control: usize) !void {
    if (control == 4) return commands.Mouse.cancelAppImageSource(draft.owner, ctx);
    if (control == 1 and draft.update_type == .None) return;
    draft.selected = control;
    if (control != 1) {
        _ = try captureSource(draft.owner, ctx, .{ .key_press = commands.bindings.confirm });
    } else {
        try ctx.requestFocus(draft.owner.widget());
        ctx.consumeAndRedraw();
    }
}

pub fn captureSource(self: *Model, ctx: *vxfw.EventContext, event: vxfw.Event) !bool {
    if (!self.appimage_state.source_open or self.help_open) return false;
    const draft = self.appimage_state.source_draft.?;
    switch (event) {
        .key_press => |key| {
            if (commands.matches(key, .help) or commands.matches(key, .quit)) return false;
            if (draft.save_job != null) {
                ctx.consumeAndRedraw();
                return true;
            }
            const activate = commands.matches(key, .confirm) or commands.matches(key, .mark);
            if (commands.matches(key, .cancel_capture) or (activate and draft.selected == 4)) {
                discardSourceDraft(self);
            } else if (key.matches(vaxis.Key.up, .{}) or key.matches(vaxis.Key.down, .{}) or key.matches(vaxis.Key.tab, .{})) {
                const forward = !key.matches(vaxis.Key.up, .{});
                draft.selected = if (forward) (draft.selected + 1) % 5 else (draft.selected + 4) % 5;
                if ((draft.selected == 1 and draft.update_type == .None) or (draft.selected == 2 and !draft.hosted()))
                    draft.selected = if (forward) draft.selected + 1 else draft.selected - 1;
                if (draft.selected == 2 and !draft.hosted()) draft.selected = if (forward) 3 else 0;
            } else if (draft.selected == 0 and (key.matches(vaxis.Key.left, .{}) or key.matches(vaxis.Key.right, .{}) or activate)) {
                const value: usize = @backingInt(draft.update_type);
                draft.update_type = @fromBackingInt(@intCast(if (key.matches(vaxis.Key.left, .{})) (value + 6) % 7 else (value + 1) % 7));
                if (draft.error_text_owned) {
                    if (draft.error_text) |old_text| self.gpa.free(old_text);
                }
                if (draft.error_text_owned) {
                    if (draft.error_text) |old_text| self.gpa.free(old_text);
                }
                draft.error_text = null;
                draft.error_text_owned = false;
                draft.error_text_owned = false;
            } else if (draft.selected == 1) {
                if (commands.matches(key, .confirm)) draft.selected = if (draft.hosted()) 2 else 3 else try draft.field.handleEvent(ctx, event);
                if (draft.error_text_owned) {
                    if (draft.error_text) |old_text| self.gpa.free(old_text);
                }
                if (draft.error_text_owned) {
                    if (draft.error_text) |old_text| self.gpa.free(old_text);
                }
                draft.error_text = null;
                draft.error_text_owned = false;
                draft.error_text_owned = false;
            } else if (activate) switch (draft.selected) {
                2 => draft.prerelease = !draft.prerelease,
                3 => try startSourceSave(self, ctx),
                else => {},
            };
        },
        .paste => |text| if (draft.selected == 1 and draft.save_job == null) {
            try draft.field.insertSliceAtCursor(text);
            if (draft.error_text_owned) {
                if (draft.error_text) |old_text| self.gpa.free(old_text);
            }
            draft.error_text = null;
            draft.error_text_owned = false;
        },
        .mouse => return false,
        else => return false,
    }
    try ctx.requestFocus(self.widget());
    ctx.consumeAndRedraw();
    return true;
}

test "update source form owns its draft, validates input and preserves failed saves" {
    vxfw.DrawContext.init(.unicode);
    const allocator = std.testing.allocator;
    const model = try Model.init(allocator);
    defer model.deinit();
    model.active = .appimage;
    model.appimage_state.checked = true;
    model.appimage_state.parsed = try std.json.parseFromSlice([]AppImage, allocator, "[{\"Name\":\"Editor\",\"RepoOwner\":\"owner\",\"RepoName\":\"repo\",\"UpdateType\":2,\"AllowPrerelease\":true}]", .{ .allocate = .alloc_always });
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = allocator, .cmds = .empty };
    defer events.cmds.deinit(allocator);
    try std.testing.expect(try handleKey(model, &events, commands.bindings.details));
    model.appimage_state.details_scroll.scroll.has_more_vertical = false;
    try std.testing.expect(try handleKey(model, &events, commands.bindings.next));
    try std.testing.expect(model.appimage_state.source_button.focused);
    try std.testing.expect(try handleKey(model, &events, commands.bindings.previous));
    try std.testing.expect(!model.appimage_state.source_button.focused);
    try std.testing.expect(try handleKey(model, &events, commands.bindings.next));
    try std.testing.expect(try handleKey(model, &events, commands.bindings.confirm));
    const draft = model.appimage_state.source_draft.?;
    try std.testing.expect(draft.hosted() and draft.prerelease);
    const text = try draft.field.buf.dupe();
    defer allocator.free(text);
    try std.testing.expectEqualStrings("owner/repo", text);
    draft.selected = 1;
    try std.testing.expect(try captureSource(model, &events, .{ .paste = "-changed" }));
    try std.testing.expectEqualStrings("repo", model.appimage_state.selected().?.RepoName.?);
    for ([_]u16{ 1, 40, 100 }) |width| {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        try appendContent(model, .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = 12 }, .cell_size = .{ .width = 10, .height = 20 } }, &children);
    }
    try std.testing.expect(try captureSource(model, &events, .{ .key_press = commands.bindings.cancel_capture }));
    try std.testing.expect(!model.appimage_state.source_open);
    try std.testing.expect(model.appimage_state.source_draft == null);
    try std.testing.expectEqualStrings("repo", model.appimage_state.selected().?.RepoName.?);
    try openSource(model, &events);
    try commands.Mouse.activateSourceControl(model.appimage_state.source_draft.?, &events, 4);
    try std.testing.expect(!model.appimage_state.source_open);
    try std.testing.expect(model.appimage_state.details_active);

    try openSource(model, &events);
    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const surface = try model.widget().draw(.{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 100, .height = 24 }, .cell_size = .{ .width = 10, .height = 20 } });
        try @import("../views/components/pane_focus.zig").testClick(surface, &events, .results);
        try std.testing.expect(model.appimage_state.source_draft == null);
        try std.testing.expect(model.appimage_state.list_active);
        try std.testing.expect(!model.appimage_state.details_active);
        try std.testing.expect(!events.consume_event);
    }

    try openSource(model, &events);
    const saving = model.appimage_state.source_draft.?;
    saving.field.clearRetainingCapacity();
    try saving.field.insertSliceAtCursor("not-a-repository");
    try startSourceSave(model, &events);
    try std.testing.expect(saving.error_text != null and saving.save_job == null);
    try std.testing.expect(sourceValidationError("owner/repo", .GitHub) == null);
    try std.testing.expect(sourceValidationError("https://example.org/app.AppImage", .StaticUrl) == null);
    try std.testing.expect(sourceValidationError("zsync|https://example.org/app.zsync", .Zsync) == null);
    try std.testing.expect(sourceValidationError("https://example.org/owner/repo/releases", .Forgejo) == null);
    try std.testing.expect(sourceValidationError("ftp://example.org/app", .StaticUrl) != null);
    try std.testing.expect(sourceValidationError("", .None) == null);
    model.updates_state.updates_checked = true;
    for ([_]bool{ true, false }) |failed| {
        const job = try std.heap.page_allocator.create(SourceSaveJob);
        job.* = .{ .name = saving.name, .source = try std.heap.page_allocator.dupe(u8, "owner/repo"), .update_type = .GitHub, .prerelease = false, .failure = if (failed) error.CommandFailed else null, .done = .init(true) };
        saving.save_job = job;
        try pollSourceSave(model);
        if (failed) {
            try std.testing.expect(model.appimage_state.source_open);
            try std.testing.expect(saving.error_text != null);
            try std.testing.expect(!model.appimage_state.refresh_after_operation);
        }
    }
    try std.testing.expect(!model.appimage_state.source_open);
    try std.testing.expect(model.appimage_state.source_draft == null);
    try std.testing.expect(model.appimage_state.refresh_after_operation);
    try std.testing.expect(!model.updates_state.updates_checked);
}

pub fn onConfigureClick(ptr: ?*anyopaque, ctx: *vxfw.EventContext) !void {
    const self: *Model = @ptrCast(@alignCast(ptr orelse return));
    try openSource(self, ctx);
}

const SourceSaveJob = struct {
    name: []const u8,
    source: []const u8,
    update_type: UpdateType,
    prerelease: bool,
    failure: ?anyerror = null,
    failure_detail: ?[]u8 = null,
    done: std.atomic.Value(bool) = .init(false),

    fn deinit(self: *SourceSaveJob) void {
        if (self.failure_detail) |detail| std.heap.page_allocator.free(detail);
        std.heap.page_allocator.free(self.source);
        std.heap.page_allocator.destroy(self);
    }
};

fn sourceValidationError(source: []const u8, update_type: UpdateType) ?[]const u8 {
    if (update_type == .None) return null;
    const trimmed = std.mem.trim(u8, source, &std.ascii.whitespace);
    for (trimmed) |byte| if (byte <= 0x20 or byte == 0x7f) return translations._("The source cannot contain spaces or control characters.");
    switch (update_type) {
        .None => unreachable,
        .GitHub, .GitLab, .Codeberg => {
            if (trimmed.len == 0 or trimmed[0] == '/' or trimmed[trimmed.len - 1] == '/' or std.mem.count(u8, trimmed, "/") != 1)
                return translations._("Enter the repository as owner/repo.");
        },
        .StaticUrl, .Forgejo, .Zsync => {
            const url = if (update_type == .Zsync and std.ascii.startsWithIgnoreCase(trimmed, "zsync|")) trimmed[6..] else trimmed;
            const uri = std.Uri.parse(url) catch return translations._("Enter an HTTP or HTTPS source URL.");
            if ((!std.ascii.eqlIgnoreCase(uri.scheme, "https") and !std.ascii.eqlIgnoreCase(uri.scheme, "http")) or uri.host == null or uri.host.?.isEmpty())
                return translations._("Enter an HTTP or HTTPS source URL.");
            if (update_type == .Forgejo) {
                var path = switch (uri.path) {
                    .raw => |value| value,
                    .percent_encoded => |value| value,
                };
                path = std.mem.trimEnd(u8, path, "/");
                if (std.mem.endsWith(u8, path, "/releases")) path = path[0 .. path.len - 9];
                if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null or path.len == 0 or path[0] != '/' or std.mem.count(u8, path, "/") != 2 or std.mem.indexOf(u8, path, "//") != null)
                    return translations._("Enter a Forgejo repository URL: https://host/owner/repo.");
            }
        },
    }
    return null;
}

fn startSourceSave(self: *Model, ctx: *vxfw.EventContext) !void {
    const draft = self.appimage_state.source_draft.?;
    if (draft.save_job != null) return;
    const input = try draft.field.buf.dupe();
    defer self.gpa.free(input);
    if (draft.error_text_owned) {
        if (draft.error_text) |old_text| self.gpa.free(old_text);
    }
    draft.error_text = sourceValidationError(input, draft.update_type);
    draft.error_text_owned = false;
    if (draft.error_text != null) return;
    const job = try std.heap.page_allocator.create(SourceSaveJob);
    errdefer std.heap.page_allocator.destroy(job);
    const source = try std.heap.page_allocator.dupe(u8, if (draft.update_type == .None) "" else std.mem.trim(u8, input, &std.ascii.whitespace));
    errdefer std.heap.page_allocator.free(source);
    job.* = .{ .name = draft.name, .source = source, .update_type = draft.update_type, .prerelease = draft.hosted() and draft.prerelease };
    try ctx.tick(100, self.widget());
    draft.save_thread = try std.Thread.spawn(.{}, saveSourceWorker, .{job});
    draft.save_job = job;
}

fn saveSourceWorker(job: *SourceSaveJob) void {
    defer job.done.store(true, .release);
    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const cli: ShellyCli = .{ .allocator = std.heap.page_allocator, .io = threaded.io() };
    cli.configure_appimage_updates(job.name, job.source, job.update_type, job.prerelease) catch |err| {
        job.failure = err;
        job.failure_detail = shelly_cli.takeErrorDetail();
    };
}

fn pollSourceSave(self: *Model) !void {
    const draft = self.appimage_state.source_draft orelse return;
    const job = draft.save_job orelse return;
    if (!job.done.load(.acquire)) return;
    if (draft.save_thread) |thread| thread.join();
    draft.save_thread = null;
    draft.save_job = null;
    defer job.deinit();
    if (job.failure) |err| {
        if (draft.error_text_owned) {
            if (draft.error_text) |old_text| self.gpa.free(old_text);
        }
        const problem = if (err == error.MissingCompletion)
            translations._("Shelly did not confirm the update source save.")
        else
            translations._("The update source could not be saved.");
        const detail = job.failure_detail;
        defer if (detail) |text| std.heap.page_allocator.free(text);
        draft.error_text = if (detail) |text|
            error_copy.render(self.gpa, .{ .component = translations._("AppImage"), .problem = problem, .cause = text }, false) catch null
        else
            error_copy.render(self.gpa, error_copy.describe(translations._("AppImage"), problem, err), false) catch null;
        draft.error_text_owned = draft.error_text != null;
        return;
    }
    self.appimage_state.source_draft = null;
    self.appimage_state.source_open = false;
    draft.deinit(self.gpa);
    @import("updates_model.zig").invalidate(self);
    self.appimage_state.refresh_after_operation = true;
}

test "prefix completion excludes parent navigation" {
    const allocator = std.testing.allocator;
    const model = try Model.init(allocator);
    defer model.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    (try tmp.dir.createFile(std.testing.io, "Editor.AppImage", .{})).close(std.testing.io);
    const cwd = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    const form = try allocator.create(Form);
    form.* = .{ .field = vxfw.TextField.init(allocator), .cwd = cwd, .home = try allocator.dupe(u8, cwd), .editing_path = true };
    model.appimage_state.install_form = form;
    try form.field.insertSliceAtCursor("Ed");
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = allocator, .cmds = .empty };
    defer events.cmds.deinit(allocator);
    try startPathJob(model, &events, false);
    form.thread.?.join();
    form.thread = null;
    try pollInstallForm(model);
    try std.testing.expect(!form.has_parent);
    try std.testing.expectEqual(@as(usize, 1), form.completion.?.candidates.len);
    try choosePath(form);
    const text = try form.field.buf.dupe();
    defer allocator.free(text);
    try std.testing.expect(std.mem.endsWith(u8, text, "/Editor.AppImage"));
}
