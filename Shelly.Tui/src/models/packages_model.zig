//! Native package browsing, selection, loading, and page widgets.
const operation_model = @import("operation_model.zig");
const std = @import("std");
const commands = @import("../commands.zig");
const packages_view = @import("../views/packages_view.zig");
const flatpak_view = @import("../views/flatpak_view.zig");
const link_regions = @import("../views/components/link_regions.zig");
const styles = @import("../views/components/styles.zig");
const shelly_operation = @import("../services/shelly_operation.zig");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const shelly_cli = @import("../services/shelly_cli.zig");
const ShellyCli = shelly_cli.ShellyCli;
const Package = @import("packages.zig").Package;
const Selection = @import("packages.zig").Selection;

const Allocator = std.mem.Allocator;
const translations = @import("../services/translations.zig");

const coordinator = @import("../model.zig");
const Model = coordinator.Model;

pub const SortColumn = enum { name, repository };

const Sort = struct {
    column: SortColumn,
    descending: bool = false,

    fn lessThan(sort: Sort, lhs: *const Package, rhs: *const Package) bool {
        if (sort.column == .repository) {
            const repository = std.ascii.orderIgnoreCase(lhs.Repository, rhs.Repository);
            if (repository != .eq) return if (sort.descending) repository == .gt else repository == .lt;
        }
        const name = std.ascii.orderIgnoreCase(lhs.Name, rhs.Name);
        if (name != .eq) return if (sort.column == .name and sort.descending) name == .gt else name == .lt;
        const exact_name = std.mem.order(u8, lhs.Name, rhs.Name);
        if (exact_name != .eq) return exact_name == .lt;
        return std.mem.lessThan(u8, lhs.Repository, rhs.Repository);
    }
};

pub fn sortBy(self: *Model, column: SortColumn) void {
    const state = &self.packages_state;
    const selected = selectedPackage(self);
    const descending = if (state.sort) |previous| previous.column == column and !previous.descending else false;
    const sort: Sort = .{ .column = column, .descending = descending };
    state.sort = sort;
    std.mem.sortUnstable(*const Package, state.filtered.items, sort, Sort.lessThan);
    if (selected) |pkg| {
        for (state.filtered.items, 0..) |item, index| {
            if (item != pkg) continue;
            state.list_view.jumpToItem(@intCast(index));
            break;
        }
    }
}

/// Page-owned state. Worker results are published to the UI loop before use.
pub const State = struct {
    /// All known packages, borrowed from `parsed`.
    packages: []Package = &.{},
    selected_packages: std.ArrayList(Selection),
    /// Owns the package data returned by the CLI.
    parsed: ?std.json.Parsed([]Package) = null,

    load: *LoadState,
    load_thread: ?std.Thread = null,
    loading: bool = true,
    load_failed: bool = false,
    load_failure: ?anyerror = null,
    load_failure_detail: []const u8 = "",

    /// Packages matching `query`, in display order.
    filtered: std.ArrayList(*const Package),
    sort: ?Sort = null,
    /// Owned by `gpa` unless empty.
    query: []const u8 = "",
    installed_only: bool = false,
    category: []const u8 = "",
    categories: std.ArrayList(flatpak_view.CategoryOption) = .empty,
    category_open: bool = false,
    category_button: vxfw.Button,
    category_list: vxfw.ListView,

    selected_list_view: vxfw.ListView,
    package_details_scroll: vxfw.ScrollView,
    package_details_cursor: ?u32 = null,
    package_list_active: bool = false,
    list_view: vxfw.ListView,
    text_field: vxfw.TextField,
    link_regions: link_regions.LinkRegions,
    details_ctx: link_regions.DetailsContext = undefined,
};

/// Shared state between the UI and the background package loader. The
/// loader writes exactly once; `done` is published with release semantics
/// after the result fields are written, so the UI can read them with an
/// acquire load and no lock.
pub const LoadState = struct {
    result: ?std.json.Parsed([]Package) = null,
    failed: bool = false,
    failure: ?anyerror = null,
    failure_detail: ?[]u8 = null,
    done: std.atomic.Value(bool) = .init(false),
};

pub fn init(gpa: Allocator, model: *Model) !State {
    const load = try gpa.create(LoadState);
    load.* = .{};
    return .{
        .package_details_scroll = .{ .item_count = 1, .children = .{ .builder = .{
            .userdata = model,
            .buildFn = buildPackageDetails,
        } } },
        .load = load,
        .link_regions = link_regions.LinkRegions.init(gpa),
        .filtered = .empty,
        .selected_packages = .empty,
        .list_view = .{
            .item_count = 0,
            .children = .{ .builder = .{
                .userdata = model,
                .buildFn = buildRow,
            } },
        },
        .text_field = .{
            .buf = .init(gpa),
            .userdata = model,
            .onChange = onQueryChange,
        },
        .category_button = .{ .label = translations._("All categories ▾"), .userdata = model, .onClick = onCategoryClick, .style = styles.action_button },
        .category_list = .{ .item_count = 0, .children = .{ .builder = .{ .userdata = model, .buildFn = buildCategory } } },
        .selected_list_view = .{
            .item_count = 0,
            .children = .{ .builder = .{
                .userdata = model,
                .buildFn = buildSelectedRow,
            } },
        },
    };
}

pub fn deinit(self: *Model) void {
    const gpa = self.gpa;

    if (self.packages_state.load_thread) |thread| {
        thread.join();
        self.packages_state.load_thread = null;
    }
    if (self.packages_state.load.result) |*result| result.deinit();
    if (self.packages_state.load.failure_detail) |detail| std.heap.page_allocator.free(detail);
    if (self.packages_state.load_failure_detail.len > 0) gpa.free(self.packages_state.load_failure_detail);
    gpa.destroy(self.packages_state.load);
    self.packages_state.text_field.deinit();
    self.packages_state.link_regions.deinit();
    self.packages_state.filtered.deinit(gpa);
    self.packages_state.selected_packages.deinit(gpa);
    self.packages_state.categories.deinit(gpa);
    if (self.packages_state.category.len > 0) gpa.free(self.packages_state.category);
    if (self.packages_state.query.len > 0) gpa.free(self.packages_state.query);
    if (self.packages_state.parsed) |*parsed| parsed.deinit();
}

pub fn reloadPackages(self: *Model, ctx: *vxfw.EventContext) !void {
    if (self.packages_state.load_thread) |thread| thread.join();
    self.packages_state.load_thread = null;
    if (self.packages_state.load.failure_detail) |detail| std.heap.page_allocator.free(detail);
    self.packages_state.load.* = .{};
    try startLoad(self, ctx);
    self.packages_state.loading = true;
    self.packages_state.load_failed = false;
    self.packages_state.load_failure = null;
    if (self.packages_state.load_failure_detail.len > 0) self.gpa.free(self.packages_state.load_failure_detail);
    self.packages_state.load_failure_detail = "";
}

pub fn startLoad(self: *Model, ctx: *vxfw.EventContext) !void {
    self.packages_state.load_thread = try std.Thread.spawn(.{}, loadPackages, .{self.packages_state.load});
    try ctx.tick(100, self.widget());
}

