const pane_focus = @import("components/pane_focus.zig");
const drawColumn = @import("packages_view.zig").drawColumn;
const styles = @import("components/styles.zig");
const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Border = @import("components/border.zig");
const diagnostics = @import("diagnostics");
const translations = @import("../services/translations.zig");
const copy = @import("../i18n/copy.zig");
const error_copy = @import("../i18n/error_copy.zig");
const help_view = @import("help_view.zig");
const pkgbuild_view = @import("pkgbuild_view.zig");
const Allocator = std.mem.Allocator;
const AurPackage = @import("../models/packages.zig").AurPackage;
const appendDetailList = @import("components/detail_format.zig").appendDetailList;
const formatEpoch = @import("components/detail_format.zig").formatEpoch;

/// Borrows display state and widgets owned by the application.
/// Query execution and user-action handling remain in Model.
pub const View = struct {
    model: ?*@import("../model.zig").Model = null,
    result_list: ?vxfw.Widget = null,
    list_percent: u8 = 40,
    installed_only: bool = false,
    aur_field: *vxfw.TextField,
    aur_list: *vxfw.ListView,
    searching: bool,
    aur_failed: bool,
    failure: ?anyerror = null,
    failure_detail: []const u8 = "",
    aur_query: []const u8,
    result_count: usize,
    longest_name: u16 = 0,
    catalog_page: u32 = 0,
    catalog_total_pages: u32 = 0,
    selected: ?*const AurPackage = null,
    details_scroll: *vxfw.ScrollView,
    details_active: bool = false,
    list_active: bool = false,
    preview: ?pkgbuild_view.View = null,
    help: ?*help_view.Panel = null,
    pub fn appendContent(self: View, ctx: vxfw.DrawContext, children: *std.ArrayList(vxfw.SubSurface)) Allocator.Error!void {
        const arena = ctx.arena;
        const max = ctx.max.size();
        if (max.width < 2 or max.height < 3) return;
        const split = max.width >= 64;
        const left_w: u16 = if (split) @import("components/split_layout.zig").listWidth(max.width, self.list_percent) else max.width;
        const right_w = if (split) max.width - left_w else max.width;
        const list_width = left_w -| @as(u16, if (split) 1 else 0);
        const search_height: u16 = if (max.width >= 2 and max.height >= 8) 3 else 1;
        const list_row = 1 + search_height;
        const list_height = max.height -| (list_row + 1);
        const pane_row: u16 = 1;
        const pane_height = max.height -| (pane_row + 1);
        const show_pane = split or self.details_active or self.preview != null or self.help != null;
        if (split or !show_pane) {
            var search_border: Border = .{ .child = self.aur_field.widget(), .focused = !self.list_active and !self.details_active };
            try children.append(arena, .{
                .origin = .{ .row = 1, .col = 0 },
                .surface = if (search_height == 3)
                    try search_border.draw(ctx.withConstraints(.{ .width = list_width, .height = search_height }, .{ .width = list_width, .height = search_height }))
                else
                    try self.aur_field.draw(ctx.withConstraints(.{}, .{ .width = list_width, .height = search_height })),
            });
            if (split) try pane_focus.attach(ctx, &children.items[children.items.len - 1].surface, self.model, .aur, .search);
            const message = try self.aurMessage(arena);
            var label: vxfw.Text = .{ .text = if (message) |item| item.text else "", .style = if (message != null and message.?.red) .{ .fg = .{ .index = 1 } } else styles.secondary };
            const page_label = [_]Border.BorderLabel{.{ .text = if (!self.installed_only and self.catalog_page > 0) try std.fmt.allocPrint(arena, " {s} {d}/{d} ", .{ translations._("Page"), self.catalog_page, @max(1, self.catalog_total_pages) }) else "", .alignment = .top_left }};
            const content: vxfw.Widget = if (message != null) label.widget() else blk: {
                const table = try arena.create(AurTable);
                table.* = .{ .content = self.result_list orelse self.aur_list.widget(), .list = self.aur_list, .longest_name = self.longest_name };
                break :blk .{ .userdata = table, .drawFn = drawAurTable };
            };
            const marks = if (self.model) |model| model.aur_state.aur_selection.items else &.{};
            const removable = for (marks) |mark| {
                if (mark.installed) break true;
            } else false;
            const action_height = try @import("components/marked_actions.zig").append(ctx.withConstraints(.{}, .{ .width = list_width, .height = list_height }), children, list_row, self.model, marks.len, removable);
            const remaining = list_height - action_height;
            var border: Border = .{ .child = content, .labels = if (!self.installed_only and self.catalog_page > 0) &page_label else &.{}, .focused = self.list_active and !self.details_active };
            if (remaining > 0) try children.append(arena, .{
                .origin = .{ .row = @intCast(list_row + action_height), .col = 0 },
                .surface = if (list_width >= 2 and remaining >= 2)
                    try border.draw(ctx.withConstraints(.{ .width = list_width, .height = remaining }, .{ .width = list_width, .height = remaining }))
                else
                    try content.draw(ctx.withConstraints(.{}, .{ .width = list_width, .height = remaining })),
            });
            if (split and remaining > 0) try pane_focus.attach(ctx, &children.items[children.items.len - 1].surface, self.model, .aur, .results);
        }
        if (show_pane and pane_height >= 2 and right_w >= 2) {
            if (self.model) |model| model.aur_state.details_ctx.viewport_height = pane_height -| 2;
            const pane_ctx = ctx.withConstraints(.{}, .{ .width = right_w, .height = pane_height });
            const surface = if (self.help) |panel|
                try panel.draw(pane_ctx)
            else if (self.preview) |preview|
                try preview.drawInPane(pane_ctx)
            else blk: {
                const title = if (self.selected) |pkg| try std.fmt.allocPrint(arena, "{f}", .{diagnostics.safe(pkg.Name)}) else translations._("AUR details");
                const labels = [_]Border.BorderLabel{.{ .text = title, .alignment = .top_left }};
                var empty: vxfw.Text = .{ .text = if (self.searching) (if (split) "" else translations._("Waiting for search results…")) else translations._("Select a result to see details.") };
                var border: Border = .{
                    .child = if (self.selected != null and !self.searching) self.details_scroll.widget() else empty.widget(),
                    .labels = &labels,
                    .focused = self.details_active,
                };
                break :blk try border.draw(pane_ctx.withConstraints(.{ .width = right_w, .height = pane_height }, .{ .width = right_w, .height = pane_height }));
            };
            try children.append(arena, .{ .origin = .{ .row = @intCast(pane_row), .col = if (split) @intCast(left_w) else 0 }, .surface = surface });
            if (split) try pane_focus.attach(ctx, &children.items[children.items.len - 1].surface, self.model, .aur, .details);
        }
    }
    fn failureText(self: View, arena: Allocator, problem: []const u8) Allocator.Error![]const u8 {
        if (self.failure_detail.len > 0) return error_copy.render(arena, .{ .component = "AUR", .problem = problem, .cause = self.failure_detail }, false);
        if (self.failure) |err| return error_copy.render(arena, error_copy.describe("AUR", problem, err), false);
        return error_copy.render(arena, .{ .component = "AUR", .problem = problem }, false);
    }

    fn aurMessage(self: View, arena: Allocator) Allocator.Error!?struct { text: []const u8, red: bool } {
        if (self.searching and self.installed_only) return .{ .text = translations._("Loading installed AUR packages…"), .red = false };
        if (self.aur_failed and self.installed_only) return .{ .text = try self.failureText(arena, translations._("The installed AUR package list could not be loaded.")), .red = true };
        if (self.catalog_page > 0 and self.searching) return .{ .text = translations._("Loading AUR packages…"), .red = false };
        if (self.catalog_page > 0 and self.aur_failed) return .{ .text = try self.failureText(arena, translations._("The AUR catalog page could not be loaded.")), .red = true };
        if (self.searching) {
            return .{
                .text = try copy.format(arena, translations._("Searching AUR for '{s}'…"), &.{.{ .str = self.aur_query }}),
                .red = false,
            };
        }
        if (self.aur_failed) {
            return .{ .text = try self.failureText(arena, translations._("The AUR search could not be completed.")), .red = true };
        }
        if (self.installed_only) return if (self.result_count == 0) .{ .text = translations._("No installed AUR packages match the filter."), .red = false } else null;
        if (self.catalog_page > 0) return if (self.result_count == 0) .{ .text = translations._("No AUR packages to display."), .red = false } else null;
        if (self.aur_query.len == 0) {
            return .{ .text = translations._("Search the AUR to browse packages."), .red = false };
        }
        if (self.result_count == 0) {
            return .{ .text = translations._("No AUR packages matched."), .red = false };
        }
        return null;
    }
    pub fn statusText(self: View, arena: Allocator) Allocator.Error![]const u8 {
        if (self.searching and self.installed_only) return translations._("Loading installed AUR packages…");
        if (self.aur_failed and self.installed_only) return translations._("Installed AUR query failed");
        if (self.catalog_page > 0 and self.searching) return translations._("Loading AUR packages…");
        if (self.catalog_page > 0 and self.aur_failed) return translations._("Could not load AUR packages. Refresh to retry.");
        if (self.searching) {
            return try copy.format(arena, translations._("Searching AUR for '{s}'…"), &.{.{ .str = self.aur_query }});
        }
        if (self.aur_failed) return self.failureText(arena, translations._("The AUR search could not be completed."));
        if (self.installed_only) return copy.countPlural(arena, "{d} installed AUR package", "{d} installed AUR packages", self.result_count, &.{});
        if (self.aur_query.len == 0) return "AUR";
        return copy.countPlural(arena, "{d0} AUR result for '{s1}'", "{d0} AUR results for '{s1}'", self.result_count, &.{
            .{ .str = self.aur_query },
        });
    }
};

