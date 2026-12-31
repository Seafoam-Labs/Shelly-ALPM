const pane_focus = @import("components/pane_focus.zig");
const styles = @import("components/styles.zig");
const commands = @import("../commands.zig");
const std = @import("std");
const Border = @import("components/border.zig");
const diagnostics = @import("diagnostics");
const translations = @import("../services/translations.zig");
const error_copy = @import("../i18n/error_copy.zig");
const vxfw = @import("vaxis").vxfw;
const Allocator = std.mem.Allocator;
const AppImage = @import("../models/appimage.zig").AppImage;
const HeaderIcons = @import("../models/settings.zig").HeaderIcons;
const detail_fields = @import("components/detail_fields.zig");
const link_regions = @import("components/link_regions.zig");
const detail_format = @import("components/detail_format.zig");

pub fn drawRow(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const app: *const AppImage = @ptrCast(@alignCast(ptr));
    var spans = [_]vxfw.RichText.TextSpan{
        .{ .text = try std.fmt.allocPrint(ctx.arena, "{f}", .{diagnostics.safe(app.Name)}), .style = .{ .bold = true } },
    };
    var label: vxfw.RichText = .{ .text = &spans, .softwrap = false, .overflow = .ellipsis };
    return label.draw(ctx);
}

pub fn drawDetails(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const app: *const AppImage = @ptrCast(@alignCast(ptr));
    var fields: std.ArrayList(detail_fields.Field) = .empty;
    try appendFields(ctx.arena, app, &fields, .auto);
    return detail_fields.draw(.{ .userdata = ptr, .drawFn = drawDetails }, ctx, fields.items);
}

pub fn drawDetailsLinked(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const details: *const link_regions.DetailsContext = @ptrCast(@alignCast(ptr));
    const app: *const AppImage = @ptrCast(@alignCast(details.data));
    var fields: std.ArrayList(detail_fields.Field) = .empty;
    try appendFields(ctx.arena, app, &fields, details.display);
    return detail_fields.drawWithLinks(.{
        .userdata = ptr,
        .drawFn = drawDetailsLinked,
        .eventHandler = link_regions.contextEvent,
    }, ctx, fields.items, details.regions);
}

fn appendFields(arena: Allocator, app: *const AppImage, fields: *std.ArrayList(detail_fields.Field), display: detail_format.FileSizeDisplay) Allocator.Error!void {
    try fields.appendSlice(arena, &.{
        .{ .label = translations._("Name"), .value = app.Name },
        .{ .label = translations._("Version"), .value = app.Version, .gap = true },
        .{ .label = translations._("Description"), .value = if (app.Description.len > 0) app.Description else translations._("No description.") },
        .{ .label = translations._("Update type"), .value = app.UpdateType.toCliString() },
    });

    const hosted = switch (app.UpdateType) {
        .GitHub, .GitLab, .Codeberg => true,
        .None, .StaticUrl, .Forgejo, .Zsync => false,
    };
    if (hosted) {
        if (app.RepoOwner != null and app.RepoName != null and app.RepoOwner.?.len > 0 and app.RepoName.?.len > 0) {
            const owner = app.RepoOwner.?;
            const repo = app.RepoName.?;
            try fields.append(arena, .{ .label = translations._("Repository"), .value = try std.fmt.allocPrint(arena, "{s}/{s}", .{ owner, repo }) });
        } else if (app.UpdateURl.len > 0) {
            try fields.append(arena, .{ .label = translations._("Update URL"), .value = app.UpdateURl, .preserve_url = true });
        }
    } else if (app.UpdateURl.len > 0) {
        try fields.append(arena, .{ .label = translations._("Update URL"), .value = app.UpdateURl, .preserve_url = true });
    }

    if (hosted or app.UpdateType == .Forgejo)
        try fields.append(arena, .{ .label = translations._("Prereleases"), .value = if (app.AllowPrerelease) translations._("Yes") else translations._("No") });

    if (app.Path) |path| if (path.len > 0)
        try fields.append(arena, .{ .label = translations._("Install path"), .value = path });

    try fields.appendSlice(arena, &.{
        .{ .label = translations._("Size on disk"), .value = try detail_format.formatSizeFor(arena, display, app.SizeOnDisk), .gap = true },
    });
}

