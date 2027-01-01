const std = @import("std");
const diagnostics = @import("diagnostics");
const PackageManager = @import("PackageManager");
const test_support = @import("test_support.zig");
const config_manager = @import("../config/manager.zig");
const config_model = @import("../config/model.zig");
const fmt = @import("../output/format.zig");
const output = @import("../output/config.zig");
const standard_single_pane = @import("../output/standard_single_pane.zig");
const table = @import("../output/table.zig");
const ui_operation = @import("../output/ui_operation.zig");
const list_updates = @import("list_updates.zig");
const parser = @import("../cli/parser.zig");
const runtime = @import("../runtime/context.zig");
const elevation = @import("../runtime/elevation.zig");
const xdg = @import("../runtime/xdg.zig");
const spec = @import("../cli/spec.zig");
const news = @import("news.zig");
const aur_url = @import("../config/aur_url.zig");

const standard_command_path = "shelly upgrade standard";
const all_command_path = "shelly upgrade all";
const appimage_command_path = "shelly upgrade appimage";
const aur_command_path = "shelly upgrade aur";
const flatpak_command_path = "shelly upgrade flatpak";
const auto_confirm_cache_clean_option = "--auto-confirm-cache-clean";
const disable_cache_clean_option = "--disable-cache-clean";
const disable_appimage_update_check_option = "--disable-appimage-update-check";
const disable_flatpak_update_check_option = "--disable-flatpak-update-check";
const restart_services_option = "--restart-services";
const skip_aur_option = "--skip-aur";

const UpgradeError = error{
    BackendFailed,
    OneOrMoreBackendsFailed,
};

const Backend = enum {
    standard,
    aur,
    flatpak,
    appimage,

    fn operationBackend(self: Backend) PackageManager.OperationBackend {
        return switch (self) {
            .standard => .alpm,
            .aur => .aur,
            .flatpak => .flatpak,
            .appimage => .appimage,
        };
    }

    fn displayName(self: Backend) []const u8 {
        return switch (self) {
            .standard => "Standard",
            .aur => "AUR",
            .flatpak => "Flatpak",
            .appimage => "AppImage",
        };
    }
};

const Real = struct {
    /// When present, `runStandard` stores the post-upgrade restart report here
    /// instead of restarting immediately; `runSelected` applies it after every
    /// selected backend finished, so a bounce of e.g. NetworkManager cannot
    /// interrupt a later network-dependent phase (issue 2298).
    restart_deferral: ?*?PackageManager.Manager.RestartReport = null,

    fn run(
        self: Real,
        context: *runtime.RuntimeContext,
        operation_context: *PackageManager.OperationContext,
        backend: Backend,
        invocation: *const parser.Invocation,
    ) !void {
        return switch (backend) {
            // Only combined upgrades have later phases that could be broken by
            // a mid-run restart; a standalone standard upgrade keeps its
            // original output ordering and restarts immediately.
            .standard => runStandard(
                context,
                operation_context,
                invocation,
                if (upgradesAll(invocation)) self.restart_deferral else null,
            ),
            .aur => runAur(context, operation_context, invocation),
            .flatpak => runFlatpakStep(context, operation_context, invocation),
            .appimage => runAppImage(context, operation_context, invocation),
        };
    }
};

