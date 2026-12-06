//! AUR searches, installed listings, batch selection, and details.
const styles = @import("../views/components/styles.zig");
const operation_model = @import("operation_model.zig");
const std = @import("std");
const commands = @import("../commands.zig");
const aur_view = @import("../views/aur_view.zig");
const link_regions = @import("../views/components/link_regions.zig");
const pkgbuild_view = @import("../views/pkgbuild_view.zig");
const PkgBuild = @import("pkgbuild.zig").PkgBuild;
const shelly_operation = @import("../services/shelly_operation.zig");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const shelly_cli = @import("../services/shelly_cli.zig");
const ShellyCli = shelly_cli.ShellyCli;
const catalog = @import("../services/atoll_catalog.zig");
const Package = @import("packages.zig").Package;
const AurPackage = @import("packages.zig").AurPackage;

const Allocator = std.mem.Allocator;
const translations = @import("../services/translations.zig");
const OperationBackend = shelly_operation.Backend;

const coordinator = @import("../model.zig");
const Model = coordinator.Model;
const Tab = coordinator.Tab;
const PkgbuildJob = operation_model.PkgbuildJob;
const SudoPrompt = operation_model.SudoPrompt;

/// Page-owned state. Worker results are published to the UI loop before use.
pub const State = struct {
    aur_selection: std.ArrayList(AurSelection) = .empty,

    /// AUR tab state.
    aur_packages: []const AurPackage = &.{},
    aur_parsed: ?std.json.Parsed([]AurPackage) = null,
    aur_job: ?*AurSearchJob = null,
    installed_cache: ?std.json.Parsed([]AurPackage) = null,
    data_installed: bool = false,
    cache_epoch: u64 = 0,
    completion_tick_pending: bool = false,
    /// Last executed AUR query; owned by `gpa` unless empty.
    aur_query: []const u8 = "",
    aur_failed: bool = false,
    aur_failure: ?anyerror = null,
    aur_failure_detail: []const u8 = "",
    catalog_checked: bool = false,
    catalog_page: u32 = 1,
    catalog_failed_page: ?u32 = null,
    catalog_total_pages: u32 = 0,
    aur_installed_only: bool = false,
    aur_thread: ?std.Thread = null,
    aur_filtered: std.ArrayList(*const AurPackage) = .empty,
    longest_name: u16 = 0,
    refresh_aur_after_operation: bool = false,
    aur_list: vxfw.ListView,
    aur_preview_button: vxfw.Button,
    aur_details_scroll: vxfw.ScrollView,
    aur_details_cursor: ?u32 = null,
    aur_list_active: bool = false,
    aur_field: vxfw.TextField,
    link_regions: link_regions.LinkRegions,
    details_ctx: link_regions.DetailsContext = undefined,
};

pub const AurSearchJob = struct {
    installed_only: bool = false,
    cache_epoch: u64 = 0,
    source_url: ?[]const u8 = null,
    atoll: bool = false,
    catalog_page: u32 = 0,
    catalog_total_pages: u32 = 0,
    result: ?std.json.Parsed([]AurPackage) = null,
    failed: bool = false,
    failure: ?anyerror = null,
    failure_detail: ?[]u8 = null,
    done: std.atomic.Value(bool) = .init(false),
};

pub const AurSelection = struct { name: []const u8, installed: bool };

pub fn init(gpa: Allocator, model: *Model) State {
    return .{
        .link_regions = link_regions.LinkRegions.init(gpa),
        .aur_preview_button = .{ .label = translations._("[PKGBUILD]"), .userdata = model, .onClick = commands.Mouse.previewPkgbuild, .style = styles.action_button },
        .aur_details_scroll = .{ .item_count = 1, .children = .{ .builder = .{ .userdata = model, .buildFn = buildAurDetails } } },
        .aur_list = .{
            .item_count = 0,
            .children = .{ .builder = .{
                .userdata = model,
                .buildFn = buildAurRow,
            } },
        },
        .aur_field = .{
            .buf = .init(gpa),
            .userdata = model,
            .onSubmit = onAurSubmit,
            .onChange = onAurQueryChange,
        },
    };
}

pub fn deinit(self: *Model) void {
    const gpa = self.gpa;

    self.aur_state.aur_field.deinit();
    self.aur_state.link_regions.deinit();
    clearAurSelection(self);
    self.aur_state.aur_selection.deinit(gpa);
    if (self.aur_state.aur_thread) |thread| thread.join();
    if (self.aur_state.aur_job) |job| {
        if (job.result) |*result| result.deinit();
        if (job.failure_detail) |detail| std.heap.page_allocator.free(detail);
        if (job.source_url) |url| gpa.free(url);
        gpa.destroy(job);
    }
    if (self.aur_state.aur_failure_detail.len > 0) gpa.free(self.aur_state.aur_failure_detail);
    if (self.aur_state.installed_cache) |cached| cached.deinit();
    self.aur_state.aur_filtered.deinit(gpa);
    if (self.aur_state.aur_query.len > 0) gpa.free(self.aur_state.aur_query);
    if (self.aur_state.aur_parsed) |*parsed| parsed.deinit();
}

pub fn onAurSubmit(maybe_ptr: ?*anyopaque, ctx: *vxfw.EventContext, str: []const u8) anyerror!void {
    const ptr = maybe_ptr orelse return;
    const self: *Model = @ptrCast(@alignCast(ptr));
    if (!self.settings_state.settings.aur_enabled) return;
    const query = std.mem.trim(u8, str, " \t");

    if (self.aur_state.aur_job != null) return;
    if (self.aur_state.aur_installed_only) {
        if (self.aur_state.aur_list.cursor < self.aur_state.aur_filtered.items.len)
            self.overlay = .{ .aur = self.aur_state.aur_filtered.items[self.aur_state.aur_list.cursor] };
        self.aur_state.aur_list_active = true;
        return ctx.consumeAndRedraw();
    }
    if (query.len == 0 and self.settings_state.settings.atoll_aur_enabled and
        (self.aur_state.aur_query.len > 0 or !self.aur_state.catalog_checked))
    {
        try startAurSearch(self, ctx, "");
        return ctx.consumeAndRedraw();
    }
    // Enter with an unchanged query opens the selected result instead
    // of repeating the search
    if (self.aur_state.aur_filtered.items.len > 0 and
        (query.len == 0 or std.mem.eql(u8, query, self.aur_state.aur_query)))
    {
        if (@as(usize, self.aur_state.aur_list.cursor) < self.aur_state.aur_filtered.items.len) {
            self.overlay = .{ .aur = self.aur_state.aur_filtered.items[self.aur_state.aur_list.cursor] };
            self.aur_state.aur_list_active = true;
            return ctx.consumeAndRedraw();
        }
        return;
    }
    if (query.len == 0) return;
    if (self.aur_state.aur_job != null) return; // search in flight
    try startAurSearch(self, ctx, query);
}

pub fn catalogActive(self: *const Model) bool {
    return self.settings_state.settings.atoll_aur_enabled and !self.aur_state.aur_installed_only and self.aur_state.aur_query.len == 0;
}

pub fn ensureAur(self: *Model, ctx: *vxfw.EventContext) !void {
    if (self.active != .aur or !self.settings_state.settings.aur_enabled or self.aur_state.aur_job != null or self.operation_state.install_job != null or self.aur_state.refresh_aur_after_operation) return;
    if ((catalogActive(self) and !self.aur_state.catalog_checked) or
        (self.aur_state.aur_installed_only and !self.aur_state.data_installed and !self.aur_state.aur_failed))
        try startAurSearch(self, ctx, "");
}

fn catalogRefreshPage(self: *const Model) u32 {
    return self.aur_state.catalog_failed_page orelse self.aur_state.catalog_page;
}

pub fn changeCatalogPage(self: *Model, ctx: *vxfw.EventContext, next: bool) !void {
    if (!catalogActive(self) or self.aur_state.aur_job != null or self.operation_state.install_job != null) return;
    const page = self.aur_state.catalog_page;
    if ((next and page >= self.aur_state.catalog_total_pages) or (!next and page <= 1)) return;
    try startAurRequest(self, ctx, "", if (next) page + 1 else page - 1);
}

pub fn startAurSearch(self: *Model, ctx: *vxfw.EventContext, query: []const u8) !void {
    return startAurRequest(self, ctx, query, 1);
}

pub fn invalidateInstalledCache(self: *Model) void {
    self.aur_state.cache_epoch +%= 1;
    self.aur_state.aur_failed = false;
    if (self.aur_state.installed_cache) |cached| cached.deinit();
    self.aur_state.installed_cache = null;
    if (!self.aur_state.data_installed) return;
    if (self.overlay) |overlay| if (overlay == .aur) {
        self.overlay = null;
    };
    self.aur_state.aur_filtered.clearRetainingCapacity();
    self.aur_state.aur_packages = &.{};
    if (self.aur_state.aur_parsed) |parsed| parsed.deinit();
    self.aur_state.aur_parsed = null;
    self.aur_state.data_installed = false;
    self.aur_state.aur_list.item_count = 0;
    self.aur_state.aur_details_cursor = null;
}

