const styles = @import("components/styles.zig");
const std = @import("std");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const commands = @import("../commands.zig");
const translations = @import("../services/translations.zig");
const copy = @import("../i18n/copy.zig");
const Border = @import("components/border.zig");
const Allocator = std.mem.Allocator;

pub const Panel = struct {
    context: commands.Context = .{},
    scroll: vxfw.ScrollView = .{ .children = .{ .slice = &.{} } },
    initialized: bool = false,

    pub fn handleKey(self: *Panel, ctx: *vxfw.EventContext, key: vaxis.Key) !void {
        if (commands.scrollKey(key)) |canonical| try self.scroll.handleEvent(ctx, .{ .key_press = canonical });
    }

    pub fn draw(self: *Panel, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        if (!self.initialized) {
            self.scroll = .{ .item_count = 1, .children = .{ .builder = .{ .userdata = self, .buildFn = buildBody } } };
            self.initialized = true;
        }
        const size = ctx.max.size();
        if (size.width < 2 or size.height < 2) {
            var tiny: vxfw.Text = .{ .text = translations._("Help") };
            return tiny.draw(ctx);
        }
        const labels = [_]Border.BorderLabel{.{ .text = translations._("Help"), .alignment = .top_left }};
        var border: Border = .{ .child = self.scroll.widget(), .labels = &labels, .style = styles.emphasis };
        return border.draw(ctx.withConstraints(size, .{ .width = size.width, .height = size.height }));
    }

    fn buildBody(ptr: *const anyopaque, index: usize, _: usize) ?vxfw.Widget {
        if (index != 0) return null;
        return .{ .userdata = @constCast(ptr), .drawFn = drawBody };
    }

    pub fn text(self: *const Panel, arena: Allocator) Allocator.Error![]const u8 {
        var lines: std.ArrayList([]const u8) = .empty;
        const heading: []const u8 = switch (self.context.mode) {
            .search => translations._("Packages browsing"),
            .packages => translations._("Packages list"),
            .details => translations._("Package details"),
            .aur => translations._("AUR browsing"),
            .flatpak => translations._("Flatpak browsing"),
            .appimage => translations._("AppImage browsing"),
            .updates => translations._("Updates"),
            .utilities => translations._("Utilities"),
            .settings => translations._("Settings"),
            .authentication => translations._("Authentication"),
            .confirmation => translations._("Confirmation"),
            .running => translations._("Operation progress"),
            .result => translations._("Operation result"),
            .review => translations._("Operation review"),
            .preview_document => translations._("PKGBUILD preview"),
            .answers => translations._("Operation choices"),
            .choice => if (self.context.category_choice) translations._("Flatpak categories") else translations._("Remote and scope"),
            .help => translations._("Help"),
        };
        try lines.appendSlice(arena, &.{ heading, "" });
        switch (self.context.mode) {
            .utilities => if (self.context.repositories) {
                try lines.appendSlice(arena, &.{
                    translations._("Adding a repository"),
                    "",
                    translations._("Use a mirror for your distro and architecture. Follow the repository's guide\nfor the full fingerprint and any required keyring package. Leave the\nfingerprint blank to keep existing trust."),
                    "",
                    translations._("After adding"),
                    "",
                    translations._("Installs and updates still use your signature policy. If refresh fails,\nthe entry may be saved. Fix the error and refresh again."),
                    "",
                    translations._("Shelly edits its active config: /etc/shelly.conf by default on Devario\nor /etc/pacman.conf with the pacman profile."),
                    "",
                });
            },
            .search, .packages, .aur, .flatpak, .details => {
                try lines.appendSlice(arena, &.{
                    translations._("Vim navigation"),
                    translations._("Esc: Leave search and focus the package list"),
                    translations._("j / k: Next / previous package, or scroll details down / up"),
                    translations._("l: Open details from the package list"),
                    translations._("h: Return from details to the package list"),
                });
                try lines.append(arena, try std.fmt.allocPrint(
                    arena,
                    "{s}: {s}",
                    .{ try commands.label(arena, .search), translations._("Return to search") },
                ));
                try lines.appendSlice(arena, &.{
                    translations._("While editing search, h/j/k/l remain ordinary text."),
                    "",
                });
            },
            else => {},
        }
        if (self.context.mode == .running) try lines.append(arena, translations._("The operation continues while help is open."));
        for (try commands.entries(arena, self.context)) |entry| {
            try lines.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ try commands.label(arena, entry.id), entry.description }));
        }
        if (self.context.mode == .search) try lines.append(arena, translations._("While editing search, letters and Left/Right edit the text."));
        if (self.context.mode == .authentication) try lines.append(arena, translations._("Enter starts sudo authentication in a private terminal. No password is collected before starting."));
        if (self.context.authenticating) try lines.append(arena, try copy.format(arena, translations._("Follow sudo's password or fingerprint prompt. Password input is not echoed. {s} or {s} interrupts authentication; Backspace and Ctrl+u edit input."), &.{
            .{ .str = try commands.label(arena, .quit) },
            .{ .str = try commands.label(arena, .cancel) },
        }));
        try lines.appendSlice(arena, &.{ "", translations._("Application"), "" });
        const globals = [_]struct { id: commands.Id, description: []const u8 }{
            .{ .id = .help, .description = translations._("Open/close help; return to the previous focus") },
            .{ .id = .next_tab, .description = translations._("Next enabled page (while browsing)") },
            .{ .id = .previous_tab, .description = translations._("Previous enabled page (while browsing)") },
            .{ .id = .quit, .description = translations._("Quit the application") },
        };
        for (globals) |entry| {
            if (self.context.quit_blocked and (entry.id == .quit or entry.id == .interrupt)) continue;
            try lines.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ try commands.label(arena, entry.id), entry.description }));
        }
        if (self.context.quit_blocked) try lines.append(arena, translations._("Quitting is disabled until the package operation finishes."));
        if (self.context.tab_count > 0) try lines.append(arena, try copy.format(arena, translations._("Alt+1…Alt+{d}: Select an enabled page (while browsing)"), &.{
            .{ .int = self.context.tab_count },
        }));
        return std.mem.join(arena, "\n", lines.items);
    }

    fn drawBody(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *const Panel = @ptrCast(@alignCast(ptr));
        const width = ctx.max.width orelse ctx.min.width;
        var spans: std.ArrayList(vxfw.RichText.TextSpan) = .empty;
        var lines = std.mem.splitScalar(u8, try self.text(ctx.arena), '\n');
        while (lines.next()) |line| {
            if (std.mem.indexOf(u8, line, ": ")) |separator| {
                try spans.append(ctx.arena, .{ .text = line[0 .. separator + 1], .style = styles.emphasis });
                try spans.append(ctx.arena, .{ .text = line[separator + 1 ..], .style = styles.secondary });
            } else try spans.append(ctx.arena, .{ .text = line, .style = styles.emphasis });
            try spans.append(ctx.arena, .{ .text = "\n" });
        }
        var rich: vxfw.RichText = .{ .text = spans.items, .softwrap = true };
        return rich.draw(ctx.withConstraints(.{ .width = width }, .{ .width = width, .height = null }));
    }
};

