const std = @import("std");
const bindings = @import("Shelly_Ui_Gtk");
const gtk = bindings.gtk;
const gdk = bindings.gdk;
const glib = bindings.glib;
const gobject = bindings.gobject;
const support = @import("support.zig");
const a11y = @import("../helpers/a11y.zig");
const ansi = @import("../helpers/ansi.zig");
const desktop_palette = @import("../services/desktop_palette.zig");
const theme = @import("../services/theme.zig");
const ShellyOperation = @import("../services/shelly_operation.zig").ShellyOperation;
const Event = @import("../services/shelly_operation.zig").Event;
const ShellyWindow = @import("../shelly_window.zig").ShellyWindow;
const ConfirmDialog = @import("../dialog/page/yn_dialog.zig").ConfirmDialog;
const PendingQuestion = @import("../services/shelly_operation.zig").PendingQuestion;
const TransactionQuestion = @import("../services/shelly_operation.zig").TransactionQuestion;
const TransactionPackage = @import("../services/shelly_operation.zig").TransactionPackage;
const runtime = @import("../services/runtime.zig");
const MultiSelectDialog = @import("../dialog/page/multiselect.zig").MultiSelectDialog;
const PkgbuildReviewDialog = @import("../dialog/page/pkg_build.zig").PkgbuildReviewDialog;
const PlanDialog = @import("../dialog/page/plan.zig").PlanDialog;
const ProviderDialog = @import("../dialog/page/provider.zig").ProviderDialog;
const translations = @import("../helpers/translations.zig");
const size_helper = @import("../helpers/size_converts.zig").SizeConverter;
const packageName = @import("../models/packages.zig").packageName;

const log = std.log.scoped(.transaction_page);

pub const TransactionRequest = struct {
    title: []const u8,
    argv: []const []const u8,
    packages: []const []const u8,
    /// Optional per-package sublines ("old → new · size"), parallel to
    /// `packages`. Empty or missing entries render no subline.
    details: ?[]const []const u8 = null,
    privileged: bool = true,
    on_complete: ?*const fn (ctx: *anyopaque, success: bool) void = null,
    ctx: ?*anyopaque = null,
};

const PackageRow = struct {
    name: [:0]const u8,
    root: *gtk.Box,
    status_label: *gtk.Label,
    progress: *gtk.ProgressBar,
    percent_label: *gtk.Label,
    sub_label: *gtk.Label,
    stage: ?[]const u8 = null,
    pulse_source: c_uint = 0,
    result: PackageResult = .pending,
    is_database: bool = false,
    /// True while the row shows a determinate download; those rows render
    /// bar + percent instead of a stage pill (see syncRowWidgets).
    determinate_download: bool = false,
};

const PackageResult = enum {
    pending,
    running,
    done,
    installed,
    upgraded,
    downgraded,
    reinstalled,
    removed,
    failed,
    not_processed,
    interrupted,
    cancelled,

    fn terminal(self: PackageResult) bool {
        return self != .pending and self != .running;
    }

    /// Terminal results that represent completed work; failed/interrupted
    /// rows never add to the overall fraction.
    fn succeeded(self: PackageResult) bool {
        return switch (self) {
            .done, .installed, .upgraded, .downgraded, .reinstalled, .removed => true,
            else => false,
        };
    }

    fn finish(self: PackageResult, outcome: TransactionPage.Outcome) PackageResult {
        if (self.terminal()) return self;
        return switch (outcome) {
            .success => .done,
            .failed => if (self == .pending) .not_processed else .interrupted,
            .cancelled => .cancelled,
        };
    }

    fn fromEvent(event_type: []const u8) ?PackageResult {
        const mappings = .{
            .{ "PackageInstalled", PackageResult.installed },
            .{ "PackageUpgraded", PackageResult.upgraded },
            .{ "PackageDowngraded", PackageResult.downgraded },
            .{ "PackageReinstalled", PackageResult.reinstalled },
            .{ "PackageRemoved", PackageResult.removed },
        };
        inline for (mappings) |mapping| {
            if (std.mem.eql(u8, event_type, mapping[0])) return mapping[1];
        }
        return null;
    }

    fn label(self: PackageResult) [:0]const u8 {
        return switch (self) {
            .pending => translations._("Pending"),
            .running => translations._("Working"),
            .done => translations._("Done"),
            .installed => translations._("Installed"),
            .upgraded => translations._("Upgraded"),
            .downgraded => translations._("Downgraded"),
            .reinstalled => translations._("Reinstalled"),
            .removed => translations._("Removed"),
            .failed => translations._("Failed"),
            .not_processed => translations._("Not processed"),
            .interrupted => translations._("Interrupted"),
            .cancelled => translations._("Cancelled"),
        };
    }
};

const ProgressLine = struct {
    start: *gtk.TextMark,
    end: *gtk.TextMark,
};

/// Phases of the overall progress card, in transaction order. The phase
/// only ever advances: late download events during install must not drag
/// the overall bar backwards.
const OverallPhase = enum {
    prep,
    download,
    install,
};

const DownloadSample = struct {
    current: i64 = 0,
    total: i64 = 0,
    percent: i64 = 0,
    database: bool = false,
};

/// UI-side aggregation of the per-package progress events into one overall
/// bar. No backend changes: everything here is derived from events that
/// already arrive (see docs/updates-redesign/plan.md §3).
const OverallState = struct {
    phase: OverallPhase = .prep,
    downloads: std.StringHashMapUnmanaged(DownloadSample) = .empty,
    /// Total download size announced by the transaction plan question,
    /// used until per-package totals are known.
    seed_total: i64 = 0,
    fraction: f64 = 0,
    speed_bps: f64 = 0,
    last_bytes: i64 = -1,
    last_time_us: i64 = 0,
};

const AnsiTag = struct {
    tag: *gtk.TextTag,
    attrs: ansi.Attrs,
};

const RolePalette = [@typeInfo(theme.Role).@"enum".field_names.len]ansi.Rgb;

const AnsiColors = struct {
    fg: ?ansi.Rgb,
    bg: ?ansi.Rgb,
};

/// Tag colors for `attrs` under the theme `roles`. The 16 base colors
/// follow the theme roles as text; backgrounds keep their raw value
/// because the roles are tuned for text. Reverse video swaps against the
/// theme text and surface, and dim blends toward the surface. Text on or in
/// a raw color is shifted until it can be read.
fn resolveAnsiColors(attrs: ansi.Attrs, roles: *const RolePalette) AnsiColors {
    var fg: ?ansi.Rgb = if (attrs.fg) |color| roleTextColor(color, roles) else null;
    var bg: ?ansi.Rgb = attrs.bg;
    const raw = bg != null or (fg != null and std.meta.eql(fg, attrs.fg));
    if (attrs.inverse) {
        const previous_fg = fg;
        fg = bg orelse roles[@backingInt(theme.Role.surface)];
        bg = previous_fg orelse roles[@backingInt(theme.Role.text)];
    }
    if (raw) {
        fg = readableOn(
            fg orelse roles[@backingInt(theme.Role.text)],
            bg orelse roles[@backingInt(theme.Role.surface)],
        );
    }
    if (attrs.dim) {
        fg = mix(
            fg orelse roles[@backingInt(theme.Role.text)],
            bg orelse roles[@backingInt(theme.Role.surface)],
            0.4,
        );
    }
    return .{ .fg = fg, .bg = bg };
}

fn roleTextColor(color: ansi.Rgb, roles: *const RolePalette) ansi.Rgb {
    for (ansi.palette16, 0..) |entry, index| {
        if (std.meta.eql(entry, color)) {
            const role: theme.Role = switch (index % 8) {
                0 => .muted,
                1 => .@"error",
                2 => .success,
                3 => .warning,
                7 => .text,
                else => .accent,
            };
            return roles[@backingInt(role)];
        }
    }
    return color;
}

/// `color` shifted toward black or white until it stands out from `background`.
fn readableOn(color: ansi.Rgb, background: ansi.Rgb) ansi.Rgb {
    const black: ansi.Rgb = .{ .r = 0, .g = 0, .b = 0 };
    const white: ansi.Rgb = .{ .r = 0xff, .g = 0xff, .b = 0xff };
    const target = if (contrast(white, background) > contrast(black, background)) white else black;
    for (0..10) |step| {
        const shifted = mix(color, target, @as(f32, @floatFromInt(step)) / 10);
        if (contrast(shifted, background) >= desktop_palette.min_contrast) return shifted;
    }
    return target;
}

fn contrast(a: ansi.Rgb, b: ansi.Rgb) f64 {
    return desktop_palette.contrastRatio(paletteRgb(a), paletteRgb(b));
}

fn paletteRgb(color: ansi.Rgb) desktop_palette.Rgb {
    return .{
        .r = @as(f64, @floatFromInt(color.r)) / 255,
        .g = @as(f64, @floatFromInt(color.g)) / 255,
        .b = @as(f64, @floatFromInt(color.b)) / 255,
    };
}

fn hexColor(color: ansi.Rgb, buf: *[8]u8) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "#{x:0>2}{x:0>2}{x:0>2}", .{ color.r, color.g, color.b }, 0) catch unreachable;
}

fn parseHex(hex: []const u8) ansi.Rgb {
    if (hex.len != 7) return .{ .r = 0x80, .g = 0x80, .b = 0x80 };
    return .{
        .r = std.fmt.parseInt(u8, hex[1..3], 16) catch 0x80,
        .g = std.fmt.parseInt(u8, hex[3..5], 16) catch 0x80,
        .b = std.fmt.parseInt(u8, hex[5..7], 16) catch 0x80,
    };
}

/// `amount` of `to` blended into `from`.
fn mix(from: ansi.Rgb, to: ansi.Rgb, amount: f32) ansi.Rgb {
    const blend = struct {
        fn channel(a: u8, b: u8, t: f32) u8 {
            return @intFromFloat(@round(@as(f32, @floatFromInt(a)) * (1 - t) + @as(f32, @floatFromInt(b)) * t));
        }
    };
    return .{
        .r = blend.channel(from.r, to.r, amount),
        .g = blend.channel(from.g, to.g, amount),
        .b = blend.channel(from.b, to.b, amount),
    };
}

/// Packs an optional ANSI color into a tag-name-safe integer; the value
/// above the 24-bit color range marks "unset" without colliding with black.
fn rgbValue(color: ?ansi.Rgb) u32 {
    if (color) |c| return (@as(u32, c.r) << 16) | (@as(u32, c.g) << 8) | c.b;
    return 0x1_0000_00;
}

