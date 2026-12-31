const pane_focus = @import("components/pane_focus.zig");
const commands = @import("../commands.zig");
const flatpak_view = @import("flatpak_view.zig");
const std = @import("std");
const styles = @import("components/styles.zig");
const Border = @import("components/border.zig");
const help_view = @import("help_view.zig");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Allocator = std.mem.Allocator;
const Model = @import("../model.zig").Model;
const packages_model = @import("../models/packages_model.zig");
const Package = @import("../models/packages.zig").Package;
const Selection = @import("../models/packages.zig").Selection;
const appendDetailList = @import("components/detail_format.zig").appendDetailList;
const diagnostics = @import("diagnostics");
const translations = @import("../services/translations.zig");
const copy = @import("../i18n/copy.zig");
const error_copy = @import("../i18n/error_copy.zig");
const detail_format = @import("components/detail_format.zig");

const selector_min_width: u16 = 21;
const selector_gap: u16 = 12;

fn searchHeight(width: u16, height: u16) u16 {
    return if (width >= 2 and height >= 8) 3 else 1;
}

pub const SplitRows = struct {
    search_row: u16,
    content_row: u16,
    side_by_side: bool,
};

pub fn splitRows(ctx: vxfw.DrawContext, width: u16, height: u16, list_percent: u8, category: []const u8) Allocator.Error!SplitRows {
    const split = width >= 64;
    const left_w: u16 = if (split) @import("components/split_layout.zig").listWidth(width, list_percent) else width;
    const list_width = left_w -| @as(u16, if (split) 1 else 0);
    const search_height = searchHeight(width, height);
    const selector_label = try std.fmt.allocPrint(ctx.arena, "{f} ▾", .{diagnostics.safe(if (category.len == 0) translations._("All categories") else category)});
    const selector_label_width: u16 = @intCast(ctx.stringWidth(selector_label));
    const selector_width: u16 = @min(list_width, @max(selector_min_width, selector_label_width + 2));
    const side_by_side = list_width >= selector_width + selector_gap;
    return .{
        .search_row = if (side_by_side) 1 else 1 + search_height,
        .content_row = 1 + search_height + @as(u16, if (side_by_side) 0 else search_height),
        .side_by_side = side_by_side,
    };
}