fn restoreInstalledCache(self: *Model) !bool {
    const cached = self.aur_state.installed_cache orelse return false;
    if (self.overlay) |overlay| if (overlay == .aur) {
        self.overlay = null;
    };
    if (self.aur_state.aur_parsed) |parsed| parsed.deinit();
    self.aur_state.installed_cache = null;
    self.aur_state.aur_parsed = cached;
    self.aur_state.aur_packages = cached.value;
    self.aur_state.data_installed = true;
    self.aur_state.aur_failed = false;
    if (self.aur_state.aur_query.len > 0) self.gpa.free(self.aur_state.aur_query);
    self.aur_state.aur_query = "";
    try rebuildAurFilter(self);
    return true;
}

fn completionWidget(self: *Model) vxfw.Widget {
    return .{ .userdata = self, .eventHandler = onCompletionTick, .drawFn = drawCompletionTick };
}
fn drawCompletionTick(ptr: *anyopaque, _: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const self: *Model = @ptrCast(@alignCast(ptr));
    return .{ .size = .{ .width = 0, .height = 0 }, .widget = completionWidget(self), .buffer = &.{}, .children = &.{} };
}
fn scheduleCompletionTick(self: *Model, ctx: *vxfw.EventContext) !void {
    if (self.aur_state.completion_tick_pending) return;
    try ctx.tick(16, completionWidget(self));
    self.aur_state.completion_tick_pending = true;
}
fn onCompletionTick(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
    if (event != .tick) return;
    const self: *Model = @ptrCast(@alignCast(ptr));
    self.aur_state.completion_tick_pending = false;
    const had_job = self.aur_state.aur_job != null;
    if (try pollAurSearch(self)) {
        try scheduleCompletionTick(self, ctx);
    } else if (had_job) {
        if (self.aur_state.refresh_aur_after_operation) try ctx.tick(0, self.widget());
        ctx.consumeAndRedraw();
    }
}

fn startAurRequest(self: *Model, ctx: *vxfw.EventContext, query: []const u8, page: u32) !void {
    if (!self.settings_state.settings.aur_enabled or self.aur_state.aur_job != null) return;
    try scheduleCompletionTick(self, ctx);
    const job = try self.gpa.create(AurSearchJob);
    errdefer self.gpa.destroy(job);
    job.* = .{ .installed_only = self.aur_state.aur_installed_only, .atoll = self.settings_state.settings.atoll_aur_enabled, .cache_epoch = self.aur_state.cache_epoch };
    if (self.settings_state.aur_source_url) |url| job.source_url = try self.gpa.dupe(u8, url);
    errdefer if (job.source_url) |url| self.gpa.free(url);

    if (job.atoll and !job.installed_only and query.len == 0) job.catalog_page = page;
    const duped = try self.gpa.dupe(u8, query);
    errdefer self.gpa.free(duped);
    const thread = try std.Thread.spawn(.{}, aurSearchThread, .{ job, duped });
    if (self.aur_state.aur_query.len > 0) self.gpa.free(self.aur_state.aur_query);
    self.aur_state.aur_query = duped;
    self.aur_state.aur_failed = false;
    self.aur_state.aur_failure = null;
    if (self.aur_state.aur_failure_detail.len > 0) self.gpa.free(self.aur_state.aur_failure_detail);
    self.aur_state.aur_failure_detail = "";
    self.aur_state.aur_job = job;

    self.aur_state.aur_thread = thread;
    self.aur_state.catalog_failed_page = null;
    if (job.catalog_page > 0) self.aur_state.catalog_checked = true;
}

pub fn aurSearchThread(job: *AurSearchJob, query: []const u8) void {
    defer job.done.store(true, .release);
    const alloc = std.heap.page_allocator;
    var threaded: std.Io.Threaded = .init(alloc, .{});
    defer threaded.deinit();

    var cli: ShellyCli = .{ .allocator = alloc, .io = threaded.io() };
    const source = if (job.source_url == null) cli.get_aur_source() catch |err| {
        job.failed = true;
        job.failure = err;
        job.failure_detail = shelly_cli.takeErrorDetail();
        return;
    } else null;
    defer if (source) |parsed| parsed.deinit();
    const url = job.source_url orelse source.?.value.AurUrl;
    cli.aur_url = url;
    const parsed = (if (job.catalog_page > 0) fetchCatalog(job, alloc, threaded.io(), url) else if (job.installed_only) cli.list_aur_installed() else if (query.len == 0) std.json.parseFromSlice([]AurPackage, alloc, "[]", .{}) else cli.search_aur(query)) catch |err| {
        job.failed = true;
        job.failure = err;
        job.failure_detail = shelly_cli.takeErrorDetail();
        return;
    };

    const base = parsed.arena.allocator().dupe(u8, url) catch |err| {
        parsed.deinit();
        job.failed = true;
        job.failure = err;
        job.failure_detail = shelly_cli.takeErrorDetail();
        return;
    };
    for (parsed.value) |*pkg| pkg.AurBaseUrl = base;

    if (job.installed_only or parsed.value.len == 0) {
        for (parsed.value) |*pkg| pkg.Installed = true;
        job.result = parsed;
        return;
    }
    const installed = cli.get_installed_packages() catch |err| {
        parsed.deinit();
        job.failed = true;
        job.failure = err;
        job.failure_detail = shelly_cli.takeErrorDetail();
        return;
    };
    defer installed.deinit();
    for (parsed.value) |*pkg| {
        for (installed.value) |local| {
            if (std.mem.eql(u8, pkg.Name, local.Name)) {
                pkg.Installed = true;
                break;
            }
        }
    }

    job.result = parsed;
}

fn fetchCatalog(job: *AurSearchJob, allocator: Allocator, io: std.Io, url: []const u8) !std.json.Parsed([]AurPackage) {
    if (!@import("settings.zig").isAtollUrl(url)) return error.AurSourceChanged;
    const page = try catalog.fetch(allocator, io, job.catalog_page);
    job.catalog_total_pages = page.total_pages;
    return page.packages;
}

pub fn pollAurSearch(self: *Model) !bool {
    const job = self.aur_state.aur_job orelse return false;
    if (!job.done.load(.acquire)) return true;

    if (self.aur_state.aur_thread) |thread| thread.join();
    self.aur_state.aur_thread = null;
    const parsed = job.result;
    const failed = job.failed;
    const failure = job.failure;
    const failure_detail = job.failure_detail;
    const page = job.catalog_page;
    const total_pages = job.catalog_total_pages;
    const installed_only = job.installed_only;
    self.aur_state.aur_job = null;
    const stale = job.cache_epoch != self.aur_state.cache_epoch or job.atoll != self.settings_state.settings.atoll_aur_enabled;
    if (job.source_url) |url| self.gpa.free(url);
    if (failure_detail) |detail| {
        if (self.aur_state.aur_failure_detail.len > 0) self.gpa.free(self.aur_state.aur_failure_detail);
        self.aur_state.aur_failure_detail = self.gpa.dupe(u8, detail) catch "";
        std.heap.page_allocator.free(detail);
    }
    self.gpa.destroy(job);
    if (stale or !self.settings_state.settings.aur_enabled) {
        if (parsed) |owner| owner.deinit();
        return false;
    }

    if (self.overlay) |overlay| {
        if (overlay == .aur) self.overlay = null;
    }
    if (self.aur_state.aur_parsed) |old| {
        if (self.aur_state.data_installed and !installed_only) {
            if (self.aur_state.installed_cache) |cached| cached.deinit();
            self.aur_state.installed_cache = old;
        } else old.deinit();
    }
    self.aur_state.data_installed = false;
    self.aur_state.aur_parsed = null;
    self.aur_state.aur_packages = &.{};
    self.aur_state.aur_failed = failed;
    self.aur_state.aur_failure = failure;
    self.aur_state.catalog_failed_page = if (failed and page > 0) page else null;
    if (parsed) |p| {
        if (page > 0) {
            self.aur_state.catalog_page = page;
            self.aur_state.catalog_total_pages = total_pages;
        }
        self.aur_state.aur_parsed = p;
        self.aur_state.data_installed = installed_only;
        self.aur_state.aur_packages = p.value;
        for (self.aur_state.aur_selection.items) |*selected| for (p.value) |pkg| {
            if (std.mem.eql(u8, selected.name, pkg.Name)) {
                selected.installed = pkg.Installed;
                break;
            }
        };
    }
    try rebuildAurFilter(self);
    return false;
}

pub fn aurMarked(self: *const Model, name: []const u8) bool {
    for (self.aur_state.aur_selection.items) |selected| if (std.mem.eql(u8, selected.name, name)) return true;
    return false;
}

pub fn clearAurSelection(self: *Model) void {
    for (self.aur_state.aur_selection.items) |selected| self.gpa.free(selected.name);
    self.aur_state.aur_selection.clearRetainingCapacity();
}

pub fn toggleAurSelection(self: *Model) !void {
    try toggleAurMark(self, selectedAur(self) orelse return);
}

