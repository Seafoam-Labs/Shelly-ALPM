const keybindings_view = @import("keybindings_view.zig");
const styles = @import("components/styles.zig");
const commands = @import("../commands.zig");
const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Border = @import("components/border.zig");
const preferences = @import("../models/settings.zig");
const Settings = preferences.Settings;
const languages = @import("../services/languages.zig");
const translations = @import("../services/translations.zig");
const copy = @import("../i18n/copy.zig");
const error_copy = @import("../i18n/error_copy.zig");
const diagnostics = @import("diagnostics");
const Allocator = std.mem.Allocator;

pub const Action = commands.Mouse.SettingsTarget;

pub const View = struct {
    settings: Settings,
    list_percent: u8 = 40,
    help: ?*@import("help_view.zig").Panel = null,
    userdata: ?*anyopaque = null,
    on_action: ?*const fn (*anyopaque, *vxfw.EventContext, Action) anyerror!void = null,
    header_open: bool = false,
    header_selected: usize = 0,
    language_open: bool = false,
    language_selected: usize = 0,
    language_options: []const languages.Option = &.{},
    language_restart_required: bool = false,
    keybindings_open: bool = false,
    binding_selected: usize = 0,
    capturing: bool = false,
    mouse_capture: bool = false,
    binding_candidate: ?@import("../services/keybindings.zig").Config = null,
    binding_error: ?anyerror = null,
    dirty: bool = false,
    show_save_notice: bool = false,
    selected: usize,
    path: []const u8,
    home: ?[]const u8 = null,
    failure: ?anyerror,
    failure_detail: []const u8 = "",
    flatpak_checked: bool,
    flatpak_available: bool,
    checking: bool,
    busy: bool,
    pane: enum { full, controls, details } = .full,

    pub fn appendContent(self: View, ctx: vxfw.DrawContext, children: *std.ArrayList(vxfw.SubSurface)) Allocator.Error!void {
        const size = ctx.max.size();
        const body = try ctx.arena.create(View);
        body.* = self;
        const content: vxfw.Widget = .{ .userdata = body, .drawFn = drawBody };
        const labels = [_]Border.BorderLabel{.{ .text = if (self.keybindings_open) try self.bindingHeader(ctx.arena) else translations._("Settings"), .alignment = .top_left }};
        var border: Border = .{ .child = content, .labels = &labels, .style = styles.emphasis };
        const show_notice = (self.dirty or self.show_save_notice or self.language_restart_required) and size.width > 0 and size.height >= 5;
        const notice_height: u16 = @intFromBool(show_notice);
        const height = size.height -| (2 + notice_height);
        try children.append(ctx.arena, .{
            .origin = .{ .row = @intCast(1 + notice_height), .col = 0 },
            .surface = if (size.width >= 80 and height >= 10)
                try content.draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = height }))
            else if (size.width >= 2 and height >= 2)
                try border.draw(ctx.withConstraints(.{ .width = size.width, .height = height }, .{ .width = size.width, .height = height }))
            else
                try content.draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = height })),
        });
        if (show_notice) {
            const text = if (self.language_restart_required) translations._("Restart Shelly TUI to apply the language change.") else if (self.dirty) translations._("Unsaved changes") else translations._("Settings saved");
            const width: u16 = @intCast(@min(size.width, ctx.stringWidth(text)));
            try body.appendRow(ctx.withConstraints(.{}, .{ .width = width, .height = 1 }), children, 1, (size.width - width) / 2, .{ .text = text, .emphasis = true });
        }
    }

    fn backendStatus(self: View) []const u8 {
        return if (self.checking) translations._("Checking…") else if (!self.flatpak_checked) translations._("Not checked") else if (self.flatpak_available) translations._("Available") else translations._("Unavailable or check failed");
    }

    fn drawBody(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const View = @ptrCast(@alignCast(ptr));
        const size = ctx.max.size();
        if (self.pane == .full and size.width >= 80 and size.height >= 10) return self.drawSplit(ptr, ctx);
        if (self.pane == .details) return self.drawDetails(ptr, ctx);
        if (self.help) |help| if (self.pane != .controls) return help.draw(ctx);
        if (self.keybindings_open and self.pane != .controls) return keybindings_view.draw(.{ .config = self.binding_candidate orelse self.settings.keybindings, .owner = self.userdata, .mouse_capture = self.mouse_capture, .can_save = self.binding_candidate != null, .selected = self.binding_selected, .capturing = self.capturing and self.binding_candidate == null, .failure = self.binding_error orelse self.failure, .busy = self.busy }, ctx);
        const widget: vxfw.Widget = .{ .userdata = ptr, .drawFn = drawBody };
        if (size.width == 0 or size.height == 0) return .{ .size = size, .widget = widget, .buffer = &.{}, .children = &.{} };
        const width = if (self.pane == .controls) size.width else @min(size.width, 72);
        const col = (size.width - width) / 2;
        const line_ctx = ctx.withConstraints(.{}, .{ .width = width, .height = 1 });
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        const path_height: u16 = if (size.height >= 4) 1 else 0;
        const description_height: u16 = if (self.pane == .controls) 0 else if (size.height >= 10) 2 else if (size.height >= 6) 1 else 0;
        const error_height: u16 = if (self.pane == .full and size.height >= 4 and (self.failure != null or self.busy)) 1 else 0;
        const description_row = size.height - error_height - description_height;
        const form_height = description_row -| path_height;

        var rows: std.ArrayList(Row) = .empty;
        const form = [_]struct { heading: ?[]const u8 = null, control: ?usize = null }{
            .{ .heading = translations._("Package sources") },  .{ .control = 0 },                                              .{ .control = 1 },                        .{ .control = preferences.appimage_index }, .{ .control = preferences.atoll_index },
            .{ .heading = "" },                                 .{ .heading = translations._("Appearance and accessibility") }, .{ .control = preferences.header_index }, .{ .control = preferences.language_index }, .{ .control = preferences.screenshots_index },
            .{ .control = preferences.footer_shortcuts_index }, .{ .control = preferences.expanded_mouse_index },               .{ .heading = "" },                       .{ .heading = translations._("Keyboard") }, .{ .control = preferences.keybindings_index },
        };
        var selected_line: usize = 0;
        for (form) |item| {
            if (item.heading) |heading| {
                try rows.append(ctx.arena, .{ .text = heading, .emphasis = true });
                continue;
            }
            const index = item.control.?;
            const selected = self.selected == index and !self.header_open and !self.language_open and !self.keybindings_open;
            if (selected) selected_line = rows.items.len;
            try rows.append(ctx.arena, .{ .text = try self.controlText(ctx.arena, index), .action = .{ .control = index }, .selected = selected });
            if (index == preferences.header_index and self.header_open and self.pane == .full) {
                for (preferences.header_styles, 0..) |style, option| {
                    if (option == self.header_selected) selected_line = rows.items.len;
                    try rows.append(ctx.arena, .{
                        .text = try std.fmt.allocPrint(ctx.arena, "    [{s}] {s}", .{ if (style == self.settings.header_icons) "x" else " ", style.title() }),
                        .action = .{ .header = option },
                        .selected = option == self.header_selected,
                    });
                }
            }
            if (index == preferences.language_index and self.language_open and self.pane == .full) {
                for (self.language_options, 0..) |language_option, option| {
                    if (option == self.language_selected) selected_line = rows.items.len;
                    try rows.append(ctx.arena, .{
                        .text = try std.fmt.allocPrint(ctx.arena, "    [{s}] {s}", .{ if (preferences.Language.eql(language_option.language, self.settings.language)) "x" else " ", languageLabel(&language_option) }),
                        .action = .{ .language = option },
                        .selected = option == self.language_selected,
                    });
                }
            }
        }
        try rows.append(ctx.arena, .{ .text = "" });
        for ([_]usize{ preferences.save_index, preferences.discard_index }) |index| {
            if (self.selected == index) selected_line = rows.items.len;
            try rows.append(ctx.arena, self.actionRow(index));
        }
        const visible = @min(rows.items.len, form_height);
        const first = @min(selected_line -| (visible / 2), rows.items.len - visible);
        for (rows.items[first .. first + visible], 0..) |item, offset|
            try self.appendRow(line_ctx, &children, @intCast(offset + path_height), col, item);

        if (description_height > 0) {
            var detail_text: vxfw.Text = .{ .text = try self.description(ctx.arena), .softwrap = true, .overflow = .ellipsis, .width_basis = .parent, .style = styles.secondary };
            try children.append(ctx.arena, .{ .origin = .{ .row = @intCast(description_row), .col = @intCast(col) }, .surface = try detail_text.draw(ctx.withConstraints(.{}, .{ .width = width, .height = description_height })) });
        }
        if (error_height > 0) try self.appendRow(line_ctx, &children, size.height - 1, col, .{ .text = if (self.busy) translations._("Settings are locked while an operation is running.") else try settingsFailureText(ctx.arena, self.failure.?, self.failure_detail), .emphasis = true });
        if (path_height > 0) try self.appendPath(ctx, &children, 0);
        return .{ .size = size, .widget = widget, .buffer = &.{}, .children = children.items };
    }

    fn drawSplit(self: *const View, ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const size = ctx.max.size();
        const pane_height = size.height;
        const left_width = @import("components/split_layout.zig").listWidth(size.width, self.list_percent);
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        for ([_]bool{ false, true }) |right| {
            const pane = try ctx.arena.create(View);
            pane.* = self.*;
            pane.pane = if (right) .details else .controls;
            if (right) if (self.help) |help| {
                const width = size.width - left_width;
                try children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = @intCast(left_width) }, .surface = try help.draw(ctx.withConstraints(.{}, .{ .width = width, .height = pane_height })) });
                continue;
            };
            const labels = [_]Border.BorderLabel{.{ .text = if (!right) translations._("Settings") else if (self.keybindings_open or self.previewSelection() == preferences.keybindings_index) try self.bindingHeader(ctx.arena) else if (self.header_open or self.previewSelection() == preferences.header_index) translations._("Icons") else if (self.language_open or self.previewSelection() == preferences.language_index) translations._("Language") else translations._("Details"), .alignment = .top_left }};
            var border: Border = .{ .child = .{ .userdata = pane, .drawFn = drawBody }, .labels = &labels, .style = styles.emphasis };
            const width = if (right) size.width - left_width else left_width;
            try children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = if (right) @intCast(left_width) else 0 }, .surface = try border.draw(ctx.withConstraints(.{ .width = width, .height = pane_height }, .{ .width = width, .height = pane_height })) });
        }
        return .{ .size = size, .widget = .{ .userdata = ptr, .drawFn = drawBody }, .buffer = &.{}, .children = children.items };
    }

    fn appendPath(self: *const View, ctx: vxfw.DrawContext, children: *std.ArrayList(vxfw.SubSurface), row: u16) Allocator.Error!void {
        const prefix = translations._("Config: ");
        const available = ctx.max.size().width -| @as(u16, @intCast(ctx.stringWidth(prefix)));
        var path: []const u8 = try std.fmt.allocPrint(ctx.arena, "{f}", .{diagnostics.safe(self.path)});
        if (ctx.stringWidth(path) > available) {
            if (self.home) |home| {
                const base = std.mem.trimEnd(u8, home, "/");
                if (std.fs.path.isAbsolute(home) and std.mem.startsWith(u8, self.path, base) and
                    self.path.len > base.len and self.path[base.len] == '/')
                {
                    path = try std.fmt.allocPrint(ctx.arena, "~{f}", .{diagnostics.safe(self.path[base.len..])});
                }
            }
        }
        var remaining = ctx.stringWidth(path);
        if (remaining > available) {
            const budget = available -| ctx.stringWidth("…");
            var start: usize = 0;
            var iter = ctx.graphemeIterator(path);
            while (iter.next()) |grapheme| {
                const bytes = grapheme.bytes(path);
                start += bytes.len;
                remaining -= ctx.stringWidth(bytes);
                if (remaining <= budget) break;
            }
            path = try std.mem.concat(ctx.arena, u8, &.{ "…", path[start..] });
        }
        const text = try std.mem.concat(ctx.arena, u8, &.{ prefix, path });
        const width: u16 = @intCast(@min(ctx.max.size().width, ctx.stringWidth(text)));
        try self.appendRow(ctx.withConstraints(.{}, .{ .width = width, .height = 1 }), children, row, 0, .{ .text = text });
    }

    fn drawDetails(self: *const View, ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        if (self.keybindings_open or self.previewSelection() == preferences.keybindings_index) return keybindings_view.draw(.{ .config = self.binding_candidate orelse self.settings.keybindings, .owner = self.userdata, .mouse_capture = self.mouse_capture, .can_save = self.binding_candidate != null, .selected = self.binding_selected, .capturing = self.capturing and self.binding_candidate == null, .failure = self.binding_error orelse self.failure, .busy = self.busy, .focused = self.keybindings_open }, ctx);
        const size = ctx.max.size();
        const error_height: u16 = if (size.height > 0 and (self.failure != null or self.busy)) 1 else 0;
        const available = size.height - error_height;
        var children: std.ArrayList(vxfw.SubSurface) = .empty;
        const show_headers = self.header_open or self.previewSelection() == preferences.header_index;
        const show_languages = self.language_open or self.previewSelection() == preferences.language_index;
        const show_options = show_headers or show_languages;
        const text_height: u16 = if (show_options) @min(available -| 3, 2) else available;
        if (text_height > 0) {
            var text: vxfw.Text = .{ .text = try self.description(ctx.arena), .softwrap = true, .overflow = .ellipsis, .width_basis = .parent, .style = styles.secondary };
            try children.append(ctx.arena, .{ .origin = .{ .row = 0, .col = 0 }, .surface = try text.draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = text_height })) });
        }
        if (show_headers) for (preferences.header_styles, 0..) |style, index| {
            const row: u16 = @intCast(text_height + index);
            if (row >= available) break;
            try self.appendRow(ctx.withConstraints(.{}, .{ .width = size.width, .height = 1 }), &children, row, 0, .{ .text = try std.fmt.allocPrint(ctx.arena, "[{s}] {s}", .{ if (style == self.settings.header_icons) "x" else " ", style.title() }), .action = .{ .header = index }, .selected = self.header_open and index == self.header_selected });
        };
        if (show_languages) for (self.language_options, 0..) |language_option, index| {
            const row: u16 = @intCast(text_height + index);
            if (row >= available) break;
            try self.appendRow(ctx.withConstraints(.{}, .{ .width = size.width, .height = 1 }), &children, row, 0, .{ .text = try std.fmt.allocPrint(ctx.arena, "[{s}] {s}", .{ if (preferences.Language.eql(language_option.language, self.settings.language)) "x" else " ", languageLabel(&language_option) }), .action = .{ .language = index }, .selected = self.language_open and index == self.language_selected });
        };
        if (error_height > 0) try self.appendRow(ctx.withConstraints(.{}, .{ .width = size.width, .height = 1 }), &children, size.height - 1, 0, .{ .text = if (self.busy) translations._("Settings are locked while an operation is running.") else try settingsFailureText(ctx.arena, self.failure.?, self.failure_detail), .emphasis = true });
        return .{ .size = size, .widget = .{ .userdata = ptr, .drawFn = drawBody }, .buffer = &.{}, .children = children.items };
    }

    fn bindingHeader(self: *const View, arena: Allocator) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(arena, "{s} · {d}/{d}{s}", .{ translations._("Keybindings"), keybindings_view.displayPosition(self.binding_selected) + 1, keybindings_view.row_count, if (self.capturing) translations._(" · Press a replacement key") else "" });
    }

    fn previewSelection(self: *const View) usize {
        return self.selected;
    }

    fn languageLabel(language: *const languages.Option) []const u8 {
        if (language.language.slice().len == 0) return translations._("System default");
        return language.text();
    }

    fn selectedLanguageLabel(self: *const View) []const u8 {
        for (self.language_options) |*option| {
            if (preferences.Language.eql(option.language, self.settings.language)) return languageLabel(option);
        }
        if (self.settings.language.slice().len == 0) return translations._("System default");
        return self.settings.language.slice();
    }

    fn actionRow(self: *const View, index: usize) Row {
        return .{ .text = if (index == preferences.save_index) translations._("[Save changes]") else translations._("[Discard changes]"), .action = .{ .control = index }, .selected = self.selected == index, .emphasis = self.dirty };
    }

    fn controlText(self: *const View, arena: Allocator, index: usize) Allocator.Error![]const u8 {
        if (index == preferences.header_index) return std.fmt.allocPrint(arena, "{s}  {s} {s}", .{ translations._("Icons"), self.settings.header_icons.title(), if (self.header_open) "▴" else "▾" });
        if (index == preferences.language_index) return std.fmt.allocPrint(arena, "{s}  {s} {s}", .{ translations._("Language"), self.selectedLanguageLabel(), if (self.language_open) "▴" else "▾" });
        if (index == preferences.keybindings_index) return translations._("[Configure keybindings]");
        const enabled = switch (index) {
            0 => self.settings.aur_enabled,
            1 => self.settings.flatpak_enabled,
            preferences.appimage_index => self.settings.appimage_enabled,
            preferences.atoll_index => self.settings.atoll_aur_enabled,
            preferences.screenshots_index => self.settings.show_flatpak_screenshots,
            preferences.expanded_mouse_index => self.settings.expanded_mouse_support,
            preferences.footer_shortcuts_index => self.settings.show_footer_shortcuts,
            else => unreachable,
        };
        const title = switch (index) {
            0 => translations._("Enable AUR"),
            1 => translations._("Enable Flatpak"),
            preferences.appimage_index => translations._("Enable AppImage"),
            preferences.atoll_index => translations._("Use Atoll-backed AUR"),
            preferences.screenshots_index => translations._("Show Flatpak screenshots"),
            preferences.expanded_mouse_index => translations._("Expanded Mouse Support"),
            preferences.footer_shortcuts_index => translations._("Show footer shortcuts"),
            else => unreachable,
        };
        return std.fmt.allocPrint(arena, "[{s}] {s}", .{ if (enabled) "x" else " ", title });
    }

    fn description(self: *const View, arena: Allocator) Allocator.Error![]const u8 {
        if (self.header_open) return switch (preferences.header_styles[self.header_selected]) {
            .none => translations._("Show page and file names without icons."),
            .nerd_font => translations._("Nerd Font icons require a compatible font in your terminal."),
            .ascii => translations._("Use ASCII symbols in page headers and the AppImage browser."),
        };
        if (self.language_open or self.previewSelection() == preferences.language_index) return translations._("Choose the interface language. Restart Shelly TUI after changing it.");
        return switch (self.previewSelection()) {
            0 => translations._("Show AUR searches, installed packages, and updates."),
            1 => try copy.format(arena, translations._("Show Flatpak applications and updates. Backend: {s}."), &.{.{ .str = self.backendStatus() }}),
            preferences.appimage_index => translations._("Show installed AppImages and their metadata."),
            preferences.atoll_index => translations._("Use Shelly's shared AUR mirror and scan Atoll PKGBUILD previews."),
            preferences.header_index => translations._("Choose text-only, Nerd Font, or ASCII icons for page headers and the AppImage browser."),
            preferences.expanded_mouse_index => translations._("Show mouse buttons for package actions, updates, previews, and operation dialogs."),
            preferences.footer_shortcuts_index => translations._("Show keyboard shortcuts at the bottom of each page."),
            preferences.screenshots_index => translations._("Show images in Flatpak details when the terminal supports them."),
            preferences.keybindings_index => translations._("Configure shortcuts without changing navigation or authentication input."),
            preferences.save_index => translations._("Save and apply all pending preferences and keybinding edits."),
            else => translations._("Discard pending edits and return to the currently active settings."),
        };
    }

    fn settingsFailureText(arena: Allocator, err: anyerror, detail: []const u8) Allocator.Error![]const u8 {
        const problem = translations._("The TUI settings could not be loaded or saved.");
        if (detail.len > 0) return error_copy.render(arena, .{ .component = translations._("Settings"), .problem = problem, .cause = detail }, false);
        return error_copy.render(arena, error_copy.describe(translations._("Settings"), problem, err), false);
    }

    fn appendRow(self: *const View, ctx: vxfw.DrawContext, children: *std.ArrayList(vxfw.SubSurface), row: u16, col: u16, item: Row) Allocator.Error!void {
        const control = try ctx.arena.create(Control);
        control.* = .{ .view = self, .row = item };
        try children.append(ctx.arena, .{ .origin = .{ .row = @intCast(row), .col = @intCast(col) }, .surface = try control.widget().draw(ctx) });
    }
};