/// Borrows display state and widgets owned by the application.
/// Query execution and user-action handling remain in Model.
pub const View = struct {
    list_percent: u8 = 40,
    model: *Model,
    installed_only: bool = false,
    text_field: *vxfw.TextField,
    category_button: *vxfw.Button,
    category_list: *vxfw.ListView,
    category_open: bool,
    category: []const u8,
    details_scroll: *vxfw.ScrollView,
    help: ?*help_view.Panel = null,
    selected: ?*const Package,
    details_active: bool,
    list_active: bool,
    selected_count: usize,
    selected_installed: usize = 0,
    loading: bool,
    load_failed: bool,
    load_failure: ?anyerror = null,
    load_failure_detail: []const u8 = "",
    query: []const u8,
    filtered_count: usize,
    package_count: usize,
    pub fn appendContent(self: View, ctx: vxfw.DrawContext, children: *std.ArrayList(vxfw.SubSurface)) Allocator.Error!void {
        const arena = ctx.arena;
        const max = ctx.max.size();
        if (max.width < 2 or max.height < 3) return;
        const split = max.width >= 64;
        if (!split) if (self.help) |panel| {
            try children.append(arena, .{
                .origin = .{ .row = 1, .col = 0 },
                .surface = try panel.draw(ctx.withConstraints(.{}, .{ .width = max.width, .height = max.height -| 2 })),
            });
            return;
        };
        const left_w: u16 = if (split) @import("components/split_layout.zig").listWidth(max.width, self.list_percent) else max.width;
        const right_w: u16 = if (split) max.width - left_w else max.width;
        const list_width = left_w -| @as(u16, if (split) 1 else 0);
        const search_height = searchHeight(max.width, max.height);
        const selector_label = try std.fmt.allocPrint(arena, "{f} ▾", .{diagnostics.safe(if (self.category.len == 0) translations._("All categories") else self.category)});
        const selector_label_width: u16 = @intCast(ctx.stringWidth(selector_label));
        const selector_width: u16 = @min(list_width, @max(selector_min_width, selector_label_width + 2));
        const selector_border = search_height == 3 and selector_width >= selector_label_width + 2;
        const rows = try splitRows(ctx, max.width, max.height, self.list_percent, self.category);
        const show_details = split or (!self.category_open and self.details_active);
        const search_width: u16 = if (rows.side_by_side) list_width -| selector_width -| 1 else list_width;
        const height = max.height -| (rows.content_row + 1);
        const details_row: u16 = if (split) 1 else rows.content_row;
        const details_height = max.height -| (details_row + 1);
        var search_border: Border = .{
            .child = self.text_field.widget(),
            .focused = !self.list_active and !self.details_active,
        };
        try children.append(arena, .{
            .origin = .{ .row = @intCast(rows.search_row), .col = 0 },
            .surface = if (search_height == 3)
                try search_border.widget().draw(ctx.withConstraints(
                    .{ .width = search_width, .height = search_height },
                    .{ .width = search_width, .height = search_height },
                ))
            else
                try self.text_field.draw(ctx.withConstraints(.{}, .{ .width = search_width, .height = search_height })),
        });
        if (split) try pane_focus.attach(ctx, &children.items[children.items.len - 1].surface, self.model, .packages, .search);
        self.category_button.label = selector_label;
        var button_border: Border = .{ .child = flatpak_view.categoryButtonWidget(self.category_button) };
        const selector_ctx = ctx.withConstraints(.{ .width = selector_width, .height = search_height }, .{ .width = selector_width, .height = search_height });
        try children.append(arena, .{
            .origin = .{ .row = 1, .col = if (rows.side_by_side) @intCast(search_width + 1) else 0 },
            .surface = if (selector_border) try button_border.draw(selector_ctx) else try flatpak_view.categoryButtonWidget(self.category_button).draw(selector_ctx),
        });

        if ((split or !show_details) and height > 0) {
            const message: ?[]const u8 = if (self.loading)
                translations._("Loading packages…")
            else if (self.load_failed)
                try packagesFailureText(arena, self.load_failure, self.load_failure_detail)
            else if (self.filtered_count == 0)
                translations._("No packages match.")
            else
                null;
            var label: vxfw.Text = .{ .text = message orelse "" };
            const content: vxfw.Widget = if (message != null) label.widget() else .{ .userdata = self.model, .drawFn = drawPackageTable };
            const action_height = try @import("components/marked_actions.zig").append(ctx.withConstraints(.{}, .{ .width = list_width, .height = height }), children, rows.content_row, self.model, if (self.loading or self.load_failed) 0 else self.selected_count, self.selected_installed > 0);
            const remaining = height - action_height;
            var border: Border = .{
                .child = content,
                .focused = self.list_active and !self.details_active,
            };
            try children.append(arena, .{
                .origin = .{ .row = @intCast(rows.content_row + action_height), .col = 0 },
                .surface = if (list_width >= 2 and remaining >= 2)
                    try border.widget().draw(ctx.withConstraints(
                        .{ .width = list_width, .height = remaining },
                        .{ .width = list_width, .height = remaining },
                    ))
                else
                    try content.draw(ctx.withConstraints(.{}, .{ .width = list_width, .height = remaining })),
            });
            if (split) try pane_focus.attach(ctx, &children.items[children.items.len - 1].surface, self.model, .packages, .results);
        }

        if (self.help) |panel| {
            try children.append(arena, .{
                .origin = .{ .row = @intCast(details_row), .col = @intCast(left_w) },
                .surface = try panel.draw(ctx.withConstraints(.{}, .{ .width = right_w, .height = details_height })),
            });
            return;
        }

        if (show_details and right_w >= 2 and details_height >= 2) {
            const labels = [_]Border.BorderLabel{.{
                .text = if (self.selected) |pkg|
                    try std.fmt.allocPrint(arena, "{f}", .{diagnostics.safe(pkg.Name)})
                else
                    translations._("Details"),
                .alignment = .top_left,
            }};
            const empty_text = if (self.loading) (if (split) "" else translations._("Loading packages…")) else if (self.load_failed) try packagesFailureText(arena, self.load_failure, self.load_failure_detail) else translations._("Select a package to see details.");
            var empty: vxfw.Text = .{ .text = empty_text };
            var border: Border = .{
                .child = if (self.selected != null and !self.loading and !self.load_failed) self.details_scroll.widget() else empty.widget(),
                .labels = &labels,
                .focused = self.details_active,
            };
            try children.append(arena, .{
                .origin = .{ .row = @intCast(details_row), .col = if (split) left_w else 0 },
                .surface = try border.widget().draw(ctx.withConstraints(
                    .{ .width = right_w, .height = details_height },
                    .{ .width = right_w, .height = details_height },
                )),
            });
            if (split) try pane_focus.attach(ctx, &children.items[children.items.len - 1].surface, self.model, .packages, .details);
        }

        if (self.category_open and self.help == null) {
            const popup_height = @min(@as(u16, 14), max.height -| (1 + search_height + 1));
            if (popup_height >= 3 and list_width >= 3) {
                const labels = [_]Border.BorderLabel{.{ .text = translations._("Categories"), .alignment = .top_left }};
                var menu: Border = .{ .child = self.category_list.widget(), .labels = &labels };
                try children.append(arena, .{ .origin = .{ .row = @intCast(1 + search_height), .col = 0 }, .z_index = 3, .surface = try menu.draw(ctx.withConstraints(.{ .width = list_width, .height = popup_height }, .{ .width = list_width, .height = popup_height })) });
            }
        }
    }
    fn packagesFailureText(arena: Allocator, err: ?anyerror, detail: []const u8) Allocator.Error![]const u8 {
        const problem = translations._("The package list could not be loaded.");
        if (detail.len > 0) return error_copy.render(arena, .{ .component = translations._("Packages"), .problem = problem, .cause = detail }, false);
        if (err) |failure| return error_copy.render(arena, error_copy.describe(translations._("Packages"), problem, failure), false);
        return error_copy.render(arena, .{ .component = translations._("Packages"), .problem = problem }, false);
    }

    pub fn statusText(self: View, arena: Allocator) Allocator.Error![]const u8 {
        if (self.loading) return translations._("Loading packages…");
        if (self.load_failed) return packagesFailureText(arena, self.load_failure, self.load_failure_detail);
        if (self.selected_count > 0) {
            const selected = try copy.countPlural(arena, "{d} selected package", "{d} selected packages", self.selected_count, &.{});
            const installed = try copy.countPlural(arena, "{d} installed package", "{d} installed packages", self.selected_installed, &.{});
            const available = try copy.countPlural(arena, "{d} available package", "{d} available packages", self.selected_count - self.selected_installed, &.{});
            return std.fmt.allocPrint(arena, "{s} · {s} · {s}", .{ selected, installed, available });
        }
        if (self.installed_only) return copy.countPlural(arena, "{d} installed match", "{d} installed matches", self.filtered_count, &.{});
        return copy.format(arena, translations.ngettextCount("{d0} of {d1} package", "{d0} of {d1} packages", self.package_count), &.{
            .{ .int = self.filtered_count },
            .{ .int = self.package_count },
        });
    }
};