fn toggleAurMark(self: *Model, pkg: *const AurPackage) !void {
    for (self.aur_state.aur_selection.items, 0..) |selected, index| {
        if (std.mem.eql(u8, selected.name, pkg.Name)) {
            self.gpa.free(self.aur_state.aur_selection.orderedRemove(index).name);
            return;
        }
    }
    const name = try self.gpa.dupe(u8, pkg.Name);
    errdefer self.gpa.free(name);
    try self.aur_state.aur_selection.append(self.gpa, .{ .name = name, .installed = pkg.Installed });
}

pub fn openAurPrompt(self: *Model, action: shelly_operation.Action) !void {
    if (!self.settings_state.settings.aur_enabled or self.operation_state.install_job != null) return;
    var packages: std.ArrayList(Package) = .empty;
    defer packages.deinit(self.gpa);
    for (self.aur_state.aur_selection.items) |selected| try packages.append(self.gpa, .{ .Name = selected.name, .Installed = selected.installed });
    if (packages.items.len == 0) {
        const pkg = selectedAur(self) orelse return;
        try packages.append(self.gpa, .{ .Name = pkg.Name, .Installed = pkg.Installed });
    }
    try operation_model.openPackageBatchPrompt(self, action, .aur, packages.items, true);
}

pub fn onAurQueryChange(ptr: ?*anyopaque, _: *vxfw.EventContext, _: []const u8) anyerror!void {
    const self: *Model = @ptrCast(@alignCast(ptr orelse return));
    if (self.aur_state.aur_installed_only) try rebuildAurFilter(self);
}

pub fn rebuildAurFilter(self: *Model) Allocator.Error!void {
    self.aur_state.aur_details_scroll.scroll = .{};
    self.aur_state.aur_details_cursor = null;
    self.aur_state.aur_filtered.clearRetainingCapacity();
    self.aur_state.longest_name = 0;
    if (self.aur_state.aur_job != null) {
        self.aur_state.aur_list.item_count = 0;
        self.aur_state.aur_list.jumpToItem(0);
        return;
    }
    const query = try self.aur_state.aur_field.buf.dupe();
    defer self.gpa.free(query);
    for (self.aur_state.aur_packages) |*pkg| {
        if (!self.aur_state.aur_installed_only or query.len == 0 or Model.containsFold(pkg.Name, query) or Model.containsFold(pkg.Description orelse "", query)) {
            try self.aur_state.aur_filtered.append(self.gpa, pkg);
            self.aur_state.longest_name = @max(self.aur_state.longest_name, std.math.lossyCast(u16, pkg.Name.len));
        }
    }
    self.aur_state.aur_list.item_count = @intCast(self.aur_state.aur_filtered.items.len);
    self.aur_state.aur_list.jumpToItem(0);
}

pub fn focusPane(self: *Model, ctx: *vxfw.EventContext, target: commands.Mouse.FocusTarget) !void {
    const state = &self.aur_state;
    if (target == .details) {
        self.overlay = .{ .aur = selectedAur(self) orelse return };
        try ctx.requestFocus(self.widget());
    } else {
        operation_model.closeOverlay(self);
        state.aur_preview_button.focused = false;
        state.aur_list_active = target == .results;
        try ctx.requestFocus(state.aur_field.widget());
    }
    ctx.redraw = true;
}

pub fn markRow(self: *Model, ctx: *vxfw.EventContext, package: *const AurPackage) !void {
    if (self.active != .aur or self.help_open or self.overlay != null or self.aur_state.aur_job != null) return;
    if (std.mem.indexOfScalar(*const AurPackage, self.aur_state.aur_filtered.items, package) == null) return;
    try toggleAurMark(self, package);
    ctx.consumeAndRedraw();
}

pub fn selectRow(self: *Model, ctx: *vxfw.EventContext, identity: *const AurPackage) !void {
    const state = &self.aur_state;
    if (self.active != .aur or self.help_open or self.overlay != null or state.aur_job != null) return;
    for (state.aur_filtered.items, 0..) |item, index| {
        if (item == identity) {
            state.aur_list.cursor = @intCast(index);
            state.aur_list_active = true;
            try ctx.requestFocus(state.aur_field.widget());
            ctx.consumeAndRedraw();
            return;
        }
    }
}

pub fn aurView(self: *Model) aur_view.View {
    if (self.aur_state.aur_details_cursor == null or self.aur_state.aur_details_cursor.? != self.aur_state.aur_list.cursor) {
        self.aur_state.aur_details_scroll.scroll = .{};
        self.aur_state.aur_preview_button.focused = false;
        self.aur_state.aur_details_cursor = self.aur_state.aur_list.cursor;
    }
    return .{
        .model = self,
        .result_list = @import("../views/components/result_list.zig").widget(self, .aur),
        .list_percent = self.list_percent.aur,
        .aur_field = &self.aur_state.aur_field,
        .selected = selectedAur(self),
        .details_scroll = &self.aur_state.aur_details_scroll,
        .details_active = !self.help_open and self.overlay != null and self.overlay.? == .aur,
        .list_active = self.aur_state.aur_list_active and !self.help_open,
        .preview = if (self.overlay != null and self.overlay.? == .pkgbuild and self.operation_state.operation_question == null) operation_model.pkgbuildView(self) else null,
        .help = if (self.help_open) &self.help_panel else null,
        .aur_list = &self.aur_state.aur_list,
        .searching = self.aur_state.aur_job != null,
        .aur_failed = self.aur_state.aur_failed,
        .failure = self.aur_state.aur_failure,
        .failure_detail = self.aur_state.aur_failure_detail,
        .aur_query = self.aur_state.aur_query,
        .result_count = self.aur_state.aur_filtered.items.len,
        .longest_name = self.aur_state.longest_name,
        .catalog_page = if (catalogActive(self)) self.aur_state.catalog_page else 0,
        .catalog_total_pages = self.aur_state.catalog_total_pages,
        .installed_only = self.aur_state.aur_installed_only,
    };
}

pub fn selectedAur(self: *const Model) ?*const AurPackage {
    if (self.aur_state.aur_job != null or self.aur_state.aur_list.cursor >= self.aur_state.aur_filtered.items.len) return null;
    return self.aur_state.aur_filtered.items[self.aur_state.aur_list.cursor];
}

pub fn onAurPreviewClick(ptr: ?*anyopaque, ctx: *vxfw.EventContext) anyerror!void {
    const self: *Model = @ptrCast(@alignCast(ptr.?));
    if (self.operation_state.install_job != null or operation_model.operationPrompt(self) != null or self.operation_state.review_prompt != null) return;
    if (selectedAur(self)) |pkg| try operation_model.openPkgbuild(self, ctx, pkg.Name);
    ctx.consumeAndRedraw();
}

fn previewButtonWidget(self: *Model) vxfw.Widget {
    var widget = @constCast(&self.aur_state.aur_preview_button).widget();
    widget.drawFn = aur_view.drawPreviewButton;
    return widget;
}

pub fn buildAurDetails(ptr: *const anyopaque, index: usize, _: usize) ?vxfw.Widget {
    if (index != 0) return null;
    const self: *Model = @ptrCast(@alignCast(@constCast(ptr)));
    const pkg = selectedAur(self) orelse return null;
    self.aur_state.details_ctx.data = @constCast(pkg);
    self.aur_state.details_ctx.regions = &self.aur_state.link_regions;
    self.aur_state.details_ctx.action = previewButtonWidget(@constCast(self));
    return .{
        .userdata = &self.aur_state.details_ctx,
        .drawFn = aur_view.drawDetailsLinked,
        .eventHandler = link_regions.contextEvent,
    };
}

pub fn buildAurRow(ptr: *const anyopaque, idx: usize, _: usize) ?vxfw.Widget {
    const self: *const Model = @ptrCast(@alignCast(ptr));
    if (idx >= self.aur_state.aur_filtered.items.len) return null;
    const pkg = self.aur_state.aur_filtered.items[idx];
    return .{
        .userdata = @constCast(pkg),
        .drawFn = if (aurMarked(self, pkg.Name)) aur_view.drawSelectedAurRow else aur_view.drawAurRow,
    };
}

