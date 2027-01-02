const std = @import("std");
const diagnostics = @import("diagnostics");
const PackageManager = @import("PackageManager");
const test_support = @import("test_support.zig");
const config_manager = @import("../config/manager.zig");
const config_model = @import("../config/model.zig");
const output = @import("../output/config.zig");
const format = @import("../output/format.zig");
const standard_single_pane = @import("../output/standard_single_pane.zig");
const ui_operation = @import("../output/ui_operation.zig");
const list_updates = @import("list_updates.zig");
const parser = @import("../cli/parser.zig");
const runtime = @import("../runtime/context.zig");
const elevation = @import("../runtime/elevation.zig");
const signals = @import("../runtime/signals.zig");
const xdg = @import("../runtime/xdg.zig");
const spec = @import("../cli/spec.zig");
const aur_url = @import("../config/aur_url.zig");

const standard_command_path = "shelly install standard";
const appimage_command_path = "shelly install appimage";
const aur_command_path = "shelly install aur";
const flatpak_command_path = "shelly install flatpak";

const InstallError = error{
    BackendFailed,
    DownloadFailed,
    NoFlatpakRemote,
    UnsupportedLocalPackage,
};

const Real = struct {
    pub fn run(
        _: Real,
        context: *runtime.RuntimeContext,
        operation_context: *PackageManager.OperationContext,
        invocation: *const parser.Invocation,
    ) !void {
        if (std.mem.eql(u8, invocation.command.path, standard_command_path))
            return runStandard(context, operation_context, invocation);
        if (std.mem.eql(u8, invocation.command.path, aur_command_path))
            return runAur(context, operation_context, invocation);
        if (std.mem.eql(u8, invocation.command.path, appimage_command_path))
            return runAppImage(context, operation_context, invocation);
        if (std.mem.eql(u8, invocation.command.path, flatpak_command_path)) {
            if (isFlatpakRepair(invocation))
                return runFlatpakRepair(context, operation_context, invocation);
            if (flatpakFileKind(invocation)) |kind|
                return runFlatpakFile(context, operation_context, invocation, kind);
            return runFlatpak(context, operation_context, invocation);
        }
        unreachable;
    }
};

pub const Backend = enum {
    standard,
    aur,
    appimage,
    flatpak,
};

pub const CallOptions = struct {
    no_confirm: bool = false,
    ui_mode: bool = false,
    aur_url: ?[]const u8 = null,
};

pub const Caller = struct {
    context: *runtime.RuntimeContext,
    manifest: spec.Manifest,

    pub fn init(context: *runtime.RuntimeContext) !Caller {
        return .{
            .context = context,
            .manifest = try spec.Manifest.load(context.allocator),
        };
    }

    pub fn call(
        self: *Caller,
        backend: Backend,
        targets: []const []const u8,
        options: CallOptions,
    ) !u8 {
        const arguments = try callArguments(self.context.allocator, backend, targets, options);
        defer self.context.allocator.free(arguments);

        var outcome = try parser.parse(self.context.allocator, &self.manifest, arguments);
        if (outcome != .dispatch) return error.InvalidInstallInvocation;
        return (try dispatch(self.context, &outcome.dispatch)) orelse error.InvalidInstallInvocation;
    }
};

/// Runs the regular install command path for an internal caller. This keeps
/// validation, elevation, output, question defaults, and backend resolution
/// identical to a user-entered `shelly install <backend> ...` invocation.
pub fn call(
    context: *runtime.RuntimeContext,
    backend: Backend,
    targets: []const []const u8,
    options: CallOptions,
) !u8 {
    var caller = try Caller.init(context);
    return caller.call(backend, targets, options);
}

fn callArguments(
    allocator: std.mem.Allocator,
    backend: Backend,
    targets: []const []const u8,
    options: CallOptions,
) ![]const []const u8 {
    var arguments: std.ArrayList([]const u8) = .empty;
    errdefer arguments.deinit(allocator);

    try arguments.append(allocator, "install");
    try arguments.append(allocator, @tagName(backend));
    if (options.no_confirm) try arguments.append(allocator, "--no-confirm");
    if (options.ui_mode) try arguments.append(allocator, "--ui-mode");
    if (options.aur_url) |url| {
        try arguments.append(allocator, "--aur-url");
        try arguments.append(allocator, url);
    }
    try arguments.appendSlice(allocator, targets);
    return arguments.toOwnedSlice(allocator);
}

test "internal install calls preserve targets and automatic-answer globals" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const arguments = try callArguments(
        allocator,
        .standard,
        &.{ "base", "linux" },
        .{ .no_confirm = true, .ui_mode = true, .aur_url = "https://atoll.seafoam-labs.org" },
    );
    const manifest = try spec.Manifest.load(allocator);
    const outcome = try parser.parse(allocator, &manifest, arguments);

    try std.testing.expect(outcome == .dispatch);
    try std.testing.expectEqualStrings(standard_command_path, outcome.dispatch.command.path);
    try std.testing.expect(outcome.dispatch.globals.no_confirm);
    try std.testing.expect(outcome.dispatch.globals.ui_mode);
    try std.testing.expectEqualStrings("https://atoll.seafoam-labs.org", aur_url.overrideValue(&outcome.dispatch).?);
    try std.testing.expectEqual(@as(usize, 2), outcome.dispatch.positionals.len);
    try std.testing.expectEqualStrings("base", outcome.dispatch.positionals[0]);
    try std.testing.expectEqualStrings("linux", outcome.dispatch.positionals[1]);
}