test "details render representative and sparse metadata at normal and narrow widths" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var representative = AppImage{
        .Name = "Blender",
        .Version = "4.2.0",
        .Description = "3D modeling and rendering suite.",
        .SizeOnDisk = 268435456,
        .UpdateURl = "seafoam-labs/blender",
        .RepoOwner = "seafoam-labs",
        .RepoName = "blender",
        .UpdateType = .GitHub,
        .AllowPrerelease = false,
        .Path = "/home/user/.local/bin/blender.AppImage",
    };
    var sparse = AppImage{ .Name = "Editor", .UpdateType = .Zsync, .UpdateURl = "zsync|https://nightly.example.dev/latest/Editor.AppImage.zsync" };

    const collect = struct {
        fn text(alloc: Allocator, output: *std.ArrayList(u8), surface: vxfw.Surface) Allocator.Error!void {
            for (surface.buffer) |cell| try output.appendSlice(alloc, cell.char.grapheme);
            for (surface.children) |child| try text(alloc, output, child.surface);
        }
    };

    for ([_]u16{ 64, 24 }) |width| {
        var rendered: std.ArrayList(u8) = .empty;

        const representative_surface = try drawDetails(&representative, .{
            .arena = arena.allocator(),
            .min = .{ .width = width },
            .max = .{},
            .cell_size = .{ .width = 10, .height = 20 },
        });
        try collect.text(arena.allocator(), &rendered, representative_surface);

        try std.testing.expect(std.mem.indexOf(u8, rendered.items, "Blender") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered.items, "4.2.0") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered.items, "3D modeling") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered.items, "seafoam-labs/blender") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered.items, "AppImage") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered.items, "256.00 MiB") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered.items, "GitHub") != null);

        rendered.clearRetainingCapacity();
        const sparse_surface = try drawDetails(&sparse, .{
            .arena = arena.allocator(),
            .min = .{ .width = width },
            .max = .{},
            .cell_size = .{ .width = 10, .height = 20 },
        });
        try collect.text(arena.allocator(), &rendered, sparse_surface);

        try std.testing.expect(std.mem.indexOf(u8, rendered.items, "Editor") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered.items, "Zsync") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered.items, "nightly") != null);
    }
}

test "row renders the name and clips long names to the available width" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const short = AppImage{ .Name = "Kate" };
    const long = AppImage{ .Name = "A-Very-Long-Application-Name-That-Exceeds-The-Cell-Width-Many-Times" };

    const collect = struct {
        fn text(alloc: Allocator, output: *std.ArrayList(u8), surface: vxfw.Surface) Allocator.Error!void {
            for (surface.buffer) |cell| try output.appendSlice(alloc, cell.char.grapheme);
            for (surface.children) |child| try text(alloc, output, child.surface);
        }
    };

    const short_surface = try drawRow(@constCast(&short), .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 20 },
        .cell_size = .{ .width = 10, .height = 20 },
    });
    var rendered: std.ArrayList(u8) = .empty;
    try collect.text(arena.allocator(), &rendered, short_surface);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "Kate") != null);

    const clipped = try drawRow(@constCast(&long), .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 12 },
        .cell_size = .{ .width = 10, .height = 20 },
    });
    try std.testing.expect(clipped.size.width <= 12);
    rendered.clearRetainingCapacity();
    try collect.text(arena.allocator(), &rendered, clipped);
    try std.testing.expect(std.mem.indexOf(u8, rendered.items, "Many-Times") == null);
}