const marker_width = 2;

pub fn selectedColumnWidth(ctx: vxfw.DrawContext) u16 {
    const width: u16 = @intCast(ctx.stringWidth(translations._("Selected")));
    return @max(3, width);
}

fn minimumTableWidth(ctx: vxfw.DrawContext) u16 {
    const package_width: u16 = @intCast(ctx.stringWidth(translations._("Package")));
    return marker_width + package_width + 1 + selectedColumnWidth(ctx);
}

pub fn checkboxColumn(ctx: vxfw.DrawContext, width: u16) u16 {
    return if (width >= minimumTableWidth(ctx)) width - selectedColumnWidth(ctx) else width -| 3;
}

const AurTable = struct {
    content: vxfw.Widget,
    list: *vxfw.ListView,
    longest_name: u16,
};

fn drawAurTable(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const table: *AurTable = @ptrCast(@alignCast(ptr));
    const list = table.list;
    const size = ctx.max.size();
    const gutter: u16 = if (list.draw_cursor) 2 else 0;
    if (size.height < 2 or size.width -| gutter < minimumTableWidth(ctx)) return table.content.draw(ctx);

    const package_width: u16 = @intCast(ctx.stringWidth(translations._("Package")));
    const preferred = @max(package_width, table.longest_name);
    const table_width = @min(size.width, preferred +| (gutter + minimumTableWidth(ctx) - package_width));
    const selected_col = table_width - selectedColumnWidth(ctx);
    const widget: vxfw.Widget = .{ .userdata = ptr, .drawFn = drawAurTable };
    const header = try vxfw.Surface.init(ctx.arena, widget, .{ .width = size.width, .height = 1 });
    @memset(header.buffer, .{});
    try drawColumn(ctx, header.buffer, gutter + marker_width, selected_col - gutter - marker_width, translations._("Package"), styles.emphasis);
    try drawColumn(ctx, header.buffer, selected_col, selectedColumnWidth(ctx), translations._("Selected"), styles.emphasis);
    const children = try ctx.arena.alloc(vxfw.SubSurface, 2);
    children[0] = .{ .origin = .{ .row = 0, .col = 0 }, .surface = header };
    children[1] = .{ .origin = .{ .row = 1, .col = 0 }, .surface = try table.content.draw(ctx.withConstraints(.{}, .{ .width = table_width, .height = size.height - 1 })) };
    return .{ .size = size, .widget = widget, .buffer = &.{}, .children = children };
}