pub const TransactionPage = extern struct {
    parent_instance: Parent,
    const Self = @This();
    pub const Parent = gtk.Box;
    pub const title: [:0]const u8 = "Transaction";
    const resource_path = "/com/shellyorg/shelly/ui/transaction_page.ui";

    const Private = struct {
        status_icon: *gtk.Image,
        title_label: *gtk.Label,
        terminal_toggle: *gtk.Button,
        close_button: *gtk.Button,
        paned: *gtk.Paned,
        rows_box: *gtk.Box,
        terminal_scroll: *gtk.ScrolledWindow,
        terminal_view: *gtk.TextView,
        content_body: *gtk.Box,
        question_layer: *gtk.Box,
        question_scrim: *gtk.Box,
        status_label: *gtk.Label,
        overall_card: *gtk.Box,
        overall_title: *gtk.Label,
        overall_pct: *gtk.Label,
        overall_bar: *gtk.ProgressBar,
        overall_meta: *gtk.Label,
        phase_download: *gtk.Label,
        phase_install: *gtk.Label,
        overall: OverallState,
        overall_pulse: c_uint,
        arena: ?*std.heap.ArenaAllocator,
        rows: std.StringHashMapUnmanaged(*PackageRow),
        terminal_lines: std.StringHashMapUnmanaged(void),
        on_complete: ?*const fn (ctx: *anyopaque, success: bool) void,
        on_complete_ctx: ?*anyopaque,
        operation: ?*ShellyOperation,
        progress_lines: std.StringHashMapUnmanaged(ProgressLine),
        ansi_tags: std.StringHashMapUnmanaged(AnsiTag),
        /// Theme colors for terminal text, read once per palette.
        role_rgb: RolePalette,
        role_rgb_ready: bool,
        finished: bool,
        failure_message: ?[]const u8,
        privileged: bool,
        cancelled: bool,
        terminal_visible: bool,
        var offset: c_int = 0;
    };

    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "ShellyTransactionPage",
        .instanceInit = &init,
        .classInit = &Class.init,
        .parent_class = &Class.parent,
        .private = .{ .Type = Private, .offset = &Private.offset },
    });

    fn priv(self: *Self) *Private {
        return gobject.ext.impl_helpers.getPrivate(self, Private, Private.offset);
    }

    pub fn as(self: *Self, comptime T: type) *T {
        return gobject.ext.as(T, self);
    }

    fn init(self: *Self, _: *Class) callconv(.c) void {
        gtk.Widget.initTemplate(self.as(gtk.Widget));
        const p = self.priv();
        log.debug("terminal_view={*} rows_box={*}", .{ p.terminal_view, p.rows_box });

        p.on_complete = null;
        p.on_complete_ctx = null;
        p.arena = null;
        p.rows = .empty;
        p.terminal_lines = .empty;
        p.operation = null;
        p.finished = false;
        p.failure_message = null;
        p.privileged = false;
        p.cancelled = false;
        p.terminal_visible = false;
        gtk.Widget.setVisible(p.terminal_scroll.as(gtk.Widget), 0);
        p.overall = .{};
        p.overall_pulse = 0;
        p.progress_lines = .empty;
        p.ansi_tags = .empty;
        p.role_rgb_ready = false;
        theme.addChangeHook(&onThemeChanged, self);
        a11y.setName(p.overall_bar.as(gtk.Widget), translations._("Overall progress"));
    }

    pub fn new() *Self {
        return gobject.ext.newInstance(Self, .{});
    }

    pub fn run(self: *Self, request: TransactionRequest) void {
        const p = self.priv();
        self.reset();

        const arena_ptr = std.heap.c_allocator.create(std.heap.ArenaAllocator) catch return;
        arena_ptr.* = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        p.arena = arena_ptr;
        const alloc = arena_ptr.allocator();

        setLabel(p.title_label, request.title);

        for (request.packages, 0..) |name, i| {
            // backend events use bare names, so key rows by name.
            const owned = alloc.dupeSentinel(u8, packageName(name), 0) catch continue;
            const detail: ?[]const u8 = if (request.details) |details|
                (if (i < details.len and details[i].len > 0) details[i] else null)
            else
                null;
            const row = build_row(alloc, owned, detail) catch continue;
            gtk.Box.append(p.rows_box, row.root.as(gtk.Widget));
            p.rows.put(alloc, owned, row) catch {};
        }

        const add_no_confirm = shouldAddNoConfirm(request.argv);
        const argv_len = request.argv.len + @as(usize, if (add_no_confirm) 1 else 0);
        const argv = alloc.alloc([]const u8, argv_len) catch return;
        for (request.argv, 0..) |a, i| {
            argv[i] = alloc.dupe(u8, a) catch return;
        }
        if (add_no_confirm) {
            argv[request.argv.len] = alloc.dupe(u8, "--no-confirm") catch return;
        }

        const op = std.heap.c_allocator.create(ShellyOperation) catch return;
        op.* = ShellyOperation.init(
            std.heap.c_allocator,
            &on_op_event,
            &on_op_done,
            &on_op_question,
            self,
        );
        op.threaded = std.Io.Threaded.init(std.heap.c_allocator, .{});
        op.io = op.threaded.io();
        p.operation = op;

        p.privileged = request.privileged;
        p.on_complete = request.on_complete;
        p.on_complete_ctx = request.ctx;

        self.resetOverallUI();
        startOverallPulse(self);

        const started = if (request.privileged) op.startPrivileged(argv) else op.start(argv);
        started catch {
            append_terminal(self, translations._("Could not start the requested operation."));
            op.threaded.deinit();
            std.heap.c_allocator.destroy(op);
            p.operation = null;
            p.finished = true;
            self.showFinishedUI(.failed, translations._("Could not start the requested operation."));
            if (p.on_complete) |cb| {
                if (p.on_complete_ctx) |ctx| cb(ctx, false);
            }
        };
    }

    fn shouldAddNoConfirm(argv: []const []const u8) bool {
        for (argv) |arg| {
            if (std.mem.eql(u8, arg, "--no-confirm") or std.mem.eql(u8, arg, "-n")) {
                return false;
            }
        }

        const svc = runtime.config orelse return false;
        const cfg = svc.get() catch return false;
        return cfg.NoConfirm;
    }

    fn rowStageChanged(self: *Self, row: *PackageRow, stage: []const u8) bool {
        if (!stageChanged(row.stage, stage)) return false;

        const arena = self.priv().arena orelse return false;
        row.stage = arena.allocator().dupe(u8, stage) catch return false;
        return true;
    }

    fn reset(self: *Self) void {
        const p = self.priv();
        p.failure_message = null;
        p.cancelled = false;
        p.finished = false;
        gtk.Widget.setVisible(p.status_icon.as(gtk.Widget), 0);
        gtk.Widget.removeCssClass(p.status_icon.as(gtk.Widget), "success");
        gtk.Widget.removeCssClass(p.status_icon.as(gtk.Widget), "error");
        gtk.Widget.removeCssClass(p.status_icon.as(gtk.Widget), "warning");
        gtk.Widget.setVisible(p.close_button.as(gtk.Widget), 0);
        gtk.Widget.removeCssClass(p.close_button.as(gtk.Widget), "suggested-action");
        gtk.Widget.removeCssClass(p.close_button.as(gtk.Widget), "destructive-action");
        setLabel(p.status_label, "");
        var rows = p.rows.valueIterator();
        while (rows.next()) |row| stopRowPulse(row.*);
        while (gtk.Widget.getFirstChild(p.rows_box.as(gtk.Widget))) |c| {
            gtk.Box.remove(p.rows_box, c);
        }
        // The map's backing memory lives in the arena freed below; drop it
        // entirely instead of retaining dangling capacity.
        p.rows = .empty;
        p.terminal_lines = .empty;
        self.resetOverallUI();

        const buffer = gtk.TextView.getBuffer(p.terminal_view);
        gtk.TextBuffer.setText(buffer, "", 0);
        p.progress_lines = .empty;

        if (p.arena) |a| {
            a.deinit();
            std.heap.c_allocator.destroy(a);
            p.arena = null;
        }
    }

    fn build_row(alloc: std.mem.Allocator, name: [:0]const u8, detail: ?[]const u8) !*PackageRow {
        const row = try alloc.create(PackageRow);

        const root = gtk.Box.new(.horizontal, 12);
        gtk.Widget.addCssClass(root.as(gtk.Widget), "urow");
        gtk.Widget.addCssClass(root.as(gtk.Widget), "dim");

        const icon = gtk.Image.newFromIconName("package-x-generic-symbolic");
        gtk.Image.setPixelSize(icon, 16);
        gtk.Widget.setValign(icon.as(gtk.Widget), .center);
        gtk.Widget.addCssClass(icon.as(gtk.Widget), "urow-icon");
        gtk.Box.append(root, icon.as(gtk.Widget));

        const grow = gtk.Box.new(.vertical, 2);
        gtk.Widget.setHexpand(grow.as(gtk.Widget), 1);

        const name_label = gtk.Label.new(name);
        gtk.Widget.setHalign(name_label.as(gtk.Widget), .start);
        gtk.Label.setXalign(name_label, 0);
        gtk.Label.setEllipsize(name_label, .end);
        gtk.Widget.addCssClass(name_label.as(gtk.Widget), "urow-name");
        gtk.Box.append(grow, name_label.as(gtk.Widget));

        const sub = gtk.Label.new(if (detail) |d| alloc.dupeSentinel(u8, d, 0) catch "" else "");
        gtk.Widget.setHalign(sub.as(gtk.Widget), .start);
        gtk.Label.setXalign(sub, 0);
        gtk.Label.setEllipsize(sub, .end);
        gtk.Widget.addCssClass(sub.as(gtk.Widget), "urow-sub");
        gtk.Widget.setVisible(sub.as(gtk.Widget), @intFromBool(detail != null));
        gtk.Box.append(grow, sub.as(gtk.Widget));
        gtk.Box.append(root, grow.as(gtk.Widget));

        const right = gtk.Box.new(.horizontal, 10);
        gtk.Widget.setValign(right.as(gtk.Widget), .center);

        const progress = gtk.ProgressBar.new();
        gtk.Widget.addCssClass(progress.as(gtk.Widget), "bar-thin");
        gtk.Widget.setValign(progress.as(gtk.Widget), .center);
        gtk.Widget.setVisible(progress.as(gtk.Widget), 0);
        a11y.setName(progress.as(gtk.Widget), name);
        gtk.Box.append(right, progress.as(gtk.Widget));

        const percent = gtk.Label.new("");
        gtk.Label.setXalign(percent, 1);
        gtk.Label.setWidthChars(percent, 4);
        gtk.Widget.addCssClass(percent.as(gtk.Widget), "urow-percent");
        gtk.Widget.setVisible(percent.as(gtk.Widget), 0);
        gtk.Box.append(right, percent.as(gtk.Widget));

        const status = gtk.Label.new(translations._("Pending"));
        gtk.Widget.setHalign(status.as(gtk.Widget), .end);
        gtk.Label.setXalign(status, 1);
        gtk.Widget.addCssClass(status.as(gtk.Widget), "pkg-status");
        gtk.Widget.addCssClass(status.as(gtk.Widget), "mini");
        gtk.Box.append(right, status.as(gtk.Widget));

        gtk.Box.append(root, right.as(gtk.Widget));

        row.* = .{
            .name = name,
            .root = root,
            .status_label = status,
            .progress = progress,
            .percent_label = percent,
            .sub_label = sub,
        };
        return row;
    }

    /// Keeps the compact row's right-hand widgets in sync with its state:
    /// determinate downloads show bar + percent, indeterminate builds show
    /// bar + stage pill, everything else shows just the pill.
    fn syncRowWidgets(row: *PackageRow) void {
        const running = row.result == .running;
        const pulsing = row.pulse_source != 0;
        const show_percent = running and !pulsing and row.determinate_download;
        const show_pill = !running or pulsing or !row.determinate_download;
        gtk.Widget.setVisible(row.progress.as(gtk.Widget), @intFromBool(running));
        gtk.Widget.setVisible(row.percent_label.as(gtk.Widget), @intFromBool(show_percent));
        gtk.Widget.setVisible(row.status_label.as(gtk.Widget), @intFromBool(show_pill));
        if (row.result == .pending) {
            gtk.Widget.addCssClass(row.root.as(gtk.Widget), "dim");
        } else {
            gtk.Widget.removeCssClass(row.root.as(gtk.Widget), "dim");
        }
    }

    fn on_op_event(ctx: *anyopaque, event: Event) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.handle_event(event);
    }
    fn on_op_done(ctx: *anyopaque, exit_code: u8) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.handle_done(exit_code);
    }

    fn handle_event(self: *Self, event: Event) void {
        defer self.updateOverall();
        switch (event) {
            .info => |i| {
                append_terminal(self, i.message);
                if (std.mem.eql(u8, i.event_type, "TransactionCancelled"))
                    self.priv().cancelled = true;

                // Transaction frames describe the batch, not each package's result.
                if (i.package_name) |name| {
                    if (PackageResult.fromEvent(i.event_type)) |result| {
                        self.advanceOverallPhase(.install);
                        if (ensure_row_named(self, name, name)) |row| {
                            if (row.result != .failed) setRowResult(row, result);
                        }
                        return;
                    }
                    if (find_row(self, name)) |row| {
                        if (!row.result.terminal()) setRowStatus(row, i.event_type);
                    }
                }
            },
            .err => |e| {
                append_terminal(self, e.message);
                const p = self.priv();
                if (p.arena) |arena| {
                    // Plain labels cannot render SGR codes; keep the summary clean.
                    const message = ansi.stripLine(arena.allocator(), e.message) catch e.message;
                    const previous = p.failure_message orelse "";
                    if (std.mem.indexOf(u8, previous, message) == null)
                        p.failure_message = std.fmt.allocPrint(arena.allocator(), "{s}{s}{s}", .{
                            previous, if (previous.len > 0) "\n\n" else "", message,
                        }) catch p.failure_message;
                }
            },
            .alpm_progress => |pr| {
                appendAlpmProgress(self, pr);
                if (overallPhaseFor(pr.progress_type)) |phase| self.advanceOverallPhase(phase);

                if (is_transaction_phase(pr.progress_type)) {
                    var phase_buffer: [1024]u8 = undefined;
                    const label = if (nonEmpty(pr.message)) |message|
                        std.fmt.bufPrint(&phase_buffer, "{s}: {s}", .{ message, pr.package_name }) catch message
                    else
                        phase_label(pr.progress_type);
                    setLabel(self.priv().status_label, label);
                    setLabel(self.priv().overall_title, label);
                    return;
                }

                const is_database = std.mem.eql(u8, pr.progress_type, "DatabaseDownload");
                if (is_database) {
                    setLabel(self.priv().status_label, translations._("Synchronizing databases"));
                }

                const display_name = if (is_database)
                    std.fs.path.basename(pr.package_name)
                else
                    pr.package_name;

                if (ensure_row_named(self, pr.package_name, display_name)) |row| {
                    if (is_database) row.is_database = true;
                    if (isAurPackageFailed(pr.stage)) {
                        var key_buf: [256]u8 = undefined;
                        finalizeProgressKey(self, progressKey(&key_buf, pr));
                        mark_row_failed(row);
                        return;
                    }
                    if (isAurPackageCompleted(pr.stage)) {
                        var key_buf: [256]u8 = undefined;
                        finalizeProgressKey(self, progressKey(&key_buf, pr));
                        mark_row_done(row);
                        return;
                    }
                    // Late build/cleanup progress must not erase confirmed results.
                    if (row.result.terminal()) return;
                    row.result = .running;
                    const stage = nonEmpty(pr.stage) orelse pr.progress_type;
                    if (rowStageChanged(self, row, stage)) {
                        stopRowPulse(row);
                        gtk.ProgressBar.setFraction(row.progress, 0.0);
                    }
                    if (is_database and pr.percent >= 100) {
                        mark_row_done(row);
                        return;
                    }
                    if (isAurBuildStart(pr.progress_type, pr.stage)) {
                        setRowStatus(row, translations._("Building"));
                        startRowPulse(row);
                        return;
                    }

                    stopRowPulse(row);
                    const fraction = progressFraction(
                        pr.progress_type,
                        pr.stage,
                        pr.percent,
                        pr.current_download,
                        pr.total_download,
                    );
                    gtk.ProgressBar.setFraction(row.progress, fraction);
                    row.determinate_download = isDownloadProgress(pr.progress_type) and !isAurLifecycleStage(pr.stage);
                    if (row.determinate_download) {
                        var pct_buf: [16]u8 = undefined;
                        setLabel(row.percent_label, std.fmt.bufPrint(&pct_buf, "{d}%", .{@as(i64, @intFromFloat(fraction * 100.0))}) catch "");
                        self.recordDownload(pr);
                    }
                    syncRowWidgets(row);
                    setRowStatus(row, nonEmpty(pr.message) orelse phase_label(pr.progress_type));
                }
            },
            .flatpak_progress => |pr| {
                handleSimpleProgress(self, translations._("Flatpak"), pr.status, pr.percentage);
            },
            .appimage_progress => |pr| {
                handleSimpleProgress(self, translations._("AppImage"), pr.status, pr.percentage);
            },
            .unknown => {},
        }
    }

    fn progressKey(buf: []u8, pr: anytype) []const u8 {
        return std.fmt.bufPrint(buf, "{s}:{s}", .{ pr.progress_type, pr.package_name }) catch pr.package_name;
    }

    fn is_transaction_phase(progress_type: []const u8) bool {
        return std.mem.eql(u8, progress_type, "LoadStart") or
            std.mem.eql(u8, progress_type, "KeyringStart") or
            std.mem.eql(u8, progress_type, "IntegrityStart") or
            std.mem.eql(u8, progress_type, "ConflictsStart") or
            std.mem.eql(u8, progress_type, "DiskspaceStart");
    }

    fn ensure_row_named(self: *Self, key: []const u8, display: []const u8) ?*PackageRow {
        const p = self.priv();
        if (key.len == 0) return null;
        if (p.rows.get(key)) |row| return row;

        const arena = p.arena orelse return null;
        const alloc = arena.allocator();
        const owned_key = alloc.dupeSentinel(u8, key, 0) catch return null;
        const owned_display = alloc.dupeSentinel(u8, display, 0) catch return null;
        const row = build_row(alloc, owned_display, null) catch return null;

        gtk.Box.append(p.rows_box, row.root.as(gtk.Widget));
        p.rows.put(alloc, owned_key, row) catch return null;
        return row;
    }

    fn phase_label(progress_type: []const u8) []const u8 {
        if (std.mem.eql(u8, progress_type, "AurDownload")) return translations._("Downloading");
        if (std.mem.eql(u8, progress_type, "MakepkgBuild")) return translations._("Building");
        if (std.mem.eql(u8, progress_type, "MakepkgPackage")) return translations._("Packaging");
        if (std.mem.eql(u8, progress_type, "PackageDownload")) return translations._("Downloading");
        if (std.mem.eql(u8, progress_type, "DatabaseDownload")) return translations._("Downloading");
        if (std.mem.eql(u8, progress_type, "AddStart")) return translations._("Installing");
        if (std.mem.eql(u8, progress_type, "UpgradeStart")) return translations._("Upgrading");
        if (std.mem.eql(u8, progress_type, "DowngradeStart")) return translations._("Downgrading");
        if (std.mem.eql(u8, progress_type, "ReinstallStart")) return translations._("Reinstalling");
        if (std.mem.eql(u8, progress_type, "RemoveStart")) return translations._("Removing");
        if (std.mem.eql(u8, progress_type, "KeyringStart")) return translations._("Checking keyring");
        if (std.mem.eql(u8, progress_type, "IntegrityStart")) return translations._("Checking integrity");
        if (std.mem.eql(u8, progress_type, "LoadStart")) return translations._("Loading packages");
        if (std.mem.eql(u8, progress_type, "ConflictsStart")) return translations._("Checking conflicts");
        if (std.mem.eql(u8, progress_type, "DiskspaceStart")) return translations._("Checking disk space");
        return translations._("Working");
    }

    fn fractionFromPercent(percent: i64) f64 {
        const clamped = if (percent < 0)
            0
        else if (percent > 100)
            100
        else
            percent;

        return @as(f64, @floatFromInt(clamped)) / 100.0;
    }

    fn progressFraction(
        progress_type: []const u8,
        stage: ?[]const u8,
        percent: i64,
        current: i64,
        total: i64,
    ) f64 {
        if (isDownloadProgress(progress_type) and
            !isAurLifecycleStage(stage) and
            total > 0)
        {
            const safe_current = @max(current, 0);
            const fraction = @as(f64, @floatFromInt(safe_current)) /
                @as(f64, @floatFromInt(total));
            return @min(fraction, 1.0);
        }
        return fractionFromPercent(percent);
    }

    fn isDownloadProgress(progress_type: []const u8) bool {
        return std.mem.eql(u8, progress_type, "PackageDownload") or
            std.mem.eql(u8, progress_type, "DatabaseDownload") or
            std.mem.eql(u8, progress_type, "AurDownload");
    }

    // ------------------------------------------------------------------
    // Overall progress (docs/updates-redesign): one bar above the rows,
    // aggregated from the per-package events. Pure helpers are unit
    // tested at the bottom of this file.
    // ------------------------------------------------------------------

    fn overallPhaseFor(progress_type: []const u8) ?OverallPhase {
        if (is_transaction_phase(progress_type)) return .prep;
        if (isDownloadProgress(progress_type)) return .download;
        if (std.mem.eql(u8, progress_type, "MakepkgBuild") or
            std.mem.eql(u8, progress_type, "MakepkgPackage") or
            std.mem.eql(u8, progress_type, "AddStart") or
            std.mem.eql(u8, progress_type, "UpgradeStart") or
            std.mem.eql(u8, progress_type, "DowngradeStart") or
            std.mem.eql(u8, progress_type, "ReinstallStart") or
            std.mem.eql(u8, progress_type, "RemoveStart")) return .install;
        return null;
    }

    fn clamp01(value: f64) f64 {
        return @min(@max(value, 0.0), 1.0);
    }

    fn downloadFraction(sum_current: i64, sum_total: i64, mean_percent: f64) f64 {
        if (sum_total > 0) {
            return clamp01(@as(f64, @floatFromInt(@max(sum_current, 0))) /
                @as(f64, @floatFromInt(sum_total)));
        }
        return clamp01(mean_percent);
    }

    fn installFraction(done: usize, active: f64, total: usize) f64 {
        if (total == 0) return 0;
        return clamp01((@as(f64, @floatFromInt(done)) + clamp01(active)) /
            @as(f64, @floatFromInt(total)));
    }

    fn monotonicFraction(previous: f64, next: f64) f64 {
        return @max(previous, clamp01(next));
    }

    fn advanceOverallPhase(self: *Self, phase: OverallPhase) void {
        const p = self.priv();
        if (@backingInt(phase) <= @backingInt(p.overall.phase)) return;
        p.overall.phase = phase;
        p.overall.fraction = 0;
        p.overall.last_bytes = -1;
        p.overall.speed_bps = 0;
        syncPhaseChips(self);
    }

    fn recordDownload(self: *Self, pr: anytype) void {
        const p = self.priv();
        const arena = p.arena orelse return;
        const alloc = arena.allocator();
        const key = alloc.dupe(u8, pr.package_name) catch return;
        const entry = p.overall.downloads.getOrPut(alloc, key) catch {
            alloc.free(key);
            return;
        };
        if (!entry.found_existing) entry.value_ptr.* = .{};
        const sample = entry.value_ptr;
        sample.current = @max(sample.current, pr.current_download);
        if (pr.total_download > 0) sample.total = @max(sample.total, pr.total_download);
        sample.percent = @max(sample.percent, pr.percent);
        sample.database = std.mem.eql(u8, pr.progress_type, "DatabaseDownload");

        var sum: i64 = 0;
        var it = p.overall.downloads.valueIterator();
        while (it.next()) |s| sum += @max(s.current, 0);
        const now = glib.getMonotonicTime();
        if (p.overall.last_bytes >= 0 and now > p.overall.last_time_us) {
            const dt = @as(f64, @floatFromInt(now - p.overall.last_time_us)) / 1_000_000.0;
            const delta = @as(f64, @floatFromInt(sum - p.overall.last_bytes));
            if (dt > 0 and delta >= 0) {
                const instant = delta / dt;
                p.overall.speed_bps = if (p.overall.speed_bps == 0)
                    instant
                else
                    0.6 * p.overall.speed_bps + 0.4 * instant;
            }
        }
        p.overall.last_bytes = sum;
        p.overall.last_time_us = now;
    }

    fn countPackageRows(self: *Self) usize {
        const p = self.priv();
        var total: usize = 0;
        var it = p.rows.valueIterator();
        while (it.next()) |row| {
            if (!row.*.is_database) total += 1;
        }
        return total;
    }

    fn setPhaseChip(label: *gtk.Label, state: ?[:0]const u8) void {
        const widget = label.as(gtk.Widget);
        gtk.Widget.removeCssClass(widget, "active");
        gtk.Widget.removeCssClass(widget, "done");
        gtk.Widget.removeCssClass(widget, "err");
        if (state) |s| gtk.Widget.addCssClass(widget, s);
    }

    fn syncPhaseChips(self: *Self) void {
        const p = self.priv();
        switch (p.overall.phase) {
            .prep, .download => {
                setPhaseChip(p.phase_download, "active");
                setPhaseChip(p.phase_install, null);
            },
            .install => {
                setPhaseChip(p.phase_download, "done");
                setPhaseChip(p.phase_install, "active");
            },
        }
    }

    fn startOverallPulse(self: *Self) void {
        const p = self.priv();
        if (p.overall_pulse != 0) return;
        gtk.ProgressBar.pulse(p.overall_bar);
        p.overall_pulse = glib.timeoutAdd(100, &onOverallPulse, self);
    }

    fn stopOverallPulse(self: *Self) void {
        const p = self.priv();
        if (p.overall_pulse == 0) return;
        _ = glib.Source.remove(p.overall_pulse);
        p.overall_pulse = 0;
    }

    fn onOverallPulse(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const p = self.priv();
        if (p.overall_pulse == 0) return 0;
        gtk.ProgressBar.pulse(p.overall_bar);
        return 1;
    }

    fn resetOverallUI(self: *Self) void {
        const p = self.priv();
        stopOverallPulse(self);
        p.overall = .{};
        const widget = p.overall_card.as(gtk.Widget);
        gtk.Widget.removeCssClass(widget, "overall-ok");
        gtk.Widget.removeCssClass(widget, "overall-err");
        gtk.Widget.removeCssClass(widget, "overall-warn");
        gtk.ProgressBar.setFraction(p.overall_bar, 0.0);
        setLabel(p.overall_pct, "");
        setLabel(p.overall_meta, "");
        setLabel(p.overall_title, translations._("Preparing transaction"));
        syncPhaseChips(self);
    }

    fn updateOverall(self: *Self) void {
        const p = self.priv();
        if (p.finished) return;

        var sum_current: i64 = 0;
        var sum_total: i64 = 0;
        var percent_sum: f64 = 0;
        var samples: usize = 0;
        var completed: usize = 0;
        var it = p.overall.downloads.valueIterator();
        while (it.next()) |s| {
            sum_current += @max(s.current, 0);
            sum_total += @max(s.total, 0);
            percent_sum += @as(f64, @floatFromInt(std.math.clamp(s.percent, 0, 100)));
            samples += 1;
            if (!s.database and ((s.total > 0 and s.current >= s.total) or s.percent >= 100))
                completed += 1;
        }

        switch (p.overall.phase) {
            .prep => {
                startOverallPulse(self);
                setLabel(p.overall_pct, "");
                setLabel(p.overall_meta, "");
            },
            .download => {
                stopOverallPulse(self);
                const mean = if (samples > 0)
                    percent_sum / @as(f64, @floatFromInt(samples)) / 100.0
                else
                    0;
                const total = if (sum_total > 0) sum_total else p.overall.seed_total;
                const fraction = monotonicFraction(p.overall.fraction, downloadFraction(sum_current, total, mean));
                p.overall.fraction = fraction;
                gtk.ProgressBar.setFraction(p.overall_bar, fraction);
                var pct_buf: [16]u8 = undefined;
                setLabel(p.overall_pct, std.fmt.bufPrint(&pct_buf, "{d}%", .{@as(i64, @intFromFloat(fraction * 100.0))}) catch "");
                setLabel(p.overall_title, translations._("Downloading packages"));

                var cur_buf: [32]u8 = undefined;
                var tot_buf: [32]u8 = undefined;
                var speed_buf: [32]u8 = undefined;
                var meta_buf: [256]u8 = undefined;
                const cur = size_helper.convert_null_term(&cur_buf, sum_current);
                const tot = size_helper.convert_null_term(&tot_buf, total);
                var meta: []const u8 = std.fmt.bufPrint(&meta_buf, "{s} {s} {s}", .{ cur, translations._("of"), tot }) catch "";
                if (p.overall.speed_bps > 1.0 and total > sum_current) {
                    const speed = size_helper.convert_null_term(&speed_buf, @intFromFloat(p.overall.speed_bps));
                    const eta: i64 = @intFromFloat(@as(f64, @floatFromInt(total - sum_current)) / p.overall.speed_bps);
                    meta = std.fmt.bufPrint(&meta_buf, "{s} {s} {s} · {s}/s · {s} {d} {s}", .{
                        cur,                     translations._("of"), tot,                      speed,
                        translations._("about"), eta,                  translations._("s left"),
                    }) catch meta;
                }
                var tail_buf: [96]u8 = undefined;
                const tail = std.fmt.bufPrint(&tail_buf, " · {d} {s} {d} {s}", .{
                    completed, translations._("of"), countPackageRows(self), translations._("packages downloaded"),
                }) catch "";
                var full_buf: [384]u8 = undefined;
                setLabel(p.overall_meta, std.fmt.bufPrint(&full_buf, "{s}{s}", .{ meta, tail }) catch meta);
            },
            .install => {
                stopOverallPulse(self);
                var succeeded: usize = 0;
                var processed: usize = 0;
                var total: usize = 0;
                var active: f64 = 0;
                var rows = p.rows.valueIterator();
                while (rows.next()) |row| {
                    if (row.*.is_database) continue;
                    total += 1;
                    if (row.*.result.terminal()) {
                        processed += 1;
                        if (row.*.result.succeeded()) succeeded += 1;
                    } else if (row.*.result == .running and !row.*.determinate_download) {
                        active = @max(active, gtk.ProgressBar.getFraction(row.*.progress));
                    }
                }
                const fraction = monotonicFraction(p.overall.fraction, installFraction(succeeded, active, total));
                p.overall.fraction = fraction;
                gtk.ProgressBar.setFraction(p.overall_bar, fraction);
                var pct_buf: [16]u8 = undefined;
                setLabel(p.overall_pct, std.fmt.bufPrint(&pct_buf, "{d}%", .{@as(i64, @intFromFloat(fraction * 100.0))}) catch "");
                setLabel(p.overall_title, translations._("Installing packages"));
                var meta_buf: [128]u8 = undefined;
                setLabel(p.overall_meta, std.fmt.bufPrint(&meta_buf, "{d} {s} {d} {s}", .{
                    processed, translations._("of"), total, translations._("packages processed"),
                }) catch "");
            },
        }
    }

    fn finishOverall(self: *Self, outcome: Outcome) void {
        const p = self.priv();
        stopOverallPulse(self);

        var done: usize = 0;
        var total: usize = 0;
        var rows = p.rows.valueIterator();
        while (rows.next()) |row| {
            if (row.*.is_database) continue;
            total += 1;
            if (row.*.result.terminal()) done += 1;
        }

        const widget = p.overall_card.as(gtk.Widget);
        gtk.Widget.removeCssClass(widget, "overall-ok");
        gtk.Widget.removeCssClass(widget, "overall-err");
        gtk.Widget.removeCssClass(widget, "overall-warn");
        switch (outcome) {
            .success => {
                gtk.Widget.addCssClass(widget, "overall-ok");
                p.overall.fraction = 1.0;
                gtk.ProgressBar.setFraction(p.overall_bar, 1.0);
                setLabel(p.overall_pct, "100%");
                setLabel(p.overall_title, translations._("Completed"));
                setPhaseChip(p.phase_download, "done");
                setPhaseChip(p.phase_install, "done");
            },
            .failed, .cancelled => {
                gtk.Widget.addCssClass(widget, if (outcome == .failed) "overall-err" else "overall-warn");
                gtk.ProgressBar.setFraction(p.overall_bar, p.overall.fraction);
                var pct_buf: [16]u8 = undefined;
                setLabel(p.overall_pct, std.fmt.bufPrint(&pct_buf, "{d}%", .{@as(i64, @intFromFloat(p.overall.fraction * 100.0))}) catch "");
                setLabel(p.overall_title, if (outcome == .failed) translations._("Failed") else translations._("Cancelled"));
                if (@backingInt(p.overall.phase) > @backingInt(OverallPhase.download)) {
                    setPhaseChip(p.phase_download, "done");
                } else {
                    setPhaseChip(p.phase_download, "err");
                }
                setPhaseChip(p.phase_install, if (p.overall.phase == .install) "err" else null);
            },
        }
        var meta_buf: [128]u8 = undefined;
        setLabel(p.overall_meta, std.fmt.bufPrint(&meta_buf, "{d} {s} {d} {s}", .{
            done, translations._("of"), total, translations._("packages processed"),
        }) catch "");
    }

    fn stageChanged(previous: ?[]const u8, current: []const u8) bool {
        const old = previous orelse return true;
        return !std.mem.eql(u8, old, current);
    }

    fn nonEmpty(value: ?[]const u8) ?[]const u8 {
        const text = value orelse return null;
        return if (text.len == 0) null else text;
    }

    fn find_row(self: *Self, name: []const u8) ?*PackageRow {
        return self.priv().rows.get(name);
    }

    fn isAurLifecycleStage(stage: ?[]const u8) bool {
        const value = stage orelse return false;
        return std.mem.startsWith(u8, value, "aur_");
    }

    fn isAurBuildStart(progress_type: []const u8, stage: ?[]const u8) bool {
        return std.mem.eql(u8, progress_type, "MakepkgBuild") and
            if (stage) |value| std.mem.eql(u8, value, "aur_build_start") else false;
    }

    fn isAurPackageFailed(stage: ?[]const u8) bool {
        return if (stage) |value| std.mem.eql(u8, value, "aur_package_failed") else false;
    }

    fn isAurPackageCompleted(stage: ?[]const u8) bool {
        return if (stage) |value| std.mem.eql(u8, value, "aur_package_completed") else false;
    }

    fn startRowPulse(row: *PackageRow) void {
        if (row.pulse_source != 0) return;
        gtk.ProgressBar.pulse(row.progress);
        row.pulse_source = glib.timeoutAdd(100, &onRowPulse, row);
        syncRowWidgets(row);
    }

    fn stopRowPulse(row: *PackageRow) void {
        if (row.pulse_source == 0) return;
        _ = glib.Source.remove(row.pulse_source);
        row.pulse_source = 0;
        syncRowWidgets(row);
    }

    fn onRowPulse(data: ?*anyopaque) callconv(.c) c_int {
        const row: *PackageRow = @ptrCast(@alignCast(data.?));
        if (row.pulse_source == 0) return 0;
        gtk.ProgressBar.pulse(row.progress);
        return 1;
    }

    fn mark_row_done(row: *PackageRow) void {
        if (!row.result.terminal()) setRowResult(row, .done);
    }

    fn mark_row_failed(row: *PackageRow) void {
        setRowResult(row, .failed);
    }

    fn setRowResult(row: *PackageRow, result: PackageResult) void {
        stopRowPulse(row);
        row.result = result;
        setRowStatus(row, result.label());
        const widget = row.status_label.as(gtk.Widget);
        gtk.Widget.removeCssClass(widget, "status-done");
        gtk.Widget.removeCssClass(widget, "status-failed");
        switch (result) {
            .done, .installed, .upgraded, .downgraded, .reinstalled, .removed => {
                gtk.ProgressBar.setFraction(row.progress, 1.0);
                gtk.Widget.addCssClass(widget, "status-done");
            },
            .failed => gtk.Widget.addCssClass(widget, "status-failed"),
            else => {},
        }
        syncRowWidgets(row);
    }

    const Outcome = enum { success, failed, cancelled };

    fn showFinishedUI(self: *Self, outcome: Outcome, detail: []const u8) void {
        const p = self.priv();

        const icon: [:0]const u8 = switch (outcome) {
            .success => "checkmark-small-symbolic",
            .failed => "dialog-error-symbolic",
            .cancelled => "dialog-warning-symbolic",
        };
        const tone: [:0]const u8 = switch (outcome) {
            .success => "success",
            .failed => "error",
            .cancelled => "warning",
        };

        gtk.Image.setFromIconName(p.status_icon, icon);
        gtk.Widget.setVisible(p.status_icon.as(gtk.Widget), 1);
        gtk.Widget.removeCssClass(p.status_icon.as(gtk.Widget), "success");
        gtk.Widget.removeCssClass(p.status_icon.as(gtk.Widget), "error");
        gtk.Widget.removeCssClass(p.status_icon.as(gtk.Widget), "warning");
        gtk.Widget.addCssClass(p.status_icon.as(gtk.Widget), tone);

        gtk.Widget.removeCssClass(p.close_button.as(gtk.Widget), "suggested-action");
        gtk.Widget.removeCssClass(p.close_button.as(gtk.Widget), "destructive-action");
        switch (outcome) {
            .success => {
                gtk.Widget.addCssClass(p.close_button.as(gtk.Widget), "suggested-action");
                gtk.Button.setLabel(p.close_button, translations._("Done"));
                setLabel(p.title_label, translations._("Transaction Completed"));
            },
            .failed => {
                gtk.Widget.addCssClass(p.close_button.as(gtk.Widget), "destructive-action");
                gtk.Button.setLabel(p.close_button, translations._("Close"));
                setLabel(p.title_label, translations._("Operation failed"));
            },
            .cancelled => {
                gtk.Button.setLabel(p.close_button, translations._("Close"));
                setLabel(p.title_label, translations._("Operation cancelled"));
            },
        }

        setLabel(p.status_label, detail);
        gtk.Widget.setVisible(p.close_button.as(gtk.Widget), 1);
        self.finishOverall(outcome);
        _ = gtk.Widget.grabFocus(p.close_button.as(gtk.Widget));
    }

    fn handle_done(self: *Self, exit_code: u8) void {
        const p = self.priv();
        var buf: [64]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "{s} ({s} {d})", .{ translations._("Finished"), translations._("exit"), exit_code }) catch translations._("Finished");
        append_terminal(self, msg);

        p.finished = true;

        const outcome: Outcome = if (p.cancelled)
            .cancelled
        else if (exit_code == 0 and p.failure_message == null)
            .success
        else
            .failed;

        // Finish rows first so the overall card counts final results.
        var it = p.rows.valueIterator();
        while (it.next()) |row_ptr| {
            const row = row_ptr.*;
            setRowResult(row, row.result.finish(outcome));
        }

        switch (outcome) {
            .cancelled => self.showFinishedUI(outcome, translations._("Operation cancelled.")),
            .success => self.showFinishedUI(outcome, translations._("All operations finished successfully.")),
            .failed => {
                var fail_buf: [128]u8 = undefined;
                const fallback = if (p.privileged and (exit_code == 126 or exit_code == 127))
                    translations._("Permission to manage packages was not granted. Try again and approve the authorization request to continue.")
                else
                    std.fmt.bufPrint(&fail_buf, "{s} ({s} {d})", .{ translations._("Could not complete the requested operation."), translations._("exit"), exit_code }) catch translations._("Could not complete the requested operation.");
                const detail = p.failure_message orelse fallback;
                const end = std.mem.indexOf(u8, detail, "\n\nTechnical details:") orelse
                    std.mem.indexOf(u8, detail, "\nTechnical details:") orelse detail.len;
                self.showFinishedUI(outcome, detail[0..end]);
            },
        }

        if (p.on_complete) |cb| {
            log.debug("on_complete set, ctx={}", .{p.on_complete_ctx != null});
            if (p.on_complete_ctx) |c| cb(c, outcome == .success);
        } else {
            log.debug("on_complete is NULL", .{});
        }

        if (p.operation) |op| {
            if (op.reader) |t| t.join();
            op.threaded.deinit();
            std.heap.c_allocator.destroy(op);
            p.operation = null;
        }
    }

    fn appendAlpmProgress(self: *Self, pr: anytype) void {
        const line = formatAlpmProgress(std.heap.c_allocator, pr) catch return;
        defer std.heap.c_allocator.free(line);

        var key_buf: [256]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{s}:{s}", .{ pr.progress_type, pr.package_name }) catch line;
        updateProgressLine(self, key, line);
    }

    fn formatAlpmProgress(allocator: std.mem.Allocator, pr: anytype) ![]u8 {
        const message = nonEmpty(pr.message) orelse
            nonEmpty(pr.stage) orelse
            phase_label(pr.progress_type);
        const display_name = if (std.mem.eql(u8, pr.progress_type, "DatabaseDownload"))
            std.fs.path.basename(pr.package_name)
        else
            pr.package_name;
        return std.fmt.allocPrint(
            allocator,
            "[{s}] {s} — {s} ({d}%)",
            .{ pr.progress_type, display_name, message, pr.percent },
        );
    }

    fn handleSimpleProgress(
        self: *Self,
        backend: []const u8,
        status: ?[]const u8,
        percentage: i64,
    ) void {
        self.advanceOverallPhase(.install);
        const message = nonEmpty(status) orelse translations._("Working");
        if (formatSimpleProgress(std.heap.c_allocator, backend, status, percentage)) |line| {
            defer std.heap.c_allocator.free(line);
            updateProgressLine(self, backend, line);
        } else |_| {}

        if (ensure_row_named(self, backend, backend)) |row| {
            if (row.result.terminal()) return;
            row.result = .running;
            row.determinate_download = false;
            setRowStatus(row, message);
            gtk.ProgressBar.setFraction(row.progress, fractionFromPercent(percentage));
            syncRowWidgets(row);
        }
    }

    fn formatSimpleProgress(
        allocator: std.mem.Allocator,
        backend: []const u8,
        status: ?[]const u8,
        percentage: i64,
    ) ![]u8 {
        return std.fmt.allocPrint(
            allocator,
            "[{s}] {s} ({d}%)",
            .{ backend, nonEmpty(status) orelse translations._("Working"), percentage },
        );
    }

    /// A row's status changes while focus is elsewhere, and non-focusable static
    /// text is never announced. Writing the same text as the progress bar's
    /// accessible description fires a property change an AT will speak.
    fn setRowStatus(row: *PackageRow, text: []const u8) void {
        var strip_buf: [256]u8 = undefined;
        const stripped = ansi.stripToBuffer(&strip_buf, text);
        setLabel(row.status_label, stripped);
        a11y.setDescription(row.progress.as(gtk.Widget), stripped);
    }

    fn setLabel(label: *gtk.Label, text: []const u8) void {
        // Labels cannot render SGR codes; strip them so styled backend
        // messages stay readable outside the terminal view.
        var stripped_buf: [1024]u8 = undefined;
        var owned: ?[]u8 = null;
        defer if (owned) |bytes| std.heap.c_allocator.free(bytes);
        var visible = text;
        if (std.mem.indexOfScalar(u8, text, 0x1b) != null) {
            if (text.len <= stripped_buf.len) {
                visible = ansi.stripToBuffer(&stripped_buf, text);
            } else {
                if (ansi.stripLine(std.heap.c_allocator, text)) |stripped| {
                    owned = stripped;
                    visible = stripped;
                } else |_| {}
            }
        }
        const value = std.heap.c_allocator.dupeSentinel(u8, visible, 0) catch return;
        defer std.heap.c_allocator.free(value);
        gtk.Label.setLabel(label, value);
    }

    fn append_terminal(self: *Self, text: []const u8) void {
        const p = self.priv();
        const normalized = normalizeTerminalText(text);
        var line = ansi.renderLine(std.heap.c_allocator, normalized) catch return;
        defer line.deinit(std.heap.c_allocator);
        if (p.arena) |arena| {
            // Key deduplication on visible text so styled repeats collapse.
            if (!rememberTerminalLine(arena.allocator(), &p.terminal_lines, line.text)) return;
        }

        const buffer = gtk.TextView.getBuffer(p.terminal_view);
        var end: gtk.TextIter = undefined;
        gtk.TextBuffer.getEndIter(buffer, &end);

        self.insertAnsiLine(buffer, &end, line);
        gtk.TextBuffer.insert(buffer, &end, "\n", 1);

        self.scrollTerminalToBottom();
    }

    fn updateProgressLine(self: *Self, key: []const u8, text: []const u8) void {
        const p = self.priv();
        const normalized = normalizeTerminalText(text);
        var line = ansi.renderLine(std.heap.c_allocator, normalized) catch return;
        defer line.deinit(std.heap.c_allocator);
        const buffer = gtk.TextView.getBuffer(p.terminal_view);

        if (p.progress_lines.get(key)) |progress_line| {
            var start: gtk.TextIter = undefined;
            gtk.TextBuffer.getIterAtMark(buffer, &start, progress_line.start);

            var end = start;
            if (gtk.TextIter.getCharsInLine(&end) > 0) {
                _ = gtk.TextIter.forwardToLineEnd(&end);
            }
            gtk.TextBuffer.delete(buffer, &start, &end);
            gtk.TextBuffer.getIterAtMark(buffer, &start, progress_line.start);
            self.insertAnsiLine(buffer, &start, line);
        } else {
            const arena = p.arena orelse return;
            var end: gtk.TextIter = undefined;
            gtk.TextBuffer.getEndIter(buffer, &end);
            const start_mark = gtk.TextBuffer.createMark(buffer, null, &end, 1);
            self.insertAnsiLine(buffer, &end, line);
            const end_mark = gtk.TextBuffer.createMark(buffer, null, &end, 0);
            gtk.TextBuffer.insert(buffer, &end, "\n", 1);

            const owned_key = arena.allocator().dupe(u8, key) catch return;
            p.progress_lines.put(arena.allocator(), owned_key, .{ .start = start_mark, .end = end_mark }) catch return;
        }

        self.scrollTerminalToBottom();
    }

    fn finalizeProgressKey(self: *Self, key: []const u8) void {
        const p = self.priv();
        if (p.progress_lines.fetchRemove(key)) |kv| {
            const buffer = gtk.TextView.getBuffer(p.terminal_view);
            gtk.TextBuffer.deleteMark(buffer, kv.value.start);
            gtk.TextBuffer.deleteMark(buffer, kv.value.end);
        }
    }

    fn scrollTerminalToBottom(self: *Self) void {
        const p = self.priv();
        const buffer = gtk.TextView.getBuffer(p.terminal_view);
        var end: gtk.TextIter = undefined;
        gtk.TextBuffer.getEndIter(buffer, &end);
        const mark = gtk.TextBuffer.createMark(buffer, null, &end, 0);
        gtk.TextView.scrollToMark(p.terminal_view, mark, 0, 1, 0, 1);
        gtk.TextBuffer.deleteMark(buffer, mark);
    }

    /// Inserts one parsed ANSI line at `iter`, tagging each styled run.
    /// The insert call advances `iter` past the inserted text; the run's
    /// start is recovered by offset because mutations invalidate any
    /// iterator copies taken beforehand.
    fn insertAnsiLine(self: *Self, buffer: *gtk.TextBuffer, iter: *gtk.TextIter, line: ansi.Line) void {
        for (line.runs) |segment| {
            if (segment.text.len == 0) continue;
            const run_start_offset = gtk.TextIter.getOffset(iter);
            const text_z = std.heap.c_allocator.dupeSentinel(u8, segment.text, 0) catch continue;
            defer std.heap.c_allocator.free(text_z);
            gtk.TextBuffer.insert(buffer, iter, text_z.ptr, @intCast(segment.text.len));
            if (self.ansiTag(buffer, segment.attrs)) |tag| {
                var run_start: gtk.TextIter = undefined;
                gtk.TextBuffer.getIterAtOffset(buffer, &run_start, run_start_offset);
                gtk.TextBuffer.applyTag(buffer, tag, &run_start, iter);
            }
        }
    }

    /// Lazily creates and caches a GtkTextTag matching the ANSI
    /// attributes. Tags are keyed by the raw attributes because their
    /// colors depend on the theme; `applyAnsiColors` resolves them and
    /// runs again after a palette change. Non-SGR sequences were already
    /// dropped by the parser; full terminal emulation stays out of scope.
    fn ansiTag(self: *Self, buffer: *gtk.TextBuffer, attrs: ansi.Attrs) ?*gtk.TextTag {
        const p = self.priv();
        if (attrs.isEmpty()) return null;

        var name_buf: [48]u8 = undefined;
        const name = std.fmt.bufPrintSentinel(&name_buf, "ansi-{x}-{x}-{d}{d}{d}{d}{d}{d}", .{
            rgbValue(attrs.fg),
            rgbValue(attrs.bg),
            @intFromBool(attrs.bold),
            @intFromBool(attrs.italic),
            @intFromBool(attrs.underline),
            @intFromBool(attrs.hidden),
            @intFromBool(attrs.dim),
            @intFromBool(attrs.inverse),
        }, 0) catch return null;

        if (p.ansi_tags.get(name)) |entry| return entry.tag;

        const table = gtk.TextBuffer.getTagTable(buffer);
        if (gtk.TextTagTable.lookup(table, name)) |existing| {
            cacheTerminalTag(self, name, .{ .tag = existing, .attrs = attrs });
            return existing;
        }

        const tag = gtk.TextBuffer.createTag(buffer, name, null);
        if (attrs.bold) setTagInt(tag, "weight", 600);
        if (attrs.italic) setTagInt(tag, "style", 2);
        if (attrs.underline) setTagInt(tag, "underline", 1);
        // Hidden text renders struck out.
        if (attrs.hidden) setTagInt(tag, "strikethrough", 1);
        self.applyAnsiColors(tag, attrs);

        cacheTerminalTag(self, name, .{ .tag = tag, .attrs = attrs });
        return tag;
    }

    fn applyAnsiColors(self: *Self, tag: *gtk.TextTag, attrs: ansi.Attrs) void {
        const colors = resolveAnsiColors(attrs, self.rolePalette());
        var hex: [8]u8 = undefined;
        if (colors.fg) |color| setTagString(tag, "foreground", hexColor(color, &hex));
        if (colors.bg) |color| setTagString(tag, "background", hexColor(color, &hex));
    }

    /// Reads every role at once: each read toggles a class on the
    /// terminal view, which restyles its whole buffer.
    fn rolePalette(self: *Self) *const RolePalette {
        const p = self.priv();
        if (!p.role_rgb_ready) {
            const view = p.terminal_view.as(gtk.Widget);
            for (&p.role_rgb, 0..) |*slot, index| {
                var hex: [8]u8 = undefined;
                slot.* = parseHex(theme.roleColor(view, @fromBackingInt(@intCast(index)), &hex));
            }
            p.role_rgb_ready = true;
        }
        return &p.role_rgb;
    }

    fn onThemeChanged(data: ?*anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const p = self.priv();
        p.role_rgb_ready = false;
        var entries = p.ansi_tags.valueIterator();
        while (entries.next()) |entry| self.applyAnsiColors(entry.tag, entry.attrs);
    }

    fn cacheTerminalTag(self: *Self, name: [:0]const u8, tag: AnsiTag) void {
        const p = self.priv();
        const owned = std.heap.c_allocator.dupeSentinel(u8, name, 0) catch return;
        p.ansi_tags.put(std.heap.c_allocator, owned, tag) catch {
            std.heap.c_allocator.free(owned);
        };
    }

    fn setTagString(tag: *gtk.TextTag, property: [*:0]const u8, value: [*:0]const u8) void {
        var gvalue = gobject.ext.Value.newFrom(@as(?[*:0]const u8, value));
        defer gvalue.unset();
        gobject.Object.setProperty(@ptrCast(@alignCast(tag)), property, &gvalue);
    }

    fn setTagInt(tag: *gtk.TextTag, property: [*:0]const u8, value: c_int) void {
        var gvalue = gobject.ext.Value.newFrom(value);
        defer gvalue.unset();
        gobject.Object.setProperty(@ptrCast(@alignCast(tag)), property, &gvalue);
    }

    fn rememberTerminalLine(
        allocator: std.mem.Allocator,
        lines: *std.StringHashMapUnmanaged(void),
        line: []const u8,
    ) bool {
        if (lines.contains(line)) return false;

        const owned = allocator.dupe(u8, line) catch return true;
        lines.put(allocator, owned, {}) catch {
            allocator.free(owned);
            return true;
        };
        return true;
    }

    fn normalizeTerminalText(text: []const u8) []const u8 {
        var end = text.len;
        while (end > 0 and (text[end - 1] == '\r' or text[end - 1] == '\n')) {
            end -= 1;
        }
        return text[0..end];
    }

    fn on_terminal_toggle(self: *Self) callconv(.c) void {
        const p = self.priv();
        p.terminal_visible = !p.terminal_visible;
        gtk.Widget.setVisible(p.terminal_scroll.as(gtk.Widget), @intFromBool(p.terminal_visible));
    }

    fn on_close(self: *Self) callconv(.c) void {
        if (support.getWindow(ShellyWindow, self)) |win| {
            win.hideLockout();
        }
    }

    fn on_key_pressed(self: *Self, keyval: c_uint, keycode: c_uint, state: gdk.ModifierType) callconv(.c) c_int {
        const p = self.priv();
        if (!p.finished) return 0;
        if (keyval == gdk.KEY_Escape) {
            if (support.getWindow(ShellyWindow, self)) |win| win.hideLockout();
            return 1;
        }
        _ = keycode;
        _ = state;
        return 0;
    }

    fn on_op_question(ctx: *anyopaque, pending: *PendingQuestion) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.handle_question(pending);
    }

    const Replacement = struct {
        placeholder: []const u8,
        value: []const u8,
    };

    fn replacePlaceholders(
        allocator: std.mem.Allocator,
        template: []const u8,
        replacements: []const Replacement,
    ) ![]u8 {
        var current = try allocator.dupe(u8, template);
        errdefer allocator.free(current);

        for (replacements) |replacement| {
            const next = try std.mem.replaceOwned(
                u8,
                allocator,
                current,
                replacement.placeholder,
                replacement.value,
            );
            allocator.free(current);
            current = next;
        }

        return current;
    }

    fn formatPackageConflictQuestion(
        allocator: std.mem.Allocator,
        arguments: []const []const u8,
    ) ![]u8 {
        if (arguments.len < 5) return error.MissingQuestionArguments;

        const template = translations._(
            "{package_one}-{version_one} conflicts with {package_two}-{version_two}. Remove {package_to_remove}?",
        );

        const replacements = [_]Replacement{
            .{
                .placeholder = "{package_one}",
                .value = arguments[0],
            },
            .{
                .placeholder = "{version_one}",
                .value = arguments[1],
            },
            .{
                .placeholder = "{package_two}",
                .value = arguments[2],
            },
            .{
                .placeholder = "{version_two}",
                .value = arguments[3],
            },
            .{
                .placeholder = "{package_to_remove}",
                .value = arguments[4],
            },
        };

        return replacePlaceholders(
            allocator,
            template,
            &replacements,
        );
    }

    fn getQuestionText(
        allocator: std.mem.Allocator,
        question_kind: []const u8,
        arguments: []const []const u8,
        fallback: []const u8,
    ) ![:0]const u8 {
        if (std.mem.eql(
            u8,
            question_kind,
            "CacheCleanExtraEntries",
        )) {
            return allocator.dupeSentinel(u8, translations._(
                "Would you like to remove extra cache entries?",
            ), 0);
        }

        if (std.mem.eql(u8, question_kind, "PackageConflict")) {
            if (arguments.len < 5) {
                return allocator.dupeSentinel(u8, fallback, 0);
            }

            const formatted = try formatPackageConflictQuestion(
                allocator,
                arguments,
            );
            defer allocator.free(formatted);

            return allocator.dupeSentinel(u8, formatted, 0);
        }

        return allocator.dupeSentinel(u8, fallback, 0);
    }

    fn handle_question(self: *Self, pending: *PendingQuestion) void {
        const p = self.priv();
        log.debug("handle_question: question_layer={*}", .{p.question_layer});

        switch (pending.request) {
            .yes_no => |q| {
                const qa = pending.arena.allocator();

                const text_z = getQuestionText(
                    qa,
                    q.question_kind,
                    q.arguments,
                    q.question_text,
                ) catch {
                    pending.operation.answerYesNo(q.question_id, false) catch {};
                    pending.destroy();
                    return;
                };

                pending.on_dismiss = &dismiss_question;
                pending.dismiss_ctx = self;

                const dialog = ConfirmDialog.new(translations._("Confirm"), text_z, &on_yesno_response, pending);
                dialog.setButtons(translations._("Yes"), translations._("No"));

                self.mountQuestionDialog(dialog.as(gtk.Widget));
                gtk.Widget.setVisible(dialog.as(gtk.Widget), 1);
                gtk.Widget.setHalign(p.question_layer.as(gtk.Widget), .center);
                gtk.Widget.setValign(p.question_layer.as(gtk.Widget), .center);
                dialog.focusConfirm();
                log.debug("dialog widget: {*}, visible={}", .{ dialog, gtk.Widget.getVisible(dialog.as(gtk.Widget)) });
            },
            .select_many => |q| {
                pending.on_dismiss = &dismiss_question;
                pending.dismiss_ctx = self;

                const dialog = MultiSelectDialog.new(
                    pending.arena.allocator(),
                    q.prompt,
                    translations._("Skip"),
                    q.options,
                    &on_multiselect_response,
                    pending,
                );

                self.mountQuestionDialog(dialog.as(gtk.Widget));
                dialog.focusInitial();
            },
            .select_one => |q| {
                log.debug("select_one: {s}", .{q.prompt});
                pending.on_dismiss = &dismiss_question;
                pending.dismiss_ctx = self;

                const a = pending.arena.allocator();
                const provider_title = if (q.prompt.len == 0)
                    "Select Provider"
                else
                    std.fmt.allocPrint(a, "Select a provider for {s}", .{q.prompt}) catch "Select Provider";

                const dialog = ProviderDialog.new(
                    a,
                    provider_title,
                    q.options,
                    &on_single_select_response,
                    pending,
                );

                self.mountQuestionDialog(dialog.as(gtk.Widget));
                dialog.focusInitial();
            },
            .pkgbuild => |q| {
                var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
                defer arena.deinit();
                const a = arena.allocator();

                const name = a.dupeSentinel(u8, q.package_name, 0) catch return;

                const lines = a.alloc([:0]const u8, q.diff_lines.len) catch return;
                for (q.diff_lines, 0..) |line, i| {
                    lines[i] = a.dupeSentinel(u8, line, 0) catch return;
                }

                const warns = a.alloc(PkgbuildReviewDialog.Warning, q.warnings.len) catch return;
                for (q.warnings, 0..) |w, i| {
                    warns[i] = .{
                        .tool = a.dupeSentinel(u8, w.Tool, 0) catch return,
                        .hook = a.dupeSentinel(u8, w.Hook, 0) catch return,
                        .severity = a.dupeSentinel(u8, w.Severity, 0) catch return,
                        .message = a.dupeSentinel(u8, w.Message, 0) catch return,
                        .matched_line = a.dupeSentinel(u8, w.MatchedLine, 0) catch return,
                    };
                }

                pending.on_dismiss = &dismiss_question;
                pending.dismiss_ctx = self;

                const sources = a.alloc(
                    PkgbuildReviewDialog.SourceFile,
                    q.source_files.len,
                ) catch return;

                for (q.source_files, sources) |source, *target| {
                    target.* = .{
                        .name = a.dupeSentinel(u8, source.name, 0) catch return,
                        .content = a.dupeSentinel(u8, source.content, 0) catch return,
                    };
                }

                const dialog = PkgbuildReviewDialog.new(
                    name,
                    lines,
                    warns,
                    sources,
                    &on_pkgbuild_response,
                    pending,
                );
                if (support.getWindow(ShellyWindow, self)) |win| {
                    gtk.Window.setTransientFor(dialog.as(gtk.Window), win.as(gtk.Window));
                }
                dialog.present();
            },
            .transaction => |q| {
                pending.on_dismiss = &dismiss_question;
                pending.dismiss_ctx = self;
                p.overall.seed_total = if (q.total_download_size) |size| @intCast(size) else 0;
                const dialog = PlanDialog.new(q, &on_plan_response, pending);
                self.mountQuestionDialog(dialog.as(gtk.Widget));
                dialog.focusConfirm();
            },
        }
    }

    fn on_plan_response(ctx: ?*anyopaque, confirmed: bool) void {
        const pending: *PendingQuestion = @ptrCast(@alignCast(ctx.?));
        respondToTransaction(pending, confirmed);
    }

    fn respondToTransaction(pending: *PendingQuestion, accepted: bool) void {
        if (pending.completed) return;
        pending.completed = true;
        pending.operation.answerTransaction(pending.questionId(), accepted) catch {
            pending.operation.cancel();
        };
        if (pending.on_dismiss) |cb| {
            if (pending.dismiss_ctx) |ctx| cb(ctx);
        }
        pending.destroy();
    }

    fn on_multiselect_response(ctx: ?*anyopaque, confirmed: bool, selected: []const usize) void {
        const pending: *PendingQuestion = @ptrCast(@alignCast(ctx.?));
        if (pending.completed) return;
        pending.completed = true;

        if (confirmed) {
            pending.operation.answerOptDeps(pending.questionId(), selected) catch {
                pending.operation.cancel();
            };
        } else {
            pending.operation.answerOptDeps(pending.questionId(), &.{}) catch {
                pending.operation.cancel();
            };
        }

        if (pending.on_dismiss) |cb| {
            if (pending.dismiss_ctx) |c| cb(c);
        }
        pending.destroy();
    }

    fn on_single_select_response(ctx: ?*anyopaque, confirmed: bool, selected: usize) void {
        const pending: *PendingQuestion = @ptrCast(@alignCast(ctx.?));
        if (pending.completed) return;
        pending.completed = true;

        if (confirmed) {
            pending.operation.answerProvider(pending.questionId(), selected) catch {
                pending.operation.cancel();
            };
        } else {
            pending.operation.answerProvider(pending.questionId(), 0) catch {
                pending.operation.cancel();
            };
        }

        if (pending.on_dismiss) |cb| {
            if (pending.dismiss_ctx) |c| cb(c);
        }
        pending.destroy();
    }

    fn on_pkgbuild_response(ctx: ?*anyopaque, confirmed: bool) void {
        const pending: *PendingQuestion = @ptrCast(@alignCast(ctx.?));
        if (pending.completed) return;
        pending.completed = true;

        if (confirmed) {
            pending.operation.answerPkgbuildDiff(
                pending.questionId(),
                true,
            ) catch {
                pending.operation.cancel();
            };
        } else {
            pending.operation.answerPkgbuildDiff(pending.questionId(), false) catch {
                pending.operation.cancel();
            };
        }

        if (pending.on_dismiss) |cb| {
            if (pending.dismiss_ctx) |c| cb(c);
        }
        pending.destroy();
    }

    /// Makes the transaction page's question overlay modal: the content behind it
    /// is disabled and dimmed so focus stays in the dialog, mirroring the window
    /// lockout. The caller moves focus into `dialog` after mounting it.
    fn mountQuestionDialog(self: *Self, dialog: *gtk.Widget) void {
        const p = self.priv();
        gtk.Box.append(p.question_layer, dialog);
        gtk.Widget.setSensitive(p.content_body.as(gtk.Widget), 0);
        gtk.Widget.setVisible(p.question_scrim.as(gtk.Widget), 1);
        gtk.Widget.setVisible(p.question_layer.as(gtk.Widget), 1);
    }

    fn dismiss_question(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        const p = self.priv();

        while (gtk.Widget.getFirstChild(p.question_layer.as(gtk.Widget))) |c| {
            gtk.Box.remove(p.question_layer, c);
        }
        gtk.Widget.setVisible(p.question_layer.as(gtk.Widget), 0);
        gtk.Widget.setVisible(p.question_scrim.as(gtk.Widget), 0);
        // Restore sensitivity before moving focus: an insensitive widget rejects it.
        gtk.Widget.setSensitive(p.content_body.as(gtk.Widget), 1);
        // Focus was on a control that just left the tree; without a move the
        // keyboard has nowhere to land.
        _ = a11y.focusFirst(self.as(gtk.Widget));
    }

    fn on_yesno_response(ctx: ?*anyopaque, confirmed: bool) void {
        const pending: *PendingQuestion = @ptrCast(@alignCast(ctx.?));
        if (pending.completed) return;
        pending.completed = true;

        pending.operation.answerYesNo(pending.questionId(), confirmed) catch {
            pending.operation.cancel();
        };

        if (pending.on_dismiss) |cb| {
            if (pending.dismiss_ctx) |c| cb(c);
        }

        pending.destroy();
    }
    const template_children = .{
        .{ "status_icon", @offsetOf(Private, "status_icon") },
        .{ "title_label", @offsetOf(Private, "title_label") },
        .{ "terminal_toggle", @offsetOf(Private, "terminal_toggle") },
        .{ "paned", @offsetOf(Private, "paned") },
        .{ "rows_box", @offsetOf(Private, "rows_box") },
        .{ "terminal_scroll", @offsetOf(Private, "terminal_scroll") },
        .{ "terminal_view", @offsetOf(Private, "terminal_view") },
        .{ "close_button", @offsetOf(Private, "close_button") },
        .{ "content_body", @offsetOf(Private, "content_body") },
        .{ "question_layer", @offsetOf(Private, "question_layer") },
        .{ "question_scrim", @offsetOf(Private, "question_scrim") },
        .{ "status_label", @offsetOf(Private, "status_label") },
        .{ "overall_card", @offsetOf(Private, "overall_card") },
        .{ "overall_title", @offsetOf(Private, "overall_title") },
        .{ "overall_pct", @offsetOf(Private, "overall_pct") },
        .{ "overall_bar", @offsetOf(Private, "overall_bar") },
        .{ "overall_meta", @offsetOf(Private, "overall_meta") },
        .{ "phase_download", @offsetOf(Private, "phase_download") },
        .{ "phase_install", @offsetOf(Private, "phase_install") },
    };

    pub const Class = extern struct {
        parent_class: Parent.Class,
        var parent: *Parent.Class = undefined;
        pub const Instance = Self;

        fn init(class: *Class) callconv(.c) void {
            const wc = gobject.ext.as(gtk.Widget.Class, class);
            gtk.Widget.Class.setTemplateFromResource(wc, resource_path);
            inline for (template_children) |c| {
                support.bindChild(class, Private.offset, c[0], c[1]);
            }
            gtk.Widget.Class.bindTemplateCallbackFull(wc, "on_terminal_toggle", @ptrCast(&on_terminal_toggle));
            gtk.Widget.Class.bindTemplateCallbackFull(wc, "on_close", @ptrCast(&on_close));
            gtk.Widget.Class.bindTemplateCallbackFull(wc, "on_key_pressed", @ptrCast(&on_key_pressed));
            gobject.Object.virtual_methods.dispose.implement(class, &dispose);
            gobject.Object.virtual_methods.finalize.implement(class, &finalize);
        }
    };

    fn dispose(self: *Self) callconv(.c) void {
        theme.removeChangeHook(&onThemeChanged, self);
        const parent_class: *gobject.Object.Class = @ptrCast(Class.parent);
        gobject.Object.virtual_methods.dispose.call(parent_class, self.as(gobject.Object));
    }

    fn finalize(self: *Self) callconv(.c) void {
        const p = self.priv();
        stopOverallPulse(self);
        // Template children are already disposed at this point: detach the
        // row timers without the widget sync stopRowPulse would do.
        var rows = p.rows.valueIterator();
        while (rows.next()) |row| {
            if (row.*.pulse_source != 0) {
                _ = glib.Source.remove(row.*.pulse_source);
                row.*.pulse_source = 0;
            }
        }
        if (p.operation) |op| {
            op.cancel();
            if (op.reader) |t| t.join();
            op.threaded.deinit();
            std.heap.c_allocator.destroy(op);
            p.operation = null;
        }
        if (p.arena) |a| {
            a.deinit();
            std.heap.c_allocator.destroy(a);
            p.arena = null;
        }
        var tag_keys = p.ansi_tags.keyIterator();
        while (tag_keys.next()) |key| {
            const z: [*:0]const u8 = @ptrCast(key.ptr);
            std.heap.c_allocator.free(@constCast(std.mem.span(z)));
        }
        p.ansi_tags.deinit(std.heap.c_allocator);

        const parent_class: *gobject.Object.Class = @ptrCast(Class.parent);
        gobject.Object.virtual_methods.finalize.call(parent_class, self.as(gobject.Object));
    }
};