pub fn loadPackages(load: *LoadState) void {
    defer load.done.store(true, .release);
    // Workers run their own threaded IO and use the page allocator so
    // they never share state with the UI thread.
    const alloc = std.heap.page_allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();

    const cli: ShellyCli = .{ .allocator = alloc, .io = threaded.io() };
    const parsed = cli.get_packages(false) catch |err| {
        load.failed = true;
        load.failure = err;
        load.failure_detail = shelly_cli.takeErrorDetail();
        return;
    };
    const installed = cli.get_installed_packages() catch |err| {
        parsed.deinit();
        load.failed = true;
        load.failure = err;
        load.failure_detail = shelly_cli.takeErrorDetail();
        return;
    };
    defer installed.deinit();
    const packages = @import("packages.zig");
    packages.markInstalled(alloc, parsed.value, installed.value) catch |err| {
        parsed.deinit();
        load.failed = true;
        load.failure = err;
        load.failure_detail = shelly_cli.takeErrorDetail();
        return;
    };
    // `installed` is freed on return.
    packages.ownInstalledOrigins(parsed.arena.allocator(), parsed.value) catch |err| {
        parsed.deinit();
        load.failed = true;
        load.failure = err;
        load.failure_detail = shelly_cli.takeErrorDetail();
        return;
    };
    load.result = parsed;
}

pub fn pollLoad(self: *Model) !bool {
    if (!self.packages_state.loading) return false;
    if (!self.packages_state.load.done.load(.acquire)) return true;

    const failed = self.packages_state.load.failed;
    const parsed = self.packages_state.load.result;
    self.packages_state.load.result = null;
    self.packages_state.loading = false;
    self.packages_state.load_failed = failed;
    self.packages_state.category_open = false;
    self.packages_state.load_failure = self.packages_state.load.failure;
    if (self.packages_state.load.failure_detail) |detail| {
        if (self.packages_state.load_failure_detail.len > 0) self.gpa.free(self.packages_state.load_failure_detail);
        self.packages_state.load_failure_detail = self.gpa.dupe(u8, detail) catch "";
    }
    if (parsed) |p| {
        var old = self.packages_state.parsed;
        defer if (old) |*owner| owner.deinit();
        const selected = if (self.packages_state.list_view.cursor < self.packages_state.filtered.items.len)
            self.packages_state.filtered.items[self.packages_state.list_view.cursor]
        else
            null;
        if (self.overlay) |overlay| {
            if (overlay == .package) self.overlay = null;
        }
        var previous_selection = self.packages_state.selected_packages;
        defer previous_selection.deinit(self.gpa);
        self.packages_state.selected_packages = .empty;
        self.packages_state.parsed = p;
        self.packages_state.packages = p.value;
        for (previous_selection.items) |selection| {
            for (self.packages_state.packages) |pkg| {
                if (selection.matches(pkg)) {
                    try self.packages_state.selected_packages.append(self.gpa, .{ .name = pkg.Name, .repository = pkg.Repository });
                    break;
                }
            }
        }
        self.packages_state.selected_list_view.item_count = @intCast(self.packages_state.selected_packages.items.len);
        try rebuildCategories(self);
        try rebuildFilter(self);
        if (selected) |previous| {
            for (self.packages_state.filtered.items, 0..) |pkg, index| {
                if (std.mem.eql(u8, pkg.Name, previous.Name) and
                    std.mem.eql(u8, pkg.Repository, previous.Repository))
                {
                    self.packages_state.list_view.jumpToItem(@intCast(index));
                    break;
                }
            }
        }
    } else {
        try rebuildFilter(self);
    }
    return false;
}

pub fn packageMarked(self: *const Model, name: []const u8) bool {
    for (self.packages_state.selected_packages.items) |selected| {
        if (std.mem.eql(u8, name, selected.name)) return true;
    }
    return false;
}

pub fn packageCopyMarked(self: *const Model, pkg: Package) bool {
    for (self.packages_state.selected_packages.items) |selected| {
        if (selected.matches(pkg)) return true;
    }
    return false;
}

pub fn openNativePrompt(self: *Model, action: shelly_operation.Action) !void {
    if (self.operation_state.install_job != null or self.packages_state.loading or self.packages_state.load_failed) return;
    return operation_model.openPackageBatchPrompt(self, action, .standard, self.packages_state.packages, false);
}

pub fn toggleSelectedList(self: *Model) !void {
    try togglePackageMark(self, self.packages_state.filtered.items[self.packages_state.list_view.cursor]);
}

fn togglePackageMark(self: *Model, pkg: *const Package) !void {
    try self.setNotice("");
    for (self.packages_state.selected_packages.items, 0..) |item, index| {
        if (item.matches(pkg.*)) {
            _ = self.packages_state.selected_packages.orderedRemove(index);
            return;
        }
    }
    // selecting a copy replaces another selected copy of the same name.
    var index: usize = 0;
    while (index < self.packages_state.selected_packages.items.len) {
        if (std.mem.eql(u8, self.packages_state.selected_packages.items[index].name, pkg.Name)) {
            _ = self.packages_state.selected_packages.orderedRemove(index);
        } else index += 1;
    }
    try self.packages_state.selected_packages.append(self.gpa, .{ .name = pkg.Name, .repository = pkg.Repository });
}

pub fn onQueryChange(maybe_ptr: ?*anyopaque, _: *vxfw.EventContext, str: []const u8) anyerror!void {
    const ptr = maybe_ptr orelse return;
    const self: *Model = @ptrCast(@alignCast(ptr));
    try setQuery(self, str);
}

pub fn setQuery(self: *Model, str: []const u8) Allocator.Error!void {
    const duped = if (str.len > 0) try self.gpa.dupe(u8, str) else "";
    if (self.packages_state.query.len > 0) self.gpa.free(self.packages_state.query);
    self.packages_state.query = duped;
    try rebuildFilter(self);
}

fn onCategoryClick(ptr: ?*anyopaque, ctx: *vxfw.EventContext) anyerror!void {
    const self: *Model = @ptrCast(@alignCast(ptr.?));
    try toggleCategories(self, ctx);
    return ctx.consumeAndRedraw();
}

fn toggleCategories(self: *Model, ctx: *vxfw.EventContext) !void {
    if (self.help_open or self.operation_state.install_job != null or operation_model.operationPrompt(self) != null or self.operation_state.review_prompt != null or (self.overlay != null and self.overlay.? != .package)) return;
    self.packages_state.category_open = !self.packages_state.category_open;
    if (self.packages_state.category_open) {
        try rebuildCategories(self);
        try ctx.requestFocus(self.widget());
    } else try self.focusActiveTab(ctx);
}

fn onCategorySelected(ptr: *anyopaque, ctx: *vxfw.EventContext, name: []const u8) anyerror!void {
    const self: *Model = @ptrCast(@alignCast(ptr));
    try chooseCategory(self, name);
    try self.focusActiveTab(ctx);
}

fn chooseCategory(self: *Model, name: []const u8) !void {
    const owned = if (name.len > 0) try self.gpa.dupe(u8, name) else "";
    if (self.packages_state.category.len > 0) self.gpa.free(self.packages_state.category);
    self.packages_state.category = owned;
    self.packages_state.category_open = false;
    if (self.overlay) |overlay| {
        if (overlay == .package) operation_model.closeOverlay(self);
    }
    self.packages_state.filtered.clearRetainingCapacity();
    self.packages_state.list_view.jumpToItem(0);
    try rebuildFilter(self);
}

