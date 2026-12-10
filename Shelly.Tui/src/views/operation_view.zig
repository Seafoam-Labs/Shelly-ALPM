const styles = @import("components/styles.zig");
const action_row = @import("components/action_row.zig");
const std = @import("std");
const Border = @import("components/border.zig");
const commands = @import("../commands.zig");
const diagnostics = @import("diagnostics");
const translations = @import("../services/translations.zig");
const copy = @import("../i18n/copy.zig");
const error_copy = @import("../i18n/error_copy.zig");
const operation = @import("../services/shelly_operation.zig");
const vaxis = @import("vaxis");
const vxfw = vaxis.vxfw;
const Allocator = std.mem.Allocator;

/// Borrowed operation state. Password input goes directly to sudo's terminal.
pub const View = struct {
    owner: ?*@import("../model.zig").Model = null,
    name: []const u8,
    backend: operation.Backend = .standard,
    elevated: bool = true,
    combined: bool = false,
    include_aur: bool = true,
    include_flatpak: bool = true,
    include_appimage: bool = false,
    target: ?operation.FlatpakTarget = null,
    action: operation.Action = .install,
    remove_unused_dependencies: bool = false,
    skip_repository_sync: bool = false,
    state: enum { entering, running, succeeded, failed, declined },
    review: []const u8 = "",
    detail: []const u8 = "",
    progress: operation.Progress = .{},
    refresh_pending: bool = false,

    fn confirmation(self: View, arena: Allocator) Allocator.Error![]const u8 {
        if ((self.backend == .standard or self.backend == .aur) and self.action == .remove) {
            const targets = if (self.review.len > 0)
                std.mem.trim(u8, self.review, "\r\n")
            else
                try copy.format(arena, translations._("Remove: {s}"), &.{.{ .str = try diagnostics.sanitizeAlloc(arena, self.name) }});
            return copy.format(arena, translations._("[{s0}] Remove unused dependencies{s1}\n{s2}"), &.{
                .{ .str = if (self.remove_unused_dependencies) "x" else " " },
                .{ .str = if (self.remove_unused_dependencies) translations._(" (skips .pacsave backups)") else "" },
                .{ .str = targets },
            });
        }
        if (self.action.isRepositoryMutation()) return copy.format(arena, translations._("[{s0}] Skip database refresh\n{s1}"), &.{
            .{ .str = if (self.skip_repository_sync) "x" else " " },
            .{ .str = std.mem.trim(u8, self.review, "\r\n") },
        });
        if (self.review.len > 0) return std.mem.trim(u8, self.review, "\r\n");
        const target = if (self.target) |value|
            try copy.format(arena, translations._("\nScope: {s0}\nInstallation: {s1}\nRemote: {s2}\nBranch: {s3}\nArchitecture: {s4}"), &.{
                .{ .str = @tagName(value.scope) },
                .{ .str = try diagnostics.sanitizeAlloc(arena, if (value.installation_id.len > 0) value.installation_id else "default") },
                .{ .str = try diagnostics.sanitizeAlloc(arena, value.remote) },
                .{ .str = try diagnostics.sanitizeAlloc(arena, if (value.branch.len > 0) value.branch else translations._("remote default")) },
                .{ .str = try diagnostics.sanitizeAlloc(arena, if (value.arch.len > 0) value.arch else translations._("remote default")) },
            })
        else
            "";
        const note: []const u8 = if (self.combined)
            if (self.include_aur)
                if (self.include_flatpak) translations._("System packages, AUR, and system/user Flatpaks. PKGBUILDs require review.") else translations._("System packages and AUR. Flatpak disabled or unavailable. PKGBUILDs require review.")
            else if (self.include_flatpak) translations._("System packages and system/user Flatpaks. AUR excluded.") else translations._("Full system upgrade. AUR and Flatpak excluded.")
        else if (self.action == .repair_permissions)
            translations._("Restore your ownership of Shelly’s configuration, cache, and data directories. This requires administrator authorization.")
        else if (self.action == .purify)
            translations._("Authenticate to prepare the cleanup plan. You can review the list before approving removal.")
        else if (self.action == .repair_database)
            translations._("Continue only if no package manager or update check is running. Removing a system database lock requires administrator authorization.")
        else if (self.action == .sync)
            translations._("Refreshes metadata from the configured system repositories.")
        else if (self.backend == .appimage and self.action == .upgrade)
            translations._("Updates all configured AppImages with available updates as your user. Application configuration is kept.")
        else if (self.backend == .flatpak)
            if (self.action == .upgrade) translations._("Updates system and user Flatpaks as the invoking user. System changes may require a Flatpak authorization agent.") else if (self.action == .remove) translations._("Configuration and unused dependencies will be kept.") else translations._("Uses the selected remote and scope. Shelly handles dependencies and review.")
        else if (self.action == .remove) translations._("Unused dependencies and configuration will be kept.") else if (self.action == .upgrade)
            if (self.backend == .aur) translations._("Upgrade AUR packages and required dependencies. PKGBUILDs require review.") else translations._("Full system upgrade. AUR and Flatpak excluded.")
        else if (self.backend == .aur) translations._("PKGBUILDs require review before installation.") else "";
        const appimage = if (self.combined) (if (self.include_appimage) translations._(" AppImages included.") else translations._(" AppImages excluded.")) else "";
        return std.fmt.allocPrint(arena, "{s} {f}?{s}\n\n{s}{s}", .{ self.action.verb(), diagnostics.safe(self.name), target, note, appimage });
    }

    fn body(self: View, arena: Allocator, width: u16) Allocator.Error![]const u8 {
        if (self.state == .entering) return self.confirmation(arena);
        const outcome = switch (self.state) {
            .entering => unreachable,
            .running => "",
            .succeeded => try copy.format(arena, translations._("{s0}: {s1}.{s2}"), &.{
                .{ .str = self.action.completed() },
                .{ .str = try diagnostics.sanitizeAlloc(arena, self.name) },
                .{ .str = if (self.refresh_pending) translations._("\nRefreshing package state…") else "" },
            }),
            .declined => try copy.format(arena, translations._("Declined {s0} for {s1}.\n{s2}"), &.{
                .{ .str = @tagName(self.action) },
                .{ .str = try diagnostics.sanitizeAlloc(arena, self.name) },
                .{ .str = if (self.action == .purify) translations._("Cleanup was cancelled.") else translations._("Some dependency changes may already have completed.") },
            }),
            .failed => blk: {
                const problem = try copy.format(arena, translations._("Could not {s0} {s1}."), &.{
                    .{ .str = switch (self.action) {
                        .repair_permissions, .repair_database => translations._("repair"),
                        .repository_add => translations._("add repository"),
                        .repository_remove => translations._("remove repository"),
                        else => @tagName(self.action),
                    } },
                    .{ .str = try diagnostics.sanitizeAlloc(arena, self.name) },
                });
                const rendered = try error_copy.render(arena, .{
                    .component = translations._("Operation"),
                    .problem = problem,
                    .technical = try diagnostics.sanitizeAlloc(arena, if (self.detail.len > 0) self.detail else translations._("Shelly returned no error details.")),
                }, true);
                break :blk if (self.combined)
                    try std.fmt.allocPrint(arena, "{s}\n{s}", .{ rendered, translations._("Some sources may already have completed. Package state will be refreshed.") })
                else
                    rendered;
            },
        };
        const progress = if (if (self.state == .running) self.progress.percent else null) |reported| blk: {
            const percent = @min(@max(reported, 0), 100);
            const bar_width: usize = width -| 7;
            const bar = try arena.alloc(u8, bar_width);
            const filled = bar_width * @as(usize, @intCast(percent)) / 100;
            @memset(bar[0..filled], '#');
            @memset(bar[filled..], '-');
            break :blk try std.fmt.allocPrint(arena, "[{s}] {d: >3}%", .{ bar, percent });
        } else "";
        var lines: std.ArrayList([]const u8) = .empty;
        if (self.progress.authenticating) {
            if (self.progress.authentication_len > 0)
                try lines.append(arena, try authenticationText(arena, self.progress.authentication[0..self.progress.authentication_len]));
        }
        const failure_detail = if (self.state == .failed) std.mem.trim(u8, self.detail, " \t\r\n") else "";
        var last: []const u8 = "";
        for (&self.progress.messages, self.progress.lengths) |*message, len| {
            const text = std.mem.trim(u8, message[0..len], " \t\r\n");
            if (text.len == 0 or std.mem.eql(u8, text, failure_detail)) continue;
            try lines.append(arena, try diagnostics.sanitizeAlloc(arena, text));
            last = text;
        }
        const status = std.mem.trim(u8, self.progress.text(), " \t\r\n");
        if (status.len > 0 and !std.mem.eql(u8, status, last) and !std.mem.eql(u8, status, failure_detail))
            try lines.append(arena, try diagnostics.sanitizeAlloc(arena, status));
        if (lines.items.len == 0 and self.state == .running)
            try lines.append(arena, if (self.progress.authenticating) translations._("Waiting for authentication…") else translations._("Waiting for progress…"));
        if (progress.len > 0) try lines.append(arena, progress);
        if (outcome.len > 0) try lines.append(arena, outcome);
        return std.mem.join(arena, "\n", lines.items);
    }
};