fn pumpGtkEvents() void {
    for (0..20) |_| {
        _ = glib.MainContext.default().iteration(0);
        glib.usleep(1_000);
    }
}

test "transaction question overlay is modal and restores the page" {
    try @import("../helpers/gtk_test.zig").requireDisplay();

    const window = gtk.Window.new();
    const page = TransactionPage.new();
    gtk.Window.setChild(window, page.as(gtk.Widget));
    gtk.Window.setDefaultSize(window, 640, 480);
    gtk.Window.present(window);
    defer gtk.Window.destroy(window);
    pumpGtkEvents();

    var pending = PendingQuestion{
        .arena = std.heap.ArenaAllocator.init(std.heap.c_allocator),
        .operation = undefined,
        .request = .{ .transaction = .{
            .question_id = "1",
            .question_text = "Proceed with package installation?",
            .action = "install",
            .packages = &.{},
            .total_download_size = 0,
            .total_installed_size = 0,
            .net_installed_size = 0,
        } },
    };
    defer pending.arena.deinit();

    const p = page.priv();
    _ = a11y.focusFirst(page.as(gtk.Widget));
    page.handle_question(&pending);
    pumpGtkEvents();

    try std.testing.expectEqual(@as(c_int, 1), gtk.Widget.getVisible(p.question_scrim.as(gtk.Widget)));
    try std.testing.expectEqual(@as(c_int, 1), gtk.Widget.getVisible(p.question_layer.as(gtk.Widget)));
    try std.testing.expectEqual(@as(c_int, 0), gtk.Widget.getSensitive(p.content_body.as(gtk.Widget)));

    const initial = gtk.Window.getFocus(window) orelse return error.TestUnexpectedResult;
    try std.testing.expect(gobject.ext.cast(gtk.Button, initial) != null);
    try std.testing.expect(gtk.Widget.isAncestor(initial, p.question_layer.as(gtk.Widget)) != 0);

    for (0..6) |_| {
        _ = gtk.Widget.childFocus(window.as(gtk.Widget), .tab_forward);
        const focus = gtk.Window.getFocus(window) orelse return error.TestUnexpectedResult;
        try std.testing.expect(gtk.Widget.isAncestor(focus, p.question_layer.as(gtk.Widget)) != 0);
    }
    for (0..4) |_| {
        _ = gtk.Widget.childFocus(window.as(gtk.Widget), .tab_backward);
        const focus = gtk.Window.getFocus(window) orelse return error.TestUnexpectedResult;
        try std.testing.expect(gtk.Widget.isAncestor(focus, p.question_layer.as(gtk.Widget)) != 0);
    }

    pending.on_dismiss.?(pending.dismiss_ctx.?);
    pumpGtkEvents();

    try std.testing.expectEqual(@as(c_int, 0), gtk.Widget.getVisible(p.question_scrim.as(gtk.Widget)));
    try std.testing.expectEqual(@as(c_int, 0), gtk.Widget.getVisible(p.question_layer.as(gtk.Widget)));
    try std.testing.expectEqual(@as(c_int, 1), gtk.Widget.getSensitive(p.content_body.as(gtk.Widget)));
    try std.testing.expectEqual(@as(?*gtk.Widget, p.terminal_toggle.as(gtk.Widget)), gtk.Window.getFocus(window));
}

