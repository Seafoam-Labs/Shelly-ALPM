const pane_focus = @import("components/pane_focus.zig");
const styles = @import("components/styles.zig");
const commands = @import("../commands.zig");
const std = @import("std");
const Border = @import("components/border.zig");
const diagnostics = @import("diagnostics");
const translations = @import("../services/translations.zig");
const copy = @import("../i18n/copy.zig");
const error_copy = @import("../i18n/error_copy.zig");
const vxfw = @import("vaxis").vxfw;
const data = @import("../models/flatpak.zig");
const Allocator = std.mem.Allocator;
const formatSize = @import("components/detail_format.zig").formatSize;
const detail_fields = @import("components/detail_fields.zig");
const link_regions = @import("components/link_regions.zig");

pub const Row = union(enum) {
    catalog: *const data.AppstreamApp,
    installed: *const data.Flatpak,

    pub fn matches(self: Row, query: []const u8) bool {
        return switch (self) {
            .catalog => |app| contains(app.Id, query) or contains(app.Name, query) or contains(app.Summary, query),
            .installed => |app| contains(app.Id, query) or contains(app.Name, query) or contains(app.Summary, query) or contains(app.Remote, query) or contains(app.InstallationId, query),
        };
    }

    pub fn sameIdentity(self: Row, other: Row) bool {
        return switch (self) {
            .catalog => |app| other == .catalog and std.mem.eql(u8, app.Id, other.catalog.Id),
            .installed => |app| other == .installed and app.InstallLevel == other.installed.InstallLevel and
                app.Kind == other.installed.Kind and std.mem.eql(u8, app.Id, other.installed.Id) and
                std.mem.eql(u8, app.Arch, other.installed.Arch) and std.mem.eql(u8, app.Branch, other.installed.Branch) and
                std.mem.eql(u8, app.Remote, other.installed.Remote) and std.mem.eql(u8, app.InstallationId, other.installed.InstallationId),
        };
    }

    pub fn widget(self: Row) vxfw.Widget {
        return switch (self) {
            .catalog => |app| .{ .userdata = @constCast(app), .drawFn = drawCatalog },
            .installed => |app| .{ .userdata = @constCast(app), .drawFn = drawInstalled },
        };
    }

    pub fn title(self: Row) []const u8 {
        return switch (self) {
            .catalog => |app| app.Id,
            .installed => |app| app.Id,
        };
    }

    pub fn details(self: Row, arena: Allocator) Allocator.Error![]const u8 {
        return switch (self) {
            .installed => |app| std.fmt.allocPrint(arena, "{f}\n\n{s}: {f}\n{s}: {f}\n{s}: {f}\n{s}: {s}\n{s}: {f}\n{s}: {s}\n{s}: {f}\n{s}: {f}\n{s}: {f}\n{s}: {f}\n{s}: {f}\n{s}: {s}", .{
                diagnostics.safe(app.Summary),
                translations._("Name"),
                diagnostics.safe(app.Name),
                translations._("ID"),
                diagnostics.safe(app.Id),
                translations._("Version"),
                diagnostics.safe(if (app.Version.len > 0) app.Version else translations._("Unknown")),
                translations._("Scope"),
                @tagName(app.InstallLevel),
                translations._("Installation"),
                diagnostics.safe(app.InstallationId),
                translations._("Kind"),
                @tagName(app.Kind),
                translations._("Architecture"),
                diagnostics.safe(app.Arch),
                translations._("Branch"),
                diagnostics.safe(app.Branch),
                translations._("Remote"),
                diagnostics.safe(app.Remote),
                translations._("Ref"),
                diagnostics.safe(app.Ref),
                translations._("Full ref"),
                diagnostics.safe(app.FullRef),
                translations._("Installed size"),
                try formatSize(arena, app.InstalledSize),
            }),
            .catalog => |app| blk: {
                var remotes: std.ArrayList(u8) = .empty;
                for (app.Remotes, 0..) |remote, i| {
                    const text = try std.fmt.allocPrint(arena, "{s}{f} ({s})", .{ if (i == 0) "" else ", ", diagnostics.safe(remote.Name), @tagName(remote.Scope) });
                    try remotes.appendSlice(arena, text);
                }
                break :blk std.fmt.allocPrint(arena, "{f}\n\n{s}: {f}\n{s}: {f}\n{s}: {s}\n{s}: {f}\n{s}: {f}\n{s}: {f}\n{s}: {s}\n{s}: {s}\n\n{f}\n\n{s}", .{
                    diagnostics.safe(app.Summary),
                    translations._("Name"),
                    diagnostics.safe(app.Name),
                    translations._("ID"),
                    diagnostics.safe(app.Id),
                    translations._("Version"),
                    if (data.catalogVersion(app).len > 0) data.catalogVersion(app) else translations._("Unknown"),
                    translations._("Type"),
                    diagnostics.safe(app.Type),
                    translations._("Developer"),
                    diagnostics.safe(app.DeveloperName),
                    translations._("License"),
                    diagnostics.safe(app.ProjectLicense),
                    translations._("Verified"),
                    if (app.IsVerified) translations._("Yes") else translations._("No"),
                    translations._("Remotes"),
                    remotes.items,
                    diagnostics.safe(app.Description),
                    translations._("Catalog metadata — permissions are not queried."),
                });
            },
        };
    }
};

