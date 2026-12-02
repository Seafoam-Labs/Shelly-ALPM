const std = @import("std");
const diagnostics = @import("diagnostics");
const config_model = @import("../config/model.zig");
const PackageManager = @import("PackageManager");
const environment = PackageManager.appimage.environment;
const xdg = @import("../runtime/xdg.zig");
const config_manager = @import("../config/manager.zig");
const output = @import("../output/config.zig");
const parser = @import("../cli/parser.zig");
const runtime = @import("../runtime/context.zig");

pub fn dispatch(context: *runtime.RuntimeContext, invocation: *const parser.Invocation) !?u8 {
    return dispatchImpl(context, invocation) catch |err| {
        const manager = config_manager.Manager.init(context);
        const message = try diagnostics.format(context.allocator, err, .{
            .operation = invocation.command.path,
            .path = manager.path() catch null,
            .subject = if (invocation.positionals.len > 0) invocation.positionals[0] else null,
        });
        defer context.allocator.free(message);
        if (invocation.globals.ui_mode) try output.writeErrorFrame(context, message) else try output.writeFailure(context, message);
        return 1;
    };
}

fn dispatchImpl(
    context: *runtime.RuntimeContext,
    invocation: *const parser.Invocation,
) !?u8 {
    if (!std.mem.startsWith(u8, invocation.command.path, "shelly config ")) return null;
    if (std.mem.eql(u8, invocation.command.path, "shelly config appimage")) {
        const saved = configureAppImage(context, invocation) catch |err| {
            const message = try std.fmt.allocPrint(context.allocator, "Could not save configuration for AppImage {0f}. {1s}\n\nTechnical details: {2s}", .{ diagnostics.safe(if (invocation.positionals.len > 0) invocation.positionals[0] else "the selected application"), diagnostics.cause(err), @errorName(err) });
            defer context.allocator.free(message);
            if (invocation.globals.ui_mode) try output.writeErrorFrame(context, message) else try output.writeFailure(context, message);
            return 1;
        };
        if (invocation.globals.ui_mode) try output.writeInfoFrame(context, saved) else try output.writeSuccess(context, saved);
        return 0;
    }
    const manager = config_manager.Manager.init(context);

    if (std.mem.eql(u8, invocation.command.path, "shelly config list")) {
        const config = try manager.read();
        if (invocation.globals.ui_mode) {
            try output.writeConfigFrame(context, &config);
        } else if (invocation.globals.json) {
            try output.writeDictionaryJson(context.allocator, &config, context.stdout);
            try context.stdout.writeByte('\n');
        } else {
            try output.writeListPlain(context, &config);
        }
        return 0;
    }

    if (std.mem.eql(u8, invocation.command.path, "shelly config get")) {
        const key = invocation.positionals[0];
        const value = try manager.get(key);
        if (invocation.globals.ui_mode) {
            if (value) |actual| {
                try output.writeSingleValueFrame(context, key, actual);
            } else {
                try output.writeErrorFrame(
                    context,
                    try std.fmt.allocPrint(context.allocator, "Unknown configuration setting '{0f}'. Check the available settings before trying again.", .{diagnostics.safe(key)}),
                );
            }
        } else if (value) |actual| {
            try context.stdout.print("{s}\n", .{actual});
        } else {
            try output.writeFailure(
                context,
                try std.fmt.allocPrint(context.allocator, "Unknown configuration setting '{0f}'. Check the available settings before trying again.", .{diagnostics.safe(key)}),
            );
        }
        return 0;
    }

    if (std.mem.eql(u8, invocation.command.path, "shelly config set")) {
        const key = invocation.positionals[0];
        const value = invocation.positionals[1];
        const updated = try manager.update(key, value);
        const message = if (updated)
            try std.fmt.allocPrint(context.allocator, "Set {s} to {s}", .{ key, value })
        else
            try std.fmt.allocPrint(context.allocator, "Invalid configuration setting or value for '{f}'. {s} See 'shelly config list' for available settings. Your change was not saved.", .{ diagnostics.safe(key), try config_model.valueHint(context.allocator, key) });
        if (invocation.globals.ui_mode) {
            if (updated) try output.writeInfoFrame(context, message) else try output.writeErrorFrame(context, message);
        } else if (updated) {
            try output.writeSuccess(context, message);
        } else {
            try output.writeFailure(context, message);
        }
        return if (updated) 0 else 1;
    }

    if (std.mem.eql(u8, invocation.command.path, "shelly config reset")) {
        try manager.reset();
        const message = "Configuration reset to defaults.";
        if (invocation.globals.ui_mode)
            try output.writeInfoFrame(context, message)
        else
            try output.writeSuccess(context, message);
        return 0;
    }

    if (std.mem.eql(u8, invocation.command.path, "shelly config parallel")) {
        const value = invocation.positionals[0];
        const updated = try manager.update("ParallelDownloadCount", value);
        const message = if (updated)
            try std.fmt.allocPrint(context.allocator, "Set parallel downloads to {s}", .{value})
        else
            "Parallel downloads must be an integer from 1 to 255.";
        if (invocation.globals.ui_mode) {
            if (updated) try output.writeInfoFrame(context, message) else try output.writeErrorFrame(context, message);
        } else if (updated) {
            try output.writeSuccess(context, message);
        } else {
            try output.writeFailure(context, message);
        }
        return if (updated) 0 else 1;
    }

    return null;
}