pub fn dispatch(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
) !?u8 {
    if (!isUpgradePath(invocation.command.path)) return null;

    const running_as_root = elevation.isRoot();
    if (shouldPrepareAllPreview(invocation, running_as_root)) {
        const preview = prepareAllUpgradePreview(context, invocation) catch |err| {
            try context.stderr.print("Could not prepare the upgrade plan across the selected package sources. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(err), @errorName(err) });
            return 1;
        };
        if (!preview.proceed or !preview.has_updates) return if (preview.failed) 1 else 0;
    }

    if (!invocation.globals.ui_mode and requiresElevation(invocation)) {
        if (shouldPrepareStandardPreview(invocation, running_as_root)) {
            const preview = prepareStandardUpgradePreview(context, invocation) catch |err| {
                try context.stderr.print("Could not prepare the package upgrade plan. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(err), @errorName(err) });
                return 1;
            };
            if (!preview.proceed or !preview.has_updates) return 0;
        }
        const elevated_arguments = try elevatedUpgradeArguments(context, invocation);
        defer context.allocator.free(elevated_arguments);
        const elevated_exit = elevation.relaunchIfNeeded(context, elevated_arguments) catch |err| {
            try context.stderr.print("Could not obtain administrator privileges for the system upgrade. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(err), @errorName(err) });
            return 1;
        };
        if (elevated_exit) |exit_code| return exit_code;
    }

    var deferred_restarts: ?PackageManager.Manager.RestartReport = null;
    return try executeWithRunner(context, invocation, Real{ .restart_deferral = &deferred_restarts });
}

const PreviewResult = struct {
    has_updates: bool,
    proceed: bool,
    failed: bool = false,
};

const RealPlanCollector = struct {
    fn collect(
        _: RealPlanCollector,
        context: *runtime.RuntimeContext,
        backend: Backend,
        invocation: *const parser.Invocation,
        ignored: []const []const u8,
    ) !list_updates.Result {
        var options = list_updates.checkOptions(invocation);
        options.ignore_packages = ignored;
        return list_updates.collectUpdates(context, listUpdatesBackend(backend), options);
    }
};

/// Reports whether the optional Flatpak backend can run at all. Planning must
/// stay quiet about Flatpak when it is not installed, so availability is
/// checked before the step ever gets announced.
const RealFlatpakProbe = struct {
    fn installed(_: RealFlatpakProbe) bool {
        return PackageManager.flatpak.backendStatus() != .unavailable;
    }
};

/// Probe for callers whose own collector drives the Flatpak step, so the plan
/// loop must not consult the process-wide backend loader.
const InstalledFlatpakProbe = struct {
    fn installed(_: InstalledFlatpakProbe) bool {
        return true;
    }
};

const UpgradePlan = struct {
    results: std.ArrayList(list_updates.Result) = .empty,
    failed: bool = false,

    fn deinit(self: *UpgradePlan, allocator: std.mem.Allocator) void {
        for (self.results.items) |*result| result.deinit(allocator);
        self.results.deinit(allocator);
        self.* = undefined;
    }

    fn isEmpty(self: *const UpgradePlan) bool {
        for (self.results.items) |*result| {
            if (list_updates.resultCount(result) != 0) return false;
        }
        return true;
    }

    fn find(self: *const UpgradePlan, backend: list_updates.Backend) ?*const list_updates.Result {
        for (self.results.items) |*result| {
            if (std.meta.activeTag(result.*) == backend) return result;
        }
        return null;
    }
};

fn prepareAllUpgradePreview(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
) !PreviewResult {
    return prepareAllUpgradePlanWith(context, invocation, RealPlanCollector{}, RealFlatpakProbe{});
}

fn prepareAllUpgradePreviewWithCollector(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
    collector: anytype,
) anyerror!PreviewResult {
    return prepareAllUpgradePlanWith(context, invocation, collector, InstalledFlatpakProbe{});
}

fn prepareAllUpgradePlanWith(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
    collector: anytype,
    probe: anytype,
) anyerror!PreviewResult {
    var plan = try buildAllUpgradePlan(context, invocation, collector, probe);
    defer plan.deinit(context.allocator);

    if (plan.isEmpty()) {
        if (plan.failed) return .{ .has_updates = false, .proceed = false, .failed = true };
        try context.stdout.writeAll("Everything is up to date.\n");
        try context.stdout.flush();
        return .{ .has_updates = false, .proceed = false };
    }

    try renderAllUpgradePlan(context, &plan);
    if (invocation.globals.no_confirm)
        return .{ .has_updates = true, .proceed = true };

    const proceed = try confirmPreparedUpgrade(context, "Proceed with all upgrades?");
    if (!proceed) {
        try context.stdout.writeAll("Operation cancelled.\n");
        try context.stdout.flush();
    }
    return .{ .has_updates = true, .proceed = proceed };
}

fn extractIgnoredPackages(
    allocator: std.mem.Allocator,
    invocation: *const parser.Invocation,
) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(allocator);

    for (invocation.options) |option| {
        if (!std.mem.eql(u8, option.name, "--ignore")) continue;
        const value = option.value orelse continue;
        var names = std.mem.tokenizeScalar(u8, value, ',');
        while (names.next()) |name| {
            const trimmed = std.mem.trim(u8, name, " \t\r\n");
            if (trimmed.len == 0) continue;
            if (!isPackageIgnored(trimmed, list.items)) try list.append(allocator, trimmed);
        }
    }
    return list.toOwnedSlice(allocator);
}

fn isPackageIgnored(package_name: []const u8, ignored_list: []const []const u8) bool {
    for (ignored_list) |ignored| {
        if (std.mem.eql(u8, package_name, ignored)) return true;
    }
    return false;
}

fn buildAllUpgradePlan(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
    collector: anytype,
    probe: anytype,
) anyerror!UpgradePlan {
    var plan: UpgradePlan = .{};
    errdefer plan.deinit(context.allocator);

    const ignored = try extractIgnoredPackages(context.allocator, invocation);
    defer context.allocator.free(ignored);

    try context.stdout.writeAll("Building upgrade plan...\n");
    try context.stdout.flush();
    const skip_appimage = disableAppImageUpdateCheck(context, invocation);
    const skip_flatpak = disableFlatpakUpdateCheck(context, invocation);
    for (all_backends) |backend| {
        if (!backendEnabled(invocation, backend)) continue;
        if (backend == .appimage and skip_appimage) continue;
        if (backend == .flatpak and skip_flatpak) continue;
        // Flatpak is optional. When the backend is not installed there is
        // nothing to plan, so the step stays unmentioned instead of printing
        // a collecting line that can never produce a result.
        if (backend == .flatpak and !probe.installed()) continue;
        try context.stdout.print("{s}\n", .{collectingMessage(backend)});
        try context.stdout.flush();

        var result = collector.collect(context, backend, invocation, ignored) catch |err| {
            if (isUnavailableFlatpak(backend, err)) continue;
            if (backend == .flatpak) {
                if (PackageManager.flatpak.errors.unavailableMessage(err)) |message| {
                    try output.writeWarning(context, message);
                    continue;
                }
            }
            plan.failed = true;
            try context.stdout.print("Could not check for {0f} upgrades. {1s}\n\nTechnical details: {2s}\n", .{ diagnostics.safe(backend.displayName()), diagnostics.cause(err), @errorName(err) });
            try context.stdout.flush();
            continue;
        };
        errdefer result.deinit(context.allocator);
        try filterPlannedUpdates(context.allocator, invocation, &result, ignored);
        const count = list_updates.resultCount(&result);
        if (count == 0) {
            try context.stdout.print("{s}\n", .{noUpdatesMessage(backend)});
            try context.stdout.flush();
        }
        try plan.results.append(context.allocator, result);
    }
    return plan;
}

fn renderAllUpgradePlan(context: *runtime.RuntimeContext, plan: *const UpgradePlan) !void {
    try context.stdout.writeAll("The following upgrades are planned:\n\n");
    const size_display = try loadSizeDisplay(context);

    if (plan.find(.standard)) |result| {
        const updates = result.standard.items;
        if (updates.len != 0) try renderPlannedStandardUpdates(context, size_display, updates);
    }
    if (plan.find(.aur)) |result| {
        const updates = result.aur.items;
        if (updates.len != 0) {
            try context.stdout.print("AUR ({d}):\n", .{updates.len});
            for (updates) |update|
                try context.stdout.print("  {s}: {s} -> {s}\n", .{
                    update.name,
                    update.version,
                    update.new_version,
                });
            try context.stdout.writeByte('\n');
        }
    }
    if (plan.find(.flatpak)) |result| {
        const updates = result.flatpak.items;
        if (updates.len != 0) {
            const sorted = try context.allocator.dupe(list_updates.FlatpakUpdate, updates);
            defer context.allocator.free(sorted);
            std.mem.sort(list_updates.FlatpakUpdate, sorted, {}, struct {
                fn lessThan(_: void, lhs: list_updates.FlatpakUpdate, rhs: list_updates.FlatpakUpdate) bool {
                    return std.mem.lessThan(u8, lhs.id, rhs.id);
                }
            }.lessThan);
            try context.stdout.print("Flatpak ({d}):\n", .{sorted.len});
            for (sorted) |update|
                try context.stdout.print("  {s} ({s})\n", .{ update.name, update.id });
            try context.stdout.writeByte('\n');
        }
    }
    if (plan.find(.appimage)) |result| {
        const updates = result.appimage.items;
        if (updates.len != 0) {
            try context.stdout.print("AppImage ({d}):\n", .{updates.len});
            for (updates) |update|
                try context.stdout.print("  {s} -> {s}\n", .{ update.name, update.version });
            try context.stdout.writeByte('\n');
        }
    }
    try context.stdout.flush();
}

fn renderPlannedStandardUpdates(
    context: *runtime.RuntimeContext,
    size_display: SizeDisplay,
    updates: []const list_updates.StandardUpdate,
) !void {
    var storage = std.heap.ArenaAllocator.init(context.allocator);
    defer storage.deinit();
    const allocator = storage.allocator();
    const rows = try allocator.alloc([]const []const u8, updates.len);
    var total_download: i128 = 0;
    var net_change: i128 = 0;
    for (updates, rows) |update, *row| {
        total_download += update.download_size;
        net_change += update.size_difference;
        const cells = try allocator.alloc([]const u8, 6);
        cells[0] = update.repository;
        cells[1] = try list_updates.standardPackageLabel(allocator, update.old_name, update.name);
        cells[2] = update.current_version;
        cells[3] = update.new_version;
        cells[4] = try fmt.formatSignedSize(allocator, size_display, update.size_difference);
        cells[5] = try fmt.formatSignedSize(allocator, size_display, update.download_size);
        row.* = cells;
    }

    try context.stdout.print("Repository ({d}):\n", .{updates.len});
    try table.write(
        context,
        &.{ "Repository", "Package", "Old Version", "New Version", "Net Change", "Download Size" },
        rows,
    );
    const formatted_download = try fmt.formatSignedSize(allocator, size_display, total_download);
    const formatted_change = try fmt.formatSignedSize(allocator, size_display, net_change);
    try context.stdout.print(
        "\nTotal Download Size: {s}\nNet Upgrade Size: {s}\n\n",
        .{ formatted_download, formatted_change },
    );
}

fn listUpdatesBackend(backend: Backend) list_updates.Backend {
    return switch (backend) {
        .standard => .standard,
        .aur => .aur,
        .flatpak => .flatpak,
        .appimage => .appimage,
    };
}

fn collectingMessage(backend: Backend) []const u8 {
    return switch (backend) {
        .standard => "Collecting Standard Packages for upgrade.",
        .aur => "Collecting AUR Packages",
        .flatpak => "Collecting Flatpak Apps",
        .appimage => "Collecting AppImages",
    };
}

fn noUpdatesMessage(backend: Backend) []const u8 {
    return switch (backend) {
        .standard => "No standard packages to upgrade.",
        .aur => "No AUR packages to upgrade.",
        .flatpak => "No Flatpak apps to upgrade.",
        .appimage => "No AppImages to upgrade.",
    };
}

const SizeDisplay = fmt.SizeDisplay;
const loadSizeDisplay = fmt.loadSizeDisplay;

fn prepareStandardUpgradePreview(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
) !PreviewResult {
    try context.stdout.writeAll("Preparing standard upgrade plan...\n");
    try context.stdout.flush();

    const ignored = try extractIgnoredPackages(context.allocator, invocation);
    defer context.allocator.free(ignored);

    const database_path = try xdg.previewDatabase(context);
    defer context.allocator.free(database_path);
    try std.Io.Dir.cwd().createDirPath(context.io, database_path);

    const manager = try PackageManager.Manager.init(
        context.allocator,
        context.environ,
        .{
            .config_path = context.config_path,
            .use_root = false,
            .temp_root_path = database_path,
            .ignore_packages = ignored,
        },
    );
    defer manager.deinit();
    try manager.sync_for_update_check(false);

    const updates = try manager.get_updates_available();
    defer PackageManager.Manager.OwnedPackageWithUpdate.deinitSlice(context.allocator, updates);
    if (updates.len == 0) {
        try context.stdout.writeAll("Standard Packages are up to date!\n");
        try context.stdout.flush();
        return .{ .has_updates = false, .proceed = false };
    }

    try renderStandardUpgradePreview(context, updates);
    if (invocation.globals.no_confirm) return .{ .has_updates = true, .proceed = true };

    const proceed = try confirmPreparedUpgrade(context, "Proceed with upgrade?");
    if (!proceed) {
        try context.stdout.writeAll("Operation cancelled.\n");
        try context.stdout.flush();
    }
    return .{ .has_updates = true, .proceed = proceed };
}

fn renderStandardUpgradePreview(
    context: *runtime.RuntimeContext,
    updates: []const PackageManager.Manager.OwnedPackageWithUpdate,
) !void {
    var storage = std.heap.ArenaAllocator.init(context.allocator);
    defer storage.deinit();
    const allocator = storage.allocator();
    const size_display = try loadSizeDisplay(context);
    const rows = try allocator.alloc([]const []const u8, updates.len);
    var total_download: i128 = 0;
    var net_change: i128 = 0;

    for (updates, rows, 0..) |update, *row, index| {
        const download_size: i128 = @max(0, @as(i128, PackageManager.Manager.OwnedPackageWithUpdate.downloadSize(updates, index)));
        const size_change: i128 = PackageManager.Manager.OwnedPackageWithUpdate.sizeDifference(updates, index);
        total_download += download_size;
        net_change += size_change;

        const cells = try allocator.alloc([]const u8, 6);
        cells[0] = update.new_package.repository() orelse "unknown";
        cells[1] = try list_updates.standardPackageLabel(allocator, update.old_package.name_value, update.new_package.name_value);
        cells[2] = update.old_package.version() orelse "unknown";
        cells[3] = update.new_package.version() orelse "unknown";
        cells[4] = try fmt.formatSignedSize(allocator, size_display, size_change);
        cells[5] = try fmt.formatSignedSize(allocator, size_display, download_size);
        row.* = cells;
    }

    try context.stdout.writeAll("The following upgrades are planned:\n\n");
    try table.write(
        context,
        &.{ "Repository", "Package", "Old Version", "New Version", "Net Change", "Download Size" },
        rows,
    );
    const formatted_download = try fmt.formatSignedSize(allocator, size_display, total_download);
    const formatted_change = try fmt.formatSignedSize(allocator, size_display, net_change);
    try context.stdout.print(
        "\nTotal Download Size: {s}\nNet Upgrade Size: {s}\n\n",
        .{ formatted_download, formatted_change },
    );
    try context.stdout.flush();
}

fn confirmPreparedUpgrade(context: *runtime.RuntimeContext, prompt: []const u8) !bool {
    const reader = context.stdin orelse return false;
    while (true) {
        try context.stdout.print("{s} (Y/n) ", .{prompt});
        try context.stdout.flush();
        const input = (try reader.takeDelimiter('\n')) orelse return false;
        const answer = std.mem.trim(u8, input, " \t\r\n");
        if (answer.len == 0 or std.ascii.eqlIgnoreCase(answer, "y") or
            std.ascii.eqlIgnoreCase(answer, "yes")) return true;
        if (std.ascii.eqlIgnoreCase(answer, "n") or
            std.ascii.eqlIgnoreCase(answer, "no")) return false;
        try context.stdout.writeAll("Please answer 'y' or 'n'.\n");
    }
}

fn executeWithRunner(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
    runner: anytype,
) anyerror!u8 {
    // Defer the tray check until all selected backends have released their locks.
    // Some backends may have succeeded even when the combined upgrade fails.
    defer if (!invocation.globals.ui_mode) {
        context.tray_refresh_requested = true;
    };
    const Selected = struct {
        inner: @TypeOf(runner),

        pub fn run(
            self: @This(),
            run_context: *runtime.RuntimeContext,
            operation_context: *PackageManager.OperationContext,
            run_invocation: *const parser.Invocation,
        ) anyerror!void {
            try runSelected(self.inner, run_context, operation_context, run_invocation);
        }
    };
    const selected = Selected{ .inner = runner };
    return if (invocation.globals.ui_mode)
        executeUi(context, invocation, selected)
    else
        executeStandard(context, invocation, selected);
}

fn executeStandard(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
    runner: anytype,
) anyerror!u8 {
    const succeeded = try standard_single_pane.output(
        context,
        openingMessage(invocation),
        invocation.globals.no_confirm,
        runner,
        invocation,
        successMessage(invocation),
        failureMessage(invocation),
    );
    return if (succeeded) 0 else 1;
}

fn executeUi(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
    runner: anytype,
) anyerror!u8 {
    return ui_operation.runTransaction(context, invocation, .{
        .opening = openingMessage(invocation),
        .success_message = successMessage(invocation),
        .failure_message = failureMessage(invocation),
        .failure_label = "The upgrade did not complete successfully. Failed steps: see the individual operation results.",
        .report_flatpak_unavailable = true,
    }, runner);
}

fn runSelected(
    runner: anytype,
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    invocation: *const parser.Invocation,
) anyerror!void {
    if (!upgradesAll(invocation)) {
        var applied = false;
        errdefer if (!applied) applyDeferredRestarts(runner, context, operation_context) catch {};
        try runner.run(
            context,
            operation_context,
            backendForPath(invocation.command.path) orelse unreachable,
            invocation,
        );
        try applyDeferredRestarts(runner, context, operation_context);
        applied = true;
        return;
    }

    var failed = false;
    var applied = false;
    errdefer if (!applied) applyDeferredRestarts(runner, context, operation_context) catch {};
    const skip_appimage = disableAppImageUpdateCheck(context, invocation);
    const skip_flatpak = disableFlatpakUpdateCheck(context, invocation);
    for (all_backends) |backend| {
        if (!backendEnabled(invocation, backend)) continue;
        if (backend == .appimage and skip_appimage) continue;
        if (backend == .flatpak and skip_flatpak) continue;
        runner.run(context, operation_context, backend, invocation) catch |err| {
            if (isUnavailableFlatpak(backend, err)) continue;
            if (backend == .flatpak) {
                if (PackageManager.flatpak.errors.unavailableMessage(err)) |message| {
                    reportBackendSkipped(operation_context, message);
                    continue;
                }
            }
            failed = true;
            try reportBackendFailure(context, operation_context, backend, err);
        };
    }
    // Apply restarts after every backend finished, including when one failed:
    // the files were already replaced, so stale services must still refresh.
    try applyDeferredRestarts(runner, context, operation_context);
    applied = true;
    if (failed) return UpgradeError.OneOrMoreBackendsFailed;
}

/// Applies the restart report deferred by `runStandard`, if the runner carries
/// a deferral slot and the standard backend filled it. Reporting happens here
/// so `[RESTARTED]` and `[RESTART_REQUIRED]` reflect the final outcome.
fn applyDeferredRestarts(
    runner: anytype,
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
) !void {
    if (!@hasField(switch (@typeInfo(@TypeOf(runner))) {
        .pointer => |info| info.child,
        else => @TypeOf(runner),
    }, "restart_deferral")) return;
    const slot = @field(runner, "restart_deferral") orelse return;
    var report = slot.* orelse return;
    slot.* = null;
    defer report.deinit();
    try PackageManager.Manager.applyAutomaticRestarts(&report, context.allocator, context.io, .{});
    try reportRestartOutcome(context, operation_context, &report);
}

const all_backends = [_]Backend{ .standard, .aur, .flatpak, .appimage };

fn isUnavailableFlatpak(backend: Backend, err: anyerror) bool {
    return backend == .flatpak and
        err == PackageManager.flatpak.errors.Error.FlatpakBackendUnavailable;
}

fn runStandard(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    invocation: *const parser.Invocation,
    deferral: ?*?PackageManager.Manager.RestartReport,
) !void {
    news.showBeforeUpgrade(context, invocation.globals.ui_mode);
    const ignored = try extractIgnoredPackages(context.allocator, invocation);
    defer context.allocator.free(ignored);

    const manager = try PackageManager.Manager.init(context.allocator, context.environ, .{
        .config_path = context.config_path,
        .use_root = true,
        .operation_context = operation_context,
        .ignore_packages = ignored,
    });
    defer manager.deinit();
    manager.setOperationContext(operation_context);
    defer manager.setOperationContext(null);
    if (restartPolicyOverride(invocation)) |policy| manager.config.restart_policy = policy;
    // Hold restarts until every selected backend finished. Restarting a unit
    // like NetworkManager right after the ALPM commit would drop connectivity
    // while the AUR, Flatpak or AppImage phase still needs it (issue 2298).
    if (deferral != null) manager.defer_restarts = true;

    try manager.sync(true);
    const updates = try manager.get_updates_available();
    defer PackageManager.Manager.OwnedPackageWithUpdate.deinitSlice(context.allocator, updates);
    if (updates.len == 0) {
        emitStatus(operation_context, .standard, .success, "Standard Packages are up to date!");
        return;
    }

    try emitFormattedStatus(
        context,
        operation_context,
        .standard,
        .information,
        "{d} standard packages need updates:",
        .{updates.len},
    );
    var preview_storage = std.heap.ArenaAllocator.init(context.allocator);
    defer preview_storage.deinit();
    for (updates) |update| {
        try emitFormattedStatus(
            context,
            operation_context,
            .standard,
            .information,
            "  {s}/{s}: {s} -> {s}",
            .{
                update.new_package.repository() orelse "unknown",
                try list_updates.standardPackageLabel(preview_storage.allocator(), update.old_package.name_value, update.new_package.name_value),
                update.old_package.version() orelse "unknown",
                update.new_package.version() orelse "unknown",
            },
        );
    }

    var restart_report = try manager.sync_system_update(.{});
    if (deferral) |slot| {
        slot.* = restart_report;
    } else {
        defer restart_report.deinit();
        try reportRestartOutcome(context, operation_context, &restart_report);
    }
    var cleaner = PackageManager.CacheManager.init(context.allocator, context.io, .{ .cache_directory = manager.config.cache_directory, .manager = manager });
    try runCacheClean(context, operation_context, invocation, &cleaner);
}

fn runCacheClean(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    invocation: *const parser.Invocation,
    cleaner: *PackageManager.CacheManager,
) !void {
    if (disableCacheClean(context, invocation)) return;

    var cache_operation = operation_context.begin(.{ .backend = .alpm, .kind = .cleanup });
    var cache_completion: PackageManager.OperationCompletionStatus = .failed;
    defer cache_operation.finish(cache_completion);
    const clean_up = try confirmCacheClean(
        context.allocator,
        &cache_operation,
        autoConfirmCacheClean(context, invocation),
    );
    if (clean_up) {
        cleaner.setOperationContext(operation_context);
        var plan = try cleaner.plan_cache_cleanup(.{ .keep = 3, .dry_run = false });
        defer plan.deinit(context.allocator);
        _ = try cleaner.execute_cache_removal_plan(&plan);
    }
    cache_completion = .success;
}

fn runAur(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    invocation: *const parser.Invocation,
) !void {
    // The Zig CLI always renders non-UI operations through the shared single
    // pane. Accepting --singlepane therefore preserves the C# modifier while
    // selecting the same native output path as the default.
    _ = optionEnabled(invocation, "--singlepane");

    const ignored = try extractIgnoredPackages(context.allocator, invocation);
    defer context.allocator.free(ignored);

    const executable = try std.process.executablePathAlloc(context.io, context.allocator);
    defer context.allocator.free(executable);
    const build_command = std.mem.trimEnd(u8, executable, " (deleted)");
    const aur_base = try aur_url.resolveFor(context, invocation);
    const manager = try PackageManager.AurManager.init(context.allocator, context.environ, .{
        .config_path = context.config_path,
        .aur_git_base_url = aur_base,
        .root = true,
        .check = checkOverride(invocation),
        .sign = signOverride(invocation),
        .build_command = build_command,
        .ignore_packages = ignored,
    });
    defer manager.deinit();
    manager.setOperationContext(operation_context);
    defer manager.setOperationContext(null);

    const updates = try manager.getPackagesNeedingUpdate(!optionEnabled(invocation, "--no-devel"));
    defer PackageManager.aur.models.Update.deinitSlice(context.allocator, updates);

    if (updates.len == 0) {
        emitStatus(operation_context, .aur, .success, "All AUR packages are up to date.");
        return;
    }
    const package_names = try selectedAurNames(context.allocator, invocation, updates);
    defer context.allocator.free(package_names);
    if (package_names.len == 0) {
        emitStatus(operation_context, .aur, .success, "Every AUR upgrade was skipped.");
        return;
    }

    try emitFormattedStatus(
        context,
        operation_context,
        .aur,
        .information,
        "{d} AUR packages need updates:",
        .{package_names.len},
    );
    for (updates) |update| {
        if (skipsAurPackage(invocation, update.name)) continue;
        try emitFormattedStatus(
            context,
            operation_context,
            .aur,
            .information,
            "  {s}: {s} -> {s}",
            .{ update.name, update.version, update.new_version },
        );
    }
    try manager.updatePackages(package_names);
}

fn checkOverride(invocation: *const parser.Invocation) ?bool {
    if (optionEnabled(invocation, "--no-check")) return false;
    if (optionEnabled(invocation, "--check")) return true;
    return null;
}

fn signOverride(invocation: *const parser.Invocation) ?bool {
    if (optionEnabled(invocation, "--nosign")) return false;
    if (optionEnabled(invocation, "--sign")) return true;
    return null;
}

fn rebaseEolFlatpaks(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    manager: anytype,
) !void {
    const statuses = manager.list_eol_flatpak() catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer PackageManager.flatpak.EolStatus.deinitSlice(context.allocator, statuses);

    for (statuses) |status| {
        const marker = status.eol_rebase orelse {
            if (status.eol) |reason| {
                const warning = try PackageManager.flatpak.eol.eolOnlyWarning(
                    context.allocator,
                    status.id,
                    status.branch,
                    reason,
                );
                defer context.allocator.free(warning);
                PackageManager.flatpak.eol.emitStatus(operation_context, .update, .warning, status.id, warning);
            }
            continue;
        };

        const target = PackageManager.flatpak.eol.parseRebaseTarget(marker, status.branch) orelse {
            const warning = try PackageManager.flatpak.eol.eolOnlyWarning(
                context.allocator,
                status.id,
                status.branch,
                status.eol,
            );
            defer context.allocator.free(warning);
            PackageManager.flatpak.eol.emitStatus(operation_context, .update, .warning, status.id, warning);
            continue;
        };

        const new_ref = if (target.reference) |reference|
            try context.allocator.dupe(u8, reference)
        else
            try PackageManager.flatpak.eol.buildRef(
                context.allocator,
                .app,
                target.id,
                if (PackageManager.flatpak.eol.parseRef(status.reference)) |parsed| parsed.arch else "x86_64",
                target.branch,
            );
        defer context.allocator.free(new_ref);

        const rebase_ok = manager.rebase_flatpak(
            status.reference,
            new_ref,
            status.origin,
            status.scope,
            &.{status.id},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                const warning = try std.fmt.allocPrint(
                    context.allocator,
                    "Could not replace end-of-life Flatpak {0f} with {1f}. {2s} Continuing with the remaining upgrades.\n\nTechnical details: {3s}",
                    .{ diagnostics.safe(status.id), diagnostics.safe(target.id), diagnostics.cause(err), @errorName(err) },
                );
                defer context.allocator.free(warning);
                PackageManager.flatpak.eol.emitStatus(operation_context, .update, .warning, status.id, warning);
                continue;
            },
        };
        if (!rebase_ok) {
            const warning = try std.fmt.allocPrint(
                context.allocator,
                "Could not replace end-of-life Flatpak {0f} with {1f}. Continuing with the remaining upgrades.",
                .{ diagnostics.safe(status.id), diagnostics.safe(target.id) },
            );
            defer context.allocator.free(warning);
            PackageManager.flatpak.eol.emitStatus(operation_context, .update, .warning, status.id, warning);
            continue;
        }

        const message = try PackageManager.flatpak.eol.rebasedMessage(
            context.allocator,
            status.id,
            target.id,
        );
        defer context.allocator.free(message);
        PackageManager.flatpak.eol.emitStatus(operation_context, .update, .success, status.id, message);
    }
}

fn runFlatpak(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
) !void {
    var manager = PackageManager.FlatpakManager{ .allocator = context.allocator, .io = context.io };
    defer manager.deinit();
    try manager.setOperationContext(operation_context);
    defer manager.setOperationContext(null) catch {};
    try rebaseEolFlatpaks(context, operation_context, manager);
    if (!try manager.upgrade_flatpaks()) return UpgradeError.BackendFailed;
}

fn runFlatpakStep(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    invocation: *const parser.Invocation,
) !void {
    // Relaunch the Flatpak step as the invoking (non-root) user in every
    // combined upgrade, including --ui-mode runs elevated through pkexec:
    // only that user's process can see the user-level Flatpak installation.
    if (upgradesAll(invocation)) {
        switch (PackageManager.flatpak.backendStatus()) {
            .available => {},
            .unavailable => return PackageManager.flatpak.errors.Error.FlatpakBackendUnavailable,
            .incompatible => return PackageManager.flatpak.errors.Error.FlatpakBackendIncompatible,
        }

        const arguments = try flatpakRelaunchArguments(context.allocator, invocation.globals);
        defer context.allocator.free(arguments);
        if (try elevation.runAsInvokingUser(context, arguments)) |exit_code| {
            if (exit_code != 0) return UpgradeError.BackendFailed;
            return;
        }
    }
    try runFlatpak(context, operation_context);
}

/// Builds the argument vector for relaunching the Flatpak upgrade step as the
/// invoking user. Output-modifying globals are forwarded so the nested
/// invocation speaks the same protocol, including framed UI events.
fn flatpakRelaunchArguments(
    allocator: std.mem.Allocator,
    globals: parser.GlobalOptions,
) ![]const []const u8 {
    var arguments: std.ArrayList([]const u8) = .empty;
    errdefer arguments.deinit(allocator);
    try arguments.appendSlice(allocator, &.{ "upgrade", "flatpak" });
    if (globals.no_confirm)
        try arguments.append(allocator, "--no-confirm");
    if (globals.json)
        try arguments.append(allocator, "--json");
    if (globals.ui_mode)
        try arguments.append(allocator, "--ui-mode");
    return arguments.toOwnedSlice(allocator);
}

fn runAppImage(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    invocation: *const parser.Invocation,
) !void {
    if (elevation.isRoot()) {
        const args = try appimageUpgradeArgs(context.allocator, invocation.globals);
        defer context.allocator.free(args);
        if (try elevation.runAsInvokingUser(context, args)) |exit_code| {
            if (exit_code != 0) return UpgradeError.BackendFailed;
            return;
        }
        // A direct root invocation has no user to re-launch as. Continue
        // with root's own user-scoped AppImage store in that case.
    }

    const configuration = config_manager.Manager.init(context).read() catch
        try config_model.Config.defaults(context.allocator);
    const install_directory = stringValue(&configuration, "AppImageInstallPath") orelse
        try xdg.binHome(context);
    const local_db_path = try std.fs.path.join(
        context.allocator,
        &.{ try xdg.configHome(context), "shelly", "appimage-metadata-v2.db" },
    );
    var manager = PackageManager.appimage.UpdateManager{
        .allocator = context.allocator,
        .io = context.io,
        .environ = context.environ,
        .install_directory = install_directory,
        .local_db_path = local_db_path,
    };
    defer manager.deinit();
    try manager.setOperationContext(operation_context);
    defer manager.setOperationContext(null) catch {};

    var updates = try manager.get_updates();
    defer updates.deinit();
    if (updates.items.len == 0) {
        emitStatus(operation_context, .appimage, .success, "No updates available for any AppImage.");
        return;
    }

    var failed = false;
    for (updates.items) |*update| {
        try emitFormattedStatus(
            context,
            operation_context,
            .appimage,
            .information,
            "Updating {s} to {s}",
            .{ update.name, update.version },
        );
        if (!try manager.update(update)) failed = true;
    }
    if (failed) return UpgradeError.BackendFailed;
}

fn appimageUpgradeArgs(
    allocator: std.mem.Allocator,
    globals: parser.GlobalOptions,
) ![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    errdefer args.deinit(allocator);
    try args.appendSlice(allocator, &.{ "upgrade", "appimage" });
    if (globals.no_confirm)
        try args.append(allocator, "--no-confirm");
    if (globals.json)
        try args.append(allocator, "--json");
    if (globals.ui_mode)
        try args.append(allocator, "--ui-mode");
    return args.toOwnedSlice(allocator);
}

fn reportBackendFailure(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    backend: Backend,
    err: anyerror,
) !void {
    const action = try std.fmt.allocPrint(context.allocator, "the {s} upgrade", .{backend.displayName()});
    defer context.allocator.free(action);
    const message = try PackageManager.user_errors.format(context.allocator, err, .{ .operation = action });
    defer context.allocator.free(message);
    var operation = operation_context.begin(.{
        .backend = backend.operationBackend(),
        .kind = .update,
        .subject = backend.displayName(),
    });
    operation.reportError(err, message, "upgrade", null, true);
    operation.finish(.failed);
}

fn reportBackendSkipped(
    operation_context: *PackageManager.OperationContext,
    reason: []const u8,
) void {
    var operation = operation_context.begin(.{
        .backend = .flatpak,
        .kind = .update,
        .subject = "Flatpak",
    });
    operation.status(.warning, reason, "flatpak.backend_unavailable", null);
    operation.finish(.success);
}

fn emitStatus(
    operation_context: *PackageManager.OperationContext,
    backend: Backend,
    level: PackageManager.OperationStatusLevel,
    message: []const u8,
) void {
    var operation = operation_context.begin(.{
        .backend = backend.operationBackend(),
        .kind = .update,
        .subject = backend.displayName(),
    });
    operation.status(level, message, "upgrade.status", null);
    operation.finish(.success);
}

fn emitFormattedStatus(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    backend: Backend,
    level: PackageManager.OperationStatusLevel,
    comptime format: []const u8,
    arguments: anytype,
) !void {
    const message = try std.fmt.allocPrint(context.allocator, format, arguments);
    defer context.allocator.free(message);
    emitStatus(operation_context, backend, level, message);
}

fn requiresElevation(invocation: *const parser.Invocation) bool {
    if (std.mem.eql(u8, invocation.command.path, standard_command_path) or
        std.mem.eql(u8, invocation.command.path, aur_command_path)) return true;
    if (!std.mem.eql(u8, invocation.command.path, all_command_path)) return false;
    return backendEnabled(invocation, .standard) or backendEnabled(invocation, .aur);
}

fn shouldPrepareStandardPreview(
    invocation: *const parser.Invocation,
    running_as_root: bool,
) bool {
    return !running_as_root and
        !invocation.globals.ui_mode and
        !upgradesAll(invocation) and
        std.mem.eql(u8, invocation.command.path, standard_command_path);
}

fn shouldPrepareAllPreview(
    invocation: *const parser.Invocation,
    running_as_root: bool,
) bool {
    return !running_as_root and
        !invocation.globals.ui_mode and
        upgradesAll(invocation);
}

fn upgradesAll(invocation: *const parser.Invocation) bool {
    return std.mem.eql(u8, invocation.command.path, all_command_path) or
        optionEnabled(invocation, "--all");
}

fn backendEnabled(invocation: *const parser.Invocation, backend: Backend) bool {
    return switch (backend) {
        .standard => !optionEnabled(invocation, "--no-repo"),
        .aur => !optionEnabled(invocation, "--no-aur"),
        .flatpak => !optionEnabled(invocation, "--no-flatpak"),
        .appimage => !optionEnabled(invocation, "--no-appimage"),
    };
}

fn backendForPath(path: []const u8) ?Backend {
    if (std.mem.eql(u8, path, standard_command_path)) return .standard;
    if (std.mem.eql(u8, path, aur_command_path)) return .aur;
    if (std.mem.eql(u8, path, flatpak_command_path)) return .flatpak;
    if (std.mem.eql(u8, path, appimage_command_path)) return .appimage;
    return null;
}

fn openingMessage(invocation: *const parser.Invocation) []const u8 {
    if (upgradesAll(invocation))
        return "Upgrading all selected package backends...";
    return switch (backendForPath(invocation.command.path) orelse unreachable) {
        .standard => "Performing full system upgrade...",
        .aur => "Upgrading out-of-date AUR packages...",
        .flatpak => "Updating all Flatpak apps and runtimes...",
        .appimage => "Checking for AppImage upgrades...",
    };
}

fn successMessage(invocation: *const parser.Invocation) []const u8 {
    if (upgradesAll(invocation)) return "All upgrades complete.";
    return switch (backendForPath(invocation.command.path) orelse unreachable) {
        .standard => "System upgraded successfully!",
        .aur => "AUR upgrade complete.",
        .flatpak => "Flatpak upgrade complete.",
        .appimage => "AppImage upgrades complete.",
    };
}

fn failureMessage(invocation: *const parser.Invocation) []const u8 {
    if (upgradesAll(invocation))
        return "The upgrade did not complete successfully. Failed steps: see the individual operation results.";
    return switch (backendForPath(invocation.command.path) orelse unreachable) {
        .standard => "Could not complete the standard-package upgrade.",
        .aur => "Could not complete the AUR upgrade.",
        .flatpak => "Could not complete the Flatpak upgrade.",
        .appimage => "Could not complete the AppImage upgrade.",
    };
}

fn skipsAurPackage(invocation: *const parser.Invocation, name: []const u8) bool {
    for (invocation.options) |option| {
        if (!std.mem.eql(u8, option.name, skip_aur_option)) continue;
        if (std.mem.eql(u8, option.value orelse continue, name)) return true;
    }
    return false;
}

fn selectedAurNames(
    allocator: std.mem.Allocator,
    invocation: *const parser.Invocation,
    updates: anytype,
) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    errdefer names.deinit(allocator);
    for (updates) |update| {
        if (!skipsAurPackage(invocation, update.name)) try names.append(allocator, update.name);
    }
    return names.toOwnedSlice(allocator);
}