const DetailsBody = struct {
    scroll: *vxfw.ScrollView,
    fn widget(self: *DetailsBody) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw };
    }
    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *DetailsBody = @ptrCast(@alignCast(ptr));
        const size = ctx.max.size();
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        try children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = 0 }, .surface = try self.scroll.draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = size.height })) });
        return .{ .size = size, .widget = self.widget(), .buffer = &.{}, .children = children.items };
    }
};

pub const View = struct {
    model: ?*@import("../model.zig").Model = null,
    result_list: ?vxfw.Widget = null,
    state: *@import("../models/appimage_model.zig").State,
    list_percent: u8 = 40,
    help: ?*@import("help_view.zig").Panel = null,

    pub fn contentMessage(self: View, arena: Allocator) Allocator.Error!?[]const u8 {
        if (self.state.items().len > 0) return null;
        if (self.state.failure) |err| {
            const problem = translations._("The installed AppImage list could not be loaded.");
            if (self.state.failure_detail.len > 0) return try error_copy.render(arena, .{ .component = translations._("AppImage"), .problem = problem, .cause = self.state.failure_detail }, false);
            return try error_copy.render(arena, error_copy.describe(translations._("AppImage"), problem, err), false);
        }
        if (self.state.load != null and self.state.items().len == 0) return translations._("Loading AppImages…");
        if (self.state.items().len == 0) return translations._("No installed AppImages.");
        return null;
    }

    pub fn appendContent(self: View, ctx: vxfw.DrawContext, children: *std.ArrayList(vxfw.SubSurface)) Allocator.Error!void {
        const arena = ctx.arena;
        const size = ctx.max.size();
        if (size.width < 2 or size.height < 4) return;
        const split = size.width >= 64;
        const left_w: u16 = if (split) @import("components/split_layout.zig").listWidth(size.width, self.list_percent) else size.width;
        const right_w = if (split) size.width - left_w else size.width;
        const list_width = left_w -| @as(u16, if (split) 1 else 0);
        const pane_height = size.height -| 2;
        const show_pane = split or self.state.details_active or self.help != null;
        if (split or !show_pane) {
            const message = try self.contentMessage(arena);
            var label: vxfw.Text = .{ .text = message orelse "", .style = styles.secondary };
            const labels = [_]Border.BorderLabel{.{ .text = translations._("Installed AppImages"), .alignment = .top_left }};
            const content = if (message != null) label.widget() else self.result_list orelse self.state.list_view.widget();
            var border: Border = .{ .child = content, .labels = &labels, .focused = self.state.list_active and !self.state.details_active and self.help == null };
            if (list_width >= 2 and pane_height >= 2)
                try children.append(arena, .{ .origin = .{ .row = 1, .col = 0 }, .surface = try border.draw(ctx.withConstraints(.{ .width = list_width, .height = pane_height }, .{ .width = list_width, .height = pane_height })) })
            else
                try children.append(arena, .{ .origin = .{ .row = 1, .col = 0 }, .surface = try content.draw(ctx.withConstraints(.{}, .{ .width = list_width, .height = pane_height })) });
            if (split) try pane_focus.attach(ctx, &children.items[children.items.len - 1].surface, self.model, .appimage, .results);
        }
        if (show_pane and pane_height >= 2 and right_w >= 2) {
            const pane_ctx = ctx.withConstraints(.{}, .{ .width = right_w, .height = pane_height });
            const surface = if (self.help) |panel|
                try panel.draw(pane_ctx)
            else blk: {
                const labels = [_]Border.BorderLabel{.{ .text = if (self.state.source_open) translations._("Configure update source") else translations._("AppImage details"), .alignment = .top_left }};
                const loading = self.state.load != null and self.state.items().len == 0;
                var empty: vxfw.Text = .{ .text = if (loading) (if (split) "" else translations._("Loading AppImages…")) else translations._("Select an AppImage to see details.") };
                const details = try arena.create(DetailsBody);
                details.* = .{ .scroll = &self.state.details_scroll };
                const editor = try arena.create(SourceEditor);
                editor.* = .{ .draft = self.state.source_draft };
                var border: Border = .{
                    .child = if (self.state.source_open) editor.widget() else if (self.state.selected() != null and !loading) details.widget() else empty.widget(),
                    .labels = &labels,
                    .focused = self.state.details_active,
                };
                break :blk try border.draw(pane_ctx.withConstraints(.{ .width = right_w, .height = pane_height }, .{ .width = right_w, .height = pane_height }));
            };
            try children.append(arena, .{ .origin = .{ .row = 1, .col = if (split) @intCast(left_w) else 0 }, .surface = surface });
            if (split) try pane_focus.attach(ctx, &children.items[children.items.len - 1].surface, self.model, .appimage, .details);
        }
    }
};