pub fn drawAurRow(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    return drawRow(ptr, ctx, false);
}

pub fn drawSelectedAurRow(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    return drawRow(ptr, ctx, true);
}

fn drawRow(ptr: *anyopaque, ctx: vxfw.DrawContext, selected: bool) Allocator.Error!vxfw.Surface {
    const pkg: *const AurPackage = @ptrCast(@alignCast(ptr));
    const width = ctx.max.width orelse ctx.min.width;
    const checkbox_col = checkboxColumn(ctx, width);
    const widget: vxfw.Widget = .{ .userdata = ptr, .drawFn = if (selected) drawSelectedAurRow else drawAurRow };
    const surface = try vxfw.Surface.init(ctx.arena, widget, .{ .width = width, .height = 1 });
    @memset(surface.buffer, .{});
    if (pkg.Installed)
        try drawColumn(ctx, surface.buffer, 0, @min(marker_width, checkbox_col), "●", .{ .fg = .{ .index = 2 } });
    try drawColumn(ctx, surface.buffer, marker_width, checkbox_col -| (marker_width + 1), try diagnostics.sanitizeAlloc(ctx.arena, pkg.Name), styles.emphasis);
    try drawColumn(ctx, surface.buffer, checkbox_col, @min(3, width - checkbox_col), if (selected) "[x]" else "[ ]", .{ .bold = selected });
    return surface;
}