fn contains(text: []const u8, query: []const u8) bool {
    if (query.len > text.len) return false;
    for (0..text.len - query.len + 1) |start|
        if (std.ascii.eqlIgnoreCase(text[start..][0..query.len], query)) return true;
    return false;
}

pub const View = struct {
    model: ?*@import("../model.zig").Model = null,
    result_list: ?vxfw.Widget = null,
    list_percent: u8 = 40,
    images: ?@import("image_view.zig").View = null,
    category_button: ?*vxfw.Button = null,
    category_list: ?*vxfw.ListView = null,
    category_open: bool = false,
    category: []const u8 = "",
    field: *vxfw.TextField,
    list: *vxfw.ListView,
    installed_only: bool,
    loading: bool,
    checking_backend: bool = false,
    backend_failure: ?anyerror = null,
    backend_failure_detail: []const u8 = "",
    failure: ?anyerror,
    failure_detail: []const u8 = "",
    checked: bool,
    count: usize,
    selected: ?Row = null,
    details_scroll: *vxfw.ScrollView,
    details_active: bool = false,
    list_active: bool = false,
    help: ?*@import("help_view.zig").Panel = null,

    pub fn statusText(self: View, arena: Allocator) Allocator.Error![]const u8 {
        if (self.checking_backend) return translations._("Checking Flatpak backend…");
        if (self.backend_failure) |err| return flatpakFailureText(arena, translations._("The Flatpak backend could not be checked."), err, self.backend_failure_detail);
        if (self.loading) return translations._("Loading Flatpaks…");
        if (self.failure) |err| return flatpakFailureText(arena, translations._("The Flatpak catalog could not be refreshed."), err, self.failure_detail);
        return if (self.installed_only)
            copy.countPlural(arena, "{d} installed Flatpak", "{d} installed Flatpaks", self.count, &.{})
        else
            copy.countPlural(arena, "{d} catalog app", "{d} catalog apps", self.count, &.{});
    }

    pub fn appendContent(self: View, ctx: vxfw.DrawContext, children: *std.ArrayList(vxfw.SubSurface)) Allocator.Error!void {
        const arena = ctx.arena;
        const max = ctx.max.size();
        if (max.width < 2 or max.height < 3) return;
        const split = max.width >= 64;
        const left_w: u16 = if (split) @import("components/split_layout.zig").listWidth(max.width, self.list_percent) else max.width;
        const right_w = if (split) max.width - left_w else max.width;
        const list_width = left_w -| @as(u16, if (split) 1 else 0);
        const search_height: u16 = if (max.width >= 2 and max.height >= 8) 3 else 1;
        const selector_label = if (self.category_button != null) try std.fmt.allocPrint(arena, "{f} ▾", .{diagnostics.safe(if (self.category.len == 0) translations._("All categories") else self.category)}) else "";
        const selector_label_width: u16 = if (self.category_button != null) @intCast(ctx.stringWidth(selector_label)) else 0;
        const selector_width: u16 = if (self.category_button != null) @min(list_width, @max(21, selector_label_width + 2)) else 0;
        const selector_border = search_height == 3 and selector_width >= selector_label_width + 2;
        const has_selector = self.category_button != null;
        const side_by_side = !has_selector or list_width >= selector_width + 12;
        const search_width = if (has_selector and side_by_side) list_width -| selector_width -| 1 else list_width;
        const search_row: u16 = if (side_by_side) 1 else 1 + search_height;
        const list_row = 1 + search_height + @as(u16, if (side_by_side) 0 else search_height);
        const list_height = max.height -| (list_row + 1);
        const pane_row: u16 = 1;
        const pane_height = max.height -| (pane_row + 1);
        const show_pane = split or (!self.category_open and self.details_active) or self.help != null;
        if (split or !show_pane) {
            var search_border: Border = .{ .child = self.field.widget(), .focused = !self.list_active and !self.details_active };
            try children.append(arena, .{
                .origin = .{ .row = @intCast(search_row), .col = 0 },
                .surface = if (search_height == 3)
                    try search_border.draw(ctx.withConstraints(.{ .width = search_width, .height = search_height }, .{ .width = search_width, .height = search_height }))
                else
                    try self.field.draw(ctx.withConstraints(.{}, .{ .width = search_width, .height = search_height })),
            });
            if (split) try pane_focus.attach(ctx, &children.items[children.items.len - 1].surface, self.model, .flatpak, .search);
            if (self.category_button) |button| {
                button.label = selector_label;
                var border: Border = .{ .child = categoryButtonWidget(button) };
                const selector_ctx = ctx.withConstraints(.{ .width = selector_width, .height = search_height }, .{ .width = selector_width, .height = search_height });
                try children.append(arena, .{ .origin = .{ .row = 1, .col = if (side_by_side) @intCast(search_width + 1) else 0 }, .surface = if (selector_border) try border.draw(selector_ctx) else try categoryButtonWidget(button).draw(selector_ctx) });
            }
            const message = try self.contentMessage(arena);
            var label: vxfw.Text = .{ .text = message orelse "", .style = styles.secondary };
            const labels = [_]Border.BorderLabel{.{ .text = if (self.installed_only) translations._("Installed Flatpaks") else translations._("Flatpak applications"), .alignment = .top_left }};
            const content = if (message != null) label.widget() else self.result_list orelse self.list.widget();
            var border: Border = .{ .child = content, .labels = &labels, .focused = self.list_active and !self.details_active };
            if (list_height > 0) try children.append(arena, .{
                .origin = .{ .row = @intCast(list_row), .col = 0 },
                .surface = if (list_width >= 2 and list_height >= 2)
                    try border.draw(ctx.withConstraints(.{ .width = list_width, .height = list_height }, .{ .width = list_width, .height = list_height }))
                else
                    try content.draw(ctx.withConstraints(.{}, .{ .width = list_width, .height = list_height })),
            });
            if (split and list_height > 0) try pane_focus.attach(ctx, &children.items[children.items.len - 1].surface, self.model, .flatpak, .results);
        }
        if (show_pane and pane_height >= 2 and right_w >= 2) {
            const pane_ctx = ctx.withConstraints(.{}, .{ .width = right_w, .height = pane_height });
            const surface = if (self.help) |panel|
                try panel.draw(pane_ctx)
            else blk: {
                const title = if (self.selected) |pkg| try std.fmt.allocPrint(arena, "{f}", .{diagnostics.safe(switch (pkg) {
                    .catalog => |app| if (app.Name.len > 0) app.Name else app.Id,
                    .installed => |app| if (app.Name.len > 0) app.Name else app.Id,
                })}) else translations._("Flatpak details");
                const labels = [_]Border.BorderLabel{.{ .text = title, .alignment = .top_left }};
                var empty: vxfw.Text = .{ .text = if (self.loading) (if (split) "" else translations._("Loading Flatpaks…")) else translations._("Select a result to see details.") };
                const details = try arena.create(DetailsBody);
                details.* = .{ .scroll = self.details_scroll, .images = self.images };
                var border: Border = .{
                    .child = if (self.selected != null and !self.loading) details.widget() else empty.widget(),
                    .labels = &labels,
                    .focused = self.details_active,
                };
                break :blk try border.draw(pane_ctx.withConstraints(.{ .width = right_w, .height = pane_height }, .{ .width = right_w, .height = pane_height }));
            };
            try children.append(arena, .{ .origin = .{ .row = @intCast(pane_row), .col = if (split) @intCast(left_w) else 0 }, .surface = surface });
            if (split) try pane_focus.attach(ctx, &children.items[children.items.len - 1].surface, self.model, .flatpak, .details);
        }
        if (self.category_open and self.category_list != null and self.help == null) {
            const popup_height = @min(@as(u16, 14), max.height -| (1 + search_height + 1));
            if (popup_height >= 3 and list_width >= 3) {
                const labels = [_]Border.BorderLabel{.{ .text = translations._("Categories"), .alignment = .top_left }};
                var menu: Border = .{ .child = self.category_list.?.widget(), .labels = &labels };
                try children.append(arena, .{ .origin = .{ .row = @intCast(1 + search_height), .col = 0 }, .z_index = 3, .surface = try menu.draw(ctx.withConstraints(.{ .width = list_width, .height = popup_height }, .{ .width = list_width, .height = popup_height })) });
            }
        }
    }
    fn contentMessage(self: View, arena: Allocator) Allocator.Error!?[]const u8 {
        if (self.checking_backend) return translations._("Checking Flatpak backend…");
        if (self.backend_failure != null) return translations._("Flatpak is enabled, but its backend could not be used. Install the Shelly Flatpak backend to use this source.");
        if (self.loading) return translations._("Loading Flatpaks…");
        if (self.failure) |err| return try flatpakFailureText(arena, translations._("The Flatpak catalog could not be refreshed."), err, self.failure_detail);
        if (!self.checked) return translations._("Flatpak list not loaded yet.");
        if (self.count == 0) return translations._("No Flatpaks match. Catalogs reflect configured remotes and cached metadata.");
        return null;
    }
};