// PTYs emit CRLF and PAM can emit standalone carriage returns. Rendering both as line breaks before sanitizing.
fn authenticationText(allocator: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    const normalized = try allocator.alloc(u8, bytes.len);
    defer allocator.free(normalized);
    var len: usize = 0;
    for (bytes, 0..) |byte, index| {
        if (byte == '\n' and index > 0 and bytes[index - 1] == '\r') continue;
        normalized[len] = if (byte == '\r') '\n' else byte;
        len += 1;
    }
    return diagnostics.sanitizeAlloc(allocator, normalized[0..len]);
}

pub const Action = enum { none, close, confirm };

/// Persistent local interaction state. The coordinator owns this component and
/// its borrowed View data; builders never retain pointers into the draw arena.
pub const Panel = struct {
    view: View = .{ .name = "", .state = .entering },
    scroll: vxfw.ScrollView = .{ .children = .{ .slice = &.{} } },
    initialized: bool = false,
    ready: bool = false,
    follow_output: bool = true,

    fn update(self: *Panel, view: View) void {
        if (!self.initialized) {
            self.scroll = .{ .item_count = 1, .children = .{ .builder = .{ .userdata = self, .buildFn = buildBody } } };
            self.initialized = true;
        }
        if (self.view.state == .entering and view.state != .entering) {
            self.scroll.scroll = .{};
            self.follow_output = true;
        }
        self.view = view;
    }

    pub fn handleKey(self: *Panel, view: View, ctx: *vxfw.EventContext, key: vaxis.Key) !Action {
        self.update(view);
        if (view.state != .entering and view.state != .running and commands.closesResult(key)) return .close;
        if (view.state == .entering) {
            if (commands.matches(key, .cancel) or (!view.elevated and commands.matches(key, .close))) return .close;
            if (commands.matches(key, .confirm)) {
                if (self.ready) return .confirm;
                return .none;
            }
        }
        if (commands.scrollsOperation(key)) {
            const scroll_key = commands.scrollKey(key).?;
            if (scroll_key.matches(vaxis.Key.page_down, .{})) {
                if (self.scroll.scroll.linesDown(@max(self.scroll.last_height, 1))) ctx.consumeAndRedraw();
            } else if (scroll_key.matches(vaxis.Key.page_up, .{})) {
                if (self.scroll.scroll.linesUp(@max(self.scroll.last_height, 1))) ctx.consumeAndRedraw();
            } else try self.scroll.handleEvent(ctx, .{ .key_press = scroll_key });
            return .none;
        }
        return .none;
    }

    pub fn draw(self: *Panel, view: View, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        self.update(view);
        const size = ctx.max.size();
        self.ready = size.width >= 24 and size.height >= 3;
        if (!self.ready) {
            var text: vxfw.Text = .{ .text = translations._("Enlarge the terminal to view the operation.") };
            return text.draw(ctx);
        }
        const title = if (view.progress.authenticating)
            translations._("Authentication")
        else if (view.state == .entering)
            (if (view.action == .repair_database) translations._("Confirm lock removal") else if (view.action == .purify) translations._("Confirm cleanup") else if (view.elevated) translations._("Authentication") else translations._("Confirmation"))
        else
            try std.fmt.allocPrint(ctx.arena, "{s} {f} — {s}", .{
                view.action.verb(), diagnostics.safe(view.name),
                switch (view.state) {
                    .entering => if (view.elevated) translations._("Authentication") else translations._("Confirmation"),
                    .running => translations._("Running"),
                    .succeeded => translations._("Complete"),
                    .failed => translations._("Failed"),
                    .declined => translations._("Declined"),
                },
            });
        const labels = [_]Border.BorderLabel{.{ .text = title, .alignment = .top_left }};
        var border: Border = .{ .child = .{ .userdata = self, .drawFn = drawContent }, .labels = &labels };
        return border.draw(ctx.withConstraints(size, .{ .width = size.width, .height = size.height }));
    }

    fn buildBody(ptr: *const anyopaque, index: usize, _: usize) ?vxfw.Widget {
        if (index != 0) return null;
        return .{ .userdata = @constCast(ptr), .drawFn = drawBody };
    }

    fn drawBody(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *Panel = @ptrCast(@alignCast(ptr));
        const width = ctx.max.width orelse ctx.min.width;
        const body = try self.view.body(ctx.arena, width);
        var text: vxfw.Text = .{ .text = body, .softwrap = true };
        if (self.view.state == .entering and (self.view.action.isRepositoryMutation() or
            (self.view.action == .remove and (self.view.backend == .standard or self.view.backend == .aur))))
        {
            if (self.view.owner) |owner| {
                const split = std.mem.indexOfScalar(u8, body, '\n').?;
                const label: vxfw.Text = .{ .text = body[0..split], .softwrap = true };
                const children = try ctx.arena.alloc(vxfw.SubSurface, 2);
                const checkbox_label = try ctx.arena.create(Checkbox);
                checkbox_label.* = .{ .owner = owner, .label = label, .repository = self.view.action.isRepositoryMutation() };
                const checkbox = try Checkbox.draw(checkbox_label, ctx.withConstraints(.{}, .{ .width = width, .height = null }));
                children[0] = .{ .origin = .{ .row = 0, .col = 0 }, .surface = checkbox };
                text.text = body[split + 1 ..];
                const targets = try text.draw(ctx.withConstraints(.{ .width = width }, .{ .width = width, .height = null }));
                children[1] = .{ .origin = .{ .row = checkbox.size.height, .col = 0 }, .surface = targets };
                return .{ .widget = .{ .userdata = self, .drawFn = drawBody }, .size = .{ .width = width, .height = checkbox.size.height + targets.size.height }, .buffer = &.{}, .children = children };
            }
        }
        return text.draw(ctx.withConstraints(.{ .width = width }, .{ .width = width, .height = null }));
    }

    const Checkbox = struct {
        owner: *@import("../model.zig").Model,
        label: vxfw.Text,
        repository: bool,

        fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
            const self: *Checkbox = @ptrCast(@alignCast(ptr));
            var surface = try self.label.draw(ctx);
            surface.widget = .{ .userdata = ptr, .drawFn = Checkbox.draw, .eventHandler = checkboxClick };
            try styles.hoverLabel(ctx.arena, &surface);
            return surface;
        }
    };

    fn checkboxClick(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const checkbox: *Checkbox = @ptrCast(@alignCast(ptr));

        if (event != .mouse or !commands.Mouse.primaryPress(event.mouse)) return;
        if (checkbox.repository) commands.Mouse.toggleRepositorySync(checkbox.owner, ctx) else commands.Mouse.toggleUnusedDependencies(checkbox.owner, ctx);
    }

    fn drawContent(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *Panel = @ptrCast(@alignCast(ptr));
        const view = self.view;
        const size = ctx.max.size();
        const entering = view.state == .entering;
        const cancel_auth = view.action == .purify and view.state == .running and view.progress.authenticating;
        const actions = if (view.owner) |owner| owner.settings_state.settings.expanded_mouse_support and (view.state != .running or cancel_auth) and size.height >= (if (entering) @as(u16, 2) else 1) else false;
        const review_height = size.height - @as(u16, @intFromBool(actions));
        if (view.state != .entering) {
            // Upward keyboard or wheel navigation pauses following.
            if (self.scroll.scroll.pending_lines < 0) self.follow_output = false;
            if (self.follow_output) {
                const document = try drawBody(self, ctx);
                self.scroll.scroll.top = 0;
                self.scroll.scroll.vertical_offset = @intCast(document.size.height -| review_height);
                self.scroll.scroll.pending_lines = 0;
            }
        }
        const output = try self.scroll.draw(ctx.withConstraints(.{}, .{ .width = size.width, .height = review_height }));
        if (view.state != .entering and !self.scroll.scroll.has_more_vertical) self.follow_output = true;
        const children = try ctx.arena.alloc(vxfw.SubSurface, if (actions) (if (entering) 3 else 2) else 1);
        children[0] = .{ .origin = .{ .row = 0, .col = 0 }, .surface = output };
        if (actions and entering) {
            const confirm = translations._("[Confirm]");
            const cancel = translations._("[Cancel]");
            children[1] = .{ .origin = .{ .row = review_height, .col = 0 }, .surface = try drawActionButton(ctx, view.owner.?, confirm, .confirm) };
            children[2] = .{ .origin = .{ .row = review_height, .col = action_row.column(ctx, .{ confirm, cancel }, 1, 1) }, .surface = try drawActionButton(ctx, view.owner.?, cancel, .cancel) };
        } else if (actions) {
            children[1] = .{ .origin = .{ .row = review_height, .col = 0 }, .surface = try drawActionButton(ctx, view.owner.?, if (cancel_auth) translations._("[Cancel]") else translations._("[Close]"), if (cancel_auth) .cancel else .close) };
        }
        return .{ .size = size, .widget = .{ .userdata = self, .drawFn = drawContent }, .buffer = &.{}, .children = children };
    }
};

