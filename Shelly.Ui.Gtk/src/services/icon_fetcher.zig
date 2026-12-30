const std = @import("std");
const diagnostics = @import("diagnostics");
const HttpClient = @import("ShellyHttp");
const Io = std.Io;
const flate = std.compress.flate;
const runtime = @import("runtime.zig");
const xdg_paths = @import("xdg_paths.zig").xdg_paths;
const RELEASE_URL = "https://api.github.com/repos/Seafoam-Labs/shelly-icon-stream/releases/latest";
const USER_AGENT = "shelly-notifications";
const LOCK_FILE_NAME = ".shelly-icons.lock";
const STAGING_PREFIX = ".shelly-icons.tmp-";
const BACKUP_PREFIX = ".shelly-icons.bak-";
const HASH_FILE_NAME = ".hash";
const MAX_UNIQUE_ATTEMPTS = 8;

const Transport = struct {
    context: *anyopaque,
    fetch: *const fn (
        context: *anyopaque,
        allocator: std.mem.Allocator,
        io: Io,
        url: []const u8,
        extra_headers: []const std.http.Header,
    ) anyerror![]u8,
};

const Asset = struct {
    name: []const u8 = "",
    digest: []const u8 = "",
    browser_download_url: []const u8 = "",
};
const Release = struct {
    tarball_url: []const u8 = "",
    assets: []Asset = &.{},
};

pub const IconDownloadService = struct {
    allocator: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    fetcher: ?Transport = null,

    pub fn init(allocator: std.mem.Allocator, io: Io) IconDownloadService {
        return initWithEnv(allocator, io, runtime.environ_map);
    }

    fn initWithEnv(
        allocator: std.mem.Allocator,
        io: Io,
        env: *const std.process.Environ.Map,
    ) IconDownloadService {
        return .{ .allocator = allocator, .io = io, .env = env };
    }

    fn cache_folder(self: *IconDownloadService) ![]u8 {
        const a = self.allocator;
        const data_home = try xdg_paths.xdgDataHome(a, self.env);
        defer a.free(data_home);
        return std.fs.path.join(a, &.{ data_home, "shelly-icons" });
    }

    fn remove_cached_icons(self: *IconDownloadService) !void {
        const icon_folder = try self.cache_folder();
        defer self.allocator.free(icon_folder);

        const parent_path = std.fs.path.dirname(icon_folder) orelse ".";
        const cache_name = std.fs.path.basename(icon_folder);
        var parent = try Io.Dir.cwd().createDirPathOpen(self.io, parent_path, .{});
        defer parent.close(self.io);

        var lock_file = try lockCache(parent, self.io);
        defer {
            lock_file.unlock(self.io);
            lock_file.close(self.io);
        }

        try parent.deleteTree(self.io, cache_name);
    }

    fn download_unpack_icons(self: *IconDownloadService) !bool {
        const a = self.allocator;
        const io = self.io;

        const icon_folder = try self.cache_folder();
        defer a.free(icon_folder);

        const parent_path = std.fs.path.dirname(icon_folder) orelse ".";
        const cache_name = std.fs.path.basename(icon_folder);
        var parent = try Io.Dir.cwd().createDirPathOpen(io, parent_path, .{});
        defer parent.close(io);

        var lock_file = try lockCache(parent, io);
        defer {
            lock_file.unlock(io);
            lock_file.close(io);
        }

        const release_json = try self.http_get(RELEASE_URL, &.{
            .{ .name = "Accept", .value = "application/vnd.github+json" },
        });
        defer a.free(release_json);

        const parsed = try std.json.parseFromSlice(Release, a, release_json, .{
            .ignore_unknown_fields = true,
        });
        defer parsed.deinit();
        const release = parsed.value;

        var chosen: ?Asset = null;
        for (release.assets) |asset| {
            if (std.mem.endsWith(u8, asset.name, ".tar.gz") and asset.digest.len > 0) {
                chosen = asset;
                break;
            }
        }

        if (chosen) |asset| {
            if (readCachedHash(parent, io, cache_name, a)) |current| {
                defer a.free(current);
                if (std.mem.eql(
                    u8,
                    std.mem.trim(u8, current, " \n\r\t"),
                    std.mem.trim(u8, asset.digest, " \n\r\t"),
                )) {
                    std.log.info("icons: hash matches, skipping download", .{});
                    return true;
                }
            } else {
                std.log.info("Could not read the icon-cache version file.", .{});
            }
        }

        const download_url = if (chosen) |asset|
            (if (asset.browser_download_url.len > 0) asset.browser_download_url else release.tarball_url)
        else
            release.tarball_url;
        if (download_url.len == 0) return false;

        const tar_gz = try self.http_get(download_url, &.{});
        defer a.free(tar_gz);

        const digest: ?[]const u8 = if (chosen) |asset| asset.digest else null;
        try installArchive(a, io, parent, cache_name, tar_gz, digest);

        return true;
    }

    fn http_get(self: *IconDownloadService, url: []const u8, extra_headers: []const std.http.Header) ![]u8 {
        if (self.fetcher) |fetcher| {
            return fetcher.fetch(fetcher.context, self.allocator, self.io, url, extra_headers);
        }

        var client: HttpClient = .{ .allocator = self.allocator, .io = self.io };
        defer client.deinit();

        var aw = std.Io.Writer.Allocating.init(self.allocator);
        defer aw.deinit();

        const result = try client.fetch(.{
            .location = .{ .url = url },
            .method = .GET,
            .headers = .{ .user_agent = .{ .override = USER_AGENT } },
            .extra_headers = extra_headers,
            .response_writer = &aw.writer,
        });

        switch (result.status) {
            .ok => {
                std.log.info("Downloaded application icons from {0f}.", .{diagnostics.safe(url)});
                return aw.toOwnedSlice();
            },
            else => {
                std.debug.print("Could not download application icons from {0f}: the server returned HTTP {1d}.\n", .{ diagnostics.safe(url), @backingInt(result.status) });
                return error.HttpError;
            },
        }
    }
};