const Row = struct { text: []const u8, action: ?Action = null, selected: bool = false, emphasis: bool = false };
const Control = struct {
    view: *const View,
    row: Row,
    fn widget(self: *Control) vxfw.Widget {
        return .{ .userdata = self, .eventHandler = handleEvent, .drawFn = draw };
    }
    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *Control = @ptrCast(@alignCast(ptr));
        var text: vxfw.Text = .{ .text = self.row.text, .softwrap = false, .overflow = .ellipsis, .width_basis = .parent, .style = if (self.row.selected and !self.view.busy) styles.selected else if (self.row.emphasis) styles.emphasis else styles.secondary };
        var surface = try text.draw(ctx);
        surface.widget = self.widget();
        if (self.row.action != null and !self.view.busy and self.view.on_action != null) try styles.hoverLabel(ctx.arena, &surface);
        return surface;
    }
    fn handleEvent(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *Control = @ptrCast(@alignCast(ptr));

        if (event != .mouse or self.view.busy) return;
        const mouse = event.mouse;
        if (!commands.Mouse.primaryPress(mouse)) return;
        const action = self.row.action orelse return;
        const callback = self.view.on_action orelse return;
        try callback(self.view.userdata orelse return, ctx, action);
    }
};

const LayoutTest = struct {
    fn check(surface: vxfw.Surface) !bool {
        var highlighted = false;
        for (surface.buffer) |cell| {
            try std.testing.expect(std.unicode.utf8ValidateSlice(cell.char.grapheme));
            highlighted = highlighted or cell.style.reverse;
        }
        for (surface.children) |child| {
            try std.testing.expect(child.origin.row >= 0 and child.origin.col >= 0);
            try std.testing.expect(child.origin.row + child.surface.size.height <= surface.size.height);
            try std.testing.expect(child.origin.col + child.surface.size.width <= surface.size.width);
            highlighted = try check(child.surface) or highlighted;
        }
        return highlighted;
    }
    fn contains(surface: vxfw.Surface, text: []const u8, arena: Allocator) !bool {
        var chars: std.ArrayList(u8) = .empty;
        for (surface.buffer) |cell| try chars.appendSlice(arena, cell.char.grapheme);
        if (std.mem.indexOf(u8, chars.items, text) != null) return true;
        for (surface.children) |child| if (try contains(child.surface, text, arena)) return true;
        return false;
    }
};