const ActionButton = struct {
    owner: *@import("../model.zig").Model,
    label: []const u8,
    action: commands.Mouse.OperationAction,

    fn draw(ptr: *anyopaque, ctx: vxfw.DrawContext) Allocator.Error!vxfw.Surface {
        const self: *ActionButton = @ptrCast(@alignCast(ptr));
        var label: vxfw.Text = .{ .text = self.label, .softwrap = false, .style = @import("components/styles.zig").action };
        var surface = try label.draw(ctx);
        surface.widget = .{ .userdata = ptr, .drawFn = ActionButton.draw, .eventHandler = click };
        try styles.hoverLabel(ctx.arena, &surface);
        return surface;
    }

    fn click(ptr: *anyopaque, ctx: *vxfw.EventContext, event: vxfw.Event) anyerror!void {
        const self: *ActionButton = @ptrCast(@alignCast(ptr));

        if (event == .mouse and commands.Mouse.primaryPress(event.mouse))
            try commands.Mouse.operationAction(self.owner, ctx, self.action);
    }
};

pub fn drawActionButton(ctx: vxfw.DrawContext, owner: *@import("../model.zig").Model, label: []const u8, action: commands.Mouse.OperationAction) Allocator.Error!vxfw.Surface {
    const button = try ctx.arena.create(ActionButton);
    button.* = .{ .owner = owner, .label = label, .action = action };
    return ActionButton.draw(button, ctx.withConstraints(.{}, .{ .width = @min(ctx.max.size().width, action_row.labelWidth(ctx, label)), .height = 1 }));
}