pub fn detailsText(arena: Allocator, pkg: *const AurPackage) Allocator.Error![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;

    try lines.append(arena, pkg.Description orelse translations._("No description."));
    try lines.append(arena, "");

    try lines.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ translations._("Installed"), if (pkg.Installed) translations._("Yes") else translations._("No") }));
    try lines.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ translations._("Version"), pkg.Version }));
    try lines.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ translations._("Package base"), pkg.PackageBase }));
    try lines.append(arena, try std.fmt.allocPrint(arena, "{s}: {d}", .{ translations._("Votes"), pkg.NumVotes }));
    try lines.append(arena, try std.fmt.allocPrint(arena, "{s}: {d:.2}", .{ translations._("Popularity"), pkg.Popularity }));
    try lines.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ translations._("Maintainer"), pkg.Maintainer orelse "—" }));
    try lines.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ translations._("Out of date"), if (pkg.OutOfDate != null) translations._("Yes") else translations._("No") }));
    if (pkg.Url) |url| {
        try lines.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ translations._("URL"), url }));
    }
    if (pkg.License) |licenses| try appendDetailList(arena, &lines, translations._("Licenses: "), licenses);
    if (pkg.Depends) |depends| try appendDetailList(arena, &lines, try std.fmt.allocPrint(arena, "{s}: ", .{translations._("Dependencies")}), depends);
    if (pkg.MakeDepends) |make_depends| try appendDetailList(arena, &lines, try std.fmt.allocPrint(arena, "{s}: ", .{translations._("Make deps")}), make_depends);
    try lines.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ translations._("Submitted"), try formatEpoch(arena, pkg.FirstSubmitted) }));
    try lines.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ translations._("Modified"), try formatEpoch(arena, pkg.LastModified) }));

    return try std.mem.join(arena, "\n", lines.items);
}