pub fn dispatch(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
) !?u8 {
    if (!isInstallPath(invocation.command.path)) return null;

    if (std.mem.eql(u8, invocation.command.path, standard_command_path) and
        optionEnabled(invocation, "--upgrade") and optionEnabled(invocation, "--build-deps"))
        return try reportValidationFailure(context, invocation, "Cannot combine --upgrade with --build-deps. Upgrade the system separately before installing build dependencies.");

    if (std.mem.eql(u8, invocation.command.path, aur_command_path) and optionEnabled(invocation, "--isolated")) {
        if (optionEnabled(invocation, "--chroot"))
            return try reportValidationFailure(context, invocation, "Choose either --isolated or --chroot.");
        if (optionEnabled(invocation, "--build-deps") or optionEnabled(invocation, "--make-deps"))
            return try reportValidationFailure(context, invocation, "Cannot combine --isolated with dependency-only installation options.");
        if (signOverride(invocation) == true)
            return try reportValidationFailure(context, invocation, "Isolated builds do not support --sign. Sign exported packages separately, or use --nosign.");
    }

    if (isAurVersionInstall(invocation)) {
        if (invocation.positionals.len == 0)
            return try reportValidationFailure(context, invocation, "Specify at least one package name. See the command help for usage.");
        if (invocation.positionals.len == 1)
            return try reportValidationFailure(context, invocation, "Specify the AUR Git commit to install with --version.");
        if (invocation.positionals.len > 2)
            return try reportValidationFailure(
                context,
                invocation,
                "Install version accepts exactly one AUR package and one Git commit.",
            );
        if (optionEnabled(invocation, "--build-deps") or optionEnabled(invocation, "--make-deps"))
            return try reportValidationFailure(
                context,
                invocation,
                "Cannot combine --version with dependency-only installation options.",
            );
    }
    if (std.mem.eql(u8, invocation.command.path, flatpak_command_path)) {
        const ref_file = optionEnabled(invocation, "--ref-file");
        const bundle = optionEnabled(invocation, "--bundle");
        const repair = optionEnabled(invocation, "--repair");
        if (ref_file and bundle)
            return try reportValidationFailure(
                context,
                invocation,
                "Choose exactly one of --ref-file or --bundle.",
            );
        if ((ref_file or bundle) and
            (optionValue(invocation, "--remote") != null or
                optionValue(invocation, "--branch") != null or
                optionEnabled(invocation, "--runtime")))
            return try reportValidationFailure(
                context,
                invocation,
                "Cannot combine --ref-file or --bundle with --remote, --branch, or --runtime.",
            );
        if (repair and
            (ref_file or bundle or
                optionEnabled(invocation, "--user") or
                optionValue(invocation, "--remote") != null or
                optionValue(invocation, "--branch") != null or
                optionEnabled(invocation, "--runtime")))
            return try reportValidationFailure(
                context,
                invocation,
                "Cannot combine --repair with --user, --remote, --branch, --runtime, --ref-file, or --bundle.",
            );
    }
    if (needsPackages(invocation) and invocation.positionals.len == 0)
        return try reportValidationFailure(
            context,
            invocation,
            if (std.mem.eql(u8, invocation.command.path, standard_command_path))
                "Specify at least one package name. See the command help for usage."
            else
                "Specify at least one package name. See the command help for usage.",
        );
    if (optionEnabled(invocation, "--build-deps") and dependencyTargetCount(context.io, invocation) > 1)
        return try reportValidationFailure(
            context,
            invocation,
            "Cannot build dependencies for multiple packages at once.",
        );

    if (isFlatpakRepair(invocation) and !invocation.globals.ui_mode and !elevation.isRoot()) {
        const elevate = repairTargetRequiresElevation(context, invocation.positionals[0]) catch |err| {
            if (PackageManager.flatpak.errors.unavailableMessage(err)) |message| {
                try context.stderr.print("{s}\n", .{message});
                return 1;
            }
            try context.stderr.print("Could not inspect the Flatpak installation before repair. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(err), @errorName(err) });
            return 1;
        };
        if (elevate) {
            const elevated_exit = elevation.relaunchIfNeeded(context, invocation.arguments) catch |err| {
                try context.stderr.print("Could not obtain administrator privileges for Flatpak repair. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(err), @errorName(err) });
                return 1;
            };
            if (elevated_exit) |exit_code| return exit_code;
        }
    } else if (!invocation.globals.ui_mode and needsElevation(invocation)) {
        const carries_aur = std.mem.eql(u8, invocation.command.path, aur_command_path);
        const elevated_arguments = if (carries_aur)
            try aur_url.argumentsWithEffectiveBase(context, invocation)
        else
            invocation.arguments;
        defer if (carries_aur) context.allocator.free(elevated_arguments);
        if (carries_aur and optionEnabled(invocation, "--isolated")) {
            const elevated = elevation.relaunchIfNeededCancellable(context, elevated_arguments, false) catch |err| {
                try context.stderr.print("Could not obtain administrator privileges for package installation. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(err), @errorName(err) });
                return 1;
            };
            if (elevated) |result| {
                defer result.deinit(context.allocator);
                return result.exit_code;
            }
        }
        const elevated_exit = elevation.relaunchIfNeeded(context, elevated_arguments) catch |err| {
            try context.stderr.print("Could not obtain administrator privileges for package installation. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(err), @errorName(err) });
            return 1;
        };
        if (elevated_exit) |exit_code| return exit_code;
    }

    const exit_code = try executeWithRunner(context, invocation, Real{});
    return if (optionEnabled(invocation, "--isolated") and signals.wasInterrupted()) 130 else exit_code;
}

fn executeWithRunner(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
    runner: anytype,
) anyerror!u8 {
    if (requestsStandardUpgrade(context.io, invocation) and !invocation.globals.no_confirm) {
        const confirmed = if (invocation.globals.ui_mode)
            try confirmStandardUpgradeUi(context, invocation.positionals)
        else
            try confirmStandardUpgrade(context, invocation.positionals);
        if (!confirmed) return 0;
    }

    const opening = try openingMessage(context.allocator, invocation);
    defer context.allocator.free(opening);
    return if (invocation.globals.ui_mode)
        executeUi(context, invocation, runner, opening)
    else
        executeStandard(context, invocation, runner, opening);
}

fn requestsStandardUpgrade(io: std.Io, invocation: *const parser.Invocation) bool {
    return std.mem.eql(u8, invocation.command.path, standard_command_path) and
        optionEnabled(invocation, "--upgrade") and
        dependencyTargetCount(io, invocation) > 0;
}

fn confirmStandardUpgrade(context: *runtime.RuntimeContext, targets: []const []const u8) !bool {
    var result = list_updates.collectUpdates(context, .standard, .{}) catch |err| {
        try context.stderr.print("Could not prepare the full standard-package upgrade before installation. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(err), @errorName(err) });
        try context.stderr.flush();
        return err;
    };
    defer result.deinit(context.allocator);

    const updates = switch (result) {
        .standard => |standard| standard.items,
        else => unreachable,
    };
    return confirmStandardUpgradeWithUpdates(context, updates, targets);
}

fn confirmStandardUpgradeWithUpdates(
    context: *runtime.RuntimeContext,
    updates: []const list_updates.StandardUpdate,
    targets: []const []const u8,
) !bool {
    if (updates.len == 0) {
        try context.stdout.writeAll(
            "Standard packages are up to date. Continuing with the requested package installation.\n",
        );
        try context.stdout.flush();
        return true;
    }

    try writeStandardUpgradePreview(context.io, context.stdout, updates, targets);
    const reader = context.stdin orelse {
        try context.stdout.writeAll("Operation cancelled because confirmation input is unavailable. Run the command in an interactive terminal to review and confirm the operation.\n");
        try context.stdout.flush();
        return false;
    };
    while (true) {
        try context.stdout.writeAll("Proceed with the system upgrade and requested packages? (Y/n) ");
        try context.stdout.flush();
        const input = (try reader.takeDelimiter('\n')) orelse {
            try context.stdout.writeAll("\nOperation cancelled.\n");
            try context.stdout.flush();
            return false;
        };
        const answer = std.mem.trim(u8, input, " \t\r\n");
        if (answer.len == 0 or std.ascii.eqlIgnoreCase(answer, "y") or
            std.ascii.eqlIgnoreCase(answer, "yes"))
            return true;
        if (std.ascii.eqlIgnoreCase(answer, "n") or
            std.ascii.eqlIgnoreCase(answer, "no"))
        {
            try context.stdout.writeAll("Operation cancelled.\n");
            try context.stdout.flush();
            return false;
        }
        try context.stdout.writeAll("Please answer 'y' or 'n'.\n");
    }
}

fn confirmStandardUpgradeUi(context: *runtime.RuntimeContext, targets: []const []const u8) !bool {
    var result = list_updates.collectUpdates(context, .standard, .{}) catch |err| {
        const message = try std.fmt.allocPrint(
            context.allocator,
            "Could not prepare the full standard-package upgrade before installation. {0s}\n\nTechnical details: {1s}",
            .{ diagnostics.cause(err), @errorName(err) },
        );
        defer context.allocator.free(message);
        output.writeErrorFrame(context, message) catch {};
        ui_operation.flush(context) catch {};
        return err;
    };
    defer result.deinit(context.allocator);

    const updates = switch (result) {
        .standard => |standard| standard.items,
        else => unreachable,
    };
    return confirmStandardUpgradeUiWithUpdates(context, updates, targets);
}

fn confirmStandardUpgradeUiWithUpdates(
    context: *runtime.RuntimeContext,
    updates: []const list_updates.StandardUpdate,
    targets: []const []const u8,
) !bool {
    if (updates.len == 0) {
        try output.writeInfoFrame(
            context,
            "Standard packages are up to date. Continuing with the requested package installation.",
        );
        try ui_operation.flush(context);
        return true;
    }

    var preview = std.Io.Writer.Allocating.init(context.allocator);
    defer preview.deinit();
    try writeStandardUpgradePreview(context.io, &preview.writer, updates, targets);
    try output.writeInfoFrame(context, preview.writer.buffered());

    var operation_context = PackageManager.OperationContext.init(context.allocator, context.io);
    defer operation_context.deinit();
    var question_responder: ui_operation.QuestionResponder = .{
        .context = context,
        .operation_context = &operation_context,
        .no_confirm = false,
    };
    question_responder.attach();
    defer question_responder.detach();

    var operation = operation_context.begin(.{
        .backend = .alpm,
        .kind = .update,
    });
    var answer = try operation.ask(.{
        .kind = .confirmation,
        .prompt = "Proceed with the system upgrade and requested packages?",
        .default_response = .accepted,
    });
    defer answer.deinit(context.allocator);
    const accepted = answer.response == .accepted;
    operation.finish(if (accepted) .success else .cancelled);
    if (!accepted) try output.writeInfoFrame(context, "Operation cancelled.");
    try ui_operation.flush(context);
    return accepted;
}

fn writeStandardUpgradePreview(
    io: std.Io,
    writer: *std.Io.Writer,
    updates: []const list_updates.StandardUpdate,
    targets: []const []const u8,
) !void {
    try writer.print(
        "--upgrade will resolve the full standard system upgrade and requested repository packages " ++
            "in one transaction.\n\nThe following {d} automatic upgrade candidate{s} were found:\n",
        .{ updates.len, if (updates.len == 1) "" else "s" },
    );
    for (updates) |update| {
        try writer.print("  {s}/", .{if (update.repository.len == 0) "unknown" else update.repository});
        if (list_updates.isReplacement(update.old_name, update.name))
            try writer.print("{s} -> ", .{update.old_name});
        try writer.print("{s}: {s} -> {s}\n", .{ update.name, update.current_version, update.new_version });
    }
    try writer.writeAll("Requested packages (resolved together with the upgrade):\n");
    for (targets) |target| {
        if (resolvePackageSource(io, target) == .repository) try writer.print("  {s}\n", .{target});
    }
}

fn executeStandard(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
    runner: anytype,
    opening: []const u8,
) anyerror!u8 {
    const succeeded = try standard_single_pane.output(
        context,
        opening,
        invocation.globals.no_confirm,
        runner,
        invocation,
        null,
        null,
    );
    return if (succeeded) 0 else 1;
}

fn executeUi(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
    runner: anytype,
    opening: []const u8,
) anyerror!u8 {
    return ui_operation.runTransaction(context, invocation, .{
        .opening = opening,
        .success_message = successMessage(invocation),
        .failure_message = failureMessage(invocation),
        .failure_label = "Could not install the selected packages.",
        .cancelled_message = "Operation cancelled.",
        .report_flatpak_unavailable = true,
    }, runner);
}

const PackageSource = union(enum) {
    repository: []const u8,
    file: []const u8,
    url: []const u8,
};

fn runStandard(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    invocation: *const parser.Invocation,
) !void {
    var repository_packages: std.ArrayList([]const u8) = .empty;
    defer repository_packages.deinit(context.allocator);
    var local_packages: std.ArrayList([]const u8) = .empty;
    defer local_packages.deinit(context.allocator);
    var downloaded_paths: std.ArrayList([]const u8) = .empty;
    defer {
        for (downloaded_paths.items) |path| {
            std.Io.Dir.cwd().deleteFile(context.io, path) catch {};
            context.allocator.free(path);
        }
        downloaded_paths.deinit(context.allocator);
    }

    for (invocation.positionals) |value| switch (resolvePackageSource(context.io, value)) {
        .repository => |name| try repository_packages.append(context.allocator, name),
        .file => |path| try local_packages.append(context.allocator, path),
        .url => |url| {
            const path = try downloadPackage(context, operation_context, url);
            try downloaded_paths.append(context.allocator, path);
            try local_packages.append(context.allocator, path);
        },
    };

    if (optionEnabled(invocation, "--build-deps") and repository_packages.items.len > 1)
        return error.MultipleDependencyTargets;

    if (repository_packages.items.len > 0)
        try installRepositoryPackages(context, operation_context, invocation, repository_packages.items);
    try installLocalPackages(context, operation_context, invocation, local_packages.items, LocalArchiveInstaller{});
}

/// Arch package archives installed in one ALPM transaction, so a split
/// package's members can satisfy each other's dependencies. Adding them one
/// transaction at a time would fail preparation for a member that depends on
/// a sibling that is not installed yet.
const LocalArchiveInstaller = struct {
    fn install(
        _: LocalArchiveInstaller,
        context: *runtime.RuntimeContext,
        operation_context: *PackageManager.OperationContext,
        invocation: *const parser.Invocation,
        paths: []const []const u8,
    ) !void {
        const manager = try PackageManager.Manager.init(context.allocator, context.environ, .{ .config_path = context.config_path, .use_root = true, .operation_context = operation_context });
        defer manager.deinit();
        manager.setOperationContext(operation_context);
        defer manager.setOperationContext(null);
        try manager.install_local_packages(paths, .{
            .needed = optionEnabled(invocation, "--needed"),
        });
    }
};

fn installRepositoryPackages(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    invocation: *const parser.Invocation,
    package_names: []const []const u8,
) !void {
    const manager = try PackageManager.Manager.init(context.allocator, context.environ, .{ .config_path = context.config_path, .use_root = true, .operation_context = operation_context });
    defer manager.deinit();
    manager.setOperationContext(operation_context);
    defer manager.setOperationContext(null);
    if (restartPolicyOverride(invocation)) |policy| manager.config.restart_policy = policy;

    try installRepositoryPackagesWithManager(context.allocator, invocation, package_names, manager);
}

fn restartPolicyOverride(invocation: *const parser.Invocation) ?PackageManager.Manager.RestartPolicy {
    for (invocation.options) |option| {
        if (!std.mem.eql(u8, option.name, "--restart-services")) continue;
        const enabled = option.value == null or !std.ascii.eqlIgnoreCase(option.value.?, "false");
        return if (enabled) .automatic else .report;
    }
    return null;
}

fn installRepositoryPackagesWithManager(
    allocator: std.mem.Allocator,
    invocation: *const parser.Invocation,
    package_names: []const []const u8,
    manager: anytype,
) !void {
    const names = try sentinelStrings(allocator, package_names);
    defer freeSentinelStrings(allocator, names);
    if (optionEnabled(invocation, "--upgrade")) {
        try manager.sync(false);
        var restart_report = try manager.sync_system_update_with_packages(names, repositoryInstallFlags(invocation));
        defer restart_report.deinit();
        return;
    }
    if (optionEnabled(invocation, "--build-deps")) {
        try manager.install_dependencies_only(
            names[0],
            optionEnabled(invocation, "--make-deps"),
            .{ .needed = optionEnabled(invocation, "--needed") },
        );
        return;
    }
    try manager.install_packages(
        names,
        repositoryInstallFlags(invocation),
    );
}

fn repositoryInstallFlags(invocation: *const parser.Invocation) PackageManager.Manager.TransFlag {
    return .{
        .needed = optionEnabled(invocation, "--needed"),
        .nodeps = optionEnabled(invocation, "--no-deps"),
    };
}

/// Resolves every local target and installs it through `archives_installer`,
/// which receives all Arch package archives in one batch. Binaries packages
/// keep their own per-file installation.
fn installLocalPackages(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    invocation: *const parser.Invocation,
    locations: []const []const u8,
    archives_installer: anytype,
) !void {
    const current_directory = try std.process.currentPathAlloc(context.io, context.allocator);
    defer context.allocator.free(current_directory);
    const inspector: PackageManager.local.Inspector = .{ .allocator = context.allocator, .io = context.io };
    var archive_paths: std.ArrayList([]u8) = .empty;
    defer {
        for (archive_paths.items) |path| context.allocator.free(path);
        archive_paths.deinit(context.allocator);
    }

    for (locations) |location| {
        std.Io.Dir.cwd().access(context.io, location, .{}) catch return error.FileNotFound;
        const absolute_path = try std.fs.path.resolve(context.allocator, &.{ current_directory, location });
        if (try inspector.isArchPackage(absolute_path)) {
            archive_paths.append(context.allocator, absolute_path) catch |err| {
                context.allocator.free(absolute_path);
                return err;
            };
            continue;
        }
        defer context.allocator.free(absolute_path);
        if (try inspector.isBinariesPackage(absolute_path)) {
            var manager = PackageManager.LocalManager.init(context.allocator, context.io, .{});
            defer manager.deinit();
            manager.setOperationContext(operation_context);
            defer manager.setOperationContext(null);
            if (!try manager.installBinariesPackage(absolute_path)) return InstallError.BackendFailed;
            continue;
        }
        return InstallError.UnsupportedLocalPackage;
    }
    if (archive_paths.items.len == 0) return;
    try archives_installer.install(context, operation_context, invocation, archive_paths.items);
}

fn downloadPackage(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    url: []const u8,
) ![]const u8 {
    var random: [8]u8 = undefined;
    context.io.random(&random);
    const suffix = std.fmt.bytesToHex(random, .lower);
    const file_name = urlFileName(url);
    const destination = try std.fmt.allocPrint(
        context.allocator,
        "/tmp/shelly-install-{s}-{s}",
        .{ suffix[0..8], file_name },
    );
    errdefer {
        std.Io.Dir.cwd().deleteFile(context.io, destination) catch {};
        context.allocator.free(destination);
    }

    var downloader = PackageManager.shared.Downloader.init(
        context.allocator,
        context.io,
        PackageManager.shared.downloader.DownloadConfiguration.default(),
    );
    defer downloader.deinit();
    downloader.setOperationContext(operation_context);
    return switch (downloader.downloadToFile(url, destination, true)) {
        .succes, .skipped => destination,
        .failure => InstallError.DownloadFailed,
    };
}

fn runAur(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    invocation: *const parser.Invocation,
) !void {
    var cancellation_watcher: signals.CancellationWatcher = .{};
    if (optionEnabled(invocation, "--isolated"))
        try cancellation_watcher.start(context.io, operation_context);
    defer cancellation_watcher.deinit();
    if (!isAurVersionInstall(invocation) and
        optionEnabled(invocation, "--build-deps") and invocation.positionals.len > 1)
        return error.MultipleDependencyTargets;
    const executable = try std.process.executablePathAlloc(context.io, context.allocator);
    defer context.allocator.free(executable);
    const build_command = std.mem.trimEnd(u8, executable, " (deleted)");
    const aur_base = try aur_url.resolveFor(context, invocation);
    const manager = try PackageManager.AurManager.init(context.allocator, context.environ, .{
        .config_path = context.config_path,
        .aur_git_base_url = aur_base,
        .root = true,
        .needed = optionEnabled(invocation, "--needed"),
        .use_chroot = optionEnabled(invocation, "--chroot"),
        .use_isolated = optionEnabled(invocation, "--isolated"),
        .check = checkOverride(invocation),
        .sign = signOverride(invocation),
        .build_command = build_command,
        .operation_context = operation_context,
    });
    defer manager.deinit();
    manager.setOperationContext(operation_context);
    defer manager.setOperationContext(null);

    if (isAurVersionInstall(invocation)) {
        try manager.installPackageVersion(invocation.positionals[0], invocation.positionals[1]);
    } else if (optionEnabled(invocation, "--build-deps")) {
        try manager.installDependenciesOnly(
            invocation.positionals[0],
            optionEnabled(invocation, "--make-deps"),
        );
    } else {
        try manager.installPackages(invocation.positionals);
    }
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

fn runAppImage(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    invocation: *const parser.Invocation,
) !void {
    if (elevation.isRoot()) {
        const args = try appimageInstallArgs(context.allocator, invocation);
        defer context.allocator.free(args);
        if (try elevation.runAsInvokingUser(context, args)) |exit_code| {
            if (exit_code != 0) return InstallError.BackendFailed;
            return;
        }
        // A direct root invocation has no user to re-launch as. Continue
        // with root's own user-scoped AppImage store in that case.
    }

    const location = invocation.positionals[0];

    // A GitHub repository reference installs the AppImage asset from the
    // repository's latest release; anything else must be a local file.
    var local_path: []const u8 = location;
    var downloaded_path: ?[]const u8 = null;
    var github_repo: ?GithubRepositoryReference = null;
    var installed_asset_name: ?[]const u8 = null;
    errdefer {
        if (downloaded_path) |path| {
            std.Io.Dir.cwd().deleteFile(context.io, path) catch {};
            context.allocator.free(path);
        }
    }
    if (parseGitHubRepositoryReference(location)) |repo| {
        const asset_url = try PackageManager.appimage.UpdateManager.latest_github_release_asset(
            context.allocator,
            context.io,
            repo.owner,
            repo.repo,
        ) orelse return error.GithubNoAppImageAsset;
        defer context.allocator.free(asset_url);

        local_path = try downloadPackage(context, operation_context, asset_url);
        // The shared download helper embeds a random suffix in the temp file
        // name; AppImage installs derive the app name from the file name, so
        // rename the download to the asset's own filename before installing.
        const asset_name = urlFileName(asset_url);
        const renamed_path = try std.fmt.allocPrint(context.allocator, "/tmp/{s}", .{asset_name});
        errdefer context.allocator.free(renamed_path);
        std.Io.Dir.renameAbsolute(local_path, renamed_path, context.io) catch {
            std.Io.Dir.cwd().deleteFile(context.io, local_path) catch {};
            context.allocator.free(local_path);
            return InstallError.DownloadFailed;
        };
        context.allocator.free(local_path);
        local_path = renamed_path;
        downloaded_path = renamed_path;
        github_repo = repo;
        installed_asset_name = asset_name;
    }

    std.Io.Dir.cwd().access(context.io, local_path, .{}) catch return error.FileNotFound;
    if (!PackageManager.AppImageManager.isAppImage(local_path)) return error.NotAnAppImage;

    const configuration = config_manager.Manager.init(context).read() catch
        try config_model.Config.defaults(context.allocator);
    const install_directory = optionValue(invocation, "--install-path") orelse
        stringValue(&configuration, "AppImageInstallPath") orelse
        try xdg.binHome(context);
    const local_db_path = try std.fs.path.join(
        context.allocator,
        &.{ try xdg.configHome(context), "shelly", "appimage-metadata-v2.db" },
    );
    var manager = PackageManager.AppImageManager{
        .allocator = context.allocator,
        .io = context.io,
        .environ = context.environ,
        .install_directory = install_directory,
        .local_db_path = local_db_path,
    };
    defer manager.deinit();
    try manager.setOperationContext(operation_context);
    defer manager.setOperationContext(null) catch {};
    if (!try manager.installAppImage(local_path)) return InstallError.BackendFailed;

    if (downloaded_path) |path| {
        // The temporary download is now part of the AppImage store; local
        // file installs keep the user's own file instead.
        std.Io.Dir.cwd().deleteFile(context.io, path) catch {};
        context.allocator.free(path);
        downloaded_path = null;
    }

    if (github_repo) |repo| {
        // Best effort: record the repository as the app's update source so
        // the update check can follow the project's releases. A failure here
        // does not undo the install; the source can be set manually later.
        recordGithubUpdateSource(
            context,
            &manager,
            operation_context,
            repo,
            installed_asset_name.?,
        ) catch |err| {
            std.log.warn("Could not record GitHub update source: {s}\n", .{@errorName(err)});
        };
    }
}

/// Finds the AppImage store entry matching the file just installed and
/// registers `owner/repo` as its GitHub update source.
fn recordGithubUpdateSource(
    context: *runtime.RuntimeContext,
    manager: *PackageManager.AppImageManager,
    operation_context: *PackageManager.OperationContext,
    repo: GithubRepositoryReference,
    installed_file_name: []const u8,
) !void {
    const apps = try manager.getAppImagesFromLocalDb();
    defer manager.freeAppImages(apps);

    // The database stores absolute paths, so comparing the file name of the
    // store entry with the asset that was just installed is enough and avoids
    // re-resolving the path on disk.
    var selected: ?PackageManager.appimage.AppImage = null;
    for (apps) |app| {
        if (std.mem.eql(u8, std.fs.path.basename(app.path), installed_file_name)) {
            selected = app;
            break;
        }
    }
    const app = selected orelse return error.AppImageStoreEntryNotFound;

    var update_manager = PackageManager.appimage.UpdateManager{
        .allocator = context.allocator,
        .io = context.io,
        .environ = context.environ,
        .install_directory = manager.install_directory,
        .local_db_path = manager.local_db_path,
    };
    defer update_manager.deinit();
    try update_manager.setOperationContext(operation_context);
    const update_info = try std.fmt.allocPrint(
        context.allocator,
        "{s}/{s}",
        .{ repo.owner, repo.repo },
    );
    defer context.allocator.free(update_info);
    const configured = try update_manager.configure_updates(
        update_info,
        app.name,
        PackageManager.appimage.UpdateType.github,
        false,
    );
    if (!configured) return error.AppImageStoreEntryNotFound;
    std.log.info("Recorded GitHub update source {s} for {s}\n", .{ update_info, app.name });
}

const GithubRepositoryReference = struct {
    owner: []const u8,
    repo: []const u8,
};

/// Accepts `https://github.com/owner/repo` (any trailing path segments are
/// ignored), the scheme-less `github.com/owner/repo` form, and the bare
/// `owner/repo` shorthand. Returns null for anything else so local file
/// paths keep their existing handling.
fn parseGitHubRepositoryReference(location: []const u8) ?GithubRepositoryReference {
    var value = std.mem.trim(u8, location, &std.ascii.whitespace);
    value = std.mem.trim(u8, value, "/");

    if (isHttpUrl(value)) {
        const scheme_end = std.mem.indexOfScalarPos(u8, value, 0, ':') orelse return null;
        const separator = value[scheme_end..];
        if (std.mem.startsWith(u8, separator, "://")) {
            value = separator[3..];
        } else {
            return null;
        }
        const host_end = std.mem.indexOfScalar(u8, value, '/') orelse return null;
        if (!std.ascii.eqlIgnoreCase(value[0..host_end], "github.com")) return null;
        value = value[host_end + 1 ..];
    } else if (startsWithIgnoreCase(value, "github.com/")) {
        value = value["github.com/".len..];
    } else if (std.mem.count(u8, value, "/") != 1) {
        // Bare owner/repo shorthand only; anything else is a file path.
        return null;
    }

    const first_slash = std.mem.indexOfScalar(u8, value, '/') orelse return null;
    const owner = value[0..first_slash];
    var repo = value[first_slash + 1 ..];
    if (std.mem.indexOfScalar(u8, repo, '/')) |second_slash| {
        repo = repo[0..second_slash];
    }
    if (repo.len > 4 and std.ascii.eqlIgnoreCase(repo[repo.len - 4 ..], ".git")) {
        repo = repo[0 .. repo.len - 4];
    }

    if (!isGithubNameSegment(owner) or !isGithubNameSegment(repo)) return null;
    return .{ .owner = owner, .repo = repo };
}

fn isHttpUrl(value: []const u8) bool {
    return startsWithIgnoreCase(value, "https://") or
        startsWithIgnoreCase(value, "http://");
}

fn isGithubNameSegment(segment: []const u8) bool {
    if (segment.len == 0) return false;
    for (segment) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.')) return false;
    }
    return true;
}

fn appimageInstallArgs(
    allocator: std.mem.Allocator,
    invocation: *const parser.Invocation,
) ![]const []const u8 {
    var args: std.ArrayList([]const u8) = .empty;
    errdefer args.deinit(allocator);
    try args.appendSlice(allocator, &.{ "install", "appimage" });
    if (invocation.globals.no_confirm)
        try args.append(allocator, "--no-confirm");
    if (invocation.globals.json)
        try args.append(allocator, "--json");
    if (invocation.globals.ui_mode)
        try args.append(allocator, "--ui-mode");
    if (optionValue(invocation, "--install-path")) |install_path|
        try args.appendSlice(allocator, &.{ "--install-path", install_path });
    for (invocation.positionals) |positional| try args.append(allocator, positional);
    return args.toOwnedSlice(allocator);
}

const FlatpakCandidate = struct {
    id: []const u8,
    name: []const u8,
    remote: []const u8,
};

const EolInstallReplacement = struct {
    id: []u8,
    branch: []u8,

    fn deinit(self: *EolInstallReplacement, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.branch);
        self.* = undefined;
    }
};

fn resolveFlatpakEolInstallTarget(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    manager: anytype,
    selected_id: []const u8,
    selected_remote: []const u8,
    requested_branch: []const u8,
    requested_scope: PackageManager.flatpak.Scope,
) !?EolInstallReplacement {
    var remote_ref = manager.get_remote_ref_info_flatpak(
        selected_remote,
        selected_id,
        requested_branch,
        requested_scope,
    ) catch return null;
    defer remote_ref.deinit(context.allocator);

    const marker = remote_ref.eol_rebase orelse {
        if (remote_ref.eol) |reason| {
            const warning = try PackageManager.flatpak.eol.eolOnlyWarning(
                context.allocator,
                selected_id,
                requested_branch,
                reason,
            );
            defer context.allocator.free(warning);
            PackageManager.flatpak.eol.emitStatus(operation_context, .install, .warning, selected_id, warning);
        }
        return null;
    };

    const target = PackageManager.flatpak.eol.parseRebaseTarget(marker, requested_branch) orelse {
        const warning = try PackageManager.flatpak.eol.eolOnlyWarning(
            context.allocator,
            selected_id,
            requested_branch,
            remote_ref.eol,
        );
        defer context.allocator.free(warning);
        PackageManager.flatpak.eol.emitStatus(operation_context, .install, .warning, selected_id, warning);
        return null;
    };

    const owned_id = try context.allocator.dupe(u8, target.id);
    errdefer context.allocator.free(owned_id);
    const owned_branch = try context.allocator.dupe(u8, target.branch);
    errdefer context.allocator.free(owned_branch);

    const notice = try std.fmt.allocPrint(
        context.allocator,
        "{s} is end-of-life; installing replacement {s} instead.",
        .{ selected_id, target.id },
    );
    defer context.allocator.free(notice);
    PackageManager.flatpak.eol.emitStatus(operation_context, .install, .information, selected_id, notice);

    return .{ .id = owned_id, .branch = owned_branch };
}

fn runFlatpak(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    invocation: *const parser.Invocation,
) !void {
    const requested_scope: PackageManager.flatpak.Scope =
        if (optionEnabled(invocation, "--user")) .user else .system;
    const requested_id = invocation.positionals[0];
    var selected_id: []const u8 = requested_id;
    var selected_remote: []const u8 = optionValue(invocation, "--remote") orelse "";
    var owned_remote: ?[]const u8 = null;
    defer if (owned_remote) |remote| context.allocator.free(remote);

    var catalogs: ?[]PackageManager.flatpak.AppstreamCatalog = null;
    defer if (catalogs) |values|
        PackageManager.flatpak.AppstreamCatalog.deinitSlice(context.allocator, values);
    if (selected_remote.len == 0 and std.mem.indexOfScalar(u8, requested_id, '.') == null) {
        var appstreams = PackageManager.flatpak.AppstreamManager.init(context.allocator, context.io);
        appstreams.setOperationContext(operation_context);
        catalogs = appstreams.getAllRemoteCatalogs(null) catch null;
        var candidates: std.ArrayList(FlatpakCandidate) = .empty;
        defer candidates.deinit(context.allocator);
        for (catalogs orelse &.{}) |catalog| {
            if (catalog.scope != requested_scope) continue;
            for (catalog.apps) |application| {
                const partial = containsIgnoreCase(application.id, requested_id) or
                    containsIgnoreCase(application.name, requested_id);
                if (!partial) continue;
                try candidates.append(context.allocator, .{
                    .id = application.id,
                    .name = application.name,
                    .remote = catalog.remote_name,
                });
            }
        }
        if (candidates.items.len > 0) {
            const selected = try selectFlatpakCandidate(context, operation_context, candidates.items);
            selected_id = selected.id;
            selected_remote = selected.remote;
        }
    }
    if (selected_remote.len == 0) {
        owned_remote = try firstFlatpakRemote(context, operation_context, requested_scope);
        selected_remote = owned_remote orelse "";
    }
    if (selected_remote.len == 0) return InstallError.NoFlatpakRemote;

    const requested_branch = optionValue(invocation, "--branch") orelse "";

    var manager = PackageManager.FlatpakManager{ .allocator = context.allocator, .io = context.io };
    defer manager.deinit();
    try manager.setOperationContext(operation_context);
    defer manager.setOperationContext(null) catch {};

    var eol_replacement: ?EolInstallReplacement = null;
    if (!optionEnabled(invocation, "--runtime")) {
        eol_replacement = resolveFlatpakEolInstallTarget(
            context,
            operation_context,
            manager,
            selected_id,
            selected_remote,
            requested_branch,
            requested_scope,
        ) catch null;
    }
    defer if (eol_replacement) |*replacement| replacement.deinit(context.allocator);

    const install_id = if (eol_replacement) |replacement| replacement.id else selected_id;
    const install_branch = if (eol_replacement) |replacement| replacement.branch else requested_branch;

    const id_z = try context.allocator.dupeSentinel(u8, install_id, 0);
    defer context.allocator.free(id_z);
    const remote_z = try context.allocator.dupeSentinel(u8, selected_remote, 0);
    defer context.allocator.free(remote_z);
    const branch_z = try context.allocator.dupeSentinel(u8, install_branch, 0);
    defer context.allocator.free(branch_z);
    if (!try manager.install_flatpak(
        id_z,
        remote_z,
        requested_scope,
        branch_z,
        optionEnabled(invocation, "--runtime"),
    )) return InstallError.BackendFailed;
}

fn runFlatpakRepair(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    invocation: *const parser.Invocation,
) !void {
    var manager = PackageManager.FlatpakManager{ .allocator = context.allocator, .io = context.io };
    defer manager.deinit();
    try manager.setOperationContext(operation_context);
    defer manager.setOperationContext(null) catch {};
    if (!try manager.repair_installed_flatpak(invocation.positionals[0]))
        return InstallError.BackendFailed;
}

fn repairTargetRequiresElevation(context: *runtime.RuntimeContext, target: []const u8) !bool {
    var manager = PackageManager.FlatpakManager{ .allocator = context.allocator, .io = context.io };
    defer manager.deinit();
    var application = (try manager.find_installed_flatpak(target)) orelse return false;
    defer application.deinit(context.allocator);
    return repairScopeRequiresElevation(application.scope, elevation.isRoot());
}

fn repairScopeRequiresElevation(
    scope: PackageManager.flatpak.Scope,
    running_as_root: bool,
) bool {
    return !running_as_root and scope == .system;
}

const FlatpakFileKind = enum {
    ref_file,
    bundle,
};

fn runFlatpakFile(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    invocation: *const parser.Invocation,
    kind: FlatpakFileKind,
) !void {
    const location = invocation.positionals[0];
    std.Io.Dir.cwd().access(context.io, location, .{}) catch return error.FileNotFound;
    const current_directory = try std.process.currentPathAlloc(context.io, context.allocator);
    defer context.allocator.free(current_directory);
    const absolute_path = try std.fs.path.resolve(context.allocator, &.{ current_directory, location });
    defer context.allocator.free(absolute_path);
    const path_z = try context.allocator.dupeSentinel(u8, absolute_path, 0);
    defer context.allocator.free(path_z);

    var manager = PackageManager.FlatpakManager{ .allocator = context.allocator, .io = context.io };
    defer manager.deinit();
    try manager.setOperationContext(operation_context);
    defer manager.setOperationContext(null) catch {};
    const installed = switch (kind) {
        .ref_file => try manager.install_from_ref_flatpak(path_z, flatpakFileScope(invocation)),
        .bundle => try manager.install_from_bundle_flatpak(path_z, flatpakFileScope(invocation)),
    };
    if (!installed) return InstallError.BackendFailed;
}

fn flatpakFileScope(invocation: *const parser.Invocation) PackageManager.flatpak.Scope {
    return if (optionEnabled(invocation, "--user")) .user else .system;
}

fn flatpakFileKind(invocation: *const parser.Invocation) ?FlatpakFileKind {
    if (!std.mem.eql(u8, invocation.command.path, flatpak_command_path)) return null;
    if (optionEnabled(invocation, "--ref-file")) return .ref_file;
    if (optionEnabled(invocation, "--bundle")) return .bundle;
    return null;
}

fn firstFlatpakRemote(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    requested_scope: PackageManager.flatpak.Scope,
) !?[]const u8 {
    var manager = PackageManager.flatpak.RemoteManager{ .allocator = context.allocator, .io = context.io };
    manager.setOperationContext(operation_context);
    const remotes = try manager.listRemotesWithDetails();
    defer PackageManager.flatpak.Remote.deinitSlice(
        context.allocator,
        remotes,
    );
    for (remotes) |remote| {
        if (remote.scope != requested_scope or remote.disabled) continue;
        const name = remote.name;
        if (name.len > 0) return try context.allocator.dupe(u8, name);
    }
    return null;
}

fn selectFlatpakCandidate(
    context: *runtime.RuntimeContext,
    operation_context: *PackageManager.OperationContext,
    candidates: []const FlatpakCandidate,
) !FlatpakCandidate {
    if (candidates.len == 1) return candidates[0];
    const options = try context.allocator.alloc(PackageManager.OperationQuestionOption, candidates.len);
    defer context.allocator.free(options);
    const labels = try context.allocator.alloc([]const u8, candidates.len);
    var initialized_labels: usize = 0;
    defer {
        for (labels[0..initialized_labels]) |label| context.allocator.free(label);
        context.allocator.free(labels);
    }
    for (candidates, options, labels) |candidate, *option, *label| {
        label.* = try std.fmt.allocPrint(context.allocator, "{s} ({s}) [{s}]", .{
            candidate.name,
            candidate.id,
            candidate.remote,
        });
        initialized_labels += 1;
        option.* = .{ .id = candidate.id, .label = label.* };
    }
    var operation = operation_context.begin(.{
        .backend = .flatpak,
        .kind = .search,
        .subject = candidates[0].id,
    });
    defer operation.finish(.success);
    var response = try operation.ask(.{
        .kind = .select_one,
        .prompt = "Select a package to install:",
        .options = options,
        .default_response = .{ .choice = 0 },
    });
    defer response.deinit(context.allocator);
    const index = switch (response.response) {
        .choice => |value| value,
        else => 0,
    };
    return candidates[if (index < candidates.len) index else 0];
}

fn reportValidationFailure(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
    message: []const u8,
) !u8 {
    if (invocation.globals.ui_mode) {
        try output.writeErrorFrame(context, message);
    } else {
        try output.writeFailure(context, message);
    }
    try ui_operation.flush(context);
    return 1;
}

fn openingMessage(allocator: std.mem.Allocator, invocation: *const parser.Invocation) ![]const u8 {
    if (std.mem.eql(u8, invocation.command.path, standard_command_path) or
        std.mem.eql(u8, invocation.command.path, aur_command_path))
    {
        if (isAurVersionInstall(invocation))
            return std.fmt.allocPrint(
                allocator,
                "Installing AUR package {s} at commit {s}",
                .{ invocation.positionals[0], invocation.positionals[1] },
            );
        const names = try format.joined(allocator, invocation.positionals);
        defer allocator.free(names);
        if (std.mem.eql(u8, invocation.command.path, standard_command_path))
            return std.fmt.allocPrint(allocator, "Installing packages: {s}", .{names});
        return std.fmt.allocPrint(allocator, "Installing AUR packages: {s}", .{names});
    }
    if (std.mem.eql(u8, invocation.command.path, appimage_command_path))
        return std.fmt.allocPrint(allocator, "Installing AppImage: {s}", .{invocation.positionals[0]});
    if (isFlatpakRepair(invocation))
        return std.fmt.allocPrint(allocator, "Repairing Flatpak: {s}...", .{invocation.positionals[0]});
    if (flatpakFileKind(invocation)) |kind| return switch (kind) {
        .ref_file => std.fmt.allocPrint(
            allocator,
            "Installing Flatpak ref file: {s}",
            .{invocation.positionals[0]},
        ),
        .bundle => std.fmt.allocPrint(
            allocator,
            "Installing Flatpak bundle: {s}",
            .{invocation.positionals[0]},
        ),
    };
    return std.fmt.allocPrint(allocator, "Installing Flatpak: {s}", .{invocation.positionals[0]});
}

fn successMessage(invocation: *const parser.Invocation) []const u8 {
    if (std.mem.eql(u8, invocation.command.path, standard_command_path))
        return "Packages installed successfully!";
    if (std.mem.eql(u8, invocation.command.path, aur_command_path))
        return if (optionEnabled(invocation, "--build-deps"))
            "Dependencies installed successfully!"
        else
            "Installation complete.";
    if (std.mem.eql(u8, invocation.command.path, appimage_command_path))
        return "Successfully installed appimage.";
    if (isFlatpakRepair(invocation)) return "Flatpak repaired successfully!";
    return "Flatpak install complete.";
}

fn failureMessage(invocation: *const parser.Invocation) []const u8 {
    if (std.mem.eql(u8, invocation.command.path, aur_command_path) and
        optionEnabled(invocation, "--build-deps")) return "Could not install the dependencies for the requested package.";
    if (isFlatpakRepair(invocation)) return "Could not repair the Flatpak installation.";
    return "Could not install the selected packages.";
}

fn classifyPackageSource(value: []const u8) PackageSource {
    if (isUrl(value)) return .{ .url = value };
    if (isRepositoryQualifiedName(value)) return .{ .repository = value };
    if (std.mem.indexOfScalar(u8, value, '/') != null or
        std.mem.indexOfScalar(u8, value, '\\') != null or
        std.mem.startsWith(u8, value, "~") or
        std.fs.path.isAbsolute(value) or
        PackageManager.local.file_inspector.isSupportedArchive(value)) return .{ .file = value };
    return .{ .repository = value };
}

/// a `dir/name` that is a regular file on disk is a file, not `repo/name`.
fn resolvePackageSource(io: std.Io, value: []const u8) PackageSource {
    const source = classifyPackageSource(value);
    if (source == .repository and std.mem.indexOfScalar(u8, value, '/') != null) {
        const stat = std.Io.Dir.cwd().statFile(io, value, .{}) catch return source;
        if (stat.kind == .file) return .{ .file = value };
    }
    return source;
}

fn isUrl(value: []const u8) bool {
    return startsWithIgnoreCase(value, "http://") or
        startsWithIgnoreCase(value, "https://") or
        startsWithIgnoreCase(value, "ftp://");
}

fn isRepositoryQualifiedName(value: []const u8) bool {
    if (value.len == 0 or value[0] == '~' or std.fs.path.isAbsolute(value)) return false;
    const slash = std.mem.indexOfScalar(u8, value, '/') orelse return false;
    if (slash == 0 or slash + 1 >= value.len or std.mem.indexOfScalarPos(u8, value, slash + 1, '/') != null)
        return false;
    // names may contain dots (python-zope.interface), so only archive names are files.
    const name = value[slash + 1 ..];
    if (containsIgnoreCase(name, ".pkg.tar") or
        PackageManager.local.file_inspector.isSupportedArchive(name)) return false;
    for (value) |character| {
        if (character == '/') continue;
        if (!std.ascii.isAlphanumeric(character) and
            character != '-' and character != '_' and character != '.' and
            character != '+' and character != '@') return false;
    }
    return true;
}

fn urlFileName(url: []const u8) []const u8 {
    const end = std.mem.indexOfAny(u8, url, "?#") orelse url.len;
    const path = url[0..end];
    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
    const name = if (slash) |index| path[index + 1 ..] else path;
    return if (name.len == 0) "package-download" else name;
}

fn startsWithIgnoreCase(value: []const u8, prefix: []const u8) bool {
    return value.len >= prefix.len and std.ascii.eqlIgnoreCase(value[0..prefix.len], prefix);
}

fn containsIgnoreCase(value: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > value.len) return false;
    for (0..value.len - needle.len + 1) |index| {
        if (std.ascii.eqlIgnoreCase(value[index .. index + needle.len], needle)) return true;
    }
    return false;
}

fn sentinelStrings(allocator: std.mem.Allocator, values: []const []const u8) ![][:0]const u8 {
    const result = try allocator.alloc([:0]const u8, values.len);
    var initialized: usize = 0;
    errdefer {
        for (result[0..initialized]) |value| allocator.free(value);
        allocator.free(result);
    }
    for (values, result) |value, *destination| {
        destination.* = try allocator.dupeSentinel(u8, value, 0);
        initialized += 1;
    }
    return result;
}

fn freeSentinelStrings(allocator: std.mem.Allocator, values: [][:0]const u8) void {
    for (values) |value| allocator.free(value);
    allocator.free(values);
}

fn optionEnabled(invocation: *const parser.Invocation, name: []const u8) bool {
    for (invocation.options) |option| {
        if (!std.mem.eql(u8, option.name, name)) continue;
        const value = option.value orelse return true;
        return !std.ascii.eqlIgnoreCase(value, "false");
    }
    return false;
}

fn optionValue(invocation: *const parser.Invocation, name: []const u8) ?[]const u8 {
    for (invocation.options) |option| {
        if (std.mem.eql(u8, option.name, name)) return option.value;
    }
    return null;
}

fn isAurVersionInstall(invocation: *const parser.Invocation) bool {
    return std.mem.eql(u8, invocation.command.path, aur_command_path) and
        optionEnabled(invocation, "--version");
}

fn stringValue(configuration: *const config_model.Config, key: []const u8) ?[]const u8 {
    const value = configuration.values.get(key) orelse return null;
    if (value != .string or value.string.len == 0) return null;
    return value.string;
}

fn isInstallPath(path: []const u8) bool {
    return std.mem.eql(u8, path, standard_command_path) or
        std.mem.eql(u8, path, appimage_command_path) or
        std.mem.eql(u8, path, aur_command_path) or
        std.mem.eql(u8, path, flatpak_command_path);
}

fn needsPackages(invocation: *const parser.Invocation) bool {
    return std.mem.eql(u8, invocation.command.path, standard_command_path) or
        std.mem.eql(u8, invocation.command.path, aur_command_path);
}

fn dependencyTargetCount(io: std.Io, invocation: *const parser.Invocation) usize {
    if (std.mem.eql(u8, invocation.command.path, aur_command_path))
        return invocation.positionals.len;
    if (!std.mem.eql(u8, invocation.command.path, standard_command_path)) return 0;
    var count: usize = 0;
    for (invocation.positionals) |value| switch (resolvePackageSource(io, value)) {
        .repository => count += 1,
        .file, .url => {},
    };
    return count;
}

fn needsElevation(invocation: *const parser.Invocation) bool {
    return std.mem.eql(u8, invocation.command.path, standard_command_path) or
        std.mem.eql(u8, invocation.command.path, aur_command_path) or
        (std.mem.eql(u8, invocation.command.path, flatpak_command_path) and
            !isFlatpakRepair(invocation) and
            !optionEnabled(invocation, "--user"));
}

fn isFlatpakRepair(invocation: *const parser.Invocation) bool {
    return std.mem.eql(u8, invocation.command.path, flatpak_command_path) and
        optionEnabled(invocation, "--repair");
}

test "Flatpak repair is an install modifier with f shortcode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const manifest = try spec.Manifest.load(arena.allocator());

    var outcome = try parser.parse(
        arena.allocator(),
        &manifest,
        &.{ "install", "flatpak", "--repair", "org.example.App" },
    );
    try std.testing.expect(outcome == .dispatch);
    try std.testing.expect(isFlatpakRepair(&outcome.dispatch));
    try std.testing.expect(!needsElevation(&outcome.dispatch));

    const translated = try @import("../cli/shortcodes.zig").translate(
        arena.allocator(),
        &manifest,
        &.{ "-Iff", "org.example.App" },
    );
    outcome = try parser.parse(arena.allocator(), &manifest, translated.arguments().?);
    try std.testing.expect(outcome == .dispatch);
    try std.testing.expect(isFlatpakRepair(&outcome.dispatch));
    try std.testing.expectEqualStrings("org.example.App", outcome.dispatch.positionals[0]);
}

test "Flatpak repair rejects install source modifiers" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const outcome = try parser.parse(
        tc.arena.allocator(),
        &manifest,
        &.{ "install", "flatpak", "--repair", "--remote", "flathub", "org.example.App" },
    );
    try std.testing.expectEqual(@as(?u8, 1), try dispatch(&tc.context, &outcome.dispatch));
    try std.testing.expect(std.mem.indexOf(
        u8,
        tc.stdout.writer.buffered(),
        "Cannot combine --repair with",
    ) != null);
}

test "Flatpak repair lifecycle and elevation follow the installed scope" {
    try std.testing.expect(repairScopeRequiresElevation(.system, false));
    try std.testing.expect(!repairScopeRequiresElevation(.user, false));
    try std.testing.expect(!repairScopeRequiresElevation(.system, true));

    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const outcome = try parser.parse(
        tc.arena.allocator(),
        &manifest,
        &.{ "install", "flatpak", "--repair", "org.example.App" },
    );
    const Capture = struct {
        called: bool = false,

        pub fn run(
            self: *@This(),
            _: *runtime.RuntimeContext,
            _: *PackageManager.OperationContext,
            invocation: *const parser.Invocation,
        ) !void {
            self.called = true;
            try std.testing.expect(isFlatpakRepair(invocation));
        }
    };
    var capture: Capture = .{};
    try std.testing.expectEqual(@as(u8, 0), try executeWithRunner(&tc.context, &outcome.dispatch, &capture));
    try std.testing.expect(capture.called);
    try std.testing.expect(std.mem.indexOf(
        u8,
        tc.stdout.writer.buffered(),
        "Repairing Flatpak: org.example.App",
    ) != null);
}

test "Flatpak file install modifiers use the shared command and scope" {
    try std.testing.expect(isInstallPath(flatpak_command_path));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const manifest = try spec.Manifest.load(arena.allocator());

    var outcome = try parser.parse(
        arena.allocator(),
        &manifest,
        &.{ "install", "flatpak", "--ref-file", "/tmp/demo.flatpakref" },
    );
    try std.testing.expect(flatpakFileKind(&outcome.dispatch) == .ref_file);
    try std.testing.expect(flatpakFileScope(&outcome.dispatch) == .system);
    try std.testing.expect(needsElevation(&outcome.dispatch));
    try std.testing.expectEqualStrings("/tmp/demo.flatpakref", outcome.dispatch.positionals[0]);

    outcome = try parser.parse(
        arena.allocator(),
        &manifest,
        &.{ "install", "flatpak", "--ref-file", "--user", "demo.flatpakref" },
    );
    try std.testing.expect(flatpakFileKind(&outcome.dispatch) == .ref_file);
    try std.testing.expect(flatpakFileScope(&outcome.dispatch) == .user);
    try std.testing.expect(!needsElevation(&outcome.dispatch));

    outcome = try parser.parse(
        arena.allocator(),
        &manifest,
        &.{ "install", "flatpak", "--bundle", "demo.flatpak" },
    );
    try std.testing.expect(flatpakFileKind(&outcome.dispatch) == .bundle);
    try std.testing.expect(flatpakFileScope(&outcome.dispatch) == .system);
    try std.testing.expect(needsElevation(&outcome.dispatch));

    const old_ref = try parser.parse(
        arena.allocator(),
        &manifest,
        &.{ "install-ref-file", "flatpak", "demo.flatpakref" },
    );
    try std.testing.expect(old_ref == .dispatch);
    try std.testing.expectEqualStrings("shelly", old_ref.dispatch.command.path);
    const old_bundle = try parser.parse(
        arena.allocator(),
        &manifest,
        &.{ "install-bundle", "flatpak", "demo.flatpak" },
    );
    try std.testing.expect(old_bundle == .dispatch);
    try std.testing.expectEqualStrings("shelly", old_bundle.dispatch.command.path);
}

test "Flatpak file install modifiers reject conflicting modes and repository options" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());

    var outcome = try parser.parse(
        tc.arena.allocator(),
        &manifest,
        &.{ "install", "flatpak", "--ref-file", "--bundle", "demo.flatpak" },
    );
    try std.testing.expectEqual(@as(?u8, 1), try dispatch(&tc.context, &outcome.dispatch));
    try std.testing.expect(std.mem.indexOf(
        u8,
        tc.stdout.writer.buffered(),
        "Choose exactly one of --ref-file or --bundle.",
    ) != null);

    tc.stdout.writer.end = 0;
    outcome = try parser.parse(
        tc.arena.allocator(),
        &manifest,
        &.{ "install", "flatpak", "--ref-file", "--remote", "flathub", "demo.flatpakref" },
    );
    try std.testing.expectEqual(@as(?u8, 1), try dispatch(&tc.context, &outcome.dispatch));
    try std.testing.expect(std.mem.indexOf(
        u8,
        tc.stdout.writer.buffered(),
        "Cannot combine --ref-file or --bundle with --remote, --branch, or --runtime.",
    ) != null);
}