fn flatpakFailureText(arena: Allocator, problem: []const u8, err: anyerror, detail: []const u8) Allocator.Error![]const u8 {
    if (detail.len > 0) return error_copy.render(arena, .{ .component = "Flatpak", .problem = problem, .cause = detail }, false);
    return error_copy.render(arena, error_copy.describe("Flatpak", problem, err), false);
}

fn drawCatalog(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const app: *const data.AppstreamApp = @ptrCast(@alignCast(ptr));
    const version = data.catalogVersion(app);
    var spans = [_]vxfw.RichText.TextSpan{
        .{ .text = if (app.Installed) "● " else "  ", .style = .{ .fg = .{ .index = 2 } } },
        .{ .text = try std.fmt.allocPrint(ctx.arena, "{f}", .{diagnostics.safe(if (app.Name.len > 0) app.Name else app.Id)}), .style = .{ .bold = true } },
        .{ .text = "", .style = styles.secondary },
    };
    var count: usize = 2;
    if (version.len > 0) {
        spans[2] = .{ .text = try std.fmt.allocPrint(ctx.arena, "  {s}", .{version}), .style = styles.secondary };
        count = 3;
    }
    var label: vxfw.RichText = .{ .text = spans[0..count], .softwrap = false, .overflow = .ellipsis };
    return label.draw(ctx);
}