const detail_fields = @import("components/detail_fields.zig");
const link_regions = @import("components/link_regions.zig");

pub fn packageLink(arena: Allocator, pkg: *const AurPackage) Allocator.Error![]const u8 {
    const base = std.mem.trimEnd(u8, std.mem.trim(u8, pkg.AurBaseUrl, " \t\r\n"), "/");
    const atoll = if (std.Uri.parse(base)) |uri| if (uri.host) |host| switch (host) {
        .raw, .percent_encoded => |name| std.ascii.eqlIgnoreCase(name, "atoll.seafoam-labs.org"),
    } else false else |_| false;
    var name: std.ArrayList(u8) = .empty;
    defer name.deinit(arena);
    const hex = "0123456789ABCDEF";
    for (pkg.Name) |byte| {
        if (std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "-._~", byte) != null) try name.append(arena, byte) else try name.appendSlice(arena, &.{ '%', hex[byte >> 4], hex[byte & 15] });
    }
    return std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ base, if (atoll) "package" else "packages", name.items });
}

pub fn drawDetails(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const pkg: *const AurPackage = @ptrCast(@alignCast(ptr));
    var fields: std.ArrayList(detail_fields.Field) = .empty;
    _ = try appendFields(ctx.arena, pkg, &fields);
    return detail_fields.draw(.{ .userdata = ptr, .drawFn = drawDetails }, ctx, fields.items);
}

pub fn drawDetailsLinked(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const details: *link_regions.DetailsContext = @ptrCast(@alignCast(ptr));
    const pkg: *const AurPackage = @ptrCast(@alignCast(details.data));
    var fields: std.ArrayList(detail_fields.Field) = .empty;
    const action_after = try appendFields(ctx.arena, pkg, &fields);
    return detail_fields.drawWithAction(.{
        .userdata = ptr,
        .drawFn = drawDetailsLinked,
        .eventHandler = link_regions.contextEvent,
    }, ctx, fields.items, details.regions, action_after, details.action, &details.action_row);
}

fn appendFields(arena: Allocator, pkg: *const AurPackage, fields: *std.ArrayList(detail_fields.Field)) Allocator.Error!usize {
    try fields.appendSlice(arena, &.{
        .{ .label = translations._("Description"), .value = pkg.Description orelse translations._("No description.") },
        .{ .label = translations._("Version"), .value = pkg.Version, .gap = true },
        .{ .label = translations._("Installed"), .value = if (pkg.Installed) translations._("Yes") else translations._("No") },
        .{ .label = translations._("Package base"), .value = pkg.PackageBase },
        .{ .label = translations._("Maintainer"), .value = pkg.Maintainer orelse "—" },
        .{ .label = translations._("Votes"), .value = try std.fmt.allocPrint(arena, "{d}", .{pkg.NumVotes}) },
        .{ .label = translations._("Popularity"), .value = try std.fmt.allocPrint(arena, "{d:.2}", .{pkg.Popularity}) },
        .{ .label = translations._("Out of date"), .value = if (pkg.OutOfDate != null) translations._("Yes") else translations._("No") },
    });
    if (pkg.Url) |url| try fields.append(arena, .{ .label = translations._("URL"), .value = url, .preserve_url = true });
    const page = try packageLink(arena, pkg);
    try fields.append(arena, .{ .label = if (std.mem.indexOf(u8, page, "/package/") != null) translations._("Atoll page") else translations._("AUR page"), .value = page, .preserve_url = true });
    var action_after = fields.items.len - 1;
    if (pkg.License) |items| if (items.len > 0) {
        try fields.append(arena, .{ .label = translations._("Licenses"), .value = try std.mem.join(arena, ", ", items) });
        action_after = fields.items.len - 1;
    };
    try fields.appendSlice(arena, &.{
        .{ .label = translations._("Submitted"), .value = try formatEpoch(arena, pkg.FirstSubmitted), .gap = true },
        .{ .label = translations._("Modified"), .value = try formatEpoch(arena, pkg.LastModified) },
    });
    if (pkg.Depends) |items| try detail_fields.listField(arena, fields, translations._("Dependencies"), items);
    if (pkg.MakeDepends) |items| try detail_fields.listField(arena, fields, translations._("Make deps"), items);
    return action_after;
}