test "transaction failure preserves successful packages and identifies unfinished rows" {
    const upgraded = PackageResult.fromEvent("PackageUpgraded").?;
    const installed = PackageResult.fromEvent("PackageInstalled").?;
    const results = [_]PackageResult{ upgraded, installed, .done, .failed, .pending, .running };
    const expected = [_]PackageResult{ .upgraded, .installed, .done, .failed, .not_processed, .interrupted };
    for (results, expected) |result, want| {
        try std.testing.expectEqual(want, result.finish(.failed));
        try std.testing.expectEqual(want, result.finish(.failed).finish(.failed));
    }
    try std.testing.expectEqualStrings("Upgraded", upgraded.finish(.failed).label());
}

test "transaction cancellation and success preserve confirmed package results" {
    const terminal_results = [_]PackageResult{ .done, .installed, .upgraded, .downgraded, .reinstalled, .removed, .failed };
    for (terminal_results) |result| {
        try std.testing.expectEqual(result, result.finish(.cancelled));
        try std.testing.expectEqual(result, result.finish(.success));
    }
    try std.testing.expectEqual(PackageResult.cancelled, PackageResult.pending.finish(.cancelled));
    try std.testing.expectEqual(PackageResult.cancelled, PackageResult.running.finish(.cancelled));
}