fn drawInstalled(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const app: *const data.Flatpak = @ptrCast(@alignCast(ptr));
    const name = try std.fmt.allocPrint(ctx.arena, "{f}", .{diagnostics.safe(if (app.Name.len > 0) app.Name else app.Id)});
    const name_width = if (app.Version.len > 0) try std.fmt.allocPrint(ctx.arena, "{s} ({s})", .{ name, app.Version }) else name;
    const spans = [_]vxfw.RichText.TextSpan{
        .{ .text = "● ", .style = .{ .fg = .{ .index = 2 } } },
        .{ .text = name_width, .style = .{ .bold = true } },
        .{ .text = try std.fmt.allocPrint(ctx.arena, " ({s})", .{@tagName(app.InstallLevel)}), .style = styles.secondary },
    };
    var label: vxfw.RichText = .{ .text = &spans, .softwrap = false, .overflow = .ellipsis };
    return label.draw(ctx);
}

/// The source step occupies the same reserved bottom area as authentication.
pub fn drawInstallChoices(ctx: vxfw.DrawContext, app: *const data.AppstreamApp, selected: usize) Allocator.Error!vxfw.Surface {
    const size = ctx.max.size();
    const framed = size.width >= 2 and size.height >= 3;
    const inner_height = size.height -| @as(u16, if (framed) 2 else 0);
    var lines: std.ArrayList(u8) = .empty;
    if (inner_height >= 3) try lines.appendSlice(ctx.arena, translations._("Choose a remote and installation scope.\n\n"));
    const capacity = @max(@as(usize, 1), inner_height -| @as(u16, if (inner_height >= 3) 2 else 0));
    const start = @min(selected -| (capacity / 2), app.Remotes.len -| capacity);
    for (start..@min(app.Remotes.len, start + capacity)) |index| {
        const remote = app.Remotes[index];
        try lines.appendSlice(ctx.arena, try std.fmt.allocPrint(ctx.arena, "{s} {f} ({s})\n", .{ if (index == selected) ">" else " ", diagnostics.safe(remote.Name), @tagName(remote.Scope) }));
    }
    var text: vxfw.Text = .{ .text = lines.items, .softwrap = false, .overflow = .ellipsis };
    if (!framed) return text.draw(ctx);
    const version = data.catalogVersion(app);
    const title = if (version.len > 0)
        try copy.format(ctx.arena, translations._("Install {s0} — {s1}"), &.{ .{ .str = try diagnostics.sanitizeAlloc(ctx.arena, app.Id) }, .{ .str = version } })
    else
        try copy.format(ctx.arena, translations._("Install {s} — Remote"), &.{.{ .str = try diagnostics.sanitizeAlloc(ctx.arena, app.Id) }});
    const labels = [_]Border.BorderLabel{.{ .text = title, .alignment = .top_left }};
    var border: Border = .{ .child = text.widget(), .labels = &labels };
    return border.draw(ctx.withConstraints(size, .{ .width = size.width, .height = size.height }));
}