fn rebuildCategories(self: *Model) !void {
    self.packages_state.categories.clearRetainingCapacity();
    try self.packages_state.categories.append(self.gpa, .{ .name = "", .userdata = self, .onSelect = onCategorySelected });
    var names: std.StringHashMapUnmanaged(void) = .empty;
    defer names.deinit(self.gpa);
    for (self.packages_state.packages) |pkg| {
        for (pkg.Groups) |name| {
            if (name.len == 0) continue;
            const entry = try names.getOrPut(self.gpa, name);
            if (entry.found_existing) continue;
            try self.packages_state.categories.append(self.gpa, .{ .name = name, .userdata = self, .onSelect = onCategorySelected });
        }
    }
    std.mem.sort(flatpak_view.CategoryOption, self.packages_state.categories.items[1..], {}, struct {
        fn less(_: void, a: flatpak_view.CategoryOption, b: flatpak_view.CategoryOption) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);
    if (self.packages_state.category.len > 0 and !names.contains(self.packages_state.category)) {
        self.gpa.free(self.packages_state.category);
        self.packages_state.category = "";
    }
    self.packages_state.category_list.item_count = @intCast(self.packages_state.categories.items.len);
    self.packages_state.category_list.jumpToItem(0);
    for (self.packages_state.categories.items, 0..) |option, i| if (std.mem.eql(u8, option.name, self.packages_state.category)) {
        self.packages_state.category_list.jumpToItem(@intCast(i));
        break;
    };
}

fn buildCategory(ptr: *const anyopaque, index: usize, _: usize) ?vxfw.Widget {
    const self: *const Model = @ptrCast(@alignCast(ptr));
    if (index >= self.packages_state.categories.items.len) return null;
    return self.packages_state.categories.items[index].widget();
}

fn matchesCategory(self: *const Model, pkg: *const Package) bool {
    if (self.packages_state.category.len == 0) return true;
    for (pkg.Groups) |name| if (std.mem.eql(u8, name, self.packages_state.category)) return true;
    return false;
}

pub fn rebuildFilter(self: *Model) Allocator.Error!void {
    self.packages_state.package_details_scroll.scroll = .{};
    self.packages_state.filtered.clearRetainingCapacity();
    for (self.packages_state.packages) |*pkg| {
        if (self.packages_state.installed_only and !pkg.Installed) continue;
        if (!matchesCategory(self, pkg)) continue;
        if (self.packages_state.query.len == 0 or
            Model.containsFold(pkg.Name, self.packages_state.query) or
            Model.containsFold(pkg.Description, self.packages_state.query))
        {
            try self.packages_state.filtered.append(self.gpa, pkg);
        }
    }
    if (self.packages_state.sort) |sort| std.mem.sortUnstable(*const Package, self.packages_state.filtered.items, sort, Sort.lessThan);
    self.packages_state.list_view.item_count = @intCast(self.packages_state.filtered.items.len);
    self.packages_state.list_view.jumpToItem(0);
}

pub fn packagesView(self: *Model) packages_view.View {
    if (self.packages_state.package_details_cursor == null or self.packages_state.package_details_cursor.? != self.packages_state.list_view.cursor) {
        self.packages_state.package_details_scroll.scroll = .{};
        self.packages_state.package_details_cursor = self.packages_state.list_view.cursor;
    }
    var selected_installed: usize = 0;
    for (self.packages_state.selected_packages.items) |selection| {
        for (self.packages_state.packages) |pkg| {
            if (selection.matches(pkg)) {
                if (pkg.Installed) selected_installed += 1;
                break;
            }
        }
    }
    return .{
        .list_percent = self.list_percent.packages,
        .model = self,
        .text_field = &self.packages_state.text_field,
        .category_button = &self.packages_state.category_button,
        .category_list = &self.packages_state.category_list,
        .category_open = self.packages_state.category_open,
        .category = self.packages_state.category,
        .details_scroll = &self.packages_state.package_details_scroll,
        .help = if (self.help_open) &self.help_panel else null,
        .selected = selectedPackage(self),
        .details_active = !self.help_open and (if (self.overlay) |overlay| overlay == .package else false),
        .list_active = self.packages_state.package_list_active and !self.help_open,
        .selected_count = self.packages_state.selected_packages.items.len,
        .selected_installed = selected_installed,
        .loading = self.packages_state.loading,
        .load_failed = self.packages_state.load_failed,
        .load_failure = self.packages_state.load_failure,
        .load_failure_detail = self.packages_state.load_failure_detail,
        .query = self.packages_state.query,
        .filtered_count = self.packages_state.filtered.items.len,
        .package_count = self.packages_state.packages.len,
        .installed_only = self.packages_state.installed_only,
    };
}

pub fn selectedPackage(self: *const Model) ?*const Package {
    if (self.packages_state.list_view.cursor >= self.packages_state.filtered.items.len) return null;
    return self.packages_state.filtered.items[self.packages_state.list_view.cursor];
}

pub fn buildPackageDetails(ptr: *const anyopaque, idx: usize, _: usize) ?vxfw.Widget {
    if (idx != 0) return null;
    const self: *Model = @ptrCast(@alignCast(@constCast(ptr)));
    const pkg = selectedPackage(self) orelse return null;
    self.packages_state.details_ctx = .{ .data = @constCast(pkg), .regions = &self.packages_state.link_regions, .display = self.settings_state.file_size_display };
    return .{
        .userdata = &self.packages_state.details_ctx,
        .drawFn = packages_view.drawDetailsLinked,
        .eventHandler = link_regions.contextEvent,
    };
}

pub fn focusPane(self: *Model, ctx: *vxfw.EventContext, target: commands.Mouse.FocusTarget) !void {
    const state = &self.packages_state;
    if (target == .details) {
        self.overlay = .{ .package = selectedPackage(self) orelse return };
        try ctx.requestFocus(self.widget());
    } else {
        operation_model.closeOverlay(self);
        state.package_list_active = target == .results;
        try ctx.requestFocus(state.text_field.widget());
    }
    ctx.redraw = true;
}

pub fn markRow(self: *Model, ctx: *vxfw.EventContext, package: *const Package) !void {
    if (self.active != .packages or self.help_open or self.overlay != null) return;
    if (std.mem.indexOfScalar(*const Package, self.packages_state.filtered.items, package) == null) return;
    try togglePackageMark(self, package);
    ctx.consumeAndRedraw();
}

pub fn selectPackageRow(self: *Model, ctx: *vxfw.EventContext, package: *const Package) !void {
    if (self.active != .packages or self.help_open or self.overlay != null) return;
    const state = &self.packages_state;
    const index = std.mem.indexOfScalar(*const Package, state.filtered.items, package) orelse return;
    state.list_view.cursor = @intCast(index);
    state.package_list_active = true;
    try ctx.requestFocus(state.text_field.widget());
    ctx.consumeAndRedraw();
}

pub fn buildRow(ptr: *const anyopaque, idx: usize, _: usize) ?vxfw.Widget {
    const self: *const Model = @ptrCast(@alignCast(ptr));
    if (idx >= self.packages_state.filtered.items.len) return null;
    const pkg = self.packages_state.filtered.items[idx];
    return .{
        .userdata = @constCast(pkg),
        .drawFn = if (packageCopyMarked(self, pkg.*)) packages_view.drawMarkedPackageRow else packages_view.drawPackageRow,
    };
}

pub fn buildSelectedRow(ptr: *const anyopaque, idx: usize, _: usize) ?vxfw.Widget {
    const self: *const Model = @ptrCast(@alignCast(ptr));
    if (idx >= self.packages_state.selected_packages.items.len) return null;
    return .{ .userdata = @ptrCast(&self.packages_state.selected_packages.items[idx]), .drawFn = packages_view.drawSelectedRow };
}

/// Returns whether page input was consumed. Globals remain with the coordinator.
pub fn handleKey(self: *Model, ctx: *vxfw.EventContext, key: vaxis.Key, global_command: bool) anyerror!bool {
    if (key.matches(vaxis.Key.escape, .{})) {
        self.packages_state.package_list_active = true;
        ctx.consumeAndRedraw();
        return true;
    }
    if (!global_command) {
        const sort_column: ?SortColumn = if (commands.matches(key, .sort_package_name)) .name else if (commands.matches(key, .sort_package_repository)) .repository else null;
        if (sort_column) |column| {
            sortBy(self, column);
            ctx.consumeAndRedraw();
            return true;
        }
    }
    if (commands.refreshesList(key) or commands.matches(key, .sync_packages)) {
        if (self.operation_state.install_job == null) {
            if (commands.refreshesList(key)) {
                if (!self.packages_state.loading) try reloadPackages(self, ctx);
            } else {
                const prompt = try self.gpa.create(operation_model.SudoPrompt);
                errdefer self.gpa.destroy(prompt);
                prompt.* = .{
                    .name = try self.gpa.dupe(u8, translations._("package databases")),
                    .backend = .standard,
                    .action = .sync,
                };
                self.overlay = .{ .sudo = prompt };
            }
        }
        ctx.consumeAndRedraw();
        return true;
    }
    if (!global_command) {
        if (self.packages_state.package_list_active) {
            if (commands.matches(key, .clear_selection)) {
                self.packages_state.selected_packages.clearRetainingCapacity();
                self.packages_state.selected_list_view.item_count = 0;
                try self.setNotice("");
                ctx.consumeAndRedraw();
                return true;
            }
            if (commands.packageAction(key)) |action| {
                try openNativePrompt(self, if (action == .install) .install else .remove);
                ctx.consumeAndRedraw();
                return true;
            }
        }
        if (commands.packageNavigation(key, !self.packages_state.package_list_active)) |action| {
            switch (action) {
                .previous, .next => {
                    if (self.packages_state.filtered.items.len == 0) {
                        ctx.consumeAndRedraw();
                        return true;
                    }
                    if (action == .previous and self.packages_state.package_list_active and self.packages_state.list_view.cursor == 0) {
                        self.packages_state.package_list_active = false;
                    } else {
                        self.packages_state.package_list_active = true;
                        try self.packages_state.list_view.handleEvent(ctx, .{ .key_press = .{ .codepoint = if (action == .previous) vaxis.Key.up else vaxis.Key.down } });
                    }
                },
                .details => if (selectedPackage(self)) |pkg| {
                    self.overlay = .{ .package = pkg };
                },
                .search => self.packages_state.package_list_active = false,
                .select => {
                    self.packages_state.package_list_active = true;
                    if (selectedPackage(self) != null) try toggleSelectedList(self);
                },
            }
            ctx.consumeAndRedraw();
            return true;
        }
    }
    if (commands.togglesInstalled(key)) {
        self.packages_state.installed_only = !self.packages_state.installed_only;
        try rebuildFilter(self);
        ctx.consumeAndRedraw();
        return true;
    }
    if (self.packages_state.package_list_active and commands.matches(key, .mark)) {
        if (self.packages_state.list_view.cursor < self.packages_state.filtered.items.len) try toggleSelectedList(self);
        ctx.consumeAndRedraw();
        return true;
    }
    if (self.packages_state.package_list_active and !global_command) {
        ctx.consumeEvent();
        return true;
    }
    return false;
}

/// Returns whether page input was consumed; globals remain with the coordinator.
pub fn handleDetailsKey(self: *Model, ctx: *vxfw.EventContext, key: vaxis.Key, global_command: bool) anyerror!bool {
    if (commands.leavesPackageDetails(key)) {
        operation_model.closeOverlay(self);
        self.packages_state.package_list_active = true;
        ctx.consumeAndRedraw();
        return true;
    }
    if (commands.detail(key)) |action| {
        switch (action) {
            .close => operation_model.closeOverlay(self),
            .install => try operation_model.operationFromOverlay(self, .install),
            .remove => try operation_model.operationFromOverlay(self, .remove),
            .preview => {},
        }
        ctx.consumeAndRedraw();
        return true;
    }
    if (global_command) return false;
    try self.packages_state.package_details_scroll.handleEvent(ctx, .{ .key_press = commands.scrollKey(key) orelse key });
    ctx.consumeAndRedraw();
    return true;
}

pub fn handleCategoryShortcut(self: *Model, ctx: *vxfw.EventContext, key: vaxis.Key) anyerror!bool {
    if (self.help_open or self.operation_state.install_job != null or operation_model.operationPrompt(self) != null or self.operation_state.review_prompt != null or (self.overlay != null and self.overlay.? != .package) or !commands.matches(key, .categories)) return false;
    try toggleCategories(self, ctx);
    ctx.consumeAndRedraw();
    return true;
}

pub fn handleCategoryKey(self: *Model, ctx: *vxfw.EventContext, key: vaxis.Key) anyerror!void {
    if (commands.matches(key, .close) or commands.matches(key, .back)) {
        self.packages_state.category_open = false;
    } else if (commands.matches(key, .confirm)) {
        const index = self.packages_state.category_list.cursor;
        if (index < self.packages_state.categories.items.len) try chooseCategory(self, self.packages_state.categories.items[index].name);
    } else try self.packages_state.category_list.handleEvent(ctx, .{ .key_press = commands.scrollKey(key) orelse key });
    return ctx.consumeAndRedraw();
}

pub fn handleUnhandledKey(self: *Model, ctx: *vxfw.EventContext, key: vaxis.Key) anyerror!void {
    if (self.packages_state.filtered.items.len == 0) return ctx.consumeEvent();
    if (commands.matches(key, .select) and self.packages_state.list_view.cursor < self.packages_state.filtered.items.len) {
        self.packages_state.package_list_active = true;
        try toggleSelectedList(self);
        return ctx.consumeAndRedraw();
    }
    const previous = self.packages_state.list_view.cursor;
    try self.packages_state.list_view.handleEvent(ctx, .{ .key_press = key });
    if (previous != self.packages_state.list_view.cursor) self.packages_state.package_details_scroll.scroll = .{};
}

test "empty startup lists have known bounds and navigation does not block loading completion" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    const lists = [_]*vxfw.ListView{
        &model.packages_state.list_view,
        &model.packages_state.selected_list_view,
        &model.aur_state.aur_list,
        &model.flatpak_state.flatpak_list,
        &model.flatpak_state.flatpak_category_list,
        &model.packages_state.category_list,
        &model.operation_state.dependency_choices,
    };
    for (lists) |list| {
        try std.testing.expectEqual(@as(?u32, 0), list.item_count);
        list.nextItem(&ctx);
        try std.testing.expectEqual(@as(u32, 0), list.cursor);
    }
    try std.testing.expect(model.packages_state.loading);
    _ = try handleKey(model, &ctx, .{ .codepoint = vaxis.Key.down }, false);
    try handleUnhandledKey(model, &ctx, .{ .codepoint = vaxis.Key.down });
    model.packages_state.load.result = try std.json.parseFromSlice([]Package, std.testing.allocator,
        \\[ {"Name":"loaded","Repository":"core","Version":"1"} ]
    , .{ .allocate = .alloc_always });
    model.packages_state.load.done.store(true, .release);
    try std.testing.expect(!try pollLoad(model));
    try std.testing.expect(!model.packages_state.loading);
    try std.testing.expectEqual(@as(?u32, 1), model.packages_state.list_view.item_count);
    try std.testing.expectEqualStrings("loaded", model.packages_state.filtered.items[0].Name);
}