const PathRow = struct {
    form: *@import("../models/appimage_model.zig").Form,
    index: usize,
    icons: HeaderIcons,

    fn widget(self: *PathRow) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw, .eventHandler = event };
    }
    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *PathRow = @ptrCast(@alignCast(ptr));
        const candidate = self.form.completion.?.candidates[self.index];
        const selected = self.form.completion_index == self.index + 1;
        var text: vxfw.Text = .{ .text = try std.fmt.allocPrint(ctx.arena, "{s}{f}{s}", .{ switch (self.icons) {
            .none => "",
            .ascii => if (candidate.is_directory) "[D] " else "[A] ",
            .nerd_font => if (candidate.is_directory) "\u{f07b}\u{2002}" else "\u{f487}\u{2002}",
        }, diagnostics.safe(if (self.form.has_parent and self.index == 0) ".." else std.fs.path.basename(std.mem.trimEnd(u8, candidate.path, "/"))), if (candidate.is_directory) "/" else "" }), .style = if (selected) styles.selected else styles.secondary, .softwrap = false, .overflow = .ellipsis, .width_basis = .parent };
        var surface = try text.draw(ctx);
        surface.widget = self.widget();
        try styles.hoverLabel(ctx.arena, &surface);
        return surface;
    }
    fn event(ptr: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
        const self: *PathRow = @ptrCast(@alignCast(ptr));

        if (input == .mouse and commands.Mouse.primaryPress(input.mouse)) {
            try commands.Mouse.selectPath(self.form, self.index);
            ctx.consumeAndRedraw();
        }
    }
};

fn pathErrorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => translations._("Permission denied. Choose a readable file or folder."),
        error.FileNotFound => translations._("This location no longer exists. Check the path and try again."),
        error.NotDir => translations._("Part of this path is not a folder. Check the path."),
        error.NotAFile, error.IsDir => translations._("Choose an AppImage file to install."),
        error.WrongExtension => translations._("Choose a file ending in .AppImage."),
        error.EmptyPath => translations._("Enter a path or select an AppImage."),
        error.InvalidPath, error.BadPathName => translations._("This path contains invalid characters. Correct it and try again."),
        error.NameTooLong => translations._("This path is too long. Try a shorter path."),
        error.SymLinkLoop => translations._("This path contains a link loop. Choose another path."),
        error.OutOfMemory, error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => translations._("Not enough resources to open this location. Try again later."),
        else => translations._("Could not read this location. Check the path and try again."),
    };
}