const marker_width = 2;

pub fn selectedColumnWidth(ctx: vxfw.DrawContext) u16 {
    const width: u16 = @intCast(ctx.stringWidth(translations._("Selected")));
    return @max(3, width);
}

fn packageColumnWidth(ctx: vxfw.DrawContext) u16 {
    return @intCast(ctx.stringWidth(translations._("Packages")));
}

fn repositoryColumnWidth(ctx: vxfw.DrawContext) u16 {
    return @intCast(ctx.stringWidth(translations._("Repository")));
}

fn minimumTableWidth(ctx: vxfw.DrawContext) u16 {
    return selectedColumnWidth(ctx) + marker_width + packageColumnWidth(ctx) + 1 + repositoryColumnWidth(ctx) + 1;
}

pub fn checkboxColumn(ctx: vxfw.DrawContext, width: u16) u16 {
    return if (width >= minimumTableWidth(ctx)) width - selectedColumnWidth(ctx) else width -| 3;
}

fn repositoryColumn(ctx: vxfw.DrawContext, width: u16) u16 {
    const available = width - selectedColumnWidth(ctx);
    return available -| @max(repositoryColumnWidth(ctx) + 1, available / 3);
}

const SortHeader = struct {
    model: *Model,
    gutter: u16,
    repository: u16,
    selected: u16,

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *SortHeader = @ptrCast(@alignCast(ptr));
        const header = try vxfw.Surface.init(ctx.arena, .{ .userdata = self, .drawFn = draw, .eventHandler = handleEvent }, ctx.max.size());
        @memset(header.buffer, .{});
        const sort = self.model.packages_state.sort;
        const arrow = if (sort != null and sort.?.descending) "↓" else "↑";
        const name_label = if (sort != null and sort.?.column == .name) try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ translations._("Packages"), arrow }) else translations._("Packages");
        const repo_label = if (sort != null and sort.?.column == .repository) try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ translations._("Repository"), arrow }) else translations._("Repository");
        const name_start = self.gutter + marker_width;
        try drawColumn(ctx, header.buffer, name_start, self.repository - name_start, name_label, styles.emphasis);
        try drawColumn(ctx, header.buffer, self.repository, self.selected - self.repository, repo_label, styles.emphasis);
        try drawColumn(ctx, header.buffer, self.selected, selectedColumnWidth(ctx), translations._("Selected"), styles.emphasis);
        return header;
    }

    fn handleEvent(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const header: *SortHeader = @ptrCast(@alignCast(ptr));
        if (event != .mouse or header.model.help_open) return;
        const mouse = event.mouse;
        if (!commands.Mouse.primaryPress(mouse) or mouse.col < 0 or mouse.col >= header.selected) return;
        commands.Mouse.sortPackages(header.model, if (mouse.col < header.repository) .name else .repository);
        ctx.consumeAndRedraw();
    }
};