test "standard install needed flag works before and after targets and preserves other flags" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const shortcodes = @import("../cli/shortcodes.zig");
    const cases = [_]struct {
        args: []const []const u8,
        names: []const []const u8 = &.{"zed"},
        needed: bool = true,
        nodeps: bool = false,
        no_confirm: bool = false,
    }{
        .{ .args = &.{ "-Is", "--needed", "zed" } },
        .{ .args = &.{ "-Is", "zed", "--needed" } },
        .{ .args = &.{ "-Is", "zed", "git", "--needed" }, .names = &.{ "zed", "git" } },
        .{ .args = &.{ "-Is", "zed", "--needed", "git" }, .names = &.{ "zed", "git" } },
        .{ .args = &.{ "-Is", "--needed", "-n", "zed", "--no-deps" }, .nodeps = true, .no_confirm = true },
        .{ .args = &.{ "-Is", "zed", "--no-deps", "--needed", "-n" }, .nodeps = true, .no_confirm = true },
        .{ .args = &.{ "install", "standard", "zed", "--needed" } },
        .{ .args = &.{ "-Is", "demo.pkg.tar.zst", "--needed" }, .names = &.{"demo.pkg.tar.zst"} },
        .{ .args = &.{ "-Is", "zed" }, .needed = false },
        .{ .args = &.{ "-Is", "zed", "-n", "--no-deps" }, .needed = false, .nodeps = true, .no_confirm = true },
    };
    for (cases) |case| {
        const translation = try shortcodes.translate(tc.arena.allocator(), &manifest, case.args);
        const outcome = try parser.parse(tc.arena.allocator(), &manifest, translation.arguments().?);
        const invocation = outcome.dispatch;
        try std.testing.expectEqualStrings(standard_command_path, invocation.command.path);
        try std.testing.expectEqual(case.names.len, invocation.positionals.len);
        for (case.names, invocation.positionals) |expected, actual|
            try std.testing.expectEqualStrings(expected, actual);
        const flags = repositoryInstallFlags(&invocation);
        try std.testing.expectEqual(case.needed, flags.needed);
        try std.testing.expectEqual(case.nodeps, flags.nodeps);
        try std.testing.expectEqual(case.no_confirm, invocation.globals.no_confirm);
    }
}