test "browsing help explicitly lists Vim aliases and search escape" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]commands.Mode{ .search, .packages, .aur, .flatpak, .details }) |mode| {
        const panel: Panel = .{ .context = .{ .mode = mode } };
        const body = try panel.text(arena.allocator());
        for ([_][]const u8{ "Esc:", "j / k:", "l:", "h:", "remain ordinary text" }) |expected| {
            try std.testing.expect(std.mem.indexOf(u8, body, expected) != null);
        }
    }
}

test "search shortcut label is dynamic" {
    const original = commands.bindings.search;
    defer commands.bindings.search = original;
    commands.bindings.search = .{ .codepoint = 's', .mods = .{ .alt = true } };

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const body = try (Panel{ .context = .{ .mode = .search } }).text(arena.allocator());
    try std.testing.expect(std.mem.indexOf(u8, body, "Alt+S: Return to search") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "/: Return to search") == null);
}

test "authentication help uses dynamic quit and cancel labels" {
    const original_quit = commands.bindings.quit;
    defer commands.bindings.quit = original_quit;
    commands.bindings.quit = .{ .codepoint = 'z', .mods = .{ .ctrl = true } };

    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const body = try (Panel{ .context = .{ .mode = .authentication, .authenticating = true } }).text(arena.allocator());

    try std.testing.expect(std.mem.indexOf(u8, body, "Ctrl+Z or Ctrl+Q interrupts authentication") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "Ctrl+c or Ctrl+q") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "Backspace and Ctrl+u edit input") != null);
}