fn drawPackageTable(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const model: *Model = @ptrCast(@alignCast(ptr));
    const list = &model.packages_state.list_view;
    const size = ctx.max.size();
    const gutter: u16 = if (list.draw_cursor) 2 else 0;
    const width = size.width -| gutter;
    if (width < minimumTableWidth(ctx) or size.height < 2) return drawPackageList(model, ctx);

    const repo = repositoryColumn(ctx, width);
    const hit = try ctx.arena.create(SortHeader);
    hit.* = .{ .model = model, .gutter = gutter, .repository = gutter + repo, .selected = size.width - selectedColumnWidth(ctx) };
    const header = try SortHeader.draw(hit, ctx.withConstraints(.{}, .{ .width = size.width, .height = 1 }));
    const children = try ctx.arena.alloc(vxfw.SubSurface, 2);
    children[0] = .{ .origin = .{ .row = 0, .col = 0 }, .surface = header };
    children[1] = .{
        .origin = .{ .row = 1, .col = 0 },
        .surface = try drawPackageList(model, ctx.withConstraints(.{}, .{ .width = size.width, .height = size.height - 1 })),
    };
    return .{ .size = size, .widget = .{ .userdata = ptr, .drawFn = drawPackageTable }, .buffer = &.{}, .children = children };
}

fn drawPackageList(model: *Model, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    return @import("components/result_list.zig").widget(model, .packages).draw(ctx);
}

pub fn drawColumn(ctx: vxfw.DrawContext, buffer: []vaxis.Cell, col: u16, width: u16, value: []const u8, style: vaxis.Style) Allocator.Error!void {
    if (width == 0 or value.len == 0) return;
    var label: vxfw.Text = .{ .text = value, .style = style, .softwrap = false, .overflow = .ellipsis };
    const surface = try label.draw(ctx.withConstraints(.{}, .{ .width = width, .height = 1 }));
    @memcpy(buffer[col..][0..surface.buffer.len], surface.buffer);
}

pub fn drawPackageRow(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    return drawRow(ptr, ctx, false);
}

pub fn drawMarkedPackageRow(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    return drawRow(ptr, ctx, true);
}