fn lockCache(parent: Io.Dir, io: Io) !Io.File {
    var file = try parent.createFile(io, LOCK_FILE_NAME, .{ .read = true, .truncate = false });
    errdefer file.close(io);
    try file.lock(io, .exclusive);
    return file;
}

fn uniqueName(allocator: std.mem.Allocator, io: Io, prefix: []const u8) ![]u8 {
    var random: [16]u8 = undefined;
    io.random(&random);
    const hex = std.fmt.bytesToHex(random, .lower);
    return std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, hex });
}

fn createStagingDir(parent: Io.Dir, io: Io, allocator: std.mem.Allocator) ![]u8 {
    for (0..MAX_UNIQUE_ATTEMPTS) |_| {
        const name = try uniqueName(allocator, io, STAGING_PREFIX);
        parent.createDir(io, name, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {
                allocator.free(name);
                continue;
            },
            else => {
                allocator.free(name);
                return err;
            },
        };
        return name;
    }
    return error.PathAlreadyExists;
}

fn readCachedHash(
    parent: Io.Dir,
    io: Io,
    cache_name: []const u8,
    allocator: std.mem.Allocator,
) ?[]u8 {
    var dir = parent.openDir(io, cache_name, .{}) catch return null;
    defer dir.close(io);
    return dir.readFileAlloc(io, HASH_FILE_NAME, allocator, .limited(4096)) catch null;
}