test "AUR isolated flag survives shortcode parsing and elevation arguments" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const shortcodes = @import("../cli/shortcodes.zig");
    for ([_][]const []const u8{
        &.{ "-Ia", "--isolated", "demo", "--needed" },
        &.{ "install", "aur", "demo", "--isolated", "--check", "--nosign" },
        &.{ "-Iav", "demo", "deadbeef", "--isolated" },
    }) |args| {
        const translation = try shortcodes.translate(tc.arena.allocator(), &manifest, args);
        const parsed = try parser.parse(tc.arena.allocator(), &manifest, translation.arguments().?);
        try std.testing.expectEqualStrings(aur_command_path, parsed.dispatch.command.path);
        try std.testing.expect(optionEnabled(&parsed.dispatch, "--isolated"));
        const elevated_args = try aur_url.argumentsWithEffectiveBase(&tc.context, &parsed.dispatch);
        const elevated = try parser.parse(tc.arena.allocator(), &manifest, elevated_args);
        try std.testing.expect(optionEnabled(&elevated.dispatch, "--isolated"));
        try std.testing.expectEqual(parsed.dispatch.positionals.len, elevated.dispatch.positionals.len);
        for (parsed.dispatch.positionals, elevated.dispatch.positionals) |expected, actual|
            try std.testing.expectEqualStrings(expected, actual);
    }
}