fn drawRow(ptr: *anyopaque, ctx: vxfw.DrawContext, selected: bool) Allocator.Error!vxfw.Surface {
    const pkg: *const Package = @ptrCast(@alignCast(ptr));
    const arena = ctx.arena;

    const width = ctx.max.width orelse ctx.min.width;
    const table = width >= minimumTableWidth(ctx);
    const checkbox_col = checkboxColumn(ctx, width);
    const name = try diagnostics.sanitizeAlloc(arena, pkg.Name);
    const repository = try diagnostics.sanitizeAlloc(arena, pkg.Repository);
    const widget: vxfw.Widget = .{ .userdata = ptr, .drawFn = if (selected) drawMarkedPackageRow else drawPackageRow };
    const surface = try vxfw.Surface.init(arena, widget, .{ .width = width, .height = 1 });
    @memset(surface.buffer, .{});
    if (pkg.Installed)
        try drawColumn(ctx, surface.buffer, 0, @min(marker_width, checkbox_col), "●", .{ .fg = .{ .index = 2 } });
    if (table) {
        const repo = repositoryColumn(ctx, width);
        try drawColumn(ctx, surface.buffer, marker_width, repo - marker_width - 1, name, styles.emphasis);
        try drawColumn(ctx, surface.buffer, repo, checkbox_col - repo - 1, repository, styles.secondary);
    } else {
        const summary = if (repository.len == 0) name else try std.fmt.allocPrint(arena, "{s} · {s}", .{ name, repository });
        try drawColumn(ctx, surface.buffer, marker_width, checkbox_col -| (marker_width + 1), summary, styles.emphasis);
    }
    try drawColumn(ctx, surface.buffer, checkbox_col, @min(3, width - checkbox_col), if (selected) "[x]" else "[ ]", .{ .bold = selected });
    return surface;
}

pub fn drawSelectedRow(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const selection: *const Selection = @ptrCast(@alignCast(ptr));
    const arena = ctx.arena;
    const name = if (selection.repository.len == 0 or std.mem.eql(u8, selection.repository, "local"))
        selection.name
    else
        try std.fmt.allocPrint(arena, "{s}/{s}", .{ selection.repository, selection.name });
    var spans: std.ArrayList(vxfw.RichText.TextSpan) = .empty;
    try spans.append(arena, .{ .text = try diagnostics.sanitizeAlloc(arena, name) });
    const rich = try arena.create(vxfw.RichText);
    rich.* = .{ .text = spans.items, .softwrap = false, .overflow = .ellipsis };
    return rich.draw(ctx);
}

fn installedFromText(arena: Allocator, pkg: *const Package) Allocator.Error![]const u8 {
    const origin = pkg.InstalledFrom orelse return translations._("Unknown");
    if (!pkg.InstalledFromInferred) return origin;
    return copy.format(arena, translations._("{s} (inferred)"), &.{.{ .str = origin }});
}

pub fn detailsText(arena: Allocator, pkg: *const Package, display: detail_format.FileSizeDisplay) Allocator.Error![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;

    try lines.append(arena, if (pkg.Description.len > 0) pkg.Description else translations._("No description."));
    try lines.append(arena, "");

    try lines.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ translations._("Version"), pkg.Version }));
    try lines.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ translations._("Repository"), pkg.Repository }));
    try lines.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ translations._("Installed"), if (pkg.Installed) translations._("Yes") else translations._("No") }));
    if (pkg.Installed) try lines.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ translations._("Installed from"), try installedFromText(arena, pkg) }));
    try appendDetailList(arena, &lines, translations._("Licenses: "), pkg.Licenses);
    try appendDetailList(arena, &lines, translations._("Groups: "), pkg.Groups);
    if (pkg.Url) |url| {
        try lines.append(arena, "");
        try lines.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ translations._("URL"), url }));
    }
    try lines.append(arena, "");
    try lines.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ translations._("Download size"), try detail_format.formatSizeFor(arena, display, pkg.DownloadSize) }));
    try lines.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ translations._("Installed size"), try detail_format.formatSizeFor(arena, display, pkg.InstalledSize) }));
    if (pkg.BuildDate.len > 0) {
        try lines.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ translations._("Build date"), pkg.BuildDate }));
    }

    try appendSection(arena, &lines, translations._("Dependencies"), pkg.Depends);
    try appendSection(arena, &lines, translations._("Optional dependencies"), pkg.OptDepends);
    try appendSection(arena, &lines, translations._("Provides"), pkg.Provides);
    try appendSection(arena, &lines, translations._("Conflicts"), pkg.Conflicts);
    try appendSection(arena, &lines, translations._("Replaces"), pkg.Replaces);

    return try std.mem.join(arena, "\n", lines.items);
}

fn appendSection(arena: Allocator, lines: *std.ArrayList([]const u8), title: []const u8, items: []const []const u8) Allocator.Error!void {
    if (items.len == 0) return;
    try lines.appendSlice(arena, &.{ "", title, "" });
    for (items) |item| {
        try lines.append(arena, try std.fmt.allocPrint(arena, "• {s}", .{item}));
    }
}