test "direct sudo authentication has no password field and sanitizes terminal output" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var view: View = .{ .name = "editor", .state = .entering };
    var panel: Panel = .{ .ready = true };
    var ctx: vxfw.EventContext = .{ .io = std.testing.io, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    try std.testing.expect((try panel.handleKey(view, &ctx, .{ .codepoint = vaxis.Key.enter })) == .confirm);
    try std.testing.expect((try panel.handleKey(view, &ctx, .{ .codepoint = 's', .text = "secret" })) == .none);
    view.state = .running;
    view.progress.authenticating = true;
    const output = "Fingerprint: touch sensor\n\x1b[2JPassword: ";
    @memcpy(view.progress.authentication[0..output.len], output);
    view.progress.authentication_len = output.len;
    const body = try view.body(arena.allocator(), 80);
    try std.testing.expect(std.mem.indexOf(u8, body, "Fingerprint:") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, body, 0x1b) == null);
}

test "operation panel emits authentication actions without handling passwords" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var panel: Panel = .{};
    var view: View = .{ .name = "editor", .state = .entering, .review = "Install: editor" };
    const draw_ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 80, .height = 10 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    _ = try panel.draw(view, draw_ctx);
    var events: vxfw.EventContext = .{ .io = undefined, .alloc = std.testing.allocator, .cmds = .empty };
    defer events.cmds.deinit(std.testing.allocator);
    try std.testing.expect((try panel.handleKey(view, &events, .{ .codepoint = vaxis.Key.enter })) == .confirm);
    const input = try panel.handleKey(view, &events, .{ .codepoint = 'q', .text = "q" });
    try std.testing.expect(input == .none);
    try std.testing.expect((try panel.handleKey(view, &events, .{ .codepoint = vaxis.Key.enter })) == .confirm);
    try std.testing.expect((try panel.handleKey(view, &events, .{ .codepoint = vaxis.Key.backspace })) == .none);
    try std.testing.expect((try panel.handleKey(view, &events, .{ .codepoint = 'q', .mods = .{ .ctrl = true } })) == .close);
    view.elevated = false;
    try std.testing.expect((try panel.handleKey(view, &events, .{ .codepoint = vaxis.Key.enter })) == .confirm);
    view.state = .running;
    try std.testing.expect((try panel.handleKey(view, &events, .{ .codepoint = 'q' })) == .none);
    view.state = .succeeded;
    try std.testing.expect((try panel.handleKey(view, &events, .{ .codepoint = 'q' })) == .close);
    view.state = .entering;
    _ = try panel.draw(view, draw_ctx.withConstraints(.{}, .{ .width = 20, .height = 6 }));
    try std.testing.expect((try panel.handleKey(view, &events, .{ .codepoint = vaxis.Key.enter })) == .none);
}