test "vim package navigation moves focus without intercepting search letters" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    var packages = [_]Package{ .{ .Name = "first" }, .{ .Name = "second" } };
    model.packages_state.packages = &packages;
    try rebuildFilter(model);
    model.packages_state.loading = false;
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    for ("hjkl") |letter| {
        try std.testing.expect(!try handleKey(model, &ctx, .{ .codepoint = letter }, false));
    }
    _ = try handleKey(model, &ctx, .{ .codepoint = vaxis.Key.escape }, false);
    try std.testing.expect(model.packages_state.package_list_active);
    try std.testing.expectEqual(@as(u32, 0), model.packages_state.list_view.cursor);
    model.packages_state.list_view.jumpToItem(0);
    _ = try handleKey(model, &ctx, .{ .codepoint = 'j' }, false);
    try std.testing.expectEqual(@as(u32, 1), model.packages_state.list_view.cursor);
    _ = try handleKey(model, &ctx, .{ .codepoint = 'l' }, false);
    try std.testing.expect(model.overlay != null);
    _ = try handleDetailsKey(model, &ctx, .{ .codepoint = 'h' }, false);
    try std.testing.expect(model.overlay == null);
    try std.testing.expect(model.packages_state.package_list_active);
    _ = try handleKey(model, &ctx, .{ .codepoint = 'k' }, false);
    try std.testing.expectEqual(@as(u32, 0), model.packages_state.list_view.cursor);
}

