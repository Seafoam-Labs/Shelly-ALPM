const std = @import("std");
const package_manifest = @import("build.zig.zon");

// Match the pkg-config requirement of the libalpm header translation step.
// Only native tests may infer availability from the host; cross builds and an
// explicit -Dlibalpm selection must retain the requested backend coverage.
fn testLibalpmEnabled(b: *std.Build, requested: ?bool, target: std.Build.ResolvedTarget) bool {
    if (requested) |enabled| return enabled;
    if (!target.query.isNative()) return true;
    var code: u8 = 0;
    _ = b.runAllowFail(&.{ "pkg-config", "--exists", "libalpm" }, &code, .ignore) catch {
        std.log.warn("libalpm development files unavailable: test targets omit libalpm-specific tests (use -Dlibalpm=true to require them)", .{});
        return false;
    };
    return true;
}

// Although this function looks imperative, it does not perform the build
// directly and instead it mutates the build graph (`b`) that will be then
// executed by an external runner. The functions in `std.Build` implement a DSL
// for defining build steps and express dependencies between them, allowing the
// build runner to parallelize the build automatically (and the cache system to
// know when a step doesn't need to be re-run).
pub fn build(b: *std.Build) void {
    // Standard target options allow the person running `zig build` to choose
    // what target to build for. Here we do not override the defaults, which
    // means any target is allowed, and the default is native. Other options
    // for restricting supported target set are available.
    const target = b.standardTargetOptions(.{});
    // Standard optimization options allow the person running `zig build` to select
    // between Debug, ReleaseSafe, ReleaseFast, and ReleaseSmall. Here we do not
    // set a preferred release mode, allowing the user to decide how to optimize.
    const optimize = b.standardOptimizeOption(.{});
    const native_translation = b.addTranslateC(.{
        .root_source_file = b.path("src/native_bindings.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const native_bindings = native_translation.createModule();

    const path_profile = b.option([]const u8, "path-profile", "Distribution path defaults: pacman or devario") orelse "pacman";
    const paths = b.dependency("shelly_paths", .{ .target = target, .optimize = optimize, .@"path-profile" = path_profile }).module("paths");
    const requested_libalpm = b.option(bool, "libalpm", "Include the libalpm backend alongside RLPM (tests auto-detect when omitted)");
    // Devario ships the RLPM-only backend; libalpm is never available under its
    // profile. Reject a contradictory explicit selection and force RLPM otherwise.
    const devario_profile = std.mem.eql(u8, path_profile, "devario");
    if (devario_profile and requested_libalpm == true) {
        @panic("-Dlibalpm=true is incompatible with -Dpath-profile=devario: Devario uses the RLPM-only backend");
    }
    const enable_libalpm = if (devario_profile) false else (requested_libalpm orelse true);
    const rlpm_dependency = b.dependency("shelly_rlpm", .{ .target = target, .optimize = optimize, .@"path-profile" = path_profile });
    const diagnostics = b.dependency("shelly_diagnostics", .{ .target = target, .optimize = optimize }).module("diagnostics");
    const operation_context_mod = b.createModule(.{
        .root_source_file = b.path("src/shared/operation_context.zig"),
        .target = target,
        .optimize = optimize,
    });
    operation_context_mod.addImport("diagnostics", diagnostics);
    const native_output = b.createModule(.{
        .root_source_file = b.path("src/shared/native_output.zig"),
        .target = target,
        .optimize = optimize,
    });
    const rlpm_adapter = b.addModule("rlpm_operation_adapter", .{
        .root_source_file = b.path("src/rlpm/operation_adapter.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "native_output", .module = native_output },
            .{ .name = "operation_context", .module = operation_context_mod },
            .{ .name = "Shelly_Rlpm", .module = rlpm_dependency.module("Shelly_Rlpm") },
            .{ .name = "diagnostics", .module = diagnostics },
        },
    });
    const rlpm_adapter_tests = b.addRunArtifact(b.addTest(.{ .root_module = rlpm_adapter }));
    const rlpm_adapter_step = b.step("rlpm-adapter-test", "Test RLPM lifecycle/deferred UI adapter in private roots");
    rlpm_adapter_step.dependOn(&rlpm_adapter_tests.step);
    rlpm_adapter_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = operation_context_mod })).step);
    // Validate this opt-in adapter without building the other native backends.
    if (b.option(bool, "rlpm-adapter-only", "Build only the RLPM callback adapter") orelse false) return;
    const shelly_download = b.dependency("shelly_download", .{ .target = target, .optimize = optimize }).module("Shelly_Download");
    const shelly_http = b.dependency("shelly_http", .{
        .target = target,
        .optimize = optimize,
    });
    const toml = b.dependency("toml", .{
        .target = target,
        .optimize = optimize,
    });
    const toml_module = toml.module("toml");
    // It's also possible to define more custom flags to toggle optional features
    // of this build script using `b.option()`. All defined flags (including
    // target and optimize options) will be listed when running `zig build --help`
    // in this directory.

    // Generate the raw libalpm bindings from the installed system headers.
    // Zig caches the generated module and regenerates it when its inputs change.

    const user_account_mod = b.createModule(.{
        .root_source_file = b.path("src/shared/user_account.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    user_account_mod.addImport("diagnostics", diagnostics);
    const archive_mod = b.createModule(.{
        .root_source_file = b.path("src/shared/archive.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    archive_mod.addImport("archive_c", native_bindings);
    archive_mod.addImport("diagnostics", diagnostics);
    archive_mod.linkSystemLibrary("archive", .{});
    const compression_tests = b.addRunArtifact(b.addTest(.{
        .root_module = archive_mod,
        .filters = &.{ "compression presets", "archive writer", "archive virtual ownership" },
    }));
    b.step("compression-test", "Test package compression presets and metadata round trips").dependOn(&compression_tests.step);

    // This creates a module, which represents a collection of source files alongside
    // some compilation options, such as optimization mode and linked system libraries.
    // Zig modules are the preferred way of making Zig code available to consumers.
    // addModule defines a module that we intend to make available for importing
    // to our consumers. We must give it a name because a Zig package can expose
    // multiple modules and consumers will need to be able to specify which
    // module they want to access.
    const mod = b.addModule("PackageManager", .{
        // The root source file is the "entry point" of this module. Users of
        // this module will only be able to access public declarations contained
        // in this file, which means that if you have declarations that you
        // intend to expose to consumers that were defined in other files part
        // of this module, you will have to make sure to re-export them from
        // the root file.
        .root_source_file = b.path("src/root.zig"),
        // Later on we'll use this module as the root module of a test executable
        // which requires us to specify a target.
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addImport("native_output", native_output);
    mod.addImport("diagnostics", diagnostics);
    mod.addImport("paths", paths);
    mod.addImport("Shelly_Download", shelly_download);
    if (enable_libalpm) {
        const translate_alpm = b.addTranslateC(.{
            .root_source_file = b.path("src/alpm/alpm_include.h"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        translate_alpm.linkSystemLibrary("alpm", .{
            .use_pkg_config = .force,
        });
        const alpm_c = translate_alpm.createModule();
        mod.addImport("alpm_c", alpm_c);
    }
    mod.addImport("Shelly_Rlpm", rlpm_dependency.module("Shelly_Rlpm"));
    mod.addImport("archive", archive_mod);
    mod.addImport("operation_context", operation_context_mod);
    mod.addImport("rlpm_operation_adapter", rlpm_adapter);
    mod.addImport("user_account", user_account_mod);
    mod.addImport("ShellyHttp", shelly_http.module("ShellyHttp"));
    mod.addImport("toml", toml_module);
    const package_options = b.addOptions();
    package_options.addOption([]const u8, "version", package_manifest.version);
    // Keep this generated module distinct from consumers that independently
    // expose an identically-valued `version` option.
    package_options.addOption(bool, "is_package_manager", true);
    package_options.addOption(bool, "libalpm", enable_libalpm);
    mod.addOptions("package_options", package_options);

    // PackageManager imports only the backend's data-only protocol module.
    // The native implementation is discovered with dlopen at runtime and is
    // never linked into this module or its consumers.
    const flatpak_backend_dep = b.dependency(
        "shelly-flatpak-backend",
        .{ .target = target, .optimize = optimize },
    );
    mod.addImport(
        "Shelly_Flatpak_Protocol",
        flatpak_backend_dep.module("Shelly_Flatpak_Protocol"),
    );
    const flatpak_backend_options = b.addOptions();
    flatpak_backend_options.addOption(
        []const u8,
        "backend_path",
        b.option(
            []const u8,
            "flatpak-backend-path",
            "Absolute development/test Flatpak backend path",
        ) orelse "/usr/lib/shelly/libshelly-flatpak-backend.so.1",
    );
    mod.addOptions("flatpak_backend_options", flatpak_backend_options);

    // Keep production defaults stable while allowing tests on RLPM-only hosts.
    // Consumers must use this module throughout their test graph as well.
    const test_libalpm = if (devario_profile) false else testLibalpmEnabled(b, requested_libalpm, target);
    const test_mod = b.addModule("PackageManagerTests", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    for (mod.import_table.keys(), mod.import_table.values()) |name, imported| {
        if (std.mem.eql(u8, name, "alpm_c") and !test_libalpm) continue;
        if (std.mem.eql(u8, name, "package_options")) continue;
        test_mod.addImport(name, imported);
    }
    const test_options = b.addOptions();
    test_options.addOption([]const u8, "version", package_manifest.version);
    test_options.addOption(bool, "is_package_manager", true);
    test_options.addOption(bool, "libalpm", test_libalpm);
    test_mod.addOptions("package_options", test_options);

    const native_backend_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/alpm/backend_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "PackageManager", .module = test_mod }},
    }) });
    b.step("native-backend-test", "Test native selection, transactions and interoperability in private roots").dependOn(&b.addRunArtifact(native_backend_tests).step);
    const worker_fixture_options = b.addOptions();
    worker_fixture_options.addOptionPath("path", rlpm_dependency.namedLazyPath("worker_fixture"));
    native_backend_tests.root_module.addOptions("worker_fixture", worker_fixture_options);
    const build_plan_tests = b.addTest(.{ .root_module = native_backend_tests.root_module, .filters = &.{"dependency plan"} });
    b.step("build-plan-test", "Test native dependency planning and pinned provisioning in private roots").dependOn(&b.addRunArtifact(build_plan_tests).step);

    const native_environment_tests = b.addTest(.{
        .root_module = test_mod,
        .filters = &.{
            "Manager.sync keeps included repository mirrors separate during fallback",
            "ALPM package and database downloads honor limits across mirror retries",
            "PackageBuilder signs published packages with the configured signing key",
        },
    });
    b.step("native-environment-test", "Test loopback downloads and temporary-keyring signing").dependOn(&b.addRunArtifact(native_environment_tests).step);

    // Here we define an executable. An executable needs to have a root module
    // which needs to expose a `main` function. While we could add a main function
    // to the module defined above, it's sometimes preferable to split business
    // logic and the CLI into two separate modules.
    //
    // If your goal is to create a Zig library for others to use, consider if
    // it might benefit from also exposing a CLI tool. A parser library for a
    // data serialization format could also bundle a CLI syntax checker, for example.
    //
    // If instead your goal is to create an executable, consider if users might
    // be interested in also being able to embed the core functionality of your
    // program in their own executable in order to avoid the overhead involved in
    // subprocessing your CLI tool.
    //
    // If neither case applies to you, feel free to delete the declaration you
    // don't need and to put everything under a single module.
    const exe = b.addExecutable(.{
        .name = "PackageManager",
        .root_module = b.createModule(.{
            // b.createModule defines a new module just like b.addModule but,
            // unlike b.addModule, it does not expose the module to consumers of
            // this package, which is why in this case we don't have to give it a name.
            .root_source_file = b.path("src/main.zig"),
            // Target and optimization levels must be explicitly wired in when
            // defining an executable or library (in the root module), and you
            // can also hardcode a specific target for an executable or library
            // definition if desireable (e.g. firmware for embedded devices).
            .target = target,
            .optimize = optimize,
            // List of modules available for import in source files part of the
            // root module.
            .imports = &.{
                // Here "PackageManager" is the name you will use in your source code to
                // import this module (e.g. `@import("PackageManager")`). The name is
                // repeated because you are allowed to rename your imports, which
                // can be extremely useful in case of collisions (which can happen
                // importing modules from different packages).
                .{ .name = "PackageManager", .module = mod },
            },
        }),
    });
    exe.root_module.addImport("diagnostics", diagnostics);

    const zig_time_dep = b.dependency("zig-time", .{});
    exe.root_module.addImport("zig-time", zig_time_dep.module("zig-time"));
    mod.addImport("zig-time", zig_time_dep.module("zig-time"));
    test_mod.addImport("zig-time", zig_time_dep.module("zig-time"));

    const goose_dep = b.dependency("goose", .{});
    exe.root_module.addImport("goose", goose_dep.module("goose"));

    const xml_dep = b.dependency("zig-xml", .{ .target = target, .optimize = optimize });
    exe.root_module.addImport("zig-xml", xml_dep.module("xml"));
    mod.addImport("zig-xml", xml_dep.module("xml"));
    test_mod.addImport("zig-xml", xml_dep.module("xml"));

    // This declares intent for the executable to be installed into the
    // install prefix when running `zig build` (i.e. when executing the default
    // step). By default the install prefix is `zig-out/` but can be overridden
    // by passing `--prefix` or `-p`.
    b.installArtifact(exe);
    // This creates a top level step. Top level steps have a name and can be
    // invoked by name when running `zig build` (e.g. `zig build run`).
    // This will evaluate the `run` step rather than the default step.
    // For a top level step to actually do something, it must depend on other
    // steps (e.g. a Run step, as we will see in a moment).
    const run_step = b.step("run", "Run the app");

    // This creates a RunArtifact step in the build graph. A RunArtifact step
    // invokes an executable compiled by Zig. Steps will only be executed by the
    // runner if invoked directly by the user (in the case of top level steps)
    // or if another step depends on it, so it's up to you to define when and
    // how this Run step will be executed. In our case we want to run it when
    // the user runs `zig build run`, so we create a dependency link.
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);

    // By making the run step depend on the default step, it will be run from the
    // installation directory rather than directly from within the cache directory.
    run_cmd.step.dependOn(b.getInstallStep());

    // This allows the user to pass arguments to the application in the build
    // command itself, like this: `zig build run -- arg1 arg2 etc`
    run_cmd.addPassthruArgs();

    // Creates an executable that will run `test` blocks from the provided module.
    // Here `mod` needs to define a target, which is why earlier we made sure to
    // set the releative field.
    const test_filters = b.option([]const []const u8, "test-filter", "Run root tests whose names contain this text") orelse &.{};
    const mod_tests = b.addTest(.{
        .root_module = test_mod,
        .filters = test_filters,
    });

    // A run step that will run the test executable.
    const run_mod_tests = b.addRunArtifact(mod_tests);

    // Creates an executable that will run `test` blocks from the executable's
    // root module. Note that test executables only test one module at a time,
    // hence why we have to create two separate ones.
    const exe_test_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    for (exe.root_module.import_table.keys(), exe.root_module.import_table.values()) |name, imported| {
        exe_test_module.addImport(name, if (std.mem.eql(u8, name, "PackageManager")) test_mod else imported);
    }
    const exe_tests = b.addTest(.{
        .root_module = exe_test_module,
        .filters = test_filters,
    });

    // A run step that will run the second test executable.
    const run_exe_tests = b.addRunArtifact(exe_tests);

    // A top level step for running all tests. dependOn can be called multiple
    // times and since the two run steps do not depend on one another, this will
    // make the two of them run in parallel.
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&rlpm_adapter_tests.step);
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&compression_tests.step);

    const bootstrap_tests = b.addTest(.{
        .root_module = test_mod,
        .filters = &.{ "bootstrap", "provisioning", "root finalizer" },
    });
    const bootstrap_step = b.step("bootstrap-test", "Test isolated root configuration and diagnostics");
    bootstrap_step.dependOn(&b.addRunArtifact(bootstrap_tests).step);

    const hook_helper = b.addExecutable(.{
        .name = "bootstrap-hook-helper",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/alpm/bootstrap_hook_helper.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const hook_fixture = b.addOptions();
    hook_fixture.addOptionPath("helper", hook_helper.getEmittedBin());
    const hook_test_module = b.createModule(.{
        .root_source_file = b.path("src/alpm/bootstrap_hook_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    hook_test_module.addImport("PackageManager", test_mod);
    hook_test_module.addOptions("hook_fixture", hook_fixture);
    hook_test_module.addOptions("worker_fixture", worker_fixture_options);
    const hook_tests = b.addTest(.{ .root_module = hook_test_module });
    const run_hook_tests = b.addSystemCommand(&.{ "unshare", "--user", "--map-root-user", "--mount", "--pid", "--mount-proc", "--fork" });
    run_hook_tests.addArtifactArg(hook_tests);
    run_hook_tests.has_side_effects = true;
    const hook_step = b.step("bootstrap-hook-test", "Test real guest hooks in a disposable user namespace (no host root)");
    hook_step.dependOn(&run_hook_tests.step);

    const account_tests = b.addTest(.{
        .name = "user-account-test",
        .root_module = test_mod,
        .filters = &.{ "NSS", "invoking-user", "VCS build commands" },
    });
    const run_account_tests = b.addRunArtifact(account_tests);
    const account_test_step = b.step("user-account-test", "Test NSS account resolution and invoking-user build commands");
    account_test_step.dependOn(&run_account_tests.step);
    const account_lookup_tests = b.addTest(.{ .root_module = user_account_mod });
    const run_account_lookup_tests = b.addRunArtifact(account_lookup_tests);
    account_test_step.dependOn(&run_account_lookup_tests.step);
    test_step.dependOn(&run_account_lookup_tests.step);

    const caller_cache_module = b.createModule(.{
        .root_source_file = b.path("src/caller_cache_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "PackageManager", .module = test_mod }},
    });
    const caller_cache_tests = b.addTest(.{ .root_module = caller_cache_module });
    const run_caller_cache_tests = b.addSystemCommand(&.{ "bash", "../scripts/test-caller-cache-ownership.sh" });
    run_caller_cache_tests.addArtifactArg(account_lookup_tests);
    run_caller_cache_tests.addArtifactArg(caller_cache_tests);
    run_caller_cache_tests.has_side_effects = true;
    b.step("caller-cache-test", "Test caller cache ownership in a disposable subordinate-ID namespace")
        .dependOn(&run_caller_cache_tests.step);

    const path_profile_tests = b.addTest(.{ .root_module = test_mod, .filters = &.{"native helper path defaults"} });
    b.step("path-profile-test", "Test helper defaults and explicit path overrides")
        .dependOn(&b.addRunArtifact(path_profile_tests).step);

    const pacfile_tests = b.addTest(.{
        .root_module = test_mod,
        .filters = &.{ "pacfile", "pacman database discovery", "find discovery", "base archive selection", "three-way merge" },
    });
    const pacfile_test_step = b.step("pacfile-test", "Test native pacfile discovery, ownership, and merging");
    pacfile_test_step.dependOn(&b.addRunArtifact(pacfile_tests).step);

    const buildinfo_tests = b.addTest(.{ .root_module = test_mod, .filters = &.{"BUILDINFO"} });
    const buildinfo_test_step = b.step("buildinfo-test", "Test native build metadata and database selection");
    buildinfo_test_step.dependOn(&b.addRunArtifact(buildinfo_tests).step);

    const sandbox_policy_tests = b.addTest(.{ .root_module = test_mod, .filters = &.{"sandbox policy denies paths"} });
    const sandbox_policy_test_step = b.step("sandbox-policy-test", "Test sandbox allow-list boundaries under /tmp");
    sandbox_policy_test_step.dependOn(&b.addRunArtifact(sandbox_policy_tests).step);

    const checksum_update_tests = b.addTest(.{ .root_module = test_mod, .filters = &.{"updpkgsums"} });
    b.step("updpkgsums-test", "Test checksum editing and metadata publication").dependOn(&b.addRunArtifact(checksum_update_tests).step);
    const builder_tests = b.addTest(.{
        .name = "builder-test",
        .root_module = test_mod,
        .filters = &.{ "PackageBuilder", "dynamic function output", "updpkgsums" },
    });
    const run_builder_tests = b.addRunArtifact(builder_tests);
    const builder_test_step = b.step("builder-test", "Run native package builder regressions");
    builder_test_step.dependOn(&run_builder_tests.step);
    builder_test_step.dependOn(&compression_tests.step);
    builder_test_step.dependOn(buildinfo_test_step);
    builder_test_step.dependOn(sandbox_policy_test_step);

    const shellybuild_test_module = b.createModule(.{
        .root_source_file = b.path("src/aur/shellybuild.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    shellybuild_test_module.addImport("native_output", native_output);
    shellybuild_test_module.addImport("diagnostics", diagnostics);
    shellybuild_test_module.addImport("archive", archive_mod);
    shellybuild_test_module.addImport("Shelly_Download", shelly_download);
    shellybuild_test_module.addImport("toml", toml_module);
    shellybuild_test_module.addImport("operation_context", operation_context_mod);
    shellybuild_test_module.addImport("user_account", user_account_mod);
    const shellybuild_tests = b.addTest(.{
        .name = "shellybuild-test",
        .root_module = shellybuild_test_module,
    });
    const run_shellybuild_tests = b.addRunArtifact(shellybuild_tests);
    test_step.dependOn(&run_shellybuild_tests.step);
    const shellybuild_test_step = b.step(
        "shellybuild-test",
        "Run shellybuild configuration parser tests",
    );
    shellybuild_test_step.dependOn(&run_shellybuild_tests.step);

    // Local package tests are isolated from the package manager's live-system
    // integration tests and use only temporary configured roots.
    const local_test_module = b.createModule(.{
        .root_source_file = b.path("src/local/manager.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    local_test_module.addImport("diagnostics", diagnostics);
    local_test_module.addImport("Shelly_Download", shelly_download);
    local_test_module.addImport("archive", archive_mod);
    local_test_module.addImport("operation_context", operation_context_mod);
    const local_tests = b.addTest(.{ .root_module = local_test_module });
    const run_local_tests = b.addRunArtifact(local_tests);
    const local_test_step = b.step("local-test", "Run safe local package tests");
    local_test_step.dependOn(&run_local_tests.step);

    const operation_tests = b.addTest(.{
        .name = "operation-test",
        .root_module = test_mod,
        .filters = &.{
            "operation context emits correlated parent and child events",
            "operation context supports immediate and deferred question responses",
            "structured reviews preserve findings and default to rejection without a handler",
            "cancellation notifies adapters and cancels operations",
            "subscription identifiers remain stable after removals",
        },
    });
    const run_operation_tests = b.addRunArtifact(operation_tests);
    const adapter_tests = b.addTest(.{
        .name = "operation-adapter-test",
        .root_module = test_mod,
        .filters = &.{
            "backend dispatchers share one operation event stream",
            "ALPM and AUR questions use the shared response hook",
            "common ALPM optional dependency choices preserve every selected index",
            "install_packages preserves every optional dependency selection after an installed first choice",
            "AUR optional dependency prompts identify their package",
            "OperationScope turns best-effort ALPM failures into contextual recoverable errors",
        },
    });
    const run_adapter_tests = b.addRunArtifact(adapter_tests);
    const operation_test_step = b.step("operation-test", "Run shared operation context and backend-adapter tests");
    operation_test_step.dependOn(&run_operation_tests.step);
    operation_test_step.dependOn(&run_adapter_tests.step);

    const parser_tests = b.addTest(.{
        .name = "pkgbuild-parser-test",
        .root_module = test_mod,
        .filters = &.{ "pkgbuild.parser", "issue 1880" },
    });
    const run_parser_tests = b.addRunArtifact(parser_tests);
    b.step("pkgbuild-parser-test", "Test static shell word and PKGBUILD semantics").dependOn(&run_parser_tests.step);

    const pkgbuild_review_tests = b.addTest(.{
        .name = "pkgbuild-review-test",
        .root_module = test_mod,
        .filters = &.{
            "issue 1880",
            "PKGBUILD validation combines post-install and homograph findings",
            "PKGBUILD review accepts empty auxiliary selections and rejects missing files",
            "parser_content: empty optional filenames mean no auxiliary file",
            "parser_content: empty split auxiliary overrides clear global filenames",
            "parser_content: nonempty optional filenames retain exact bytes",
            "review digest covers exact local source contents and missing sources fail closed",
            "fixture checkout cannot invoke fake makepkg before review and integrity gates pass",
            "embedded whitespace does not bypass homograph analysis",
            "risky tool in local_source_contents produces finding",
            "su article in desktop translation is not flagged",
            "pipx prose in EXTERNALLY-MANAGED is not flagged",
            "tool words in xml and license prose are not flagged",
            "su in shell local source is still critical",
            "extensionless shell shebang source is still scanned",
            "risky tool in install local source is still flagged",
            "is_shell_like_source: extensions and shebangs",
            "scan_hook: tool words inside quoted file names are not flagged",
            "scan_hook: sudo inside echoed install message is not flagged",
            "scan_hook: sudo inside die message is not flagged as obfuscated",
            "scan_hook: su inside locale-translated echo string is not flagged",
            "scan_hook: unquoted su invocation is still critical",
            "scan_hook: bash -c literal is still scanned",
            "scan_hook: shell -c double-quoted literal is still scanned",
            "scan_hook: eval literal is still scanned",
            "scan_hook: intra-word quote splicing stays obfuscated",
            "scan_hook: command substitution tool is still flagged",
            "scan_hook: substitution inside double quotes is still code",
            "validate: pip in shell local source is flagged",
            "validate: install script produces expected findings",
            "aggregate split-package review includes member-specific files and detects changes",
            "install script discovers every libalpm hook and preserves exact bytes",
            "install script uses the last duplicate hook definition",
            "install script classifies helpers hooks and top-level code",
            "install script scanner covers top-level helpers and hooks",
            "parser_content: issue 1750 source command substitution is deferred and overridden",
            "parser_content: dynamic source keeps assignment and architecture append ordering",
            "parser_content: conditional source integrity arrays are deferred as one family",
            "PackageBuilder issue 1981",
            "PackageBuilder supports CachyOS generated split package functions",
            "dynamic function output",
            "PackageBuilder resolves issue 1750 source command substitution after review",
            "PackageBuilder evaluates conditional source and checksum arrays atomically",
            "PackageBuilder preserves issue 1891",
            "PackageBuilder preserves generic shell-created scalar defaults for lifecycle steps",
            "PackageBuilder preserves generic conditional indexed arrays for lifecycle steps",
            "PackageBuilder remaps shell-resolved split package names by reviewed order",
            "PackageBuilder builds members added by sandbox-evaluated pkgname",
            "PackageBuilder explicitly selects a member added by evaluated pkgname",
            "PackageBuilder rejects an explicitly selected disabled dynamic member",
            "PackageBuilder requires supplemental review for a dynamically discovered local source",
            "dynamic indexed array output preserves values and unsets with structural bounds",
            "dynamic scalar output preserves values, newlines, empty strings, and unsets",
            ".SRCINFO writer preserves global package and architecture scopes",
        },
    });
    const run_pkgbuild_review_tests = b.addRunArtifact(pkgbuild_review_tests);
    const pkgbuild_review_test_step = b.step(
        "pkgbuild-review-test",
        "Run fail-closed PKGBUILD analysis and reviewed-input tests",
    );
    pkgbuild_review_test_step.dependOn(&run_pkgbuild_review_tests.step);

    const downloader_test_module = b.createModule(.{
        .root_source_file = b.path("src/shared/downloader.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    downloader_test_module.addImport("diagnostics", diagnostics);
    downloader_test_module.addImport("Shelly_Download", shelly_download);
    downloader_test_module.addImport("operation_context", operation_context_mod);
    downloader_test_module.addImport("ShellyHttp", shelly_http.module("ShellyHttp"));
    const downloader_tests = b.addTest(.{ .name = "downloader-test", .root_module = downloader_test_module });
    const run_downloader_tests = b.addRunArtifact(downloader_tests);
    const downloader_test_step = b.step("downloader-test", "Run safe downloader and cancellation tests");
    downloader_test_step.dependOn(&run_downloader_tests.step);
    const download_queue_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/shared/download_queue.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    download_queue_tests.root_module.addImport("Shelly_Download", shelly_download);
    downloader_test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = shelly_download })).step);
    const run_download_queue_tests = b.addRunArtifact(download_queue_tests);
    downloader_test_step.dependOn(&run_download_queue_tests.step);
    const download_limit_tests = b.addTest(.{
        .root_module = test_mod,
        .filters = &.{"ALPM package and database downloads honor limits across mirror retries"},
    });
    const run_download_limit_tests = b.addRunArtifact(download_limit_tests);
    downloader_test_step.dependOn(&run_download_limit_tests.step);

    const cache_test_module = test_mod;
    const cache_tests = b.addTest(.{ .name = "cache-test", .root_module = cache_test_module, .filters = &.{"cache"} });
    const run_cache_tests = b.addRunArtifact(cache_tests);
    const cache_test_step = b.step("cache-test", "Run safe package-cache tests");
    cache_test_step.dependOn(&run_cache_tests.step);

    const archive_tests = b.addTest(.{
        .name = "archive-test",
        .root_module = test_mod,
        .filters = &.{
            "archive endpoints include Arch and selected CachyOS variants",
            "archive listing parses package filenames",
            "local cache lookup returns owned matching candidates",
            "target resolution accepts exact version-release or filename",
            "prepare_candidate retains local cache files",
            "archive installation API delegates through the ALPM manager",
            "archive downloads honor shared cancellation",
        },
    });
    const run_archive_tests = b.addRunArtifact(archive_tests);
    const archive_test_step = b.step("archive-test", "Run safe ALPM downgrade archive tests");
    archive_test_step.dependOn(&run_archive_tests.step);

    const removal_tests = b.addTest(.{
        .name = "alpm-removal-test",
        .root_module = test_mod,
        .filters = &.{"remove_packages"},
    });
    const removal_test_step = b.step("alpm-removal-test", "Test removal plans and cancellation using isolated databases");
    removal_test_step.dependOn(&b.addRunArtifact(removal_tests).step);

    const alpm_query_tests = b.addTest(.{
        .name = "alpm-query-test",
        .root_module = test_mod,
        .filters = &.{
            "public ALPM query helpers expose typed results",
            "ALPM package completion events preserve package identity and action",
            "compare_package_versions uses libalpm ordering",
            "dependencyName strips constraints",
            "is_cachyos exposes the detected manager state",
            "get_required_packages returns NoHandle when the handle is null",
            "get_required_packages rejects empty package and database names",
            "get_required_packages returns owned local reverse dependencies",
            "Package owned reverse dependency queries return local required and optional names",
            "installed package snapshots selectively include direct reverse dependencies",
            "get_required_packages returns an empty result for an unknown package",
            "get_required_packages rejects an unknown sync database",
            "get_required_packages resolves a named sync database",
            "Manager.init rejects a temp root that aliases DBPath without deleting the local database",
            "Manager.init emits a successful configure operation when a context is provided",
            "remove_packages emits the database lock failure through its operation context",
            "get_single_installed_package returns a package when it exists",
            "get_installed_packages lists packages from a temporary database",
            "get_single_installed_package matches an entry from get_installed_packages",
            "get_foreign_packages excludes packages provided by a sync database",
            "fetchCallback accepts prepared cache entries and rejects missing artifacts",
            "registerRepository keeps explicit SigLevel Never under a required global policy (issue 2331)",
            "parses repositories, servers, siglevel and usage",
            "configuration includes",
            "hold package mutations rewrite HoldPkg and preserve shelly",
            "add_repository appends a repository section to the config file",
            "add_repository rejects duplicate and invalid repository names",
            "add_repository omits empty siglevel and usage directives",
            "remove_repository deletes only the matching section",
            "remove_repository is a no-op for unknown repositories",
            "Manager hold APIs mutate HoldPkg while retaining shelly",
            "dependency query APIs resolve exact, versioned, and virtual remote packages",
            "dependency query misses do not emit failures but real errors and cancellation survive",
            "install_packages predownloads prepared repository packages before commit",
            "install_packages exposes its prepared plan and decline prevents downloads",
            "install_packages needed",
            "install_local_packages needed",
            "install_local_packages installs multiple archives in a DB-only transaction",
            "install_local_packages predownloads repository dependencies before commit",
            "Manager.init applies configured libalpm options and callback contexts",
            "ALPM queries honor shared cancellation",
            "Manager.sync exposes cancellable logical database downloads during mirror failover",
            "single-server repositories receive a three second setup timeout",
            "multi-mirror repositories receive a one second setup timeout",
            "database downloads defer file durability to the batch barrier",
            "database batch barrier synchronizes its directory",
            "process-wide address-family default is configurable",
            "ALPM managers inherit the configured parallel download count",
            "onDownloadEvent does not duplicate progress when a common operation is attached",
            "OperationScope does not duplicate a detailed ALPM error",
            "OperationScope emits one generic ALPM error when no detail was reported",
            "nested OperationScopes do not duplicate a detailed ALPM error",
        },
    });
    const run_alpm_query_tests = b.addRunArtifact(alpm_query_tests);
    const alpm_query_test_step = b.step("alpm-query-test", "Run safe ALPM configuration and query API tests");
    alpm_query_test_step.dependOn(&run_alpm_query_tests.step);

    const required_packages_tests = b.addTest(.{
        .name = "required-packages-test",
        .root_module = test_mod,
        .filters = &.{
            "get_required_packages",
            "Package owned reverse dependency queries",
            "installed package snapshots selectively include direct reverse dependencies",
        },
    });
    const run_required_packages_tests = b.addRunArtifact(required_packages_tests);
    const required_packages_test_step = b.step(
        "required-packages-test",
        "Run isolated ALPM reverse-dependency query tests",
    );
    required_packages_test_step.dependOn(&run_required_packages_tests.step);

    const alpm_sync_tests = b.addTest(.{
        .name = "alpm-sync-test",
        .root_module = test_mod,
        .filters = &.{
            "database signature policy distinguishes disabled optional and required",
            "optional database signatures are retained beside world-readable databases",
            "optional missing database signature succeeds and removes a stale sibling",
            "required missing database signature fails without leaving a database",
            "invalid optional database signature is fatal and cleaned up",
            "Manager.sync downloads the configured database into DBPath/sync",
            "Manager.sync keeps included repository mirrors separate during fallback",
            "Manager.sync exposes cancellable logical database downloads during mirror failover",
            "refresh reloads an externally replaced sync database cache",
            "refresh reports a detailed reinitialization failure",
        },
    });
    const run_alpm_sync_tests = b.addRunArtifact(alpm_sync_tests);
    const alpm_sync_test_step = b.step("alpm-sync-test", "Run the isolated ALPM database sync test");
    alpm_sync_test_step.dependOn(&run_alpm_sync_tests.step);

    const restart_tests = b.addTest(.{
        .name = "restart-test",
        .root_module = test_mod,
        .filters = &.{
            "restart parsing identifies deleted shared libraries and system services",
            "restart report detects kernels and records structured service results",
        },
    });
    const run_restart_tests = b.addRunArtifact(restart_tests);
    const restart_test_step = b.step("restart-test", "Run safe post-upgrade restart detection tests");
    restart_test_step.dependOn(&run_restart_tests.step);

    const flatpak_tests = b.addTest(.{
        .name = "flatpak-test",
        .root_module = test_mod,
        .filters = &.{
            "Flatpak public facade does not expose generated native bindings",
            "Flatpak dispatcher forwards typed status and progress",
            "parseStream parses a full component with description, icons, screenshots, releases, urls and verification",
            "parseComponent falls back to <developer><name> when developer_name is absent",
            "streaming parser skips localized payloads and associates addons by id",
            "parseStream records versions by ref without listing runtimes",
            "parseFile reads gzip-compressed AppStream catalogs",
            "AppStream manager returns an owned typed catalog",
            "installed Flatpak resolution matches IDs and friendly names",
            "Flatpak manager exposes strict-parity operations",
            "shared cancellation propagates to GLib cancellables",
            "cancellation unsubscribe drain protects borrowed callback state",
            "AppStream manager exposes one and all remote catalog retrieval",
            "Flatpak remote operations honor shared cancellation",
            "Flatpak remote operation-hooked public APIs compile",
            "Flatpak AppStream operations honor shared cancellation",
            "Flatpak AppStream operation-hooked public APIs compile",
            "flatpak permission classifier groups tokens into one row per concern",
            "flatpak permission classifier names a capability once when two tokens spell it",
            "flatpak permission classifier reads the policy groups on their own axis",
            "flatpak permission classifier interprets denials and conditions",
            "flatpak permission classifier rates a folder below the tree it sits in",
            "flatpak permission classifier keeps an unread request separate from none",
            "flatpak permission classifier keeps unknown vocabulary visible",
        },
    });
    const run_flatpak_tests = b.addRunArtifact(flatpak_tests);
    const flatpak_test_step = b.step("flatpak-test", "Run safe Flatpak parity tests");
    flatpak_test_step.dependOn(&run_flatpak_tests.step);

    const fake_backend_module = b.createModule(.{
        .root_source_file = flatpak_backend_dep.path("src/testing/fake_backend.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    fake_backend_module.addImport("diagnostics", diagnostics);
    fake_backend_module.addImport(
        "Shelly_Flatpak_Protocol",
        flatpak_backend_dep.module("Shelly_Flatpak_Protocol"),
    );
    const fake_backend = b.addLibrary(.{
        .name = "shelly-flatpak-backend-package-manager-test",
        .linkage = .dynamic,
        .root_module = fake_backend_module,
    });
    fake_backend.root_module.addImport("diagnostics", diagnostics);
    // Zig 0.17 options paths may be relative; the production loader deliberately
    // accepts absolute paths only. Resolve the test artifact during the build.
    const fake_backend_path = b.addSystemCommand(&.{"realpath"});
    fake_backend_path.addFileArg(fake_backend.getEmittedBin());
    const fake_backend_files = b.addWriteFiles();
    _ = fake_backend_files.addCopyFile(fake_backend_path.captureStdOut(.{}), "backend-path.txt");
    const fake_backend_options = b.createModule(.{
        .root_source_file = fake_backend_files.add("options.zig",
            \\pub const backend_path = @import("std").mem.trim(u8, @embedFile("backend-path.txt"), "\r\n");
        ),
    });
    const backend_integration_module = b.createModule(.{
        .root_source_file = b.path("src/flatpak/backend_integration_test.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    backend_integration_module.addImport("diagnostics", diagnostics);
    backend_integration_module.addImport(
        "Shelly_Flatpak_Protocol",
        flatpak_backend_dep.module("Shelly_Flatpak_Protocol"),
    );
    backend_integration_module.addImport(
        "operation_context",
        operation_context_mod,
    );
    backend_integration_module.addImport("flatpak_backend_options", fake_backend_options);
    const backend_integration_tests = b.addTest(.{
        .name = "flatpak-backend-test",
        .root_module = backend_integration_module,
    });
    const run_backend_integration_tests = b.addRunArtifact(
        backend_integration_tests,
    );
    flatpak_test_step.dependOn(&run_backend_integration_tests.step);
    test_step.dependOn(&run_backend_integration_tests.step);

    const aur_tests = b.addTest(.{
        .name = "aur-test",
        .root_module = test_mod,
        .filters = &.{
            "AUR optional dependency failures",
            "AUR dispatcher forwards package stages and build progress",
            "AUR needed",
            "AUR dispatcher returns provider selections",
            "AUR handlers can be removed through the manager-facing dispatcher",
            "AUR RPC URL and form encoding matches the C# requests",
            "AUR availability",
            "AUR suggestions are returned as owned strings",
            "partial info failures preserve packages returned by earlier chunks",
            "PKGBUILD validation combines post-install and homograph findings",
            "installed AUR metadata uses local version and install reason",
            "AUR update projection compares remote and installed versions",
            "AUR git remote and VCS suffix parsing mirror the C# manager",
            "AUR git remote parsing honors the configured base boundary",
            "base normalization trims separators and rejects empty values",
            "official base preserves the historical RPC endpoint and custom bases use /rpc",
            "git remote derivation appends only safe package bases",
            "unsafe package bases cannot escape the AUR cache",
            "RPC client keeps an owned copy of its configured endpoint",
            "custom AUR base fetches PKGBUILDs from its Git checkout",
            "AUR preview scan uses cached Atoll files and matches install validation",
            "AUR dependency planning",
            "AUR explicit pkgver refresh",
            "AUR pkgver planning",
            "custom AUR base PKGBUILD failures stay actionable",
            "custom AUR base ignores unverified cached SRCINFO provenance",
            "endpoint switching replaces a checkout with a mismatched origin",
            "endpoint switching does not trust the previous service checkout",
            "VCS source parser replicates git source filtering and variable expansion",
            "parser_content:",
            "resolve_string: Bash case conversion operators",
            "resolve_string: case conversion preserves unknown variables and supports patterns",
            "architecture-specific build dependencies merge active suffixes",
            "dependency resolution excludes version-compatible outputs from the same PKGBUILD",
            "architecture directives enforce makepkg rules",
            "split architecture overrides validate every member and inherit empty arrays",
            "package metadata schema matches makepkg package overrides",
            "package metadata decoder preserves empty and multiline values",
            "package metadata decoder rejects type mismatch records",
            "signed Git source parser accepts query before or after fragment",
            "bare Git protocol source parser preserves location and supports metadata",
            "detached source pairing handles exact renamed and compressed payload names",
            "archiveLinkTarget contains relative traversal and rebases absolute targets",
            "is_inside_conditional_block:",
            "parse_array: Cachy-style comments do not hide unconditional package names",
            "source PGP status",
            "source PGP pin validation",
            "source PGP verifier validates pinned-untrusted detached signatures without private keys",
            "package signer rejects missing keys without creating a signature",
            "install script discovers every libalpm hook and preserves exact bytes",
            "install script uses the last duplicate hook definition",
            "install script classifies helpers hooks and top-level code",
            "install script scanner covers top-level helpers and hooks",
            "VCS store round trips the C# compatible JSON shape and cleans orphans",
            "VCS package checks execute concurrently and retain per-package results",
            "VCS checks retry and baseline transiently failed sources",
            "helper cache identity recognizes installed split-package members",
            "prepared non-chroot split package builds use the custom builder",
            "non-historical split builds run every member and return only requested artifacts",
            "all requested PKGBUILDs are reviewed before the first build",
            "AUR upgrades skip declined reviews",
            "AUR package failures are emitted after all builds and fail the operation",
            "AUR metadata",
            "AUR package preparation failure does not stop valid packages",
            "build-only dependencies are removed after a failed build",
            "PackageBuilder init keeps the provided collaborators",
            "PackageBuilder functionless metapackages",
            "PackageBuilder permits optional lifecycle steps",
            "PackageBuilder SRCINFO failures",
            "non-root builder guard rejects root effective uid",
            "PackageBuilder rejects a PKGBUILD changed after review",
            "PackageBuilder issue 1981",
            "PackageBuilder supports CachyOS generated split package functions",
            "dynamic function output",
            "PackageBuilder resolves issue 1750 source command substitution after review",
            "PackageBuilder preserves issue 1891",
            "PackageBuilder preserves generic shell-created scalar defaults for lifecycle steps",
            "PackageBuilder preserves generic conditional indexed arrays for lifecycle steps",
            "PackageBuilder remaps shell-resolved split package names by reviewed order",
            "PackageBuilder builds members added by sandbox-evaluated pkgname",
            "PackageBuilder explicitly selects a member added by evaluated pkgname",
            "PackageBuilder rejects an explicitly selected disabled dynamic member",
            "PackageBuilder requires supplemental review for a dynamically discovered local source",
            "PackageBuilder rejects a legacy unwritable package tree",
            "PackageBuilder rejects retained temporary device nodes",
            "PackageBuilder external helpers preserve ownership and temporary devices",
            "PackageBuilder parallel external helpers serialize metadata",
            "PackageBuilder rejects unsafe external device operations",
            "PackageBuilder simulates root ownership without host chown",
            "PackageBuilder preserves non-root virtual ownership and special modes",
            "PackageBuilder install option clusters preserve virtual ownership",
            "PackageBuilder install rejects unsupported and malformed ownership options",
            "PackageBuilder virtual ownership follows identities and recursive snapshots",
            "virtual ownership identities distinguish reused inode numbers",
            "PackageBuilder isolates virtual ownership between split members",
            "PackageBuilder rejects malformed virtual ownership",
            "PackageBuilder rejects unresolved and out-of-package virtual ownership",
            "PackageBuilder runs source-less execution steps inside srcdir",
            "PackageBuilder provides makepkg messaging helpers to lifecycle steps",
            "PackageBuilder emits makepkg-compatible BUILDINFO and MTREE metadata",
            "PackageBuilder exports configured build environment to lifecycle steps",
            "PackageBuilder establishes one SOURCE_DATE_EPOCH for PKGBUILD evaluation and metadata",
            "PackageBuilder preserves a caller-provided SOURCE_DATE_EPOCH",
            "PackageBuilder rejects an invalid SOURCE_DATE_EPOCH before PKGBUILD execution",
            "PackageBuilder honors PKGBUILD build flag make flag and LTO negations",
            "PackageBuilder packages exact reviewed install and changelog files",
            "PackageBuilder strips ELF debug sections unless PKGBUILD disables strip",
            "PackageBuilder preserves unsupported ELF binaries and reports strip warnings",
            "PackageBuilder discards partial output from failed strip commands",
            "PackageBuilder runs local declarations and reviewed helper functions inside package steps",
            "PackageBuilder accepts b2 checksums and honors noextract",
            "PackageBuilder stages and verifies local sources before build steps",
            "PackageBuilder builds local:// sources shipped beside the PKGBUILD",
            "PackageBuilder runs verify after integrity checks and before extraction",
            "PackageBuilder verify failure preserves the committed src tree",
            "PackageBuilder supports noverify and PGP-skip verify policies",
            "PackageBuilder runs verify once for all split package members",
            "PackageBuilder verifies pinned detached signatures from the user keyring",
            "PackageBuilder rejects bad signatures atomically unless explicitly skipped",
            "PackageBuilder verifies signatures over compressed payload contents",
            "PackageBuilder verifies signed Git sources requested with signed",
            "PackageBuilder signs published packages with the configured signing key",
            "PackageBuilder fails atomically when the signing key is unavailable",
            "PackageBuilder leaves packages unsigned when signing is disabled",
            "PackageBuilder rejects a source checksum mismatch without committing srcdir",
            "PackageBuilder extracts source archives into srcdir",
            "PackageBuilder extracts fish source archive duplicate regular files using the last entry",
            "PackageBuilder rejects duplicate source archive entries with conflicting types",
            "PackageBuilder overlays source archives",
            "PackageBuilder standalone",
            "PackageBuilder detects source archives by content including zip and tar zstd",
            "PackageBuilder preserves literal backslashes in GStreamer source archive filenames",
            "PackageBuilder rejects source archive traversal even alongside literal backslashes",
            "PackageBuilder extracts an extensionless source over its matching archive root",
            "PackageBuilder preserves source archive modification timestamps",
            "PackageBuilder extracts VSIX sources into srcdir",
            "PackageBuilder rebases Zoom absolute source archive link inside srcdir",
            "PackageBuilder rejects source archive links that escape the extraction root",
            "PackageBuilder rejects source archive link destination collisions",
            "PackageBuilder extracts Debian sources before package steps",
            "PackageBuilder honors noextract for Debian sources",
            "PackageBuilder downloads renamed file sources before build steps",
            "PackageBuilder rejects unsupported source protocols",
            "PackageBuilder cancels source preparation without committing srcdir",
            "PackageBuilder runs relative VCS paths from srcdir before pkgver",
            "PackageBuilder resolves relative Git submodules after staging cleanup",
            "PackageBuilder verifies real checksums for pinned VCS sources",
            "PackageBuilder applies generic patch arrays and propagates dynamic pkgver",
            "PackageBuilder rejects invalid dynamic pkgver output",
            "PackageBuilder tees stdout and stderr to a successful durable log",
            "PackageBuilder retains failed and cancelled build logs",
            "PackageBuilder fails before PKGBUILD execution when log destination is unusable",
            "PackageBuilder reports failure when a step exits non-zero",
            "PackageBuilder builds a metapackage without execution steps",
            "PackageBuilder builds all requested split members after shared steps run once",
            "PackageBuilder keeps shared split builds under the global pkgname",
            "PackageBuilder preserves selected split metadata in PKGINFO",
            "PackageBuilder isolates unset metadata between split members",
            "PackageBuilder enforces makepkg package function contracts",
            "PackageBuilder rejects wrong metadata types and skips unsupported split architectures",
            "PackageBuilder honors check and overwrite policies",
            "PackageBuilder cleans work directories only after successful configured builds",
            "PackageBuilder rolls back completed split artifacts when a later member fails",
            "PackageBuilder builds a real package from the repository PKGBUILD-bin",
            "PackageBuilder wraps lifecycle steps through the sandbox wrapper when enabled",
            "PackageBuilder records a sandbox hint when a confined step fails",
            "sandbox policy denies paths outside the allow-list",
            "fullAccessMaskForAbi grows with the ABI version",
            "parseWrapperArguments splits policy paths and child argv",
            "parseWrapperArguments rejects malformed wrapper input",
            "buildWrappedCommand interleaves policy paths before the child argv",
            "archive writer preserves tree modes and symlinks while forcing root ownership",
            "archive virtual ownership is shared by package and mtree writers",
            "AUR operation-hooked public APIs compile",
            "coordinator child build arguments bind review package set and policies",
            "AUR isolated",
            "clean invoking-user build command",
            "build progress parser recognizes makepkg percentage lines",
            "build environment exports flags hosts and compiler wrapper paths",
            "native build PATH",
            "PackageBuilder uses configured PATH",
            "PackageBuilder build.env",
            "PackageBuilder reports invalid configured PATH",
            "disabled build environment removes inherited flags and hosts",
            "streaming process execution forwards stdout stderr and a final unterminated line",
            "streaming process execution delivers output before the child exits",
            "streaming process execution terminates when the shared operation is cancelled",
            ".SRCINFO dependency parser merges global selected and architecture scopes",
        },
    });
    const run_aur_tests = b.addRunArtifact(aur_tests);
    const aur_test_step = b.step("aur-test", "Run safe AUR manager and event tests");
    aur_test_step.dependOn(&run_aur_tests.step);
    const source_compression_tests = b.addTest(.{
        .name = "source-compression-test",
        .root_module = archive_mod,
        .filters = &.{"standalone compression"},
    });
    const run_source_compression_tests = b.addRunArtifact(source_compression_tests);
    aur_test_step.dependOn(&run_source_compression_tests.step);
    test_step.dependOn(&run_source_compression_tests.step);
    const source_archive_tests = b.addTest(.{
        .name = "source-archive-test",
        .root_module = archive_mod,
        .filters = &.{"archive reader"},
    });
    const run_source_archive_tests = b.addRunArtifact(source_archive_tests);
    b.step("source-archive-test", "Run source archive reader regressions").dependOn(&run_source_archive_tests.step);
    builder_test_step.dependOn(&run_source_archive_tests.step);
    test_step.dependOn(&run_source_archive_tests.step);

    const appimage_tests = b.addTest(.{
        .name = "appimage-test",
        .root_module = test_mod,
        .filters = &.{
            "environment ",
            "desktop composition",
            "launch argument",
            "configureEnvironment",
            "configureCommandLineArgs",
            "AppImage dispatcher forwards typed status and download progress",
            "AppImage classification is case insensitive and extension based",
            "AppImage desktop discovery skips files that only borrow the desktop extension",
            "AppImage desktop entry detection requires a leading Desktop Entry group",
            "AppImage icon discovery matches the Icon name and prefers the best shipped source",
            "AppImage metadata discovery rejects symlinks outside the extraction root",
            "get_update returns optional owned results for configured providers",
            "providerUpdateOrWarn",
            "get_updates returns an owned update list",
            "AppImage update manager forwards downloader progress",
            "AppImage updates honor shared cancellation",
            "update: returns false when app not found in db",
            "parse_github_response:",
            "parse_gitlab_response:",
            "updateIsAvailable:",
            "releaseTagMatches:",
            "configureUpdates:",
            "build_static_url:",
            "normalizeStaticVersion:",
            "contentTypeIsNotAppImage:",
            "zsync ",
            "configure_updates persists a normalized Forgejo release-page URL",
            "configure_updates leaves the database unchanged when Forgejo validation fails",
            "getAppImagesFromLocalDb ignores unknown fields from a newer database",
            "getAppImagesFromLocalDb leaves native database unchanged",
            "getAppImagesFromLocalDb leaves a malformed database unchanged",
            "removeAppImageFromLocalDb removes an orphaned entry by name",
            "syncAppImageMeta ",
            "installAppImage preserves an existing install when staged validation fails",
            "installAppImage atomically replaces a validated AppImage",
            "installAppImage follows a symlinked install directory",
            "installAppImage creates a missing directory beneath a symlinked parent",
            "installAppImage reads desktop metadata and icons through standard AppImage symlinks",
            "installAppImage commits and reports diagnostics when cache refreshes fail",
            "installAppImage sanitizes a bundled icon filename containing spaces",
            "installAppImage installs the entry under the desktop file name the AppImage ships",
            "installAppImage leaves a desktop entry shipped by another application alone",
            "installAppImage removes an entry superseded by the shipped desktop file name",
            "cache refresh reports a missing optional utility without failing",
            "installAppImage restores the previous binary when database commit fails",
            "writeDesktopEntry repairs omitted authoritative keys and escapes executable paths",
            "writeDesktopEntry emits unquoted TryExec for existing and omitted source keys",
            "update: automated update commits despite cache refresh failure",
            "update follows a symlinked install directory",
            "update: preserves GitHub provider configuration",
            "update: preserves stable desktop filename when display name changes",
            "update: refreshes the entry to the desktop file name the AppImage ships",
            "update: preserves Exec= field codes",
            "update: failed database commit rolls back binary and desktop",
            "update: no embedded desktop file uses fallback entry",
            "update: sync and automated update produce equivalent metadata",
        },
    });
    const run_appimage_tests = b.addRunArtifact(appimage_tests);
    const appimage_test_step = b.step("appimage-test", "Run safe AppImage parity tests");
    appimage_test_step.dependOn(&run_appimage_tests.step);

    const repo_db_tests = b.addTest(.{
        .name = "repo-db-test",
        .root_module = test_mod,
        .filters = &.{
            "pkginfo parses keys and repeated values",
            "pkginfo reads the PKGINFO entry from a package archive",
            "pkginfo rejects archives without PKGINFO",
            "package file list excludes archive root dotfiles and keeps nested dotfiles",
            "package file list is byte-sorted and deduplicated",
            "desc writes repo-add section order and omits empty sections",
            "desc includes stat size streamed sha256 and PKGINFO isize",
            "pgpsig is embedded only when requested",
            "pgpsig rejects armored and oversized signatures",
            "add creates db and files archives with a matching entry",
            "add replacement keeps both databases in lockstep",
            "add with new skips an existing identical entry without rewriting",
            "add with prevent_downgrade skips only strictly newer existing versions",
            "failed add leaves the database files unchanged",
            "remove deletes entries by package name from both databases",
            "remove of an unknown name fails without publishing",
            "removing the last entry produces valid empty databases",
            "publication keeps one old generation and refreshes the extension-less symlink",
            "remove old files deletes package and signature only after publication",
            "remove with remove old files deletes each matched package after publication",
            "lock contention fails without modifying the database",
            "database derives the files path and rejects unsupported extensions",
            "publication signs each database archive and rotates the signature into place",
            "a failed signature still publishes the database unsigned",
            "a staged signature from an aborted run is not published",
            "verify checks the signature of both database archives",
            "verify reports a missing signature as skipped",
            "verify stops at an unusable signature",
        },
    });
    const run_repo_db_tests = b.addRunArtifact(repo_db_tests);
    const repo_db_test_step = b.step("repo-db-test", "Run repository database tests");
    repo_db_test_step.dependOn(&run_repo_db_tests.step);

    // Just like flags, top level steps are also listed in the `--help` menu.
    //
    // The Zig build system is entirely implemented in userland, which means
    // that it cannot hook into private compiler APIs. All compilation work
    // orchestrated by the build system will result in other Zig compiler
    // subcommands being invoked with the right flags defined. You can observe
    // these invocations when one fails (or you pass a flag to increase
    // verbosity) to validate assumptions and diagnose problems.
    //
    // Lastly, the Zig build system is relatively simple and self-contained,
    // and reading its source code will allow you to master it.
}