/// Selects the single mutation a `config appimage` invocation asks for.
/// Environment and launch-argument operations are mutually exclusive.
fn appImageConfigOption(invocation: *const parser.Invocation) !parser.ParsedOption {
    var selected: ?parser.ParsedOption = null;
    for (invocation.options) |option| {
        if (!std.mem.eql(u8, option.name, "--set-env") and !std.mem.eql(u8, option.name, "--unset-env") and
            !std.mem.eql(u8, option.name, "--clear-env") and !std.mem.eql(u8, option.name, "--replace-env") and
            !std.mem.eql(u8, option.name, "--set-args") and !std.mem.eql(u8, option.name, "--clear-args")) continue;
        if (selected != null) return error.ExactlyOneAppImageConfigOperationRequired;
        if (std.mem.eql(u8, option.name, "--clear-env") and !std.mem.eql(u8, option.value orelse "true", "true"))
            return error.ExactlyOneAppImageConfigOperationRequired;
        if (std.mem.eql(u8, option.name, "--clear-args") and !std.mem.eql(u8, option.value orelse "true", "true"))
            return error.ExactlyOneAppImageConfigOperationRequired;
        selected = option;
    }
    return selected orelse error.ExactlyOneAppImageConfigOperationRequired;
}

test "AppImage environment command rejects conflicting and duplicate operations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const manifest = try @import("../cli/spec.zig").Manifest.load(allocator);
    const valid = try parser.parse(allocator, &manifest, &.{ "config", "appimage", "Editor", "--set-env", "A= a=b " });
    try std.testing.expectEqualStrings("A= a=b ", (try appImageConfigOption(&valid.dispatch)).value.?);
    // Launch arguments that start with a dash may travel attached to or
    // detached from the option name.
    const valid_args = try parser.parse(allocator, &manifest, &.{ "config", "appimage", "Editor", "--set-args=--no-sandbox %U" });
    try std.testing.expectEqualStrings("--no-sandbox %U", (try appImageConfigOption(&valid_args.dispatch)).value.?);
    const detached_args = try parser.parse(allocator, &manifest, &.{ "config", "appimage", "Editor", "--set-args", "--safe" });
    try std.testing.expectEqualStrings("--safe", (try appImageConfigOption(&detached_args.dispatch)).value.?);
    const cleared = try parser.parse(allocator, &manifest, &.{ "config", "appimage", "Editor", "--clear-args" });
    try std.testing.expectEqualStrings("--clear-args", (try appImageConfigOption(&cleared.dispatch)).name);
    for ([_][]const []const u8{
        &.{ "config", "appimage", "Editor" },
        &.{ "config", "appimage", "Editor", "--set-env", "A=1", "--set-env", "A=2" },
        &.{ "config", "appimage", "Editor", "--clear-env", "--unset-env", "A" },
        &.{ "config", "appimage", "Editor", "--set-env", "A=1", "--set-args=--safe" },
        &.{ "config", "appimage", "Editor", "--set-args=--safe", "--clear-args" },
        &.{ "config", "appimage", "Editor", "--set-args=--safe", "--set-args=--other" },
        &.{ "config", "appimage", "Editor", "--replace-env", "{\"A\":\"1\"}", "--clear-args" },
    }) |argv| {
        const parsed = try parser.parse(allocator, &manifest, argv);
        try std.testing.expectError(error.ExactlyOneAppImageConfigOperationRequired, appImageConfigOption(&parsed.dispatch));
    }
}

fn configureAppImage(context: *runtime.RuntimeContext, invocation: *const parser.Invocation) ![]const u8 {
    const option = try appImageConfigOption(invocation);
    var replacement: ?[]environment.Variable = null;
    defer if (replacement) |variables| environment.free(context.allocator, variables);
    const launch_args: ?[]const u8 = if (std.mem.eql(u8, option.name, "--set-args"))
        std.mem.trim(u8, option.value orelse return error.LaunchArgumentsRequired, &std.ascii.whitespace)
    else if (std.mem.eql(u8, option.name, "--clear-args"))
        ""
    else
        null;
    var mutation: ?environment.Mutation = null;
    if (launch_args == null) mutation = if (std.mem.eql(u8, option.name, "--set-env")) blk: {
        const assignment = option.value orelse return error.EnvironmentAssignmentRequired;
        const separator = std.mem.indexOfScalar(u8, assignment, '=') orelse return error.EnvironmentAssignmentRequired;
        break :blk .{ .set = .{ .key = assignment[0..separator], .value = assignment[separator + 1 ..] } };
    } else if (std.mem.eql(u8, option.name, "--unset-env"))
        .{ .unset = option.value orelse return error.InvalidEnvironmentName }
    else if (std.mem.eql(u8, option.name, "--clear-env"))
        .clear
    else blk: {
        replacement = try environment.parseJson(context.allocator, option.value orelse return error.EnvironmentObjectRequired);
        break :blk .{ .replace = replacement.? };
    };
    const configuration = try config_manager.Manager.init(context).read();
    const install_path = configuration.values.get("AppImageInstallPath");
    const fallback = try xdg.binHome(context);
    defer context.allocator.free(fallback);
    const config_home = try xdg.configHome(context);
    defer context.allocator.free(config_home);
    const database = try std.fs.path.join(context.allocator, &.{ config_home, "shelly", "appimage-metadata-v2.db" });
    defer context.allocator.free(database);
    var manager = PackageManager.AppImageManager{
        .allocator = context.allocator,
        .io = context.io,
        .environ = context.environ,
        .install_directory = if (install_path != null and install_path.? == .string and install_path.?.string.len > 0) install_path.?.string else fallback,
        .local_db_path = database,
    };
    defer manager.deinit();
    if (launch_args) |args| {
        try manager.configureCommandLineArgs(invocation.positionals[0], args);
        return "AppImage launch arguments saved.";
    }
    try manager.configureEnvironment(invocation.positionals[0], mutation.?);
    return "AppImage environment saved.";
}