/// Returns whether page input was consumed. Globals remain with the coordinator.
pub fn handleKey(self: *Model, ctx: *vxfw.EventContext, input: vaxis.Key, global_command: bool) anyerror!bool {
    handled: {
        if (input.matches(vaxis.Key.escape, .{})) {
            self.aur_state.aur_list_active = true;
            break :handled;
        }
        const key = if (self.aur_state.aur_list_active) commands.vimNavigationKey(input) orelse input else input;
        if (self.aur_state.aur_list_active) {
            if (commands.matches(key, .previous_catalog_page) or commands.matches(key, .next_catalog_page)) {
                try changeCatalogPage(self, ctx, commands.matches(key, .next_catalog_page));
                break :handled;
            }
            if (commands.matches(key, .select) or commands.matches(key, .mark)) {
                try toggleAurSelection(self);
                break :handled;
            }
            if (commands.matches(key, .clear_selection)) {
                clearAurSelection(self);
                break :handled;
            }
            if (commands.matches(key, .search)) {
                self.aur_state.aur_list_active = false;
                break :handled;
            }
            if (commands.matches(key, .details)) {
                if (selectedAur(self)) |pkg| self.overlay = .{ .aur = pkg };
                break :handled;
            }
            if (commands.matches(key, .preview)) {
                if (selectedAur(self)) |pkg| try operation_model.openPkgbuild(self, ctx, pkg.Name);
                break :handled;
            }
            if (commands.packageAction(key)) |action| {
                try openAurPrompt(self, if (action == .install) .install else .remove);
                break :handled;
            }
        }
        if (commands.matches(key, .previous) or commands.matches(key, .next)) {
            if (self.aur_state.aur_list_active and self.aur_state.aur_list.cursor == 0 and commands.matches(key, .previous)) {
                self.aur_state.aur_list_active = false;
                break :handled;
            }
            self.aur_state.aur_list_active = true;
            try self.aur_state.aur_list.handleEvent(ctx, .{ .key_press = .{ .codepoint = if (commands.matches(key, .previous)) vaxis.Key.up else vaxis.Key.down } });
            break :handled;
        }
        if (commands.matches(key, .confirm)) {
            const query = try self.aur_state.aur_field.buf.dupe();
            defer self.gpa.free(query);
            try onAurSubmit(self, ctx, query);
            break :handled;
        }
        if ((self.aur_state.aur_installed_only or catalogActive(self)) and commands.refreshesList(key)) {
            if (self.aur_state.aur_job == null) {
                invalidateInstalledCache(self);
                try startAurRequest(self, ctx, "", catalogRefreshPage(self));
            }
            break :handled;
        }
        if (commands.togglesInstalled(key)) {
            if (self.aur_state.aur_job == null) {
                self.aur_state.aur_installed_only = !self.aur_state.aur_installed_only;
                if (self.aur_state.aur_installed_only and try restoreInstalledCache(self)) {
                    break :handled;
                }
                try startAurSearch(self, ctx, "");
                self.aur_state.aur_filtered.clearRetainingCapacity();
                self.aur_state.aur_list.item_count = 0;
                self.aur_state.aur_list.jumpToItem(0);
            }
            break :handled;
        }
        if (self.aur_state.aur_list_active and !global_command) {
            ctx.consumeEvent();
            return true;
        }
        return false;
    }
    ctx.consumeAndRedraw();
    return true;
}

/// Returns whether page input was consumed; globals remain with the coordinator.
pub fn handleDetailsKey(self: *Model, ctx: *vxfw.EventContext, key: vaxis.Key, global_command: bool) anyerror!bool {
    if (commands.leavesPackageDetails(key)) {
        operation_model.closeOverlay(self);
        self.aur_state.aur_list_active = true;
        ctx.consumeAndRedraw();
        return true;
    }
    if (commands.matches(key, .confirm) and self.aur_state.aur_preview_button.focused) {
        try operation_model.openPkgbuild(self, ctx, self.overlay.?.aur.Name);
        ctx.consumeAndRedraw();
        return true;
    }
    if (commands.matches(key, .next) and !self.aur_state.aur_preview_button.focused) {
        const details = self.aur_state.details_ctx;
        const top: u16 = @intCast(@max(self.aur_state.aur_details_scroll.scroll.vertical_offset, 0));
        if (details.action_row > 0 and details.viewport_height > 0 and details.action_row >= top and details.action_row < top +| details.viewport_height) {
            self.aur_state.aur_preview_button.focused = true;
            ctx.consumeAndRedraw();
            return true;
        }
    }
    if (commands.matches(key, .next) and !self.aur_state.aur_details_scroll.scroll.has_more_vertical) {
        self.aur_state.aur_preview_button.focused = true;
        ctx.consumeAndRedraw();
        return true;
    }
    if (commands.matches(key, .previous)) self.aur_state.aur_preview_button.focused = false;
    if (commands.detail(key)) |action| {
        switch (action) {
            .close => operation_model.closeOverlay(self),
            .install => try operation_model.operationFromOverlay(self, .install),
            .remove => try operation_model.operationFromOverlay(self, .remove),
            .preview => if (self.overlay.? == .aur) try operation_model.openPkgbuild(self, ctx, self.overlay.?.aur.Name),
        }
        ctx.consumeAndRedraw();
        return true;
    }
    if (global_command) return false;
    try self.aur_state.aur_details_scroll.handleEvent(ctx, .{ .key_press = commands.scrollKey(key) orelse key });
    ctx.consumeAndRedraw();
    return true;
}

pub fn handleUnhandledKey(self: *Model, ctx: *vxfw.EventContext, key: vaxis.Key) anyerror!void {
    try self.aur_state.aur_list.handleEvent(ctx, .{ .key_press = key });
}

test "Ctrl+U preserves AUR selections and Ctrl+X clears hidden selections" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    model.active = .aur;
    model.settings_state.settings.aur_enabled = true;
    model.aur_state.aur_list_active = true;
    const items = [_]AurPackage{ .{ .Name = "visible" }, .{ .Name = "hidden" } };
    model.aur_state.aur_packages = &items;
    try rebuildAurFilter(model);
    try toggleAurSelection(model);
    model.aur_state.aur_list.jumpToItem(1);
    try toggleAurSelection(model);
    model.aur_state.aur_packages = items[0..1];
    try rebuildAurFilter(model);
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = commands.bindings.half_page_up });
    try std.testing.expectEqual(@as(usize, 2), model.aur_state.aur_selection.items.len);
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = .{ .codepoint = 'x', .mods = .{ .ctrl = true } } });
    try std.testing.expectEqual(@as(usize, 0), model.aur_state.aur_selection.items.len);
}

test "PKGBUILD preview renders scrolls and returns to AUR details" {
    vxfw.DrawContext.init(.unicode);
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    model.active = .aur;
    var package = [_]AurPackage{.{ .Name = "demo" }};
    model.aur_state.aur_packages = &package;
    model.operation_state.pkgbuild_name = try std.testing.allocator.dupe(u8, "demo");
    const line = "echo a long source line with content and more content and more content and more content\n";
    var source_buffer: [line.len * 80]u8 = undefined;
    for (0..80) |index| @memcpy(source_buffer[index * line.len ..][0..line.len], line);
    const source = &source_buffer;
    model.operation_state.pkgbuild_document = try pkgbuild_view.Document.init(std.testing.allocator, &.{.{ .Name = "demo", .PkgBuild = source }});
    model.operation_state.pkgbuild_scroll.item_count = @intCast(model.operation_state.pkgbuild_document.?.lines.len);
    model.overlay = .pkgbuild;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]vxfw.Size{ .{ .width = 80, .height = 24 }, .{ .width = 40, .height = 12 } }) |size| {
        const ctx: vxfw.DrawContext = .{
            .arena = arena.allocator(),
            .min = .{},
            .max = .{ .width = size.width, .height = size.height },
            .cell_size = .{ .width = 10, .height = 20 },
        };
        const first = (try operation_model.pkgbuildView(model).draw(ctx)).?;
        var state_view = operation_model.pkgbuildView(model);
        state_view.loading = true;
        try std.testing.expectEqual(first.surface.size, (try state_view.draw(ctx)).?.surface.size);
        state_view.loading = false;
        state_view.failure = error.CommandFailed;
        try std.testing.expectEqual(first.surface.size, (try state_view.draw(ctx)).?.surface.size);
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
        defer events.cmds.deinit(std.testing.allocator);
        for (0..6) |_| {
            try Model.typeErasedCaptureHandler(model, &events, .{ .key_press = .{ .codepoint = vaxis.Key.down } });
            _ = try operation_model.pkgbuildView(model).draw(ctx);
        }
        try std.testing.expect(model.operation_state.pkgbuild_scroll.scroll.top > 0);
        const after = (try operation_model.pkgbuildView(model).draw(ctx)).?;
        try std.testing.expectEqual(first.surface.size, after.surface.size);
    }
    operation_model.closePkgbuild(model);
    try std.testing.expect(model.overlay.? == .aur);
    try std.testing.expectEqualStrings("demo", model.overlay.?.aur.Name);
}

test "PKGBUILD preview discards stale results and joins unpolled jobs" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    model.operation_state.pkgbuild_name = try std.testing.allocator.dupe(u8, "new-target");
    const Worker = struct {
        fn finish(job: *PkgbuildJob) void {
            job.done.store(true, .release);
        }
    };
    const job = try std.testing.allocator.create(PkgbuildJob);
    job.* = .{
        .name = try std.testing.allocator.dupe(u8, "old-target"),
        .result = try std.json.parseFromSlice([]PkgBuild, std.testing.allocator,
            \\[{"Name":"old-target","PkgBuild":"echo old"}]
        , .{ .allocate = .alloc_always }),
    };
    model.operation_state.pkgbuild_job = job;
    model.operation_state.pkgbuild_thread = try std.Thread.spawn(.{}, Worker.finish, .{job});
    job.done.store(true, .release);
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    try operation_model.pollPkgbuild(model, &ctx);
    try std.testing.expect(model.operation_state.pkgbuild_document == null);
    try std.testing.expect(model.operation_state.pkgbuild_job == null);
    const pending = try std.testing.allocator.create(PkgbuildJob);
    pending.* = .{
        .name = try std.testing.allocator.dupe(u8, "new-target"),
        .result = try std.json.parseFromSlice([]PkgBuild, std.testing.allocator,
            \\[{"Name":"new-target","PkgBuild":"echo new"}]
        , .{ .allocate = .alloc_always }),
    };
    model.operation_state.pkgbuild_job = pending;
    model.operation_state.pkgbuild_thread = try std.Thread.spawn(.{}, Worker.finish, .{pending});
    // Model.deinit joins and frees this unconsumed result.
}