test "AUR isolated conflicts fail before elevation or package operations" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    for ([_][]const u8{ "--chroot", "--build-deps", "--make-deps", "--sign" }) |conflict| {
        const parsed = try parser.parse(tc.arena.allocator(), &manifest, &.{ "install", "aur", "demo", "--isolated", conflict });
        try std.testing.expectEqual(@as(?u8, 1), try dispatch(&tc.context, &parsed.dispatch));
    }
}

test "AUR needed flag survives shortcode parsing and elevation arguments" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const shortcodes = @import("../cli/shortcodes.zig");
    const cases = [_][]const []const u8{
        &.{ "-Ia", "--needed", "demo" },
        &.{ "-Ia", "demo", "--needed" },
        &.{ "-Ia", "demo", "--needed", "other", "-n" },
        &.{ "install", "aur", "demo", "--needed", "--chroot", "--check", "--nosign" },
        &.{ "-Iav", "demo", "deadbeef", "--needed" },
        &.{ "-Iab", "demo", "--needed", "--make-deps" },
        &.{ "-Ia", "demo" },
    };
    for (cases, 0..) |args, index| {
        const translation = try shortcodes.translate(tc.arena.allocator(), &manifest, args);
        const parsed = try parser.parse(tc.arena.allocator(), &manifest, translation.arguments().?);
        try std.testing.expect(parsed == .dispatch);
        const invocation = &parsed.dispatch;
        try std.testing.expectEqual(index != cases.len - 1, optionEnabled(invocation, "--needed"));
        const arguments = try aur_url.argumentsWithEffectiveBase(&tc.context, invocation);
        defer tc.context.allocator.free(arguments);
        const elevated = try parser.parse(tc.arena.allocator(), &manifest, arguments);
        try std.testing.expect(elevated == .dispatch);
        try std.testing.expectEqualStrings(aur_command_path, elevated.dispatch.command.path);
        try std.testing.expectEqual(optionEnabled(invocation, "--needed"), optionEnabled(&elevated.dispatch, "--needed"));
        try std.testing.expectEqual(invocation.globals.no_confirm, elevated.dispatch.globals.no_confirm);
        try std.testing.expectEqual(invocation.positionals.len, elevated.dispatch.positionals.len);
        for (invocation.positionals, elevated.dispatch.positionals) |expected, actual|
            try std.testing.expectEqualStrings(expected, actual);
        for ([_][]const u8{ "--chroot", "--check", "--nosign", "--version", "--build-deps", "--make-deps" }) |flag|
            try std.testing.expectEqual(optionEnabled(invocation, flag), optionEnabled(&elevated.dispatch, flag));
    }
}