fn filterPlannedUpdates(
    allocator: std.mem.Allocator,
    invocation: *const parser.Invocation,
    result: *list_updates.Result,
    ignored: []const []const u8,
) !void {
    switch (result.*) {
        inline .standard, .aur => |*set, backend| {
            if (backend == .standard and ignored.len == 0) return;

            var kept: usize = 0;
            for (set.items) |update| {
                if (!omitsPlannedUpdate(backend, invocation, ignored, update)) kept += 1;
            }
            if (kept == set.items.len) return;

            if (set.arena == null) {
                const arena = try allocator.create(std.heap.ArenaAllocator);
                arena.* = .init(allocator);
                set.arena = arena;
            }
            const Update = @TypeOf(set.items[0]);
            const filtered = try set.arena.?.allocator().alloc(Update, kept);
            var index: usize = 0;
            for (set.items) |update| {
                if (omitsPlannedUpdate(backend, invocation, ignored, update)) continue;
                filtered[index] = update;
                index += 1;
            }
            std.debug.assert(index == kept);
            set.items = filtered;
        },
        else => {},
    }
}

fn omitsPlannedUpdate(
    comptime backend: list_updates.Backend,
    invocation: *const parser.Invocation,
    ignored: []const []const u8,
    update: anytype,
) bool {
    if (isPackageIgnored(update.name, ignored)) return true;
    return switch (backend) {
        .standard => isPackageIgnored(update.old_name, ignored),
        .aur => skipsAurPackage(invocation, update.name),
        else => unreachable,
    };
}

fn optionEnabled(invocation: *const parser.Invocation, name: []const u8) bool {
    for (invocation.options) |option| {
        if (!std.mem.eql(u8, option.name, name)) continue;
        const value = option.value orelse return true;
        return !std.ascii.eqlIgnoreCase(value, "false");
    }
    return false;
}

fn restartPolicyOverride(invocation: *const parser.Invocation) ?PackageManager.Manager.RestartPolicy {
    for (invocation.options) |option| {
        if (!std.mem.eql(u8, option.name, restart_services_option)) continue;
        const enabled = option.value == null or !std.ascii.eqlIgnoreCase(option.value.?, "false");
        return if (enabled) .automatic else .report;
    }
    return null;
}

fn reportRestartOutcome(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    report: *const PackageManager.Manager.RestartReport,
) !void {
    if (report.needs_reboot) {
        emitStatus(operation_context, .standard, .warning, "[RESTART_REQUIRED]reboot");
        return;
    }
    if (report.needs_session_restart)
        emitStatus(operation_context, .standard, .warning, "[RESTART_REQUIRED]session");

    if (report.policy == .report) {
        for (report.affected_services) |service| {
            try emitFormattedStatus(
                context,
                operation_context,
                .standard,
                .warning,
                "[RESTART_REQUIRED]service:{s}",
                .{service},
            );
        }
    } else {
        for (report.skipped_services) |skipped| {
            try emitFormattedStatus(
                context,
                operation_context,
                .standard,
                .warning,
                "[RESTART_REQUIRED]service:{s}|{s}",
                .{ skipped.service, skipped.reason.label() },
            );
        }
        for (report.restarted_services) |service| {
            try emitFormattedStatus(
                context,
                operation_context,
                .standard,
                .information,
                "[RESTARTED]service:{s}",
                .{service},
            );
        }
    }

    for (report.failures) |failure| {
        try emitFormattedStatus(
            context,
            operation_context,
            .standard,
            .warning,
            "[RESTART_FAILED]service:{s}|{s}",
            .{ failure.service, failure.message },
        );
    }
}

fn stringValue(configuration: *const config_model.Config, key: []const u8) ?[]const u8 {
    const value = configuration.values.get(key) orelse return null;
    if (value != .string or value.string.len == 0) return null;
    return value.string;
}

fn boolValue(configuration: *const config_model.Config, key: []const u8) ?bool {
    const value = configuration.values.get(key) orelse return null;
    if (value != .bool) return null;
    return value.bool;
}

fn autoConfirmCacheClean(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
) bool {
    if (!upgradesAll(invocation)) return false;
    if (optionEnabled(invocation, auto_confirm_cache_clean_option)) return true;
    const configuration = config_manager.Manager.init(context).read() catch return false;
    return configuredAutoConfirmCacheClean(&configuration, invocation);
}