pub fn drawDetails(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const row: *const Row = @ptrCast(@alignCast(ptr));
    var fields: std.ArrayList(detail_fields.Field) = .empty;
    try appendFields(ctx.arena, row.*, &fields);
    return detail_fields.draw(.{ .userdata = ptr, .drawFn = drawDetails }, ctx, fields.items);
}

pub fn drawDetailsLinked(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const details: *const link_regions.DetailsContext = @ptrCast(@alignCast(ptr));
    const row: *const Row = @ptrCast(@alignCast(details.data));
    var fields: std.ArrayList(detail_fields.Field) = .empty;
    try appendFields(ctx.arena, row.*, &fields);
    return detail_fields.drawWithLinks(.{
        .userdata = ptr,
        .drawFn = drawDetailsLinked,
        .eventHandler = link_regions.contextEvent,
    }, ctx, fields.items, details.regions);
}

fn appendFields(arena: Allocator, row: Row, fields: *std.ArrayList(detail_fields.Field)) Allocator.Error!void {
    switch (row) {
        .installed => |app| {
            try fields.appendSlice(arena, &.{
                .{ .label = translations._("Description"), .value = app.Summary },
                .{ .label = translations._("Name"), .value = app.Name, .gap = true },
                .{ .label = translations._("ID"), .value = app.Id },
                .{ .label = translations._("Version"), .value = if (app.Version.len > 0) app.Version else translations._("Unknown") },
                .{ .label = translations._("Scope"), .value = @tagName(app.InstallLevel) },
                .{ .label = translations._("Installation"), .value = app.InstallationId },
                .{ .label = translations._("Kind"), .value = @tagName(app.Kind) },
                .{ .label = translations._("Architecture"), .value = app.Arch },
                .{ .label = translations._("Branch"), .value = app.Branch },
                .{ .label = translations._("Remote"), .value = app.Remote },
                .{ .label = translations._("Ref"), .value = app.Ref },
                .{ .label = translations._("Full ref"), .value = app.FullRef },
                .{ .label = translations._("Size"), .value = try formatSize(arena, app.InstalledSize) },
            });
            try appendUrls(arena, fields, app.Urls);
        },
        .catalog => |app| {
            try fields.appendSlice(arena, &.{
                .{ .label = translations._("Summary"), .value = app.Summary },
                .{ .label = translations._("Description"), .value = app.Description, .gap = true },
                .{ .label = translations._("Name"), .value = app.Name, .gap = true },
                .{ .label = translations._("ID"), .value = app.Id },
                .{ .label = translations._("Version"), .value = if (data.catalogVersion(app).len > 0) data.catalogVersion(app) else translations._("Unknown") },
                .{ .label = translations._("Installed"), .value = if (app.Installed) translations._("Yes") else translations._("No") },
                .{ .label = translations._("Type"), .value = app.Type },
                .{ .label = translations._("Developer"), .value = app.DeveloperName },
                .{ .label = translations._("License"), .value = app.ProjectLicense },
                .{ .label = translations._("Verified"), .value = if (app.IsVerified) translations._("Yes") else translations._("No") },
            });
            try appendUrls(arena, fields, app.Urls);
            try detail_fields.listField(arena, fields, translations._("Categories"), app.Categories);
            for (app.Remotes, 0..) |remote, i| try fields.append(arena, .{ .label = if (i == 0) translations._("Remotes") else "", .value = try std.fmt.allocPrint(arena, "{s} ({s})", .{ remote.Name, @tagName(remote.Scope) }) });
        },
    }
}