pub fn drawInstall(form: *@import("../models/appimage_model.zig").Form, icons: HeaderIcons, ctx: vxfw.DrawContext, children: *std.ArrayList(vxfw.SubSurface)) !void {
    const size = ctx.max.size();
    if (size.width < 2 or size.height < 4) return;
    if (size.height == 4) {
        try children.append(ctx.arena, .{ .origin = .{ .row = 1, .col = 0 }, .surface = try form.field.draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = 1 })) });
        return;
    }
    var border: Border = .{ .child = form.field.widget(), .labels = &.{.{ .text = translations._("Install AppImage"), .alignment = .top_left }}, .focused = form.editing_path };
    try children.append(ctx.arena, .{ .origin = .{ .row = 1, .col = 0 }, .surface = try border.draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = 3 })) });
    if (size.height <= 5) return;
    const status: ?[]const u8 = if (form.failure) |err| pathErrorMessage(err) else if (form.job != null) translations._("Loading…") else null;
    const content_row: u16 = if (status != null) 5 else 4;
    if (status) |message| {
        var hint: vxfw.Text = .{ .text = message, .softwrap = false, .overflow = .ellipsis };
        try children.append(ctx.arena, .{ .origin = .{ .row = 4, .col = 0 }, .surface = try hint.draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = 1 })) });
    }
    const body = try ctx.arena.create(BrowserBody);
    body.* = .{ .form = form, .icons = icons };
    var files: Border = .{
        .child = body.widget(),
        .focused = !form.editing_path,
    };
    const height = size.height -| (content_row + 1);
    if (height > 0) try children.append(ctx.arena, .{ .origin = .{ .row = @intCast(content_row), .col = 0 }, .surface = if (height >= 2) try files.draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = height })) else try body.widget().draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = height })) });
}

const BrowserBody = struct {
    form: *@import("../models/appimage_model.zig").Form,
    icons: HeaderIcons,

    fn widget(self: *BrowserBody) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw };
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *BrowserBody = @ptrCast(@alignCast(ptr));
        const form = self.form;
        const icons = self.icons;
        const size = ctx.max.size();
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        if (size.width == 0 or size.height == 0) return .{ .size = size, .widget = self.widget(), .buffer = &.{}, .children = &.{} };
        if (form.completion) |completion| {
            const note_visible = completion.candidates.len == 0 or completion.truncated;
            const visible = @min(completion.candidates.len, size.height -| @as(u16, if (note_visible) 1 else 0));
            const selected = form.completion_index -| 1;
            if (selected < form.first_visible) form.first_visible = selected;
            if (visible > 0 and selected >= form.first_visible + visible) form.first_visible = selected - visible + 1;
            form.first_visible = @min(form.first_visible, completion.candidates.len - visible);
            const first = form.first_visible;
            for (first..first + visible) |index| {
                const row = try ctx.arena.create(PathRow);
                row.* = .{ .form = form, .index = index, .icons = icons };
                try children.append(ctx.arena, .{ .origin = .{ .row = @intCast(index - first), .col = 0 }, .surface = try row.widget().draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = 1 })) });
            }
            if (note_visible) {
                var note: vxfw.Text = .{ .text = if (completion.candidates.len == 0) translations._("No matching AppImages or folders.") else if (completion.truncated) translations._("Suggestions limited; type a longer path.") else "", .softwrap = false };
                try children.append(ctx.arena, .{ .origin = .{ .row = @intCast(size.height - 1), .col = 0 }, .surface = try note.draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = 1 })) });
            }
        }
        return .{ .size = size, .widget = self.widget(), .buffer = &.{}, .children = children.items };
    }
};