fn disableCacheClean(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
) bool {
    if (!upgradesAll(invocation)) return false;
    if (optionEnabled(invocation, disable_cache_clean_option)) return true;
    const configuration = config_manager.Manager.init(context).read() catch return false;
    return boolValue(&configuration, "DisableCacheClean") orelse false;
}

fn disableAppImageUpdateCheck(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
) bool {
    if (!upgradesAll(invocation)) return false;
    if (optionEnabled(invocation, disable_appimage_update_check_option)) return true;
    const configuration = config_manager.Manager.init(context).read() catch return false;
    return boolValue(&configuration, "DisableAppImageUpdateCheck") orelse false;
}

fn disableFlatpakUpdateCheck(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
) bool {
    if (!upgradesAll(invocation)) return false;
    if (optionEnabled(invocation, disable_flatpak_update_check_option)) return true;
    const configuration = config_manager.Manager.init(context).read() catch return false;
    return boolValue(&configuration, "DisableFlatpakUpdateCheck") orelse false;
}

fn elevatedUpgradeArguments(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
) ![]const []const u8 {
    const carries_aur = std.mem.eql(u8, invocation.command.path, aur_command_path) or
        std.mem.eql(u8, invocation.command.path, all_command_path);
    const aur_arguments = if (carries_aur)
        try aur_url.argumentsWithEffectiveBase(context, invocation)
    else
        invocation.arguments;
    defer if (carries_aur) context.allocator.free(aur_arguments);
    const arguments = try upgradeArgumentsWithCacheCleanPolicy(
        context.allocator,
        aur_arguments,
        autoConfirmCacheClean(context, invocation),
        disableCacheClean(context, invocation),
    );
    // Carry the user's preferences even if elevation resolves a different config.
    const carry_appimage = disableAppImageUpdateCheck(context, invocation) and
        !optionEnabled(invocation, disable_appimage_update_check_option) and
        !optionEnabled(invocation, "--no-appimage");
    const carry_flatpak = disableFlatpakUpdateCheck(context, invocation) and
        !optionEnabled(invocation, disable_flatpak_update_check_option) and
        !optionEnabled(invocation, "--no-flatpak");
    const extra_count = @as(usize, @intFromBool(carry_appimage)) + @as(usize, @intFromBool(carry_flatpak));
    if (extra_count > 0) {
        defer context.allocator.free(arguments);
        const result = try context.allocator.alloc([]const u8, arguments.len + extra_count);
        @memcpy(result[0..arguments.len], arguments);
        if (carry_appimage) result[arguments.len] = disable_appimage_update_check_option;
        if (carry_flatpak) result[result.len - 1] = disable_flatpak_update_check_option;
        return result;
    }
    return arguments;
}

fn upgradeArgumentsWithCacheCleanPolicy(
    allocator: std.mem.Allocator,
    arguments: []const []const u8,
    auto_confirm: bool,
    disabled: bool,
) ![]const []const u8 {
    const policy_option = if (disabled) disable_cache_clean_option else auto_confirm_cache_clean_option;
    const already_present = for (arguments) |argument| {
        if (std.mem.eql(u8, argument, policy_option)) break true;
    } else false;
    const extra_count: usize = if ((disabled or auto_confirm) and !already_present) 1 else 0;
    const result = try allocator.alloc([]const u8, arguments.len + extra_count);
    @memcpy(result[0..arguments.len], arguments);
    if (extra_count == 1) result[arguments.len] = policy_option;
    return result;
}

fn configuredAutoConfirmCacheClean(
    configuration: *const config_model.Config,
    invocation: *const parser.Invocation,
) bool {
    return upgradesAll(invocation) and
        (boolValue(configuration, "AutoConfirmCacheClean") orelse false);
}

fn confirmCacheClean(
    allocator: std.mem.Allocator,
    cache_operation: *const PackageManager.Operation,
    auto_confirm: bool,
) !bool {
    if (auto_confirm) return true;
    var answer = try cache_operation.ask(.{
        .kind = .confirmation,
        .purpose = .cache_clean_extra_entries,
        .prompt = "Would you like to remove extra cache entries?",
        .default_response = .accepted,
    });
    defer answer.deinit(allocator);
    return answer.response == .accepted;
}

fn isUpgradePath(path: []const u8) bool {
    return std.mem.eql(u8, path, standard_command_path) or
        std.mem.eql(u8, path, all_command_path) or
        std.mem.eql(u8, path, appimage_command_path) or
        std.mem.eql(u8, path, aur_command_path) or
        std.mem.eql(u8, path, flatpak_command_path);
}

test "cache clean auto-confirm is limited to aggregate upgrades" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const manifest = try spec.Manifest.load(arena.allocator());

    const aggregate = try parser.parse(arena.allocator(), &manifest, &.{ "upgrade", "all" });
    try std.testing.expect(aggregate == .dispatch);
    const aggregate_alias = try parser.parse(
        arena.allocator(),
        &manifest,
        &.{ "upgrade", "standard", "--all" },
    );
    try std.testing.expect(aggregate_alias == .dispatch);
    const standalone = try parser.parse(arena.allocator(), &manifest, &.{ "upgrade", "standard" });
    try std.testing.expect(standalone == .dispatch);

    var configuration = try config_model.Config.defaults(arena.allocator());
    try std.testing.expect(!configuredAutoConfirmCacheClean(&configuration, &aggregate.dispatch));
    try std.testing.expect(try configuration.set(
        arena.allocator(),
        "AutoConfirmCacheClean",
        "true",
    ));
    try std.testing.expect(configuredAutoConfirmCacheClean(&configuration, &aggregate.dispatch));
    try std.testing.expect(configuredAutoConfirmCacheClean(&configuration, &aggregate_alias.dispatch));
    try std.testing.expect(!configuredAutoConfirmCacheClean(&configuration, &standalone.dispatch));

    const missing: config_model.Config = .{ .values = .empty };
    try std.testing.expect(!configuredAutoConfirmCacheClean(&missing, &aggregate.dispatch));
}

test "aggregate upgrade carries cache clean policy across elevation" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var absolute_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const absolute_length = try temporary.dir.realPath(std.testing.io, &absolute_buffer);

    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    var environment = std.process.Environ.Map.init(tc.arena.allocator());
    try environment.put("HOME", "/home/tester");
    try environment.put("XDG_CONFIG_HOME", absolute_buffer[0..absolute_length]);
    tc.context.environment = &environment;
    try std.testing.expect(try config_manager.Manager.init(&tc.context).update(
        "AutoConfirmCacheClean",
        "true",
    ));

    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const original = try parser.parse(tc.arena.allocator(), &manifest, &.{ "upgrade", "all" });
    try std.testing.expect(original == .dispatch);
    const elevated_arguments = try elevatedUpgradeArguments(&tc.context, &original.dispatch);
    defer tc.context.allocator.free(elevated_arguments);
    try std.testing.expectEqual(@as(usize, 5), elevated_arguments.len);
    try std.testing.expectEqualStrings(
        aur_url.option_name,
        elevated_arguments[elevated_arguments.len - 3],
    );
    try std.testing.expectEqualStrings(
        aur_url.default_base,
        elevated_arguments[elevated_arguments.len - 2],
    );
    try std.testing.expectEqualStrings(
        auto_confirm_cache_clean_option,
        elevated_arguments[elevated_arguments.len - 1],
    );

    const elevated = try parser.parse(tc.arena.allocator(), &manifest, elevated_arguments);
    try std.testing.expect(elevated == .dispatch);
    try std.testing.expect(optionEnabled(
        &elevated.dispatch,
        auto_confirm_cache_clean_option,
    ));

    var elevated_tc: test_support.TestContext = .{};
    elevated_tc.init();
    defer elevated_tc.deinit();
    try std.testing.expect(autoConfirmCacheClean(&elevated_tc.context, &elevated.dispatch));
}

test "optional backend update check preferences skip combined planning and execution and survive elevation" {
    const shortcodes = @import("../cli/shortcodes.zig");
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_length = try temporary.dir.realPath(std.testing.io, &path_buffer);
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    var environment = std.process.Environ.Map.init(tc.arena.allocator());
    try environment.put("XDG_CONFIG_HOME", path_buffer[0..path_length]);
    tc.context.environment = &environment;
    const manager = config_manager.Manager.init(&tc.context);
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    var operations = PackageManager.OperationContext.init(tc.arena.allocator(), std.testing.io);
    defer operations.deinit();
    const Capture = struct {
        collected: std.ArrayList(Backend) = .empty,
        ran: std.ArrayList(Backend) = .empty,
        probe_calls: usize = 0,

        fn installed(self: *@This()) bool {
            self.probe_calls += 1;
            return true;
        }

        fn collect(
            self: *@This(),
            context: *runtime.RuntimeContext,
            backend: Backend,
            _: *const parser.Invocation,
            _: []const []const u8,
        ) !list_updates.Result {
            try self.collected.append(context.allocator, backend);
            return switch (backend) {
                .standard => .{ .standard = .{ .items = &.{} } },
                .aur => .{ .aur = .{ .items = &.{} } },
                .flatpak => .{ .flatpak = .{ .items = &.{} } },
                .appimage => .{ .appimage = .{ .items = &.{} } },
            };
        }

        fn run(self: *@This(), context: *runtime.RuntimeContext, _: *PackageManager.OperationContext, backend: Backend, _: *const parser.Invocation) !void {
            try self.ran.append(context.allocator, backend);
        }
    };
    const aliases = [_][]const []const u8{
        &.{},
        &.{ "upgrade", "all" },
        &.{ "upgrade", "standard", "--all" },
        &.{ "upgrade", "standard", "-a" },
        &.{ "upgrade", "all", "--ui-mode" },
        &.{"-U"},
        &.{"-Ux"},
        &.{"-Usa"},
    };
    for (aliases) |arguments| {
        const translated = try shortcodes.translate(tc.arena.allocator(), &manifest, arguments);
        const outcome = try parser.parse(tc.arena.allocator(), &manifest, translated.arguments().?);
        try std.testing.expect(outcome == .dispatch);
        for ([_]struct { appimage: bool, flatpak: bool, expected: []const Backend }{
            .{ .appimage = false, .flatpak = false, .expected = &all_backends },
            .{ .appimage = true, .flatpak = false, .expected = &.{ .standard, .aur, .flatpak } },
            .{ .appimage = false, .flatpak = true, .expected = &.{ .standard, .aur, .appimage } },
            .{ .appimage = true, .flatpak = true, .expected = &.{ .standard, .aur } },
        }) |disabled| {
            try std.testing.expect(try manager.update("DisableAppImageUpdateCheck", if (disabled.appimage) "true" else "false"));
            try std.testing.expect(try manager.update("DisableFlatpakUpdateCheck", if (disabled.flatpak) "true" else "false"));
            var capture: Capture = .{};
            const output_start = tc.stdout.writer.buffered().len;
            var plan = try buildAllUpgradePlan(&tc.context, &outcome.dispatch, &capture, &capture);
            defer plan.deinit(tc.context.allocator);
            try runSelected(&capture, &tc.context, &operations, &outcome.dispatch);
            try std.testing.expectEqualSlices(Backend, disabled.expected, capture.collected.items);
            try std.testing.expectEqualSlices(Backend, disabled.expected, capture.ran.items);
            try std.testing.expectEqual(!disabled.appimage, plan.find(.appimage) != null);
            try std.testing.expectEqual(!disabled.flatpak, plan.find(.flatpak) != null);
            try std.testing.expectEqual(@as(usize, if (disabled.flatpak) 0 else 1), capture.probe_calls);
            if (disabled.appimage) try std.testing.expect(std.mem.indexOf(u8, tc.stdout.writer.buffered()[output_start..], "AppImage") == null);
            if (disabled.flatpak) try std.testing.expect(std.mem.indexOf(u8, tc.stdout.writer.buffered()[output_start..], "Flatpak") == null);

            const elevated_arguments = try elevatedUpgradeArguments(&tc.context, &outcome.dispatch);
            defer tc.context.allocator.free(elevated_arguments);
            const elevated = try parser.parse(tc.arena.allocator(), &manifest, elevated_arguments);
            try std.testing.expect(elevated == .dispatch);
            try std.testing.expectEqual(disabled.appimage, optionEnabled(&elevated.dispatch, disable_appimage_update_check_option));
            try std.testing.expectEqual(disabled.flatpak, optionEnabled(&elevated.dispatch, disable_flatpak_update_check_option));
            try manager.reset();
            capture = .{};
            try runSelected(&capture, &tc.context, &operations, &elevated.dispatch);
            try std.testing.expectEqualSlices(Backend, disabled.expected, capture.ran.items);
            const repeated = try elevatedUpgradeArguments(&tc.context, &elevated.dispatch);
            defer tc.context.allocator.free(repeated);
            try std.testing.expectEqual(elevated_arguments.len, repeated.len);
        }
    }

    try std.testing.expect(try manager.update("DisableAppImageUpdateCheck", "true"));
    try std.testing.expect(try manager.update("DisableFlatpakUpdateCheck", "true"));
    for ([_]Backend{ .appimage, .flatpak }) |backend| {
        const standalone = try parser.parse(tc.arena.allocator(), &manifest, &.{ "upgrade", @tagName(backend) });
        try std.testing.expect(standalone == .dispatch);
        var capture: Capture = .{};
        try runSelected(&capture, &tc.context, &operations, &standalone.dispatch);
        try std.testing.expectEqualSlices(Backend, &.{backend}, capture.ran.items);
    }

    try manager.reset();
    for ([_]struct { flag: []const u8, expected: []const Backend }{
        .{ .flag = "--no-appimage", .expected = &.{ .standard, .aur, .flatpak } },
        .{ .flag = "--no-flatpak", .expected = &.{ .standard, .aur, .appimage } },
    }) |case| {
        const explicit_skip = try parser.parse(tc.arena.allocator(), &manifest, &.{ "upgrade", "all", case.flag });
        try std.testing.expect(explicit_skip == .dispatch);
        var capture: Capture = .{};
        var plan = try buildAllUpgradePlan(&tc.context, &explicit_skip.dispatch, &capture, &capture);
        defer plan.deinit(tc.context.allocator);
        try runSelected(&capture, &tc.context, &operations, &explicit_skip.dispatch);
        try std.testing.expectEqualSlices(Backend, case.expected, capture.collected.items);
        try std.testing.expectEqualSlices(Backend, case.expected, capture.ran.items);
    }
}