fn cacheExists(parent: Io.Dir, io: Io, cache_name: []const u8) !bool {
    _ = parent.statFile(io, cache_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

fn writeHash(io: Io, dir: Io.Dir, digest: []const u8) !void {
    dir.deleteFile(io, HASH_FILE_NAME) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    try dir.writeFile(io, .{
        .sub_path = HASH_FILE_NAME,
        .data = digest,
        .flags = .{ .exclusive = true },
    });
}

fn installArchive(
    allocator: std.mem.Allocator,
    io: Io,
    parent: Io.Dir,
    cache_name: []const u8,
    tar_gz: []const u8,
    digest: ?[]const u8,
) !void {
    const staging_name = try createStagingDir(parent, io, allocator);
    defer allocator.free(staging_name);
    var staging_present = true;
    errdefer {
        if (staging_present) {
            parent.deleteTree(io, staging_name) catch |err| {
                std.log.warn("Could not remove the temporary application icons directory. {0s}\n\nTechnical details: {1s}", .{ diagnostics.cause(err), @errorName(err) });
            };
        }
    }

    {
        var staging = try parent.openDir(io, staging_name, .{});
        defer staging.close(io);
        try unpack(io, staging, tar_gz);
        if (digest) |hash| {
            if (hash.len > 0) try writeHash(io, staging, hash);
        }
    }

    try swapStaging(parent, io, allocator, cache_name, staging_name);
    staging_present = false;
}

fn swapStaging(
    parent: Io.Dir,
    io: Io,
    allocator: std.mem.Allocator,
    cache_name: []const u8,
    staging_name: []const u8,
) !void {
    const existing = try cacheExists(parent, io, cache_name);

    var backup_name: ?[]u8 = null;
    defer {
        if (backup_name) |name| allocator.free(name);
    }
    var moved_existing = false;
    errdefer {
        if (moved_existing) {
            parent.rename(backup_name.?, parent, cache_name, io) catch |err| {
                std.log.err("Could not restore the previous application icons cache. {0s}\n\nTechnical details: {1s}", .{ diagnostics.cause(err), @errorName(err) });
            };
        }
    }

    if (existing) {
        backup_name = try uniqueName(allocator, io, BACKUP_PREFIX);
        try parent.rename(cache_name, parent, backup_name.?, io);
        moved_existing = true;
    }

    try parent.rename(staging_name, parent, cache_name, io);
    moved_existing = false;

    if (backup_name) |name| {
        parent.deleteTree(io, name) catch |err| {
            std.log.warn("Could not remove the previous application icons cache. {0s}\n\nTechnical details: {1s}", .{ diagnostics.cause(err), @errorName(err) });
        };
    }
}

fn unpack(io: Io, dir: Io.Dir, tar_gz: []const u8) !void {
    var src = Io.Reader.fixed(tar_gz);
    var window: [flate.max_window_len]u8 = undefined;
    var dec = flate.Decompress.init(&src, .gzip, &window);
    try std.tar.extract(io, dir, &dec.reader, .{});
}

pub fn downloadIconsInBackground(allocator: std.mem.Allocator, io: Io, icons_enabled: bool) void {
    const thread = std.Thread.spawn(.{}, worker, .{ allocator, io, icons_enabled }) catch |e| {
        std.debug.print("Could not start downloading application icons. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(e), @errorName(e) });
        return;
    };
    thread.detach();
}

fn worker(allocator: std.mem.Allocator, io: Io, icons_enabled: bool) void {
    syncIcons(allocator, io, runtime.environ_map, icons_enabled);
}

fn syncIcons(
    allocator: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    icons_enabled: bool,
) void {
    var svc = IconDownloadService.initWithEnv(allocator, io, env);
    if (!icons_enabled) {
        svc.remove_cached_icons() catch |e| {
            std.debug.print("Could not remove the cached application icons. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(e), @errorName(e) });
        };
        return;
    }
    _ = svc.download_unpack_icons() catch |e| {
        std.debug.print("Could not download application icons. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(e), @errorName(e) });
    };
}

const testing = std.testing;

const TEST_ASSET_URL = "https://example.invalid/shelly-icon-stream-0.1.6.tar.gz";
const NEW_DIGEST = "sha256:703e57de1fe886598e5972716e04b3aaccd1eb93948cceefec5ea80f3dada632";
const OLD_DIGEST = "sha256:718217767095ba389f9be27176609f119b7fff474a5e6f9877c4bebdbb9cec15";
const TEST_RELEASE_JSON =
    "{\"tarball_url\":\"https://example.invalid/source.tar.gz\",\"assets\":[{\"name\":\"shelly-icon-stream-0.1.6.tar.gz\",\"digest\":\"" ++
    NEW_DIGEST ++
    "\",\"browser_download_url\":\"" ++ TEST_ASSET_URL ++ "\"}]}";

const FakeTransport = struct {
    release_json: []const u8 = TEST_RELEASE_JSON,
    asset_body: []const u8 = "",
    release_fails: bool = false,
    asset_fails: bool = false,
    release_requests: usize = 0,
    asset_requests: usize = 0,

    fn transport(self: *FakeTransport) Transport {
        return .{ .context = self, .fetch = fetch };
    }

    fn fetch(
        context: *anyopaque,
        allocator: std.mem.Allocator,
        io: Io,
        url: []const u8,
        extra_headers: []const std.http.Header,
    ) anyerror![]u8 {
        _ = io;
        _ = extra_headers;
        const self: *FakeTransport = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, url, RELEASE_URL)) {
            self.release_requests += 1;
            if (self.release_fails) return error.HttpError;
            return allocator.dupe(u8, self.release_json);
        }
        if (std.mem.eql(u8, url, TEST_ASSET_URL)) {
            self.asset_requests += 1;
            if (self.asset_fails) return error.HttpError;
            return allocator.dupe(u8, self.asset_body);
        }
        return error.UnexpectedRequest;
    }
};

const CacheFixture = struct {
    tmp: testing.TmpDir,
    env: std.process.Environ.Map,

    fn init() !CacheFixture {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        var env: std.process.Environ.Map = .init(testing.allocator);
        errdefer env.deinit();
        const data_home = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        defer testing.allocator.free(data_home);
        try env.put("XDG_DATA_HOME", data_home);
        return .{ .tmp = tmp, .env = env };
    }

    fn deinit(self: *CacheFixture) void {
        self.env.deinit();
        self.tmp.cleanup();
    }

    fn service(self: *CacheFixture, fake: *FakeTransport) IconDownloadService {
        var svc = IconDownloadService.initWithEnv(testing.allocator, testing.io, &self.env);
        svc.fetcher = fake.transport();
        return svc;
    }

    fn seedCache(self: *CacheFixture, manifest: []const u8, hash: ?[]const u8) !void {
        try self.tmp.dir.createDirPath(testing.io, "shelly-icons/src");
        try self.tmp.dir.writeFile(testing.io, .{
            .sub_path = "shelly-icons/manifest.json",
            .data = manifest,
        });
        try self.tmp.dir.writeFile(testing.io, .{
            .sub_path = "shelly-icons/old.txt",
            .data = "old cache",
        });
        if (hash) |value| {
            try self.tmp.dir.writeFile(testing.io, .{
                .sub_path = "shelly-icons/.hash",
                .data = value,
            });
        }
    }

    fn expectNoLeftovers(self: *CacheFixture) !void {
        var it = self.tmp.dir.iterate();
        while (try it.next(testing.io)) |entry| {
            if (std.mem.startsWith(u8, entry.name, STAGING_PREFIX) or
                std.mem.startsWith(u8, entry.name, BACKUP_PREFIX))
            {
                std.debug.print("unexpected cache leftover: {s}\n", .{entry.name});
                return error.TestUnexpectedResult;
            }
        }
    }
};

fn makeArchive(allocator: std.mem.Allocator, manifest: []const u8) ![]u8 {
    var tar_buf = try std.Io.Writer.Allocating.initCapacity(allocator, 4096);
    defer tar_buf.deinit();
    var tar: std.tar.Writer = .{ .underlying_writer = &tar_buf.writer };
    try tar.writeFileBytes("manifest.json", manifest, .{ .mode = 0o644 });
    try tar.writeFileBytes("LICENSE", "license text", .{ .mode = 0o644 });
    try tar.writeFileBytes("src/app.svg", "<svg/>", .{ .mode = 0o644 });
    try tar.finishPedantically();

    var gz_buf = try std.Io.Writer.Allocating.initCapacity(allocator, 64 * 1024);
    errdefer gz_buf.deinit();
    var window: [flate.max_window_len]u8 = undefined;
    var compressor = try flate.Compress.init(&gz_buf.writer, &window, .gzip, .default);
    try compressor.writer.writeAll(tar_buf.written());
    try compressor.finish();
    return gz_buf.toOwnedSlice();
}

test "icon cache installs into an empty data directory" {
    var fixture = try CacheFixture.init();
    defer fixture.deinit();

    const archive = try makeArchive(testing.allocator, "{\"version\":\"0.1.6\"}");
    defer testing.allocator.free(archive);

    var fake: FakeTransport = .{ .asset_body = archive };
    var svc = fixture.service(&fake);
    try testing.expect(try svc.download_unpack_icons());
    try testing.expectEqual(@as(usize, 1), fake.release_requests);
    try testing.expectEqual(@as(usize, 1), fake.asset_requests);

    const manifest = try fixture.tmp.dir.readFileAlloc(testing.io, "shelly-icons/manifest.json", testing.allocator, .limited(4096));
    defer testing.allocator.free(manifest);
    try testing.expectEqualStrings("{\"version\":\"0.1.6\"}", manifest);

    const hash = try fixture.tmp.dir.readFileAlloc(testing.io, "shelly-icons/.hash", testing.allocator, .limited(4096));
    defer testing.allocator.free(hash);
    try testing.expectEqualStrings(NEW_DIGEST, hash);

    const icon = try fixture.tmp.dir.readFileAlloc(testing.io, "shelly-icons/src/app.svg", testing.allocator, .limited(4096));
    defer testing.allocator.free(icon);
    try testing.expectEqualStrings("<svg/>", icon);
    try fixture.expectNoLeftovers();
}

test "icon cache replaces an existing cache on upgrade" {
    var fixture = try CacheFixture.init();
    defer fixture.deinit();
    try fixture.seedCache("{\"version\":\"0.1.5\"}", OLD_DIGEST);

    const archive = try makeArchive(testing.allocator, "{\"version\":\"0.1.6\"}");
    defer testing.allocator.free(archive);

    var fake: FakeTransport = .{ .asset_body = archive };
    var svc = fixture.service(&fake);
    try testing.expect(try svc.download_unpack_icons());

    const manifest = try fixture.tmp.dir.readFileAlloc(testing.io, "shelly-icons/manifest.json", testing.allocator, .limited(4096));
    defer testing.allocator.free(manifest);
    try testing.expectEqualStrings("{\"version\":\"0.1.6\"}", manifest);

    const hash = try fixture.tmp.dir.readFileAlloc(testing.io, "shelly-icons/.hash", testing.allocator, .limited(4096));
    defer testing.allocator.free(hash);
    try testing.expectEqualStrings(NEW_DIGEST, hash);

    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "shelly-icons/old.txt", .{}));
    try fixture.expectNoLeftovers();
}

test "icon cache skips the archive download when the digest matches" {
    var fixture = try CacheFixture.init();
    defer fixture.deinit();
    try fixture.seedCache("{\"version\":\"0.1.6\"}", NEW_DIGEST);

    var fake: FakeTransport = .{ .asset_body = "not used" };
    var svc = fixture.service(&fake);
    try testing.expect(try svc.download_unpack_icons());
    try testing.expectEqual(@as(usize, 1), fake.release_requests);
    try testing.expectEqual(@as(usize, 0), fake.asset_requests);

    const manifest = try fixture.tmp.dir.readFileAlloc(testing.io, "shelly-icons/manifest.json", testing.allocator, .limited(4096));
    defer testing.allocator.free(manifest);
    try testing.expectEqualStrings("{\"version\":\"0.1.6\"}", manifest);
}

test "icon cache keeps the previous cache when release lookup fails" {
    var fixture = try CacheFixture.init();
    defer fixture.deinit();
    try fixture.seedCache("{\"version\":\"0.1.5\"}", OLD_DIGEST);

    var fake: FakeTransport = .{ .release_fails = true };
    var svc = fixture.service(&fake);
    try testing.expectError(error.HttpError, svc.download_unpack_icons());
    try testing.expectEqual(@as(usize, 0), fake.asset_requests);

    const manifest = try fixture.tmp.dir.readFileAlloc(testing.io, "shelly-icons/manifest.json", testing.allocator, .limited(4096));
    defer testing.allocator.free(manifest);
    try testing.expectEqualStrings("{\"version\":\"0.1.5\"}", manifest);

    const hash = try fixture.tmp.dir.readFileAlloc(testing.io, "shelly-icons/.hash", testing.allocator, .limited(4096));
    defer testing.allocator.free(hash);
    try testing.expectEqualStrings(OLD_DIGEST, hash);
    try fixture.expectNoLeftovers();
}

test "icon cache keeps the previous cache when the archive download fails" {
    var fixture = try CacheFixture.init();
    defer fixture.deinit();
    try fixture.seedCache("{\"version\":\"0.1.5\"}", OLD_DIGEST);

    var fake: FakeTransport = .{ .asset_fails = true };
    var svc = fixture.service(&fake);
    try testing.expectError(error.HttpError, svc.download_unpack_icons());

    const manifest = try fixture.tmp.dir.readFileAlloc(testing.io, "shelly-icons/manifest.json", testing.allocator, .limited(4096));
    defer testing.allocator.free(manifest);
    try testing.expectEqualStrings("{\"version\":\"0.1.5\"}", manifest);

    const hash = try fixture.tmp.dir.readFileAlloc(testing.io, "shelly-icons/.hash", testing.allocator, .limited(4096));
    defer testing.allocator.free(hash);
    try testing.expectEqualStrings(OLD_DIGEST, hash);
    try fixture.expectNoLeftovers();
}

test "icon cache keeps the previous cache when extraction fails" {
    var fixture = try CacheFixture.init();
    defer fixture.deinit();
    try fixture.seedCache("{\"version\":\"0.1.5\"}", OLD_DIGEST);

    var fake: FakeTransport = .{ .asset_body = "not a gzip archive" };
    var svc = fixture.service(&fake);
    if (svc.download_unpack_icons()) |_| {
        return error.TestExpectedError;
    } else |_| {}

    const manifest = try fixture.tmp.dir.readFileAlloc(testing.io, "shelly-icons/manifest.json", testing.allocator, .limited(4096));
    defer testing.allocator.free(manifest);
    try testing.expectEqualStrings("{\"version\":\"0.1.5\"}", manifest);

    const hash = try fixture.tmp.dir.readFileAlloc(testing.io, "shelly-icons/.hash", testing.allocator, .limited(4096));
    defer testing.allocator.free(hash);
    try testing.expectEqualStrings(OLD_DIGEST, hash);
    try fixture.expectNoLeftovers();
}

test "icon cache restores the previous cache when the swap fails" {
    var fixture = try CacheFixture.init();
    defer fixture.deinit();
    try fixture.seedCache("{\"version\":\"0.1.5\"}", OLD_DIGEST);

    try testing.expectError(
        error.FileNotFound,
        swapStaging(fixture.tmp.dir, testing.io, testing.allocator, "shelly-icons", ".shelly-icons.tmp-missing"),
    );

    const manifest = try fixture.tmp.dir.readFileAlloc(testing.io, "shelly-icons/manifest.json", testing.allocator, .limited(4096));
    defer testing.allocator.free(manifest);
    try testing.expectEqualStrings("{\"version\":\"0.1.5\"}", manifest);

    const hash = try fixture.tmp.dir.readFileAlloc(testing.io, "shelly-icons/.hash", testing.allocator, .limited(4096));
    defer testing.allocator.free(hash);
    try testing.expectEqualStrings(OLD_DIGEST, hash);
    try fixture.expectNoLeftovers();
}

test "icon cache replaces a symlinked cache without writing through it" {
    var fixture = try CacheFixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDirPath(testing.io, "real-cache");
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = "real-cache/manifest.json",
        .data = "{\"version\":\"0.1.5\"}",
    });
    try fixture.tmp.dir.writeFile(testing.io, .{
        .sub_path = "real-cache/.hash",
        .data = OLD_DIGEST,
    });
    try fixture.tmp.dir.symLink(testing.io, "real-cache", "shelly-icons", .{ .is_directory = true });

    const archive = try makeArchive(testing.allocator, "{\"version\":\"0.1.6\"}");
    defer testing.allocator.free(archive);

    var fake: FakeTransport = .{ .asset_body = archive };
    var svc = fixture.service(&fake);
    try testing.expect(try svc.download_unpack_icons());

    const real_manifest = try fixture.tmp.dir.readFileAlloc(testing.io, "real-cache/manifest.json", testing.allocator, .limited(4096));
    defer testing.allocator.free(real_manifest);
    try testing.expectEqualStrings("{\"version\":\"0.1.5\"}", real_manifest);

    const real_hash = try fixture.tmp.dir.readFileAlloc(testing.io, "real-cache/.hash", testing.allocator, .limited(4096));
    defer testing.allocator.free(real_hash);
    try testing.expectEqualStrings(OLD_DIGEST, real_hash);

    const stat = try fixture.tmp.dir.statFile(testing.io, "shelly-icons", .{ .follow_symlinks = false });
    try testing.expectEqual(Io.File.Kind.directory, stat.kind);

    const manifest = try fixture.tmp.dir.readFileAlloc(testing.io, "shelly-icons/manifest.json", testing.allocator, .limited(4096));
    defer testing.allocator.free(manifest);
    try testing.expectEqualStrings("{\"version\":\"0.1.6\"}", manifest);
    try fixture.expectNoLeftovers();
}

test "disabling icons removes the cached icon bundle" {
    var fixture = try CacheFixture.init();
    defer fixture.deinit();
    try fixture.seedCache("{\"version\":\"0.1.6\"}", NEW_DIGEST);

    syncIcons(testing.allocator, testing.io, &fixture.env, false);

    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "shelly-icons", .{}));
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(testing.io, "shelly-icons/manifest.json", .{}));
    try fixture.expectNoLeftovers();
}