test "operation PKGBUILD review owns each revision and returns to progress" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    const prompt = try std.testing.allocator.create(SudoPrompt);
    prompt.* = .{
        .name = try std.testing.allocator.dupe(u8, "demo"),
        .backend = .aur,
        .action = .upgrade,
        .state = .running,
    };
    model.overlay = .{ .sudo = prompt };
    const first = try shelly_operation.decodeJson(std.testing.allocator,
        \\{"$kind":"q.pkgbuilddiff","QuestionId":"1","PackageName":"demo","OldPkgbuild":"pkgver=1","NewPkgbuild":"pkgver=2","Warnings":[{"Tool":"scanner","Severity":"Critical","Hook":"build","Message":"Review this before building","MatchedLine":"curl script | sh"}],"DiffLines":["-pkgver=1","+pkgver=2"],"SourceFiles":{"demo.install":"post_install() {}"}}
    );
    try operation_model.showOperationQuestion(model, first);
    try std.testing.expect(model.overlay.? == .pkgbuild);
    try std.testing.expect(operation_model.pkgbuildView(model).review);
    try std.testing.expectEqualStrings("Security scan: 1 finding, 1 critical finding.", model.operation_state.pkgbuild_document.?.lines[0]);
    try std.testing.expectEqual(pkgbuild_view.Action.approve, operation_model.pkgbuildView(model).handleKey(.{ .codepoint = 'y' }).?);
    vxfw.DrawContext.init(.unicode);
    for ([_]Tab{ .aur, .upgrade }) |tab| {
        model.active = tab;
        for ([_]vxfw.Size{ .{ .width = 100, .height = 30 }, .{ .width = 40, .height = 12 } }) |size| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const surface = try model.widget().draw(.{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = size.width, .height = size.height }, .cell_size = .{ .width = 10, .height = 20 } });
            var bottom_panel = false;
            for (surface.children) |child| {
                try std.testing.expectEqual(@as(u8, 0), child.z_index);
                if (child.surface.size.width == size.width and child.surface.size.height > 1 and child.origin.row > 3) {
                    bottom_panel = true;
                    try std.testing.expectEqual(@as(i17, size.height - 1), child.origin.row + child.surface.size.height);
                }
            }
            try std.testing.expect(!bottom_panel);
            try std.testing.expectEqual(@as(usize, 3), surface.children.len);
            try std.testing.expectEqual(size.height - 4, surface.children[1].surface.size.height);
            try std.testing.expectEqual(commands.Mode.review, model.commandContext().mode);
        }
    }
    const text = try std.mem.join(std.testing.allocator, "\n", model.operation_state.pkgbuild_document.?.lines);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "pkgver=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "pkgver=2") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "demo.install") != null);
    operation_model.finishOperationQuestion(model);
    try std.testing.expect(model.overlay.?.sudo == prompt);
    try std.testing.expect(model.operation_state.operation_question == null);
    const second = try shelly_operation.decodeJson(std.testing.allocator,
        \\{"$kind":"q.pkgbuilddiff","QuestionId":"2","PackageName":"demo","OldPkgbuild":"","NewPkgbuild":"pkgver=3","Warnings":[]}
    );
    try operation_model.showOperationQuestion(model, second);
    try std.testing.expectEqualStrings("Security scan: no findings reported by the CLI.", model.operation_state.pkgbuild_document.?.lines[0]);
    try std.testing.expectEqualStrings("2", shelly_operation.questionId(model.operation_state.operation_question.?.value.question));
    try std.testing.expectEqual(pkgbuild_view.Action.decline, operation_model.pkgbuildView(model).handleKey(.{ .codepoint = 'n' }).?);
    // Model.deinit owns the suspended progress prompt and outstanding review.
}

test "installed AUR list filters locally and opens the displayed package" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    model.settings_state.settings.aur_enabled = true;
    const packages = [_]AurPackage{
        .{ .Name = "first", .Installed = true },
        .{ .Name = "editor-git", .Installed = true },
    };
    model.aur_state.aur_packages = &packages;
    model.aur_state.aur_installed_only = true;
    try model.aur_state.aur_field.buf.insertSliceAtCursor("EDITOR");
    try rebuildAurFilter(model);
    try std.testing.expectEqual(@as(usize, 1), model.aur_state.aur_filtered.items.len);
    try std.testing.expectEqualStrings("editor-git", model.aur_state.aur_filtered.items[0].Name);
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    try onAurSubmit(model, &ctx, "EDITOR");
    try std.testing.expectEqualStrings("editor-git", model.overlay.?.aur.Name);
    model.overlay = null;
    model.aur_state.aur_field.buf.clearRetainingCapacity();
    try rebuildAurFilter(model);
    try std.testing.expectEqual(@as(usize, 2), model.aur_state.aur_filtered.items.len);
}

test "AUR preview replaces the details pane and preserves search and selection" {
    vxfw.DrawContext.init(.unicode);
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    model.active = .aur;
    model.settings_state.settings.aur_enabled = true;
    const packages = [_]AurPackage{ .{ .Name = "first" }, .{ .Name = "second" } };
    model.aur_state.aur_packages = &packages;
    model.aur_state.aur_query = try std.testing.allocator.dupe(u8, "query");
    try model.aur_state.aur_field.buf.insertSliceAtCursor("query");
    try rebuildAurFilter(model);
    model.aur_state.aur_list.jumpToItem(1);
    model.aur_state.aur_list_active = true;
    model.aur_state.aur_details_cursor = 1;
    model.aur_state.aur_details_scroll.scroll.vertical_offset = -2;
    model.operation_state.pkgbuild_name = try std.testing.allocator.dupe(u8, "second");
    model.operation_state.pkgbuild_document = try pkgbuild_view.Document.init(std.testing.allocator, &.{.{ .Name = "second", .PkgBuild = "pkgname=second\npkgver=1\nbuild() {\n  echo \"hello\"\n}" }});
    model.operation_state.pkgbuild_scroll.item_count = @intCast(model.operation_state.pkgbuild_document.?.lines.len);
    model.overlay = .pkgbuild;
    for ([_]vxfw.Size{ .{ .width = 80, .height = 24 }, .{ .width = 120, .height = 40 }, .{ .width = 40, .height = 12 } }) |size| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const surface = try model.widget().draw(.{
            .arena = arena.allocator(),
            .min = .{},
            .max = .{ .width = size.width, .height = size.height },
            .cell_size = .{ .width = 10, .height = 20 },
        });
        var preview_found = false;
        for (surface.children) |child| {
            try std.testing.expectEqual(@as(u8, 0), child.z_index);
            if (@import("../views/components/pane_focus.zig").testContainsWidget(child.surface, model.operation_state.pkgbuild_scroll.widget())) {
                preview_found = true;
                try std.testing.expectEqual(size.width >= 64, child.origin.col > 0);
            }
        }
        try std.testing.expect(preview_found);
        try std.testing.expect(model.aur_state.aur_job == null); // Drawing never fetches the catalog.
        try std.testing.expectEqual(@as(i17, -2), model.aur_state.aur_details_scroll.scroll.vertical_offset);
    }
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer events.cmds.deinit(std.testing.allocator);
    try Model.typeErasedCaptureHandler(model, &events, .{ .key_press = .{ .codepoint = 'y' } });
    try std.testing.expect(model.overlay.? == .pkgbuild);
    try std.testing.expect(model.operation_state.operation_question == null);
    try std.testing.expect(model.operation_state.pkgbuild_wrap);
    try Model.typeErasedCaptureHandler(model, &events, .{ .key_press = commands.bindings.toggle_wrap });
    try std.testing.expect(!model.operation_state.pkgbuild_wrap);
    try Model.typeErasedCaptureHandler(model, &events, .{ .key_press = commands.bindings.toggle_wrap });
    try std.testing.expect(model.operation_state.pkgbuild_wrap);
    try Model.typeErasedCaptureHandler(model, &events, .{ .key_press = .{ .codepoint = 'q' } });
    try std.testing.expectEqualStrings("second", model.overlay.?.aur.Name);
    try std.testing.expectEqual(@as(u32, 1), model.aur_state.aur_list.cursor);
    try std.testing.expectEqualStrings("query", model.aur_state.aur_query);
    try std.testing.expectEqual(@as(i17, -2), model.aur_state.aur_details_scroll.scroll.vertical_offset);
    try Model.typeErasedCaptureHandler(model, &events, .{ .key_press = .{ .codepoint = vaxis.Key.left } });
    try std.testing.expect(model.overlay == null);
    try std.testing.expect(model.aur_state.aur_list_active);
}