test "disabled cache cleaning is limited to aggregate upgrades and survives elevation" {
    const shortcodes = @import("../cli/shortcodes.zig");
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var absolute_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const absolute_length = try temporary.dir.realPath(std.testing.io, &absolute_buffer);
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    var environment = std.process.Environ.Map.init(tc.arena.allocator());
    try environment.put("XDG_CONFIG_HOME", absolute_buffer[0..absolute_length]);
    tc.context.environment = &environment;
    const manager = config_manager.Manager.init(&tc.context);
    const manifest = try spec.Manifest.load(tc.arena.allocator());

    const aliases = [_][]const []const u8{
        &.{},
        &.{ "upgrade", "all" },
        &.{ "upgrade", "standard", "--all" },
        &.{ "upgrade", "standard", "-a" },
        &.{"-U"},
        &.{"-Ux"},
        &.{"-Usa"},
    };
    for (aliases) |arguments| {
        const translated = try shortcodes.translate(tc.arena.allocator(), &manifest, arguments);
        const original = try parser.parse(tc.arena.allocator(), &manifest, translated.arguments().?);
        try std.testing.expect(original == .dispatch);
        try std.testing.expect(try manager.update("DisableCacheClean", "false"));
        try std.testing.expect(!disableCacheClean(&tc.context, &original.dispatch));
        try std.testing.expect(try manager.update("DisableCacheClean", "true"));
        try std.testing.expect(try manager.update("AutoConfirmCacheClean", "true"));
        try std.testing.expect(disableCacheClean(&tc.context, &original.dispatch));
        const elevated_arguments = try elevatedUpgradeArguments(&tc.context, &original.dispatch);
        defer tc.context.allocator.free(elevated_arguments);
        const elevated = try parser.parse(tc.arena.allocator(), &manifest, elevated_arguments);
        try std.testing.expect(elevated == .dispatch);
        try std.testing.expect(optionEnabled(&elevated.dispatch, disable_cache_clean_option));
        try std.testing.expect(!optionEnabled(&elevated.dispatch, auto_confirm_cache_clean_option));

        // The elevated process need not have access to the invoking user's config.
        try manager.reset();
        try std.testing.expect(disableCacheClean(&tc.context, &elevated.dispatch));
        const repeated = try elevatedUpgradeArguments(&tc.context, &elevated.dispatch);
        defer tc.context.allocator.free(repeated);
        try std.testing.expectEqual(elevated_arguments.len, repeated.len);
    }

    try std.testing.expect(try manager.update("DisableCacheClean", "true"));
    const standalone = try parser.parse(tc.arena.allocator(), &manifest, &.{ "upgrade", "standard", disable_cache_clean_option });
    try std.testing.expect(standalone == .dispatch);
    try std.testing.expect(!disableCacheClean(&tc.context, &standalone.dispatch));
    const manual = try parser.parse(tc.arena.allocator(), &manifest, &.{ "purify", "standard", "--cache" });
    try std.testing.expect(manual == .dispatch);
    try std.testing.expect(!disableCacheClean(&tc.context, &manual.dispatch));
}

test "disabled cleanup emits no operations or questions and preserves cached versions" {
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    var absolute_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const absolute_length = try temporary.dir.realPath(std.testing.io, &absolute_buffer);
    const cache_directory = absolute_buffer[0..absolute_length];
    const fixtures = [_][]const u8{
        "example-1.0-1-any.pkg.tar.zst",
        "example-2.0-1-any.pkg.tar.zst",
        "example-3.0-1-any.pkg.tar.zst",
        "example-4.0-1-any.pkg.tar.zst",
    };
    for (fixtures) |name|
        try temporary.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = "cached package" });

    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    var environment = std.process.Environ.Map.init(tc.arena.allocator());
    try environment.put("XDG_CONFIG_HOME", cache_directory);
    tc.context.environment = &environment;
    const manager = config_manager.Manager.init(&tc.context);
    try std.testing.expect(try manager.update("DisableCacheClean", "true"));
    try std.testing.expect(try manager.update("AutoConfirmCacheClean", "true"));
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const invocation = try parser.parse(tc.arena.allocator(), &manifest, &.{ "upgrade", "all", "--no-confirm", auto_confirm_cache_clean_option });
    try std.testing.expect(invocation == .dispatch);
    var operation_context = PackageManager.OperationContext.init(tc.arena.allocator(), std.testing.io);
    defer operation_context.deinit();
    const Capture = struct {
        events: usize = 0,
        questions: usize = 0,

        fn receive(data: ?*anyopaque, _: PackageManager.OperationEvent) void {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            self.events += 1;
        }

        fn answer(data: ?*anyopaque, _: PackageManager.OperationQuestion) PackageManager.OperationQuestionResponse {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            self.questions += 1;
            return .accepted;
        }
    };
    var capture: Capture = .{};
    _ = try operation_context.subscribe(.{ .function = Capture.receive, .data = &capture });
    operation_context.setQuestionHandler(.{ .function = Capture.answer, .data = &capture });
    var cleaner = PackageManager.CacheManager.init(tc.arena.allocator(), std.testing.io, .{ .cache_directory = cache_directory });
    try runCacheClean(&tc.context, &operation_context, &invocation.dispatch, &cleaner);
    try std.testing.expectEqual(@as(usize, 0), capture.events);
    try std.testing.expectEqual(@as(usize, 0), capture.questions);
    for (fixtures) |name| {
        const contents = try temporary.dir.readFileAlloc(std.testing.io, name, tc.arena.allocator(), .limited(1024));
        try std.testing.expectEqualStrings("cached package", contents);
    }

    // Re-enabling cleanup restores the existing three-version retention policy.
    try std.testing.expect(try manager.update("DisableCacheClean", "false"));
    try runCacheClean(&tc.context, &operation_context, &invocation.dispatch, &cleaner);
    try std.testing.expect(capture.events > 0);
    try std.testing.expectError(error.FileNotFound, temporary.dir.readFileAlloc(std.testing.io, fixtures[0], tc.arena.allocator(), .limited(1024)));
}

test "upgrade carries AUR URL override across elevation" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();

    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const original = try parser.parse(tc.arena.allocator(), &manifest, &.{
        "upgrade", "all", "--aur-url", "https://atoll.seafoam-labs.org",
    });
    try std.testing.expect(original == .dispatch);
    const elevated_arguments = try elevatedUpgradeArguments(&tc.context, &original.dispatch);
    defer tc.context.allocator.free(elevated_arguments);

    const elevated = try parser.parse(tc.arena.allocator(), &manifest, elevated_arguments);
    try std.testing.expect(elevated == .dispatch);
    try std.testing.expectEqualStrings(
        "https://atoll.seafoam-labs.org",
        aur_url.overrideValue(&elevated.dispatch).?,
    );
}

test "default cache clean policy does not alter elevated arguments" {
    const original = [_][]const u8{ "upgrade", "all" };
    const elevated = try upgradeArgumentsWithCacheCleanPolicy(
        std.testing.allocator,
        &original,
        false,
        false,
    );
    defer std.testing.allocator.free(elevated);
    try std.testing.expectEqualSlices([]const u8, &original, elevated);
}

test "bare aggregate upgrade carries cache clean policy across elevation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const manifest = try spec.Manifest.load(arena.allocator());

    const original = try parser.parse(arena.allocator(), &manifest, &.{});
    try std.testing.expect(original == .dispatch);
    try std.testing.expect(upgradesAll(&original.dispatch));

    const elevated_arguments = try upgradeArgumentsWithCacheCleanPolicy(
        arena.allocator(),
        original.dispatch.arguments,
        true,
        false,
    );
    const elevated = try parser.parse(arena.allocator(), &manifest, elevated_arguments);
    try std.testing.expect(elevated == .dispatch);
    try std.testing.expect(upgradesAll(&elevated.dispatch));
    try std.testing.expect(optionEnabled(
        &elevated.dispatch,
        auto_confirm_cache_clean_option,
    ));
}

test "cache clean auto-confirm bypasses only the cache question" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var operation_context = PackageManager.OperationContext.init(arena.allocator(), std.testing.io);
    defer operation_context.deinit();

    const Responder = struct {
        calls: usize = 0,
        response: PackageManager.OperationQuestionResponse = .declined,

        fn answer(
            data: ?*anyopaque,
            question: PackageManager.OperationQuestion,
        ) PackageManager.OperationQuestionResponse {
            const self: *@This() = @ptrCast(@alignCast(data.?));
            std.testing.expect(question.kind == .confirmation) catch unreachable;
            std.testing.expect(question.purpose == .cache_clean_extra_entries) catch unreachable;
            std.testing.expectEqualStrings(
                "Would you like to remove extra cache entries?",
                question.prompt,
            ) catch unreachable;
            self.calls += 1;
            return self.response;
        }
    };
    var responder: Responder = .{};
    operation_context.setQuestionHandler(.{ .function = Responder.answer, .data = &responder });
    var cache_operation = operation_context.begin(.{ .backend = .alpm, .kind = .cleanup });
    defer cache_operation.finish(.success);

    try std.testing.expect(try confirmCacheClean(arena.allocator(), &cache_operation, true));
    try std.testing.expectEqual(@as(usize, 0), responder.calls);

    try std.testing.expect(!try confirmCacheClean(arena.allocator(), &cache_operation, false));
    try std.testing.expectEqual(@as(usize, 1), responder.calls);

    responder.response = .accepted;
    try std.testing.expect(try confirmCacheClean(arena.allocator(), &cache_operation, false));
    try std.testing.expectEqual(@as(usize, 2), responder.calls);
}

test "standard upgrade preview runs only before non-root elevation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const manifest = try spec.Manifest.load(arena.allocator());

    const standard = try parser.parse(
        arena.allocator(),
        &manifest,
        &.{ "upgrade", "standard", "--no-confirm" },
    );
    try std.testing.expect(standard == .dispatch);
    try std.testing.expect(shouldPrepareStandardPreview(&standard.dispatch, false));
    try std.testing.expect(!shouldPrepareStandardPreview(&standard.dispatch, true));

    const ui = try parser.parse(
        arena.allocator(),
        &manifest,
        &.{ "upgrade", "standard", "--ui-mode", "--no-confirm" },
    );
    try std.testing.expect(ui == .dispatch);
    try std.testing.expect(!shouldPrepareStandardPreview(&ui.dispatch, false));

    const all = try parser.parse(
        arena.allocator(),
        &manifest,
        &.{ "upgrade", "all", "--no-confirm" },
    );
    try std.testing.expect(all == .dispatch);
    try std.testing.expect(!shouldPrepareStandardPreview(&all.dispatch, false));
    try std.testing.expect(shouldPrepareAllPreview(&all.dispatch, false));
    try std.testing.expect(!shouldPrepareAllPreview(&all.dispatch, true));

    const standard_all = try parser.parse(
        arena.allocator(),
        &manifest,
        &.{ "upgrade", "standard", "--all", "--no-confirm" },
    );
    try std.testing.expect(standard_all == .dispatch);
    try std.testing.expect(upgradesAll(&standard_all.dispatch));
    try std.testing.expect(!shouldPrepareStandardPreview(&standard_all.dispatch, false));
    try std.testing.expect(shouldPrepareAllPreview(&standard_all.dispatch, false));
}

test "combined upgrade plan renders enabled user updates and confirms once" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{
        "upgrade",
        "all",
        "--no-repo",
        "--no-flatpak",
        "--no-appimage",
    });
    try std.testing.expect(outcome == .dispatch);

    var stdin = std.Io.Reader.fixed("maybe\nyes\n");
    tc.context.stdin = &stdin;
    const Capture = struct {
        calls: std.ArrayList(Backend) = .empty,

        fn collect(
            self: *@This(),
            _: *runtime.RuntimeContext,
            backend: Backend,
            _: *const parser.Invocation,
            _: []const []const u8,
        ) !list_updates.Result {
            try self.calls.append(std.testing.allocator, backend);
            try std.testing.expectEqual(Backend.aur, backend);
            return .{ .aur = .{ .items = &.{.{
                .name = "demo-git",
                .version = "1.0",
                .new_version = "1.1",
                .download_size = 42,
                .url = "https://example.invalid/demo-git",
                .package_base = "demo-git",
                .description = "fixture",
            }} } };
        }
    };
    var capture: Capture = .{};
    defer capture.calls.deinit(std.testing.allocator);

    const preview = try prepareAllUpgradePreviewWithCollector(
        &tc.context,
        &outcome.dispatch,
        &capture,
    );
    try std.testing.expect(preview.has_updates);
    try std.testing.expect(preview.proceed);
    try std.testing.expectEqualSlices(Backend, &.{.aur}, capture.calls.items);

    const rendered = tc.stdout.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Building upgrade plan...") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "AUR (1):") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "demo-git: 1.0 -> 1.1") != null);
    try std.testing.expectEqual(
        @as(usize, 2),
        std.mem.count(u8, rendered, "Proceed with all upgrades? (Y/n)"),
    );
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Please answer 'y' or 'n'.") != null);
}

test "combined upgrade plan leaves out skipped AUR packages" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());

    const Fixture = struct {
        fn collect(
            _: *@This(),
            _: *runtime.RuntimeContext,
            _: Backend,
            _: *const parser.Invocation,
            _: []const []const u8,
        ) !list_updates.Result {
            const update: list_updates.AurUpdate = .{
                .name = "",
                .version = "1.0",
                .new_version = "1.1",
                .download_size = 0,
                .url = "",
                .package_base = "",
                .description = "fixture",
            };
            var kept = update;
            kept.name = "kept-pkg";
            var skipped = update;
            skipped.name = "skipped-pkg";
            const items = struct {
                var value: [2]list_updates.AurUpdate = undefined;
            };
            items.value = .{ kept, skipped };
            return .{ .aur = .{ .items = &items.value } };
        }
    };
    var fixture: Fixture = .{};

    const partial = try parser.parse(tc.arena.allocator(), &manifest, &.{
        "upgrade",    "all",         "--no-repo", "--no-flatpak", "--no-appimage", "--no-confirm",
        "--skip-aur", "skipped-pkg",
    });
    try std.testing.expect(partial == .dispatch);
    const preview = try prepareAllUpgradePreviewWithCollector(&tc.context, &partial.dispatch, &fixture);
    try std.testing.expect(preview.has_updates);
    const rendered = tc.stdout.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, rendered, "AUR (1):") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "kept-pkg: 1.0 -> 1.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "skipped-pkg") == null);

    const none = try parser.parse(tc.arena.allocator(), &manifest, &.{
        "upgrade",    "all",      "--no-repo",  "--no-flatpak", "--no-appimage", "--no-confirm",
        "--skip-aur", "kept-pkg", "--skip-aur", "skipped-pkg",
    });
    try std.testing.expect(none == .dispatch);
    const empty = try prepareAllUpgradePreviewWithCollector(&tc.context, &none.dispatch, &fixture);
    try std.testing.expect(!empty.has_updates);
}

test "aur upgrade builds only the packages that are not skipped" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const Update = struct { name: []const u8 };
    const updates = [_]Update{ .{ .name = "a" }, .{ .name = "b" }, .{ .name = "c" } };

    const outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{
        "upgrade", "aur", "--skip-aur", "a", "--skip-aur", "c",
    });
    try std.testing.expect(outcome == .dispatch);
    const names = try selectedAurNames(std.testing.allocator, &outcome.dispatch, &updates);
    defer std.testing.allocator.free(names);
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("b", names[0]);

    const unfiltered = try parser.parse(tc.arena.allocator(), &manifest, &.{ "upgrade", "aur" });
    try std.testing.expect(unfiltered == .dispatch);
    const all_names = try selectedAurNames(std.testing.allocator, &unfiltered.dispatch, &updates);
    defer std.testing.allocator.free(all_names);
    try std.testing.expectEqual(@as(usize, 3), all_names.len);
}