test "operation panel wraps long results and scrolls output independently" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var panel: Panel = .{};
    var view: View = .{
        .name = "packages",
        .state = .failed,
        .detail = "First error\nSecond error\nThird error\nFourth error\nFifth error\nSixth error\nSeventh error",
    };
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 40, .height = 8 }, .cell_size = .{ .width = 10, .height = 20 } };
    const surface = try panel.draw(view, ctx);
    try std.testing.expectEqual(@as(u16, 40), surface.size.width);
    try std.testing.expectEqual(@as(u16, 8), surface.size.height);
    try std.testing.expect(!panel.scroll.scroll.has_more_vertical);
    var events: vxfw.EventContext = .{ .io = undefined, .alloc = std.testing.allocator, .cmds = .empty };
    defer events.cmds.deinit(std.testing.allocator);
    _ = try panel.handleKey(view, &events, .{ .codepoint = vaxis.Key.up });
    try std.testing.expect(panel.scroll.scroll.pending_lines < 0);
    @memcpy(view.progress.messages[0][0..view.detail.len], view.detail);
    view.progress.lengths[0] = view.detail.len;
    @memcpy(view.progress.status[0..view.detail.len], view.detail);
    view.progress.status_len = view.detail.len;
    const failed_body = try view.body(arena.allocator(), 38);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, failed_body, "First error"));
    view.state = .running;
    view.progress.percent = 150;
    _ = try panel.draw(view, ctx);
    try std.testing.expectEqual(@as(i17, 0), panel.scroll.scroll.pending_lines);
    const body = try view.body(arena.allocator(), 38);
    try std.testing.expect(std.mem.indexOf(u8, body, "100%") != null);
}