test "package refresh replaces borrowed data and preserves selection" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    model.packages_state.parsed = try std.json.parseFromSlice([]Package, std.testing.allocator,
        \\[{"Name":"native","Repository":"repo","Version":"1","Installed":true}]
    , .{ .allocate = .alloc_always });
    model.packages_state.packages = model.packages_state.parsed.?.value;
    try rebuildFilter(model);
    try model.packages_state.selected_packages.append(std.testing.allocator, .{ .name = model.packages_state.packages[0].Name });
    model.packages_state.load.result = try std.json.parseFromSlice([]Package, std.testing.allocator,
        \\[{"Name":"native","Repository":"repo","Version":"2","Installed":true}]
    , .{ .allocate = .alloc_always });
    model.packages_state.load.done.store(true, .release);
    model.packages_state.loading = true;
    _ = try pollLoad(model);
    try std.testing.expectEqualStrings("2", model.packages_state.packages[0].Version);
    try std.testing.expectEqualStrings("native", model.packages_state.selected_packages.items[0].name);
    try std.testing.expect(model.packages_state.selected_packages.items[0].name.ptr == model.packages_state.packages[0].Name.ptr);
    try std.testing.expectEqual(@as(u32, 0), model.packages_state.list_view.cursor);
}

test "package sort shortcuts preserve the cursor and reapply the order after filtering" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    var packages = [_]Package{
        .{ .Name = "zeta", .Repository = "core" },
        .{ .Name = "alpha", .Repository = "extra" },
        .{ .Name = "beta", .Repository = "core" },
    };
    model.packages_state.packages = &packages;
    try rebuildFilter(model);
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer events.cmds.deinit(std.testing.allocator);

    try std.testing.expect(try handleKey(model, &events, commands.bindings.sort_package_name, false));
    try std.testing.expectEqual(SortColumn.name, model.packages_state.sort.?.column);
    try std.testing.expectEqualStrings("alpha", model.packages_state.filtered.items[0].Name);
    try std.testing.expectEqual(&packages[0], selectedPackage(model).?);
    try std.testing.expect(try handleKey(model, &events, commands.bindings.sort_package_name, false));
    try std.testing.expectEqual(SortColumn.name, model.packages_state.sort.?.column);
    try std.testing.expectEqualStrings("zeta", model.packages_state.filtered.items[0].Name);

    try std.testing.expect(try handleKey(model, &events, commands.bindings.sort_package_repository, false));
    try std.testing.expectEqualStrings("beta", model.packages_state.filtered.items[0].Name);
    sortBy(model, .repository);
    try std.testing.expectEqualStrings("alpha", model.packages_state.filtered.items[0].Name);
    try setQuery(model, "ta");
    try std.testing.expectEqual(@as(usize, 2), model.packages_state.filtered.items.len);
    try std.testing.expectEqualStrings("beta", model.packages_state.filtered.items[0].Name);
}

test "installed package filters combine local text and installed state" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    var packages = [_]Package{
        .{ .Name = "editor", .Installed = true },
        .{ .Name = "editor-extra", .Installed = false },
        .{ .Name = "shell", .Installed = true },
    };
    model.packages_state.packages = &packages;
    model.packages_state.installed_only = true;
    try setQuery(model, "editor");
    try std.testing.expectEqual(@as(usize, 1), model.packages_state.filtered.items.len);
    try std.testing.expectEqualStrings("editor", model.packages_state.filtered.items[0].Name);
    model.packages_state.installed_only = false;
    try rebuildFilter(model);
    try std.testing.expectEqual(@as(usize, 2), model.packages_state.filtered.items.len);
}

test "package categories combine with search and refresh drops stale selections" {
    const allocator = std.testing.allocator;
    const model = try Model.init(allocator);
    defer model.deinit();
    var packages = [_]Package{
        .{ .Name = "editor", .Groups = &.{ "base", "devel" } },
        .{ .Name = "player", .Groups = &.{"base"} },
        .{ .Name = "unknown", .Groups = &.{} },
    };
    model.packages_state.packages = &packages;
    try rebuildCategories(model);
    try rebuildFilter(model);
    try std.testing.expectEqual(@as(usize, 3), model.packages_state.filtered.items.len);
    // Options dedupe and sort after the empty "All categories" entry.
    try std.testing.expectEqual(@as(usize, 3), model.packages_state.categories.items.len);
    try std.testing.expectEqualStrings("", model.packages_state.categories.items[0].name);
    try std.testing.expectEqualStrings("base", model.packages_state.categories.items[1].name);
    try std.testing.expectEqualStrings("devel", model.packages_state.categories.items[2].name);
    try chooseCategory(model, "base");
    try std.testing.expectEqual(@as(usize, 2), model.packages_state.filtered.items.len);
    try setQuery(model, "player");
    try std.testing.expectEqual(@as(usize, 1), model.packages_state.filtered.items.len);
    try std.testing.expectEqualStrings("player", model.packages_state.filtered.items[0].Name);
    try chooseCategory(model, "devel");
    try std.testing.expectEqual(@as(usize, 0), model.packages_state.filtered.items.len);
    try chooseCategory(model, "");
    try std.testing.expectEqual(@as(usize, 1), model.packages_state.filtered.items.len);
    try setQuery(model, "");
    try std.testing.expectEqual(@as(usize, 3), model.packages_state.filtered.items.len);
    try chooseCategory(model, "devel");
    var refreshed = [_]Package{.{ .Name = "game", .Groups = &.{"game"} }};
    model.packages_state.packages = &refreshed;
    try rebuildCategories(model);
    try rebuildFilter(model);
    try std.testing.expectEqualStrings("", model.packages_state.category);
    try std.testing.expectEqual(@as(u32, 0), model.packages_state.category_list.cursor);
    try std.testing.expectEqual(@as(usize, 2), model.packages_state.categories.items.len);
    try std.testing.expectEqualStrings("game", model.packages_state.categories.items[1].name);
}