test "combined upgrade plan defaults to approval, supports decline, and no-confirm bypasses the prompt" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());

    const Capture = struct {
        fn collect(
            _: @This(),
            _: *runtime.RuntimeContext,
            backend: Backend,
            _: *const parser.Invocation,
            _: []const []const u8,
        ) !list_updates.Result {
            try std.testing.expectEqual(Backend.appimage, backend);
            return .{ .appimage = .{ .items = &.{.{
                .name = "Demo.AppImage",
                .version = "2.0",
                .download_url = "https://example.invalid/Demo.AppImage",
                .is_update_available = true,
            }} } };
        }
    };
    const collector = Capture{};

    const defaulted = try parser.parse(tc.arena.allocator(), &manifest, &.{
        "upgrade",
        "all",
        "--no-repo",
        "--no-aur",
        "--no-flatpak",
    });
    try std.testing.expect(defaulted == .dispatch);
    try std.testing.expect(!requiresElevation(&defaulted.dispatch));
    try std.testing.expect(shouldPrepareAllPreview(&defaulted.dispatch, false));
    var default_stdin = std.Io.Reader.fixed("\n");
    tc.context.stdin = &default_stdin;
    const defaulted_preview = try prepareAllUpgradePreviewWithCollector(
        &tc.context,
        &defaulted.dispatch,
        collector,
    );
    try std.testing.expect(defaulted_preview.has_updates);
    try std.testing.expect(defaulted_preview.proceed);
    try std.testing.expect(std.mem.indexOf(u8, tc.stdout.writer.buffered(), "Proceed with all upgrades? (Y/n)") != null);
    try std.testing.expect(std.mem.indexOf(u8, tc.stdout.writer.buffered(), "Operation cancelled.") == null);

    tc.stdout.writer.end = 0;
    var decline_stdin = std.Io.Reader.fixed("n\n");
    tc.context.stdin = &decline_stdin;
    const declined_preview = try prepareAllUpgradePreviewWithCollector(
        &tc.context,
        &defaulted.dispatch,
        collector,
    );
    try std.testing.expect(declined_preview.has_updates);
    try std.testing.expect(!declined_preview.proceed);
    try std.testing.expect(std.mem.indexOf(u8, tc.stdout.writer.buffered(), "Operation cancelled.") != null);

    tc.stdout.writer.end = 0;
    tc.context.stdin = null;
    const automatic = try parser.parse(tc.arena.allocator(), &manifest, &.{
        "upgrade",
        "all",
        "--no-repo",
        "--no-aur",
        "--no-flatpak",
        "--no-confirm",
    });
    try std.testing.expect(automatic == .dispatch);
    const automatic_preview = try prepareAllUpgradePreviewWithCollector(
        &tc.context,
        &automatic.dispatch,
        collector,
    );
    try std.testing.expect(automatic_preview.has_updates);
    try std.testing.expect(automatic_preview.proceed);
    try std.testing.expect(std.mem.indexOf(u8, tc.stdout.writer.buffered(), "Proceed with all upgrades?") == null);
}

test "combined upgrade plan silently skips an unavailable Flatpak backend" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{
        "upgrade",
        "all",
        "--no-repo",
        "--no-aur",
        "--no-appimage",
        "--no-confirm",
    });
    try std.testing.expect(outcome == .dispatch);

    const Unavailable = struct {
        fn collect(
            _: @This(),
            _: *runtime.RuntimeContext,
            backend: Backend,
            _: *const parser.Invocation,
            _: []const []const u8,
        ) !list_updates.Result {
            try std.testing.expectEqual(Backend.flatpak, backend);
            return error.FlatpakBackendUnavailable;
        }
    };

    const preview = try prepareAllUpgradePreviewWithCollector(
        &tc.context,
        &outcome.dispatch,
        Unavailable{},
    );
    try std.testing.expect(!preview.has_updates);
    try std.testing.expect(!preview.proceed);
    try std.testing.expect(std.mem.indexOf(
        u8,
        tc.stdout.writer.buffered(),
        "Install shelly-flatpak-backend and Flatpak",
    ) == null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        tc.stdout.writer.buffered(),
        "Everything is up to date.",
    ) != null);
}

test "combined upgrade plan does not report up to date after a failed source check" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{
        "upgrade",
        "all",
        "--no-repo",
        "--no-flatpak",
        "--no-appimage",
        "--no-confirm",
    });
    try std.testing.expect(outcome == .dispatch);

    const Failing = struct {
        fn collect(
            _: @This(),
            _: *runtime.RuntimeContext,
            backend: Backend,
            _: *const parser.Invocation,
        ) !list_updates.Result {
            try std.testing.expectEqual(Backend.aur, backend);
            return error.QueryFailed;
        }
    };

    const preview = try prepareAllUpgradePreviewWithCollector(
        &tc.context,
        &outcome.dispatch,
        Failing{},
    );
    try std.testing.expect(!preview.has_updates);
    try std.testing.expect(!preview.proceed);
    try std.testing.expect(preview.failed);
    try std.testing.expect(std.mem.indexOf(
        u8,
        tc.stdout.writer.buffered(),
        "Could not check for AUR upgrades.",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        tc.stdout.writer.buffered(),
        "Everything is up to date.",
    ) == null);
}

test "combined upgrade plan does not announce Flatpak when the backend is not installed" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{
        "upgrade",
        "all",
        "--no-repo",
        "--no-aur",
        "--no-appimage",
        "--no-confirm",
    });
    try std.testing.expect(outcome == .dispatch);

    const Probe = struct {
        fn installed(_: @This()) bool {
            return false;
        }
    };
    const Calls = struct {
        backends: std.ArrayList(Backend) = .empty,

        fn collect(
            self: *@This(),
            _: *runtime.RuntimeContext,
            backend: Backend,
            _: *const parser.Invocation,
            _: []const []const u8,
        ) !list_updates.Result {
            try self.backends.append(std.testing.allocator, backend);
            return .{ .flatpak = .{ .items = &.{} } };
        }
    };
    var calls: Calls = .{};
    defer calls.backends.deinit(std.testing.allocator);

    const preview = try prepareAllUpgradePlanWith(
        &tc.context,
        &outcome.dispatch,
        &calls,
        Probe{},
    );
    try std.testing.expect(!preview.has_updates);
    try std.testing.expect(!preview.proceed);
    try std.testing.expectEqual(@as(usize, 0), calls.backends.items.len);
    try std.testing.expect(std.mem.indexOf(
        u8,
        tc.stdout.writer.buffered(),
        "Collecting Flatpak Apps",
    ) == null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        tc.stdout.writer.buffered(),
        "No Flatpak apps to upgrade.",
    ) == null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        tc.stdout.writer.buffered(),
        "Everything is up to date.",
    ) != null);
}

test "upgrade preview size formatting preserves negative net changes" {
    const formatted = try fmt.formatSignedSize(std.testing.allocator, .megabytes, -1048576);
    defer std.testing.allocator.free(formatted);
    try std.testing.expectEqualStrings("-1.00 MiB", formatted);
}

test "Auto upgrade preview renders scaled totals and negative net changes" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    var updates = [_]list_updates.StandardUpdate{.{
        .name = "demo",
        .current_version = "1.0",
        .new_version = "1.1",
        .download_size = 192243668,
        .size_difference = -23430335,
        .description = "fixture",
        .url = "https://example.invalid",
        .repository = "extra",
        .installed_size = 0,
        .depends = &.{},
        .optional_depends = &.{},
        .licenses = &.{},
        .provides = &.{},
        .conflicts = &.{},
        .groups = &.{},
    }};
    try renderPlannedStandardUpdates(&tc.context, fmt.parseSizeDisplay("Auto"), &updates);
    const rendered = tc.stdout.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Total Download Size: 183.34 MiB\nNet Upgrade Size: -22.34 MiB") != null);
    updates[0].download_size = 1073741824;
    updates[0].size_difference = -1024;
    try renderPlannedStandardUpdates(&tc.context, fmt.parseSizeDisplay("Auto"), &updates);
    try std.testing.expect(std.mem.indexOf(u8, tc.stdout.writer.buffered(), "Total Download Size: 1.00 GiB\nNet Upgrade Size: -1.00 KiB") != null);
}

test "upgrade preview shows the removed package name for replacements" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const updates = [_]list_updates.StandardUpdate{.{
        .old_name = "old",
        .name = "new",
        .current_version = "1",
        .new_version = "2",
        .download_size = 10,
        .size_difference = -20,
        .description = "",
        .url = "",
        .repository = "test",
        .installed_size = 0,
        .depends = &.{},
        .optional_depends = &.{},
        .licenses = &.{},
        .provides = &.{},
        .conflicts = &.{},
        .groups = &.{},
    }};
    try renderPlannedStandardUpdates(&tc.context, .bytes, &updates);
    try std.testing.expect(std.mem.indexOf(u8, tc.stdout.writer.buffered(), "old -> new") != null);
}

test "upgrade routes every action-first type through the combined handler" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const manifest = try spec.Manifest.load(arena.allocator());

    const paths = [_]struct { arguments: []const []const u8, backend: Backend }{
        .{ .arguments = &.{ "upgrade", "standard", "--no-confirm" }, .backend = .standard },
        .{ .arguments = &.{ "upgrade", "aur", "--check", "--singlepane", "--no-confirm" }, .backend = .aur },
        .{ .arguments = &.{ "upgrade", "flatpak", "--no-confirm" }, .backend = .flatpak },
        .{ .arguments = &.{ "upgrade", "appimage", "--no-confirm" }, .backend = .appimage },
    };
    for (paths) |expected| {
        const outcome = try parser.parse(arena.allocator(), &manifest, expected.arguments);
        try std.testing.expect(outcome == .dispatch);

        var stdout = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer stdout.deinit();
        var stderr = std.Io.Writer.Allocating.init(std.testing.allocator);
        defer stderr.deinit();
        var context: runtime.RuntimeContext = .{
            .allocator = arena.allocator(),
            .io = std.testing.io,
            .stdout = &stdout.writer,
            .stderr = &stderr.writer,
        };
        const Observed = struct {
            backend: ?Backend = null,

            fn run(
                self: *@This(),
                _: *runtime.RuntimeContext,
                operation_context: *PackageManager.OperationContext,
                backend: Backend,
                _: *const parser.Invocation,
            ) !void {
                self.backend = backend;
                var operation = operation_context.begin(.{
                    .backend = backend.operationBackend(),
                    .kind = .update,
                    .subject = backend.displayName(),
                });
                operation.progress(.{ .completed = 1, .total = 1, .percentage = 100 });
                operation.finish(.success);
            }
        };
        var observed: Observed = .{};

        try std.testing.expectEqual(@as(u8, 0), try executeWithRunner(&context, &outcome.dispatch, &observed));
        try std.testing.expect(context.tray_refresh_requested);
        try std.testing.expectEqual(expected.backend, observed.backend.?);
        try std.testing.expect(std.mem.indexOf(
            u8,
            stdout.writer.buffered(),
            successMessage(&outcome.dispatch),
        ) != null);
    }
}

test "standard all modifier routes every backend through the combined coordinator" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const manifest = try spec.Manifest.load(arena.allocator());
    const outcome = try parser.parse(
        arena.allocator(),
        &manifest,
        &.{ "upgrade", "standard", "--all", "--no-confirm" },
    );
    try std.testing.expect(outcome == .dispatch);
    try std.testing.expectEqualStrings("Upgrading all selected package backends...", openingMessage(&outcome.dispatch));

    var stdout = std.Io.Writer.Discarding.init(&.{});
    var stderr = std.Io.Writer.Discarding.init(&.{});
    var context: runtime.RuntimeContext = .{
        .allocator = arena.allocator(),
        .io = std.testing.io,
        .stdout = &stdout.writer,
        .stderr = &stderr.writer,
    };
    var operation_context = PackageManager.OperationContext.init(arena.allocator(), std.testing.io);
    defer operation_context.deinit();
    const Calls = struct {
        backends: std.ArrayList(Backend) = .empty,

        fn run(
            self: *@This(),
            _: *runtime.RuntimeContext,
            _: *PackageManager.OperationContext,
            backend: Backend,
            _: *const parser.Invocation,
        ) !void {
            try self.backends.append(std.testing.allocator, backend);
        }
    };
    var calls: Calls = .{};
    defer calls.backends.deinit(std.testing.allocator);

    try runSelected(&calls, &context, &operation_context, &outcome.dispatch);
    try std.testing.expectEqualSlices(Backend, &all_backends, calls.backends.items);
}

test "upgrade all honors every exclusion" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{
        "upgrade",
        "all",
        "--no-repo",
        "--no-flatpak",
        "--no-appimage",
        "--no-confirm",
    });
    try std.testing.expect(outcome == .dispatch);

    const Calls = struct {
        backends: std.ArrayList(Backend) = .empty,

        fn run(
            self: *@This(),
            _: *runtime.RuntimeContext,
            _: *PackageManager.OperationContext,
            backend: Backend,
            _: *const parser.Invocation,
        ) !void {
            try self.backends.append(std.testing.allocator, backend);
        }
    };
    var calls: Calls = .{};
    defer calls.backends.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u8, 0), try executeWithRunner(&tc.context, &outcome.dispatch, &calls));
    try std.testing.expectEqualSlices(Backend, &.{.aur}, calls.backends.items);
}

test "upgrade all keeps success after an AUR repository miss and preserves installation failures" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const root = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    try temporary.dir.createDirPath(io, "db");
    try temporary.dir.createDirPath(io, "root");
    try temporary.dir.createDirPath(io, "packages");
    const config = try std.fmt.allocPrint(allocator, "[options]\nArchitecture = auto\nSigLevel = Never\nRootDir = {s}/root\nDBPath = {s}/db\nCacheDir = {s}/packages\n", .{ root, root, root });
    defer allocator.free(config);
    try temporary.dir.writeFile(io, .{ .sub_path = "pacman.conf", .data = config });
    const config_path = try std.fs.path.join(allocator, &.{ root, "pacman.conf" });
    defer allocator.free(config_path);
    const manager = try PackageManager.Manager.init(allocator, std.testing.environ, .{ .config_path = config_path });
    defer manager.deinit();

    const Runner = struct {
        manager: *PackageManager.Manager,
        fail_install: bool,
        reached_install: bool = false,

        fn run(
            self: *@This(),
            _: *runtime.RuntimeContext,
            operation_context: *PackageManager.OperationContext,
            backend: Backend,
            _: *const parser.Invocation,
        ) !void {
            if (backend != .aur) return;
            self.manager.setOperationContext(operation_context);
            defer self.manager.setOperationContext(null);
            // Exercise the real ALPM query and the AUR caller's expected fallback.
            const repository_match = self.manager.find_remote_satisfier_for_dependency("shelly-git=3.1.4-1") catch |err| switch (err) {
                error.PkgNotFound => null,
                else => return err,
            };
            try std.testing.expect(repository_match == null);

            // Simulate the later installation outcome without installing packages.
            self.reached_install = true;
            var operation = operation_context.begin(.{ .backend = .aur, .kind = .install, .subject = "shelly-git" });
            if (self.fail_install) {
                operation.reportError(error.SyntheticInstallFailure, "AUR installation failed", "install", null, false);
                operation.finish(.failed);
            } else operation.finish(.success);
        }
    };

    for ([_]bool{ false, true }) |fail_install| {
        var tc: test_support.TestContext = .{};
        tc.init();
        defer tc.deinit();
        const manifest = try spec.Manifest.load(tc.arena.allocator());
        const outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{ "upgrade", "all", "--no-confirm" });
        try std.testing.expect(outcome == .dispatch);
        var runner: Runner = .{ .manager = manager, .fail_install = fail_install };
        try std.testing.expectEqual(@as(u8, if (fail_install) 1 else 0), try executeWithRunner(&tc.context, &outcome.dispatch, &runner));
        try std.testing.expect(runner.reached_install);
        const rendered = tc.stdout.writer.buffered();
        try std.testing.expect(std.mem.indexOf(u8, rendered, "Could not complete the package search") == null);
        try std.testing.expectEqual(!fail_install, std.mem.indexOf(u8, rendered, ":: All upgrades complete.") != null);
        try std.testing.expectEqual(fail_install, std.mem.indexOf(u8, rendered, "The upgrade did not complete successfully") != null);
        try std.testing.expectEqual(fail_install, std.mem.indexOf(u8, rendered, "AUR installation failed") != null);
    }
}