test "install routes every action-first backend and forwards type-specific options" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const Capture = struct {
        calls: usize = 0,
        paths: [6][]const u8 = undefined,

        pub fn run(
            self: *@This(),
            _: *runtime.RuntimeContext,
            _: *PackageManager.OperationContext,
            invocation: *const parser.Invocation,
        ) !void {
            self.paths[self.calls] = invocation.command.path;
            self.calls += 1;
            if (std.mem.eql(u8, invocation.command.path, standard_command_path))
                try std.testing.expect(optionEnabled(invocation, "--no-deps"));
            if (std.mem.eql(u8, invocation.command.path, aur_command_path))
                try std.testing.expect(optionEnabled(invocation, "--chroot"));
            if (std.mem.eql(u8, invocation.command.path, flatpak_command_path)) {
                if (flatpakFileKind(invocation)) |kind| {
                    if (kind == .ref_file)
                        try std.testing.expect(flatpakFileScope(invocation) == .user)
                    else
                        try std.testing.expect(flatpakFileScope(invocation) == .system);
                } else {
                    try std.testing.expectEqualStrings("flathub-beta", optionValue(invocation, "--remote").?);
                    try std.testing.expectEqualStrings("beta", optionValue(invocation, "--branch").?);
                }
            }
        }
    };
    var capture: Capture = .{};
    const arguments = [_][]const []const u8{
        &.{ "install", "standard", "--no-deps", "demo" },
        &.{ "install", "appimage", "demo.AppImage" },
        &.{ "install", "aur", "--chroot", "demo-git" },
        &.{ "install", "flatpak", "--user", "--remote", "flathub-beta", "--branch", "beta", "org.demo.App" },
        &.{ "install", "flatpak", "--ref-file", "--user", "demo.flatpakref" },
        &.{ "install", "flatpak", "--bundle", "demo.flatpak" },
    };
    for (arguments) |argv| {
        const outcome = try parser.parse(tc.arena.allocator(), &manifest, argv);
        const invocation = outcome.dispatch;
        try std.testing.expectEqual(@as(u8, 0), try executeWithRunner(&tc.context, &invocation, &capture));
    }
    try std.testing.expectEqual(@as(usize, 6), capture.calls);
    try std.testing.expectEqualStrings(standard_command_path, capture.paths[0]);
    try std.testing.expectEqualStrings(appimage_command_path, capture.paths[1]);
    try std.testing.expectEqualStrings(aur_command_path, capture.paths[2]);
    try std.testing.expectEqualStrings(flatpak_command_path, capture.paths[3]);
    try std.testing.expectEqualStrings(flatpak_command_path, capture.paths[4]);
    try std.testing.expectEqualStrings(flatpak_command_path, capture.paths[5]);
}

test "AUR version install uses exact package and commit through the shared lifecycle" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{
        "install",
        "aur",
        "--version",
        "--check",
        "demo-git",
        "deadbeef",
    });
    try std.testing.expect(outcome == .dispatch);
    try std.testing.expect(isAurVersionInstall(&outcome.dispatch));

    const Capture = struct {
        pub fn run(
            _: @This(),
            _: *runtime.RuntimeContext,
            _: *PackageManager.OperationContext,
            invocation: *const parser.Invocation,
        ) !void {
            try std.testing.expect(isAurVersionInstall(invocation));
            try std.testing.expect(optionEnabled(invocation, "--check"));
            try std.testing.expectEqualStrings("demo-git", invocation.positionals[0]);
            try std.testing.expectEqualStrings("deadbeef", invocation.positionals[1]);
        }
    };
    try std.testing.expectEqual(
        @as(u8, 0),
        try executeWithRunner(&tc.context, &outcome.dispatch, Capture{}),
    );
    const rendered = tc.stdout.writer.buffered();
    try std.testing.expect(std.mem.indexOf(
        u8,
        rendered,
        "Installing AUR package demo-git at commit deadbeef",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, ":: Transaction complete.") != null);
}

test "AUR version install validates package commit and incompatible dependency mode" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());

    var outcome = try parser.parse(
        tc.arena.allocator(),
        &manifest,
        &.{ "install", "aur", "--version", "demo-git" },
    );
    try std.testing.expectEqual(@as(?u8, 1), try dispatch(&tc.context, &outcome.dispatch));
    try std.testing.expect(std.mem.indexOf(u8, tc.stdout.writer.buffered(), "Specify the AUR Git commit to install with --version.") != null);

    tc.stdout.writer.end = 0;
    outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{
        "install",
        "aur",
        "--version",
        "--build-deps",
        "demo-git",
        "deadbeef",
    });
    try std.testing.expectEqual(@as(?u8, 1), try dispatch(&tc.context, &outcome.dispatch));
    try std.testing.expect(std.mem.indexOf(
        u8,
        tc.stdout.writer.buffered(),
        "Cannot combine --version with dependency-only installation options.",
    ) != null);
}

test "install uses the shared non-UI and UI transaction lifecycles" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const Success = struct {
        pub fn run(_: @This(), _: *runtime.RuntimeContext, operation_context: *PackageManager.OperationContext, invocation: *const parser.Invocation) !void {
            if (!invocation.globals.ui_mode) return;
            var operation = operation_context.begin(.{
                .backend = .aur,
                .kind = .build,
                .subject = "demo",
            });
            defer operation.finish(.success);
            operation.progress(.{ .percentage = 42, .native_code = 200 });
        }
    };

    var outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{ "install", "standard", "demo" });
    try std.testing.expectEqual(@as(u8, 0), try executeWithRunner(&tc.context, &outcome.dispatch, Success{}));
    try std.testing.expect(std.mem.indexOf(u8, tc.stdout.writer.buffered(), ":: Installing packages: demo") != null);
    try std.testing.expect(std.mem.indexOf(u8, tc.stdout.writer.buffered(), ":: Transaction complete.") != null);

    tc.stdout.writer.end = 0;
    outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{ "install", "aur", "--ui-mode", "demo" });
    try std.testing.expectEqual(@as(u8, 0), try executeWithRunner(&tc.context, &outcome.dispatch, Success{}));
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, tc.stdout.writer.buffered(), "[JSON]"));
}