test "package category menu supports keyboard mouse and narrow layouts" {
    const allocator = std.testing.allocator;
    const model = try Model.init(allocator);
    defer model.deinit();
    model.active = .packages;
    var packages = [_]Package{.{ .Name = "editor", .Groups = &.{ "utility", "development" } }};
    model.packages_state.packages = &packages;
    try rebuildFilter(model);
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = allocator, .cmds = .empty };
    defer events.cmds.deinit(allocator);
    try model.captureEvent(&events, .{ .key_press = commands.bindings.categories });
    try std.testing.expect(model.packages_state.category_open);
    try std.testing.expect(model.commandContext().category_choice);
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    for ([_]vxfw.Size{ .{ .width = 100, .height = 30 }, .{ .width = 64, .height = 18 }, .{ .width = 25, .height = 16 }, .{ .width = 12, .height = 5 } }) |size| {
        _ = try model.widget().draw(.{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = size.width, .height = size.height }, .cell_size = .{ .width = 10, .height = 20 } });
    }
    try model.captureEvent(&events, .{ .key_press = commands.bindings.next });
    try model.captureEvent(&events, .{ .key_press = commands.bindings.confirm });
    try std.testing.expectEqualStrings("development", model.packages_state.category);
    try std.testing.expect(!model.packages_state.category_open);
    try std.testing.expectEqual(@as(usize, 1), model.packages_state.filtered.items.len);
    try model.captureEvent(&events, .{ .key_press = commands.bindings.categories });
    try model.captureEvent(&events, .{ .key_press = commands.bindings.close });
    try std.testing.expectEqualStrings("development", model.packages_state.category);
    try std.testing.expect(!model.packages_state.category_open);
    try onCategoryClick(model, &events);
    try std.testing.expect(model.packages_state.category_open);
    const surface = try model.widget().draw(.{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 100, .height = 30 }, .cell_size = .{ .width = 10, .height = 20 } });
    var hits: std.ArrayList(vxfw.HitResult) = .empty;
    defer hits.deinit(allocator);
    try surface.hitTest(allocator, &hits, .{ .col = 3, .row = 7 });
    try hits.items[hits.items.len - 1].widget.handleEvent(&events, .{ .mouse = .{ .button = .left, .type = .press, .col = 0, .row = 0, .mods = .{} } });
    try std.testing.expectEqualStrings("", model.packages_state.category);
    try std.testing.expect(!model.packages_state.category_open);
    try std.testing.expectEqual(@as(usize, 1), model.packages_state.filtered.items.len);
}

test "narrow package details give way to the open category menu" {
    vxfw.DrawContext.init(.unicode);
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    var packages = [_]Package{.{ .Name = "editor", .Groups = &.{"devel"} }};
    model.packages_state.packages = &packages;
    model.packages_state.loading = false;
    try rebuildCategories(model);
    try rebuildFilter(model);
    model.overlay = .{ .package = &packages[0] };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = 16 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    for ([_]bool{ true, false }) |menu_open| {
        model.packages_state.category_open = menu_open;
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        try packagesView(model).appendContent(ctx, &children);
        var list_visible = false;
        var details_visible = false;
        for (children.items) |child| {
            if (containsWidget(child.surface, model.packages_state.list_view.widget())) list_visible = true;
            if (containsWidget(child.surface, model.packages_state.package_details_scroll.widget())) details_visible = true;
        }
        try std.testing.expectEqual(menu_open, list_visible);
        try std.testing.expectEqual(!menu_open, details_visible);
    }
}

fn containsWidget(surface: vxfw.Surface, widget: vxfw.Widget) bool {
    if (surface.widget.eql(widget)) return true;
    for (surface.children) |child| {
        if (containsWidget(child.surface, widget)) return true;
    }
    return false;
}

test "packages split details follow selection and remain within the page on resize" {
    vxfw.DrawContext.init(.unicode);
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    var packages = [_]Package{
        .{ .Name = "first", .Description = "First package", .Repository = "core" },
        .{ .Name = "second", .Description = "Second package", .Repository = "extra", .Installed = true },
    };
    model.packages_state.packages = &packages;
    try rebuildFilter(model);
    model.packages_state.loading = false;
    try std.testing.expectEqualStrings("first", packagesView(model).selected.?.Name);
    model.packages_state.list_view.cursor = 1;
    try std.testing.expectEqualStrings("second", packagesView(model).selected.?.Name);

    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer events.cmds.deinit(std.testing.allocator);
    model.packages_state.package_list_active = true;
    try Model.typeErasedCaptureHandler(model, &events, .{ .key_press = .{ .codepoint = vaxis.Key.right } });
    try std.testing.expect(packagesView(model).details_active);
    for ([_]vxfw.Size{ .{ .width = 120, .height = 30 }, .{ .width = 80, .height = 24 }, .{ .width = 40, .height = 12 }, .{ .width = 1, .height = 4 } }) |size| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const ctx: vxfw.DrawContext = .{
            .arena = arena.allocator(),
            .min = .{},
            .max = .{ .width = size.width, .height = size.height },
            .cell_size = .{ .width = 10, .height = 20 },
        };
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        try packagesView(model).appendContent(ctx, &children);
        var details_on_right = false;
        var list_on_left = false;
        const rows = try packages_view.splitRows(ctx, size.width, size.height, model.list_percent.packages, model.packages_state.category);
        const content_row: i17 = @intCast(rows.content_row);
        for (children.items) |child| {
            try std.testing.expect(child.origin.col >= 0 and child.origin.row >= 0);
            try std.testing.expect(@as(usize, @intCast(child.origin.col)) + child.surface.size.width <= size.width);
            try std.testing.expect(@as(usize, @intCast(child.origin.row)) + child.surface.size.height <= size.height - 1);
            if (child.origin.col > 0 and containsWidget(child.surface, model.packages_state.package_details_scroll.widget())) {
                details_on_right = true;
                try std.testing.expectEqual(@as(i17, 1), child.origin.row);
                try std.testing.expectEqual(size.height - 2, child.surface.size.height);
            }
            if (child.origin.row == content_row and containsWidget(child.surface, model.packages_state.list_view.widget()))
                list_on_left = true;
        }
        try std.testing.expectEqual(size.width >= 64, details_on_right);
        try std.testing.expectEqual(size.width >= 64, list_on_left);
    }
    try Model.typeErasedCaptureHandler(model, &events, .{ .key_press = .{ .codepoint = 'q' } });
    try std.testing.expect(model.overlay == null);
    try std.testing.expectEqual(@as(u32, 1), model.packages_state.list_view.cursor);
    try setQuery(model, "no matches");
    try std.testing.expect(packagesView(model).selected == null);
}

