const std = @import("std");
const HttpClient = @import("ShellyHttp");
const bindings = @import("Shelly_Ui_Gtk");
const gio = bindings.gio;
const glib = bindings.glib;
const gtk = bindings.gtk;
const gdk = bindings.gdk;
const gobject = bindings.gobject;
const runtime = @import("../../services/runtime.zig");
const support = @import("../support.zig");
const flatpak = @import("../../models/flatpak.zig");
const search = @import("../../helpers/search.zig");
const c_string = @import("../../helpers/c_string.zig");

const ShellyCli = @import("../../services/shelly_cli.zig").ShellyCli;
const AppstreamAppObject = @import("../../g_objects/appstream_app_object.zig").AppstreamAppObject;
const Carousel = @import("../../helpers/custom_ui_comps/carousel.zig").Carousel;
const CarouselIndicatorDots = @import("../../helpers/custom_ui_comps/carousel_indicator_dots.zig").CarouselIndicatorDots;
const SizeConverter = @import("../../helpers/size_converts.zig").SizeConverter;
const source_badge = @import("../../helpers/source_badge.zig");
const ShellyWindow = @import("../../shelly_window.zig").ShellyWindow;
const ShellyCommands = @import("../../services/shelly_operation.zig").ShellyCommands;
const Category = @import("../../models/flatpak.zig").Category;
const FlatHubApiService = @import("../../services/flathub_api.zig").FlatHubApiService;
const FlathubCollections = @import("../../helpers/flathub_collections.zig").FlathubCollections;
const saved_list = @import("../../helpers/saved_list.zig");
const catalog_stamp = @import("../../helpers/flatpak_catalog_stamp.zig");
const installed_marks = @import("installed_marks.zig");
const features = @import("../../services/build_features.zig");
const PermissionsDialog = @import("../../dialog/page/permissions.zig").PermissionsDialog;
const AddonsDialog = @import("../../dialog/page/addons.zig").AddonsDialog;
const VersionHistoryDialog = @import("../../dialog/page/version_history.zig").VersionHistoryDialog;
const Entry = @import("../../dialog/page/version_history.zig").Entry;
const Flatpak = @import("../../models/flatpak.zig").Flatpak;
const FlatpakRemoveDialog = @import("../../dialog/page/flatpak_remove_dialog.zig").FlatpakRemoveDialog;
const StringHelper = @import("../../helpers/string_helpers.zig").StringHelper;
const translations = @import("../../helpers/translations.zig");
const a11y = @import("../../helpers/a11y.zig");
const deep_link = @import("../../helpers/deep_link.zig");

extern fn g_get_user_data_dir() [*:0]const u8;
extern fn g_get_user_cache_dir() [*:0]const u8;
extern fn g_file_test(filename: [*:0]const u8, flags: c_uint) c_int;
extern fn g_strndup(str: [*]const u8, len: usize) [*:0]u8;
extern fn malloc_trim(pad: usize) c_int;