fn appendUrls(arena: Allocator, fields: *std.ArrayList(detail_fields.Field), urls: data.AppstreamUrls) Allocator.Error!void {
    try appendUrl(arena, fields, translations._("Homepage"), urls.homepage);
    try appendUrl(arena, fields, translations._("Bug tracker"), urls.bugtracker);
    try appendUrl(arena, fields, translations._("Donation"), urls.donation);
    try appendUrl(arena, fields, translations._("Translate"), urls.translate);
    try appendUrl(arena, fields, translations._("Source code"), urls.vcs_browser);
    try appendUrl(arena, fields, translations._("Help"), urls.help);
    try appendUrl(arena, fields, translations._("FAQ"), urls.faq);
    try appendUrl(arena, fields, translations._("Contact"), urls.contact);
    try appendUrl(arena, fields, translations._("Contribute"), urls.contribute);
    try appendUrl(arena, fields, translations._("Media"), urls.media);
}

fn appendUrl(arena: Allocator, fields: *std.ArrayList(detail_fields.Field), label: []const u8, value: []const u8) Allocator.Error!void {
    if (value.len == 0) return;
    try fields.append(arena, .{ .label = label, .value = value, .preserve_url = true });
}

/// Borrows catalog category names. Model owns the options and handles selection.
pub const CategoryOption = struct {
    name: []const u8,
    userdata: *anyopaque,
    onSelect: *const fn (*anyopaque, *vxfw.EventContext, []const u8) anyerror!void,

    pub fn widget(self: *const CategoryOption) vxfw.Widget {
        return .{ .userdata = @constCast(self), .drawFn = draw, .eventHandler = event };
    }
    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const CategoryOption = @ptrCast(@alignCast(ptr));
        var text: vxfw.Text = .{ .text = try std.fmt.allocPrint(ctx.arena, "{f}", .{diagnostics.safe(if (self.name.len == 0) translations._("All categories") else self.name)}), .softwrap = false, .overflow = .ellipsis };
        var surface = try text.draw(ctx.withConstraints(.{}, .{ .width = ctx.max.width orelse ctx.min.width, .height = 1 }));
        surface.widget = self.widget();
        try styles.hoverLabel(ctx.arena, &surface);
        return surface;
    }
    fn event(ptr: *anyopaque, ctx: *vxfw.EventContext, value: vxfw.Event) anyerror!void {
        if (value != .mouse or !commands.Mouse.primaryPress(value.mouse)) return;
        const self: *const CategoryOption = @ptrCast(@alignCast(ptr));
        try self.onSelect(self.userdata, ctx, self.name);
        return ctx.consumeAndRedraw();
    }
};

pub fn categoryButtonWidget(button: *vxfw.Button) vxfw.Widget {
    return .{ .userdata = button, .drawFn = drawCategoryButton, .eventHandler = categoryButtonEvent };
}
fn drawCategoryButton(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const button: *vxfw.Button = @ptrCast(@alignCast(ptr));
    var surface = try button.draw(ctx);
    surface.widget = categoryButtonWidget(button);
    return surface;
}
fn categoryButtonEvent(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
    const button: *vxfw.Button = @ptrCast(@alignCast(ptr));
    const consumed = ctx.consume_event;
    try button.handleEvent(ctx, event);
    if (event == .mouse_enter) ctx.consume_event = consumed;
}

/// Screenshots stay fixed while metadata scrolls independently below them.
const DetailsBody = struct {
    scroll: *vxfw.ScrollView,
    images: ?@import("image_view.zig").View,
    fn widget(self: *DetailsBody) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw };
    }
    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *DetailsBody = @ptrCast(@alignCast(ptr));
        const size = ctx.max.size();
        const image_height: u16 = if (self.images != null and @import("components/split_layout.zig").imagesFit(size.width, size.height)) @max(4, size.height / 2) else 0;
        const details_row = if (image_height > 0) image_height + 1 else 0;
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        if (image_height > 0) try children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = 0 }, .surface = try self.images.?.draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = image_height })) });
        try children.append(ctx.arena, .{ .origin = .{ .row = @intCast(details_row), .col = 0 }, .surface = try self.scroll.draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = size.height - details_row })) });
        return .{ .size = size, .widget = self.widget(), .buffer = &.{}, .children = children.items };
    }
};