test "packages details scroll and retain the selected install and removal target" {
    vxfw.DrawContext.init(.unicode);
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    var packages = [_]Package{.{ .Name = "installed", .Installed = true }};
    model.packages_state.packages = &packages;
    try rebuildFilter(model);
    model.packages_state.loading = false;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    _ = try model.widget().draw(.{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 12 }, .cell_size = .{ .width = 10, .height = 20 } });
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer events.cmds.deinit(std.testing.allocator);
    model.packages_state.package_list_active = true;
    try Model.typeErasedCaptureHandler(model, &events, .{ .key_press = .{ .codepoint = vaxis.Key.right } });
    try Model.typeErasedCaptureHandler(model, &events, .{ .key_press = .{ .codepoint = vaxis.Key.down } });
    try std.testing.expect(model.packages_state.package_details_scroll.scroll.pending_lines > 0);
    try std.testing.expectEqual(@as(u32, 0), model.packages_state.list_view.cursor);
    try Model.typeErasedCaptureHandler(model, &events, .{ .key_press = .{ .codepoint = 'r' } });
    try std.testing.expect(model.overlay.? == .sudo);
    try std.testing.expectEqualStrings("installed", model.overlay.?.sudo.name);
    try std.testing.expectEqual(shelly_operation.Action.remove, model.overlay.?.sudo.action);
}

test "package pane arrows preserve search editing and navigate list and details" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    var packages = [_]Package{ .{ .Name = "first" }, .{ .Name = "second" } };
    model.packages_state.packages = &packages;
    try rebuildFilter(model);
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    const left: vaxis.Key = .{ .codepoint = vaxis.Key.left };
    const right: vaxis.Key = .{ .codepoint = vaxis.Key.right };
    try std.testing.expect(commands.packageNavigation(left, true) == null);
    try std.testing.expect(commands.packageNavigation(right, true) == null);
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = right });
    try std.testing.expect(model.overlay == null);
    try std.testing.expect(!model.packages_state.package_list_active);
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = .{ .codepoint = vaxis.Key.down } });
    try std.testing.expect(model.packages_state.package_list_active);
    const selected = model.packages_state.list_view.cursor;
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = right });
    try std.testing.expect(packagesView(model).details_active);
    try std.testing.expectEqualStrings(model.packages_state.filtered.items[selected].Name, model.overlay.?.package.Name);
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = left });
    try std.testing.expect(model.overlay == null);
    try std.testing.expect(model.packages_state.package_list_active);
    try std.testing.expectEqual(selected, model.packages_state.list_view.cursor);
    model.packages_state.package_list_active = true;
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = .{ .codepoint = 'a', .text = "a" } });
    try std.testing.expect(model.packages_state.package_list_active);
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = .{ .codepoint = '/', .text = "/" } });
    try std.testing.expect(!model.packages_state.package_list_active);
    try std.testing.expectEqual(selected, model.packages_state.list_view.cursor);
    model.packages_state.package_list_active = true;
    model.packages_state.list_view.cursor = 0;
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = .{ .codepoint = vaxis.Key.up } });
    try std.testing.expect(!model.packages_state.package_list_active);
    try std.testing.expectEqual(@as(u32, 0), model.packages_state.list_view.cursor);
}

test "package list actions open prompts while search letters stay editable" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    var packages = [_]Package{ .{ .Name = "available" }, .{ .Name = "installed", .Installed = true } };
    model.packages_state.packages = &packages;
    try rebuildFilter(model);
    model.packages_state.loading = false;
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    for ([_]u21{ 'i', 'r' }) |letter| {
        try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = .{ .codepoint = letter, .text = if (letter == 'i') "i" else "r" } });
        try std.testing.expect(model.overlay == null);
    }
    model.packages_state.package_list_active = true;
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = .{ .codepoint = 'r' } });
    try std.testing.expect(model.overlay == null);
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = .{ .codepoint = 'i' } });
    try std.testing.expectEqualStrings("available", model.overlay.?.sudo.name);
    try std.testing.expectEqual(shelly_operation.Action.install, model.overlay.?.sudo.action);
    try std.testing.expect(model.operation_state.install_job == null);
    operation_model.closeOverlay(model);
    model.packages_state.list_view.cursor = 1;
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = .{ .codepoint = 'r' } });
    try std.testing.expectEqualStrings("installed", model.overlay.?.sudo.name);
    try std.testing.expectEqual(shelly_operation.Action.remove, model.overlay.?.sudo.action);
    try std.testing.expect(model.operation_state.install_job == null);
}

test "native batch selection survives filtering and confirms mixed targets" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    var packages = [_]Package{
        .{ .Name = "available" },                            .{ .Name = "installed", .Installed = true },
        .{ .Name = "another-installed", .Installed = true },
    };
    model.packages_state.packages = &packages;
    model.packages_state.loading = false;
    try rebuildFilter(model);
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    const enter: vxfw.Event = .{ .key_press = .{ .codepoint = vaxis.Key.enter } };
    try Model.typeErasedCaptureHandler(model, &ctx, enter);
    try std.testing.expect(model.overlay == null);
    try std.testing.expect(packageMarked(model, "available"));
    model.packages_state.list_view.cursor = 1;
    try Model.typeErasedCaptureHandler(model, &ctx, enter);
    try std.testing.expectEqual(@as(usize, 2), model.packages_state.selected_packages.items.len);
    try setQuery(model, "another");
    try std.testing.expectEqual(@as(usize, 1), model.packages_state.filtered.items.len);
    try std.testing.expectEqual(@as(usize, 2), model.packages_state.selected_packages.items.len);
    try std.testing.expectEqual(@as(usize, 1), packagesView(model).selected_installed);
    try openNativePrompt(model, .install);
    var prompt = model.overlay.?.sudo;
    try std.testing.expectEqualStrings("available", prompt.targets[0]);
    try std.testing.expectEqualStrings("installed", prompt.targets[1]);
    try std.testing.expect(std.mem.indexOf(u8, prompt.review_text, "Install (1): available") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt.review_text, "Reinstall (1): installed") != null);
    // Confirmation owns its targets, independently of the source records.
    packages[0].Name = "changed-source-name";
    try std.testing.expectEqualStrings("available", prompt.targets[0]);
    packages[0].Name = "available";
    operation_model.closeOverlay(model);
    try std.testing.expectEqual(@as(usize, 0), model.packages_state.selected_packages.items.len);
    try model.packages_state.selected_packages.appendSlice(std.testing.allocator, &.{ .{ .name = "available" }, .{ .name = "installed" } });
    try openNativePrompt(model, .remove);
    prompt = model.overlay.?.sudo;
    try std.testing.expectEqual(@as(usize, 1), prompt.targets.len);
    try std.testing.expectEqualStrings("installed", prompt.targets[0]);
    try std.testing.expect(std.mem.indexOf(u8, prompt.review_text, "1 uninstalled selection excluded.") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt.review_text, "Remove (1): installed") != null);
    operation_model.closeOverlay(model);
    try std.testing.expectEqual(@as(usize, 0), model.packages_state.selected_packages.items.len);
    try model.packages_state.selected_packages.append(std.testing.allocator, .{ .name = "available" });
    try std.testing.expectEqual(@as(usize, 1), model.packages_state.selected_packages.items.len);
    try std.testing.expect(packageMarked(model, "available"));
    try openNativePrompt(model, .remove);
    try std.testing.expect(model.overlay == null);
    try std.testing.expect(std.mem.indexOf(u8, model.notice, "No installed packages") != null);
}

