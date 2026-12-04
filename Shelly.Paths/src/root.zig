//! Distribution defaults only. Configuration and explicit API options override these.
const devario = @import("path_options").devario;
pub const profile = if (devario) "devario" else "pacman";
pub const config_file = if (devario) "/etc/shelly.conf" else "/etc/pacman.conf";
pub const config_directory = if (devario) "/etc/shelly.d" else "/etc/pacman.d";
pub const database = if (devario) "/var/lib/shelly" else "/var/lib/pacman";
pub const cache = if (devario) "/var/cache/shelly/pkg" else "/var/cache/pacman/pkg";
pub const keyring = config_directory ++ "/gnupg";
pub const keyring_bundles = if (devario) "/usr/share/shelly/keyrings" else "/usr/share/pacman/keyrings";
pub const mirrorlist = config_directory ++ "/mirrorlist";
pub const log = "/var/log/shelly.log";
// Preserve the legacy bootstrap log for the default profile.
pub const bootstrap_log = if (devario) log else "/var/log/pacman.log";
pub const system_hooks = if (devario) "/usr/share/rlpm/hooks" else "/usr/share/libalpm/hooks";
pub const admin_hooks = config_directory ++ "/hooks";
pub const hook_directories = [_][:0]const u8{ system_hooks, admin_hooks };

/// Root-provisioning scan list for an Arch (pacman-profile) build using the
/// rlpm backend: also scan the rlpm system convention so packages that ship
/// only rlpm hooks initialize. Later directories win for same-named hooks,
/// so the profile's own system and admin directories keep precedence.
/// Only meaningful under the pacman profile; the selector below guards it.
pub const arch_rlpm_provisioning_hook_directories = [_][:0]const u8{
    "/usr/share/rlpm/hooks",
    system_hooks,
    admin_hooks,
};

/// Root-provisioning defaults. Only an Arch build running the rlpm backend
/// widens the scan; every other profile/backend combination keeps the
/// profile defaults. Normal transactions never use this.
pub fn provisioningHookDirectories(rlpm_backend: bool) []const [:0]const u8 {
    if (!devario and rlpm_backend) return &arch_rlpm_provisioning_hook_directories;
    return &hook_directories;
}

test "profile defaults keep administrator hooks after system hooks" {
    const std = @import("std");
    try std.testing.expectEqualStrings(admin_hooks, hook_directories[1]);
    try std.testing.expectEqualStrings(if (devario) "/etc/shelly.conf" else "/etc/pacman.conf", config_file);
    try std.testing.expectEqualStrings(if (devario) "/var/lib/shelly" else "/var/lib/pacman", database);
}

test "provisioning hook directories widen only for Arch rlpm builds" {
    const std = @import("std");
    const defaults = provisioningHookDirectories(false);
    try std.testing.expectEqual(hook_directories.len, defaults.len);
    for (hook_directories, defaults) |expected, actual|
        try std.testing.expectEqualStrings(expected, actual);

    const rlpm = provisioningHookDirectories(true);
    if (devario) {
        // Devario never widens; rlpm is already its system convention.
        try std.testing.expectEqual(hook_directories.len, rlpm.len);
        for (hook_directories, rlpm) |expected, actual|
            try std.testing.expectEqualStrings(expected, actual);
    } else {
        try std.testing.expectEqual(@as(usize, 3), rlpm.len);
        try std.testing.expectEqualStrings("/usr/share/rlpm/hooks", rlpm[0]);
        try std.testing.expectEqualStrings(system_hooks, rlpm[1]);
        try std.testing.expectEqualStrings(admin_hooks, rlpm[2]);
    }
}