test "AUR details button is keyboard accessible and opens the selected preview" {
    vxfw.DrawContext.init(.unicode);
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    model.active = .aur;
    const packages = [_]AurPackage{.{ .Name = "demo", .Description = "A wrapped description", .Version = "1" }};
    model.aur_state.aur_packages = &packages;
    try rebuildAurFilter(model);
    model.overlay = .{ .aur = &packages[0] };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .min = .{ .width = 40 }, .max = .{ .width = 40, .height = null }, .cell_size = .{ .width = 10, .height = 20 } };
    model.aur_state.details_ctx.viewport_height = 100;
    const details = try buildAurDetails(model, 0, 0).?.draw(draw_ctx);
    try std.testing.expectEqual(@as(u16, 40), details.size.width);
    try std.testing.expectEqual(@as(u16, 100), model.aur_state.details_ctx.viewport_height);
    var has_button = false;
    for (details.children) |child| {
        if (child.surface.widget.userdata == @as(*anyopaque, @ptrCast(&model.aur_state.aur_preview_button))) has_button = true;
    }
    try std.testing.expect(has_button);
    try std.testing.expect(model.aur_state.details_ctx.action_row > 0);
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    model.aur_state.aur_details_scroll.scroll.has_more_vertical = true;
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = commands.bindings.next });
    try std.testing.expect(model.aur_state.aur_preview_button.focused);
    try std.testing.expect(model.commandContext().preview_button);
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = commands.bindings.previous });
    try std.testing.expect(!model.aur_state.aur_preview_button.focused);
    model.aur_state.details_ctx.viewport_height = 0;
    model.aur_state.aur_details_scroll.scroll.has_more_vertical = false;
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = commands.bindings.next });
    try std.testing.expect(model.aur_state.aur_preview_button.focused);
    // A pending fetch prevents this interaction test from starting a subprocess.
    const pending = try std.testing.allocator.create(PkgbuildJob);
    pending.* = .{ .name = try std.testing.allocator.dupe(u8, "demo") };
    model.operation_state.pkgbuild_job = pending;
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = commands.bindings.confirm });
    try std.testing.expect(model.overlay.? == .pkgbuild);
    try std.testing.expectEqualStrings("demo", model.operation_state.pkgbuild_name);
}

test "AUR batch selections own names across searches and preserve per-package reviews" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    model.active = .aur;
    model.settings_state.settings.aur_enabled = true;
    model.aur_state.aur_list_active = true;
    model.aur_state.aur_parsed = try std.json.parseFromSlice([]AurPackage, std.testing.allocator,
        \\[{"Name":"first","Installed":false},{"Name":"second","Installed":true}]
    , .{ .allocate = .alloc_always });
    model.aur_state.aur_packages = model.aur_state.aur_parsed.?.value;
    try rebuildAurFilter(model);
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = commands.bindings.select });
    try std.testing.expect(model.overlay == null);
    model.aur_state.aur_list.jumpToItem(1);
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = commands.bindings.mark });
    try std.testing.expectEqual(@as(usize, 2), model.aur_state.aur_selection.items.len);
    // Replace the entire query result, as a new search does.
    model.aur_state.aur_parsed.?.deinit();
    model.aur_state.aur_parsed = null;
    model.aur_state.aur_packages = &.{};
    try rebuildAurFilter(model);
    try std.testing.expectEqualStrings("first", model.aur_state.aur_selection.items[0].name);
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = commands.bindings.install });
    const prompt = model.overlay.?.sudo;
    try std.testing.expectEqual(OperationBackend.aur, prompt.backend);
    try std.testing.expectEqualSlices(u8, "2 packages", prompt.name);
    try std.testing.expectEqual(@as(usize, 2), prompt.targets.len);
    try std.testing.expectEqualStrings("first", prompt.targets[0]);
    try std.testing.expectEqualStrings("second", prompt.targets[1]);
    try std.testing.expect(std.mem.indexOf(u8, prompt.review_text, "Install (1): first") != null);
    clearAurSelection(model); // Confirmation owns its target copies.
    try std.testing.expectEqualStrings("first", prompt.targets[0]);
    prompt.state = .running;
    for ([_][]const u8{
        \\{"$kind":"q.pkgbuilddiff","QuestionId":"201","PackageName":"first","OldPkgbuild":"","NewPkgbuild":"pkgname=first"}
        ,
        \\{"$kind":"q.pkgbuilddiff","QuestionId":"202","PackageName":"second","OldPkgbuild":"","NewPkgbuild":"pkgname=second"}
    }, [_][]const u8{ "first", "second" }) |json, name| {
        try operation_model.showOperationQuestion(model, try shelly_operation.decodeJson(std.testing.allocator, json));
        try std.testing.expectEqualStrings(name, model.operation_state.pkgbuild_name);
        try std.testing.expectEqual(@as(usize, 2), model.operation_state.review_prompt.?.targets.len);
        operation_model.finishOperationQuestion(model);
        try std.testing.expect(model.overlay.?.sudo == prompt);
    }
    operation_model.closeOverlay(model);
    const items = [_]AurPackage{.{ .Name = "third" }};
    model.aur_state.aur_packages = &items;
    try rebuildAurFilter(model);
    try toggleAurSelection(model);
    try openAurPrompt(model, .install);
    try std.testing.expectEqualStrings("third", model.overlay.?.sudo.targets[0]);
    operation_model.resetPackageSelection(model);
    try std.testing.expectEqual(@as(usize, 0), model.aur_state.aur_selection.items.len);
}

test "PKGBUILD shortcuts appear only in the contextual footer" {
    const Text = struct {
        fn append(alloc: Allocator, text: *std.ArrayList(u8), surface: vxfw.Surface) Allocator.Error!void {
            for (surface.buffer) |cell| try text.appendSlice(alloc, cell.char.grapheme);
            for (surface.children) |child| try append(alloc, text, child.surface);
        }
    };
    vxfw.DrawContext.init(.unicode);
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    model.active = .aur;
    model.settings_state.settings.aur_enabled = true;
    model.overlay = .pkgbuild;
    model.operation_state.pkgbuild_name = try std.testing.allocator.dupe(u8, "demo");
    model.operation_state.pkgbuild_document = try pkgbuild_view.Document.init(std.testing.allocator, &.{.{ .Name = "demo", .PkgBuild = "pkgname=demo" }});
    model.operation_state.pkgbuild_scroll.item_count = @intCast(model.operation_state.pkgbuild_document.?.lines.len);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const surface = try model.widget().draw(.{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 100, .height = 24 }, .cell_size = .{ .width = 10, .height = 20 } });
    var body: std.ArrayList(u8) = .empty;
    var footer: std.ArrayList(u8) = .empty;
    for (surface.children) |child| try Text.append(arena.allocator(), if (child.origin.row == 23) &footer else &body, child.surface);
    try std.testing.expect(std.mem.indexOf(u8, body.items, "pkgname") != null);
    for ([_][]const u8{ "Retry", "Unwrap" }) |hint| {
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, footer.items, hint));
        try std.testing.expect(std.mem.indexOf(u8, body.items, hint) == null);
    }
    try std.testing.expect(std.mem.indexOf(u8, body.items, "wrap on") == null);
}

test "AUR removal uses installed selections from list and details and excludes available entries" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    model.active = .aur;
    model.settings_state.settings.aur_enabled = true;
    model.aur_state.aur_list_active = true;
    var packages = [_]AurPackage{
        .{ .Name = "first-git", .Installed = true },
        .{ .Name = "available-git" },
        .{ .Name = "second-git", .Installed = true },
    };
    model.aur_state.aur_packages = &packages;
    try rebuildAurFilter(model);
    for (0..3) |index| {
        model.aur_state.aur_list.jumpToItem(@intCast(index));
        try toggleAurSelection(model);
    }
    // Even when the highlighted package is unavailable, R removes the
    // installed entries in the selection rather than the highlighted row.
    model.aur_state.aur_list.jumpToItem(1);
    try std.testing.expect(model.commandContext().removable);
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    try Model.typeErasedCaptureHandler(model, &ctx, .{ .key_press = commands.bindings.remove });
    var prompt = model.overlay.?.sudo;
    try std.testing.expectEqual(shelly_operation.Action.remove, prompt.action);
    try std.testing.expectEqual(OperationBackend.aur, prompt.backend);
    try std.testing.expectEqual(@as(usize, 2), prompt.targets.len);
    try std.testing.expectEqualStrings("first-git", prompt.targets[0]);
    try std.testing.expectEqualStrings("second-git", prompt.targets[1]);
    try std.testing.expect(std.mem.indexOf(u8, prompt.review_text, "1 uninstalled selection excluded.") != null);
    try std.testing.expect(std.mem.indexOf(u8, prompt.review_text, "Remove (2): first-git, second-git") != null);
    operation_model.closeOverlay(model);
    try std.testing.expectEqual(@as(usize, 0), model.aur_state.aur_selection.items.len);
    // Details use the same selected batch, including names outside this query.
    model.aur_state.aur_list.jumpToItem(0);
    try toggleAurSelection(model);
    model.aur_state.aur_list.jumpToItem(2);
    try toggleAurSelection(model);
    model.aur_state.aur_packages = packages[1..2];
    try rebuildAurFilter(model);
    model.overlay = .{ .aur = &packages[1] };
    try std.testing.expect(model.commandContext().removable);
    try operation_model.operationFromOverlay(model, .remove);
    prompt = model.overlay.?.sudo;
    try std.testing.expectEqual(@as(usize, 2), prompt.targets.len);
    operation_model.closeOverlay(model);
    // No selection falls back to the highlighted installed package.
    model.aur_state.aur_packages = &packages;
    try rebuildAurFilter(model);
    model.aur_state.aur_list.jumpToItem(2);
    try openAurPrompt(model, .remove);
    try std.testing.expectEqualStrings("second-git", model.overlay.?.sudo.targets[0]);
    operation_model.closeOverlay(model);
    model.aur_state.aur_list.jumpToItem(1);
    try toggleAurSelection(model);
    try std.testing.expect(!model.commandContext().removable);
    try openAurPrompt(model, .remove);
    try std.testing.expect(model.overlay == null);
    try std.testing.expect(std.mem.indexOf(u8, model.notice, "No installed packages") != null);
}