test "native batch confirmation scrolls long reviews without collecting credentials" {
    vxfw.DrawContext.init(.unicode);
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    var packages: [60]Package = undefined;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (&packages, 0..) |*pkg, i| pkg.* = .{ .Name = try std.fmt.allocPrint(arena.allocator(), "package-{d}", .{i}) };
    model.packages_state.packages = &packages;
    model.packages_state.loading = false;
    try rebuildFilter(model);
    for (packages) |pkg| try model.packages_state.selected_packages.append(std.testing.allocator, .{ .name = pkg.Name });
    try openNativePrompt(model, .install);
    const prompt = model.overlay.?.sudo;
    const drawn = try model.widget().draw(.{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 80, .height = 24 },
        .cell_size = .{ .width = 10, .height = 20 },
    });
    try std.testing.expectEqual(@as(u16, 24), drawn.size.height);
    try std.testing.expect(prompt.panel.scroll.scroll.has_more_vertical);
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = .{ .codepoint = vaxis.Key.down } });
    try std.testing.expect(prompt.panel.scroll.scroll.pending_lines > 0);
    try std.testing.expectEqual(operation_model.SudoPrompt.State.entering, prompt.state);
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = .{ .codepoint = 'q', .mods = .{ .ctrl = true } } });
    try std.testing.expect(model.overlay == null);
    try std.testing.expectEqual(@as(usize, 0), model.packages_state.selected_packages.items.len);
}

test "native removal refreshes actual state and clears all successful selections" {
    for ([_]bool{ false, true }) |failed| {
        const model = try Model.init(std.testing.allocator);
        defer model.deinit();
        var packages = [_]Package{ .{ .Name = "available" }, .{ .Name = "installed", .Installed = true } };
        model.packages_state.packages = &packages;
        try model.packages_state.selected_packages.appendSlice(std.testing.allocator, &.{ .{ .name = "available" }, .{ .name = "installed" } });
        var env: std.process.Environ.Map = .init(std.testing.allocator);
        defer env.deinit();
        const job = try std.heap.page_allocator.create(shelly_operation.Operation);
        job.* = .{
            .arena = .init(std.heap.page_allocator),
            .done = .init(true),
            .result = .{ .failed = failed },
            .request = .{ .shelly_bin = "unused", .environ_map = &env, .backend = "standard", .action = .remove, .name = "installed", .targets = &.{"installed"} },
        };
        model.operation_state.install_job = job;
        try std.testing.expect(!try operation_model.pollInstall(model));
        try std.testing.expect(model.updates_state.refresh_after_upgrade);
        try std.testing.expect(model.updates_state.refresh_updates_after_operation);
        try std.testing.expect(packages[1].Installed); // No optimistic batch result.
        try std.testing.expectEqual(failed, packageMarked(model, "available"));
        try std.testing.expectEqual(failed, packageMarked(model, "installed"));
    }
}

test "clear selection includes filtered packages and preserves search and cursor" {
    const original = commands.bindings;
    defer commands.bindings = original;
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    var packages = [_]Package{ .{ .Name = "visible" }, .{ .Name = "hidden", .Installed = true } };
    model.packages_state.packages = &packages;
    model.packages_state.loading = false;
    try rebuildFilter(model);
    try model.packages_state.selected_packages.appendSlice(std.testing.allocator, &.{ .{ .name = "visible" }, .{ .name = "hidden" } });
    try setQuery(model, "visible");
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    const clear: vxfw.Event = .{ .key_press = .{ .codepoint = 'x', .mods = .{ .ctrl = true } } };
    // The search field retains Ctrl+U for editing its text.
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = commands.bindings.half_page_up });
    try std.testing.expectEqual(@as(usize, 2), model.packages_state.selected_packages.items.len);
    model.packages_state.package_list_active = true;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const help = try commands.entries(arena.allocator(), model.commandContext());
    var advertised = false;
    for (help) |entry| if (entry.id == .clear_selection) {
        advertised = true;
    };
    try std.testing.expect(advertised);
    const cursor = model.packages_state.list_view.cursor;
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = commands.bindings.half_page_up });
    try std.testing.expectEqual(@as(usize, 2), model.packages_state.selected_packages.items.len);
    try Model.typeErasedCaptureHandler(model, &ctx, clear);
    try std.testing.expectEqual(@as(usize, 0), model.packages_state.selected_packages.items.len);
    try std.testing.expectEqualStrings("visible", model.packages_state.query);
    try std.testing.expectEqual(cursor, model.packages_state.list_view.cursor);
    try std.testing.expect(model.packages_state.package_list_active);
    for (try commands.entries(arena.allocator(), model.commandContext())) |entry|
        try std.testing.expect(entry.id != .clear_selection);
    try model.packages_state.selected_packages.append(std.testing.allocator, .{ .name = "hidden" });
    commands.bindings.clear_selection = .{ .codepoint = 'k', .mods = .{ .ctrl = true } };
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = .{ .codepoint = 'k', .mods = .{ .ctrl = true } } });
    try std.testing.expectEqual(@as(usize, 0), model.packages_state.selected_packages.items.len);
}

test "packages input preserves search editing and delegates global navigation" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    model.packages_state.package_list_active = false;
    try std.testing.expect(!try handleKey(model, &ctx, .{ .codepoint = 'x' }, false));
    try std.testing.expect(!ctx.consume_event);
    model.packages_state.package_list_active = true;
    try std.testing.expect(try handleKey(model, &ctx, .{ .codepoint = 'x' }, false));
    try std.testing.expect(ctx.consume_event);
    // A reused event context must not make the handler report a global key handled.
    try std.testing.expect(!try handleKey(model, &ctx, commands.bindings.next_tab, true));
    try std.testing.expect(model.packages_state.package_list_active);
}

test "package details builder wires linked click handling" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    var packages = [_]Package{.{ .Name = "demo", .Url = "https://example.org/demo" }};
    model.packages_state.packages = &packages;
    try rebuildFilter(model);
    const widget = buildPackageDetails(model, 0, 1).?;
    try std.testing.expect(widget.drawFn == packages_view.drawDetailsLinked);
    try std.testing.expect(widget.eventHandler == link_regions.contextEvent);
    const details: *const link_regions.DetailsContext = @ptrCast(@alignCast(widget.userdata));
    try std.testing.expectEqual(&packages[0], @as(*const Package, @ptrCast(@alignCast(details.data))));
    try std.testing.expectEqual(&model.packages_state.link_regions, details.regions);
}