// ScrollView supplies unbounded constraints; buttons need a finite viewport.
pub fn drawPreviewButton(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const button: *vxfw.Button = @ptrCast(@alignCast(ptr));
    const viewport = ctx.max.width orelse ctx.min.width;
    const width: u16 = @intCast(@min(viewport, ctx.stringWidth(button.label)));
    var surface = try button.draw(ctx.withConstraints(.{ .width = width }, .{ .width = width, .height = 1 }));
    surface.widget.drawFn = drawPreviewButton;
    return surface;
}

test "AUR package pages follow the configured source independently of upstream URLs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var pkg: AurPackage = .{ .Name = "foot-git", .Url = "https://codeberg.org/dnkl/foot" };
    try std.testing.expectEqualStrings("https://aur.archlinux.org/packages/foot-git", try packageLink(alloc, &pkg));
    pkg.AurBaseUrl = "https://atoll.seafoam-labs.org/";
    try std.testing.expectEqualStrings("https://atoll.seafoam-labs.org/package/foot-git", try packageLink(alloc, &pkg));
    try std.testing.expectEqualStrings("https://codeberg.org/dnkl/foot", pkg.Url.?);
    pkg.Name = "name+suffix";
    try std.testing.expectEqualStrings("https://atoll.seafoam-labs.org/package/name%2Bsuffix", try packageLink(alloc, &pkg));
    vxfw.DrawContext.init(.unicode);
    const surface = try drawDetails(&pkg, .{ .arena = alloc, .min = .{ .width = 40 }, .max = .{}, .cell_size = .{ .width = 10, .height = 20 } });
    var upstream = false;
    var atoll = false;
    for (surface.buffer) |cell| {
        upstream = upstream or std.mem.eql(u8, cell.link.uri, pkg.Url.?);
        atoll = atoll or std.mem.eql(u8, cell.link.uri, "https://atoll.seafoam-labs.org/package/name%2Bsuffix");
    }
    try std.testing.expect(upstream and atoll);
}

test "package row names escape terminal control bytes without changing identity" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const name = "demo\x1b[31m\r\x7f";
    var pkg: AurPackage = .{ .Name = name };
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 1 }, .cell_size = .{ .width = 10, .height = 20 } };
    inline for (.{ drawAurRow, drawSelectedAurRow }) |draw| {
        const surface = try draw(&pkg, ctx);
        var text: std.ArrayList(u8) = .empty;
        for (surface.buffer) |cell| try text.appendSlice(arena.allocator(), cell.char.grapheme);
        try std.testing.expect(std.mem.indexOf(u8, text.items, "demo\\x1b[31m\\x0d\\x7f") != null);
        try std.testing.expect(std.mem.indexOfAny(u8, text.items, "\x1b\r\x7f") == null);
        try std.testing.expectEqualStrings(name, pkg.Name);
        try std.testing.expectEqualStrings(if (draw == drawSelectedAurRow) "x" else " ", surface.buffer[checkboxColumn(ctx, 80) + 1].char.grapheme);
    }
}

test "linked AUR details expose clickable URL regions" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var regions = link_regions.LinkRegions.init(std.testing.allocator);
    defer regions.deinit();
    var pkg: AurPackage = .{ .Name = "demo", .Url = "https://example.org/demo" };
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
            const uri = surface.buffer[row * surface.size.width + col].link.uri;
            if (uri.len == 0) continue;
            found = true;
            try std.testing.expectEqualStrings(uri, regions.hit(@intCast(row), @intCast(col)).?);
        }
    }
    try std.testing.expect(found);
}