const detail_fields = @import("components/detail_fields.zig");
const link_regions = @import("components/link_regions.zig");
const DetailField = detail_fields.Field;
const listField = detail_fields.listField;

/// Render a structured document for ScrollView. Values wrap independently of
/// labels, so continuation lines keep their indentation after resizing.
pub fn drawDetails(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const pkg: *const Package = @ptrCast(@alignCast(ptr));
    var fields: std.ArrayList(DetailField) = .empty;
    try appendFields(ctx.arena, pkg, &fields, .auto);
    return detail_fields.draw(.{ .userdata = ptr, .drawFn = drawDetails }, ctx, fields.items);
}

pub fn drawDetailsLinked(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const details: *const link_regions.DetailsContext = @ptrCast(@alignCast(ptr));
    const pkg: *const Package = @ptrCast(@alignCast(details.data));
    var fields: std.ArrayList(DetailField) = .empty;
    try appendFields(ctx.arena, pkg, &fields, details.display);
    return detail_fields.drawWithLinks(.{
        .userdata = ptr,
        .drawFn = drawDetailsLinked,
        .eventHandler = link_regions.contextEvent,
    }, ctx, fields.items, details.regions);
}

fn appendFields(arena: Allocator, pkg: *const Package, fields: *std.ArrayList(DetailField), display: detail_format.FileSizeDisplay) Allocator.Error!void {
    try fields.appendSlice(arena, &.{
        .{ .label = translations._("Description"), .value = if (pkg.Description.len > 0) pkg.Description else translations._("No description.") },
        .{ .label = translations._("Version"), .value = pkg.Version, .gap = true },
        .{ .label = translations._("Repository"), .value = pkg.Repository },
        .{ .label = translations._("Installed"), .value = if (pkg.Installed) translations._("Yes") else translations._("No") },
    });
    if (pkg.Installed) try fields.append(arena, .{ .label = translations._("Installed from"), .value = try installedFromText(arena, pkg) });
    if (pkg.Licenses.len > 0) try fields.append(arena, .{ .label = translations._("Licenses"), .value = try std.mem.join(arena, ", ", pkg.Licenses) });
    if (pkg.Groups.len > 0) try fields.append(arena, .{ .label = translations._("Groups"), .value = try std.mem.join(arena, ", ", pkg.Groups) });
    if (pkg.Url) |url| try fields.append(arena, .{ .label = translations._("URL"), .value = url, .preserve_url = true });
    try fields.appendSlice(arena, &.{
        .{ .label = translations._("Download size"), .value = try detail_format.formatSizeFor(arena, display, pkg.DownloadSize), .gap = true },
        .{ .label = translations._("Disk usage"), .value = try detail_format.formatSizeFor(arena, display, pkg.InstalledSize) },
    });
    if (pkg.BuildDate.len > 0) try fields.append(arena, .{ .label = translations._("Build date"), .value = pkg.BuildDate });
    try listField(arena, fields, translations._("Dependencies"), pkg.Depends);
    try listField(arena, fields, translations._("Optional"), pkg.OptDepends);
    try listField(arena, fields, translations._("Provides"), pkg.Provides);
    try listField(arena, fields, translations._("Conflicts"), pkg.Conflicts);
    try listField(arena, fields, translations._("Replaces"), pkg.Replaces);
}

test "details wrap long dependency names to the scroll viewport width" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var pkg: Package = .{
        .Description = "A description that needs several lines in a narrow package details pane.",
        .Depends = &.{"a-very-long-dependency-name-without-spaces>=1234567890"},
    };
    for ([_]u16{ 18, 38 }) |width| {
        const surface = try drawDetails(&pkg, .{
            .arena = arena.allocator(),
            .min = .{ .width = width },
            .max = .{},
            .cell_size = .{ .width = 10, .height = 20 },
        });
        try std.testing.expectEqual(width, surface.size.width);
        var rendered: std.ArrayList(u8) = .empty;
        for (surface.buffer) |cell| {
            if (!std.mem.eql(u8, cell.char.grapheme, " "))
                try rendered.appendSlice(arena.allocator(), cell.char.grapheme);
        }
        try std.testing.expect(std.mem.indexOf(u8, rendered.items, pkg.Depends[0]) != null);
    }
}