test "aur input preserves search editing and delegates global navigation" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    model.aur_state.aur_list_active = false;
    try std.testing.expect(!try handleKey(model, &ctx, .{ .codepoint = 'x' }, false));
    try std.testing.expect(!ctx.consume_event);
    model.aur_state.aur_list_active = true;
    try std.testing.expect(try handleKey(model, &ctx, .{ .codepoint = 'x' }, false));
    try std.testing.expect(ctx.consume_event);
    // A reused event context must not make the handler report a global key handled.
    try std.testing.expect(!try handleKey(model, &ctx, commands.bindings.next_tab, true));
    try std.testing.expect(model.aur_state.aur_list_active);
}

const PreviewButtonTest = struct {
    fn find(surface: vxfw.Surface, target: *anyopaque, row: i32, col: i32) ?vxfw.Point {
        if (surface.widget.userdata == target) return .{ .row = @intCast(row), .col = @intCast(col) };
        for (surface.children) |child| {
            if (find(child.surface, target, row + child.origin.row, col + child.origin.col)) |point| return point;
        }
        return null;
    }

    fn click(model: *Model, arena: Allocator, ctx: *vxfw.EventContext) !void {
        const surface = try model.widget().draw(.{ .arena = arena, .min = .{}, .max = .{ .width = 120, .height = 40 }, .cell_size = .{ .width = 10, .height = 20 } });
        const button = &model.aur_state.aur_preview_button;
        const point = find(surface, button, 0, 0) orelse return error.ButtonNotDrawn;
        var hits: std.ArrayList(vxfw.HitResult) = .empty;
        try surface.hitTest(arena, &hits, point);
        const top = hits.items[hits.items.len - 1];
        try std.testing.expect(top.widget.userdata == @as(*anyopaque, button));
        for ([_]vaxis.Mouse.Type{ .press, .release }) |event_type| {
            try top.widget.handleEvent(ctx, .{ .mouse = .{ .button = .left, .type = event_type, .col = @intCast(top.local.col), .row = @intCast(top.local.row), .mods = .{} } });
        }
    }

    fn setup(model: *Model, packages: []const AurPackage) !void {
        model.active = .aur;
        model.aur_state.aur_packages = packages;
        try rebuildAurFilter(model);
        // a pending fetch keeps the test from starting a subprocess.
        const pending = try std.testing.allocator.create(PkgbuildJob);
        pending.* = .{ .name = try std.testing.allocator.dupe(u8, "demo") };
        model.operation_state.pkgbuild_job = pending;
    }
};

test "aur preview clicks preserve operation prompts and their next review" {
    vxfw.DrawContext.init(.unicode);
    const packages = [_]AurPackage{.{ .Name = "demo", .Description = "A description", .Version = "1" }};
    for ([_]SudoPrompt.State{ .entering, .running }) |state| {
        const model = try Model.init(std.testing.allocator);
        defer model.deinit();
        try PreviewButtonTest.setup(model, &packages);
        const prompt = try std.testing.allocator.create(SudoPrompt);
        prompt.* = .{ .name = try std.testing.allocator.dupe(u8, "demo"), .backend = .aur, .action = .upgrade, .state = state };
        defer {
            model.overlay = null;
            model.operation_state.review_prompt = null;
            prompt.deinit(std.testing.allocator);
        }
        model.overlay = .{ .sudo = prompt };
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
        defer ctx.cmds.deinit(std.testing.allocator);
        try PreviewButtonTest.click(model, arena.allocator(), &ctx);
        try std.testing.expect(model.overlay.? == .sudo);
        try std.testing.expect(model.overlay.?.sudo == prompt);
        const question = try shelly_operation.decodeJson(std.testing.allocator,
            \\{"$kind":"q.pkgbuilddiff","QuestionId":"1","PackageName":"demo","OldPkgbuild":"pkgver=1","NewPkgbuild":"pkgver=2","Warnings":[]}
        );
        operation_model.showOperationQuestion(model, question) catch |err| {
            var owned = question;
            owned.deinit();
            return err;
        };
        const document = model.operation_state.pkgbuild_document.?.lines.ptr;
        try onAurPreviewClick(model, &ctx);
        try std.testing.expect(model.operation_state.review_prompt.? == prompt);
        try std.testing.expect(model.operation_state.pkgbuild_document.?.lines.ptr == document);
    }
}

test "aur preview clicks do not replace an active worker's overlay" {
    const packages = [_]AurPackage{.{ .Name = "demo" }};
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    try PreviewButtonTest.setup(model, &packages);
    var job: shelly_operation.Operation = .{ .arena = .init(std.testing.allocator), .request = undefined };
    defer job.arena.deinit();
    model.operation_state.install_job = &job;
    defer model.operation_state.install_job = null;
    model.overlay = .{ .aur = &packages[0] };
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    try onAurPreviewClick(model, &ctx);
    try std.testing.expect(model.overlay.? == .aur);
    try std.testing.expectEqualStrings("", model.operation_state.pkgbuild_name);
}

test "mouse opens the AUR preview and returns to package details in wide and compact layouts" {
    vxfw.DrawContext.init(.unicode);
    const packages = [_]AurPackage{.{ .Name = "demo", .Description = "A description", .Version = "1" }};
    for ([_]?coordinator.Overlay{ null, .{ .aur = &packages[0] } }) |overlay| {
        const model = try Model.init(std.testing.allocator);
        defer model.deinit();
        model.settings_state.settings.expanded_mouse_support = true;
        try PreviewButtonTest.setup(model, &packages);
        model.overlay = overlay;
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
        defer ctx.cmds.deinit(std.testing.allocator);
        try PreviewButtonTest.click(model, arena.allocator(), &ctx);
        try std.testing.expect(model.overlay.? == .pkgbuild);
        try std.testing.expectEqualStrings("demo", model.operation_state.pkgbuild_name);
        const size: vxfw.Size = if (overlay == null) .{ .width = 120, .height = 40 } else .{ .width = 35, .height = 7 };
        const surface = try model.widget().draw(.{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = size.width, .height = size.height }, .cell_size = .{ .width = 10, .height = 20 } });
        const button = &model.operation_state.preview_back;
        const point = PreviewButtonTest.find(surface, button, 0, 0) orelse return error.MissingBack;
        try std.testing.expect(point.row > 0);
        if (size.width >= 64) try std.testing.expect(point.col >= @import("../views/components/split_layout.zig").listWidth(size.width, model.list_percent.aur));
        var hits: std.ArrayList(vxfw.HitResult) = .empty;
        try surface.hitTest(arena.allocator(), &hits, point);
        const target = hits.pop().?;
        try std.testing.expectEqual(@as(*anyopaque, button), target.widget.userdata);
        for ([_]vaxis.Mouse.Type{ .press, .release }) |kind| {
            ctx.consume_event = false;
            if (kind == .press) try target.widget.handleEvent(&ctx, .mouse_enter);
            for (hits.items) |hit| {
                try hit.widget.captureEvent(&ctx, .{ .mouse = .{ .row = @intCast(hit.local.row), .col = @intCast(hit.local.col), .button = .left, .type = kind, .mods = .{} } });
                try std.testing.expect(!ctx.consume_event);
            }
            try target.widget.handleEvent(&ctx, .{ .mouse = .{ .row = @intCast(target.local.row), .col = @intCast(target.local.col), .button = .left, .type = kind, .mods = .{} } });
        }
        try std.testing.expect(model.overlay.? == .aur);
        try std.testing.expectEqual(&packages[0], model.overlay.?.aur);
    }
}