test "upgrade optional AUR HTTP failures warn in UI and terminal without masking required failures" {
    const Case = enum { optional, required_lookup, required_install };
    for ([_]bool{ false, true }) |ui_mode| {
        for ([_]Case{ .optional, .required_lookup, .required_install }) |case| {
            var tc: test_support.TestContext = .{};
            tc.init();
            defer tc.deinit();
            const manifest = try spec.Manifest.load(tc.arena.allocator());
            const arguments: []const []const u8 = if (ui_mode)
                &.{ "upgrade", "all", "--ui-mode", "--no-confirm" }
            else
                &.{ "upgrade", "all", "--no-confirm" };
            const outcome = try parser.parse(tc.arena.allocator(), &manifest, arguments);
            try std.testing.expect(outcome == .dispatch);
            const Runner = struct {
                case: Case,
                later_backends: usize = 0,
                fn run(self: *@This(), context: *runtime.RuntimeContext, operations: *PackageManager.OperationContext, backend: Backend, _: *const parser.Invocation) !void {
                    if (backend == .flatpak or backend == .appimage) self.later_backends += 1;
                    if (backend != .aur) return;
                    var parent = operations.begin(.{ .backend = .aur, .kind = .update, .subject = "editor-bin" });
                    defer parent.finish(.success);
                    {
                        var dependency = parent.child(.{ .backend = .aur, .kind = .install, .subject = "optional-tool" });
                        defer dependency.finish(.failed);
                        var recovery: PackageManager.operation.RecoverableErrors = .{
                            .message = "Could not install optional dependency 'optional-tool' for 'editor-bin'. Retry it separately.",
                        };
                        if (self.case != .required_lookup) dependency.recoverable_errors = &recovery;
                        var client = try PackageManager.aur.rpc.Client.init(context.allocator, context.io, PackageManager.aur.rpc.default_rpc_url);
                        defer client.deinit();
                        client.setParentOperation(&dependency);
                        var service = PackageManager.aur.rpc.TestService{ .failure = error.Timeout };
                        service.install(&client);
                        try std.testing.expectError(error.AurRpcLookupFailed, client.findProviders("optional-tool"));
                        dependency.reportError(error.AurRpcLookupFailed, "Provider lookup failed", "aur", null, false);
                    }
                    if (self.case == .required_install)
                        parent.reportError(error.BuildFailed, "Required package installation failed", "aur", null, false);
                }
            };
            var runner: Runner = .{ .case = case };
            const expected_code: u8 = if (case == .optional) 0 else 1;
            try std.testing.expectEqual(expected_code, try executeWithRunner(&tc.context, &outcome.dispatch, &runner));
            try std.testing.expectEqual(@as(usize, 2), runner.later_backends);
            var decoded: std.Io.Writer.Allocating = .init(tc.arena.allocator());
            defer decoded.deinit();
            if (ui_mode) {
                var lines = std.mem.splitScalar(u8, tc.stdout.writer.buffered(), '\n');
                while (lines.next()) |line| {
                    if (!std.mem.startsWith(u8, line, "[JSON]") or !std.mem.endsWith(u8, line, "[/JSON]")) continue;
                    const encoded = line[6 .. line.len - 7];
                    const buffer = try tc.arena.allocator().alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(encoded));
                    try std.base64.standard.Decoder.decode(buffer, encoded);
                    try decoded.writer.writeAll(buffer);
                }
            } else try decoded.writer.writeAll(tc.stdout.writer.buffered());
            const rendered = decoded.writer.buffered();
            if (case != .required_lookup) {
                try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered, "Could not install optional dependency"));
                try std.testing.expect(std.mem.indexOf(u8, rendered, "optional-tool") != null);
                try std.testing.expect(std.mem.indexOf(u8, rendered, "editor-bin") != null);
            }
            if (ui_mode) {
                try std.testing.expect(std.mem.indexOf(u8, rendered, if (expected_code == 0) "TransactionDone" else "TransactionFailed") != null);
                if (expected_code == 0) try std.testing.expect(std.mem.indexOf(u8, rendered, "TransactionFailed") == null);
            } else {
                try std.testing.expect(std.mem.indexOf(u8, rendered, if (expected_code == 0) "All upgrades complete." else "The upgrade did not complete successfully") != null);
            }
        }
    }
}

test "upgrade all continues after a failed backend and returns failure" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{ "upgrade", "all", "--no-confirm" });
    try std.testing.expect(outcome == .dispatch);

    const Calls = struct {
        backends: std.ArrayList(Backend) = .empty,

        fn run(
            self: *@This(),
            context: *runtime.RuntimeContext,
            _: *PackageManager.OperationContext,
            backend: Backend,
            _: *const parser.Invocation,
        ) !void {
            try std.testing.expect(!context.tray_refresh_requested);
            try self.backends.append(std.testing.allocator, backend);
            if (backend == .aur) return error.SyntheticAurFailure;
        }
    };
    var calls: Calls = .{};
    defer calls.backends.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u8, 1), try executeWithRunner(&tc.context, &outcome.dispatch, &calls));
    try std.testing.expect(tc.context.tray_refresh_requested);
    try std.testing.expectEqualSlices(Backend, &all_backends, calls.backends.items);
    try std.testing.expect(std.mem.indexOf(u8, tc.stdout.writer.buffered(), "Could not complete the AUR upgrade") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        tc.stdout.writer.buffered(),
        ":: The upgrade did not complete successfully.",
    ) != null);
}

test "upgrade all defers service restarts until every backend finished" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{ "upgrade", "all", "--no-confirm" });
    try std.testing.expect(outcome == .dispatch);

    // Ownership moves to the report's deinit in applyDeferredRestarts.
    const allocator = tc.context.allocator;
    var skipped = try allocator.alloc(PackageManager.Manager.SkippedService, 1);
    skipped[0] = .{ .service = try allocator.dupe(u8, "demo.service"), .reason = .session_critical };

    var deferred: ?PackageManager.Manager.RestartReport = null;
    const Calls = struct {
        tc: *test_support.TestContext,
        restart_deferral: ?*?PackageManager.Manager.RestartReport,
        skipped: []PackageManager.Manager.SkippedService,
        backends: std.ArrayList(Backend) = .empty,

        fn run(
            self: *@This(),
            _: *runtime.RuntimeContext,
            _: *PackageManager.OperationContext,
            backend: Backend,
            _: *const parser.Invocation,
        ) !void {
            try self.backends.append(std.testing.allocator, backend);
            if (backend == .standard) {
                // Stand in for runStandard stashing the scan result without
                // touching systemctl. affected_services stays empty so the
                // real apply cannot invoke systemctl during tests.
                var report = PackageManager.Manager.RestartReport.empty(self.tc.context.allocator);
                report.policy = .automatic;
                report.skipped_services = self.skipped;
                self.restart_deferral.?.* = report;
            }
            // No restart marker may surface before runSelected applied them.
            try std.testing.expect(std.mem.indexOf(u8, self.tc.stdout.writer.buffered(), "[RESTART") == null);
        }
    };
    var calls: Calls = .{ .tc = &tc, .restart_deferral = &deferred, .skipped = skipped };
    defer calls.backends.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(u8, 0), try executeWithRunner(&tc.context, &outcome.dispatch, &calls));
    try std.testing.expectEqualSlices(Backend, &all_backends, calls.backends.items);
    // The report was consumed (and freed) by the deferred application.
    try std.testing.expect(deferred == null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        tc.stdout.writer.buffered(),
        "[RESTART_REQUIRED]service:demo.service|session-critical",
    ) != null);
}

test "upgrade all silently skips an unavailable Flatpak backend" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const outcome = try parser.parse(
        tc.arena.allocator(),
        &manifest,
        &.{ "upgrade", "all", "--no-confirm" },
    );
    try std.testing.expect(outcome == .dispatch);

    const Calls = struct {
        backends: std.ArrayList(Backend) = .empty,

        fn run(
            self: *@This(),
            _: *runtime.RuntimeContext,
            _: *PackageManager.OperationContext,
            backend: Backend,
            _: *const parser.Invocation,
        ) !void {
            try self.backends.append(std.testing.allocator, backend);
            if (backend == .flatpak)
                return error.FlatpakBackendUnavailable;
        }
    };
    var calls: Calls = .{};
    defer calls.backends.deinit(std.testing.allocator);

    try std.testing.expectEqual(
        @as(u8, 0),
        try executeWithRunner(&tc.context, &outcome.dispatch, &calls),
    );
    try std.testing.expectEqualSlices(Backend, &all_backends, calls.backends.items);
    try std.testing.expect(std.mem.indexOf(
        u8,
        tc.stdout.writer.buffered(),
        "Install shelly-flatpak-backend and Flatpak",
    ) == null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        tc.stdout.writer.buffered(),
        ":: All upgrades complete.",
    ) != null);
}

test "upgrade all warns for an incompatible Flatpak backend" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const outcome = try parser.parse(
        tc.arena.allocator(),
        &manifest,
        &.{ "upgrade", "all", "--no-confirm" },
    );
    try std.testing.expect(outcome == .dispatch);

    const Calls = struct {
        fn run(
            _: @This(),
            _: *runtime.RuntimeContext,
            _: *PackageManager.OperationContext,
            backend: Backend,
            _: *const parser.Invocation,
        ) !void {
            if (backend == .flatpak)
                return error.FlatpakBackendIncompatible;
        }
    };

    try std.testing.expectEqual(
        @as(u8, 0),
        try executeWithRunner(&tc.context, &outcome.dispatch, Calls{}),
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        tc.stdout.writer.buffered(),
        "Upgrade shelly and shelly-flatpak-backend together",
    ) != null);
}

test "upgrade all reports a broken Flatpak backend as a failure" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const outcome = try parser.parse(
        tc.arena.allocator(),
        &manifest,
        &.{ "upgrade", "all", "--no-confirm" },
    );
    try std.testing.expect(outcome == .dispatch);

    const Calls = struct {
        fn run(
            _: @This(),
            _: *runtime.RuntimeContext,
            _: *PackageManager.OperationContext,
            backend: Backend,
            _: *const parser.Invocation,
        ) !void {
            if (backend == .flatpak)
                return error.FlatpakBackendCreateFailed;
        }
    };

    try std.testing.expectEqual(
        @as(u8, 1),
        try executeWithRunner(&tc.context, &outcome.dispatch, Calls{}),
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        tc.stdout.writer.buffered(),
        "Technical details: FlatpakBackendCreateFailed",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        tc.stdout.writer.buffered(),
        "The upgrade did not complete successfully",
    ) != null);
}

test "upgrade UI mode emits backend percentage frames" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{
        "upgrade",
        "flatpak",
        "--ui-mode",
        "--no-confirm",
    });
    try std.testing.expect(outcome == .dispatch);

    const Progress = struct {
        fn run(
            _: @This(),
            _: *runtime.RuntimeContext,
            operation_context: *PackageManager.OperationContext,
            backend: Backend,
            _: *const parser.Invocation,
        ) !void {
            var operation = operation_context.begin(.{
                .backend = backend.operationBackend(),
                .kind = .update,
                .subject = "org.example.App",
            });
            operation.progress(.{ .stage = "Updating", .percentage = 44 });
            operation.finish(.success);
        }
    };

    try std.testing.expectEqual(@as(u8, 0), try executeWithRunner(&tc.context, &outcome.dispatch, Progress{}));
    try std.testing.expect(!tc.context.tray_refresh_requested);
    const rendered = tc.stdout.writer.buffered();
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, rendered, "[JSON]"));
    try std.testing.expect(std.mem.indexOf(u8, rendered, "[/JSON]") != null);
    try std.testing.expectEqual(@as(usize, 0), tc.stderr.writer.buffered().len);
}

test "no-devel modifier reaches the AUR backend selection on aur and all upgrades" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());

    const Capture = struct {
        backends: std.ArrayList(Backend) = .empty,
        flag_missing: bool = false,

        fn run(
            self: *@This(),
            _: *runtime.RuntimeContext,
            _: *PackageManager.OperationContext,
            backend: Backend,
            invocation: *const parser.Invocation,
        ) !void {
            try self.backends.append(std.testing.allocator, backend);
            if (!optionEnabled(invocation, "--no-devel")) self.flag_missing = true;
        }
    };
    var capture: Capture = .{};
    defer capture.backends.deinit(std.testing.allocator);

    const aur_outcome = try parser.parse(
        tc.arena.allocator(),
        &manifest,
        &.{ "upgrade", "aur", "--no-confirm", "--no-devel" },
    );
    try std.testing.expect(aur_outcome == .dispatch);
    try std.testing.expectEqual(@as(u8, 0), try executeWithRunner(&tc.context, &aur_outcome.dispatch, &capture));
    try std.testing.expectEqualSlices(Backend, &.{.aur}, capture.backends.items);
    try std.testing.expect(!capture.flag_missing);

    const all_outcome = try parser.parse(
        tc.arena.allocator(),
        &manifest,
        &.{ "upgrade", "all", "--no-confirm", "--no-devel" },
    );
    try std.testing.expect(all_outcome == .dispatch);
    try std.testing.expectEqual(@as(u8, 0), try executeWithRunner(&tc.context, &all_outcome.dispatch, &capture));
    try std.testing.expectEqualSlices(Backend, &all_backends, capture.backends.items[1..]);
    try std.testing.expect(!capture.flag_missing);

    const default_outcome = try parser.parse(
        tc.arena.allocator(),
        &manifest,
        &.{ "upgrade", "aur", "--no-confirm" },
    );
    try std.testing.expect(default_outcome == .dispatch);
    try std.testing.expect(!optionEnabled(&default_outcome.dispatch, "--no-devel"));

    const scoped_outcome = try parser.parse(
        tc.arena.allocator(),
        &manifest,
        &.{ "upgrade", "standard", "--no-devel" },
    );
    try std.testing.expect(scoped_outcome == .failure);
}

test "flatpak relaunch forwards output modifiers to the nested invocation" {
    const ui_arguments = try flatpakRelaunchArguments(
        std.testing.allocator,
        parser.GlobalOptions{ .no_confirm = true, .ui_mode = true },
    );
    defer std.testing.allocator.free(ui_arguments);
    const expected_ui = [_][]const u8{ "upgrade", "flatpak", "--no-confirm", "--ui-mode" };
    try std.testing.expectEqualSlices([]const u8, &expected_ui, ui_arguments);

    const json_arguments = try flatpakRelaunchArguments(
        std.testing.allocator,
        parser.GlobalOptions{ .json = true },
    );
    defer std.testing.allocator.free(json_arguments);
    const expected_json = [_][]const u8{ "upgrade", "flatpak", "--json" };
    try std.testing.expectEqualSlices([]const u8, &expected_json, json_arguments);

    const plain_arguments = try flatpakRelaunchArguments(std.testing.allocator, .{});
    defer std.testing.allocator.free(plain_arguments);
    const expected_plain = [_][]const u8{ "upgrade", "flatpak" };
    try std.testing.expectEqualSlices([]const u8, &expected_plain, plain_arguments);
}