test "standard install upgrade requires confirmation unless disabled" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    var declined_input = std.Io.Reader.fixed("n\n");
    tc.context.stdin = &declined_input;
    const Capture = struct {
        called: bool = false,

        pub fn run(
            self: *@This(),
            _: *runtime.RuntimeContext,
            _: *PackageManager.OperationContext,
            _: *const parser.Invocation,
        ) !void {
            self.called = true;
        }
    };
    var capture: Capture = .{};
    const updates = [_]list_updates.StandardUpdate{.{
        .name = "linux",
        .current_version = "6.12.1-1",
        .new_version = "6.12.2-1",
        .download_size = 1024,
        .size_difference = 256,
        .description = "",
        .url = "",
        .repository = "core",
        .installed_size = 4096,
        .depends = &.{},
        .optional_depends = &.{},
        .licenses = &.{},
        .provides = &.{},
        .conflicts = &.{},
        .groups = &.{},
    }};

    var outcome = try parser.parse(
        tc.arena.allocator(),
        &manifest,
        &.{ "install", "standard", "--upgrade", "demo" },
    );
    try std.testing.expect(requestsStandardUpgrade(std.testing.io, &outcome.dispatch));
    try std.testing.expect(!try confirmStandardUpgradeWithUpdates(&tc.context, &updates, &.{"extra-testing/filezilla"}));
    try std.testing.expect(!capture.called);
    try std.testing.expect(std.mem.indexOf(u8, tc.stdout.writer.buffered(), "extra-testing/filezilla") != null);
    try std.testing.expect(std.mem.indexOf(u8, tc.stdout.writer.buffered(), "in one transaction") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        tc.stdout.writer.buffered(),
        "core/linux: 6.12.1-1 -> 6.12.2-1",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        tc.stdout.writer.buffered(),
        "Proceed with the system upgrade and requested packages? (Y/n)",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, tc.stdout.writer.buffered(), "Operation cancelled.") != null);

    tc.stdout.writer.end = 0;
    var accepted_input = std.Io.Reader.fixed("\n");
    tc.context.stdin = &accepted_input;
    try std.testing.expect(try confirmStandardUpgradeWithUpdates(&tc.context, &updates, &.{"extra-testing/filezilla"}));

    tc.context.stdin = null;
    outcome = try parser.parse(
        tc.arena.allocator(),
        &manifest,
        &.{ "install", "standard", "--upgrade", "--no-confirm", "demo" },
    );
    try std.testing.expectEqual(@as(u8, 0), try executeWithRunner(&tc.context, &outcome.dispatch, &capture));
    try std.testing.expect(capture.called);

    outcome = try parser.parse(
        tc.arena.allocator(),
        &manifest,
        &.{ "install", "standard", "--upgrade", "demo.pkg.tar.zst" },
    );
    try std.testing.expect(!requestsStandardUpgrade(std.testing.io, &outcome.dispatch));
}

test "standard install upgrade CLI skips confirmation when packages are current" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var stdout = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer stdout.deinit();
    var stderr = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer stderr.deinit();
    var context: runtime.RuntimeContext = .{
        .allocator = arena.allocator(),
        .io = std.testing.io,
        .stdin = null,
        .stdout = &stdout.writer,
        .stderr = &stderr.writer,
    };

    try std.testing.expect(try confirmStandardUpgradeWithUpdates(&context, &.{}, &.{"demo"}));
    try std.testing.expect(std.mem.indexOf(
        u8,
        stdout.writer.buffered(),
        "Standard packages are up to date.",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        stdout.writer.buffered(),
        "Proceed with the system upgrade and requested packages?",
    ) == null);
}

test "standard install upgrade UI previews available updates before confirmation" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const response_json = "{\"$kind\":\"a.yesno\",\"QuestionId\":\"1\",\"Accept\":true}";
    const encoded_size = std.base64.standard.Encoder.calcSize(response_json.len);
    const encoded = try tc.arena.allocator().alloc(u8, encoded_size);
    const encoded_response = std.base64.standard.Encoder.encode(encoded, response_json);
    const response_frame = try std.fmt.allocPrint(
        tc.arena.allocator(),
        "[JSON]{s}[/JSON]\n",
        .{encoded_response},
    );
    var stdin = std.Io.Reader.fixed(response_frame);
    tc.context.stdin = &stdin;

    const updates = [_]list_updates.StandardUpdate{
        .{
            .old_name = "linux-old",
            .name = "linux",
            .current_version = "6.12.1-1",
            .new_version = "6.12.2-1",
            .download_size = 1024,
            .size_difference = 256,
            .description = "",
            .url = "",
            .repository = "core",
            .installed_size = 4096,
            .depends = &.{},
            .optional_depends = &.{},
            .licenses = &.{},
            .provides = &.{},
            .conflicts = &.{},
            .groups = &.{},
        },
        .{
            .name = "firefox",
            .current_version = "127.0-1",
            .new_version = "128.0-1",
            .download_size = 2048,
            .size_difference = -128,
            .description = "",
            .url = "",
            .repository = "extra",
            .installed_size = 8192,
            .depends = &.{},
            .optional_depends = &.{},
            .licenses = &.{},
            .provides = &.{},
            .conflicts = &.{},
            .groups = &.{},
        },
    };

    try std.testing.expect(try confirmStandardUpgradeUiWithUpdates(&tc.context, &updates, &.{"extra-testing/filezilla"}));
    const rendered = tc.stdout.writer.buffered();
    var frame_iterator = std.mem.splitSequence(u8, rendered, "[JSON]");
    _ = frame_iterator.next();
    var found_preview = false;
    var found_confirmation = false;
    while (frame_iterator.next()) |framed| {
        const encoded_end = std.mem.indexOf(u8, framed, "[/JSON]") orelse continue;
        const payload = framed[0..encoded_end];
        const decoded_size = try std.base64.standard.Decoder.calcSizeForSlice(payload);
        const decoded = try tc.arena.allocator().alloc(u8, decoded_size);
        try std.base64.standard.Decoder.decode(decoded, payload);
        if (std.mem.indexOf(u8, decoded, "core/linux-old -> linux: 6.12.1-1 -> 6.12.2-1") != null and
            std.mem.indexOf(u8, decoded, "extra/firefox: 127.0-1 -> 128.0-1") != null and
            std.mem.indexOf(u8, decoded, "extra-testing/filezilla") != null and
            std.mem.indexOf(u8, decoded, "in one transaction") != null)
        {
            found_preview = true;
        }
        if (std.mem.indexOf(u8, decoded, "\"$kind\":\"q.yesno\"") == null) continue;
        found_confirmation = true;
        try std.testing.expect(std.mem.indexOf(u8, decoded, "Proceed with the system upgrade and requested packages?") != null);
    }
    try std.testing.expect(found_preview);
    try std.testing.expect(found_confirmation);

    tc.stdout.writer.end = 0;
    const decline_json = "{\"$kind\":\"a.yesno\",\"QuestionId\":\"1\",\"Accept\":false}";
    const decline_encoded_size = std.base64.standard.Encoder.calcSize(decline_json.len);
    const decline_encoded = try tc.arena.allocator().alloc(u8, decline_encoded_size);
    const decline_response = std.base64.standard.Encoder.encode(decline_encoded, decline_json);
    const decline_frame = try std.fmt.allocPrint(
        tc.arena.allocator(),
        "[JSON]{s}[/JSON]\n",
        .{decline_response},
    );
    var decline_input = std.Io.Reader.fixed(decline_frame);
    tc.context.stdin = &decline_input;
    try std.testing.expect(!try confirmStandardUpgradeUiWithUpdates(&tc.context, &updates, &.{"extra-testing/filezilla"}));
}

test "standard install upgrade UI skips confirmation when packages are current" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var stdout = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer stdout.deinit();
    var stderr = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer stderr.deinit();
    var context: runtime.RuntimeContext = .{
        .allocator = arena.allocator(),
        .io = std.testing.io,
        .stdin = null,
        .stdout = &stdout.writer,
        .stderr = &stderr.writer,
    };

    try std.testing.expect(try confirmStandardUpgradeUiWithUpdates(&context, &.{}, &.{"demo"}));

    var frame_iterator = std.mem.splitSequence(u8, stdout.writer.buffered(), "[JSON]");
    _ = frame_iterator.next();
    var found_up_to_date = false;
    var found_confirmation = false;
    while (frame_iterator.next()) |framed| {
        const encoded_end = std.mem.indexOf(u8, framed, "[/JSON]") orelse continue;
        const payload = framed[0..encoded_end];
        const decoded_size = try std.base64.standard.Decoder.calcSizeForSlice(payload);
        const decoded = try arena.allocator().alloc(u8, decoded_size);
        try std.base64.standard.Decoder.decode(decoded, payload);
        if (std.mem.indexOf(u8, decoded, "Standard packages are up to date.") != null)
            found_up_to_date = true;
        if (std.mem.indexOf(u8, decoded, "\"$kind\":\"q.yesno\"") != null)
            found_confirmation = true;
    }
    try std.testing.expect(found_up_to_date);
    try std.testing.expect(!found_confirmation);
}

test "install backend failures return a failing exit code and transaction result" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{ "install", "standard", "demo" });
    const Failure = struct {
        pub fn run(_: @This(), _: *runtime.RuntimeContext, _: *PackageManager.OperationContext, _: *const parser.Invocation) !void {
            return error.TestInstallFailure;
        }
    };
    try std.testing.expectEqual(
        @as(u8, 1),
        try executeWithRunner(&tc.context, &outcome.dispatch, Failure{}),
    );
    try std.testing.expect(std.mem.indexOf(u8, tc.stdout.writer.buffered(), "Technical details: TestInstallFailure") != null);
    try std.testing.expect(std.mem.indexOf(u8, tc.stdout.writer.buffered(), "Could not complete the requested operation.") != null);
}

test "standard source classification preserves dotted repository names files and URLs" {
    try std.testing.expect(classifyPackageSource("core/linux") == .repository);
    try std.testing.expect(classifyPackageSource("linux") == .repository);
    try std.testing.expect(classifyPackageSource("dotnet-sdk-8.0") == .repository);
    try std.testing.expect(classifyPackageSource("./demo.pkg.tar.zst") == .file);
    try std.testing.expect(classifyPackageSource("extra/python-zope.interface") == .repository);
    try std.testing.expect(classifyPackageSource("core/dotnet-sdk-8.0") == .repository);
    try std.testing.expect(classifyPackageSource("build/demo-1-1-any.pkg.tar.xz") == .file);
    try std.testing.expect(classifyPackageSource("build/demo.tar.zst") == .file);
    try std.testing.expect(classifyPackageSource("build/Demo-1-1-any.PKG.TAR.XZ") == .file);
    try std.testing.expect(resolvePackageSource(std.testing.io, "shelly-test-missing-repo/linux") == .repository);
    try std.testing.expect(classifyPackageSource("demo.pkg.tar.zst") == .file);
    try std.testing.expect(classifyPackageSource("https://example.test/demo.pkg.tar.zst") == .url);
    try std.testing.expectEqualStrings("demo.pkg.tar.zst", urlFileName("https://example.test/demo.pkg.tar.zst?token=1"));
}

test "Flatpak candidate selection uses the shared question response" {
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
    operations.setQuestionHandler(.{ .function = struct {
        fn answer(_: ?*anyopaque, _: PackageManager.OperationQuestion) PackageManager.OperationQuestionResponse {
            return .{ .choice = 1 };
        }
    }.answer });
    const selected = try selectFlatpakCandidate(&context, &operations, &.{
        .{ .id = "org.demo.One", .name = "One", .remote = "flathub" },
        .{ .id = "org.demo.Two", .name = "Two", .remote = "flathub-beta" },
    });
    try std.testing.expectEqualStrings("org.demo.Two", selected.id);
    try std.testing.expectEqualStrings("flathub-beta", selected.remote);
}

const EolInstallTestManager = struct {
    allocator: std.mem.Allocator,
    remote_ref: ?PackageManager.flatpak.types.RemoteRef = null,
    fetch_error: bool = false,

    pub fn get_remote_ref_info_flatpak(
        self: @This(),
        _: []const u8,
        _: []const u8,
        _: []const u8,
        _: PackageManager.flatpak.Scope,
    ) !PackageManager.flatpak.types.RemoteRef {
        if (self.fetch_error) return error.TestFetchFailure;
        const source = self.remote_ref orelse return error.TestFetchFailure;
        return PackageManager.flatpak.types.RemoteRef.fromWire(self.allocator, .{
            .remote_name = source.remote_name,
            .installed_size = source.installed_size,
            .download_size = source.download_size,
            .eol = source.eol,
            .eol_rebase = source.eol_rebase,
            .scope = PackageManager.flatpak.types.Scope.toWire(source.scope),
            .permissions = &.{},
        });
    }
};

fn makeEolRemoteRef(eol: ?[]const u8, eol_rebase: ?[]const u8) PackageManager.flatpak.types.RemoteRef {
    return .{
        .remote_name = @constCast("flathub"),
        .installed_size = 0,
        .download_size = 0,
        .eol = if (eol) |value| @constCast(value) else null,
        .eol_rebase = if (eol_rebase) |value| @constCast(value) else null,
        .scope = .system,
        .permissions = &.{},
    };
}