test "transaction events keep successful rows when an AUR package fails" {
    try @import("../helpers/gtk_test.zig").requireDisplay();
    const page = TransactionPage.new();
    _ = page.as(gobject.Object).refSink();
    defer page.as(gobject.Object).unref();
    // The window paints the surface; the stock .background class here would
    // cover the themed page with the desktop theme's window color.
    try std.testing.expectEqual(@as(c_int, 0), gtk.Widget.hasCssClass(page.as(gtk.Widget), "background"));
    // it needs its own fill over the translucent lockout scrim.
    try std.testing.expectEqual(@as(c_int, 1), gtk.Widget.hasCssClass(page.as(gtk.Widget), "transaction-page"));
    const arena = try std.heap.c_allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    page.priv().arena = arena;
    // reset owns arena cleanup; this also stops pending pulse timers.
    defer page.reset();
    const repo = TransactionPage.ensure_row_named(page, "repo", "repo").?;
    const aur_ok = TransactionPage.ensure_row_named(page, "aur-ok", "aur-ok").?;
    const aur_bad = TransactionPage.ensure_row_named(page, "aur-bad", "aur-bad").?;
    const pending = TransactionPage.ensure_row_named(page, "pending", "pending").?;
    const download = TransactionPage.ensure_row_named(page, "download", "download").?;
    page.handle_event(.{ .info = .{
        .event_type = "PackageUpgraded",
        .message = "Package operation completed.",
        .package_name = "repo",
        .current = null,
        .total = null,
    } });
    const cases = .{
        .{ "aur-ok", "aur_package_completed", "AddStart" },
        .{ "aur-bad", "aur_package_failed", "MakepkgBuild" },
        .{ "repo", "aur_cleanup_done", "RemoveStart" },
        .{ "download", "download", "PackageDownload" },
    };
    inline for (cases) |case| page.handle_event(.{ .alpm_progress = .{
        .package_name = case[0],
        .stage = case[1],
        .progress_type = case[2],
        .percent = 100,
        .current_download = 100,
        .total_download = 100,
        .message = null,
    } });
    page.handle_event(.{ .info = .{
        .event_type = "TransactionFailed",
        .message = "Update failed.",
        .package_name = null,
        .current = null,
        .total = null,
    } });
    try std.testing.expectEqual(PackageResult.upgraded, repo.result);
    try std.testing.expectEqual(PackageResult.done, aur_ok.result);
    page.handle_done(1);
    try std.testing.expectEqual(PackageResult.upgraded, repo.result);
    try std.testing.expectEqual(PackageResult.done, aur_ok.result);
    try std.testing.expectEqual(PackageResult.failed, aur_bad.result);
    try std.testing.expectEqual(PackageResult.not_processed, pending.result);
    try std.testing.expectEqual(PackageResult.interrupted, download.result);
    try std.testing.expectEqualStrings("Upgraded", std.mem.span(gtk.Label.getLabel(repo.status_label)));
    try std.testing.expectEqualStrings("Failed", std.mem.span(gtk.Label.getLabel(aur_bad.status_label)));
}