test "grouped form keeps focused controls and actions within small layouts" {
    vxfw.DrawContext.init(.unicode);
    for ([_]u16{ 0, 1, 20, 40, 80 }) |width| for ([_]u16{ 0, 1, 2, 4, 8, 18 }) |height| for (0..preferences.discard_index + 1) |selected| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var view: View = .{ .settings = .{}, .selected = selected, .header_open = selected == preferences.header_index, .header_selected = 2, .path = "/settings.json", .failure = error.InvalidSettings, .flatpak_checked = false, .flatpak_available = false, .checking = false, .busy = false };
        const surface = try View.drawBody(&view, .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = width, .height = height }, .cell_size = .{ .width = 10, .height = 20 } });
        const highlighted = try LayoutTest.check(surface);
        if (width > 0 and height > 0) try std.testing.expect(highlighted);
    };
}

test "wide settings keep controls left and expand editors only on the right" {
    vxfw.DrawContext.init(.unicode);
    const Mode = enum { details, header, bindings, binding_preview };
    for ([_]Mode{ .details, .header, .bindings, .binding_preview }) |mode| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var view: View = .{ .settings = .{}, .selected = if (mode == .bindings or mode == .binding_preview) preferences.keybindings_index else preferences.header_index, .header_open = mode == .header, .header_selected = 1, .keybindings_open = mode == .bindings, .path = "settings.json", .failure = null, .flatpak_checked = false, .flatpak_available = false, .checking = false, .busy = false };
        const surface = try View.drawBody(&view, .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 120, .height = 24 }, .cell_size = .{ .width = 10, .height = 20 } });
        _ = try LayoutTest.check(surface);
        const left = surface.children[0];
        const right = surface.children[1];
        try std.testing.expectEqual(@as(i17, 0), left.origin.col);
        try std.testing.expectEqual(@as(i17, left.surface.size.width), right.origin.col);
        try std.testing.expectEqual(@as(u16, 120), left.surface.size.width + right.surface.size.width);
        try std.testing.expect(try LayoutTest.contains(left.surface, translations._("Enable AUR"), arena.allocator()));
        try std.testing.expect(try LayoutTest.contains(left.surface, "Configure keybindings", arena.allocator()));
        if (mode == .header) {
            try std.testing.expect(try LayoutTest.contains(right.surface, "Nerd Font", arena.allocator()));
            try std.testing.expect(try LayoutTest.contains(right.surface, "ASCII", arena.allocator()));
            try std.testing.expect(!try LayoutTest.contains(left.surface, "[ ] Nerd Font", arena.allocator()));
        } else if (mode == .bindings or mode == .binding_preview) {
            try std.testing.expect(try LayoutTest.contains(right.surface, "Quit", arena.allocator()));
            try std.testing.expect(try LayoutTest.contains(right.surface, "Ctrl+C", arena.allocator()));
        } else {
            try std.testing.expect(try LayoutTest.contains(right.surface, "Choose text-only", arena.allocator()));
            try std.testing.expect(try LayoutTest.contains(right.surface, "Nerd Font", arena.allocator()));
        }
        if (mode == .binding_preview or mode == .details) try std.testing.expect(!try LayoutTest.check(right.surface));
        try std.testing.expect(try LayoutTest.contains(left.surface, "Save changes", arena.allocator()));
        try std.testing.expect(try LayoutTest.contains(left.surface, "Discard changes", arena.allocator()));
    }
}