test "Flatpak install EOL detection redirects to the replacement" {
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

    var manager: EolInstallTestManager = .{
        .allocator = arena.allocator(),
        .remote_ref = makeEolRemoteRef(null, "no.bragefuglseth.Keypunch"),
    };
    _ = &manager;

    var replacement = try resolveFlatpakEolInstallTarget(
        &context,
        &operations,
        manager,
        "dev.bragefuglseth.Keypunch",
        "flathub",
        "stable",
        .system,
    );
    defer if (replacement) |*value| value.deinit(context.allocator);
    try std.testing.expect(replacement != null);
    try std.testing.expectEqualStrings("no.bragefuglseth.Keypunch", replacement.?.id);
    try std.testing.expectEqualStrings("stable", replacement.?.branch);
}

test "Flatpak install EOL detection warns and proceeds for eol-only refs" {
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

    var manager: EolInstallTestManager = .{
        .allocator = arena.allocator(),
        .remote_ref = makeEolRemoteRef("No longer maintained", null),
    };
    _ = &manager;

    const replacement = try resolveFlatpakEolInstallTarget(
        &context,
        &operations,
        manager,
        "org.example.Dead",
        "flathub",
        "stable",
        .system,
    );
    try std.testing.expect(replacement == null);
}

test "Flatpak install EOL detection treats remote fetch errors as advisory" {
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

    var manager: EolInstallTestManager = .{
        .allocator = arena.allocator(),
        .fetch_error = true,
    };
    _ = &manager;

    const replacement = try resolveFlatpakEolInstallTarget(
        &context,
        &operations,
        manager,
        "org.example.App",
        "flathub",
        "stable",
        .system,
    );
    try std.testing.expect(replacement == null);
}

test "Flatpak install EOL detection accepts full-ref replacement markers" {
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

    var manager: EolInstallTestManager = .{
        .allocator = arena.allocator(),
        .remote_ref = makeEolRemoteRef(null, "app/no.bragefuglseth.Keypunch/x86_64/beta"),
    };
    _ = &manager;

    var replacement = try resolveFlatpakEolInstallTarget(
        &context,
        &operations,
        manager,
        "dev.bragefuglseth.Keypunch",
        "flathub",
        "stable",
        .system,
    );
    defer if (replacement) |*value| value.deinit(context.allocator);
    try std.testing.expect(replacement != null);
    try std.testing.expectEqualStrings("no.bragefuglseth.Keypunch", replacement.?.id);
    try std.testing.expectEqualStrings("beta", replacement.?.branch);
}

test "appimage install relaunch forwards positionals and install-path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const manifest = try spec.Manifest.load(arena.allocator());

    const plain_outcome = try parser.parse(arena.allocator(), &manifest, &.{
        "install", "appimage", "/tmp/demo.AppImage",
    });
    try std.testing.expect(plain_outcome == .dispatch);
    const plain_args = try appimageInstallArgs(std.testing.allocator, &plain_outcome.dispatch);
    defer std.testing.allocator.free(plain_args);
    const expected_plain = [_][]const u8{ "install", "appimage", "/tmp/demo.AppImage" };
    try std.testing.expectEqualSlices([]const u8, &expected_plain, plain_args);

    const full_outcome = try parser.parse(arena.allocator(), &manifest, &.{
        "install", "appimage", "--no-confirm", "--install-path", "/opt/appimages", "/tmp/demo.AppImage",
    });
    try std.testing.expect(full_outcome == .dispatch);
    const full_args = try appimageInstallArgs(std.testing.allocator, &full_outcome.dispatch);
    defer std.testing.allocator.free(full_args);
    const expected_full = [_][]const u8{
        "install", "appimage", "--no-confirm", "--install-path", "/opt/appimages", "/tmp/demo.AppImage",
    };
    try std.testing.expectEqualSlices([]const u8, &expected_full, full_args);
}

test "standard install batches every local Arch archive into one transaction" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const member = try std.fs.path.join(allocator, &.{ directory, "demo-1-1-any.pkg.tar.zst" });
    defer allocator.free(member);
    const docs = try std.fs.path.join(allocator, &.{ directory, "demo-docs-1-1-any.pkg.tar.zst" });
    defer allocator.free(docs);
    try PackageManager.shared.archive.writeFixture(allocator, member, .zstd, &.{
        .{ .path = ".PKGINFO", .contents = "pkgname = demo\n" },
    });
    try PackageManager.shared.archive.writeFixture(allocator, docs, .zstd, &.{
        .{ .path = ".PKGINFO", .contents = "pkgname = demo-docs\n" },
    });

    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{
        "install", "standard", "--needed", member, docs,
    });
    var operations = PackageManager.OperationContext.init(allocator, io);
    defer operations.deinit();

    var calls: usize = 0;
    const Capture = struct {
        calls: *usize,

        pub fn install(
            self: @This(),
            _: *runtime.RuntimeContext,
            _: *PackageManager.OperationContext,
            invocation: *const parser.Invocation,
            paths: []const []const u8,
        ) !void {
            self.calls.* += 1;
            try std.testing.expect(optionEnabled(invocation, "--needed"));
            try std.testing.expectEqual(@as(usize, 2), paths.len);
            try std.testing.expect(std.mem.endsWith(u8, paths[0], "demo-1-1-any.pkg.tar.zst"));
            try std.testing.expect(std.mem.endsWith(u8, paths[1], "demo-docs-1-1-any.pkg.tar.zst"));
            for (paths) |path| try std.testing.expect(std.fs.path.isAbsolute(path));
        }
    };
    try installLocalPackages(
        &tc.context,
        &operations,
        &outcome.dispatch,
        &.{ member, docs },
        Capture{ .calls = &calls },
    );
    try std.testing.expectEqual(@as(usize, 1), calls);
}

test "standard install rejects local targets that are not installable files" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var temporary = std.testing.tmpDir(.{});
    defer temporary.cleanup();
    const directory = try temporary.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(directory);
    const notes = try std.fs.path.join(allocator, &.{ directory, "notes.txt" });
    defer allocator.free(notes);
    try temporary.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "not an installable file\n" });
    const missing = try std.fs.path.join(allocator, &.{ directory, "missing.pkg.tar.zst" });
    defer allocator.free(missing);

    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    const outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{ "install", "standard", notes });
    var operations = PackageManager.OperationContext.init(allocator, io);
    defer operations.deinit();

    const Unexpected = struct {
        pub fn install(
            _: @This(),
            _: *runtime.RuntimeContext,
            _: *PackageManager.OperationContext,
            _: *const parser.Invocation,
            _: []const []const u8,
        ) !void {
            return error.UnexpectedArchiveInstall;
        }
    };
    try std.testing.expectError(
        error.FileNotFound,
        installLocalPackages(&tc.context, &operations, &outcome.dispatch, &.{missing}, Unexpected{}),
    );
    try std.testing.expectError(
        error.UnsupportedLocalPackage,
        installLocalPackages(&tc.context, &operations, &outcome.dispatch, &.{notes}, Unexpected{}),
    );
}

test "install preserves actionable lock errors once in terminal and UI output" {
    const Failure = struct {
        pub fn run(_: @This(), context: *runtime.RuntimeContext, operations: *PackageManager.OperationContext, _: *const parser.Invocation) !void {
            var operation = operations.begin(.{ .backend = .alpm, .kind = .install, .subject = "demo" });
            defer operation.finish(.failed);
            const message = try PackageManager.user_errors.databaseLocked(context.allocator, "/custom/package database/");
            defer context.allocator.free(message);
            operation.reportError(error.AlpmOperationFailed, message, "alpm", null, false);
            return error.TransInitFailed;
        }
    };
    for ([_]bool{ false, true }) |ui_mode| {
        var tc: test_support.TestContext = .{};
        tc.init();
        defer tc.deinit();
        const alloc = tc.arena.allocator();
        const manifest = try spec.Manifest.load(alloc);
        const args: []const []const u8 = if (ui_mode)
            &.{ "install", "standard", "demo", "--ui-mode" }
        else
            &.{ "install", "standard", "demo" };
        const outcome = try parser.parse(alloc, &manifest, args);
        try std.testing.expectEqual(@as(u8, 1), try executeWithRunner(&tc.context, &outcome.dispatch, Failure{}));
        var decoded_output: std.Io.Writer.Allocating = .init(alloc);
        defer decoded_output.deinit();
        var error_frames: usize = 0;
        if (ui_mode) {
            var frames = std.mem.splitSequence(u8, tc.stdout.written(), "[JSON]");
            _ = frames.next();
            while (frames.next()) |frame| {
                const end = std.mem.indexOf(u8, frame, "[/JSON]") orelse return error.InvalidFrame;
                const encoded = frame[0..end];
                const bytes = try alloc.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(encoded));
                try std.base64.standard.Decoder.decode(bytes, encoded);
                if (std.mem.indexOf(u8, bytes, "\"$kind\":\"alpm.error\"") != null) error_frames += 1;
                try decoded_output.writer.writeAll(bytes);
            }
            try std.testing.expectEqual(@as(usize, 1), error_frames);
        } else try decoded_output.writer.writeAll(tc.stdout.written());
        const rendered = decoded_output.written();
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, rendered, "because the package database is locked"));
        try std.testing.expect(std.mem.indexOf(u8, rendered, "Lock file: /custom/package database/db.lck") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "sudo rm -- '/custom/package database/db.lck'") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "If no package manager is running") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "TransInitFailed") != null);
        try std.testing.expect(std.mem.indexOf(u8, rendered, "unexpected error") == null);
    }
}

test "standard install upgrade forwards targets and flags to one combined operation" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    var outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{
        "install",                 "standard",                   "--upgrade", "--needed", "--no-deps", "--no-confirm",
        "extra-testing/filezilla", "extra-testing/libfilezilla",
    });
    const Manager = struct {
        synced: bool = false,
        upgrades: usize = 0,
        fail: bool,
        pub fn sync(self: *@This(), force: bool) !void {
            try std.testing.expect(!force);
            try std.testing.expect(!self.synced);
            self.synced = true;
        }
        pub fn sync_system_update_with_packages(self: *@This(), targets: [][:0]const u8, flags: PackageManager.Manager.TransFlag) !PackageManager.Manager.RestartReport {
            try std.testing.expect(self.synced);
            try std.testing.expectEqual(@as(usize, 2), targets.len);
            try std.testing.expectEqualStrings("extra-testing/filezilla", targets[0]);
            try std.testing.expectEqualStrings("extra-testing/libfilezilla", targets[1]);
            try std.testing.expect(flags.needed);
            try std.testing.expect(flags.nodeps);
            self.upgrades += 1;
            if (self.fail) return error.PrepareFailed;
            return PackageManager.Manager.RestartReport.empty(std.testing.allocator);
        }
        pub fn install_packages(_: *@This(), _: [][:0]const u8, _: PackageManager.Manager.TransFlag) !void {
            return error.UnexpectedSeparateInstall;
        }
        pub fn install_dependencies_only(_: *@This(), _: [:0]const u8, _: bool, _: PackageManager.Manager.TransFlag) !void {
            return error.UnexpectedDependencyInstall;
        }
    };
    for ([_]bool{ false, true }) |fail| {
        var manager: Manager = .{ .fail = fail };
        const result = installRepositoryPackagesWithManager(tc.arena.allocator(), &outcome.dispatch, outcome.dispatch.positionals, &manager);
        if (fail) try std.testing.expectError(error.PrepareFailed, result) else try result;
        try std.testing.expectEqual(@as(usize, 1), manager.upgrades);
    }
}

test "standard install upgrade rejects dependency-only mode before elevation" {
    var tc: test_support.TestContext = .{};
    tc.init();
    defer tc.deinit();
    const manifest = try spec.Manifest.load(tc.arena.allocator());
    var outcome = try parser.parse(tc.arena.allocator(), &manifest, &.{ "install", "standard", "--upgrade", "--build-deps", "demo" });
    try std.testing.expectEqual(@as(?u8, 1), try dispatch(&tc.context, &outcome.dispatch));
    try std.testing.expect(std.mem.indexOf(u8, tc.stdout.writer.buffered(), "Cannot combine --upgrade with --build-deps") != null);
}