test "running output uses pane width without blank placeholder rows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var view: View = .{ .name = "packages", .state = .running };
    const status = "Installing editor";
    @memcpy(view.progress.status[0..status.len], status);
    view.progress.status_len = status.len;
    const message = "Preparing transaction";
    @memcpy(view.progress.messages[0][0..message.len], message);
    view.progress.lengths[0] = message.len;
    @memcpy(view.progress.messages[1][0..status.len], status);
    view.progress.lengths[1] = status.len;
    const unknown_percent = try view.body(arena.allocator(), 100);
    try std.testing.expectEqualStrings("Preparing transaction\nInstalling editor", unknown_percent);
    for ([_]i64{ 5, 50, 100 }) |percent| {
        view.progress.percent = percent;
        const body = try view.body(arena.allocator(), 100);
        var lines = std.mem.splitScalar(u8, body, '\n');
        try std.testing.expectEqualStrings(message, lines.next().?);
        try std.testing.expectEqualStrings(status, lines.next().?);
        try std.testing.expectEqual(@as(usize, 100), lines.next().?.len);
        try std.testing.expect(lines.next() == null);
    }
}

test "progress panels fit output without duplicated controls" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var view: View = .{ .name = "foot", .state = .running };
    const status = "Checking package archive (1/1): foot";
    @memcpy(view.progress.status[0..status.len], status);
    view.progress.status_len = status.len;
    const messages = [_][]const u8{ "Checking package integrity…", "Package integrity check finished.", "Loading packages..." };
    for (messages, 0..) |message, i| {
        @memcpy(view.progress.messages[i][0..message.len], message);
        view.progress.lengths[i] = message.len;
    }
    const ctx: vxfw.DrawContext = .{
        .arena = arena.allocator(),
        .min = .{},
        .max = .{ .width = 100, .height = 24 },
        .cell_size = .{ .width = 10, .height = 20 },
    };
    const height: u16 = 6; // Four content rows and two borders.
    var panel: Panel = .{};
    const surface = try panel.draw(view, ctx.withConstraints(.{}, .{ .width = 100, .height = height }));
    const content = surface.children[0].surface;
    const output = content.children[0];
    try std.testing.expectEqual(@as(usize, 1), content.children.len);
    try std.testing.expectEqual(@as(u16, 4), output.surface.size.height);
    try std.testing.expect(panel.ready);
    view.progress.percent = 50;
    try std.testing.expectEqual(height, (try panel.draw(view, ctx.withConstraints(.{}, .{ .width = 100, .height = height }))).size.height);
    view.state = .succeeded;
    try std.testing.expectEqual(height, (try panel.draw(view, ctx.withConstraints(.{}, .{ .width = 100, .height = height }))).size.height);
}