test "Save and Discard use separate rows and display their own details" {
    vxfw.DrawContext.init(.unicode);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]usize{ preferences.save_index, preferences.discard_index }) |selected| {
        var view: View = .{ .settings = .{}, .selected = selected, .path = "settings.json", .failure = null, .flatpak_checked = false, .flatpak_available = false, .checking = false, .busy = false };
        const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 120, .height = 24 }, .cell_size = .{ .width = 10, .height = 20 } };
        const split = try View.drawBody(&view, ctx);
        const detail = split.children[1].surface;
        try std.testing.expect(try LayoutTest.contains(detail, if (selected == preferences.save_index) "Save and apply" else "Discard pending edits", arena.allocator()));
        try std.testing.expect(!try LayoutTest.contains(detail, "Keybindings", arena.allocator()));
        view.pane = .controls;
        const controls = try View.drawBody(&view, ctx);
        var save_row: ?i17 = null;
        var discard_row: ?i17 = null;
        for (controls.children) |child| {
            if (try LayoutTest.contains(child.surface, translations._("[Save changes]"), arena.allocator())) save_row = child.origin.row;
            if (try LayoutTest.contains(child.surface, translations._("[Discard changes]"), arena.allocator())) discard_row = child.origin.row;
        }
        try std.testing.expect(save_row != null and discard_row != null);
        try std.testing.expectEqual(save_row.? + 1, discard_row.?);
    }
}