test "transaction progress helpers preserve determinate percentages" {
    try std.testing.expectEqual(@as(f64, 0.0), TransactionPage.fractionFromPercent(-1));
    try std.testing.expectEqual(@as(f64, 0.0), TransactionPage.fractionFromPercent(0));
    try std.testing.expectEqual(@as(f64, 0.37), TransactionPage.fractionFromPercent(37));
    try std.testing.expectEqual(@as(f64, 1.0), TransactionPage.fractionFromPercent(100));
    try std.testing.expectEqual(@as(f64, 1.0), TransactionPage.fractionFromPercent(101));

    try std.testing.expectEqual(
        @as(f64, 0.5),
        TransactionPage.progressFraction("PackageDownload", null, 10, 50, 100),
    );
    try std.testing.expectEqual(
        @as(f64, 1.0),
        TransactionPage.progressFraction("DatabaseDownload", null, 10, 150, 100),
    );
    try std.testing.expectEqual(
        @as(f64, 0.0),
        TransactionPage.progressFraction("AurDownload", null, 10, -1, 100),
    );
    try std.testing.expectEqual(
        @as(f64, 0.37),
        TransactionPage.progressFraction("AddStart", null, 37, 0, 0),
    );
    try std.testing.expectEqual(
        @as(f64, 0.0),
        TransactionPage.progressFraction("AurDownload", "aur_download_start", 0, 1, 1),
    );
}