test "appimage relaunch forwards output modifiers to the nested invocation" {
    const ui_arguments = try appimageUpgradeArgs(
        std.testing.allocator,
        parser.GlobalOptions{ .no_confirm = true, .ui_mode = true },
    );
    defer std.testing.allocator.free(ui_arguments);
    const expected_ui = [_][]const u8{ "upgrade", "appimage", "--no-confirm", "--ui-mode" };
    try std.testing.expectEqualSlices([]const u8, &expected_ui, ui_arguments);

    const json_arguments = try appimageUpgradeArgs(
        std.testing.allocator,
        parser.GlobalOptions{ .json = true },
    );
    defer std.testing.allocator.free(json_arguments);
    const expected_json = [_][]const u8{ "upgrade", "appimage", "--json" };
    try std.testing.expectEqualSlices([]const u8, &expected_json, json_arguments);

    const plain_arguments = try appimageUpgradeArgs(std.testing.allocator, .{});
    defer std.testing.allocator.free(plain_arguments);
    const expected_plain = [_][]const u8{ "upgrade", "appimage" };
    try std.testing.expectEqualSlices([]const u8, &expected_plain, plain_arguments);
}

const EolUpgradeTestManager = struct {
    allocator: std.mem.Allocator,
    statuses: []const PackageManager.flatpak.EolStatus = &.{},
    list_error: bool = false,
    rebase_result: bool = true,
    rebase_error: bool = false,
    rebase_called: usize = 0,
    rebase_old_refs: std.ArrayList([]const u8) = .empty,
    rebase_new_refs: std.ArrayList([]const u8) = .empty,
    rebase_previous_ids: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *EolUpgradeTestManager) void {
        for (self.rebase_old_refs.items) |value| self.allocator.free(value);
        self.rebase_old_refs.deinit(self.allocator);
        for (self.rebase_new_refs.items) |value| self.allocator.free(value);
        self.rebase_new_refs.deinit(self.allocator);
        for (self.rebase_previous_ids.items) |value| self.allocator.free(value);
        self.rebase_previous_ids.deinit(self.allocator);
    }

    pub fn list_eol_flatpak(self: @This()) ![]PackageManager.flatpak.EolStatus {
        if (self.list_error) return error.TestListFailure;
        const result = try self.allocator.alloc(PackageManager.flatpak.EolStatus, self.statuses.len);
        for (self.statuses, result) |source, *dest| {
            dest.* = try cloneEolStatus(self.allocator, source);
        }
        return result;
    }

    pub fn rebase_flatpak(
        self: *@This(),
        old_ref: []const u8,
        new_ref: []const u8,
        _: []const u8,
        _: PackageManager.flatpak.Scope,
        previous_ids: []const []const u8,
    ) !bool {
        self.rebase_called += 1;
        if (self.rebase_error) return error.TestRebaseFailure;
        try self.rebase_old_refs.append(self.allocator, try self.allocator.dupe(u8, old_ref));
        try self.rebase_new_refs.append(self.allocator, try self.allocator.dupe(u8, new_ref));
        // Only the first previous_id is relevant for the test assertions.
        if (previous_ids.len > 0)
            try self.rebase_previous_ids.append(self.allocator, try self.allocator.dupe(u8, previous_ids[0]));
        return self.rebase_result;
    }
};

fn cloneEolStatus(allocator: std.mem.Allocator, source: PackageManager.flatpak.EolStatus) !PackageManager.flatpak.EolStatus {
    return .{
        .reference = try allocator.dupe(u8, source.reference),
        .id = try allocator.dupe(u8, source.id),
        .branch = try allocator.dupe(u8, source.branch),
        .origin = try allocator.dupe(u8, source.origin),
        .scope = source.scope,
        .eol = if (source.eol) |value| try allocator.dupe(u8, value) else null,
        .eol_rebase = if (source.eol_rebase) |value| try allocator.dupe(u8, value) else null,
    };
}

fn makeEolStatus(
    id: []const u8,
    branch: []const u8,
    eol: ?[]const u8,
    eol_rebase: ?[]const u8,
) PackageManager.flatpak.EolStatus {
    return .{
        .reference = @constCast("app/dev.bragefuglseth.Keypunch/x86_64/stable"),
        .id = @constCast(id),
        .branch = @constCast(branch),
        .origin = @constCast("flathub"),
        .scope = .system,
        .eol = if (eol) |value| @constCast(value) else null,
        .eol_rebase = if (eol_rebase) |value| @constCast(value) else null,
    };
}

test "Flatpak upgrade rebases all EOL refs with replacements automatically" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var stdout = std.Io.Writer.Discarding.init(&.{});
    var stderr = std.Io.Writer.Discarding.init(&.{});
    var context: runtime.RuntimeContext = .{
        .allocator = arena.allocator(),
        .io = std.testing.io,
        .stdout = &stdout.writer,
        .stderr = &stderr.writer,
    };
    var operations = PackageManager.OperationContext.init(arena.allocator(), std.testing.io);
    defer operations.deinit();

    const statuses = [_]PackageManager.flatpak.EolStatus{
        makeEolStatus("dev.bragefuglseth.Keypunch", "stable", null, "no.bragefuglseth.Keypunch"),
        makeEolStatus("org.example.Dead", "stable", "No longer maintained", null),
    };

    var manager: EolUpgradeTestManager = .{
        .allocator = arena.allocator(),
        .statuses = &statuses,
    };
    defer manager.deinit();

    try rebaseEolFlatpaks(&context, &operations, &manager);
    try std.testing.expectEqual(@as(usize, 1), manager.rebase_called);
    try std.testing.expectEqualStrings(
        "app/dev.bragefuglseth.Keypunch/x86_64/stable",
        manager.rebase_old_refs.items[0],
    );
    try std.testing.expectEqualStrings(
        "app/no.bragefuglseth.Keypunch/x86_64/stable",
        manager.rebase_new_refs.items[0],
    );
    try std.testing.expectEqualStrings("dev.bragefuglseth.Keypunch", manager.rebase_previous_ids.items[0]);
}

test "Flatpak upgrade warns and continues when a rebase fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var stdout = std.Io.Writer.Discarding.init(&.{});
    var stderr = std.Io.Writer.Discarding.init(&.{});
    var context: runtime.RuntimeContext = .{
        .allocator = arena.allocator(),
        .io = std.testing.io,
        .stdout = &stdout.writer,
        .stderr = &stderr.writer,
    };
    var operations = PackageManager.OperationContext.init(arena.allocator(), std.testing.io);
    defer operations.deinit();

    const statuses = [_]PackageManager.flatpak.EolStatus{
        makeEolStatus("dev.bragefuglseth.Keypunch", "stable", null, "no.bragefuglseth.Keypunch"),
        makeEolStatus("org.example.Other", "stable", null, "org.example.New"),
    };

    var manager: EolUpgradeTestManager = .{
        .allocator = arena.allocator(),
        .statuses = &statuses,
        .rebase_error = true,
    };
    defer manager.deinit();

    try rebaseEolFlatpaks(&context, &operations, &manager);
    // Both rebases were attempted despite the first failing.
    try std.testing.expectEqual(@as(usize, 2), manager.rebase_called);
}

test "Flatpak upgrade handles an empty EOL list gracefully" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var stdout = std.Io.Writer.Discarding.init(&.{});
    var stderr = std.Io.Writer.Discarding.init(&.{});
    var context: runtime.RuntimeContext = .{
        .allocator = arena.allocator(),
        .io = std.testing.io,
        .stdout = &stdout.writer,
        .stderr = &stderr.writer,
    };
    var operations = PackageManager.OperationContext.init(arena.allocator(), std.testing.io);
    defer operations.deinit();

    var manager: EolUpgradeTestManager = .{
        .allocator = arena.allocator(),
        .statuses = &.{},
    };
    defer manager.deinit();

    try rebaseEolFlatpaks(&context, &operations, &manager);
    try std.testing.expectEqual(@as(usize, 0), manager.rebase_called);
}

test "Flatpak upgrade treats list_eol failures as advisory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var stdout = std.Io.Writer.Discarding.init(&.{});
    var stderr = std.Io.Writer.Discarding.init(&.{});
    var context: runtime.RuntimeContext = .{
        .allocator = arena.allocator(),
        .io = std.testing.io,
        .stdout = &stdout.writer,
        .stderr = &stderr.writer,
    };
    var operations = PackageManager.OperationContext.init(arena.allocator(), std.testing.io);
    defer operations.deinit();

    var manager: EolUpgradeTestManager = .{
        .allocator = arena.allocator(),
        .list_error = true,
    };
    defer manager.deinit();

    try rebaseEolFlatpaks(&context, &operations, &manager);
    try std.testing.expectEqual(@as(usize, 0), manager.rebase_called);
}

test "extractIgnoredPackages normalizes repeated and comma-separated ignore flags" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const manifest = try spec.Manifest.load(a);

    // Test repeated, comma-separated, leading/trailing whitespace, empty segments, duplicates
    const outcome = try parser.parse(a, &manifest, &.{
        "upgrade",
        "all",
        "--ignore",
        "  pkg-a , pkg-b , , ",
        "--ignore",
        "pkg-c,pkg-a",
        "--ignore",
        "pkg-d",
    });
    try std.testing.expect(outcome == .dispatch);

    const ignored = try extractIgnoredPackages(a, &outcome.dispatch);
    defer a.free(ignored);

    try std.testing.expectEqual(@as(usize, 4), ignored.len);
    try std.testing.expectEqualStrings("pkg-a", ignored[0]);
    try std.testing.expectEqualStrings("pkg-b", ignored[1]);
    try std.testing.expectEqualStrings("pkg-c", ignored[2]);
    try std.testing.expectEqualStrings("pkg-d", ignored[3]);
}

test "upgrade plan excludes ignored packages from preview and download totals" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());

    const Capture = struct {
        fn collect(
            _: @This(),
            _: *runtime.RuntimeContext,
            backend: Backend,
            _: *const parser.Invocation,
            ignored: []const []const u8,
        ) !list_updates.Result {
            try std.testing.expectEqual(@as(usize, 2), ignored.len);
            try std.testing.expectEqualStrings("spandsp", ignored[0]);
            try std.testing.expectEqualStrings("broken-aur", ignored[1]);
            if (backend == .standard) {
                return .{ .standard = .{ .items = &.{
                    .{
                        .name = "spandsp-new",
                        .old_name = "spandsp",
                        .current_version = "0.0.6-7",
                        .new_version = "3.1.1-1",
                        .download_size = 500,
                        .size_difference = 100,
                        .description = "dsp lib",
                        .url = "",
                        .repository = "extra",
                        .installed_size = 1000,
                        .depends = &.{},
                        .optional_depends = &.{},
                        .licenses = &.{},
                        .provides = &.{},
                        .conflicts = &.{},
                        .groups = &.{},
                    },
                    .{
                        .name = "linux",
                        .current_version = "6.6.1",
                        .new_version = "6.6.2",
                        .download_size = 1500,
                        .size_difference = 200,
                        .description = "kernel",
                        .url = "",
                        .repository = "core",
                        .installed_size = 5000,
                        .depends = &.{},
                        .optional_depends = &.{},
                        .licenses = &.{},
                        .provides = &.{},
                        .conflicts = &.{},
                        .groups = &.{},
                    },
                } } };
            }
            if (backend == .aur) {
                return .{ .aur = .{ .items = &.{
                    .{
                        .name = "broken-aur",
                        .version = "1.0",
                        .new_version = "2.0",
                        .download_size = 100,
                        .url = "",
                        .package_base = "broken-aur",
                        .description = "aur pkg",
                    },
                    .{
                        .name = "linux",
                        .version = "1.0",
                        .new_version = "2.0",
                        .download_size = 100,
                        .url = "",
                        .package_base = "linux",
                        .description = "aur pkg",
                    },
                    .{
                        .name = "valid-aur",
                        .version = "1.0",
                        .new_version = "2.0",
                        .download_size = 200,
                        .url = "",
                        .package_base = "valid-aur",
                        .description = "aur pkg",
                    },
                } } };
            }
            return .{ .appimage = .{ .items = &.{} } };
        }
    };
    const collector = Capture{};

    // Ignore spandsp and broken-aur
    const outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{
        "upgrade",
        "all",
        "--ignore",
        "spandsp,broken-aur",
        "--skip-aur",
        "linux",
        "--no-flatpak",
        "--no-appimage",
        "--no-confirm",
    });
    try std.testing.expect(outcome == .dispatch);

    const preview = try prepareAllUpgradePreviewWithCollector(
        &tc.context,
        &outcome.dispatch,
        collector,
    );
    try std.testing.expect(preview.has_updates);
    try std.testing.expect(preview.proceed);

    const rendered = tc.stdout.writer.buffered();
    try std.testing.expect(std.mem.find(u8, rendered, "spandsp") == null);
    try std.testing.expect(std.mem.find(u8, rendered, "Repository (1):") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "linux") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "6.6.2") != null);
    const allocator = tc.arena.allocator();
    const size_display = try loadSizeDisplay(&tc.context);
    const download_size = try fmt.formatSignedSize(allocator, size_display, 1500);
    const expected_total = try allocator.print("Total Download Size: {s}\n", .{download_size});
    try std.testing.expect(std.mem.find(u8, rendered, expected_total) != null);
    try std.testing.expect(std.mem.find(u8, rendered, "broken-aur") == null);
    try std.testing.expect(std.mem.find(u8, rendered, "AUR (1):") != null);
    try std.testing.expect(std.mem.find(u8, rendered, "valid-aur: 1.0 -> 2.0") != null);
}

test "upgrade plan reports everything up to date when all updates are ignored" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());

    const Capture = struct {
        fn collect(
            _: @This(),
            _: *runtime.RuntimeContext,
            backend: Backend,
            _: *const parser.Invocation,
            _: []const []const u8,
        ) !list_updates.Result {
            if (backend == .standard) {
                return .{ .standard = .{ .items = &.{
                    .{
                        .name = "faulty-pkg",
                        .current_version = "1.0",
                        .new_version = "2.0",
                        .download_size = 100,
                        .size_difference = 50,
                        .description = "",
                        .url = "",
                        .repository = "extra",
                        .installed_size = 200,
                        .depends = &.{},
                        .optional_depends = &.{},
                        .licenses = &.{},
                        .provides = &.{},
                        .conflicts = &.{},
                        .groups = &.{},
                    },
                } } };
            }
            return .{ .aur = .{ .items = &.{} } };
        }
    };
    const collector = Capture{};

    const outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{
        "upgrade",
        "all",
        "--ignore",
        "faulty-pkg",
        "--no-aur",
        "--no-flatpak",
        "--no-appimage",
    });
    try std.testing.expect(outcome == .dispatch);

    const preview = try prepareAllUpgradePreviewWithCollector(
        &tc.context,
        &outcome.dispatch,
        collector,
    );
    // Everything was ignored: no updates left to perform
    try std.testing.expect(!preview.has_updates);
    try std.testing.expect(!preview.proceed);

    const rendered = tc.stdout.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Everything is up to date.") != null);
}

test "elevatedUpgradeArguments preserves --ignore flags and arguments across elevation" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());

    const outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{
        "upgrade",
        "all",
        "--ignore",
        "pkg1,pkg2",
        "--ignore",
        "pkg3",
    });
    try std.testing.expect(outcome == .dispatch);

    const elevated_args = try elevatedUpgradeArguments(&tc.context, &outcome.dispatch);
    defer tc.context.allocator.free(elevated_args);

    var ignore_index: usize = 0;
    const packages = [_][]const u8{ "pkg1,pkg2", "pkg3" };
    for (elevated_args, 0..) |arg, index| {
        if (!std.mem.eql(u8, arg, "--ignore")) continue;
        try std.testing.expect(ignore_index < packages.len);
        try std.testing.expect(index + 1 < elevated_args.len);
        try std.testing.expectEqualStrings(packages[ignore_index], elevated_args[index + 1]);
        ignore_index += 1;
    }
    try std.testing.expectEqual(packages.len, ignore_index);
}