test "language choices render in both panes" {
    vxfw.DrawContext.init(.unicode);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const options = [_]languages.Option{
        .{ .language = .{} },
        languages.Option.init(preferences.Language.fromCode("en").?, "English"),
        languages.Option.init(preferences.Language.fromCode("pt_BR").?, "Português (Brasil)"),
    };
    var view: View = .{
        .settings = .{ .language = options[2].language },
        .selected = preferences.language_index,
        .language_open = true,
        .language_selected = 2,
        .language_options = &options,
        .path = "settings.json",
        .failure = null,
        .flatpak_checked = false,
        .flatpak_available = false,
        .checking = false,
        .busy = false,
    };
    const surface = try View.drawBody(&view, .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 120, .height = 24 }, .cell_size = .{ .width = 10, .height = 20 } });
    const left = surface.children[0].surface;
    const right = surface.children[1].surface;
    if (!try LayoutTest.contains(left, "Português", arena.allocator())) return error.LeftPortugueseMissing;
    if (!try LayoutTest.contains(right, "English", arena.allocator())) return error.RightEnglishMissing;
    if (!try LayoutTest.contains(right, "Português", arena.allocator())) return error.RightPortugueseMissing;
}

test "settings split resizes both panes and help replaces only the right pane" {
    vxfw.DrawContext.init(.unicode);
    for ([_]u8{ 20, 40, 80 }) |percent| for ([_]bool{ false, true }) |show_help| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var help: @import("help_view.zig").Panel = .{ .context = .{ .mode = .settings } };
        var view: View = .{ .settings = .{}, .selected = preferences.save_index, .list_percent = percent, .help = if (show_help) &help else null, .path = "settings.json", .failure = null, .flatpak_checked = false, .flatpak_available = false, .checking = false, .busy = false };
        const surface = try View.drawBody(&view, .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 120, .height = 24 }, .cell_size = .{ .width = 10, .height = 20 } });
        for (surface.children) |child| {
            try std.testing.expect(child.origin.row + child.surface.size.height <= surface.size.height);
            try std.testing.expect(child.origin.col + child.surface.size.width <= surface.size.width);
        }
        // ScrollView intentionally retains content larger than its viewport.
        _ = try LayoutTest.check(surface.children[0].surface);
        const left = surface.children[0];
        const right = surface.children[1];
        try std.testing.expectEqual(@import("components/split_layout.zig").listWidth(120, percent), left.surface.size.width);
        try std.testing.expectEqual(@as(i17, left.surface.size.width), right.origin.col);
        try std.testing.expectEqual(@as(u16, 120), left.surface.size.width + right.surface.size.width);
        try std.testing.expect(try LayoutTest.contains(left.surface, "Save changes", arena.allocator()));
        try std.testing.expectEqual(show_help, try LayoutTest.contains(right.surface, "Help", arena.allocator()));
        if (!show_help) try std.testing.expect(try LayoutTest.contains(right.surface, "Save and apply", arena.allocator()));
        try std.testing.expectEqual(show_help, help.initialized);
    };
}
