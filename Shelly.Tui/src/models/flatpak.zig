const std = @import("std");

pub const InstallLevel = enum(u8) {
    system = 0,
    user = 1,
};

pub const Remote = struct {
    Name: []const u8 = "",
    Url: []const u8 = "",
    Scope: InstallLevel = .system,
};

pub const FlatpakKind = enum(u8) {
    app = 0,
    runtime = 1,
};

pub const Flatpak = struct {
    Arch: []const u8 = "",
    Branch: []const u8 = "",
    Summary: []const u8 = "",
    Ref: []const u8 = "",
    FullRef: []const u8 = "",
    InstallationId: []const u8 = "",
    Id: []const u8 = "",
    Name: []const u8 = "",
    Version: []const u8 = "",
    Remote: []const u8 = "",
    Kind: FlatpakKind = .app,
    InstalledSize: i64 = 0,
    InstallLevel: InstallLevel = .system,
    /// Catalog metadata copied by the TUI when both lists are available.
    Urls: AppstreamUrls = .{},
};

pub const FlatpakSearchResponse = struct {
    hits: []Hit = &.{},
    query: []const u8 = "",
    hitsPerPage: u32 = 0,
    page: u32 = 0,
    totalPages: u32 = 0,
    totalHits: u32 = 0,
};

pub const Hit = struct {
    name: []const u8 = "",
    keywords: []const []const u8 = &.{},
    summary: []const u8 = "",
    description: []const u8 = "",
    id: []const u8 = "",
    type: []const u8 = "",
    project_license: []const u8 = "",
    app_id: []const u8 = "",
    main_categories: []const []const u8 = &.{},
    developer_name: []const u8 = "",
    verification_verified: bool = false,
    verification_method: ?[]const u8 = null,
    remote: []const u8 = "",
    download_size: i64 = 0,
    installed_size: i64 = 0,
    /// Null when the CLI could not read the remote reference, which is not the
    /// same as an app that declares no permissions.
    permissions: ?[]const []const u8 = null,
};

pub const AppstreamImage = struct {
    Type: []const u8 = "",
    Url: []const u8 = "",
    Width: i32 = 0,
    Height: i32 = 0,
};

pub const AppstreamScreenshot = struct {
    Caption: []const u8 = "",
    IsDefault: bool = false,
    Images: []const AppstreamImage = &.{},
};

pub const AppstreamUrls = struct {
    homepage: []const u8 = "",
    bugtracker: []const u8 = "",
    donation: []const u8 = "",
    translate: []const u8 = "",
    vcs_browser: []const u8 = "",
    help: []const u8 = "",
    faq: []const u8 = "",
    contact: []const u8 = "",
    contribute: []const u8 = "",
    media: []const u8 = "",
};

pub const AppstreamRelease = struct {
    Version: []const u8 = "",
    Type: []const u8 = "",
    Timestamp: i64 = 0,
    Description: []const u8 = "",
};

pub const AppstreamApp = struct {
    /// Derived by the TUI from installed application IDs in either scope.
    Installed: bool = false,
    Id: []const u8 = "",
    Name: []const u8 = "",
    Summary: []const u8 = "",
    Description: []const u8 = "",
    Type: []const u8 = "",
    ProjectLicense: []const u8 = "",
    DeveloperName: []const u8 = "",
    Categories: []const []const u8 = &.{},
    Screenshots: []const AppstreamScreenshot = &.{},
    Releases: []const AppstreamRelease = &.{},
    Urls: AppstreamUrls = .{},
    IsVerified: bool = false,
    Remotes: []const Remote = &.{},
};

pub fn catalogVersion(app: *const AppstreamApp) []const u8 {
    if (app.Releases.len == 0) return "";
    return app.Releases[0].Version;
}

test "parse AppStream app metadata" {
    const json =
        \\{"Id":"org.example.App","Name":"Example","Summary":"A useful app","Description":"Long description","Type":"desktop-application","ProjectLicense":"MIT","DeveloperName":"Example Org","Categories":["Utility"],"Keywords":["example","utility"],"Icons":[{"Type":"cached","Url":"icons/example.png","Width":128,"Height":128,"Scale":2}],"Screenshots":[{"Caption":"Main window","IsDefault":true,"Images":[{"Type":"source","Url":"https://example.test/screenshot.png","Width":1920,"Height":1080}]}],"Releases":[{"Version":"1.2.3","Type":"stable","Timestamp":1735689600,"Description":"First release"}],"Urls":{"homepage":"https://example.test"},"IsVerified":true,"VerificationMethod":"remote","Remotes":[{"Name":"flathub","Url":"https://flathub.org/repo/flathub.flatpakrepo","Scope":1}],"Extends":null,"Addons":[{"Id":"org.example.App.Locale","Name":"Translations"}]}
    ;
    const parsed = try std.json.parseFromSlice(AppstreamApp, std.testing.allocator, json, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    defer parsed.deinit();

    try std.testing.expectEqualStrings("org.example.App", parsed.value.Id);
    try std.testing.expectEqualStrings("Example", parsed.value.Name);
    try std.testing.expect(parsed.value.Screenshots[0].IsDefault);
    try std.testing.expectEqualStrings("https://example.test/screenshot.png", parsed.value.Screenshots[0].Images[0].Url);
    try std.testing.expectEqualStrings("https://example.test", parsed.value.Urls.homepage);
    try std.testing.expectEqualStrings("Long description", parsed.value.Description);
    try std.testing.expectEqualStrings("1.2.3", catalogVersion(&parsed.value));
    try std.testing.expectEqual(InstallLevel.user, parsed.value.Remotes[0].Scope);
}

test "parse AppStream URL metadata and ignore unknown URL types" {
    const json =
        \\{"Id":"org.example.App","Urls":{"homepage":"https://example.test","bugtracker":"https://example.test/issues","donation":"https://example.test/donate","custom":"https://example.test/custom"}}
    ;
    const parsed = try std.json.parseFromSlice(AppstreamApp, std.testing.allocator, json, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    defer parsed.deinit();

    try std.testing.expectEqualStrings("https://example.test", parsed.value.Urls.homepage);
    try std.testing.expectEqualStrings("https://example.test/issues", parsed.value.Urls.bugtracker);
    try std.testing.expectEqualStrings("https://example.test/donate", parsed.value.Urls.donation);
    try std.testing.expectEqualStrings("", parsed.value.Urls.contact);
}

test "AppStream app metadata defaults missing optional fields" {
    const parsed = try std.json.parseFromSlice(AppstreamApp, std.testing.allocator, "{\"Id\":\"org.example.Minimal\"}", .{});
    defer parsed.deinit();

    try std.testing.expectEqualStrings("org.example.Minimal", parsed.value.Id);
    try std.testing.expectEqualStrings("", parsed.value.Name);
    try std.testing.expect(!parsed.value.IsVerified);
}

test "parse Flatpak remote info metadata" {
    const json =
        \\{"hits":[{"id":"org.example.App","download_size":150997939,"installed_size":470429696,"permissions":["Context=shared:network","Context=sockets:wayland"]}]}
    ;
    const parsed = try std.json.parseFromSlice(FlatpakSearchResponse, std.testing.allocator, json, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 150997939), parsed.value.hits[0].download_size);
    try std.testing.expectEqual(@as(i64, 470429696), parsed.value.hits[0].installed_size);
    try std.testing.expectEqual(@as(usize, 2), parsed.value.hits[0].permissions.?.len);
}