test "output remains scrollable without in-panel shortcut hints" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var panel: Panel = .{};
    var view: View = .{ .name = "editor", .state = .succeeded };
    const ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 4 }, .cell_size = .{ .width = 10, .height = 20 } };
    const short = try panel.draw(view, ctx);
    try std.testing.expectEqual(@as(usize, 1), short.children[0].surface.children.len);
    view.state = .failed;
    panel.follow_output = false;
    view.detail = "First line\nSecond line\nThird line\nFourth line\nFifth line\nSixth line\nSeventh line";
    const tall_ctx = ctx.withConstraints(.{}, .{ .width = 80, .height = 8 });
    _ = try panel.draw(view, tall_ctx);
    try std.testing.expect(panel.scroll.scroll.has_more_vertical);
    var events: vxfw.EventContext = .{ .io = undefined, .alloc = std.testing.allocator, .cmds = .empty };
    defer events.cmds.deinit(std.testing.allocator);
    for (0..16) |_| {
        _ = try panel.handleKey(view, &events, .{ .codepoint = vaxis.Key.down });
        _ = try panel.draw(view, tall_ctx);
    }
    try std.testing.expect(panel.scroll.scroll.top > 0 or panel.scroll.scroll.vertical_offset != 0);
    const scrolled = try panel.draw(view, tall_ctx);
    try std.testing.expectEqual(@as(usize, 1), scrolled.children[0].surface.children.len);
    _ = try panel.handleKey(view, &events, .{ .codepoint = vaxis.Key.up });
    try std.testing.expect(panel.scroll.scroll.pending_lines < 0);
}

test "expanded operation panels retain chronological output and follow the latest line" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var view: View = .{ .name = "packages", .state = .running };
    const status = "Current operation status";
    @memcpy(view.progress.status[0..status.len], status);
    view.progress.status_len = status.len;
    for (0..20) |index| {
        const line = try std.fmt.bufPrint(&view.progress.messages[index], "Operation message {d}", .{index});
        view.progress.lengths[index] = line.len;
    }
    var panel: Panel = .{};
    const surface = try panel.draw(view, .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 100, .height = 14 }, .cell_size = .{ .width = 10, .height = 20 } });
    const output = surface.children[0].surface.children[0].surface;
    try std.testing.expectEqual(@as(u16, 12), output.size.height);
    const body = try view.body(arena.allocator(), 98);
    var lines = std.mem.splitScalar(u8, body, '\n');
    try std.testing.expectEqualStrings("Operation message 0", lines.next().?);
    try std.testing.expectEqualStrings("Operation message 1", lines.next().?);
    try std.testing.expectEqualStrings("Operation message 2", lines.next().?);
    try std.testing.expect(!panel.scroll.scroll.has_more_vertical);
    try std.testing.expect(panel.scroll.scroll.vertical_offset > 0);
    const document = output.children[0].surface;
    try std.testing.expectEqual(@as(u16, 21), document.size.height);
    var ctx: vxfw.EventContext = .{ .io = undefined, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    _ = try panel.handleKey(view, &ctx, commands.bindings.page_up);
    try std.testing.expect(panel.scroll.scroll.pending_lines < 0);
}

test "completion preserves history and scrolling without forcing the reader to the bottom" {
    vxfw.DrawContext.init(.unicode);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var view: View = .{ .name = "demo", .state = .running };
    for (0..20) |index| {
        const line = try std.fmt.bufPrint(&view.progress.messages[index], "Event {d}", .{index});
        view.progress.lengths[index] = line.len;
    }
    var panel: Panel = .{};
    const draw_ctx: vxfw.DrawContext = .{ .arena = arena.allocator(), .min = .{}, .max = .{ .width = 80, .height = 8 }, .cell_size = .{ .width = 10, .height = 20 } };
    _ = try panel.draw(view, draw_ctx);
    try std.testing.expect(panel.follow_output);
    try std.testing.expect(panel.scroll.scroll.vertical_offset > 0);
    var ctx: vxfw.EventContext = .{ .io = undefined, .alloc = std.testing.allocator, .cmds = .empty };
    defer ctx.cmds.deinit(std.testing.allocator);
    _ = try panel.handleKey(view, &ctx, commands.bindings.page_up);
    _ = try panel.draw(view, draw_ctx);
    try std.testing.expect(!panel.follow_output);
    const position = panel.scroll.scroll.vertical_offset;
    const newest = "Event 20";
    @memcpy(view.progress.messages[20][0..newest.len], newest);
    view.progress.lengths[20] = newest.len;
    _ = try panel.draw(view, draw_ctx);
    try std.testing.expectEqual(position, panel.scroll.scroll.vertical_offset);
    for ([_]@TypeOf(view.state){ .succeeded, .failed, .declined }) |state| {
        view.state = state;
        _ = try panel.draw(view, draw_ctx);
        try std.testing.expectEqual(position, panel.scroll.scroll.vertical_offset);
        const body = try view.body(arena.allocator(), 78);
        try std.testing.expect(std.mem.startsWith(u8, body, "Event 0\nEvent 1\n"));
        try std.testing.expect(std.mem.indexOf(u8, body, "Event 20") != null);
        try std.testing.expect(panel.scroll.scroll.has_more_vertical);
    }
    _ = try panel.handleKey(view, &ctx, commands.bindings.page_down);
    _ = try panel.draw(view, draw_ctx);
    try std.testing.expect(panel.follow_output);
    try std.testing.expect(!panel.scroll.scroll.has_more_vertical);
    _ = try panel.handleKey(view, &ctx, commands.bindings.previous);
    _ = try panel.draw(view, draw_ctx);
    try std.testing.expect(!panel.follow_output);
    try std.testing.expectEqual(Action.close, try panel.handleKey(view, &ctx, commands.bindings.close));
}