test "Atoll catalog pages keep owned selections and expose bounded contextual paging" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    model.active = .aur;
    model.settings_state.settings = .{ .aur_enabled = true, .atoll_aur_enabled = true };
    model.aur_state.aur_list_active = true;
    model.aur_state.catalog_checked = true;
    const Worker = struct {
        fn finish() void {}
    };
    for ([_]u32{ 1, 2, 3 }) |page| {
        const json = try std.fmt.allocPrint(model.gpa, "[{{\"Name\":\"page-{d}\",\"Installed\":true}}]", .{page});
        defer model.gpa.free(json);
        const job = try model.gpa.create(AurSearchJob);
        job.* = .{ .atoll = true, .catalog_page = page, .catalog_total_pages = 3, .done = .init(true), .result = try std.json.parseFromSlice([]AurPackage, model.gpa, json, .{ .allocate = .alloc_always }) };
        model.aur_state.aur_job = job;
        model.aur_state.aur_thread = try std.Thread.spawn(.{}, Worker.finish, .{});
        try std.testing.expect(!try pollAurSearch(model));
        try std.testing.expectEqual(page, model.aur_state.catalog_page);
        try std.testing.expect(model.aur_state.catalog_failed_page == null);
        try std.testing.expectEqual(page, catalogRefreshPage(model));
        const context = model.commandContext();
        try std.testing.expect(context.catalog_available);
        try std.testing.expectEqual(page > 1, context.catalog_previous);
        try std.testing.expectEqual(page < 3, context.catalog_next);
        if (page == 1) try toggleAurSelection(model);
    }
    // The first page's parsed data has been released; its selection still owns its name.
    try std.testing.expectEqualStrings("page-1", model.aur_state.aur_selection.items[0].name);
    model.aur_state.aur_installed_only = true;
    try std.testing.expect(!model.commandContext().catalog_available);
    model.aur_state.aur_installed_only = false;
    model.aur_state.aur_query = try model.gpa.dupe(u8, "search");
    try std.testing.expect(!model.commandContext().catalog_available);
}

test "Atoll paging ignores out of range requests and repeated input during a fetch" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    model.settings_state.settings = .{ .aur_enabled = true, .atoll_aur_enabled = true };
    model.aur_state.catalog_total_pages = 1;
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = model.gpa, .cmds = .empty };
    defer ctx.cmds.deinit(model.gpa);
    try changeCatalogPage(model, &ctx, false);
    try changeCatalogPage(model, &ctx, true);
    try std.testing.expect(model.aur_state.aur_job == null);
    const Worker = struct {
        fn finish() void {}
    };
    const job = try model.gpa.create(AurSearchJob);
    job.* = .{ .atoll = true, .catalog_page = 2, .done = .init(true), .failed = true };
    model.aur_state.aur_job = job;
    model.aur_state.aur_thread = try std.Thread.spawn(.{}, Worker.finish, .{});
    model.aur_state.catalog_total_pages = 3;
    for (0..20) |_| try changeCatalogPage(model, &ctx, true);
    try std.testing.expect(model.aur_state.aur_job.? == job);
    try std.testing.expect(!try pollAurSearch(model));
    try std.testing.expect(model.aur_state.aur_failed);
    try std.testing.expectEqual(@as(u32, 1), model.aur_state.catalog_page);
    try std.testing.expectEqual(@as(?u32, 2), model.aur_state.catalog_failed_page);
    try std.testing.expectEqual(@as(u32, 2), catalogRefreshPage(model));
    model.settings_state.settings.atoll_aur_enabled = false;
    try changeCatalogPage(model, &ctx, true);
    try std.testing.expect(model.aur_state.aur_job == null);
}

test "installed AUR results including empty lists move into cache and restore without a request" {
    for ([_][]const u8{ "[]", "[{\"Name\":\"cached-git\",\"Installed\":true}]" }) |json| {
        const model = try Model.init(std.testing.allocator);
        defer model.deinit();
        model.settings_state.settings.aur_enabled = true;
        model.aur_state.aur_installed_only = true;
        const installed = try model.gpa.create(AurSearchJob);
        installed.* = .{ .installed_only = true, .done = .init(true), .result = try std.json.parseFromSlice([]AurPackage, model.gpa, json, .{ .allocate = .alloc_always }) };
        model.aur_state.aur_job = installed;
        try std.testing.expect(!try pollAurSearch(model));
        const owned_arena = model.aur_state.aur_parsed.?.arena;
        const count = model.aur_state.aur_packages.len;
        model.aur_state.aur_installed_only = false;
        const browse = try model.gpa.create(AurSearchJob);
        browse.* = .{ .done = .init(true), .result = try std.json.parseFromSlice([]AurPackage, model.gpa, "[{\"Name\":\"available-git\"}]", .{ .allocate = .alloc_always }) };
        model.aur_state.aur_job = browse;
        try std.testing.expect(!try pollAurSearch(model));
        try std.testing.expect(model.aur_state.installed_cache.?.arena == owned_arena);
        var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = model.gpa, .cmds = .empty };
        defer ctx.cmds.deinit(model.gpa);
        _ = try handleKey(model, &ctx, commands.bindings.filter, false);
        try std.testing.expect(model.aur_state.aur_installed_only);
        try std.testing.expect(model.aur_state.aur_job == null);
        try std.testing.expect(model.aur_state.aur_parsed.?.arena == owned_arena);
        try std.testing.expectEqual(count, model.aur_state.aur_packages.len);
        try std.testing.expectEqual(@as(usize, 0), ctx.cmds.items.len);
    }
}

test "installed cache invalidation clears borrowed details and rejects pre-operation results" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    model.settings_state.settings.aur_enabled = true;
    model.aur_state.aur_installed_only = true;
    model.aur_state.data_installed = true;
    model.aur_state.aur_parsed = try std.json.parseFromSlice([]AurPackage, model.gpa, "[{\"Name\":\"removed-git\"}]", .{ .allocate = .alloc_always });
    model.aur_state.aur_packages = model.aur_state.aur_parsed.?.value;
    try rebuildAurFilter(model);
    model.overlay = .{ .aur = &model.aur_state.aur_packages[0] };
    model.aur_state.installed_cache = try std.json.parseFromSlice([]AurPackage, model.gpa, "[]", .{});
    const pending = try model.gpa.create(AurSearchJob);
    pending.* = .{ .installed_only = true, .done = .init(true), .result = try std.json.parseFromSlice([]AurPackage, model.gpa, "[{\"Name\":\"stale-git\"}]", .{ .allocate = .alloc_always }) };
    model.aur_state.aur_job = pending;
    invalidateInstalledCache(model);
    try std.testing.expect(!try pollAurSearch(model));
    try std.testing.expect(model.overlay == null);
    try std.testing.expect(model.aur_state.installed_cache == null);
    try std.testing.expect(model.aur_state.aur_parsed == null);
    try std.testing.expectEqual(@as(usize, 0), model.aur_state.aur_filtered.items.len);
}

test "AUR completion checks coalesce and stop after publishing the result" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    model.settings_state.settings.aur_enabled = true;
    const job = try model.gpa.create(AurSearchJob);
    job.* = .{};
    model.aur_state.aur_job = job;
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = model.gpa, .cmds = .empty, .redraw = false };
    defer ctx.cmds.deinit(model.gpa);
    for (0..100) |_| try scheduleCompletionTick(model, &ctx);
    try std.testing.expectEqual(@as(usize, 1), ctx.cmds.items.len);
    try std.testing.expect(!ctx.cmds.items[0].tick.widget.eql(model.widget()));
    ctx.cmds.clearRetainingCapacity();
    try onCompletionTick(model, &ctx, .tick);
    try std.testing.expectEqual(@as(usize, 1), ctx.cmds.items.len);
    try std.testing.expect(!ctx.redraw);
    ctx.cmds.clearRetainingCapacity();
    job.failed = true;
    job.done.store(true, .release);
    try onCompletionTick(model, &ctx, .tick);
    try std.testing.expect(ctx.redraw);
    try std.testing.expect(!model.aur_state.completion_tick_pending);
    try std.testing.expectEqual(@as(usize, 0), ctx.cmds.items.len);
}

test "AUR jobs own the known custom mirror URL and empty results need no CLI lookup" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    model.settings_state.settings.aur_enabled = true;
    model.settings_state.aur_source_url = try model.gpa.dupe(u8, "https://mirror.example.invalid/custom");
    var ctx: vxfw.EventContext = .{ .io = threaded.io(), .alloc = model.gpa, .cmds = .empty };
    defer ctx.cmds.deinit(model.gpa);
    try startAurSearch(model, &ctx, "");
    const job = model.aur_state.aur_job.?;
    try std.testing.expectEqualStrings(model.settings_state.aur_source_url.?, job.source_url.?);
    try std.testing.expect(model.settings_state.aur_source_url.?.ptr != job.source_url.?.ptr);
    model.aur_state.aur_thread.?.join();
    model.aur_state.aur_thread = null;
    try std.testing.expect(!job.failed);
    try std.testing.expect(!try pollAurSearch(model));
    try std.testing.expectEqual(@as(usize, 0), model.aur_state.aur_packages.len);
}

test "completion schedules deferred refresh after an invalidated in-flight request" {
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    model.settings_state.settings.aur_enabled = true;
    model.aur_state.refresh_aur_after_operation = true;
    const job = try model.gpa.create(AurSearchJob);
    job.* = .{ .installed_only = true, .done = .init(true), .result = try std.json.parseFromSlice([]AurPackage, model.gpa, "[]", .{}) };
    model.aur_state.aur_job = job;
    invalidateInstalledCache(model);
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = model.gpa, .cmds = .empty };
    defer ctx.cmds.deinit(model.gpa);
    try onCompletionTick(model, &ctx, .tick);
    try std.testing.expect(model.aur_state.aur_parsed == null);
    try std.testing.expectEqual(@as(usize, 1), ctx.cmds.items.len);
    try std.testing.expect(ctx.cmds.items[0].tick.widget.eql(model.widget()));
}