test "database downloads use independent downloading rows" {
    try std.testing.expect(!TransactionPage.is_transaction_phase("DatabaseDownload"));
    try std.testing.expectEqualStrings("Downloading", TransactionPage.phase_label("DatabaseDownload"));
}

test "transaction preparation phases map to descriptive labels" {
    try std.testing.expect(TransactionPage.is_transaction_phase("KeyringStart"));
    try std.testing.expect(TransactionPage.is_transaction_phase("IntegrityStart"));
    try std.testing.expect(TransactionPage.is_transaction_phase("LoadStart"));
    try std.testing.expect(TransactionPage.is_transaction_phase("ConflictsStart"));
    try std.testing.expect(TransactionPage.is_transaction_phase("DiskspaceStart"));

    try std.testing.expectEqualStrings("Checking keyring", TransactionPage.phase_label("KeyringStart"));
    try std.testing.expectEqualStrings("Checking integrity", TransactionPage.phase_label("IntegrityStart"));
    try std.testing.expectEqualStrings("Loading packages", TransactionPage.phase_label("LoadStart"));
    try std.testing.expectEqualStrings("Checking conflicts", TransactionPage.phase_label("ConflictsStart"));
    try std.testing.expectEqualStrings("Checking disk space", TransactionPage.phase_label("DiskspaceStart"));
}

test "transaction rows detect progress stage changes" {
    try std.testing.expect(TransactionPage.stageChanged(null, "download"));
    try std.testing.expect(!TransactionPage.stageChanged("download", "download"));
    try std.testing.expect(TransactionPage.stageChanged("download", "transaction"));
}

test "AUR build lifecycle selects indeterminate and terminal row states" {
    try std.testing.expect(TransactionPage.isAurLifecycleStage("aur_build_start"));
    try std.testing.expect(!TransactionPage.isAurLifecycleStage("makepkg_build"));
    try std.testing.expect(TransactionPage.isAurBuildStart("MakepkgBuild", "aur_build_start"));
    try std.testing.expect(!TransactionPage.isAurBuildStart("MakepkgBuild", "makepkg_build"));
    try std.testing.expect(TransactionPage.isAurPackageFailed("aur_package_failed"));
    try std.testing.expect(TransactionPage.isAurPackageCompleted("aur_package_completed"));
}

test "progress console lines include backend stage and percentage" {
    const database_line = try TransactionPage.formatAlpmProgress(std.testing.allocator, .{
        .progress_type = "DatabaseDownload",
        .package_name = "/var/lib/pacman/sync/extra.db",
        .message = @as(?[]const u8, null),
        .stage = @as(?[]const u8, "download"),
        .percent = 52,
    });
    defer std.testing.allocator.free(database_line);
    try std.testing.expectEqualStrings(
        "[DatabaseDownload] extra.db — download (52%)",
        database_line,
    );

    const install_line = try TransactionPage.formatAlpmProgress(std.testing.allocator, .{
        .progress_type = "AddStart",
        .package_name = "demo",
        .message = @as(?[]const u8, "Installing files"),
        .stage = @as(?[]const u8, "transaction"),
        .percent = 37,
    });
    defer std.testing.allocator.free(install_line);
    try std.testing.expectEqualStrings(
        "[AddStart] demo — Installing files (37%)",
        install_line,
    );

    const simple_line = try TransactionPage.formatSimpleProgress(
        std.testing.allocator,
        "Flatpak",
        "Updating runtime",
        68,
    );
    defer std.testing.allocator.free(simple_line);
    try std.testing.expectEqualStrings("[Flatpak] Updating runtime (68%)", simple_line);

    const fallback_line = try TransactionPage.formatSimpleProgress(
        std.testing.allocator,
        "AppImage",
        null,
        0,
    );
    defer std.testing.allocator.free(fallback_line);
    try std.testing.expectEqualStrings("[AppImage] Working (0%)", fallback_line);
}

test "terminal normalization preserves long and multiline output" {
    var long_text: [2048]u8 = undefined;
    @memset(&long_text, 'x');
    const normalized_long = TransactionPage.normalizeTerminalText(&long_text);
    try std.testing.expectEqual(@as(usize, long_text.len), normalized_long.len);
    try std.testing.expectEqualStrings("first\nsecond", TransactionPage.normalizeTerminalText("first\nsecond\r\n"));
}

test "terminal output suppresses duplicate lines and preserves unique updates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var lines: std.StringHashMapUnmanaged(void) = .empty;

    try std.testing.expect(TransactionPage.rememberTerminalLine(
        arena.allocator(),
        &lines,
        "Downloading firefox (10%)",
    ));
    try std.testing.expect(!TransactionPage.rememberTerminalLine(
        arena.allocator(),
        &lines,
        "Downloading firefox (10%)",
    ));
    try std.testing.expect(TransactionPage.rememberTerminalLine(
        arena.allocator(),
        &lines,
        "Downloading firefox (11%)",
    ));
    try std.testing.expect(TransactionPage.rememberTerminalLine(
        arena.allocator(),
        &lines,
        "Downloading linux (10%)",
    ));
    try std.testing.expect(!TransactionPage.rememberTerminalLine(
        arena.allocator(),
        &lines,
        "Downloading firefox (10%)",
    ));
}

test "terminal output deduplicates styled lines by their visible text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var lines: std.StringHashMapUnmanaged(void) = .empty;

    const styled = try ansi.renderLine(arena.allocator(), "\x1b[33m==> WARNING\x1b[0m \x1b]8;;https://archlinux.org\x07already\x1b]8;;\x07 present");
    try std.testing.expect(TransactionPage.rememberTerminalLine(arena.allocator(), &lines, styled.text));

    // The same text arriving without color codes must still deduplicate.
    const plain = try ansi.renderLine(arena.allocator(), "==> WARNING already present");
    try std.testing.expect(!TransactionPage.rememberTerminalLine(arena.allocator(), &lines, plain.text));
}