test "package rows truncate long names to the list viewport" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var pkg: Package = .{ .Name = "an-example-package-with-a-long-name", .Version = "1", .Description = "Description belongs in details." };
    const surface = try drawPackageRow(&pkg, .{
        .arena = arena.allocator(),
        .min = .{ .width = 28 },
        .max = .{},
        .cell_size = .{ .width = 10, .height = 20 },
    });
    try std.testing.expectEqual(@as(u16, 28), surface.size.width);
    try std.testing.expectEqual(@as(u16, 1), surface.size.height);
    var ellipsis = false;
    for (surface.buffer) |cell| ellipsis = ellipsis or std.mem.eql(u8, cell.char.grapheme, "…");
    try std.testing.expect(ellipsis);
}

test "structured details align wrapped values and stack fields in narrow panes" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var pkg: Package = .{
        .Description = "Description text that continues onto another line in the value column.",
        .Depends = &.{ "dependency-one", "dependency-two" },
    };
    for ([_]u16{ 50, 24 }) |width| {
        const surface = try drawDetails(&pkg, .{
            .arena = arena.allocator(),
            .min = .{ .width = width },
            .max = .{},
            .cell_size = .{ .width = 10, .height = 20 },
        });
        try std.testing.expect(surface.buffer[0].style.bold);
        const detail_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .min = .{ .width = width }, .max = .{}, .cell_size = .{ .width = 10, .height = 20 } };
        var fields: std.ArrayList(DetailField) = .empty;
        try appendFields(arena.allocator(), &pkg, &fields, .auto);
        const value_col: usize = detail_fields.valueColumn(detail_ctx, fields.items);
        const value_row: usize = if (width >= 36) 0 else 1;
        try std.testing.expectEqualStrings("D", surface.buffer[value_row * width + value_col].char.grapheme);
        var rendered: std.ArrayList(u8) = .empty;
        for (surface.buffer) |cell| try rendered.append(arena.allocator(), if (cell.char.grapheme.len == 1) cell.char.grapheme[0] else ' ');
        for (pkg.Depends) |dependency| {
            const index = std.mem.indexOf(u8, rendered.items, dependency).?;
            try std.testing.expectEqual(value_col, index % width);
        }
        if (width >= 36) {
            for (surface.buffer[width .. width + value_col]) |cell|
                try std.testing.expectEqualStrings(" ", cell.char.grapheme);
        }
    }
}

test "selection checkbox is independent of the installed indicator" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var pkg: Package = .{ .Name = "installed", .Installed = true };
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 1 }, .cell_size = .{ .width = 10, .height = 20 } };
    const marked = try drawMarkedPackageRow(&pkg, ctx);
    const unmarked = try drawPackageRow(&pkg, ctx);
    try std.testing.expectEqualStrings("x", marked.buffer[checkboxColumn(ctx, 40) + 1].char.grapheme);
    try std.testing.expectEqualStrings(" ", unmarked.buffer[checkboxColumn(ctx, 40) + 1].char.grapheme);
    try std.testing.expectEqualStrings("●", marked.buffer[0].char.grapheme);
    try std.testing.expectEqualStrings("●", unmarked.buffer[0].char.grapheme);
}

test "package rows show repository and escape terminal control bytes without changing identity" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const name = "demo\x1b[31m\r\x7f";
    var pkg: Package = .{ .Name = name, .Repository = "extra" };
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 1 }, .cell_size = .{ .width = 10, .height = 20 } };
    inline for (.{ drawPackageRow, drawMarkedPackageRow }) |draw| {
        const surface = try draw(&pkg, ctx);
        var text: std.ArrayList(u8) = .empty;
        for (surface.buffer) |cell| try text.appendSlice(arena.allocator(), cell.char.grapheme);
        try std.testing.expect(std.mem.indexOf(u8, text.items, "demo\\x1b[31m\\x0d\\x7f") != null);
        try std.testing.expectEqualStrings("e", surface.buffer[repositoryColumn(ctx, 80)].char.grapheme);
        try std.testing.expect(std.mem.indexOfAny(u8, text.items, "\x1b\r\x7f") == null);
        try std.testing.expectEqualStrings(name, pkg.Name);
    }
}