test "reserved source panel keeps the chosen remote visible with many remotes" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var remotes: [20]data.Remote = @splat(.{ .Name = "other", .Scope = .system });
    remotes[19].Name = "last-selected";
    const app: data.AppstreamApp = .{ .Id = "org.example.Editor", .Remotes = &remotes, .Releases = &.{.{ .Version = "1.2.3" }} };
    const Collect = struct {
        fn text(alloc: Allocator, output: *std.ArrayList(u8), surface: vxfw.Surface) Allocator.Error!void {
            for (surface.buffer) |cell| try output.appendSlice(alloc, cell.char.grapheme);
            for (surface.children) |child| try text(alloc, output, child.surface);
        }
    };
    for ([_]u16{ 3, 4, 8 }) |height| {
        const surface = try drawInstallChoices(.{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = height }, .cell_size = .{ .width = 10, .height = 20 } }, &app, 19);
        try std.testing.expectEqual(@as(u16, 80), surface.size.width);
        try std.testing.expectEqual(height, surface.size.height);
        var output: std.ArrayList(u8) = .empty;
        try Collect.text(arena.allocator(), &output, surface);
        try std.testing.expect(std.mem.indexOf(u8, output.items, "> last-selected (system)") != null);
        try std.testing.expect(std.mem.indexOf(u8, output.items, "1.2.3") != null);
    }
}

test "linked Flatpak details expose AppStream URL regions" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var regions = link_regions.LinkRegions.init(std.testing.allocator);
    defer regions.deinit();
    var app: data.AppstreamApp = .{
        .Id = "org.example.Editor",
        .Name = "Editor",
        .Urls = .{
            .homepage = "https://example.test",
            .bugtracker = "https://example.test/issues",
        },
    };
    var row: Row = .{ .catalog = &app };
    const details: link_regions.DetailsContext = .{ .data = &row, .regions = &regions };
    const surface = try drawDetailsLinked(@constCast(&details), .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 48, .height = null },
        .cell_size = .{ .width = 10, .height = 20 },
    });
    var found = false;
    for (0..surface.size.height) |row_index| {
        for (0..surface.size.width) |col| {
            const uri = surface.buffer[row_index * surface.size.width + col].link.uri;
            if (uri.len == 0) continue;
            found = true;
            try std.testing.expectEqualStrings(uri, regions.hit(@intCast(row_index), @intCast(col)).?);
        }
    }
    try std.testing.expect(found);
}

test "linked installed Flatpak details expose inherited URL regions" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var regions = link_regions.LinkRegions.init(std.testing.allocator);
    defer regions.deinit();
    var app: data.Flatpak = .{
        .Id = "org.example.Editor",
        .Name = "Editor",
        .Arch = "x86_64",
        .Branch = "stable",
        .Remote = "flathub",
        .Urls = .{ .homepage = "https://example.test" },
    };
    var row: Row = .{ .installed = &app };
    const details: link_regions.DetailsContext = .{ .data = &row, .regions = &regions };
    const surface = try drawDetailsLinked(@constCast(&details), .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 48, .height = null },
        .cell_size = .{ .width = 10, .height = 20 },
    });
    var found = false;
    for (0..surface.size.height) |row_index| {
        for (0..surface.size.width) |col| {
            const uri = surface.buffer[row_index * surface.size.width + col].link.uri;
            if (uri.len == 0) continue;
            found = true;
            try std.testing.expectEqualStrings(uri, regions.hit(@intCast(row_index), @intCast(col)).?);
        }
    }
    try std.testing.expect(found);
}

test "installed Flatpak identity distinguishes named installations" {
    const a: data.Flatpak = .{ .Id = "org.example.App", .InstallationId = "extra" };
    var b = a;
    b.InstallationId = "other";
    const row: Row = .{ .installed = &a };
    try std.testing.expect(!row.sameIdentity(.{ .installed = &b }));
    try std.testing.expect(row.matches("extra"));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(std.mem.indexOf(u8, try row.details(arena.allocator()), "Installation: extra") != null);
}