test "terminal colors keep raw backgrounds and theme-aware reverse video" {
    var roles: RolePalette = undefined;
    for (&roles, 0..) |*slot, index| slot.* = .{ .r = @intCast(index), .g = 0, .b = 0 };
    const text = roles[@backingInt(theme.Role.text)];
    const surface = roles[@backingInt(theme.Role.surface)];

    // Base foregrounds follow the theme; backgrounds stay raw.
    const red_on_white = resolveAnsiColors(.{ .fg = ansi.palette16[1], .bg = ansi.palette16[7] }, &roles);
    try std.testing.expectEqual(roles[@backingInt(theme.Role.@"error")], red_on_white.fg.?);
    try std.testing.expectEqual(ansi.palette16[7], red_on_white.bg.?);

    // Reverse video without colors uses the theme pair, never a fixed gray.
    const inverse = resolveAnsiColors(.{ .inverse = true }, &roles);
    try std.testing.expectEqual(surface, inverse.fg.?);
    try std.testing.expectEqual(text, inverse.bg.?);

    // Dim blends the themed color toward the surface.
    const dim_red = resolveAnsiColors(.{ .fg = ansi.palette16[1], .dim = true }, &roles);
    try std.testing.expectEqual(mix(roles[@backingInt(theme.Role.@"error")], surface, 0.4), dim_red.fg.?);
}

test "terminal text stays readable on and in raw colors" {
    var roles: RolePalette = undefined;
    for (&roles) |*slot| slot.* = .{ .r = 0xe6, .g = 0xe0, .b = 0xe9 };
    const surface: ansi.Rgb = .{ .r = 0x14, .g = 0x12, .b = 0x18 };
    roles[@backingInt(theme.Role.surface)] = surface;

    const yellow = ansi.palette16[3];
    const on_yellow = resolveAnsiColors(.{ .bg = yellow }, &roles);
    try std.testing.expectEqual(yellow, on_yellow.bg.?);
    try std.testing.expect(contrast(on_yellow.fg.?, yellow) >= desktop_palette.min_contrast);

    const navy = resolveAnsiColors(.{ .fg = ansi.color256(18) }, &roles);
    try std.testing.expect(contrast(navy.fg.?, surface) >= desktop_palette.min_contrast);
    try std.testing.expect(navy.bg == null);

    const orange = ansi.color256(208);
    try std.testing.expectEqual(orange, resolveAnsiColors(.{ .fg = orange }, &roles).fg.?);
}

test "terminal renders styled console output as tagged text without escape bytes" {
    try @import("../helpers/gtk_test.zig").requireDisplay();
    const page = TransactionPage.new();
    _ = page.as(gobject.Object).refSink();
    defer page.as(gobject.Object).unref();
    const arena = try std.heap.c_allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    page.priv().arena = arena;
    defer page.reset();

    page.append_terminal("\x1b[1;31merror\x1b[0m: could not install \x1b[4mpkg\x1b[0m");
    // Duplicate (colorless) must not be appended a second time.
    page.append_terminal("error: could not install pkg");

    const buffer = gtk.TextView.getBuffer(page.priv().terminal_view);
    var start: gtk.TextIter = undefined;
    var end: gtk.TextIter = undefined;
    gtk.TextBuffer.getStartIter(buffer, &start);
    gtk.TextBuffer.getEndIter(buffer, &end);
    const raw = gtk.TextBuffer.getText(buffer, &start, &end, 0);
    defer glib.free(raw);
    try std.testing.expectEqualStrings("error: could not install pkg\n", std.mem.span(raw));

    // Offset 1 lands inside the bold-red run; offset 8 lands after the reset.
    const table = gtk.TextBuffer.getTagTable(buffer);
    const red_tag = gtk.TextTagTable.lookup(table, "ansi-cd0000-1000000-100000").?;
    var colored: gtk.TextIter = undefined;
    gtk.TextBuffer.getIterAtOffset(buffer, &colored, 1);
    try std.testing.expect(gtk.TextIter.hasTag(&colored, red_tag) != 0);
    var plain: gtk.TextIter = undefined;
    gtk.TextBuffer.getIterAtOffset(buffer, &plain, 8);
    try std.testing.expect(gtk.TextIter.hasTag(&plain, red_tag) == 0);
}

test "progress console rewrites colored lines in place" {
    try @import("../helpers/gtk_test.zig").requireDisplay();
    const page = TransactionPage.new();
    _ = page.as(gobject.Object).refSink();
    defer page.as(gobject.Object).unref();
    const arena = try std.heap.c_allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    page.priv().arena = arena;
    defer page.reset();

    page.updateProgressLine("AddStart:demo", "\x1b[32m[AddStart] demo — Installing (10%)\x1b[0m");
    page.updateProgressLine("AddStart:demo", "\x1b[32m[AddStart] demo — Installing (20%)\x1b[0m");

    const buffer = gtk.TextView.getBuffer(page.priv().terminal_view);
    var start: gtk.TextIter = undefined;
    var end: gtk.TextIter = undefined;
    gtk.TextBuffer.getStartIter(buffer, &start);
    gtk.TextBuffer.getEndIter(buffer, &end);
    const raw = gtk.TextBuffer.getText(buffer, &start, &end, 0);
    defer glib.free(raw);
    try std.testing.expectEqualStrings("[AddStart] demo — Installing (20%)\n", std.mem.span(raw));
}

test "overall phase detection maps backend progress types" {
    try std.testing.expectEqual(OverallPhase.prep, TransactionPage.overallPhaseFor("KeyringStart").?);
    try std.testing.expectEqual(OverallPhase.prep, TransactionPage.overallPhaseFor("DiskspaceStart").?);
    try std.testing.expectEqual(OverallPhase.download, TransactionPage.overallPhaseFor("PackageDownload").?);
    try std.testing.expectEqual(OverallPhase.download, TransactionPage.overallPhaseFor("DatabaseDownload").?);
    try std.testing.expectEqual(OverallPhase.download, TransactionPage.overallPhaseFor("AurDownload").?);
    try std.testing.expectEqual(OverallPhase.install, TransactionPage.overallPhaseFor("UpgradeStart").?);
    try std.testing.expectEqual(OverallPhase.install, TransactionPage.overallPhaseFor("MakepkgBuild").?);
    try std.testing.expectEqual(OverallPhase.install, TransactionPage.overallPhaseFor("RemoveStart").?);
    try std.testing.expectEqual(@as(?OverallPhase, null), TransactionPage.overallPhaseFor("SomethingElse"));
}

test "overall download fraction prefers byte totals and falls back to percent mean" {
    try std.testing.expectEqual(@as(f64, 0.5), TransactionPage.downloadFraction(50, 100, 0.1));
    try std.testing.expectEqual(@as(f64, 0.37), TransactionPage.downloadFraction(0, 0, 0.37));
    try std.testing.expectEqual(@as(f64, 1.0), TransactionPage.downloadFraction(150, 100, 0.0));
    try std.testing.expectEqual(@as(f64, 0.0), TransactionPage.downloadFraction(-5, 100, 0.9));
    try std.testing.expectEqual(@as(f64, 0.0), TransactionPage.downloadFraction(0, 0, 0.0));
}

test "overall install fraction counts terminal rows plus active partial credit" {
    try std.testing.expectEqual(@as(f64, 0.5), TransactionPage.installFraction(3, 0.5, 7));
    try std.testing.expectEqual(@as(f64, 0.0), TransactionPage.installFraction(0, 0, 0));
    try std.testing.expectEqual(@as(f64, 1.0), TransactionPage.installFraction(7, 0, 7));
    try std.testing.expectEqual(@as(f64, 1.0), TransactionPage.installFraction(6, 1.5, 7));
}

test "overall fraction never regresses within a phase" {
    try std.testing.expectEqual(@as(f64, 0.6), TransactionPage.monotonicFraction(0.6, 0.4));
    try std.testing.expectEqual(@as(f64, 0.9), TransactionPage.monotonicFraction(0.2, 0.9));
    try std.testing.expectEqual(@as(f64, 1.0), TransactionPage.monotonicFraction(0.2, 1.4));
}

test "overall card aggregates downloads then install and finishes green" {
    try @import("../helpers/gtk_test.zig").requireDisplay();
    const page = TransactionPage.new();
    _ = page.as(gobject.Object).refSink();
    defer page.as(gobject.Object).unref();
    const arena = try std.heap.c_allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    page.priv().arena = arena;
    defer page.reset();

    const p = page.priv();
    _ = TransactionPage.ensure_row_named(page, "linux", "linux").?;
    _ = TransactionPage.ensure_row_named(page, "mesa", "mesa").?;

    // Database sync rows are tracked for bytes but excluded from package counts.
    page.handle_event(.{ .alpm_progress = .{
        .package_name = "core.db",
        .stage = null,
        .progress_type = "DatabaseDownload",
        .percent = 100,
        .current_download = 0,
        .total_download = 0,
        .message = null,
    } });
    try std.testing.expectEqual(OverallPhase.download, p.overall.phase);
    try std.testing.expect(TransactionPage.find_row(page, "core.db").?.is_database);

    page.handle_event(.{ .alpm_progress = .{
        .package_name = "linux",
        .stage = null,
        .progress_type = "PackageDownload",
        .percent = 50,
        .current_download = 50,
        .total_download = 100,
        .message = null,
    } });
    page.handle_event(.{ .alpm_progress = .{
        .package_name = "mesa",
        .stage = null,
        .progress_type = "PackageDownload",
        .percent = 50,
        .current_download = 50,
        .total_download = 100,
        .message = null,
    } });
    try std.testing.expectEqual(@as(f64, 0.5), p.overall.fraction);
    try std.testing.expectEqualStrings("50%", std.mem.span(gtk.Label.getLabel(p.overall_pct)));
    try std.testing.expectEqual(@as(usize, 2), TransactionPage.countPackageRows(page));

    // Out-of-order duplicates must not drag the overall bar backwards.
    page.handle_event(.{ .alpm_progress = .{
        .package_name = "linux",
        .stage = null,
        .progress_type = "PackageDownload",
        .percent = 10,
        .current_download = 10,
        .total_download = 100,
        .message = null,
    } });
    try std.testing.expectEqual(@as(f64, 0.5), p.overall.fraction);

    page.handle_event(.{ .alpm_progress = .{
        .package_name = "linux",
        .stage = null,
        .progress_type = "UpgradeStart",
        .percent = 40,
        .current_download = 0,
        .total_download = 0,
        .message = null,
    } });
    try std.testing.expectEqual(OverallPhase.install, p.overall.phase);
    try std.testing.expectEqual(@as(f64, 0.2), p.overall.fraction);

    page.handle_event(.{ .info = .{
        .event_type = "PackageUpgraded",
        .message = "Package operation completed.",
        .package_name = "linux",
        .current = null,
        .total = null,
    } });
    try std.testing.expectEqual(@as(f64, 0.5), p.overall.fraction);

    page.handle_done(0);
    try std.testing.expect(gtk.Widget.hasCssClass(p.overall_card.as(gtk.Widget), "overall-ok") != 0);
    try std.testing.expectEqual(@as(f64, 1.0), gtk.ProgressBar.getFraction(p.overall_bar));
    try std.testing.expectEqualStrings("100%", std.mem.span(gtk.Label.getLabel(p.overall_pct)));
    try std.testing.expect(gtk.Widget.hasCssClass(p.phase_download.as(gtk.Widget), "done") != 0);
    try std.testing.expect(gtk.Widget.hasCssClass(p.phase_install.as(gtk.Widget), "done") != 0);
}

test "overall card freezes on failure and keeps completed rows" {
    try @import("../helpers/gtk_test.zig").requireDisplay();
    const page = TransactionPage.new();
    _ = page.as(gobject.Object).refSink();
    defer page.as(gobject.Object).unref();
    const arena = try std.heap.c_allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    page.priv().arena = arena;
    defer page.reset();

    const p = page.priv();
    _ = TransactionPage.ensure_row_named(page, "ok", "ok").?;
    _ = TransactionPage.ensure_row_named(page, "bad", "bad").?;
    page.handle_event(.{ .alpm_progress = .{
        .package_name = "ok",
        .stage = null,
        .progress_type = "PackageDownload",
        .percent = 100,
        .current_download = 100,
        .total_download = 100,
        .message = null,
    } });
    page.handle_event(.{ .info = .{
        .event_type = "PackageUpgraded",
        .message = "Package operation completed.",
        .package_name = "ok",
        .current = null,
        .total = null,
    } });
    page.handle_event(.{ .alpm_progress = .{
        .package_name = "bad",
        .stage = "aur_package_failed",
        .progress_type = "MakepkgBuild",
        .percent = 0,
        .current_download = 0,
        .total_download = 0,
        .message = null,
    } });
    const frozen = p.overall.fraction;
    page.handle_done(1);
    try std.testing.expect(gtk.Widget.hasCssClass(p.overall_card.as(gtk.Widget), "overall-err") != 0);
    try std.testing.expectEqual(frozen, gtk.ProgressBar.getFraction(p.overall_bar));
    try std.testing.expect(gtk.Widget.hasCssClass(p.phase_download.as(gtk.Widget), "done") != 0);
    try std.testing.expect(gtk.Widget.hasCssClass(p.phase_install.as(gtk.Widget), "err") != 0);
    try std.testing.expectEqualStrings("Failed", std.mem.span(gtk.Label.getLabel(p.overall_title)));
}