const SourceEditor = struct {
    draft: ?*@import("../models/appimage_model.zig").SourceDraft,
    controls: [8]?usize = @splat(null),

    fn widget(self: *SourceEditor) vxfw.Widget {
        return .{ .userdata = self, .drawFn = draw, .eventHandler = event };
    }

    fn event(ptr: *anyopaque, ctx: *vxfw.EventContext, input: vxfw.Event) !void {
        const self: *SourceEditor = @ptrCast(@alignCast(ptr));
        if (input != .mouse or !commands.Mouse.primaryPress(input.mouse) or input.mouse.row < 0) return;
        const draft = self.draft.?;
        if (draft.save_job != null) return;
        const row: usize = @intCast(input.mouse.row);
        if (row >= self.controls.len) return;
        const control = self.controls[row] orelse return;
        try commands.Mouse.activateSourceControl(draft, ctx, control);
    }

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *SourceEditor = @ptrCast(@alignCast(ptr));
        const draft = self.draft.?;
        const size = ctx.max.size();
        self.controls = @splat(null);
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        const selected_index: usize = draft.selected + 1 + @as(usize, if (draft.selected >= 2) 1 else 0);
        const texts = [_][]const u8{
            try std.fmt.allocPrint(ctx.arena, "{f}", .{diagnostics.safe(draft.name)}),
            try std.fmt.allocPrint(ctx.arena, "{s}: < {s} >", .{ translations._("Type"), draft.update_type.toCliString() }),
            if (draft.update_type == .None) translations._("Source: disabled") else translations._("Source:"),
            switch (draft.update_type) {
                .None => "",
                .GitHub, .GitLab, .Codeberg => translations._("Example: owner/repo (not a full URL)"),
                .StaticUrl => translations._("Example: https://example.org/Application.AppImage (direct download)"),
                .Forgejo => translations._("Example: https://forge.example.org/owner/repo"),
                .Zsync => translations._("Example: https://example.org/Application.AppImage.zsync"),
            },
            if (draft.hosted()) (if (draft.prerelease) translations._("[x] Allow prereleases") else translations._("[ ] Allow prereleases")) else "",
            if (draft.save_job != null) translations._("Saving…") else translations._("[Save]"),
            translations._("[Cancel]"),
            draft.error_text orelse "",
        };
        var visible: [texts.len]usize = undefined;
        var count: usize = 0;
        var selected_row: usize = 0;
        for (texts, 0..) |text, index| {
            if (text.len == 0) continue;
            if (index == selected_index) selected_row = count;
            visible[count] = index;
            count += 1;
        }
        const first = selected_row -| (size.height -| 1);
        for (visible[0..count], 0..) |index, position| {
            if (position < first or position - first >= size.height) continue;
            const text = texts[index];
            const row: i16 = @intCast(position - first);
            self.controls[position - first] = switch (index) {
                1 => 0,
                2 => 1,
                4 => 2,
                5 => 3,
                6 => 4,
                else => null,
            };
            const style = if (index == selected_index) styles.selected else styles.secondary;
            var label: vxfw.Text = .{ .text = text, .style = style, .softwrap = false, .overflow = .ellipsis, .width_basis = .parent };
            var surface = try label.draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = 1 }));
            if (self.controls[position - first] != null and draft.save_job == null and (index != 2 or draft.update_type != .None))
                try styles.hoverLabel(ctx.arena, &surface);
            try children.append(ctx.arena, .{ .origin = .{ .row = row, .col = 0 }, .surface = surface });
            if (index == 2 and draft.update_type != .None and size.width > 0) {
                const source_col: u16 = @intCast(ctx.stringWidth(translations._("Source:")) + 1);
                const col: u16 = if (size.width > source_col) source_col else 0;
                try children.append(ctx.arena, .{ .origin = .{ .row = row, .col = @intCast(col) }, .surface = try draft.field.draw(ctx.withConstraints(.{}, .{ .width = size.width - col, .height = 1 })) });
            }
        }
        return .{ .size = size, .widget = self.widget(), .buffer = &.{}, .children = children.items };
    }
};

pub fn drawConfigureButton(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
    const button: *vxfw.Button = @ptrCast(@alignCast(ptr));
    const width: u16 = @intCast(@min(ctx.max.width orelse ctx.min.width, ctx.stringWidth(button.label)));
    var surface = try button.draw(ctx.withConstraints(.{ .width = width }, .{ .width = width, .height = 1 }));
    surface.widget.drawFn = drawConfigureButton;
    return surface;
}

test "linked AppImage details expose clickable update URL regions" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var regions = link_regions.LinkRegions.init(std.testing.allocator);
    defer regions.deinit();
    var app: AppImage = .{ .Name = "demo", .UpdateURl = "https://example.org/demo.AppImage", .UpdateType = .StaticUrl };
    const details: link_regions.DetailsContext = .{ .data = &app, .regions = &regions };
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
            try std.testing.expectEqualStrings("https://example.org/demo.AppImage", regions.hit(@intCast(row), @intCast(col)).?);
        }
    }
    try std.testing.expect(found);
}
