const std = @import("std");
const bindings = @import("Shelly_Ui_Gtk");
const gtk = bindings.gtk;
const glib = bindings.glib;
const gio = bindings.gio;
const gobject = bindings.gobject;
const support = @import("support.zig");
const TrayDBus = @import("../services/dbus.zig").DBus;
const size_helper = @import("../helpers/size_converts.zig").SizeConverter;

const ShellyCli = @import("../services/shelly_cli.zig").ShellyCli;
const ShellyCommands = @import("../services/shelly_operation.zig").ShellyCommands;
const sync = @import("../models/sync.zig");
const CheckUpdates = sync.CheckUpdates;
const UpdateObject = @import("../g_objects/update_object.zig").UpdateObject;
const UpdateSource = @import("../g_objects/update_object.zig").UpdateSource;
const Package = @import("../models/packages.zig").Package;
const PackageDetail = @import("package_detail.zig").PackageDetail;
const ShellyWindow = @import("../shelly_window.zig").ShellyWindow;
const translations = @import("../helpers/translations.zig");
const runtime = @import("../services/runtime.zig");
const features = @import("../services/build_features.zig");

pub const UpdatePage = extern struct {
    parent_instance: Parent,

    const Self = @This();
    pub const Parent = gtk.Box;

    pub const title: [:0]const u8 = "Update";
    pub const icon_name: [:0]const u8 = "software-update-available-symbolic";
    const resource_path = "/com/shellyorg/shelly/ui/update_page.ui";

    const Private = struct {
        content_list: *gtk.ListView,
        selected_label: *gtk.Label,
        download_label: *gtk.Label,
        refresh_button: *gtk.Button,
        native_toggle: *gtk.ToggleButton,
        aur_toggle: *gtk.ToggleButton,
        flatpak_toggle: *gtk.ToggleButton,
        updates_stack: *gtk.Stack,
        loading_page: *gtk.Box,
        list_page: *gtk.ScrolledWindow,
        empty_page: *gtk.Box,
        error_page: *gtk.Box,
        loading_spinner: *gtk.Spinner,
        error_label: *gtk.Label,
        list_store: *gio.ListStore,
        filter: *gtk.CustomFilter,
        filter_model: *gtk.FilterListModel,
        selection: *gtk.SingleSelection,
        detail_revealer: *gtk.Revealer,
        detail: *PackageDetail,
        upgrade_button: *gtk.Button,
        arena: ?*std.heap.ArenaAllocator,
        generation: u64,
        loaded: bool,
        var offset: c_int = 0;
    };

    const PageState = enum { Loading, Loaded, Fail, NoUpdates };

    const UpdateItem = struct {
        source: UpdateSource,
        name: []const u8,
        description: []const u8,
        old_version: []const u8,
        new_version: []const u8,
        size: i64,
        package: Package,
    };

    const LoadResult = struct {
        page: *Self,
        updates: []UpdateItem,
        arena: *std.heap.ArenaAllocator,
        generation: u64,
        failed: bool,
        index: usize = 0,
    };

    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "ShellyUpdatePage",
        .instanceInit = &init,
        .classInit = &Class.init,
        .parent_class = &Class.parent,
        .private = .{ .Type = Private, .offset = &Private.offset },
    });

    pub fn new() *Self {
        return gobject.ext.newInstance(Self, .{});
    }

    pub fn as(self: *Self, comptime T: type) *T {
        return gobject.ext.as(T, self);
    }

    fn priv(self: *Self) *Private {
        return gobject.ext.impl_helpers.getPrivate(self, Private, Private.offset);
    }

    fn init(self: *Self, _: *Class) callconv(.c) void {
        gtk.Widget.initTemplate(self.as(gtk.Widget));
        const p = self.priv();
        p.loaded = false;
        p.arena = null;
        p.generation = 0;

        p.list_store = gio.ListStore.new(UpdateObject.getGObjectType());
        p.filter = gtk.CustomFilter.new(&filter_update, self, null);
        p.filter_model = gtk.FilterListModel.new(p.list_store.as(gio.ListModel), p.filter.as(gtk.Filter));
        p.selection = gtk.SingleSelection.new(p.filter_model.as(gio.ListModel));
        gtk.SingleSelection.setAutoselect(p.selection, 0);
        gtk.SingleSelection.setCanUnselect(p.selection, 1);
        _ = gobject.Object.signals.notify.connect(p.selection.as(gobject.Object), *Self, &on_selection_changed, self, .{ .detail = "selected-item" });
        gtk.ListView.setModel(p.content_list, p.selection.as(gtk.SelectionModel));
        const factory = gtk.SignalListItemFactory.new();
        _ = gtk.SignalListItemFactory.signals.setup.connect(factory, *Self, &on_row_setup, self, .{});
        _ = gtk.SignalListItemFactory.signals.bind.connect(factory, *Self, &on_row_bind, self, .{});
        gtk.ListView.setFactory(p.content_list, factory.as(gtk.ListItemFactory));

        p.detail = PackageDetail.new();
        gtk.Revealer.setChild(p.detail_revealer, p.detail.as(gtk.Widget));

        gtk.Button.setLabel(p.aur_toggle.as(gtk.Button), translations._(features.aur_source_name));
        _ = gtk.ToggleButton.signals.toggled.connect(p.native_toggle, *Self, &on_source_toggled, self, .{});
        _ = gtk.ToggleButton.signals.toggled.connect(p.aur_toggle, *Self, &on_source_toggled, self, .{});
        _ = gtk.ToggleButton.signals.toggled.connect(p.flatpak_toggle, *Self, &on_source_toggled, self, .{});
        applyConfig(self);
        support.connectLifecycle(Self, self);
    }

    fn applyConfig(self: *Self) void {
        const p = self.priv();
        const aur_enabled = sourceConfigEnabled(.aur);
        const flatpak_enabled = sourceConfigEnabled(.flatpak);

        if (!aur_enabled) {
            gtk.ToggleButton.setActive(p.aur_toggle, 0);
            gtk.Widget.setVisible(p.aur_toggle.as(gtk.Widget), 0);
            gtk.Widget.setSensitive(p.aur_toggle.as(gtk.Widget), 0);
        }
        if (!flatpak_enabled) {
            gtk.ToggleButton.setActive(p.flatpak_toggle, 0);
            gtk.Widget.setVisible(p.flatpak_toggle.as(gtk.Widget), 0);
            gtk.Widget.setSensitive(p.flatpak_toggle.as(gtk.Widget), 0);
        }
    }

    fn sourceConfigEnabled(source: UpdateSource) bool {
        const svc = runtime.config orelse return true;
        const cfg = svc.get() catch return true;
        return switch (source) {
            .package => true,
            .aur => cfg.AurEnabled,
            .flatpak => cfg.FlatPackEnabled,
        };
    }

    fn source_is_active(source: UpdateSource, native: bool, aur: bool, flatpak: bool) bool {
        return switch (source) {
            .package => native,
            .aur => aur,
            .flatpak => flatpak,
        };
    }

    fn is_source_active(self: *Self, source: UpdateSource) bool {
        if (!sourceConfigEnabled(source)) return false;
        const p = self.priv();
        return source_is_active(
            source,
            gtk.ToggleButton.getActive(p.native_toggle) != 0,
            gtk.ToggleButton.getActive(p.aur_toggle) != 0,
            gtk.ToggleButton.getActive(p.flatpak_toggle) != 0,
        );
    }

    fn filter_update(item: *gobject.Object, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const update = gobject.ext.cast(UpdateObject, item) orelse return 0;
        return @intFromBool(self.is_source_active(update.getSource()));
    }

    pub fn onMap(self: *Self) void {
        const p = self.priv();
        if (p.loaded) return;
        p.loaded = true;
        start_load(self);
    }

    pub fn onUnmap(self: *Self) void {
        const p = self.priv();
        if (!p.loaded) return;
        p.loaded = false;
        p.generation += 1;
        clear_data(self);
    }

    fn clear_data(self: *Self) void {
        const p = self.priv();
        gio.ListStore.removeAll(p.list_store);
        p.detail.clearUpdate();
        if (p.arena) |arena| {
            arena.deinit();
            std.heap.c_allocator.destroy(arena);
            p.arena = null;
        }
    }

    fn start_load(self: *Self) void {
        const p = self.priv();
        p.generation += 1;
        clear_data(self);
        self.set_load(PageState.Loading);

        const thread = std.Thread.spawn(.{}, load_worker, .{ self, p.generation }) catch {
            self.set_load(PageState.Fail);
            return;
        };
        thread.detach();
    }

    fn load_worker(page: *Self, generation: u64) void {
        const arena = std.heap.c_allocator.create(std.heap.ArenaAllocator) catch return;
        arena.* = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        const alloc = arena.allocator();
        var threaded: std.Io.Threaded = .init(alloc, .{});
        defer threaded.deinit();

        // Arena-owned; overwritten by each failed attempt.
        var detail: ?[]u8 = null;

        const cli = ShellyCli{ .allocator = alloc, .io = threaded.io(), .failure_detail = &detail };
        var attempt: u8 = 0;
        const parsed = while (true) {
            break cli.check_updates() catch {
                attempt += 1;
                if (attempt >= 4 or !isRetryableCheckFailure(detail)) {
                    post_result(page, &.{}, arena, generation, true);
                    return;
                }
                // The tray refreshes the same preview database right after a
                // transaction; its fail-fast lock makes this check lose the
                // race. Wait out the tray's sync instead of failing the page.
                threaded.io().sleep(.fromMilliseconds(@as(i64, attempt) * 1500), .awake) catch {};
                continue;
            };
        };
        const updates = flatten_updates(alloc, parsed.value) catch {
            post_result(page, &.{}, arena, generation, true);
            return;
        };
        post_result(page, updates, arena, generation, false);
    }

    /// A contended preview-database refresh (tray and UI checking at the same
    /// time, e.g. right after a transaction) reports SyncDbFailed because the
    /// refresh lock is fail-fast. Those failures are worth retrying; anything
    /// else keeps the historical immediate error page.
    fn isRetryableCheckFailure(detail: ?[]const u8) bool {
        const message = detail orelse return false;
        return std.mem.indexOf(u8, message, "SyncDbFailed") != null or
            std.mem.indexOf(u8, message, "DatabaseLocked") != null;
    }

    fn flatten_updates(allocator: std.mem.Allocator, response: CheckUpdates) ![]UpdateItem {
        const aur_enabled = sourceConfigEnabled(.aur);
        const flatpak_enabled = sourceConfigEnabled(.flatpak);

        var total: usize = response.Packages.len;
        if (aur_enabled) total += response.Aur.len;
        if (flatpak_enabled) total += response.Flatpak.len;
        const updates = try allocator.alloc(UpdateItem, total);
        var index: usize = 0;

        for (response.Packages) |package| {
            updates[index] = .{ .source = .package, .name = package.Name, .description = translations._("System package update"), .old_version = package.CurrentVersion, .new_version = package.NewVersion, .size = package.DownloadSize, .package = .{
                .Name = package.Name,
                .Version = package.NewVersion,
                .Description = package.Description,
                .Url = package.Url,
                .Repository = package.Repository,
                .Licenses = package.Licenses,
                .Groups = package.Groups,
                .Provides = package.Provides,
                .Depends = package.Depends,
                .OptDepends = package.OptDepends,
                .Conflicts = package.Conflicts,
                .DownloadSize = package.DownloadSize,
                .InstalledSize = package.InstalledSize,
            } };
            index += 1;
        }
        if (aur_enabled) {
            for (response.Aur) |package| {
                updates[index] = .{ .source = .aur, .name = package.Name, .description = if (features.builtWithAtollOnly) translations._("Atoll package update") else translations._("AUR package update"), .old_version = package.Version, .new_version = package.NewVersion, .size = package.DownloadSize, .package = .{
                    .Name = package.Name,
                    .Version = package.NewVersion,
                    .Description = package.Description,
                    .Url = package.Url,
                    .Repository = features.aur_source_name,
                    .DownloadSize = package.DownloadSize,
                } };
                index += 1;
            }
        }
        if (flatpak_enabled) {
            for (response.Flatpak) |package| {
                const new_version = if (package.NewVersion.len > 0) package.NewVersion else if (package.LatestCommit.len > 0) package.LatestCommit[0..@min(12, package.LatestCommit.len)] else translations._("Unknown");
                updates[index] = .{
                    .source = .flatpak,
                    .name = package.Name,
                    .description = package.Id,
                    .old_version = package.Version,
                    .new_version = new_version,
                    .size = package.DownloadSize,
                    .package = .{
                        .Name = package.Name,
                        .Version = new_version,
                        .Description = package.Summary,
                        // InstalledSize is left out: flatpak reports the installed version's.
                        .Repository = package.Remote,
                        .DownloadSize = package.DownloadSize,
                    },
                };
                index += 1;
            }
        }
        return updates;
    }

    fn post_result(page: *Self, updates: []UpdateItem, arena: *std.heap.ArenaAllocator, generation: u64, failed: bool) void {
        const result = std.heap.c_allocator.create(LoadResult) catch {
            arena.deinit();
            std.heap.c_allocator.destroy(arena);
            return;
        };
        result.* = .{ .page = page, .updates = updates, .arena = arena, .generation = generation, .failed = failed };
        _ = glib.idleAdd(&on_load_complete, result);
    }

    fn discard_result(result: *LoadResult) void {
        result.arena.deinit();
        std.heap.c_allocator.destroy(result.arena);
        std.heap.c_allocator.destroy(result);
    }

    fn on_load_complete(data: ?*anyopaque) callconv(.c) c_int {
        const result: *LoadResult = @ptrCast(@alignCast(data.?));
        const page = result.page;
        const p = page.priv();
        if (result.generation != p.generation) {
            discard_result(result);
            return 0;
        }
        if (result.failed) {
            discard_result(result);
            set_load(page, PageState.Fail);
            return 0;
        }
        if (result.updates.len == 0) {
            discard_result(result);
            set_load(page, .NoUpdates);
            return 0;
        }

        const end = @min(result.index + 100, result.updates.len);
        const allocator = result.arena.allocator();
        var buf: [32]u8 = undefined;
        for (result.updates[result.index..end]) |update| {
            const object = UpdateObject.new(allocator, update.source, update.name, update.description, update.old_version, update.new_version, size_helper.convert_null_term(&buf, update.size), update.size, update.package);
            gio.ListStore.append(p.list_store, object.as(gobject.Object));
            object.as(gobject.Object).unref();
        }
        result.index = end;
        if (result.index < result.updates.len) return 1;

        p.arena = result.arena;
        std.heap.c_allocator.destroy(result);

        set_load(page, .Loaded);
        return 0;
    }

    fn on_selection_changed(_: *gobject.Object, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
        const p = self.priv();
        const object = gtk.SingleSelection.getSelectedItem(p.selection) orelse {
            gtk.Revealer.setRevealChild(p.detail_revealer, 0);
            return;
        };
        const update = gobject.ext.cast(UpdateObject, object) orelse return;
        p.detail.showUpdate(update.getPackage());
        gtk.Revealer.setRevealChild(p.detail_revealer, 1);
    }

    fn set_load(self: *Self, state: PageState) void {
        const p = self.priv();

        switch (state) {
            .Loading => {
                gtk.Label.setLabel(p.download_label, "");
                gtk.Spinner.start(p.loading_spinner);
                gtk.Stack.setVisibleChild(p.updates_stack, p.loading_page.as(gtk.Widget));
                gtk.Widget.setSensitive(p.aur_toggle.as(gtk.Widget), 0);
                gtk.Widget.setSensitive(p.flatpak_toggle.as(gtk.Widget), 0);
                gtk.Widget.setSensitive(p.native_toggle.as(gtk.Widget), 0);
                gtk.Widget.setSensitive(p.refresh_button.as(gtk.Widget), 0);
                gtk.Widget.setSensitive(p.upgrade_button.as(gtk.Widget), 0);
                gtk.Widget.setVisible(p.loading_spinner.as(gtk.Widget), 1);
            },
            .Loaded => {
                gtk.Spinner.stop(p.loading_spinner);
                gtk.Stack.setVisibleChild(p.updates_stack, p.list_page.as(gtk.Widget));
                gtk.Widget.setSensitive(p.aur_toggle.as(gtk.Widget), 1);
                gtk.Widget.setSensitive(p.flatpak_toggle.as(gtk.Widget), 1);
                gtk.Widget.setSensitive(p.native_toggle.as(gtk.Widget), 1);
                gtk.Widget.setSensitive(p.refresh_button.as(gtk.Widget), 1);
                gtk.Widget.setSensitive(p.upgrade_button.as(gtk.Widget), 1);
                gtk.Widget.setVisible(p.loading_spinner.as(gtk.Widget), 0);
                self.update_summary();
            },
            .Fail => {
                gtk.Label.setLabel(p.error_label, translations._("Could not check for updates."));
                gtk.Label.setLabel(p.download_label, "");
                gtk.Spinner.stop(p.loading_spinner);
                gtk.Stack.setVisibleChild(p.updates_stack, p.error_page.as(gtk.Widget));
                gtk.Widget.setSensitive(p.refresh_button.as(gtk.Widget), 1);
                gtk.Widget.setSensitive(p.upgrade_button.as(gtk.Widget), 0);
            },
            .NoUpdates => {
                gtk.Label.setLabel(p.download_label, "");
                gtk.Stack.setVisibleChild(p.updates_stack, p.empty_page.as(gtk.Widget));
                gtk.Widget.setSensitive(p.refresh_button.as(gtk.Widget), 1);
                gtk.Widget.setSensitive(p.upgrade_button.as(gtk.Widget), 0);
            },
        }
        // the summary header only shows loaded updates; the stack pages
        // explain the other states.
        if (gtk.Widget.getParent(p.selected_label.as(gtk.Widget))) |head| {
            gtk.Widget.setVisible(head, @intFromBool(state == .Loaded));
        }
        self.update_source_labels();
    }

    fn update_source_labels(self: *Self) void {
        const p = self.priv();
        var system_count: usize = 0;
        var aur_count: usize = 0;
        var flatpak_count: usize = 0;
        const model = p.list_store.as(gio.ListModel);
        const count = gio.ListModel.getNItems(model);
        for (0..count) |index| {
            const item: *gobject.Object = @ptrCast(@alignCast(gio.ListModel.getItem(model, @intCast(index)) orelse continue));
            const update = gobject.ext.cast(UpdateObject, item) orelse {
                item.unref();
                continue;
            };
            switch (update.getSource()) {
                .package => system_count += 1,
                .aur => aur_count += 1,
                .flatpak => flatpak_count += 1,
            }
            item.unref();
        }
        var system_buffer: [64]u8 = undefined;
        var aur_buffer: [64]u8 = undefined;
        var flatpak_buffer: [64]u8 = undefined;
        gtk.Button.setLabel(p.native_toggle.as(gtk.Button), std.fmt.bufPrintSentinel(&system_buffer, "{s} · {d}", .{ translations._("System"), system_count }, 0) catch translations._("System"));
        gtk.Button.setLabel(p.aur_toggle.as(gtk.Button), std.fmt.bufPrintSentinel(&aur_buffer, "{s} · {d}", .{ translations._(features.aur_source_name), aur_count }, 0) catch translations._(features.aur_source_name));
        gtk.Button.setLabel(p.flatpak_toggle.as(gtk.Button), std.fmt.bufPrintSentinel(&flatpak_buffer, "{s} · {d}", .{ translations._("Flatpak"), flatpak_count }, 0) catch translations._("Flatpak"));
    }

    fn on_row_setup(_: *gtk.SignalListItemFactory, item: *gobject.Object, self: *Self) callconv(.c) void {
        const list_item = gobject.ext.cast(gtk.ListItem, item) orelse return;
        const grid = gtk.Grid.new();
        gtk.Widget.setMarginStart(grid.as(gtk.Widget), 12);
        gtk.Widget.setMarginEnd(grid.as(gtk.Widget), 12);
        gtk.Widget.setMarginTop(grid.as(gtk.Widget), 10);
        gtk.Widget.setMarginBottom(grid.as(gtk.Widget), 10);
        gtk.Grid.setColumnSpacing(grid, 12);
        gtk.Grid.setRowSpacing(grid, 2);
        gtk.Widget.setHexpand(grid.as(gtk.Widget), 1);

        const check = gtk.CheckButton.new();
        gtk.Widget.setValign(check.as(gtk.Widget), .center);
        gtk.Widget.setTooltipText(check.as(gtk.Widget), translations._("Include this update"));
        gobject.Object.setData(check.as(gobject.Object), "page", self);
        gobject.Object.setData(check.as(gobject.Object), "list_item", list_item);
        _ = gtk.CheckButton.signals.toggled.connect(check, ?*anyopaque, &on_row_check_toggled, null, .{});
        gtk.Grid.attach(grid, check.as(gtk.Widget), 0, 0, 1, 2);

        const icon = gtk.Image.new();
        gtk.Image.setPixelSize(icon, 16);
        gtk.Widget.setValign(icon.as(gtk.Widget), .center);
        gtk.Widget.addCssClass(icon.as(gtk.Widget), "urow-icon");
        gtk.Grid.attach(grid, icon.as(gtk.Widget), 1, 0, 1, 2);

        const name = gtk.Label.new("");
        gtk.Label.setXalign(name, 0);
        gtk.Label.setEllipsize(name, .end);
        // a small natural width gives the versions their space first.
        gtk.Label.setWidthChars(name, 8);
        gtk.Label.setMaxWidthChars(name, 8);
        gtk.Widget.setHexpand(name.as(gtk.Widget), 1);
        gtk.Widget.addCssClass(name.as(gtk.Widget), "heading");
        gtk.Widget.addCssClass(name.as(gtk.Widget), "urow-name");
        gtk.Grid.attach(grid, name.as(gtk.Widget), 2, 0, 2, 1);

        const description = gtk.Label.new("");
        gtk.Label.setXalign(description, 0);
        gtk.Label.setEllipsize(description, .end);
        gtk.Label.setMaxWidthChars(description, 8);
        gtk.Widget.addCssClass(description.as(gtk.Widget), "caption");
        gtk.Widget.addCssClass(description.as(gtk.Widget), "dim-label");
        gtk.Grid.attach(grid, description.as(gtk.Widget), 2, 1, 2, 1);

        const version = gtk.Box.new(.horizontal, 6);
        gtk.Widget.setValign(version.as(gtk.Widget), .center);
        const old_version = gtk.Label.new("");
        gtk.Label.setEllipsize(old_version, .end);
        gtk.Widget.addCssClass(old_version.as(gtk.Widget), "dim-label");
        gtk.Box.append(version, old_version.as(gtk.Widget));
        const arrow = gtk.Image.newFromIconName("go-next-symbolic");
        gtk.Box.append(version, arrow.as(gtk.Widget));
        const new_version = gtk.Label.new("");
        gtk.Label.setEllipsize(new_version, .end);
        gtk.Widget.addCssClass(new_version.as(gtk.Widget), "heading");
        gtk.Box.append(version, new_version.as(gtk.Widget));
        gtk.Grid.attach(grid, version.as(gtk.Widget), 4, 0, 1, 2);

        const size = gtk.Label.new("");
        gtk.Label.setWidthChars(size, 10);
        gtk.Label.setXalign(size, 1);
        gtk.Widget.setValign(size.as(gtk.Widget), .center);
        gtk.Widget.addCssClass(size.as(gtk.Widget), "dim-label");
        gtk.Grid.attach(grid, size.as(gtk.Widget), 5, 0, 1, 2);

        const update_btn = gtk.Button.newFromIconName("software-update-available-symbolic");
        gtk.Widget.setValign(update_btn.as(gtk.Widget), .center);
        gtk.Widget.setHalign(update_btn.as(gtk.Widget), .end);
        gtk.Widget.setTooltipText(update_btn.as(gtk.Widget), translations._("Update this package"));
        gtk.Widget.addCssClass(update_btn.as(gtk.Widget), "flat");
        gtk.Widget.addCssClass(update_btn.as(gtk.Widget), "circular");
        gobject.Object.setData(update_btn.as(gobject.Object), "page", self);
        gobject.Object.setData(update_btn.as(gobject.Object), "list_item", list_item);
        _ = gtk.Button.signals.clicked.connect(update_btn, ?*anyopaque, &on_row_update_clicked, null, .{});
        gtk.Grid.attach(grid, update_btn.as(gtk.Widget), 6, 0, 1, 2);

        gtk.ListItem.setChild(list_item, grid.as(gtk.Widget));
    }

    fn on_row_bind(_: *gtk.SignalListItemFactory, item: *gobject.Object, _: *Self) callconv(.c) void {
        const list_item = gobject.ext.cast(gtk.ListItem, item) orelse return;
        const object = gtk.ListItem.getItem(list_item) orelse return;
        const update = gobject.ext.cast(UpdateObject, object) orelse return;
        const child = gtk.ListItem.getChild(list_item) orelse return;
        const grid = gobject.ext.cast(gtk.Grid, child) orelse return;

        const check = gobject.ext.cast(gtk.CheckButton, gtk.Grid.getChildAt(grid, 0, 0) orelse return) orelse return;
        const icon = gobject.ext.cast(gtk.Image, gtk.Grid.getChildAt(grid, 1, 0) orelse return) orelse return;
        const name = gobject.ext.cast(gtk.Label, gtk.Grid.getChildAt(grid, 2, 0) orelse return) orelse return;
        const description = gobject.ext.cast(gtk.Label, gtk.Grid.getChildAt(grid, 2, 1) orelse return) orelse return;
        const version = gobject.ext.cast(gtk.Box, gtk.Grid.getChildAt(grid, 4, 0) orelse return) orelse return;
        const size = gobject.ext.cast(gtk.Label, gtk.Grid.getChildAt(grid, 5, 0) orelse return) orelse return;
        const update_btn = gobject.ext.cast(gtk.Button, gtk.Grid.getChildAt(grid, 6, 0) orelse return) orelse return;
        const old_version = gobject.ext.cast(gtk.Label, gtk.Widget.getFirstChild(version.as(gtk.Widget)) orelse return) orelse return;
        const arrow = gtk.Widget.getNextSibling(old_version.as(gtk.Widget)) orelse return;
        const new_version = gobject.ext.cast(gtk.Label, gtk.Widget.getNextSibling(arrow) orelse return) orelse return;

        gtk.Image.setFromIconName(icon, update.getSource().icon());
        gtk.Label.setLabel(name, update.getName());
        gtk.Label.setLabel(description, update.getDescription());
        gtk.Label.setLabel(old_version, update.getOldVersion());
        gtk.Label.setLabel(new_version, update.getNewVersion());
        gtk.Label.setLabel(size, update.getSize());

        const src = update.getSource();
        // System updates are all-or-nothing: no per-package selection.
        gtk.Widget.setVisible(check.as(gtk.Widget), @intFromBool(src != .package));
        gtk.CheckButton.setActive(check, @intFromBool(update.isSelected()));
        gtk.Widget.setVisible(update_btn.as(gtk.Widget), @intFromBool(src == .aur or src == .flatpak));
    }

    fn on_row_check_toggled(check: *gtk.CheckButton, _: ?*anyopaque) callconv(.c) void {
        const li_ptr = gobject.Object.getData(check.as(gobject.Object), "list_item") orelse return;
        const list_item: *gtk.ListItem = @ptrCast(@alignCast(li_ptr));
        const object = gtk.ListItem.getItem(list_item) orelse return;
        const update = gobject.ext.cast(UpdateObject, object) orelse return;

        const page_ptr = gobject.Object.getData(check.as(gobject.Object), "page") orelse return;
        const self: *Self = @ptrCast(@alignCast(page_ptr));

        if (update.getSource() == .package) return;
        update.setSelected(gtk.CheckButton.getActive(check) != 0);
        self.update_summary();
    }

    fn on_source_toggled(_: *gtk.ToggleButton, self: *Self) callconv(.c) void {
        const p = self.priv();
        gtk.Filter.changed(p.filter.as(gtk.Filter), .different);

        update_summary(self);
    }

    fn on_row_update_clicked(btn: *gtk.Button, _: ?*anyopaque) callconv(.c) void {
        const li_ptr = gobject.Object.getData(btn.as(gobject.Object), "list_item") orelse return;
        const list_item: *gtk.ListItem = @ptrCast(@alignCast(li_ptr));
        const object = gtk.ListItem.getItem(list_item) orelse return;
        const update = gobject.ext.cast(UpdateObject, object) orelse return;

        const page_ptr = gobject.Object.getData(btn.as(gobject.Object), "page") orelse return;
        const self: *Self = @ptrCast(@alignCast(page_ptr));

        const source = update.getSource();

        const target: []const u8 = switch (source) {
            .aur => update.getName(),
            .flatpak => update.getName(),
            .package => return,
        };

        const source_token: []const u8 = switch (source) {
            .aur => "aur",
            .flatpak => "flatpak",
            .package => return,
        };

        var argv = [_][]const u8{ "update", source_token, target };
        var pkgs = [_][]const u8{target};

        if (support.getWindow(ShellyWindow, self)) |win| {
            win.startTransaction(.{
                .title = "Updating selected package",
                .argv = &argv,
                .packages = &pkgs,
                .on_complete = &on_transaction_complete,
                .privileged = true,
                .ctx = self,
            });
        }
    }

    fn forEachActiveUpdate(self: *Self, ctx: anytype, comptime f: fn (@TypeOf(ctx), *UpdateObject) void) void {
        const model = self.priv().list_store.as(gio.ListModel);
        const count = gio.ListModel.getNItems(model);
        for (0..count) |index| {
            const item: *gobject.Object = @ptrCast(@alignCast(gio.ListModel.getItem(model, @intCast(index)) orelse continue));
            defer item.unref();
            if (gobject.ext.cast(UpdateObject, item)) |update| {
                if (self.is_source_active(update.getSource())) f(ctx, update);
            }
        }
    }

    /// System updates are all-or-nothing: a partial native upgrade can leave
    /// the system in an unsupported state, so only AUR/Flatpak rows offer
    /// per-package selection.
    fn isIncluded(update: *UpdateObject) bool {
        return update.getSource() == .package or update.isSelected();
    }

    fn update_summary(self: *Self) void {
        const p = self.priv();
        var included: usize = 0;
        const total = gio.ListModel.getNItems(p.list_store.as(gio.ListModel));
        self.forEachActiveUpdate(&included, struct {
            fn cb(count: *usize, update: *UpdateObject) void {
                if (Self.isIncluded(update)) count.* += 1;
            }
        }.cb);

        var buffer: [96]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buffer, "{d} {s} {d} {s}", .{ included, translations._("of"), total, translations._("updates included") }, 0) catch translations._("Updates included");
        gtk.Label.setLabel(p.selected_label, text);
        self.update_download_label();
        self.update_upgrade_label();
    }

    fn update_download_label(self: *Self) void {
        const p = self.priv();
        var total_bytes: i64 = 0;
        self.forEachActiveUpdate(&total_bytes, struct {
            fn cb(sum: *i64, update: *UpdateObject) void {
                if (Self.isIncluded(update)) sum.* += update.getSizeBytes();
            }
        }.cb);

        if (total_bytes == 0) {
            gtk.Label.setLabel(p.download_label, translations._("No download required"));
            return;
        }

        var size_buffer: [32]u8 = undefined;
        var buffer: [96]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buffer, "{s} {s}", .{ translations._("Total download:"), size_helper.convert_null_term(&size_buffer, total_bytes) }, 0) catch translations._("Total download:");
        gtk.Label.setLabel(p.download_label, text);
    }

    fn update_upgrade_label(self: *Self) void {
        const p = self.priv();
        const Counts = struct { active: usize, included: usize };
        var counts: Counts = .{ .active = 0, .included = 0 };
        self.forEachActiveUpdate(&counts, struct {
            fn cb(c: *Counts, update: *UpdateObject) void {
                c.active += 1;
                if (Self.isIncluded(update)) c.included += 1;
            }
        }.cb);

        if (counts.included == counts.active) {
            gtk.Button.setLabel(p.upgrade_button, translations._("Upgrade All"));
            return;
        }

        var buffer: [96]u8 = undefined;
        const text = std.fmt.bufPrintSentinel(&buffer, "{s} ({d})", .{ translations._("Upgrade Selected"), counts.included }, 0) catch translations._("Upgrade Selected");
        gtk.Button.setLabel(p.upgrade_button, text);
    }

    fn refresh_updates(self: *Self) callconv(.c) void {
        self.reload();
    }

    fn upgrade(self: *Self) callconv(.c) void {
        const p = self.priv();
        const flatpak = gtk.ToggleButton.getActive(p.flatpak_toggle) != 0;
        const aur = gtk.ToggleButton.getActive(p.aur_toggle) != 0;
        const standard = gtk.ToggleButton.getActive(p.native_toggle) != 0;

        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer names.deinit(std.heap.c_allocator);
        var details: std.ArrayListUnmanaged([]const u8) = .empty;
        defer {
            for (details.items) |detail| std.heap.c_allocator.free(detail);
            details.deinit(std.heap.c_allocator);
        }
        var skipped_aur: std.ArrayListUnmanaged([]const u8) = .empty;
        defer skipped_aur.deinit(std.heap.c_allocator);

        const Selection = struct {
            names: *std.ArrayListUnmanaged([]const u8),
            details: *std.ArrayListUnmanaged([]const u8),
            skipped_aur: *std.ArrayListUnmanaged([]const u8),
            failed: bool = false,
        };
        var selection: Selection = .{ .names = &names, .details = &details, .skipped_aur = &skipped_aur };
        self.forEachActiveUpdate(&selection, struct {
            fn cb(sel: *Selection, pkg: *UpdateObject) void {
                if (!Self.isIncluded(pkg)) {
                    if (pkg.getSource() == .aur)
                        sel.skipped_aur.append(std.heap.c_allocator, pkg.getName()) catch {
                            sel.failed = true;
                        };
                    return;
                }
                const detail = std.fmt.allocPrintSentinel(std.heap.c_allocator, "{s} → {s} · {s}", .{ pkg.getOldVersion(), pkg.getNewVersion(), pkg.getSize() }, 0) catch return;
                sel.names.append(std.heap.c_allocator, pkg.getName()) catch {
                    std.heap.c_allocator.free(detail);
                    return;
                };
                sel.details.append(std.heap.c_allocator, detail) catch {
                    std.heap.c_allocator.free(detail);
                    _ = sel.names.pop();
                };
            }
        }.cb);
        // an incomplete skip list would upgrade unchecked packages
        if (selection.failed or names.items.len == 0) return;

        const argv = ShellyCommands.upgrade(std.heap.c_allocator, flatpak, aur, standard, skipped_aur.items) catch return;
        defer std.mem.Allocator.free(std.heap.c_allocator, argv);

        if (support.getWindow(ShellyWindow, self)) |win| {
            win.startTransaction(.{
                .title = translations._("Upgrading packages"),
                .argv = argv,
                .packages = names.items,
                .details = details.items,
                .on_complete = &on_transaction_complete,
                .privileged = true,
                .ctx = self,
            });
        }
    }

    fn on_transaction_complete(ctx: *anyopaque, success: bool) void {
        const self: *UpdatePage = @ptrCast(@alignCast(ctx));
        if (!success) return;
        var tray = TrayDBus{};
        defer tray.deinit();
        tray.updatesMadeInUi();
        self.reload();
    }

    fn reload(self: *Self) void {
        const p = self.priv();
        p.generation += 1;

        self.set_load(PageState.Loading);
        p.list_store.removeAll();

        const thread = std.Thread.spawn(.{}, load_worker, .{ self, p.generation }) catch return;
        thread.detach();
    }

    const template_children = .{ .{ "content_list", @offsetOf(Private, "content_list") }, .{ "selected_label", @offsetOf(Private, "selected_label") }, .{ "download_label", @offsetOf(Private, "download_label") }, .{ "refresh_button", @offsetOf(Private, "refresh_button") }, .{ "native_toggle", @offsetOf(Private, "native_toggle") }, .{ "aur_toggle", @offsetOf(Private, "aur_toggle") }, .{ "flatpak_toggle", @offsetOf(Private, "flatpak_toggle") }, .{ "updates_stack", @offsetOf(Private, "updates_stack") }, .{ "loading_page", @offsetOf(Private, "loading_page") }, .{ "list_page", @offsetOf(Private, "list_page") }, .{ "empty_page", @offsetOf(Private, "empty_page") }, .{ "error_page", @offsetOf(Private, "error_page") }, .{ "loading_spinner", @offsetOf(Private, "loading_spinner") }, .{ "error_label", @offsetOf(Private, "error_label") }, .{ "upgrade_button", @offsetOf(Private, "upgrade_button") }, .{ "detail_revealer", @offsetOf(Private, "detail_revealer") } };

    pub const Class = extern struct {
        parent_class: Parent.Class,
        var parent: *Parent.Class = undefined;
        pub const Instance = Self;

        fn init(class: *Class) callconv(.c) void {
            const wc = gobject.ext.as(gtk.Widget.Class, class);
            gtk.Widget.Class.setTemplateFromResource(wc, resource_path);
            inline for (template_children) |child| {
                support.bindChild(class, Private.offset, child[0], child[1]);
            }
            gtk.Widget.Class.bindTemplateCallbackFull(wc, "refresh_updates", @ptrCast(&refresh_updates));
            gtk.Widget.Class.bindTemplateCallbackFull(wc, "upgrade_button", @ptrCast(&upgrade));
        }
    };
};