test "table minimum leaves room for translated headers and sort arrows" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 1 }, .cell_size = .{ .width = 10, .height = 20 } };
    const width = minimumTableWidth(ctx);
    const repository = repositoryColumn(ctx, width);
    try std.testing.expect(repository - marker_width >= packageColumnWidth(ctx) + 1);
    try std.testing.expect(width - selectedColumnWidth(ctx) - repository >= repositoryColumnWidth(ctx) + 1);
}

test "selected package names escape terminal control bytes" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var selection: Selection = .{ .name = "demo\x1b[31m\r\x7f" };
    const surface = try drawSelectedRow(@ptrCast(&selection), .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 1 }, .cell_size = .{ .width = 10, .height = 20 } });
    var text: std.ArrayList(u8) = .empty;
    for (surface.buffer) |cell| try text.appendSlice(arena.allocator(), cell.char.grapheme);
    try std.testing.expect(std.mem.indexOf(u8, text.items, "demo\\x1b[31m\\x0d\\x7f") != null);
    try std.testing.expect(std.mem.indexOfAny(u8, text.items, "\x1b\r\x7f") == null);
    try std.testing.expectEqualStrings("demo\x1b[31m\r\x7f", selection.name);
}

test "details mark an installed origin guessed from the version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var pkg: Package = .{ .Name = "foo", .Repository = "extra", .Installed = true, .InstalledFrom = "extra", .InstalledFromInferred = true };
    try std.testing.expect(std.mem.indexOf(u8, try detailsText(arena.allocator(), &pkg, .auto), "Installed from: extra (inferred)") != null);
    pkg.InstalledFromInferred = false;
    const recorded = try detailsText(arena.allocator(), &pkg, .auto);
    try std.testing.expect(std.mem.indexOf(u8, recorded, "Installed from: extra\n") != null or std.mem.endsWith(u8, recorded, "Installed from: extra"));
}

test "clicking a scrolled package row selects it and Down continues from it" {
    vxfw.DrawContext.init(.unicode);
    const model = try Model.init(std.testing.allocator);
    defer model.deinit();
    var packages = [_]Package{ .{ .Name = "a" }, .{ .Name = "b" }, .{ .Name = "c" }, .{ .Name = "d" } };
    const state = &model.packages_state;
    state.packages = &packages;
    try packages_model.rebuildFilter(model);
    state.list_view.scroll.top = 1;
    state.list_view.scroll.wants_cursor = false;

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const surface = try drawPackageList(model, .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 30, .height = 2 }, .cell_size = .{ .width = 10, .height = 20 } });
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = arena.allocator(), .cmds = .empty };
    const click: vxfw.Event = .{ .mouse = .{ .row = 1, .col = 0, .button = .left, .type = .press, .mods = .{} } };
    model.overlay = .{ .package = &packages[0] };
    try surface.widget.handleEvent(&ctx, click);
    try std.testing.expectEqual(@as(u32, 0), state.list_view.cursor);
    model.overlay = null;
    try surface.widget.handleEvent(&ctx, click);
    try std.testing.expectEqual(&packages[2], packages_model.selectedPackage(model).?);
    try std.testing.expect(state.package_list_active);
    try std.testing.expectEqual(@as(usize, 0), state.selected_packages.items.len);
    _ = try packages_model.handleKey(model, &ctx, .{ .codepoint = vaxis.Key.down }, false);
    try std.testing.expectEqual(&packages[3], packages_model.selectedPackage(model).?);
}

test "linked package details expose clickable URL regions" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var regions = link_regions.LinkRegions.init(std.testing.allocator);
    defer regions.deinit();
    var pkg: Package = .{ .Name = "demo", .Url = "https://example.org/demo" };
    const details: link_regions.DetailsContext = .{ .data = &pkg, .regions = &regions };
    const surface = try drawDetailsLinked(@constCast(&details), .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 40, .height = null },
        .cell_size = .{ .width = 10, .height = 20 },
    });
    var found = false;
    for (0..surface.size.height) |row| {
        for (0..surface.size.width) |col| {
            if (surface.buffer[row * surface.size.width + col].link.uri.len == 0) continue;
            found = true;
            try std.testing.expectEqualStrings("https://example.org/demo", regions.hit(@intCast(row), @intCast(col)).?);
        }
    }
    try std.testing.expect(found);
}