pub const FlatpakInstallView = extern struct {
    parent_instance: Parent,

    const Self = @This();
    pub const Parent = gtk.Box;

    const resource_path = "/com/shellyorg/shelly/ui/flatpak/flatpak_install_view.ui";
    const batch_size = 128;
    /// a list that loads sooner never shows the spinner.
    const spinner_delay_ms = 300;

    const Private = struct {
        content_stack: *gtk.Stack,
        list_overlay: *gtk.Overlay,
        list_flatpaks: *gtk.GridView,
        loading_overlay: *gtk.Box,
        loading_spinner: *gtk.Spinner,
        loading_label: *gtk.Label,
        no_results_overlay: *gtk.Box,
        no_results_label: *gtk.Label,
        overlay_panel: *gtk.Box,
        overlay_back_button: *gtk.Button,
        overlay_icon: *gtk.Image,
        overlay_name_label: *gtk.Label,
        overlay_author_label: *gtk.Label,
        overlay_version_label: *gtk.Label,
        overlay_size_label: *gtk.Label,
        overlay_license_label: *gtk.Label,
        overlay_screenshots_container: *gtk.Box,
        overlay_summary_label: *gtk.Label,
        overlay_description_label: *gtk.Label,
        overlay_description_label_full: *gtk.Label,
        description_revealer: *gtk.Revealer,
        description_reveal_button: *gtk.Button,
        overlay_remote_selection: *gtk.DropDown,
        overlay_install_button: *gtk.Button,
        overlay_uninstall_button: *gtk.Button,
        overlay_show_plugin_button: *gtk.Button,
        overlay_permissions_button: *gtk.Button,
        version_history_button: *gtk.Button,
        overlay_links_box: *gtk.ListBox,
        model: ?*gio.ListStore,
        filter: ?*gtk.CustomFilter,
        selection: ?*gtk.SingleSelection,
        selected_app: ?*AppstreamAppObject,
        /// the status icons of the rows drawn now.
        row_icons: std.AutoHashMapUnmanaged(*AppstreamAppObject, *gtk.Image),

        loaded: bool,
        catalog_ready: bool,
        catalog_loading: bool,
        /// a background catalog refresh has not reported back yet.
        refreshing: bool,
        /// the catalog the shown rows came from.
        shown_stamp: u64,
        /// a newer catalog was not shown, to leave the user's place alone.
        catalog_stale: bool,
        /// answers to older installed queries are ignored.
        installed_generation: u64,
        collections: ?*FlathubCollections,
        collections_loading: bool,
        spinner_source: c_uint,
        pending_app_id: [256]u8,
        pending_app_id_len: usize,
        disposed: bool,
        load_generation: u64,
        details_generation: u64,
        remote_info_generation: u64,
        addon_generation: u64,
        suppress_remote_notify: bool,
        search_text: [256]u8,
        category: Category,
        search_len: usize,
        search_entry: ?*gtk.SearchEntry = null,
        var offset: c_int = 0;
    };

    const LoadResult = struct {
        page: *Self,
        generation: u64,
        /// null in a refresh when the shown catalog is still current.
        parsed: ?std.json.Parsed([]flatpak.AppstreamApp) = null,
        stamp: u64 = 0,
        next_index: usize = 0,
        /// rows a refresh builds before replacing the shown ones.
        objects: std.ArrayList(*gobject.Object) = .empty,
        failed: bool = false,
    };

    const InstalledResult = struct {
        page: *Self,
        generation: u64,
        installed_generation: u64,
        parsed: ?std.json.Parsed([]Flatpak) = null,
    };

    const LoadJob = struct {
        /// null when the rows of an earlier visit are still shown.
        catalog: ?*LoadResult,
        installed: *InstalledResult,
        refresh: *LoadResult,
        shown_stamp: u64,
    };

    const CollectionsLoad = struct {
        page: *Self,
        collections: *FlathubCollections,
    };
    const ScreenshotLoad = struct {
        page: *Self,
        picture: *gtk.Picture,
        generation: u64,
        url: [:0]u8,
        data: ?[]u8 = null,
        failed: bool = false,
    };

    const RemoteInfoLoad = struct {
        page: *Self,
        details_generation: u64,
        request_generation: u64,
        remote: [:0]u8,
        app_id: [:0]u8,
        download_size: i64 = 0,
        installed_size: i64 = 0,
        /// Null when the CLI reported no readable permissions for the hit.
        /// Owned by this load until `cleanupRemoteInfoLoad` releases it; the
        /// object keeps its own arena copy.
        permissions: ?[]const flatpak.PermissionRow = null,
        app: *AppstreamAppObject,
        failed: bool = false,
    };

    const AddonInstallCtx = struct {
        page: *Self,
        generation: u64,
        button: *gtk.Button,
    };

    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "ShellyFlatpakInstallView",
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
        p.model = null;
        p.filter = null;
        p.selection = null;
        p.row_icons = .empty;
        p.selected_app = null;
        p.catalog_ready = false;
        p.catalog_loading = false;
        p.refreshing = false;
        p.shown_stamp = 0;
        p.catalog_stale = false;
        p.installed_generation = 0;
        p.collections = null;
        p.collections_loading = false;
        p.spinner_source = 0;
        p.pending_app_id_len = 0;
        p.loaded = false;
        p.disposed = false;
        p.load_generation = 0;
        p.details_generation = 0;
        p.remote_info_generation = 0;
        p.addon_generation = 0;
        p.suppress_remote_notify = false;
        p.search_len = 0;
        self.setupGrid();
        _ = gtk.Button.signals.clicked.connect(p.overlay_back_button, *Self, &onBackClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(p.description_reveal_button, *Self, &onDescriptionRevealClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(p.overlay_install_button, *Self, &onInstallClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(p.overlay_uninstall_button, *Self, &onUninstallClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(p.overlay_show_plugin_button, *Self, &onAddonsClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(p.overlay_permissions_button, *Self, &onPermissionsClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(p.version_history_button, *Self, &onVersionHistoryClicked, self, .{});
        _ = gobject.Object.signals.notify.connect(p.overlay_remote_selection.as(gobject.Object), *Self, &onRemoteSelected, self, .{ .detail = "selected" });
        gtk.Stack.setVisibleChild(p.content_stack, p.list_overlay.as(gtk.Widget));
        support.connectLifecycle(Self, self);
    }

    pub fn onMap(self: *Self) void {
        const p = self.priv();
        if (p.loaded) return;
        p.loaded = true;
        p.load_generation +%= 1;
        self.loadApps(p.load_generation);
        self.loadCollections();
    }

    pub fn onUnmap(self: *Self) void {
        const p = self.priv();
        if (!p.loaded) return;
        p.loaded = false;
        p.load_generation +%= 1;
        p.catalog_loading = false;
        p.refreshing = false;
        self.cancelSpinner();
        p.pending_app_id_len = 0;
        gtk.Widget.setVisible(p.loading_overlay.as(gtk.Widget), 0);
        self.showList();
        // a half-filled or outdated list is loaded again on the next visit.
        if (!p.catalog_ready or p.catalog_stale) {
            p.catalog_ready = false;
            if (p.model) |model| gio.ListStore.removeAll(model);
        }
        _ = malloc_trim(0);
    }

    fn setupGrid(self: *Self) void {
        const p = self.priv();
        const model = gio.ListStore.new(AppstreamAppObject.getGObjectType());
        p.model = model;

        const filter = gtk.CustomFilter.new(&filterApp, self, null);
        p.filter = filter;
        _ = model.as(gobject.Object).ref();
        _ = filter.as(gobject.Object).ref();
        const filter_model = gtk.FilterListModel.new(model.as(gio.ListModel), filter.as(gtk.Filter));
        const selection = gtk.SingleSelection.new(filter_model.as(gio.ListModel));
        p.selection = selection;
        gtk.GridView.setModel(p.list_flatpaks, selection.as(gtk.SelectionModel));
        gtk.GridView.setMinColumns(p.list_flatpaks, 1);
        gtk.GridView.setMaxColumns(p.list_flatpaks, 4);
        _ = gtk.GridView.signals.activate.connect(p.list_flatpaks, *Self, &onAppActivated, self, .{});

        const factory = gtk.SignalListItemFactory.new();
        const callbacks = struct {
            fn setup(_: *gtk.SignalListItemFactory, item: *gobject.Object, _: *Self) callconv(.c) void {
                const list_item = gobject.ext.cast(gtk.ListItem, item) orelse return;

                const content_grid = gtk.Grid.new();
                gtk.Widget.setMarginStart(content_grid.as(gtk.Widget), 12);
                gtk.Widget.setMarginEnd(content_grid.as(gtk.Widget), 12);
                gtk.Widget.setMarginTop(content_grid.as(gtk.Widget), 6);
                gtk.Widget.setMarginBottom(content_grid.as(gtk.Widget), 6);
                gtk.Grid.setColumnSpacing(content_grid, 6);
                gtk.Grid.setRowSpacing(content_grid, 0);
                gtk.Widget.setHexpand(content_grid.as(gtk.Widget), 0);
                gtk.Widget.setHalign(content_grid.as(gtk.Widget), .start);
                gtk.Widget.setValign(content_grid.as(gtk.Widget), .center);

                const icon = gtk.Image.new();
                gtk.Image.setPixelSize(icon, 64);
                gtk.Widget.setValign(icon.as(gtk.Widget), .center);
                gtk.Widget.setHalign(icon.as(gtk.Widget), .center);
                gtk.Grid.attach(content_grid, icon.as(gtk.Widget), 0, 0, 1, 2);

                const right_box = gtk.Box.new(.vertical, 0);
                gtk.Widget.setValign(right_box.as(gtk.Widget), .center);
                gtk.Widget.setHalign(right_box.as(gtk.Widget), .start);

                const title_grid = gtk.Grid.new();
                gtk.Grid.setColumnSpacing(title_grid, 4);
                gtk.Widget.setHalign(title_grid.as(gtk.Widget), .start);

                const name_label = gtk.Label.new("");
                gtk.Widget.setHalign(name_label.as(gtk.Widget), .start);
                gtk.Label.setUseMarkup(name_label, 1);
                gtk.Label.setWrap(name_label, 0);
                gtk.Label.setEllipsize(name_label, .end);
                gtk.Widget.setHexpand(name_label.as(gtk.Widget), 0);
                gtk.Widget.setVexpand(name_label.as(gtk.Widget), 0);
                gtk.Label.setMaxWidthChars(name_label, 30);
                gtk.Grid.attach(title_grid, name_label.as(gtk.Widget), 0, 0, 1, 1);

                const status_icon = gtk.Image.newFromIconName("security-high-symbolic");
                gtk.Image.setPixelSize(status_icon, 14);
                gtk.Widget.setValign(status_icon.as(gtk.Widget), .center);
                gtk.Widget.setHalign(status_icon.as(gtk.Widget), .start);
                gtk.Widget.setHexpand(status_icon.as(gtk.Widget), 0);
                gtk.Widget.setVexpand(status_icon.as(gtk.Widget), 0);
                gtk.Widget.setTooltipText(status_icon.as(gtk.Widget), translations._("Verified"));
                a11y.setName(status_icon.as(gtk.Widget), translations._("Verified"));
                gtk.Grid.attach(title_grid, status_icon.as(gtk.Widget), 1, 0, 1, 1);

                const src_badge = source_badge.new();
                source_badge.apply(src_badge, .flatpak);
                gtk.Widget.setHalign(src_badge.as(gtk.Widget), .start);
                gtk.Widget.setValign(src_badge.as(gtk.Widget), .start);
                gtk.Grid.attach(title_grid, src_badge.as(gtk.Widget), 0, 1, 1, 1);
                gtk.Box.append(right_box, title_grid.as(gtk.Widget));

                const summary_label = gtk.Label.new("");
                gtk.Widget.setHalign(summary_label.as(gtk.Widget), .start);
                gtk.Widget.setHexpand(summary_label.as(gtk.Widget), 1);
                gtk.Label.setWrap(summary_label, 0);
                gtk.Label.setEllipsize(summary_label, .end);
                gtk.Label.setMaxWidthChars(summary_label, 35);
                gtk.Label.setWidthChars(summary_label, -1);
                gtk.Box.append(right_box, summary_label.as(gtk.Widget));
                gtk.Grid.attach(content_grid, right_box.as(gtk.Widget), 1, 0, 1, 2);

                const frame = gtk.Frame.new(null);
                gtk.Frame.setChild(frame, content_grid.as(gtk.Widget));
                gtk.Widget.setSizeRequest(frame.as(gtk.Widget), 300, -1);
                gtk.Widget.setHexpand(frame.as(gtk.Widget), 0);
                gtk.Widget.setHalign(frame.as(gtk.Widget), .fill);
                gtk.Widget.setMarginStart(frame.as(gtk.Widget), 2);
                gtk.Widget.setMarginEnd(frame.as(gtk.Widget), 2);
                gtk.Widget.setMarginTop(frame.as(gtk.Widget), 1);
                gtk.Widget.setMarginBottom(frame.as(gtk.Widget), 1);
                gtk.Widget.addCssClass(frame.as(gtk.Widget), "card");
                gtk.ListItem.setChild(list_item, frame.as(gtk.Widget));
            }

            fn bind(_: *gtk.SignalListItemFactory, item: *gobject.Object, page: *Self) callconv(.c) void {
                const list_item = gobject.ext.cast(gtk.ListItem, item) orelse return;
                const object = gobject.ext.cast(AppstreamAppObject, gtk.ListItem.getItem(list_item) orelse return) orelse return;
                const frame = gobject.ext.cast(gtk.Frame, gtk.ListItem.getChild(list_item) orelse return) orelse return;
                const content_grid = gobject.ext.cast(gtk.Grid, gtk.Frame.getChild(frame) orelse return) orelse return;
                const icon = gobject.ext.cast(gtk.Image, gtk.Grid.getChildAt(content_grid, 0, 0) orelse return) orelse return;
                const right_box = gobject.ext.cast(gtk.Box, gtk.Grid.getChildAt(content_grid, 1, 0) orelse return) orelse return;
                const title_grid = gobject.ext.cast(gtk.Grid, gtk.Widget.getFirstChild(right_box.as(gtk.Widget)) orelse return) orelse return;
                const name_label = gobject.ext.cast(gtk.Label, gtk.Grid.getChildAt(title_grid, 0, 0) orelse return) orelse return;
                const status_icon = gobject.ext.cast(gtk.Image, gtk.Grid.getChildAt(title_grid, 1, 0) orelse return) orelse return;
                const summary_label = gobject.ext.cast(gtk.Label, gtk.Widget.getLastChild(right_box.as(gtk.Widget)) orelse return) orelse return;

                var markup_buffer: [512]u8 = undefined;
                const escaped = glib.markupEscapeText(object.getName(), -1);
                defer glib.free(escaped);
                const markup = std.fmt.bufPrintSentinel(&markup_buffer, "<span weight=\"semibold\">{s}</span>", .{escaped}, 0) catch object.getName();
                gtk.Label.setMarkup(name_label, markup);
                gtk.Label.setLabel(summary_label, object.getSummary());

                showRowStatus(status_icon, object);
                page.priv().row_icons.put(std.heap.c_allocator, object, status_icon) catch {};
                setAppIcon(icon, object);
            }

            fn unbind(_: *gtk.SignalListItemFactory, item: *gobject.Object, page: *Self) callconv(.c) void {
                const list_item = gobject.ext.cast(gtk.ListItem, item) orelse return;
                const object = gobject.ext.cast(AppstreamAppObject, gtk.ListItem.getItem(list_item) orelse return) orelse return;
                const child = gtk.ListItem.getChild(list_item) orelse return;
                const icon = page.priv().row_icons.get(object) orelse return;
                // another row may have been bound to the app since.
                if (gtk.Widget.isAncestor(icon.as(gtk.Widget), child) != 0) _ = page.priv().row_icons.remove(object);
            }
        };
        _ = gtk.SignalListItemFactory.signals.setup.connect(factory, *Self, &callbacks.setup, self, .{});
        _ = gtk.SignalListItemFactory.signals.bind.connect(factory, *Self, &callbacks.bind, self, .{});
        _ = gtk.SignalListItemFactory.signals.unbind.connect(factory, *Self, &callbacks.unbind, self, .{});
        gtk.GridView.setFactory(p.list_flatpaks, factory.as(gtk.ListItemFactory));
        factory.as(gobject.Object).unref();
    }

    fn showRowStatus(icon: *gtk.Image, app: *AppstreamAppObject) void {
        if (app.isInstalled()) {
            gtk.Image.setFromIconName(icon, "object-select-symbolic");
            gtk.Widget.setTooltipText(icon.as(gtk.Widget), translations._("Installed"));
            a11y.setName(icon.as(gtk.Widget), translations._("Installed"));
            gtk.Widget.setVisible(icon.as(gtk.Widget), 1);
        } else {
            gtk.Image.setFromIconName(icon, "security-high-symbolic");
            gtk.Widget.setTooltipText(icon.as(gtk.Widget), translations._("Verified"));
            a11y.setName(icon.as(gtk.Widget), translations._("Verified"));
            gtk.Widget.setVisible(icon.as(gtk.Widget), @intFromBool(app.isVerified()));
        }
    }

    pub fn redraw(self: *Self, app: *AppstreamAppObject) void {
        if (self.priv().row_icons.get(app)) |icon| showRowStatus(icon, app);
    }

    fn onAppActivated(_: *gtk.GridView, position: c_uint, self: *Self) callconv(.c) void {
        const selection = self.priv().selection orelse return;
        const item: *gobject.Object = @ptrCast(@alignCast(gio.ListModel.getItem(selection.as(gio.ListModel), position) orelse return));
        std.debug.print("position: {}", .{position});
        defer item.unref();
        const app = gobject.ext.cast(AppstreamAppObject, item) orelse return;
        // the user picked another app, so a late refresh must not replace it.
        self.priv().pending_app_id_len = 0;
        self.showDetails(app);
    }

    fn onBackClicked(_: *gtk.Button, self: *Self) callconv(.c) void {
        self.showList();
    }

    fn onDescriptionRevealClicked(_: *gtk.Button, self: *Self) callconv(.c) void {
        const p = self.priv();
        const revealed = gtk.Revealer.getRevealChild(p.description_revealer) != 0;
        gtk.Revealer.setRevealChild(p.description_revealer, @intFromBool(!revealed));
        gtk.Button.setLabel(p.description_reveal_button, if (revealed) translations._("Show more") else translations._("Show less"));
    }

    fn onInstallClicked(_: *gtk.Button, self: *Self) callconv(.c) void {
        const p = self.priv();
        const app = p.selected_app orelse return;
        const remotes = app.getRemotes();
        const selected: usize = @intCast(gtk.DropDown.getSelected(p.overlay_remote_selection));
        if (selected >= remotes.len) return;
        const remote = remotes[selected];
        std.log.info("Flatpak install stub: app={s} remote={s} scope={s}", .{
            app.getId(),
            remote.Name,
            if (remote.Scope == .user) "user" else "system",
        });

        const argv = ShellyCommands.installFlatpak(std.heap.c_allocator, stripDesktopName(app.getId()), remote.Scope, remote.Name) catch return;
        defer std.mem.Allocator.free(std.heap.c_allocator, argv);

        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer names.deinit(std.heap.c_allocator);

        names.append(std.heap.c_allocator, app.getName()) catch {};

        if (support.getWindow(ShellyWindow, self)) |win| {
            win.startTransaction(.{
                .title = translations._("Installing Flatpak"),
                .argv = argv,
                .packages = names.items,
                .on_complete = &onTransactionComplete,
                .privileged = false,
                .ctx = self,
            });
        }
    }

    fn stripDesktopName(name: []const u8) []const u8 {
        if (StringHelper.countCharacter(name, '.') > 2) {
            const trimmed = StringHelper.stripSuffix(name, ".desktop");
            return trimmed;
        }
        return name;
    }

    fn onUninstallClicked(_: *gtk.Button, self: *Self) callconv(.c) void {
        const p = self.priv();
        const app = p.selected_app orelse return;

        std.log.info("Flatpak Remove: app={s}", .{app.getId()});

        var remove_config = false;
        if (runtime.config) |cfg_service| {
            if (cfg_service.get()) |cfg| {
                remove_config = cfg.PackageManagementRemoveConfigs;
            } else |_| {}
        }

        var buf: [512]u8 = undefined;
        const message = std.fmt.bufPrintSentinel(
            &buf,
            "{s} {s}?",
            .{ translations._("Remove"), app.getName() },
            0,
        ) catch translations._("Remove this Flatpak?");

        const dialog = FlatpakRemoveDialog.new(translations._("Remove Flatpak"), message, &onRemoveResponse, self);
        dialog.setButtons(translations._("Remove"), translations._("Cancel"));
        dialog.setDefaultRemoveConfig(remove_config);

        if (support.getWindow(ShellyWindow, self)) |win| {
            win.showLockout(dialog.as(gtk.Widget));
            dialog.focusConfirm();
        }
    }

    fn onRemoveResponse(ctx: ?*anyopaque, confirmed: bool, remove_config: bool) void {
        const self: *FlatpakInstallView = @ptrCast(@alignCast(ctx.?));
        if (support.getWindow(ShellyWindow, self)) |win| win.hideLockout();

        if (!confirmed) return;

        const p = self.priv();
        const pkg = p.selected_app orelse return;

        const argv = ShellyCommands.removeFlatpak(std.heap.c_allocator, pkg.getId(), null, remove_config) catch {
            return;
        };
        defer std.heap.c_allocator.free(argv);

        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer names.deinit(std.heap.c_allocator);
        names.append(std.heap.c_allocator, pkg.getName()) catch {};

        if (support.getWindow(ShellyWindow, self)) |win| {
            win.startTransaction(.{
                .title = translations._("Removing Flatpak"),
                .argv = argv,
                .packages = names.items,
                .on_complete = &onTransactionCompleteRemove,
                .privileged = false,
                .ctx = self,
            });
        }
    }

    fn onTransactionComplete(ctx: *anyopaque, success: bool) void {
        const self: *FlatpakInstallView = @ptrCast(@alignCast(ctx));
        if (!success) return;

        self.setOverlayInstallState(true);
    }

    fn onTransactionCompleteRemove(ctx: *anyopaque, success: bool) void {
        const self: *FlatpakInstallView = @ptrCast(@alignCast(ctx));
        if (!success) return;

        self.setOverlayInstallState(false);
    }

    /// Technically this could introduce issues in the future with a non-global lockout
    /// The shown app could change during a transaction, marking the wrong one
    /// Would need a refactor when we get there
    /// But okay for now as that is a larger WIP item
    fn setOverlayInstallState(self: *Self, installed: bool) void {
        const p = self.priv();
        p.installed_generation +%= 1;
        // rows can move while details are open, so use the app, not its place.
        const app = p.selected_app orelse return;
        app.setInstalled(installed);
        self.redraw(app);

        gtk.Widget.setVisible(p.overlay_install_button.as(gtk.Widget), if (installed) 0 else 1);
        gtk.Widget.setVisible(p.overlay_uninstall_button.as(gtk.Widget), if (installed) 1 else 0);
    }

    fn onRemoteSelected(_: *gobject.Object, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
        if (self.priv().suppress_remote_notify) return;
        self.requestSelectedRemoteInfo();
    }

    fn onPermissionsClicked(_: *gtk.Button, self: *Self) callconv(.c) void {
        const app = self.priv().selected_app orelse return;

        const dlg = PermissionsDialog.new(translations._("Permissions"), app.getName(), app.getPermissions(), &onClose, self);
        if (support.getWindow(ShellyWindow, self)) |win| win.showLockout(dlg.as(gtk.Widget));
    }

    fn onAddonsClicked(_: *gtk.Button, self: *Self) callconv(.c) void {
        const p = self.priv();
        const app = p.selected_app orelse return;
        const addons = app.getAddons();
        if (addons.len == 0) return;

        const dlg = AddonsDialog.new(translations._("Available Addons"), app.getName(), addons, &onAddonInstall, &onClose, self);
        if (support.getWindow(ShellyWindow, self)) |win| win.showLockout(dlg.as(gtk.Widget));
    }

    fn onAddonInstall(opaque_ctx: ?*anyopaque, addon: *const flatpak.AppstreamApp, button: *gtk.Button) void {
        const self: *FlatpakInstallView = @ptrCast(@alignCast(opaque_ctx orelse return));
        const p = self.priv();
        if (p.disposed) return;
        const app = p.selected_app orelse return;

        const addon_remote = resolveAddonRemote(addon, app.getRemotes());
        std.log.info("Flatpak addon install: addon={s} remote={s} scope={s}", .{
            addon.Id,
            if (addon_remote.name.len > 0) addon_remote.name else "(default)",
            if (addon_remote.scope == .user) "user" else "system",
        });

        const argv = ShellyCommands.installFlatpakEx(std.heap.c_allocator, addon.Id, addon_remote.scope, addon_remote.name, true) catch return;
        defer std.mem.Allocator.free(std.heap.c_allocator, argv);

        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer names.deinit(std.heap.c_allocator);
        names.append(std.heap.c_allocator, if (addon.Name.len > 0) addon.Name else addon.Id) catch {};

        const ctx = std.heap.c_allocator.create(AddonInstallCtx) catch return;
        ctx.* = .{
            .page = self,
            .generation = p.addon_generation,
            .button = button,
        };

        if (support.getWindow(ShellyWindow, self)) |win| {
            win.startTransaction(.{
                .title = translations._("Installing Flatpak addon"),
                .argv = argv,
                .packages = names.items,
                .on_complete = &onAddonTransactionComplete,
                .privileged = false,
                .ctx = ctx,
            });
        } else {
            std.heap.c_allocator.destroy(ctx);
            gtk.Widget.setSensitive(button.as(gtk.Widget), 1);
        }
    }

    fn onAddonTransactionComplete(opaque_ctx: *anyopaque, success: bool) void {
        const ctx: *AddonInstallCtx = @ptrCast(@alignCast(opaque_ctx));
        defer std.heap.c_allocator.destroy(ctx);

        const self = ctx.page;
        const p = self.priv();
        if (p.disposed or ctx.generation != p.addon_generation) return;

        // The lockout is reused for the transaction page; if the user closed
        // the addons dialog the button may no longer be attached to a window.
        if (gtk.Widget.getRoot(ctx.button.as(gtk.Widget)) != null) {
            gtk.Widget.setSensitive(ctx.button.as(gtk.Widget), @intFromBool(!success));
            if (success) gtk.Button.setLabel(ctx.button, translations._("Installed"));
        }
    }

    fn onVersionHistoryClicked(_: *gtk.Button, self: *Self) callconv(.c) void {
        const app = self.priv().selected_app orelse return;

        var entries: std.ArrayListUnmanaged(Entry) = .empty;
        errdefer {
            for (entries.items) |e| {
                std.heap.c_allocator.free(e.version);
                if (e.note) |n| std.heap.c_allocator.free(n);
            }
            entries.deinit(std.heap.c_allocator);
        }

        for (app.getReleases()) |release| {
            const version = std.heap.c_allocator.dupeSentinel(u8, release.Version, 0) catch continue;
            const note = std.heap.c_allocator.dupeSentinel(u8, release.Description, 0) catch {
                std.heap.c_allocator.free(version);
                continue;
            };
            entries.append(std.heap.c_allocator, .{ .version = version, .note = note, .date = "" }) catch {
                std.heap.c_allocator.free(version);
                std.heap.c_allocator.free(note);
                continue;
            };
        }

        const owned = entries.toOwnedSlice(std.heap.c_allocator) catch return;
        const dlg = VersionHistoryDialog.new(translations._("Version History"), app.getName(), owned, &onClose, self);

        if (support.getWindow(ShellyWindow, self)) |win| {
            win.showLockout(dlg.as(gtk.Widget));
        }
    }

    fn onClose(ctx: ?*anyopaque) void {
        const self: *FlatpakInstallView = @ptrCast(@alignCast(ctx.?));

        if (support.getWindow(ShellyWindow, self)) |win| win.hideLockout();
    }

    pub fn showList(self: *Self) void {
        const p = self.priv();
        gtk.Stack.setVisibleChild(p.content_stack, p.list_overlay.as(gtk.Widget));
        self.clearDetails();
    }

    pub fn openAppById(self: *Self, app_id: []const u8) void {
        const p = self.priv();
        p.category = .@"All Applications";
        p.search_len = 0;
        if (p.filter) |f| gtk.Filter.changed(f.as(gtk.Filter), .different);
        if (p.catalog_ready) {
            self.updateCollectionWait();
            // the refresh may still bring in an app published after the shown catalog.
            if (self.resolveAppById(app_id) or (p.loaded and !p.refreshing)) return;
        }
        if (app_id.len == 0 or app_id.len > p.pending_app_id.len)
            return;
        const len = @min(app_id.len, p.pending_app_id.len);
        @memcpy(p.pending_app_id[0..len], app_id[0..len]);
        p.pending_app_id_len = len;
    }

    fn resolveAppById(self: *Self, app_id: []const u8) bool {
        const p = self.priv();
        const selection = p.selection orelse return false;
        const model = selection.as(gio.ListModel);
        const count = gio.ListModel.getNItems(model);

        var position: c_uint = 0;
        while (position < count) : (position += 1) {
            const item: *gobject.Object = @ptrCast(@alignCast(
                gio.ListModel.getItem(
                    model,
                    position,
                ) orelse continue,
            ));
            defer item.unref();

            const app = gobject.ext.cast(
                AppstreamAppObject,
                item,
            ) orelse continue;

            if (!std.mem.eql(u8, app.getId(), app_id))
                continue;

            self.showDetails(app);
            return true;
        }

        self.showList();
        self.updateNoResults();
        return false;
    }

    fn openPendingApp(self: *Self) void {
        const p = self.priv();

        if (p.pending_app_id_len == 0)
            return;

        const app_id =
            p.pending_app_id[0..p.pending_app_id_len];

        // Clear the logical pending value before opening the details page.
        // The bytes remain valid for the duration of resolveAppById().
        p.pending_app_id_len = 0;

        // a catalog without the app may be about to be refreshed.
        if (!self.resolveAppById(app_id) and p.refreshing) p.pending_app_id_len = app_id.len;
    }

    fn showDetails(self: *Self, app: *AppstreamAppObject) void {
        const p = self.priv();
        self.clearDetails();
        p.selected_app = app;
        _ = app.as(gobject.Object).ref();

        gtk.Label.setLabel(p.overlay_name_label, if (app.getName().len > 0) app.getName() else app.getId());
        gtk.Label.setLabel(p.overlay_author_label, if (app.getDeveloperName().len > 0) app.getDeveloperName() else translations._("Unknown developer"));
        setAppIcon(p.overlay_icon, app);

        var version_buffer: [256]u8 = undefined;
        const releases = app.getReleases();
        const version = if (releases.len > 0 and releases[0].Version.len > 0) releases[0].Version else translations._("Unknown");
        gtk.Label.setLabel(p.overlay_version_label, std.fmt.bufPrintSentinel(&version_buffer, "{s}: {s}", .{ translations._("Version"), version }, 0) catch translations._("Version: Unknown"));

        const remotes = app.getRemotes();
        if (remotes.len > 0) {
            gtk.Label.setLabel(p.overlay_size_label, translations._("Size: Loading..."));
        } else {
            gtk.Label.setLabel(p.overlay_size_label, translations._("Size: Unknown"));
        }

        var license_buffer: [256]u8 = undefined;
        const license = if (app.getProjectLicense().len > 0) app.getProjectLicense() else translations._("Unknown");
        gtk.Label.setLabel(p.overlay_license_label, std.fmt.bufPrintSentinel(&license_buffer, "{s}: {s}", .{ translations._("License"), license }, 0) catch translations._("License: Unknown"));
        gtk.Label.setLabel(p.overlay_summary_label, if (app.getSummary().len > 0) app.getSummary() else translations._("No summary available"));
        const addon_count = app.getAddons().len;
        gtk.Widget.setVisible(p.overlay_show_plugin_button.as(gtk.Widget), @intFromBool(addon_count > 0));
        gtk.Widget.setSensitive(p.overlay_show_plugin_button.as(gtk.Widget), 1);
        if (addon_count > 0) {
            var addons_buffer: [128]u8 = undefined;
            gtk.Button.setLabel(p.overlay_show_plugin_button, std.fmt.bufPrintSentinel(&addons_buffer, "{s} ({d})", .{ translations._("Addons"), addon_count }, 0) catch translations._("Addons"));
        }
        self.populateRemotes(app);
        self.setDescription(app.getDescription());
        self.populateScreenshots(app);
        self.populateLinks(app);

        gtk.Stack.setVisibleChild(p.content_stack, p.overlay_panel.as(gtk.Widget));

        if (app.isInstalled()) {
            _ = gtk.Widget.setVisible(p.overlay_uninstall_button.as(gtk.Widget), 1);
            _ = gtk.Widget.setVisible(p.overlay_install_button.as(gtk.Widget), 0);
        } else {
            _ = gtk.Widget.setVisible(p.overlay_uninstall_button.as(gtk.Widget), 0);
            _ = gtk.Widget.setVisible(p.overlay_install_button.as(gtk.Widget), 1);
            _ = gtk.Widget.grabFocus(p.overlay_install_button.as(gtk.Widget));
        }
    }

    fn populateRemotes(self: *Self, app: *AppstreamAppObject) void {
        const p = self.priv();
        const strings = gtk.StringList.new(null);
        defer strings.as(gobject.Object).unref();
        const remotes = app.getRemotes();
        std.log.debug("remotes {d}", .{remotes.len});
        for (remotes) |remote| {
            var buffer: [512]u8 = undefined;
            const label = std.fmt.bufPrintSentinel(&buffer, "{s} ({s})", .{ remote.Name, if (remote.Scope == .user) translations._("user") else translations._("system") }, 0) catch continue;
            gtk.StringList.append(strings, label);
        }
        p.suppress_remote_notify = true;
        defer p.suppress_remote_notify = false;
        gtk.DropDown.setModel(p.overlay_remote_selection, strings.as(gio.ListModel));
        gtk.DropDown.setSelected(p.overlay_remote_selection, 0);
        gtk.Widget.setSensitive(p.overlay_remote_selection.as(gtk.Widget), @intFromBool(remotes.len > 0));
        gtk.Widget.setSensitive(p.overlay_install_button.as(gtk.Widget), @intFromBool(remotes.len > 0));
        if (remotes.len > 0) self.requestRemoteInfo(remotes[0].Name, app);
        gtk.Widget.setVisible(p.overlay_remote_selection.as(gtk.Widget), @intFromBool(remotes.len > 1));
    }

    fn requestSelectedRemoteInfo(self: *Self) void {
        const p = self.priv();
        const app = p.selected_app orelse return;
        const remotes = app.getRemotes();
        const selected = gtk.DropDown.getSelected(p.overlay_remote_selection);
        if (selected == std.math.maxInt(u32) or selected >= remotes.len) return;
        self.requestRemoteInfo(remotes[selected].Name, app);
    }

    fn requestRemoteInfo(self: *Self, remote: []const u8, app: *AppstreamAppObject) void {
        const p = self.priv();
        p.remote_info_generation +%= 1;
        const request_generation = p.remote_info_generation;
        gtk.Label.setLabel(p.overlay_size_label, translations._("Size: Loading..."));

        const load = std.heap.c_allocator.create(RemoteInfoLoad) catch {
            self.markRemoteInfoUnavailable(app);
            return;
        };
        const owned_remote = std.heap.c_allocator.dupeSentinel(u8, remote, 0) catch {
            std.heap.c_allocator.destroy(load);
            self.markRemoteInfoUnavailable(app);
            return;
        };
        const owned_app_id = std.heap.c_allocator.dupeSentinel(u8, app.getId(), 0) catch {
            std.heap.c_allocator.free(owned_remote);
            std.heap.c_allocator.destroy(load);
            self.markRemoteInfoUnavailable(app);
            return;
        };
        load.* = .{
            .page = self,
            .details_generation = p.details_generation,
            .request_generation = request_generation,
            .remote = owned_remote,
            .app = app,
            .app_id = owned_app_id,
        };
        _ = self.as(gobject.Object).ref();
        const thread = std.Thread.spawn(.{}, remoteInfoWorker, .{load}) catch {
            cleanupRemoteInfoLoad(load);
            self.markRemoteInfoUnavailable(app);
            return;
        };
        thread.detach();
    }

    /// Records that the remote reference could not be read at all, so the
    /// permissions button opens an explicit unavailable state instead of
    /// staying disabled with only the size label to explain why.
    fn markRemoteInfoUnavailable(self: *Self, app: *AppstreamAppObject) void {
        const p = self.priv();
        gtk.Label.setLabel(p.overlay_size_label, translations._("Size: Unavailable"));
        app.setPermissions(null);
        gtk.Widget.setSensitive(p.overlay_permissions_button.as(gtk.Widget), 1);
    }

    fn remoteInfoWorker(load: *RemoteInfoLoad) void {
        var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
        defer threaded.deinit();
        const cli: ShellyCli = .{ .allocator = std.heap.c_allocator, .io = threaded.io() };
        const parsed = cli.get_flatpak_remote_info(stripDesktopName(load.app_id)) catch {
            load.failed = true;
            _ = glib.idleAdd(&remoteInfoComplete, load);
            return;
        };

        defer parsed.deinit();
        if (parsed.value.hits.len == 0) {
            load.failed = true;
            _ = glib.idleAdd(&remoteInfoComplete, load);
            return;
        }
        const hit = selectRemoteHit(parsed.value.hits, load.remote);
        load.download_size = hit.download_size;
        load.installed_size = hit.installed_size;

        // An empty list is cloned rather than aliased to a static literal, so
        // `cleanupRemoteInfoLoad` can free every row it holds.
        if (hit.permission_rows) |rows| {
            load.permissions = flatpak.Hit.cloneRows(std.heap.c_allocator, rows) catch {
                load.failed = true;
                _ = glib.idleAdd(&remoteInfoComplete, load);
                return;
            };
        }

        _ = glib.idleAdd(&remoteInfoComplete, load);
    }

    fn remoteInfoComplete(data: ?*anyopaque) callconv(.c) c_int {
        const load: *RemoteInfoLoad = @ptrCast(@alignCast(data orelse return 0));
        const p = load.page.priv();
        if (!p.disposed and p.selected_app != null and
            p.details_generation == load.details_generation and
            p.remote_info_generation == load.request_generation)
        {
            if (load.failed) {
                gtk.Label.setLabel(p.overlay_size_label, translations._("Size: Unavailable"));
                load.app.setPermissions(null);
            } else {
                var download_buffer: [64]u8 = undefined;
                var installed_buffer: [64]u8 = undefined;
                var label_buffer: [192]u8 = undefined;
                const download = SizeConverter.convert_null_term(&download_buffer, load.download_size);
                const installed = SizeConverter.convert_null_term(&installed_buffer, load.installed_size);
                const label = std.fmt.bufPrintSentinel(&label_buffer, "{s}: {s}  •  {s}: {s}", .{ translations._("Download"), download, translations._("Installed"), installed }, 0) catch translations._("Size: Unavailable");
                gtk.Label.setLabel(p.overlay_size_label, label);
                load.app.setPermissions(load.permissions);
            }
            gtk.Widget.setSensitive(p.overlay_permissions_button.as(gtk.Widget), 1);
        }
        cleanupRemoteInfoLoad(load);
        return 0;
    }

    fn cleanupRemoteInfoLoad(load: *RemoteInfoLoad) void {
        load.page.as(gobject.Object).unref();
        std.heap.c_allocator.free(load.remote);
        std.heap.c_allocator.free(load.app_id);
        if (load.permissions) |rows| {
            for (rows) |row| {
                // The display copy made in `setPermissions` owns its own strings,
                // so every c_allocator dupe `cloneRows` took is released here.
                std.heap.c_allocator.free(row.concern);
                std.heap.c_allocator.free(row.tier);
                std.heap.c_allocator.free(row.state);
                for (row.items) |item| std.heap.c_allocator.free(item);
                std.heap.c_allocator.free(row.items);
            }
            std.heap.c_allocator.free(rows);
        }
        std.heap.c_allocator.destroy(load);
    }

    fn setDescription(self: *Self, description: [:0]const u8) void {
        const p = self.priv();
        if (descriptionSplitIndex(description)) |index| {
            const preview = g_strndup(description.ptr, index);
            defer glib.free(preview);
            gtk.Label.setLabel(p.overlay_description_label, preview);
            gtk.Label.setLabel(p.overlay_description_label_full, description[index + 1 ..]);
            gtk.Widget.setVisible(p.description_reveal_button.as(gtk.Widget), 1);
        } else {
            gtk.Label.setLabel(p.overlay_description_label, if (description.len > 0) description else translations._("No description available."));
            gtk.Label.setLabel(p.overlay_description_label_full, "");
            gtk.Widget.setVisible(p.description_reveal_button.as(gtk.Widget), 1);
        }
        gtk.Revealer.setRevealChild(p.description_revealer, 0);
        gtk.Button.setLabel(p.description_reveal_button, translations._("Show more"));
    }

    fn populateScreenshots(self: *Self, app: *AppstreamAppObject) void {
        const p = self.priv();
        const carousel = Carousel.new();
        var count: usize = 0;
        for (app.getScreenshots()) |screenshot| {
            const screenshot_url = firstScreenshotUrl(screenshot) orelse continue;
            const picture = gtk.Picture.new();
            gtk.Picture.setCanShrink(picture, 1);
            gtk.Picture.setContentFit(picture, .contain);
            gtk.Widget.setSizeRequest(picture.as(gtk.Widget), -1, 584);
            gtk.Widget.setHexpand(picture.as(gtk.Widget), 1);
            gtk.Widget.setVexpand(picture.as(gtk.Widget), 1);
            gtk.Widget.setHalign(picture.as(gtk.Widget), .center);
            gtk.Widget.setValign(picture.as(gtk.Widget), .center);
            carousel.addWidget(picture.as(gtk.Widget));
            self.loadScreenshot(picture, screenshot_url, p.details_generation);
            count += 1;
        }

        if (count == 0) {
            carousel.as(gobject.Object).unref();
            gtk.Widget.setVisible(p.overlay_screenshots_container.as(gtk.Widget), 0);
            return;
        }
        gtk.Widget.setVisible(p.overlay_screenshots_container.as(gtk.Widget), 1);
        gtk.Box.append(p.overlay_screenshots_container, carousel.as(gtk.Widget));
        const dots = CarouselIndicatorDots.new(carousel);
        gtk.Box.append(p.overlay_screenshots_container, dots.as(gtk.Widget));
    }

    fn loadScreenshot(self: *Self, picture: *gtk.Picture, url: [:0]const u8, generation: u64) void {
        const load = std.heap.c_allocator.create(ScreenshotLoad) catch {
            gtk.Widget.setTooltipText(picture.as(gtk.Widget), translations._("Could not load this application screenshot."));
            return;
        };
        const owned_url = std.heap.c_allocator.dupeSentinel(u8, url, 0) catch {
            std.heap.c_allocator.destroy(load);
            gtk.Widget.setTooltipText(picture.as(gtk.Widget), translations._("Could not load this application screenshot."));
            return;
        };
        load.* = .{
            .page = self,
            .picture = picture,
            .generation = generation,
            .url = owned_url,
        };
        _ = self.as(gobject.Object).ref();
        _ = picture.as(gobject.Object).ref();
        const thread = std.Thread.spawn(.{}, screenshotWorker, .{load}) catch {
            cleanupScreenshotLoad(load);
            gtk.Widget.setTooltipText(picture.as(gtk.Widget), translations._("Could not load this application screenshot."));
            return;
        };
        thread.detach();
    }

    fn screenshotWorker(load: *ScreenshotLoad) void {
        var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
        defer threaded.deinit();
        const bytes = downloadScreenshot(threaded.io(), load.url) catch {
            load.failed = true;
            _ = glib.idleAdd(&screenshotComplete, load);
            return;
        };
        load.data = bytes;
        _ = glib.idleAdd(&screenshotComplete, load);
    }

    // Downloads the screenshot fully into memory rather than caching it on
    // disk. The returned buffer is owned by the caller and must be freed with
    // the C allocator once the texture has been created from it.
    fn downloadScreenshot(io: std.Io, url: []const u8) ![]u8 {
        var allocating: std.Io.Writer.Allocating = .init(std.heap.c_allocator);
        errdefer allocating.deinit();

        var client: HttpClient = .{
            .allocator = std.heap.c_allocator,
            .io = io,
        };
        defer client.deinit();

        const response = try client.fetch(.{
            .location = .{ .url = url },
            .response_writer = &allocating.writer,
        });
        if (response.status.class() != .success) return error.HttpStatusNotSuccessful;
        return try allocating.toOwnedSlice();
    }

    fn screenshotComplete(data: ?*anyopaque) callconv(.c) c_int {
        const load: *ScreenshotLoad = @ptrCast(@alignCast(data orelse return 0));
        const p = load.page.priv();
        if (!p.disposed and p.selected_app != null and p.details_generation == load.generation) {
            if (load.failed or load.data == null) {
                gtk.Picture.setPaintable(load.picture, null);
                gtk.Widget.setTooltipText(load.picture.as(gtk.Widget), translations._("Could not download this application screenshot."));
            } else if (textureFromBytes(load.data.?)) |texture| {
                gtk.Picture.setPaintable(load.picture, texture.as(gdk.Paintable));
                texture.unref();
                gtk.Widget.setTooltipText(load.picture.as(gtk.Widget), null);
            } else {
                gtk.Picture.setPaintable(load.picture, null);
                gtk.Widget.setTooltipText(load.picture.as(gtk.Widget), translations._("Could not display the downloaded application screenshot."));
            }
        }
        cleanupScreenshotLoad(load);
        return 0;
    }

    // Decodes the in-memory image bytes into a GdkTexture. The picture keeps its
    // own reference to the texture, so the raw bytes can be freed immediately
    // afterwards and nothing is left behind on disk.
    fn textureFromBytes(data: []const u8) ?*gdk.Texture {
        const bytes = glib.Bytes.new(data.ptr, data.len);
        defer bytes.unref();
        return gdk.Texture.newFromBytes(bytes, null);
    }

    fn cleanupScreenshotLoad(load: *ScreenshotLoad) void {
        load.picture.as(gobject.Object).unref();
        load.page.as(gobject.Object).unref();
        std.heap.c_allocator.free(load.url);
        if (load.data) |bytes| std.heap.c_allocator.free(bytes);
        std.heap.c_allocator.destroy(load);
    }

    fn populateLinks(self: *Self, app: *AppstreamAppObject) void {
        var iterator = app.getUrls().map.iterator();
        while (iterator.next()) |entry| {
            if (entry.value_ptr.*.len == 0) continue;

            const row = gtk.ListBoxRow.new();
            const content = gtk.Box.new(.horizontal, 6);
            gtk.Widget.setMarginTop(content.as(gtk.Widget), 8);
            gtk.Widget.setMarginBottom(content.as(gtk.Widget), 8);
            gtk.Widget.setMarginStart(content.as(gtk.Widget), 6);
            gtk.Widget.setMarginEnd(content.as(gtk.Widget), 6);

            const icon = gtk.Image.newFromIconName(iconForUrlType(entry.key_ptr.*));
            gtk.Widget.setMarginStart(icon.as(gtk.Widget), 6);
            gtk.Widget.setMarginEnd(icon.as(gtk.Widget), 6);
            gtk.Widget.setValign(icon.as(gtk.Widget), .center);
            gtk.Box.append(content, icon.as(gtk.Widget));

            const labels = gtk.Box.new(.vertical, 2);
            gtk.Widget.setHalign(labels.as(gtk.Widget), .start);
            gtk.Widget.setValign(labels.as(gtk.Widget), .center);

            var type_buffer: [128]u8 = undefined;
            const type_label = gtk.Label.new(formatUrlType(&type_buffer, entry.key_ptr.*));
            gtk.Widget.setHalign(type_label.as(gtk.Widget), .start);
            gtk.Label.setXalign(type_label, 0);
            gtk.Box.append(labels, type_label.as(gtk.Widget));

            const url_label = gtk.Label.new(@ptrCast(entry.value_ptr.*.ptr));
            gtk.Widget.addCssClass(url_label.as(gtk.Widget), "dim-label");
            gtk.Widget.addCssClass(url_label.as(gtk.Widget), "caption");
            gtk.Widget.setHalign(url_label.as(gtk.Widget), .start);
            gtk.Label.setXalign(url_label, 0);
            gtk.Label.setSelectable(url_label, 1);
            gtk.Box.append(labels, url_label.as(gtk.Widget));
            gtk.Box.append(content, labels.as(gtk.Widget));

            const spacer = gtk.Box.new(.horizontal, 0);
            gtk.Widget.setHexpand(spacer.as(gtk.Widget), 1);
            gtk.Box.append(content, spacer.as(gtk.Widget));

            const open_link = gtk.LinkButton.newWithLabel(@ptrCast(entry.value_ptr.*.ptr), "");
            gtk.Button.setIconName(open_link.as(gtk.Button), "insert-link-symbolic");
            gtk.Widget.setHalign(open_link.as(gtk.Widget), .end);
            gtk.Widget.setValign(open_link.as(gtk.Widget), .center);
            gtk.Widget.setTooltipText(open_link.as(gtk.Widget), translations._("Open link in browser"));
            gtk.Box.append(content, open_link.as(gtk.Widget));

            gtk.ListBoxRow.setChild(row, content.as(gtk.Widget));
            gtk.ListBox.append(self.priv().overlay_links_box, row.as(gtk.Widget));
        }
    }

    fn iconForUrlType(url_type: []const u8) [:0]const u8 {
        if (std.ascii.eqlIgnoreCase(url_type, "homepage")) return "go-home";
        if (std.ascii.eqlIgnoreCase(url_type, "bugtracker")) return "dialog-warning";
        if (std.ascii.eqlIgnoreCase(url_type, "donation")) return "emblem-favorite";
        if (std.ascii.eqlIgnoreCase(url_type, "faq")) return "help-faq";
        if (std.ascii.eqlIgnoreCase(url_type, "help")) return "help-browser";
        if (std.ascii.eqlIgnoreCase(url_type, "vcs-browser")) return "folder-saved-search";
        if (std.ascii.eqlIgnoreCase(url_type, "contact")) return "mail-send-receive";
        if (std.ascii.eqlIgnoreCase(url_type, "translate")) return "accessories-dictionary";
        return "web-browser";
    }

    fn formatUrlType(buffer: *[128]u8, url_type: []const u8) [:0]const u8 {
        if (url_type.len == 0) return "";
        if (std.ascii.eqlIgnoreCase(url_type, "homepage")) return translations._("Homepage");
        if (std.ascii.eqlIgnoreCase(url_type, "bugtracker")) return translations._("Bug tracker");
        if (std.ascii.eqlIgnoreCase(url_type, "donation")) return translations._("Donation");
        if (std.ascii.eqlIgnoreCase(url_type, "faq")) return translations._("FAQ");
        if (std.ascii.eqlIgnoreCase(url_type, "help")) return translations._("Help");
        if (std.ascii.eqlIgnoreCase(url_type, "vcs-browser")) return translations._("Vcs-browser");
        if (std.ascii.eqlIgnoreCase(url_type, "contact")) return translations._("Contact");
        if (std.ascii.eqlIgnoreCase(url_type, "translate")) return translations._("Translate");
        const len = @min(url_type.len, buffer.len - 1);
        @memcpy(buffer[0..len], url_type[0..len]);
        buffer[0] = std.ascii.toUpper(buffer[0]);
        buffer[len] = 0;
        return buffer[0..len :0];
    }

    fn clearDetails(self: *Self) void {
        const p = self.priv();
        p.details_generation +%= 1;
        p.remote_info_generation +%= 1;
        while (gtk.Widget.getFirstChild(p.overlay_screenshots_container.as(gtk.Widget))) |child| {
            gtk.Box.remove(p.overlay_screenshots_container, child);
        }
        gtk.DropDown.setModel(p.overlay_remote_selection, null);
        gtk.Widget.setSensitive(p.overlay_remote_selection.as(gtk.Widget), 0);
        gtk.Widget.setSensitive(p.overlay_install_button.as(gtk.Widget), 0);
        gtk.Widget.setSensitive(p.overlay_permissions_button.as(gtk.Widget), 0);
        gtk.Widget.setVisible(p.overlay_show_plugin_button.as(gtk.Widget), 0);
        p.addon_generation +%= 1;
        gtk.ListBox.removeAll(p.overlay_links_box);
        if (p.selected_app) |app| {
            app.as(gobject.Object).unref();
            p.selected_app = null;
        }
    }

    fn filterApp(item: *gobject.Object, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Self = @ptrCast(@alignCast(data orelse return 0));
        const p = self.priv();
        const app = gobject.ext.cast(AppstreamAppObject, item) orelse return 0;

        switch (p.category) {
            .@"All Applications" => {},

            .@"Most Wanted" => if (!app.getMembership().contains(.trending)) return 0,
            .Recommended => if (!app.getMembership().contains(.popular)) return 0,
            .@"Recently Updated" => if (!app.getMembership().contains(.recently_updated)) return 0,
            .@"Recently Added" => if (!app.getMembership().contains(.recently_added)) return 0,
            .Verified => if (!app.isVerified()) return 0,
            else => {
                const categories = app.getCategories();
                var found_match = false;
                for (categories) |cat| {
                    if (std.mem.indexOf(u8, cat, p.category.toString()) != null) {
                        found_match = true;
                        break;
                    }
                }
                if (!found_match) return 0;
            },
        }

        const query = p.search_text[0..p.search_len];
        return @intFromBool(search.matchesAnyIgnoreCase(query, &.{ app.getName(), app.getId(), app.getSummary() }));
    }

    pub fn applySearch(self: *Self, text: []const u8) void {
        const p = self.priv();
        const len = @min(text.len, p.search_text.len);
        @memcpy(p.search_text[0..len], text[0..len]);
        p.search_len = len;
        if (p.filter) |filter| gtk.Filter.changed(filter.as(gtk.Filter), .different);
        self.updateNoResults();
    }

    /// The page's search entry holds focus while the user types, and this view's
    /// empty-result overlay never takes focus, so the view needs a target for the
    /// announcement.
    pub fn setSearchEntry(self: *Self, entry: *gtk.SearchEntry) void {
        self.priv().search_entry = entry;
    }

    fn updateNoResults(self: *Self) void {
        const p = self.priv();
        const selection = p.selection orelse return;
        const loaded = if (p.model) |m| gio.ListModel.getNItems(m.as(gio.ListModel)) else 0;
        // without an answer from flathub the status text says so instead.
        const waiting = self.missingCollection();
        const visible = loaded > 0 and !waiting and gio.ListModel.getNItems(selection.as(gio.ListModel)) == 0;
        gtk.Widget.setVisible(p.no_results_overlay.as(gtk.Widget), @intFromBool(visible));

        if (p.search_entry) |entry| {
            // `gtk.Label.getLabel()` is owned by the widget; the helper copies it.
            if (visible) {
                a11y.setDescription(entry.as(gtk.Widget), std.mem.span(gtk.Label.getLabel(p.no_results_label)));
            } else {
                a11y.setDescription(entry.as(gtk.Widget), "");
            }
        }
    }

    pub fn applyCategory(self: *Self, category: Category) void {
        const p = self.priv();
        p.category = category;
        self.showList();
        if (p.filter) |filter| gtk.Filter.changed(filter.as(gtk.Filter), .different);
        self.updateNoResults();
        self.updateCollectionWait();
    }

    fn setAppIcon(icon: *gtk.Image, object: *AppstreamAppObject) void {
        const remotes = object.getRemotes();
        if (remotes.len == 0 or object.getId().len == 0) {
            gtk.Image.setFromIconName(icon, "package-x-generic");
            return;
        }

        const remote = remotes[0];
        var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = if (remote.Scope == .user)
            std.fmt.bufPrintSentinel(&path_buffer, "{s}/flatpak/appstream/{s}/x86_64/active/icons/64x64/{s}.png", .{ g_get_user_data_dir(), remote.Name, object.getId() }, 0) catch null
        else
            std.fmt.bufPrintSentinel(&path_buffer, "/var/lib/flatpak/appstream/{s}/x86_64/active/icons/64x64/{s}.png", .{ remote.Name, object.getId() }, 0) catch null;

        if (path) |value| {
            if (g_file_test(value.ptr, 1 << 4) != 0) {
                gtk.Image.setFromFile(icon, value);
                return;
            }
        }
        gtk.Image.setFromIconName(icon, "package-x-generic");
    }

    fn loadApps(self: *Self, generation: u64) void {
        const p = self.priv();
        const model = p.model orelse return;
        const keep = p.catalog_ready and gio.ListModel.getNItems(model.as(gio.ListModel)) > 0;
        self.hideStatus();
        if (!keep) {
            gio.ListStore.removeAll(model);
            p.catalog_ready = false;
        }
        p.catalog_stale = false;

        const job = self.createLoadJob(generation, keep) catch {
            p.pending_app_id_len = 0;
            if (!keep) self.showStatus(translations._("Could not load Flatpak applications because Shelly ran out of memory. Close other applications and try again."), false);
            return;
        };
        p.refreshing = true;
        if (keep) {
            self.updateCollectionWait();
        } else {
            p.catalog_loading = true;
            p.spinner_source = glib.timeoutAdd(spinner_delay_ms, &onSpinnerDelay, self);
        }
        const thread = std.Thread.spawn(.{}, loadWorker, .{job}) catch {
            if (job.catalog) |catalog| cleanupResult(catalog);
            cleanupInstalled(job.installed);
            cleanupResult(job.refresh);
            p.catalog_loading = false;
            p.refreshing = false;
            p.pending_app_id_len = 0;
            if (!keep) self.showStatus(translations._("Could not start loading Flatpak applications."), false);
            return;
        };
        thread.detach();
    }

    /// every result is allocated up front, so the worker can always report each.
    fn createLoadJob(self: *Self, generation: u64, keep: bool) error{OutOfMemory}!LoadJob {
        const p = self.priv();
        const alloc = std.heap.c_allocator;
        const catalog: ?*LoadResult = if (keep) null else try alloc.create(LoadResult);
        errdefer if (catalog) |result| alloc.destroy(result);
        const installed = try alloc.create(InstalledResult);
        errdefer alloc.destroy(installed);
        const refresh = try alloc.create(LoadResult);

        if (catalog) |result| {
            result.* = .{ .page = self, .generation = generation };
            _ = self.as(gobject.Object).ref();
        }
        installed.* = .{ .page = self, .generation = generation, .installed_generation = p.installed_generation };
        _ = self.as(gobject.Object).ref();
        refresh.* = .{ .page = self, .generation = generation };
        _ = self.as(gobject.Object).ref();
        return .{ .catalog = catalog, .installed = installed, .refresh = refresh, .shown_stamp = p.shown_stamp };
    }

    fn loadWorker(job: LoadJob) void {
        const alloc = std.heap.c_allocator;
        var threaded: std.Io.Threaded = .init(alloc, .{});
        defer threaded.deinit();
        const io = threaded.io();
        const cli: ShellyCli = .{ .allocator = alloc, .io = io };

        var paths: CatalogPaths = undefined;
        paths.init();
        var shown = job.shown_stamp;
        var usable = true;
        if (job.catalog) |catalog| {
            catalog.parsed = savedCatalog(cli, &paths, &shown);
            if (catalog.parsed == null) {
                shown = paths.stamp(io);
                catalog.parsed = listCatalog(cli, &paths, shown);
            }
            usable = if (catalog.parsed) |parsed| parsed.value.len > 0 else false;
            if (!usable) {
                // nothing to show yet, so wait for the first sync.
                cli.sync_remote_appstream_flatpak() catch {};
                if (catalog.parsed) |parsed| parsed.deinit();
                shown = paths.stamp(io);
                catalog.parsed = listCatalog(cli, &paths, shown);
            }
            catalog.failed = catalog.parsed == null;
            catalog.stamp = shown;
            _ = glib.idleAdd(&loadComplete, catalog);
        }

        // the rows do not wait for this answer.
        job.installed.parsed = cli.getInstalledFlatpaks() catch null;
        _ = glib.idleAdd(&installedComplete, job.installed);

        if (usable) {
            cli.sync_remote_appstream_flatpak() catch {};
            const current = paths.stamp(io);
            if (current != shown) {
                job.refresh.parsed = listCatalog(cli, &paths, current);
                job.refresh.stamp = current;
                if (job.refresh.parsed) |parsed| {
                    // the next visit refreshes again rather than losing the marks now.
                    if (!markInstalled(cli, parsed.value)) {
                        parsed.deinit();
                        job.refresh.parsed = null;
                    }
                }
            }
        }
        _ = glib.idleAdd(&refreshComplete, job.refresh);
    }

    const Installation = struct {
        root: []const u8 = "",
        config: []const u8 = "",
        root_buffer: [std.fs.max_path_bytes]u8 = undefined,
        config_buffer: [std.fs.max_path_bytes]u8 = undefined,

        fn init(self: *Installation, base: []const u8) void {
            self.root = std.fmt.bufPrint(&self.root_buffer, "{s}/appstream", .{base}) catch "";
            self.config = std.fmt.bufPrint(&self.config_buffer, "{s}/repo/config", .{base}) catch "";
        }
    };

    const CatalogPaths = struct {
        user: Installation = .{},
        system: Installation = .{},
        cache: []const u8 = "",
        cache_buffer: [std.fs.max_path_bytes]u8 = undefined,

        fn init(self: *CatalogPaths) void {
            self.* = .{};
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            const home = std.fmt.bufPrint(&buffer, "{s}/flatpak", .{g_get_user_data_dir()}) catch "";
            self.user.init(catalog_stamp.baseDir(environ("FLATPAK_USER_DIR"), home));
            self.system.init(catalog_stamp.baseDir(environ("FLATPAK_SYSTEM_DIR"), "/var/lib/flatpak"));
            self.cache = std.fmt.bufPrint(&self.cache_buffer, "{s}/shelly/flatpak-catalog", .{g_get_user_cache_dir()}) catch "";
        }

        fn environ(name: [*:0]const u8) ?[]const u8 {
            return std.mem.span(std.c.getenv(name) orelse return null);
        }

        fn stamp(self: *const CatalogPaths, io: std.Io) u64 {
            return catalog_stamp.read(
                io,
                &.{ self.system.root, self.user.root },
                &.{ self.system.config, self.user.config },
            );
        }
    };

    /// the list saved by an earlier visit, which may be older than the catalog.
    fn savedCatalog(cli: ShellyCli, paths: *const CatalogPaths, stamp: *u64) ?std.json.Parsed([]flatpak.AppstreamApp) {
        const saved = saved_list.read(cli.allocator, cli.io, paths.cache, "flatpak", features.version) orelse return null;
        defer saved.deinit(cli.allocator);
        const parsed = ShellyCli.parseAppstreamApps(cli.allocator, saved.json) catch return null;
        if (parsed.value.len == 0) {
            parsed.deinit();
            return null;
        }
        stamp.* = saved.stamp;
        return parsed;
    }

    fn listCatalog(cli: ShellyCli, paths: *const CatalogPaths, stamp: u64) ?std.json.Parsed([]flatpak.AppstreamApp) {
        const json = cli.getRemoteAppstreamJson() catch return null;
        defer cli.allocator.free(json);
        const parsed = ShellyCli.parseAppstreamApps(cli.allocator, json) catch return null;
        saved_list.write(cli.io, paths.cache, "flatpak", features.version, stamp, json) catch |err|
            std.log.warn("Could not save the Flatpak catalog: {s}", .{@errorName(err)});
        return parsed;
    }

    fn markInstalled(cli: ShellyCli, apps: []flatpak.AppstreamApp) bool {
        const installed = cli.getInstalledFlatpaks() catch return false;
        defer installed.deinit();

        var names: std.StringHashMapUnmanaged(void) = .empty;
        defer names.deinit(cli.allocator);
        for (installed.value) |pkg| names.put(cli.allocator, pkg.Name, {}) catch {};
        for (apps) |*app| {
            if (names.contains(app.Name)) app.Installed = true;
        }
        return true;
    }

    /// true while the page that asked for this load is still showing it.
    fn isCurrent(result: *const LoadResult) bool {
        const p = result.page.priv();
        return !p.disposed and p.loaded and p.load_generation == result.generation;
    }

    fn loadComplete(data: ?*anyopaque) callconv(.c) c_int {
        const result: *LoadResult = @ptrCast(@alignCast(data orelse return 0));
        const page = result.page;
        const p = page.priv();
        if (!isCurrent(result)) {
            cleanupResult(result);
            return 0;
        }
        if (result.failed or result.parsed == null) {
            p.catalog_loading = false;
            p.pending_app_id_len = 0;
            page.showStatus(translations._("Could not load Flatpak applications from the selected remote."), false);
            cleanupResult(result);
            return 0;
        }

        const apps = result.parsed.?.value;
        const end = @min(result.next_index + batch_size, apps.len);
        const model = p.model orelse {
            p.catalog_loading = false;
            p.pending_app_id_len = 0;
            cleanupResult(result);
            return 0;
        };
        for (apps[result.next_index..end]) |app| {
            const object = AppstreamAppObject.new(app) catch continue;
            if (p.collections) |collections| object.setMembership(collections.membership(app.Id));
            gio.ListStore.append(model, object.as(gobject.Object));
            object.as(gobject.Object).unref();
        }
        result.next_index = end;
        if (end > 0) page.hideStatus();
        if (end < apps.len) return 1;

        p.catalog_loading = false;
        p.catalog_ready = true;
        p.shown_stamp = result.stamp;
        if (gio.ListModel.getNItems(model.as(gio.ListModel)) == 0) {
            p.pending_app_id_len = 0;
            page.showStatus(translations._("No Flatpak applications are available."), false);
        } else {
            page.hideStatus();
            page.updateNoResults();
            page.updateCollectionWait();
            page.openPendingApp();
        }
        cleanupResult(result);
        return 0;
    }

    fn installedComplete(data: ?*anyopaque) callconv(.c) c_int {
        const result: *InstalledResult = @ptrCast(@alignCast(data orelse return 0));
        const page = result.page;
        const p = page.priv();
        const current = !p.disposed and p.loaded and p.load_generation == result.generation;
        // the first list is still being filled.
        if (current and p.catalog_loading) return 1;
        if (current and p.installed_generation == result.installed_generation) {
            if (result.parsed) |parsed| page.applyInstalled(parsed.value);
        }
        cleanupInstalled(result);
        return 0;
    }

    fn applyInstalled(self: *Self, installed: []const Flatpak) void {
        const p = self.priv();
        installed_marks.apply(std.heap.c_allocator, p.model orelse return, installed, self) catch return;
        const app = p.selected_app orelse return;
        gtk.Widget.setVisible(p.overlay_install_button.as(gtk.Widget), @intFromBool(!app.isInstalled()));
        gtk.Widget.setVisible(p.overlay_uninstall_button.as(gtk.Widget), @intFromBool(app.isInstalled()));
    }

    fn refreshComplete(data: ?*anyopaque) callconv(.c) c_int {
        const result: *LoadResult = @ptrCast(@alignCast(data orelse return 0));
        const page = result.page;
        const p = page.priv();
        if (!isCurrent(result)) {
            cleanupResult(result);
            return 0;
        }
        // the first list is still being filled.
        if (p.catalog_loading) return 1;

        if (result.parsed) |parsed| {
            const end = @min(result.next_index + batch_size, parsed.value.len);
            for (parsed.value[result.next_index..end]) |app| {
                const object = AppstreamAppObject.new(app) catch continue;
                result.objects.append(std.heap.c_allocator, object.as(gobject.Object)) catch object.as(gobject.Object).unref();
            }
            result.next_index = end;
            if (end < parsed.value.len) return 1;
            page.replaceCatalog(result.objects.items, result.stamp);
        }

        p.refreshing = false;
        page.openPendingApp();
        cleanupResult(result);
        return 0;
    }

    /// swaps in refreshed rows, unless that would move the user's place in the
    /// list. the next visit reads the new catalog anyway.
    fn replaceCatalog(self: *Self, objects: []const *gobject.Object, stamp: u64) void {
        const p = self.priv();
        const model = p.model orelse return;
        p.catalog_stale = true;
        if (gtk.Stack.getVisibleChild(p.content_stack) != p.list_overlay.as(gtk.Widget)) return;
        if (p.pending_app_id_len == 0 and self.listInUse()) return;

        for (objects) |object| {
            const app = gobject.ext.cast(AppstreamAppObject, object) orelse continue;
            if (p.collections) |collections| app.setMembership(collections.membership(app.getId()));
        }
        const old = gio.ListModel.getNItems(model.as(gio.ListModel));
        gio.ListStore.splice(model, 0, old, @constCast(objects.ptr), @intCast(objects.len));
        p.catalog_stale = false;
        p.shown_stamp = stamp;
        if (objects.len == 0) self.showStatus(translations._("No Flatpak applications are available."), false);
        self.updateNoResults();
    }

    fn listInUse(self: *Self) bool {
        const list = self.priv().list_flatpaks;
        if (gtk.Widget.getStateFlags(list.as(gtk.Widget)).focus_within) return true;
        const adjustment = gtk.Scrollable.getVadjustment(list.as(gtk.Scrollable)) orelse return false;
        return gtk.Adjustment.getValue(adjustment) > 0;
    }

    fn collectionOf(category: Category) ?AppstreamAppObject.Collection {
        return switch (category) {
            .@"Most Wanted" => .trending,
            .Recommended => .popular,
            .@"Recently Updated" => .recently_updated,
            .@"Recently Added" => .recently_added,
            else => null,
        };
    }

    /// true when the category needs a flathub answer that never arrived.
    fn missingCollection(self: *Self) bool {
        const p = self.priv();
        const which = collectionOf(p.category) orelse return false;
        const collections = p.collections orelse return true;
        return !collections.has(which);
    }

    /// shows the spinner while a collection filter waits for its first answer.
    fn updateCollectionWait(self: *Self) void {
        const p = self.priv();
        if (!p.catalog_ready) return;
        const model = p.model orelse return;
        if (gio.ListModel.getNItems(model.as(gio.ListModel)) == 0) return;
        if (!self.missingCollection())
            self.hideStatus()
        else if (p.collections_loading)
            self.showStatus(translations._("Loading Flatpak Data..."), true)
        else
            self.showStatus(translations._("Check your internet connection and try again."), false);
    }

    fn loadCollections(self: *Self) void {
        const p = self.priv();
        // flathub sets no deadline on a request, so never queue a second fetch
        // behind a stalled one.
        if (p.collections_loading) return;
        const load = std.heap.c_allocator.create(CollectionsLoad) catch return;
        const collections = std.heap.c_allocator.create(FlathubCollections) catch {
            std.heap.c_allocator.destroy(load);
            return;
        };
        collections.* = .init(std.heap.c_allocator);
        load.* = .{ .page = self, .collections = collections };
        _ = self.as(gobject.Object).ref();

        p.collections_loading = true;
        const thread = std.Thread.spawn(.{}, collectionsWorker, .{load}) catch {
            p.collections_loading = false;
            self.as(gobject.Object).unref();
            destroyCollections(collections);
            std.heap.c_allocator.destroy(load);
            return;
        };
        thread.detach();
    }

    fn collectionsWorker(load: *CollectionsLoad) void {
        const alloc = std.heap.c_allocator;
        var threaded: std.Io.Threaded = .init(alloc, .{});
        defer threaded.deinit();

        var flathub = FlatHubApiService.init(alloc, threaded.io());
        defer flathub.deinit();
        for (std.enums.values(AppstreamAppObject.Collection)) |which| {
            const ids = switch (which) {
                .trending => flathub.getCollectionTrending(1, 20),
                .popular => flathub.getCollectionPopular(1, 20),
                .recently_updated => flathub.getCollectionRecentlyUpdated(1, 20),
                .recently_added => flathub.getCollectionRecentlyAdded(1, 20),
            } catch continue;
            defer {
                for (ids) |id| alloc.free(id);
                alloc.free(ids);
            }
            load.collections.add(which, ids) catch {};
        }
        _ = glib.idleAdd(&collectionsComplete, load);
    }

    fn collectionsComplete(data: ?*anyopaque) callconv(.c) c_int {
        const load: *CollectionsLoad = @ptrCast(@alignCast(data orelse return 0));
        const page = load.page;
        const p = page.priv();
        p.collections_loading = false;
        // a failed fetch keeps the last answer.
        if (p.disposed or load.collections.isEmpty()) {
            destroyCollections(load.collections);
        } else {
            if (p.collections) |old| {
                load.collections.keepMissing(old) catch {};
                destroyCollections(old);
            }
            p.collections = load.collections;
            page.applyCollections();
        }
        if (!p.disposed) page.updateCollectionWait();
        page.as(gobject.Object).unref();
        std.heap.c_allocator.destroy(load);
        return 0;
    }

    fn applyCollections(self: *Self) void {
        const p = self.priv();
        const collections = p.collections orelse return;
        const model = (p.model orelse return).as(gio.ListModel);
        var position: c_uint = 0;
        while (position < gio.ListModel.getNItems(model)) : (position += 1) {
            const item: *gobject.Object = @ptrCast(@alignCast(gio.ListModel.getItem(model, position) orelse continue));
            defer item.unref();
            const app = gobject.ext.cast(AppstreamAppObject, item) orelse continue;
            app.setMembership(collections.membership(app.getId()));
        }
        // the other filters do not read membership, so leave their rows alone.
        if (collectionOf(p.category) == null) return;
        if (p.filter) |filter| gtk.Filter.changed(filter.as(gtk.Filter), .different);
        self.updateNoResults();
    }

    fn destroyCollections(collections: *FlathubCollections) void {
        collections.deinit();
        std.heap.c_allocator.destroy(collections);
    }

    fn onSpinnerDelay(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Self = @ptrCast(@alignCast(data orelse return 0));
        const p = self.priv();
        p.spinner_source = 0;
        if (p.catalog_loading) self.showStatus(translations._("Loading Flatpak Data..."), true);
        return 0;
    }

    fn cancelSpinner(self: *Self) void {
        const p = self.priv();
        if (p.spinner_source == 0) return;
        _ = glib.Source.remove(p.spinner_source);
        p.spinner_source = 0;
    }

    fn hideStatus(self: *Self) void {
        self.cancelSpinner();
        const p = self.priv();
        gtk.Spinner.stop(p.loading_spinner);
        gtk.Widget.setVisible(p.loading_overlay.as(gtk.Widget), 0);
    }

    fn showStatus(self: *Self, message: [:0]const u8, spinning: bool) void {
        self.cancelSpinner();
        const p = self.priv();
        gtk.Label.setLabel(p.loading_label, message);
        gtk.Widget.setVisible(p.loading_spinner.as(gtk.Widget), @intFromBool(spinning));
        if (spinning) gtk.Spinner.start(p.loading_spinner) else gtk.Spinner.stop(p.loading_spinner);
        gtk.Widget.setVisible(p.loading_overlay.as(gtk.Widget), 1);
    }

    fn cleanupInstalled(result: *InstalledResult) void {
        if (result.parsed) |parsed| parsed.deinit();
        result.page.as(gobject.Object).unref();
        std.heap.c_allocator.destroy(result);
    }

    fn cleanupResult(result: *LoadResult) void {
        if (result.parsed) |parsed| parsed.deinit();
        for (result.objects.items) |object| object.unref();
        result.objects.deinit(std.heap.c_allocator);
        result.page.as(gobject.Object).unref();
        std.heap.c_allocator.destroy(result);
    }

    fn dispose(object: *gobject.Object) callconv(.c) void {
        const self = gobject.ext.cast(Self, object) orelse {
            gobject.ext.as(gobject.Object.Class, Class.parent).f_dispose.?(object);
            return;
        };
        const p = self.priv();
        if (!p.disposed) {
            p.disposed = true;
            p.loaded = false;
            p.load_generation +%= 1;

            self.cancelSpinner();
            self.clearDetails();
            gtk.GridView.setModel(p.list_flatpaks, null);
            gtk.GridView.setFactory(p.list_flatpaks, null);
            p.row_icons.deinit(std.heap.c_allocator);
            p.row_icons = .empty;
            if (p.selection) |selection| {
                selection.as(gobject.Object).unref();
                p.selection = null;
            }
            if (p.filter) |filter| {
                filter.as(gobject.Object).unref();
                p.filter = null;
            }
            if (p.model) |model| {
                gio.ListStore.removeAll(model);
                model.as(gobject.Object).unref();
                p.model = null;
            }
            if (p.collections) |collections| {
                destroyCollections(collections);
                p.collections = null;
            }
        }
        gobject.ext.as(gobject.Object.Class, Class.parent).f_dispose.?(object);
    }

    const template_children = .{
        .{ "content_stack", @offsetOf(Private, "content_stack") },
        .{ "list_overlay", @offsetOf(Private, "list_overlay") },
        .{ "list_flatpaks", @offsetOf(Private, "list_flatpaks") },
        .{ "loading_overlay", @offsetOf(Private, "loading_overlay") },
        .{ "loading_spinner", @offsetOf(Private, "loading_spinner") },
        .{ "no_results_overlay", @offsetOf(Private, "no_results_overlay") },
        .{ "no_results_label", @offsetOf(Private, "no_results_label") },
        .{ "loading_label", @offsetOf(Private, "loading_label") },
        .{ "overlay_panel", @offsetOf(Private, "overlay_panel") },
        .{ "overlay_back_button", @offsetOf(Private, "overlay_back_button") },
        .{ "overlay_icon", @offsetOf(Private, "overlay_icon") },
        .{ "overlay_name_label", @offsetOf(Private, "overlay_name_label") },
        .{ "overlay_author_label", @offsetOf(Private, "overlay_author_label") },
        .{ "overlay_version_label", @offsetOf(Private, "overlay_version_label") },
        .{ "overlay_size_label", @offsetOf(Private, "overlay_size_label") },
        .{ "overlay_license_label", @offsetOf(Private, "overlay_license_label") },
        .{ "overlay_screenshots_container", @offsetOf(Private, "overlay_screenshots_container") },
        .{ "overlay_summary_label", @offsetOf(Private, "overlay_summary_label") },
        .{ "overlay_description_label", @offsetOf(Private, "overlay_description_label") },
        .{ "overlay_description_label_full", @offsetOf(Private, "overlay_description_label_full") },
        .{ "description_revealer", @offsetOf(Private, "description_revealer") },
        .{ "description_reveal_button", @offsetOf(Private, "description_reveal_button") },
        .{ "overlay_remote_selection", @offsetOf(Private, "overlay_remote_selection") },
        .{ "overlay_install_button", @offsetOf(Private, "overlay_install_button") },
        .{ "overlay_uninstall_button", @offsetOf(Private, "overlay_uninstall_button") },
        .{ "overlay_show_plugin_button", @offsetOf(Private, "overlay_show_plugin_button") },
        .{ "overlay_permissions_button", @offsetOf(Private, "overlay_permissions_button") },
        .{ "version_history_button", @offsetOf(Private, "version_history_button") },
        .{ "overlay_links_box", @offsetOf(Private, "overlay_links_box") },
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
            const object_class = gobject.ext.as(gobject.Object.Class, class);
            object_class.f_dispose = &dispose;
        }
    };
};

fn descriptionSplitIndex(description: []const u8) ?usize {
    var newline_count: usize = 0;
    for (description, 0..) |character, index| {
        if (character != '\n') continue;
        newline_count += 1;
        if (newline_count == 3 and index + 1 < description.len) return index;
    }
    return null;
}

fn firstScreenshotUrl(screenshot: flatpak.AppstreamScreenshot) ?[:0]const u8 {
    for (screenshot.Images) |image| {
        if (image.Url.len > 0) return image.Url.ptr[0..image.Url.len :0];
    }
    return null;
}

fn selectRemoteHit(hits: []const flatpak.Hit, remote: []const u8) flatpak.Hit {
    for (hits) |hit| {
        if (std.mem.eql(u8, hit.remote, remote)) return hit;
    }
    return hits[0];
}

test "Flatpak details split descriptions only when additional lines exist" {
    try std.testing.expectEqual(@as(?usize, 13), descriptionSplitIndex("one\ntwo\nthree\nfour"));
    try std.testing.expectEqual(@as(?usize, null), descriptionSplitIndex("one\ntwo\nthree"));
    try std.testing.expectEqual(@as(?usize, null), descriptionSplitIndex("one\ntwo\nthree\n"));
}

test "Flatpak details find the first usable screenshot URL" {
    const no_images: flatpak.AppstreamScreenshot = .{};
    try std.testing.expect(firstScreenshotUrl(no_images) == null);

    const images = [_]flatpak.AppstreamImage{
        .{},
        .{ .Url = "https://example.test/screenshot.png" },
    };
    const screenshot: flatpak.AppstreamScreenshot = .{ .Images = &images };
    try std.testing.expectEqualStrings("https://example.test/screenshot.png", firstScreenshotUrl(screenshot).?);
}

test "Flatpak details map AppStream URL types to C# icons" {
    try std.testing.expectEqualStrings("go-home", FlatpakInstallView.iconForUrlType("Homepage"));
    try std.testing.expectEqualStrings("dialog-warning", FlatpakInstallView.iconForUrlType("bugtracker"));
    try std.testing.expectEqualStrings("folder-saved-search", FlatpakInstallView.iconForUrlType("vcs-browser"));
    try std.testing.expectEqualStrings("web-browser", FlatpakInstallView.iconForUrlType("unknown"));
}

test "Flatpak details capitalize AppStream URL type labels" {
    var buffer: [128]u8 = undefined;
    try std.testing.expectEqualStrings("Homepage", FlatpakInstallView.formatUrlType(&buffer, "homepage"));
    try std.testing.expectEqualStrings("Vcs-browser", FlatpakInstallView.formatUrlType(&buffer, "vcs-browser"));
    try std.testing.expectEqualStrings("", FlatpakInstallView.formatUrlType(&buffer, ""));
}

test "Flatpak details prefer the search hit published on the selected remote" {
    const hits = [_]flatpak.Hit{
        .{ .remote = "flathub", .download_size = 1, .installed_size = 2 },
        .{ .remote = "kdeapps", .download_size = 3, .installed_size = 4 },
    };

    const selected = selectRemoteHit(&hits, "kdeapps");
    try std.testing.expectEqual(@as(i64, 3), selected.download_size);
    try std.testing.expectEqual(@as(i64, 4), selected.installed_size);

    const fallback = selectRemoteHit(&hits, "unknown");
    try std.testing.expectEqual(@as(i64, 1), fallback.download_size);
    try std.testing.expectEqual(@as(i64, 2), fallback.installed_size);
}

const AddonRemote = struct {
    name: []const u8 = "",
    scope: flatpak.InstallLevel = .system,
};

fn resolveAddonRemote(addon: *const flatpak.AppstreamApp, parent_remotes: []const flatpak.Remote) AddonRemote {
    for (addon.Remotes) |remote| {
        for (parent_remotes) |parent_remote| {
            if (std.mem.eql(u8, remote.Name, parent_remote.Name)) {
                return .{ .name = remote.Name, .scope = remote.Scope };
            }
        }
    }
    if (addon.Remotes.len > 0) return .{ .name = addon.Remotes[0].Name, .scope = addon.Remotes[0].Scope };
    if (parent_remotes.len > 0) return .{ .name = parent_remotes[0].Name, .scope = parent_remotes[0].Scope };
    return .{};
}

test "Flatpak addon scope resolution prefers matching parent remote" {
    const parent_remotes = [_]flatpak.Remote{
        .{ .Name = "flathub", .Scope = .system },
        .{ .Name = "flathub-beta", .Scope = .user },
    };

    const matching = flatpak.AppstreamApp{
        .Id = "org.example.App.Locale",
        .Remotes = &.{.{ .Name = "flathub-beta", .Scope = .user }},
    };
    const matching_resolved = resolveAddonRemote(&matching, &parent_remotes);
    try std.testing.expectEqualStrings("flathub-beta", matching_resolved.name);
    try std.testing.expectEqual(flatpak.InstallLevel.user, matching_resolved.scope);

    const addon_only = flatpak.AppstreamApp{
        .Id = "org.example.App.Locale",
        .Remotes = &.{.{ .Name = "custom", .Scope = .user }},
    };
    const addon_only_resolved = resolveAddonRemote(&addon_only, &parent_remotes);
    try std.testing.expectEqualStrings("custom", addon_only_resolved.name);
    try std.testing.expectEqual(flatpak.InstallLevel.user, addon_only_resolved.scope);

    const no_addon_remotes = flatpak.AppstreamApp{ .Id = "org.example.App.Locale" };
    const no_addon_resolved = resolveAddonRemote(&no_addon_remotes, &parent_remotes);
    try std.testing.expectEqualStrings("flathub", no_addon_resolved.name);
    try std.testing.expectEqual(flatpak.InstallLevel.system, no_addon_resolved.scope);

    const empty = flatpak.AppstreamApp{ .Id = "org.example.App.Locale" };
    const empty_resolved = resolveAddonRemote(&empty, &.{});
    try std.testing.expectEqualStrings("", empty_resolved.name);
    try std.testing.expectEqual(flatpak.InstallLevel.system, empty_resolved.scope);
}