test "update check retries only contended refresh failures" {
    try std.testing.expect(!UpdatePage.isRetryableCheckFailure(null));
    try std.testing.expect(!UpdatePage.isRetryableCheckFailure("Could not spawn the Shelly command."));
    try std.testing.expect(UpdatePage.isRetryableCheckFailure(
        "Could not check for standard updates.\n\nTechnical details: SyncDbFailed",
    ));
    try std.testing.expect(UpdatePage.isRetryableCheckFailure("database is locked: DatabaseLocked"));
}

test "update details describe the new version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var packages = [_]sync.CheckUpdatesPackage{.{
        .Name = "mise",
        .CurrentVersion = "2026.12.16-1.1",
        .NewVersion = "2026.12.19-1",
        .Description = "The front-end to your dev env",
        .Repository = "extra",
        .Depends = &.{"gcc-libs"},
    }};
    var flatpaks = [_]sync.CheckUpdatesFlatpak{.{
        .Id = "org.gnome.Calculator",
        .Name = "Calculator",
        .Version = "49.1",
        .LatestCommit = "0123456789abcdef",
        .Summary = "Perform calculations",
        .Remote = "flathub",
        .InstalledSize = 1024,
    }};
    const updates = try UpdatePage.flatten_updates(arena.allocator(), .{ .Packages = &packages, .Flatpak = &flatpaks });

    try std.testing.expectEqual(2, updates.len);
    try std.testing.expectEqualStrings("2026.12.19-1", updates[0].package.Version);
    try std.testing.expectEqualStrings("The front-end to your dev env", updates[0].package.Description);
    try std.testing.expectEqualStrings("extra", updates[0].package.Repository);
    try std.testing.expectEqualStrings("gcc-libs", updates[0].package.Depends[0]);
    try std.testing.expect(!updates[0].package.Installed);
    try std.testing.expectEqualStrings("0123456789ab", updates[1].package.Version);
    try std.testing.expectEqualStrings("flathub", updates[1].package.Repository);
    try std.testing.expectEqual(0, updates[1].package.InstalledSize);
}