test "authentication normalizes PTY line endings while escaping other controls" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var view: View = .{ .name = "demo", .state = .running };
    view.progress.authenticating = true;
    const output = "Touch sensor\r\nTry again\rPassword: \x1b[2J\x00";
    @memcpy(view.progress.authentication[0..output.len], output);
    view.progress.authentication_len = output.len;
    const body = try view.body(allocator, 80);
    try std.testing.expectEqualStrings("Touch sensor\nTry again\nPassword: \\x1b[2J\\x00", body);
    const split = "Touch sensor\r";
    @memcpy(view.progress.authentication[0..split.len], split);
    view.progress.authentication_len = split.len;
    const before = try view.body(allocator, 80);
    view.progress.authentication[split.len] = '\n';
    view.progress.authentication_len += 1;
    const after = try view.body(allocator, 80);
    try std.testing.expectEqualStrings("Touch sensor\n", before);
    try std.testing.expectEqualStrings(before, after);
}

test "clicking the removal option toggles it without confirming" {
    const model_types = @import("../model.zig");
    const operations = @import("../models/operation_model.zig");
    vxfw.DrawContext.init(.unicode);
    const model = try model_types.Model.init(std.testing.allocator);
    defer model.deinit();
    const prompt = try model.gpa.create(model_types.SudoPrompt);
    prompt.* = .{ .name = try model.gpa.dupe(u8, "komikku"), .backend = .standard, .action = .remove };
    model.overlay = .{ .sudo = prompt };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
    for ([_]bool{ true, false }) |checked| {
        const surface = try prompt.panel.draw(operations.promptView(model, prompt), .{ .arena = alloc, .min = .{}, .max = .{ .width = 80, .height = 8 }, .cell_size = .{ .width = 10, .height = 20 } });
        var hits: std.ArrayList(vxfw.HitResult) = .empty;
        try surface.hitTest(alloc, &hits, .{ .row = 1, .col = 2 });
        const hit = hits.getLast();
        try hit.widget.handleEvent(&events, .mouse_enter);
        try std.testing.expect((try hit.widget.draw(.{ .arena = alloc, .min = .{}, .max = .{ .width = 80, .height = 1 }, .cell_size = .{ .width = 10, .height = 20 } })).buffer[0].style.bold);
        try hit.widget.handleEvent(&events, .{ .mouse = .{ .button = .left, .type = .press, .row = @intCast(hit.local.row), .col = @intCast(hit.local.col), .mods = .{} } });
        try std.testing.expectEqual(checked, prompt.remove_unused_dependencies);
        try std.testing.expect(prompt.state == .entering);
    }
}

test "clicking Close dismisses each completed operation" {
    const model_types = @import("../model.zig");
    const operations = @import("../models/operation_model.zig");
    vxfw.DrawContext.init(.unicode);
    const model = try model_types.Model.init(std.testing.allocator);
    defer model.deinit();
    model.settings_state.settings.expanded_mouse_support = true;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    for ([_]model_types.SudoPrompt.State{ .succeeded, .failed, .declined }) |state| {
        const prompt = try model.gpa.create(model_types.SudoPrompt);
        prompt.* = .{ .name = try model.gpa.dupe(u8, "package"), .backend = .standard, .state = state };
        model.overlay = .{ .sudo = prompt };
        const surface = try prompt.panel.draw(operations.promptView(model, prompt), .{ .arena = alloc, .min = .{}, .max = .{ .width = 80, .height = 8 }, .cell_size = .{ .width = 10, .height = 20 } });
        var hits: std.ArrayList(vxfw.HitResult) = .empty;
        try surface.hitTest(alloc, &hits, .{ .row = 6, .col = 2 });
        const hit = hits.getLast();
        var events: vxfw.EventContext = .{ .io = std.testing.io, .alloc = alloc, .cmds = .empty };
        try hit.widget.handleEvent(&events, .{ .mouse = .{ .button = .left, .type = .press, .row = @intCast(hit.local.row), .col = @intCast(hit.local.col), .mods = .{} } });
        try std.testing.expect(model.overlay == null);
    }
}
