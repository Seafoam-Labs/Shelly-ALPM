const std = @import("std");
const diagnostics = @import("diagnostics");
const bindings = @import("Shelly_Ui_Gtk");
const gtk = bindings.gtk;
const gio = bindings.gio;
const glib = bindings.glib;
const gobject = bindings.gobject;
const support = @import("support.zig");
const features = @import("../services/build_features.zig");
const SearchResultObject = @import("../g_objects/search_result_object.zig").SearchResultObject;
const search_model = @import("../models/search_result.zig");
const SearchResult = search_model.SearchResult;
const Source = search_model.Source;
const FlatpakPackageDetail = @import("flatpak_package_detail.zig").FlatpakPackageDetail;
const StandardPackageDetail = @import("package_detail.zig").PackageDetail;
const AurPackageDetail = @import("aur_package_detail.zig").PackageDetail;
const ConfirmDialog = @import("../dialog/page/yn_dialog.zig").ConfirmDialog;
const ShellyWindow = @import("../shelly_window.zig").ShellyWindow;
const ShellyCli = @import("../services/shelly_cli.zig").ShellyCli;
const AtollApiService = @import("../services/atoll_api.zig").AtollApiService;
const ShellyCommands = @import("../services/shelly_operation.zig").ShellyCommands;
const ShellyConfig = @import("../models/shelly_config.zig").ShellyConfig;
const Package = @import("../models/packages.zig").Package;
const RepositoryCopy = @import("../models/packages.zig").RepositoryCopy;
const installedCopy = @import("../models/packages.zig").installedCopy;
const packageTarget = @import("../models/packages.zig").packageTarget;
const AurPackage = @import("../models/aur_package.zig").AurPackage;
const runtime = @import("../services/runtime.zig");
const translations = @import("../helpers/translations.zig");
const a11y = @import("../helpers/a11y.zig");
const sorters = @import("../helpers/sorters.zig");
const appendAurInstalledNames = @import("../helpers/installed.zig").appendAurInstalledNames;
const appendFlatpakInstalledIds = @import("../helpers/installed.zig").appendFlatpakInstalledIds;
const aurInstalledContains = @import("../helpers/installed.zig").aurInstalledContains;
const installed_helpers = @import("../helpers/installed.zig");
const flatpakInstalledContains = @import("../helpers/installed.zig").flatpakInstalledContains;
const table_columns = @import("../helpers/table_columns.zig");

pub const ShellySearchPage = extern struct {
    parent_instance: Parent,

    const Self = @This();
    pub const Parent = gtk.Box;

    pub const title: [:0]const u8 = "Shelly Search";
    pub const icon_name: [:0]const u8 = "system-search-symbolic";
    const resource_path = "/com/shellyorg/shelly/ui/search_page.ui";

    const InstalledCache = struct {
        mutex: glib.Mutex = .{ .f_p = null },
        loaded: bool = false,
        // Bumped without the lock by the UI thread when the lists need a
        // refetch; this keeps the main thread off a worker's slow CLI fetch.
        generation: std.atomic.Value(u64) = .init(0),
        // Which generation the cached lists were fetched for (mutex-guarded).
        // A bump during a fetch leaves this behind, so an in-flight fetch can
        // never publish pre-change data over a newer invalidation.
        published: u64 = 0,
        aur_names: std.ArrayListUnmanaged([:0]const u8) = .empty,
        flatpak_ids: std.ArrayListUnmanaged([:0]const u8) = .empty,
    };

    const InstalledSnapshot = struct {
        aur_names: []const []const u8 = &.{},
        flatpak_ids: []const []const u8 = &.{},
    };

    const Private = struct {
        list_store: *gio.ListStore,
        selection: *gtk.SingleSelection,
        search_entry: *gtk.SearchEntry,
        install_button: *gtk.Button,
        grid_overlay: *gtk.Overlay,
        loading_box: *gtk.Box,
        loading_spinner: *gtk.Spinner,
        placeholder_box: *gtk.Box,
        placeholder_icon: *gtk.Image,
        placeholder_title: *gtk.Label,
        placeholder_subtitle: *gtk.Label,
        package_grid: *gtk.ColumnView,
        check_column: *gtk.ColumnViewColumn,
        name_column: *gtk.ColumnViewColumn,
        source_column: *gtk.ColumnViewColumn,
        votes_column: *gtk.ColumnViewColumn,
        popularity_column: *gtk.ColumnViewColumn,
        version_column: *gtk.ColumnViewColumn,
        standard_toggle: *gtk.ToggleButton,
        aur_toggle: *gtk.ToggleButton,
        flatpak_toggle: *gtk.ToggleButton,
        source_filter_button: *gtk.MenuButton,
        show_detail_pane_check: *gtk.CheckButton,
        run_checks_check: *gtk.CheckButton,
        installed_only_check: *gtk.CheckButton,
        source_filter: *gtk.CustomFilter,
        installed_filter: *gtk.CustomFilter,
        installed_model: *gtk.FilterListModel,
        detail_revealer: *gtk.Revealer,
        detail_stack: *gtk.Stack,
        standard_detail: *StandardPackageDetail,
        aur_detail: *AurPackageDetail,
        flatpak_detail: *FlatpakPackageDetail,
        generation: u64,
        loaded: bool,
        applying_config: bool,
        show_detail_pane: bool,
        installed_only: bool,
        installed_cache: InstalledCache,
        use_atoll: bool,
        install_running: bool,
        last_query: [256]u8,
        last_query_len: usize,
        check_map: std.AutoHashMapUnmanaged(*SearchResultObject, *gtk.CheckButton),
        pending_installs: std.ArrayListUnmanaged(PendingInstall),
        var offset: c_int = 0;
    };

    const SourceSlot = struct {
        enabled: bool = false,
        ok: bool = false,
        items: []SearchResult = &.{},
        arena: ?*std.heap.ArenaAllocator = null,
    };

    const LoadResult = struct {
        page: *Self,
        items: []SearchResult,
        arena: *std.heap.ArenaAllocator,
        generation: u64,
        index: usize = 0,
        failed: bool = false,
    };

    const Operation = enum { install, remove };

    const PendingInstall = struct {
        source: Source,
        kind: Operation = .install,
        names: []const []const u8 = &.{},
        remote: []const u8 = "",
    };

    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "ShellySearchPage",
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
        p.applying_config = false;
        p.show_detail_pane = false;
        p.installed_only = false;
        p.installed_cache = .{};
        p.use_atoll = features.builtWithAtollOnly;
        p.install_running = false;
        p.generation = 0;
        p.last_query_len = 0;
        p.check_map = .empty;
        p.pending_installs = .empty;

        p.list_store = gio.ListStore.new(SearchResultObject.getGObjectType());

        p.source_filter = gtk.CustomFilter.new(&source_filter_match, self, null);
        const filter_model = gtk.FilterListModel.new(p.list_store.as(gio.ListModel), p.source_filter.as(gtk.Filter));

        p.installed_filter = gtk.CustomFilter.new(&installed_filter_match, self, null);
        p.installed_model = gtk.FilterListModel.new(filter_model.as(gio.ListModel), p.installed_filter.as(gtk.Filter));

        const sort_model = gtk.SortListModel.new(p.installed_model.as(gio.ListModel), null);

        p.selection = gtk.SingleSelection.new(sort_model.as(gio.ListModel));
        gtk.SingleSelection.setAutoselect(p.selection, 0);
        gtk.SingleSelection.setCanUnselect(p.selection, 1);

        gtk.ColumnView.setModel(p.package_grid, p.selection.as(gtk.SelectionModel));
        table_columns.attach(p.package_grid, "search", &.{
            .{ .key = "select", .column = p.check_column, .hideable = false, .resizable = false },
            .{ .key = "name", .column = p.name_column, .hideable = false },
            .{ .key = "source", .column = p.source_column },
            .{ .key = "version", .column = p.version_column },
        });

        gtk.SortListModel.setSorter(sort_model, gtk.ColumnView.getSorter(p.package_grid));

        setup_name_column(p.name_column);
        setup_text_column(p.source_column, &source_label, .start);
        setup_number_column(p.votes_column, &votes_text);
        setup_number_column(p.popularity_column, &popularity_text);
        setup_text_column(p.version_column, &SearchResultObject.getVersion, .start);

        const check_factory = gtk.SignalListItemFactory.new();
        _ = gtk.SignalListItemFactory.signals.setup.connect(check_factory, *Self, &on_check_setup, self, .{});
        _ = gtk.SignalListItemFactory.signals.bind.connect(check_factory, *Self, &on_check_bind, self, .{});
        _ = gtk.SignalListItemFactory.signals.unbind.connect(check_factory, *Self, &on_check_unbind, self, .{});
        gtk.ColumnViewColumn.setFactory(p.check_column, check_factory.as(gtk.ListItemFactory));

        _ = gtk.ColumnView.signals.activate.connect(p.package_grid, *Self, &on_row_activated, self, .{});
        _ = gobject.Object.signals.notify.connect(p.selection.as(gobject.Object), *Self, &on_selection_changed, self, .{ .detail = "selected" });

        _ = gtk.ToggleButton.signals.toggled.connect(p.standard_toggle, *Self, &on_source_filter_toggled, self, .{});
        _ = gtk.ToggleButton.signals.toggled.connect(p.aur_toggle, *Self, &on_source_filter_toggled, self, .{});
        _ = gtk.ToggleButton.signals.toggled.connect(p.flatpak_toggle, *Self, &on_source_filter_toggled, self, .{});

        const standard_detail = StandardPackageDetail.new();
        p.standard_detail = standard_detail;
        _ = gtk.Stack.addNamed(p.detail_stack, standard_detail.as(gtk.Widget), "standard");

        const aur_detail = AurPackageDetail.new();
        p.aur_detail = aur_detail;
        _ = gtk.Stack.addNamed(p.detail_stack, aur_detail.as(gtk.Widget), "aur");

        const flatpak_detail = FlatpakPackageDetail.new();
        p.flatpak_detail = flatpak_detail;
        _ = gtk.Stack.addNamed(p.detail_stack, flatpak_detail.as(gtk.Widget), "flatpak");

        attachSorter(p.check_column, sorters.boolSorter(SearchResultObject, &SearchResultObject.isSelected));
        attachSorter(p.name_column, sorters.stringSorter(SearchResultObject, &SearchResultObject.getName));
        attachSorter(p.source_column, sorters.stringSorter(SearchResultObject, &source_label));
        attachSorter(p.votes_column, sorters.numericSorter(SearchResultObject, &SearchResultObject.getVotes));
        attachSorter(p.popularity_column, sorters.numericSorter(SearchResultObject, &SearchResultObject.getPopularity));
        attachSorter(p.version_column, sorters.stringSorter(SearchResultObject, &SearchResultObject.getVersion));

        const group = gio.SimpleActionGroup.new();
        const action = gio.SimpleAction.new("focus", null);
        _ = gio.SimpleAction.signals.activate.connect(action, *Self, &onFocusSearch, self, .{});
        gio.ActionMap.addAction(group.as(gio.ActionMap), action.as(gio.Action));
        gtk.Widget.insertActionGroup(self.as(gtk.Widget), "search", group.as(gio.ActionGroup));

        self.update_selection_ui();
        support.connectLifecycle(Self, self);
    }

    fn onFocusSearch(_: *gio.SimpleAction, _: ?*glib.Variant, self: *Self) callconv(.c) void {
        _ = gtk.Widget.grabFocus(self.priv().search_entry.as(gtk.Widget));
    }

    fn dispose(self: *Self) callconv(.c) void {
        const p = self.priv();
        p.check_map.deinit(std.heap.c_allocator);
        self.drainPendingInstalls();
        p.pending_installs.deinit(std.heap.c_allocator);
        clearInstalledCache(&p.installed_cache);
        gtk.Widget.disposeTemplate(self.as(gtk.Widget), getGObjectType());
        Class.parent.as(gobject.Object.Class).f_dispose.?(self.as(gobject.Object));
    }

    fn attachSorter(column: *gtk.ColumnViewColumn, sorter: *gtk.Sorter) void {
        gtk.ColumnViewColumn.setSorter(column, sorter);
        sorter.as(gobject.Object).unref();
    }

    const State = enum {
        prompt,
        loading,
        results,
        empty,
        err,
    };

    fn set_state(self: *Self, state: State) void {
        const p = self.priv();
        switch (state) {
            .loading => {
                gtk.Widget.setVisible(p.loading_box.as(gtk.Widget), 1);
                gtk.Widget.setVisible(p.placeholder_box.as(gtk.Widget), 0);
                gtk.Spinner.start(p.loading_spinner);
            },
            .results => {
                gtk.Widget.setVisible(p.loading_box.as(gtk.Widget), 0);
                gtk.Widget.setVisible(p.placeholder_box.as(gtk.Widget), 0);
                gtk.Spinner.stop(p.loading_spinner);
            },
            .prompt => self.show_placeholder("system-search-symbolic", translations._("Search everywhere"), aurPromptSubtitle(self.priv().use_atoll)),
            .empty => self.show_placeholder("edit-find-symbolic", translations._("No packages found"), translations._("Try a shorter or more general keyword.")),
            .err => self.show_placeholder("dialog-error-symbolic", translations._("Could not search the selected sources"), translations._("Check your connection and try again.")),
        }
    }

    fn show_placeholder(self: *Self, icon: [:0]const u8, titles: [:0]const u8, subtitle: [:0]const u8) void {
        const p = self.priv();
        gtk.Spinner.stop(p.loading_spinner);
        gtk.Widget.setVisible(p.loading_box.as(gtk.Widget), 0);
        gtk.Image.setFromIconName(p.placeholder_icon, icon);
        gtk.Label.setLabel(p.placeholder_title, titles);
        gtk.Label.setLabel(p.placeholder_subtitle, subtitle);
        gtk.Widget.setVisible(p.placeholder_box.as(gtk.Widget), 1);
    }

    fn source_label(pkg: *const SearchResultObject) [:0]const u8 {
        return switch (pkg.getSource()) {
            .standard => translations._("Standard"),
            .aur => pkg.getRepository(),
            .flatpak => translations._("Flatpak"),
        };
    }

    fn aurPromptSubtitle(use_atoll: bool) [:0]const u8 {
        return if (use_atoll)
            translations._("Search the standard repositories, Atoll, and Flatpak all at once. Type a name to begin.")
        else
            translations._("Search the standard repositories, the AUR, and Flatpak all at once. Type a name to begin.");
    }

    fn aurSearchHint(use_atoll: bool) [:0]const u8 {
        return if (use_atoll)
            translations._("Search standard repositories, Atoll and Flatpak")
        else
            translations._("Search standard repositories, AUR and Flatpak");
    }

    /// Applies every piece of text and the detail link base that name the AUR backend.
    fn refreshAurText(self: *Self, use_atoll: bool) void {
        const p = self.priv();
        p.use_atoll = use_atoll;

        const name = translations._(features.aurSourceName(use_atoll));
        gtk.Button.setLabel(p.aur_toggle.as(gtk.Button), name);
        gtk.Widget.setTooltipText(
            p.aur_toggle.as(gtk.Widget),
            if (use_atoll)
                translations._("Show results from Atoll")
            else
                translations._("Show results from the Arch User Repository"),
        );

        const hint = aurSearchHint(use_atoll);
        gtk.SearchEntry.setPlaceholderText(p.search_entry, hint);
        a11y.setName(p.search_entry.as(gtk.Widget), hint);
        gtk.Label.setLabel(p.placeholder_subtitle, aurPromptSubtitle(use_atoll));

        p.aur_detail.setSourceLabel(name);
        p.aur_detail.setLinkBase(if (use_atoll)
            AtollApiService.base_url ++ "/package/"
        else
            AurPackageDetail.default_link_base);
    }

    fn on_selection_changed(_: *gobject.Object, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
        const p = self.priv();
        const obj = gtk.SingleSelection.getSelectedItem(p.selection) orelse {
            gtk.Revealer.setRevealChild(p.detail_revealer, 0);
            return;
        };
        const pkg_obj = gobject.ext.cast(SearchResultObject, obj) orelse return;
        self.showDetail(pkg_obj);
    }

    fn showDetail(self: *Self, pkg_obj: *SearchResultObject) void {
        const p = self.priv();
        switch (pkg_obj.getSource()) {
            .standard => {
                p.standard_detail.showPackage(pkg_obj.getInstallTarget(), pkg_obj.isInstalled(), null);
                gtk.Stack.setVisibleChildName(p.detail_stack, "standard");
            },
            .aur => {
                const aur = pkg_obj.getAurPackage() orelse return;
                p.aur_detail.showPackage(aur);
                gtk.Stack.setVisibleChildName(p.detail_stack, "aur");
            },
            .flatpak => {
                const hit = pkg_obj.getFlatpakHit() orelse return;
                p.flatpak_detail.showHit(hit);
                gtk.Stack.setVisibleChildName(p.detail_stack, "flatpak");
            },
        }
        gtk.Revealer.setRevealChild(p.detail_revealer, 1);
    }

    fn setup_text_column(
        column: *gtk.ColumnViewColumn,
        comptime getter: *const fn (*const SearchResultObject) [:0]const u8,
        comptime halign: gtk.Align,
    ) void {
        const c = struct {
            fn setup(_: *gtk.SignalListItemFactory, item: *gobject.Object, _: ?*anyopaque) callconv(.c) void {
                const cell = gobject.ext.cast(gtk.ColumnViewCell, item) orelse return;
                const label = gtk.Label.new("");
                gtk.Widget.addCssClass(label.as(gtk.Widget), "cell-meta");
                gtk.Widget.setHalign(label.as(gtk.Widget), halign);
                gtk.Label.setEllipsize(label, .end);
                gtk.ColumnViewCell.setChild(cell, label.as(gtk.Widget));
            }
            fn bind(_: *gtk.SignalListItemFactory, item: *gobject.Object, _: ?*anyopaque) callconv(.c) void {
                const cell = gobject.ext.cast(gtk.ColumnViewCell, item) orelse return;
                const obj = gtk.ColumnViewCell.getItem(cell) orelse return;
                const pkg = gobject.ext.cast(SearchResultObject, obj) orelse return;
                const child = gtk.ColumnViewCell.getChild(cell) orelse return;
                const label = gobject.ext.cast(gtk.Label, child) orelse return;
                gtk.Label.setLabel(label, getter(pkg));
            }
        };
        const factory = gtk.SignalListItemFactory.new();
        _ = gtk.SignalListItemFactory.signals.setup.connect(factory, ?*anyopaque, &c.setup, null, .{});
        _ = gtk.SignalListItemFactory.signals.bind.connect(factory, ?*anyopaque, &c.bind, null, .{});
        gtk.ColumnViewColumn.setFactory(column, factory.as(gtk.ListItemFactory));
    }

    fn setup_number_column(
        column: *gtk.ColumnViewColumn,
        comptime formatter: *const fn ([]u8, *const SearchResultObject) [:0]const u8,
    ) void {
        const c = struct {
            fn setup(_: *gtk.SignalListItemFactory, item: *gobject.Object, _: ?*anyopaque) callconv(.c) void {
                const cell = gobject.ext.cast(gtk.ColumnViewCell, item) orelse return;
                const label = gtk.Label.new("");
                gtk.Widget.setHalign(label.as(gtk.Widget), .start);
                gtk.ColumnViewCell.setChild(cell, label.as(gtk.Widget));
            }
            fn bind(_: *gtk.SignalListItemFactory, item: *gobject.Object, _: ?*anyopaque) callconv(.c) void {
                const cell = gobject.ext.cast(gtk.ColumnViewCell, item) orelse return;
                const obj = gtk.ColumnViewCell.getItem(cell) orelse return;
                const pkg = gobject.ext.cast(SearchResultObject, obj) orelse return;
                const child = gtk.ColumnViewCell.getChild(cell) orelse return;
                const label = gobject.ext.cast(gtk.Label, child) orelse return;
                var buf: [32]u8 = undefined;
                gtk.Label.setLabel(label, formatter(&buf, pkg));
            }
        };
        const factory = gtk.SignalListItemFactory.new();
        _ = gtk.SignalListItemFactory.signals.setup.connect(factory, ?*anyopaque, &c.setup, null, .{});
        _ = gtk.SignalListItemFactory.signals.bind.connect(factory, ?*anyopaque, &c.bind, null, .{});
        gtk.ColumnViewColumn.setFactory(column, factory.as(gtk.ListItemFactory));
    }

    fn votes_text(buf: []u8, pkg: *const SearchResultObject) [:0]const u8 {
        if (pkg.getSource() != .aur) return "";
        return std.fmt.bufPrintSentinel(buf, "{d}", .{pkg.getVotes()}, 0) catch "";
    }

    fn popularity_text(buf: []u8, pkg: *const SearchResultObject) [:0]const u8 {
        if (pkg.getSource() != .aur) return "";
        return std.fmt.bufPrintSentinel(buf, "{d:.2}", .{pkg.getPopularity()}, 0) catch "";
    }

    fn setup_name_column(column: *gtk.ColumnViewColumn) void {
        const c = struct {
            fn setup(_: *gtk.SignalListItemFactory, item: *gobject.Object, _: ?*anyopaque) callconv(.c) void {
                const cell = gobject.ext.cast(gtk.ColumnViewCell, item) orelse return;
                gtk.ListItem.setActivatable(gobject.ext.as(gtk.ListItem, cell), 1);

                const box = gtk.Box.new(.vertical, 0);
                gtk.Widget.setValign(box.as(gtk.Widget), .center);

                const title_box = gtk.Box.new(.horizontal, 6);

                const name_label = gtk.Label.new("");
                gtk.Widget.setHalign(name_label.as(gtk.Widget), .start);
                gtk.Label.setUseMarkup(name_label, 1);
                gtk.Label.setEllipsize(name_label, .end);
                gtk.Box.append(title_box, name_label.as(gtk.Widget));

                const ood_icon = gtk.Image.newFromIconName("dialog-warning-symbolic");
                gtk.Widget.setTooltipText(ood_icon.as(gtk.Widget), translations._("Flagged out of date"));
                a11y.setName(ood_icon.as(gtk.Widget), translations._("Flagged out of date"));
                gtk.Box.append(title_box, ood_icon.as(gtk.Widget));

                const installed_icon = gtk.Image.newFromIconName("object-select-symbolic");
                gtk.Widget.setTooltipText(installed_icon.as(gtk.Widget), translations._("Installed"));
                a11y.setName(installed_icon.as(gtk.Widget), translations._("Installed"));
                gtk.Box.append(title_box, installed_icon.as(gtk.Widget));

                const verified_icon = gtk.Image.newFromIconName("security-high-symbolic");
                gtk.Widget.setTooltipText(verified_icon.as(gtk.Widget), translations._("Verified"));
                a11y.setName(verified_icon.as(gtk.Widget), translations._("Verified"));
                gtk.Box.append(title_box, verified_icon.as(gtk.Widget));

                gtk.Box.append(box, title_box.as(gtk.Widget));

                const desc_label = gtk.Label.new("");
                gtk.Widget.setHalign(desc_label.as(gtk.Widget), .start);
                gtk.Widget.addCssClass(desc_label.as(gtk.Widget), "dim-label");
                gtk.Label.setEllipsize(desc_label, .end);
                gtk.Label.setMaxWidthChars(desc_label, 60);
                gtk.Box.append(box, desc_label.as(gtk.Widget));

                gtk.ColumnViewCell.setChild(cell, box.as(gtk.Widget));
            }

            fn bind(_: *gtk.SignalListItemFactory, item: *gobject.Object, _: ?*anyopaque) callconv(.c) void {
                const cell = gobject.ext.cast(gtk.ColumnViewCell, item) orelse return;
                const obj = gtk.ColumnViewCell.getItem(cell) orelse return;
                const pkg = gobject.ext.cast(SearchResultObject, obj) orelse return;
                const child = gtk.ColumnViewCell.getChild(cell) orelse return;
                const box = gobject.ext.cast(gtk.Box, child) orelse return;

                const title_box_w = gtk.Widget.getFirstChild(box.as(gtk.Widget)) orelse return;
                const title_box = gobject.ext.cast(gtk.Box, title_box_w) orelse return;
                const name_w = gtk.Widget.getFirstChild(title_box.as(gtk.Widget)) orelse return;
                const name_label = gobject.ext.cast(gtk.Label, name_w) orelse return;
                const ood_w = gtk.Widget.getNextSibling(name_w) orelse return;
                const installed_w = gtk.Widget.getNextSibling(ood_w) orelse return;
                const verified_w = gtk.Widget.getNextSibling(installed_w) orelse return;
                const desc_w = gtk.Widget.getLastChild(box.as(gtk.Widget)) orelse return;
                const desc_label = gobject.ext.cast(gtk.Label, desc_w) orelse return;

                var buf: [512]u8 = undefined;
                const escaped = glib.markupEscapeText(pkg.getName(), -1);
                defer glib.free(escaped);
                const markup = std.fmt.bufPrintSentinel(&buf, "<span weight=\"semibold\">{s}</span>", .{escaped}, 0) catch pkg.getName();
                gtk.Label.setMarkup(name_label, markup);
                gtk.Widget.setVisible(ood_w, @intFromBool(pkg.isOutOfDate()));
                gtk.Widget.setVisible(installed_w, @intFromBool(pkg.isInstalled()));
                gtk.Widget.setVisible(verified_w, @intFromBool(pkg.isVerified()));
                gtk.Label.setLabel(desc_label, pkg.getDescription());
            }
        };
        const factory = gtk.SignalListItemFactory.new();
        _ = gtk.SignalListItemFactory.signals.setup.connect(factory, ?*anyopaque, &c.setup, null, .{});
        _ = gtk.SignalListItemFactory.signals.bind.connect(factory, ?*anyopaque, &c.bind, null, .{});
        gtk.ColumnViewColumn.setFactory(column, factory.as(gtk.ListItemFactory));
    }

    fn on_check_setup(_: *gtk.SignalListItemFactory, item: *gobject.Object, self: *Self) callconv(.c) void {
        const cell = gobject.ext.cast(gtk.ColumnViewCell, item) orelse return;
        const check = gtk.CheckButton.new();
        gtk.Widget.setMarginStart(check.as(gtk.Widget), 10);
        gtk.Widget.setMarginEnd(check.as(gtk.Widget), 10);
        gtk.Widget.setValign(check.as(gtk.Widget), .center);
        gobject.Object.setData(check.as(gobject.Object), "cell", cell);
        gobject.Object.setData(check.as(gobject.Object), "page", self);
        _ = gtk.CheckButton.signals.toggled.connect(check, ?*anyopaque, &on_check_toggled, null, .{});
        gtk.ColumnViewCell.setChild(cell, check.as(gtk.Widget));
    }

    fn on_check_bind(_: *gtk.SignalListItemFactory, item: *gobject.Object, page: *Self) callconv(.c) void {
        const cell = gobject.ext.cast(gtk.ColumnViewCell, item) orelse return;
        const obj = gtk.ColumnViewCell.getItem(cell) orelse return;
        const pkg = gobject.ext.cast(SearchResultObject, obj) orelse return;
        const child = gtk.ColumnViewCell.getChild(cell) orelse return;
        const check = gobject.ext.cast(gtk.CheckButton, child) orelse return;

        page.priv().check_map.put(std.heap.c_allocator, pkg, check) catch {};
        a11y.setName(check.as(gtk.Widget), if (pkg.getSource() == .standard) pkg.getInstallTarget() else pkg.getName());
        set_sync_active(check, pkg.isSelected());
    }

    fn on_check_unbind(_: *gtk.SignalListItemFactory, item: *gobject.Object, page: *Self) callconv(.c) void {
        const cell = gobject.ext.cast(gtk.ColumnViewCell, item) orelse return;
        const obj = gtk.ColumnViewCell.getItem(cell) orelse return;
        const pkg = gobject.ext.cast(SearchResultObject, obj) orelse return;
        _ = page.priv().check_map.remove(pkg);
    }

    /// a transaction takes one repository copy per name, so selecting a copy
    /// clears the others.
    fn deselect_other_copies(self: *Self, selected: *SearchResultObject) void {
        if (selected.getSource() != .standard) return;
        const p = self.priv();
        const model = p.list_store.as(gio.ListModel);
        const n = gio.ListModel.getNItems(model);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const obj = gio.ListModel.getObject(model, i) orelse continue;
            defer obj.unref();
            const pkg = gobject.ext.cast(SearchResultObject, obj) orelse continue;
            if (pkg == selected or !pkg.isSelected() or pkg.getSource() != .standard) continue;
            if (!std.mem.eql(u8, pkg.getName(), selected.getName())) continue;
            pkg.setSelected(false);
            if (p.check_map.get(pkg)) |check| set_sync_active(check, false);
        }
    }

    fn set_sync_active(check: *gtk.CheckButton, active: bool) void {
        gobject.Object.setData(check.as(gobject.Object), "syncing", @ptrFromInt(1));
        gtk.CheckButton.setActive(check, @intFromBool(active));
        gobject.Object.setData(check.as(gobject.Object), "syncing", null);
    }

    fn on_check_toggled(check: *gtk.CheckButton, _: ?*anyopaque) callconv(.c) void {
        if (gobject.Object.getData(check.as(gobject.Object), "syncing") != null) return;

        const cell_ptr = gobject.Object.getData(check.as(gobject.Object), "cell") orelse return;
        const cell: *gtk.ColumnViewCell = @ptrCast(@alignCast(cell_ptr));
        const obj = gtk.ColumnViewCell.getItem(cell) orelse return;
        const pkg = gobject.ext.cast(SearchResultObject, obj) orelse return;
        pkg.setSelected(gtk.CheckButton.getActive(check) != 0);

        const page_ptr = gobject.Object.getData(check.as(gobject.Object), "page") orelse return;
        const self: *Self = @ptrCast(@alignCast(page_ptr));
        if (pkg.isSelected()) self.deselect_other_copies(pkg);

        self.showDetail(pkg);
        self.update_selection_ui();
    }

    fn on_row_activated(_: *gtk.ColumnView, position: c_uint, self: *Self) callconv(.c) void {
        const p = self.priv();
        const obj = gio.ListModel.getObject(p.selection.as(gio.ListModel), position) orelse return;
        defer obj.unref();
        const pkg = gobject.ext.cast(SearchResultObject, obj) orelse return;

        const new_state = !pkg.isSelected();
        pkg.setSelected(new_state);
        if (new_state) self.deselect_other_copies(pkg);
        if (p.check_map.get(pkg)) |check| set_sync_active(check, new_state);

        self.showDetail(pkg);
        self.update_selection_ui();
    }

    fn selection_count(self: *Self) u32 {
        const p = self.priv();
        const model = p.list_store.as(gio.ListModel);
        const n = gio.ListModel.getNItems(model);
        var count: u32 = 0;
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const obj = gio.ListModel.getObject(model, i) orelse continue;
            defer obj.unref();
            const pkg = gobject.ext.cast(SearchResultObject, obj) orelse continue;
            if (pkg.isSelected()) count += 1;
        }
        return count;
    }

    fn selection_action(self: *Self) installed_helpers.SelectionAction {
        const model = self.priv().list_store.as(gio.ListModel);
        const n = gio.ListModel.getNItems(model);
        var installed: u32 = 0;
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const obj = gio.ListModel.getObject(model, i) orelse continue;
            defer obj.unref();
            const pkg = gobject.ext.cast(SearchResultObject, obj) orelse continue;
            if (pkg.isSelected() and pkg.isInstalled()) installed += 1;
        }
        return installed_helpers.selectionAction(self.selection_count(), installed);
    }

    fn clear_selection(self: *Self) void {
        const p = self.priv();
        const model = p.list_store.as(gio.ListModel);
        const n = gio.ListModel.getNItems(model);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const obj = gio.ListModel.getObject(model, i) orelse continue;
            defer obj.unref();
            const pkg = gobject.ext.cast(SearchResultObject, obj) orelse continue;
            pkg.setSelected(false);
            if (p.check_map.get(pkg)) |check| set_sync_active(check, false);
        }
        self.update_selection_ui();
    }

    fn update_selection_ui(self: *Self) void {
        const p = self.priv();
        const count = self.selection_count();
        const btn = p.install_button.as(gtk.Widget);
        const action = self.selection_action();
        const removing = action == .remove;

        gtk.Widget.removeCssClass(btn, "suggested-action");
        gtk.Widget.removeCssClass(btn, "destructive-action");
        gtk.Widget.setVisible(btn, @intFromBool(count > 0));

        if (count == 0 or p.install_running) {
            gtk.Button.setLabel(p.install_button, if (removing) translations._("Remove Selected") else translations._("Install Selected"));
            gtk.Widget.setSensitive(btn, 0);
            gtk.Widget.setTooltipText(btn, translations._("Installation in progress"));
            return;
        }

        var buf: [64]u8 = undefined;
        if (action == .mixed) {
            gtk.Button.setLabel(p.install_button, translations._("Mixed selection"));
            gtk.Widget.setSensitive(btn, 0);
            gtk.Widget.setTooltipText(btn, translations._("Select only installed packages to remove, or only available ones to install."));
        } else if (removing) {
            gtk.Button.setLabel(
                p.install_button,
                std.fmt.bufPrintSentinel(&buf, "{s} {d} {s}", .{ translations._("Remove"), count, translations._("Package(s)") }, 0) catch translations._("Remove Selected"),
            );
            gtk.Widget.setSensitive(btn, 1);
            gtk.Widget.addCssClass(btn, "destructive-action");
            gtk.Widget.setTooltipText(btn, null);
        } else {
            gtk.Button.setLabel(
                p.install_button,
                std.fmt.bufPrintSentinel(&buf, "{s} {d} {s}", .{ translations._("Install"), count, translations._("Package(s)") }, 0) catch translations._("Install Selected"),
            );
            gtk.Widget.setSensitive(btn, 1);
            gtk.Widget.addCssClass(btn, "suggested-action");
            gtk.Widget.setTooltipText(btn, null);
        }
    }

    fn update_source_labels(self: *Self, standard_count: u32, aur_count: u32, flatpak_count: u32) void {
        const p = self.priv();
        var buf: [64]u8 = undefined;
        gtk.Button.setLabel(p.standard_toggle.as(gtk.Button), std.fmt.bufPrintSentinel(&buf, "{s} \u{00b7} {d}", .{ translations._("Standard"), standard_count }, 0) catch translations._("Standard"));
        gtk.Button.setLabel(p.aur_toggle.as(gtk.Button), std.fmt.bufPrintSentinel(&buf, "{s} \u{00b7} {d}", .{ translations._(features.aurSourceName(p.use_atoll)), aur_count }, 0) catch translations._(features.aurSourceName(p.use_atoll)));
        gtk.Button.setLabel(p.flatpak_toggle.as(gtk.Button), std.fmt.bufPrintSentinel(&buf, "{s} \u{00b7} {d}", .{ translations._("Flatpak"), flatpak_count }, 0) catch translations._("Flatpak"));
    }

    /// marks the source filter button while an offered source is turned off,
    /// since the toggles are out of sight in its popover.
    fn update_filter_indicator(self: *Self) void {
        const p = self.priv();
        var filtered = false;
        inline for (.{ p.standard_toggle, p.aur_toggle, p.flatpak_toggle }) |toggle| {
            if (gtk.Widget.getVisible(toggle.as(gtk.Widget)) != 0 and gtk.ToggleButton.getActive(toggle) == 0) filtered = true;
        }
        const button = p.source_filter_button.as(gtk.Widget);
        if (filtered) {
            gtk.Widget.addCssClass(button, "filter-active");
            gtk.Widget.setTooltipText(button, translations._("Search Sources (some sources hidden)"));
        } else {
            gtk.Widget.removeCssClass(button, "filter-active");
            gtk.Widget.setTooltipText(button, translations._("Search Sources"));
        }
    }

    fn reset_source_labels(self: *Self) void {
        const p = self.priv();
        gtk.Button.setLabel(p.standard_toggle.as(gtk.Button), translations._("Standard"));
        gtk.Button.setLabel(p.aur_toggle.as(gtk.Button), translations._(features.aurSourceName(p.use_atoll)));
        gtk.Button.setLabel(p.flatpak_toggle.as(gtk.Button), translations._("Flatpak"));
    }

    pub fn onMap(self: *Self) void {
        const p = self.priv();
        if (p.loaded) return;
        p.loaded = true;

        const sources = enabledSources();
        self.refreshAurText(sources.atoll);

        gtk.ToggleButton.setActive(p.standard_toggle, 1);
        // Disabled sources are neither queried nor offered in the filter.
        gtk.Widget.setVisible(p.aur_toggle.as(gtk.Widget), @intFromBool(sources.aur));
        gtk.ToggleButton.setActive(p.aur_toggle, @intFromBool(sources.aur));
        gtk.Widget.setVisible(p.flatpak_toggle.as(gtk.Widget), @intFromBool(sources.flatpak));
        gtk.ToggleButton.setActive(p.flatpak_toggle, @intFromBool(sources.flatpak));
        self.update_filter_indicator();

        self.applyOptionsFromConfig();
        self.update_selection_ui();
        // Revalidate the installed lists on every visit so packages installed
        // or removed from other tabs show correct check marks here.
        markInstalledCacheStale(&p.installed_cache);
        self.prefetchInstalled();

        // Unmapping clears the grid but keeps the query in the entry, so a
        // return to the page re-runs the search it still shows.
        if (p.last_query_len > 0) {
            self.start_load(sources, .search);
        } else if (p.installed_only) {
            self.start_load(sources, .installed);
        }
        // The page is the focus stop, so a page switch lands on its group name
        // and Tab reaches the search entry from there.
        _ = a11y.focusFirst(self.as(gtk.Widget));
    }

    extern fn malloc_trim(pad: usize) c_int;

    pub fn onUnmap(self: *Self) void {
        const p = self.priv();
        if (!p.loaded) return;
        p.loaded = false;

        p.generation += 1;
        gio.ListStore.removeAll(p.list_store);
        gtk.Revealer.setRevealChild(p.detail_revealer, 0);
        self.drainPendingInstalls();
        p.install_running = false;
        self.reset_source_labels();

        _ = malloc_trim(0);
    }

    fn source_filter_match(item: *gobject.Object, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const pkg = gobject.ext.cast(SearchResultObject, item) orelse return 0;
        const p = self.priv();
        return switch (pkg.getSource()) {
            .standard => gtk.ToggleButton.getActive(p.standard_toggle),
            .aur => gtk.ToggleButton.getActive(p.aur_toggle),
            .flatpak => gtk.ToggleButton.getActive(p.flatpak_toggle),
        };
    }

    fn on_source_filter_toggled(_: *gtk.ToggleButton, self: *Self) callconv(.c) void {
        const p = self.priv();
        gtk.Filter.changed(p.source_filter.as(gtk.Filter), .different);
        self.update_filter_indicator();

        // Results stay loaded; explain the grid when nothing is visible.
        if (gio.ListModel.getNItems(p.list_store.as(gio.ListModel)) == 0) return;
        const any_enabled =
            gtk.ToggleButton.getActive(p.standard_toggle) != 0 or
            gtk.ToggleButton.getActive(p.aur_toggle) != 0 or
            gtk.ToggleButton.getActive(p.flatpak_toggle) != 0;
        if (!any_enabled) {
            self.show_placeholder(
                "dialog-warning-symbolic",
                translations._("No sources selected"),
                translations._("Enable at least one source filter above."),
            );
        } else if (gio.ListModel.getNItems(p.installed_model.as(gio.ListModel)) == 0) {
            self.set_state(.empty);
        } else {
            self.set_state(.results);
        }
    }

    fn installed_filter_match(item: *gobject.Object, data: ?*anyopaque) callconv(.c) c_int {
        const self: *Self = @ptrCast(@alignCast(data.?));
        if (!self.priv().installed_only) return 1;
        const pkg = gobject.ext.cast(SearchResultObject, item) orelse return 0;
        return @intFromBool(pkg.isInstalled());
    }

    fn on_installed_only_toggled(self: *Self) callconv(.c) void {
        const p = self.priv();
        p.installed_only = gtk.CheckButton.getActive(p.installed_only_check) != 0;
        gtk.Filter.changed(p.installed_filter.as(gtk.Filter), .different);
        if (!p.loaded) return;

        // Without a query, Installed Only lists every installed package from
        // the enabled sources, like the AUR and package tabs do.
        if (p.last_query_len == 0) {
            if (p.installed_only) {
                self.start_load(enabledSources(), .installed);
            } else {
                p.generation += 1;
                gio.ListStore.removeAll(p.list_store);
                gtk.Revealer.setRevealChild(p.detail_revealer, 0);
                self.update_selection_ui();
                self.reset_source_labels();
                self.set_state(.prompt);
            }
            return;
        }

        // With a query the toggle re-runs the search, like the AUR page
        // reloads on its toggle; the installed lists themselves refresh on
        // each page visit, so the toggle only needs the snapshot copy.
        self.start_load(enabledSources(), .search);
    }

    fn clearInstalledCache(cache: *InstalledCache) void {
        // Only called from dispose. The blocking lock is what serializes
        // teardown with a prefetch worker: installed_worker touches the page
        // only inside ensureInstalledLoaded's lock, so waiting here for a
        // mid-fetch worker guarantees the cache is not written after the page
        // is finalized. The stall is bounded by one installed-list fetch.
        glib.Mutex.lock(&cache.mutex);
        defer glib.Mutex.unlock(&cache.mutex);
        freeInstalledCacheLocked(cache);
        cache.loaded = false;
    }

    fn freeInstalledCacheLocked(cache: *InstalledCache) void {
        for (cache.aur_names.items) |name| std.heap.c_allocator.free(name);
        cache.aur_names.deinit(std.heap.c_allocator);
        cache.aur_names = .empty;
        for (cache.flatpak_ids.items) |id| std.heap.c_allocator.free(id);
        cache.flatpak_ids.deinit(std.heap.c_allocator);
        cache.flatpak_ids = .empty;
    }

    fn prefetchInstalled(self: *Self) void {
        const thread = std.Thread.spawn(.{}, installed_worker, .{self}) catch return;
        thread.detach();
    }

    fn installed_worker(page: *Self) void {
        ensureInstalledLoaded(page);
    }

    /// Fetches both installed lists once per cache epoch and keeps them for
    /// later searches; `markInstalledCacheStale` starts a new epoch after
    /// installs, removals, and page visits.
    fn ensureInstalledLoaded(page: *Self) void {
        const cache = &page.priv().installed_cache;
        glib.Mutex.lock(&cache.mutex);
        defer glib.Mutex.unlock(&cache.mutex);
        // Read the generation under the lock: waiting behind another worker
        // can take a full CLI fetch, and any invalidation that landed during
        // that wait must be visible to the fresh/reuse decision below.
        const target = cache.generation.load(.acquire);
        if (cache.loaded and cache.published == target) return;

        var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
        defer threaded.deinit();
        const cli = ShellyCli{ .allocator = std.heap.c_allocator, .io = threaded.io() };

        var aur_names: std.ArrayListUnmanaged([:0]const u8) = .empty;
        var loaded_any = false;
        if (cli.list_aur_installed()) |parsed| {
            defer parsed.deinit();
            appendAurInstalledNames(std.heap.c_allocator, parsed.value, &aur_names) catch {};
            loaded_any = true;
        } else |err| {
            std.debug.print("Could not load the installed AUR-package list. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(err), @errorName(err) });
        }

        var flatpak_ids: std.ArrayListUnmanaged([:0]const u8) = .empty;
        if (cli.getInstalledFlatpaks()) |parsed| {
            defer parsed.deinit();
            appendFlatpakInstalledIds(std.heap.c_allocator, parsed.value, &flatpak_ids) catch {};
            loaded_any = true;
        } else |err| {
            std.debug.print("Could not load the installed Flatpak list. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(err), @errorName(err) });
        }

        freeInstalledCacheLocked(cache);
        cache.aur_names = aur_names;
        cache.flatpak_ids = flatpak_ids;
        // Both lists failing is not a loaded epoch: a later load retries.
        cache.loaded = loaded_any;
        // Record against the generation this fetch started from. If an
        // invalidation landed mid-fetch, published trails generation and the
        // next load refetches instead of reusing data from before the change.
        cache.published = target;
    }

    fn markInstalledCacheStale(cache: *InstalledCache) void {
        _ = cache.generation.fetchAdd(1, .release);
    }

    fn installedSnapshot(page: *Self, alloc: std.mem.Allocator) InstalledSnapshot {
        const cache = &page.priv().installed_cache;
        glib.Mutex.lock(&cache.mutex);
        defer glib.Mutex.unlock(&cache.mutex);
        return .{
            .aur_names = dupeNames(alloc, cache.aur_names.items) catch &.{},
            .flatpak_ids = dupeNames(alloc, cache.flatpak_ids.items) catch &.{},
        };
    }

    fn dupeNames(alloc: std.mem.Allocator, names: []const [:0]const u8) ![]const []const u8 {
        const copy = try alloc.alloc([]const u8, names.len);
        for (names, 0..) |name, i| {
            copy[i] = try alloc.dupeSentinel(u8, name, 0);
        }
        return copy;
    }

    fn applyOptionsFromConfig(self: *Self) void {
        const svc = runtime.config orelse return;
        const cfg = svc.get() catch return;
        const p = self.priv();
        p.applying_config = true;
        defer p.applying_config = false;
        p.show_detail_pane = cfg.SearchShowDetailPane;
        gtk.CheckButton.setActive(p.show_detail_pane_check, @intFromBool(cfg.SearchShowDetailPane));
        gtk.Widget.setVisible(p.detail_revealer.as(gtk.Widget), if (cfg.SearchShowDetailPane) 0 else 1);
        gtk.CheckButton.setActive(p.run_checks_check, @intFromBool(cfg.AurInstallRunChecks));
    }

    fn on_detail_pane(check: *gtk.CheckButton, self: *Self) callconv(.c) void {
        const p = self.priv();
        if (p.applying_config) return;
        const active = gtk.CheckButton.getActive(check) != 0;
        p.show_detail_pane = active;
        gtk.Widget.setVisible(p.detail_revealer.as(gtk.Widget), if (active) 0 else 1);
        updateConfigField(.SearchShowDetailPane, active);
    }

    fn on_run_checks_toggled(check: *gtk.CheckButton, self: *Self) callconv(.c) void {
        if (self.priv().applying_config) return;
        updateConfigField(.AurInstallRunChecks, gtk.CheckButton.getActive(check) != 0);
    }

    fn updateConfigField(
        comptime field: std.meta.FieldEnum(ShellyConfig),
        value: std.meta.fieldInfo(ShellyConfig, field).type,
    ) void {
        const svc = runtime.config orelse return;
        svc.updateField(field, value) catch |err| {
            std.log.err("Could not update setting {0f}. {1s}\n\nTechnical details: {2s}", .{ diagnostics.safe(@tagName(field)), diagnostics.cause(err), @errorName(err) });
        };
    }

    const Sources = struct {
        standard: bool = true,
        aur: bool = false,
        flatpak: bool = false,
        atoll: bool = false,
    };

    const LoadMode = enum { search, installed };

    /// Atoll replaces the AUR backend, so the worker is told which one runs
    /// instead of reading the config itself.
    fn atollBackendActive() bool {
        // Atoll-only builds hide the toggle, so a stale AtollAurEnabled must
        // not send them back to the CLI backend.
        if (features.builtWithAtollOnly) return true;
        if (!features.builtWithAtoll) return false;
        const svc = runtime.config orelse return false;
        const cfg = svc.get() catch return false;
        return cfg.AtollAurEnabled;
    }

    fn enabledSources() Sources {
        var sources = Sources{};
        if (runtime.config) |svc| {
            if (svc.get()) |cfg| {
                sources.aur = cfg.AurEnabled;
                sources.flatpak = cfg.FlatPackEnabled;
            } else |_| {}
        }
        sources.atoll = atollBackendActive();
        return sources;
    }

    fn start_load(self: *Self, sources: Sources, mode: LoadMode) void {
        const p = self.priv();
        p.generation += 1;
        gio.ListStore.removeAll(p.list_store);
        // A new load drops the selection, so the old row's preview goes too.
        gtk.Revealer.setRevealChild(p.detail_revealer, 0);
        self.refreshAurText(sources.atoll);
        self.update_selection_ui();
        self.reset_source_labels();
        self.set_state(.loading);

        const thread = std.Thread.spawn(.{}, load_worker, .{ self, p.generation, sources, mode }) catch {
            self.set_state(.err);
            return;
        };
        thread.detach();
    }

    fn load_worker(page: *Self, generation: u64, sources: Sources, mode: LoadMode) void {
        const p = page.priv();
        const query_buf: *[256]u8 = &p.last_query;
        const query_len = p.last_query_len;

        ensureInstalledLoaded(page);

        var slot_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer slot_arena.deinit();
        const installed_sets = installedSnapshot(page, slot_arena.allocator());

        var slots = [3]SourceSlot{ .{}, .{}, .{} };
        slots[0].enabled = sources.standard;
        slots[1].enabled = sources.aur;
        slots[2].enabled = sources.flatpak;

        const tags = [3]Source{ .standard, .aur, .flatpak };
        var threads: [3]?std.Thread = .{ null, null, null };

        for (0..3) |i| {
            if (!slots[i].enabled) continue;
            threads[i] = std.Thread.spawn(.{}, source_worker, .{ &slots[i], query_buf, query_len, tags[i], sources.atoll, installed_sets, mode }) catch null;
        }
        for (threads) |maybe_thread| {
            if (maybe_thread) |thread| thread.join();
        }

        var any_ok = false;
        for (slots) |slot| {
            if (slot.ok) any_ok = true;
        }

        if (!any_ok) {
            for (slots) |slot| freeSourceArena(slot.arena);
            post_failure(page, generation);
            return;
        }

        const arena_ptr = std.heap.c_allocator.create(std.heap.ArenaAllocator) catch {
            for (slots) |slot| freeSourceArena(slot.arena);
            post_failure(page, generation);
            return;
        };
        arena_ptr.* = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        const alloc = arena_ptr.allocator();

        var merged: std.ArrayListUnmanaged(SearchResult) = .empty;
        for (slots) |slot| {
            if (!slot.ok) {
                freeSourceArena(slot.arena);
                continue;
            }
            for (slot.items) |item| {
                const copy = dupeResult(alloc, item) catch continue;
                merged.append(alloc, copy) catch continue;
            }
            freeSourceArena(slot.arena);
        }

        post_result(page, merged.items, arena_ptr, generation);
    }

    fn source_worker(
        slot: *SourceSlot,
        query_buf: *[256]u8,
        query_len: usize,
        source: Source,
        use_atoll: bool,
        installed_sets: InstalledSnapshot,
        mode: LoadMode,
    ) void {
        const query: []const u8 = query_buf[0..query_len];

        const arena_ptr = std.heap.c_allocator.create(std.heap.ArenaAllocator) catch return;
        arena_ptr.* = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        slot.arena = arena_ptr;
        const alloc = arena_ptr.allocator();

        var threaded: std.Io.Threaded = .init(alloc, .{});
        defer threaded.deinit();

        const cli = ShellyCli{ .allocator = alloc, .io = threaded.io() };
        var items: std.ArrayListUnmanaged(SearchResult) = .empty;

        switch (source) {
            .standard => {
                if (mode == .installed) {
                    const parsed = cli.get_installed_packages() catch |err| {
                        std.debug.print("Could not load the installed package list. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(err), @errorName(err) });
                        return;
                    };
                    for (parsed.value) |pkg| {
                        // `-Ls` lists the whole local database, foreign (AUR)
                        // packages included. They belong to the AUR source, so
                        // they would otherwise appear twice or mislabelled.
                        if (aurInstalledContains(installed_sets.aur_names, pkg.Name)) continue;
                        items.append(alloc, .{
                            .source = .standard,
                            .name = alloc.dupeSentinel(u8, pkg.Name, 0) catch continue,
                            .install_target = alloc.dupeSentinel(u8, pkg.Name, 0) catch continue,
                            .version = alloc.dupeSentinel(u8, pkg.Version, 0) catch continue,
                            .description = alloc.dupeSentinel(u8, pkg.Description, 0) catch continue,
                            .repository = alloc.dupeSentinel(u8, pkg.Repository, 0) catch continue,
                            .installed = true,
                        }) catch continue;
                    }
                } else {
                    const parsed = cli.search_standard(query) catch |err| {
                        std.debug.print("Could not search standard repositories. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(err), @errorName(err) });
                        return;
                    };
                    deduplicateStandardResults(alloc, parsed.value, &items) catch |err| {
                        std.debug.print(
                            "Could not deduplicate search results: {s}\n",
                            .{@errorName(err)},
                        );
                    };
                }
            },
            .aur => {
                const repository = translations._(features.aurSourceName(use_atoll));
                const aur_start = items.items.len;
                if (mode == .installed) {
                    const parsed = cli.list_aur_installed() catch |err| {
                        std.debug.print("Could not load the installed AUR-package list. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(err), @errorName(err) });
                        return;
                    };
                    appendAurResults(alloc, parsed.value, repository, &items);
                } else if (use_atoll) {
                    var atoll = AtollApiService.init(alloc, threaded.io());
                    defer atoll.deinit();
                    const packages = atoll.search(query, .relevance) catch |err| {
                        std.debug.print("Could not search Atoll. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(err), @errorName(err) });
                        return;
                    };
                    appendAurResults(alloc, packages, repository, &items);
                } else {
                    const parsed = cli.search_aur(query) catch |err| {
                        std.debug.print("Could not search the AUR. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(err), @errorName(err) });
                        return;
                    };
                    appendAurResults(alloc, parsed.value, repository, &items);
                }
                // Installed state is backend-independent: mark whatever the
                // active backend returned against the installed AUR names,
                // and mark the installed listing itself.
                for (items.items[aur_start..]) |*item| item.installed =
                    mode == .installed or aurInstalledContains(installed_sets.aur_names, item.name);
            },
            .flatpak => {
                if (mode == .installed) {
                    const parsed = cli.getInstalledFlatpaks() catch |err| {
                        std.debug.print("Could not load the installed Flatpak list. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(err), @errorName(err) });
                        return;
                    };
                    for (parsed.value) |flatpak| {
                        const display = if (flatpak.Name.len > 0) flatpak.Name else flatpak.Id;
                        const name_z = alloc.dupeSentinel(u8, display, 0) catch continue;
                        items.append(alloc, .{
                            .source = .flatpak,
                            .name = name_z,
                            .install_target = alloc.dupeSentinel(u8, flatpak.Id, 0) catch continue,
                            .version = alloc.dupeSentinel(u8, flatpak.Version, 0) catch continue,
                            .description = "",
                            .repository = alloc.dupeSentinel(u8, flatpak.Remote, 0) catch continue,
                            .installed = true,
                            .flatpak = .{
                                .name = name_z,
                                .id = alloc.dupeSentinel(u8, flatpak.Id, 0) catch continue,
                                .app_id = alloc.dupeSentinel(u8, flatpak.Id, 0) catch continue,
                                .remote = alloc.dupeSentinel(u8, flatpak.Remote, 0) catch continue,
                                .installed_size = flatpak.InstalledSize,
                            },
                        }) catch continue;
                    }
                } else {
                    const parsed = cli.search_flatpak(query) catch |err| {
                        std.debug.print("Could not search Flatpak remotes. {0s}\n\nTechnical details: {1s}\n", .{ diagnostics.cause(err), @errorName(err) });
                        return;
                    };
                    for (parsed.value.hits) |hit| {
                        const display = if (hit.name.len > 0) hit.name else hit.id;
                        items.append(alloc, .{
                            .source = .flatpak,
                            .name = alloc.dupeSentinel(u8, display, 0) catch continue,
                            .install_target = alloc.dupeSentinel(u8, hit.id, 0) catch continue,
                            .description = alloc.dupeSentinel(u8, hit.summary, 0) catch continue,
                            .repository = alloc.dupeSentinel(u8, hit.remote, 0) catch continue,
                            .verified = hit.verification_verified,
                            .installed = flatpakInstalledContains(installed_sets.flatpak_ids, hit.id),
                            .flatpak = hit,
                        }) catch continue;
                    }
                }
            },
        }

        slot.items = items.items;
        slot.ok = true;
    }

    /// Both backends return AUR metadata, so rows map the same way for either.
    fn appendAurResults(
        alloc: std.mem.Allocator,
        packages: []const AurPackage,
        repository: [:0]const u8,
        items: *std.ArrayListUnmanaged(SearchResult),
    ) void {
        for (packages) |pkg| {
            items.append(alloc, .{
                .source = .aur,
                .name = alloc.dupeSentinel(u8, pkg.Name, 0) catch continue,
                .install_target = alloc.dupeSentinel(u8, pkg.Name, 0) catch continue,
                .version = alloc.dupeSentinel(u8, pkg.Version, 0) catch continue,
                .description = if (pkg.Description) |value| alloc.dupeSentinel(u8, value, 0) catch "" else "",
                .repository = alloc.dupeSentinel(u8, repository, 0) catch continue,
                .out_of_date = pkg.OutOfDate != null,
                .aur = pkg,
            }) catch continue;
        }
    }

    fn dupeResult(alloc: std.mem.Allocator, item: SearchResult) !SearchResult {
        return search_model.clone(alloc, item);
    }

    fn freeSourceArena(arena: ?*std.heap.ArenaAllocator) void {
        const value = arena orelse return;
        value.deinit();
        std.heap.c_allocator.destroy(value);
    }

    fn post_result(page: *Self, items: []SearchResult, arena: *std.heap.ArenaAllocator, generation: u64) void {
        const result = std.heap.c_allocator.create(LoadResult) catch return;
        result.* = .{
            .page = page,
            .items = items,
            .arena = arena,
            .generation = generation,
        };
        _ = glib.idleAdd(&onLoadComplete, result);
    }

    fn post_failure(page: *Self, generation: u64) void {
        const arena = std.heap.c_allocator.create(std.heap.ArenaAllocator) catch return;
        arena.* = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        const result = std.heap.c_allocator.create(LoadResult) catch {
            arena.deinit();
            std.heap.c_allocator.destroy(arena);
            return;
        };
        result.* = .{
            .page = page,
            .items = &.{},
            .arena = arena,
            .generation = generation,
            .failed = true,
        };
        _ = glib.idleAdd(&onLoadComplete, result);
    }

    fn finish(result: *LoadResult) void {
        result.arena.deinit();
        std.heap.c_allocator.destroy(result.arena);
        std.heap.c_allocator.destroy(result);
    }

    fn onLoadComplete(data: ?*anyopaque) callconv(.c) c_int {
        const result: *LoadResult = @ptrCast(@alignCast(data.?));
        const page = result.page;
        const p = page.priv();

        if (result.generation != p.generation) {
            finish(result);
            return 0;
        }

        if (result.failed) {
            page.set_state(.err);
            page.update_selection_ui();
            finish(result);
            return 0;
        }

        if (result.items.len == 0) {
            page.set_state(.empty);
            page.update_selection_ui();
            finish(result);
            return 0;
        }

        const batch_size = 200;
        const end = @min(result.index + batch_size, result.items.len);

        var batch: [batch_size]*gobject.Object = undefined;
        var i: usize = 0;
        for (result.items[result.index..end]) |item| {
            const pkg = SearchResultObject.new(item) catch continue;
            batch[i] = pkg.as(gobject.Object);
            i += 1;
        }
        const pos = gio.ListModel.getNItems(p.list_store.as(gio.ListModel));
        gio.ListStore.splice(p.list_store, pos, 0, &batch, @intCast(i));
        for (batch[0..i]) |o| o.unref();

        result.index = end;
        if (result.index < result.items.len) return 1;

        if (p.installed_only and gio.ListModel.getNItems(p.installed_model.as(gio.ListModel)) == 0) {
            page.set_state(.empty);
        } else {
            page.set_state(.results);
        }
        page.update_selection_ui();

        var standard_count: u32 = 0;
        var aur_count: u32 = 0;
        var flatpak_count: u32 = 0;
        for (result.items) |item| {
            switch (item.source) {
                .standard => standard_count += 1,
                .aur => aur_count += 1,
                .flatpak => flatpak_count += 1,
            }
        }
        page.update_source_labels(standard_count, aur_count, flatpak_count);

        finish(result);
        return 0;
    }

    fn search_text(self: *Self) [:0]const u8 {
        const p = self.priv();
        return std.mem.span(gtk.Editable.getText(p.search_entry.as(gtk.Editable)));
    }

    fn on_search_activate(self: *Self) callconv(.c) void {
        const p = self.priv();

        const text = self.search_text();
        if (text.len == 0) {
            p.last_query_len = 0;
            if (p.installed_only) {
                self.start_load(enabledSources(), .installed);
                return;
            }
            p.generation += 1; // invalidate any load still in flight
            gio.ListStore.removeAll(p.list_store);
            gtk.Revealer.setRevealChild(p.detail_revealer, 0);
            self.update_selection_ui();
            self.reset_source_labels();
            self.set_state(.prompt);
            return;
        }

        const len = @min(text.len, p.last_query.len);
        @memcpy(p.last_query[0..len], text[0..len]);
        p.last_query_len = len;

        self.start_load(enabledSources(), .search);
    }

    /// The clear button empties the entry without activating it, so drop the
    /// old results and return to the prompt once the text is gone.
    fn on_search_changed(self: *Self) callconv(.c) void {
        const p = self.priv();
        if (!p.loaded) return;
        if (self.search_text().len != 0) return;
        if (p.last_query_len == 0) return;
        // Clearing the entry is equivalent to activating an empty query, so
        // route it through the same handler instead of duplicating its reset.
        self.on_search_activate();
    }

    fn on_install_clicked(self: *Self) callconv(.c) void {
        const p = self.priv();
        if (p.install_running) return;
        const action = self.selection_action();
        if (action == .none or action == .mixed) return;

        if (action == .remove) {
            const dialog = ConfirmDialog.new(
                translations._("Remove Packages"),
                translations._("Remove the selected packages?"),
                &on_remove_response,
                self,
            );
            dialog.setButtons(translations._("Remove"), translations._("Cancel"));
            if (support.getWindow(ShellyWindow, self)) |win| win.showLockout(dialog.as(gtk.Widget));
            return;
        }

        const dialog = ConfirmDialog.new(
            translations._("Install Packages"),
            translations._("Install the selected packages?"),
            &on_install_response,
            self,
        );
        dialog.setButtons(translations._("Install"), translations._("Cancel"));
        if (support.getWindow(ShellyWindow, self)) |win| win.showLockout(dialog.as(gtk.Widget));
    }

    fn on_install_response(ctx: ?*anyopaque, confirmed: bool) void {
        const self: *Self = @ptrCast(@alignCast(ctx.?));
        if (support.getWindow(ShellyWindow, self)) |win| win.hideLockout();
        if (!confirmed) return;
        self.queueSelected(.install);
    }

    fn on_remove_response(ctx: ?*anyopaque, confirmed: bool) void {
        const self: *Self = @ptrCast(@alignCast(ctx.?));
        if (support.getWindow(ShellyWindow, self)) |win| win.hideLockout();
        if (!confirmed) return;
        self.queueSelected(.remove);
    }

    fn queueSelected(self: *Self, kind: Operation) void {
        const p = self.priv();
        if (p.install_running) return;

        var standard: std.ArrayListUnmanaged([]const u8) = .empty;
        var aur_list: std.ArrayListUnmanaged([]const u8) = .empty;
        var flatpaks: std.ArrayListUnmanaged(PendingInstall) = .empty;

        const model = p.list_store.as(gio.ListModel);
        const n = gio.ListModel.getNItems(model);
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            const obj = gio.ListModel.getObject(model, i) orelse continue;
            defer obj.unref();
            const pkg = gobject.ext.cast(SearchResultObject, obj) orelse continue;
            if (!pkg.isSelected()) continue;

            const target = std.heap.c_allocator.dupeSentinel(u8, transaction_target(pkg, kind), 0) catch continue;
            switch (pkg.getSource()) {
                .standard => standard.append(std.heap.c_allocator, target) catch {
                    std.heap.c_allocator.free(target);
                    continue;
                },
                .aur => aur_list.append(std.heap.c_allocator, target) catch {
                    std.heap.c_allocator.free(target);
                    continue;
                },
                .flatpak => {
                    const single = std.heap.c_allocator.alloc([]const u8, 1) catch {
                        std.heap.c_allocator.free(target);
                        continue;
                    };
                    single[0] = target;
                    const remote = std.heap.c_allocator.dupe(u8, pkg.getRepository()) catch "";
                    flatpaks.append(std.heap.c_allocator, .{ .source = .flatpak, .kind = kind, .names = single, .remote = remote }) catch {
                        std.heap.c_allocator.free(single);
                        if (remote.len > 0) std.heap.c_allocator.free(remote);
                        continue;
                    };
                },
            }
        }

        const queued_standard = self.enqueueGroup(.standard, kind, &standard);
        const queued_aur = self.enqueueGroup(.aur, kind, &aur_list);
        var queued_flatpak = false;
        for (flatpaks.items) |pending| {
            p.pending_installs.append(std.heap.c_allocator, pending) catch {
                freePending(pending);
                continue;
            };
            queued_flatpak = true;
        }
        flatpaks.deinit(std.heap.c_allocator);

        if (!queued_standard and !queued_aur and !queued_flatpak) return;

        p.install_running = true;
        self.update_selection_ui();
        self.runNextInstall();
    }

    /// `remove standard` looks names up in the local database, so it must not
    /// get the `repository/name` form that picks a copy to install.
    fn transaction_target(pkg: *SearchResultObject, kind: Operation) [:0]const u8 {
        if (kind == .remove and pkg.getSource() == .standard) return pkg.getName();
        return pkg.getInstallTarget();
    }

    fn enqueueGroup(self: *Self, source: Source, kind: Operation, list: *std.ArrayListUnmanaged([]const u8)) bool {
        if (list.items.len == 0) {
            list.deinit(std.heap.c_allocator);
            return false;
        }
        const names = list.toOwnedSlice(std.heap.c_allocator) catch {
            for (list.items) |name| std.heap.c_allocator.free(name);
            list.deinit(std.heap.c_allocator);
            return false;
        };
        self.priv().pending_installs.append(std.heap.c_allocator, .{ .source = source, .kind = kind, .names = names }) catch {
            for (names) |name| std.heap.c_allocator.free(name);
            std.heap.c_allocator.free(names);
            return false;
        };
        return true;
    }

    fn runNextInstall(self: *Self) void {
        const p = self.priv();

        if (p.pending_installs.items.len == 0) {
            p.install_running = false;
            self.clear_selection();
            markInstalledCacheStale(&p.installed_cache);
            if (p.last_query_len > 0) {
                self.start_load(enabledSources(), .search);
            } else if (p.installed_only) {
                self.start_load(enabledSources(), .installed);
            }
            return;
        }

        const win = support.getWindow(ShellyWindow, self) orelse {
            self.drainPendingInstalls();
            p.install_running = false;
            self.update_selection_ui();
            return;
        };

        const next = p.pending_installs.orderedRemove(0);
        defer freePending(next);

        const step_title: [:0]const u8 = switch (next.kind) {
            .install => switch (next.source) {
                .standard => translations._("Installing packages"),
                .aur => translations._("Installing AUR packages"),
                .flatpak => translations._("Installing Flatpak"),
            },
            .remove => switch (next.source) {
                .standard => translations._("Removing packages"),
                .aur => translations._("Removing AUR packages"),
                .flatpak => translations._("Removing Flatpak"),
            },
        };
        const privileged = next.source != .flatpak;

        const run_checks = gtk.CheckButton.getActive(self.priv().run_checks_check) != 0;
        const removal_cfg: ?*const ShellyConfig = if (runtime.config) |cfg_service| (cfg_service.get() catch null) else null;

        const argv = build: {
            const built = switch (next.kind) {
                .install => switch (next.source) {
                    .standard => ShellyCommands.install(std.heap.c_allocator, next.names),
                    .aur => installAurArgv(next.names, run_checks),
                    .flatpak => ShellyCommands.installFlatpak(std.heap.c_allocator, next.names[0], .system, next.remote),
                },
                .remove => switch (next.source) {
                    .standard => removeStandardArgv(next.names, removal_cfg),
                    .aur => removeAurArgv(next.names, removal_cfg),
                    .flatpak => ShellyCommands.removeFlatpak(std.heap.c_allocator, next.names[0], null, false),
                },
            };
            break :build built catch {
                self.drainPendingInstalls();
                p.install_running = false;
                self.update_selection_ui();
                return;
            };
        };
        defer std.heap.c_allocator.free(argv);

        win.startTransaction(.{
            .title = step_title,
            .argv = argv,
            .packages = next.names,
            .on_complete = &on_install_step_complete,
            .privileged = privileged,
            .ctx = self,
        });
    }

    fn installAurArgv(names: []const []const u8, run_checks: bool) ![]const []const u8 {
        const base = try ShellyCommands.install_aur(std.heap.c_allocator, names);
        if (!run_checks) return base;

        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer argv.deinit(std.heap.c_allocator);
        try argv.appendSlice(std.heap.c_allocator, base);
        std.heap.c_allocator.free(base);
        try argv.append(std.heap.c_allocator, "--check");
        return argv.toOwnedSlice(std.heap.c_allocator);
    }

    fn removeStandardArgv(names: []const []const u8, cfg: ?*const ShellyConfig) ![]const []const u8 {
        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer argv.deinit(std.heap.c_allocator);
        try argv.append(std.heap.c_allocator, "remove");
        try argv.append(std.heap.c_allocator, "standard");
        for (names) |name| try argv.append(std.heap.c_allocator, name);
        if (cfg) |c| {
            if (!c.PackageManagementCascadeDelete) try argv.append(std.heap.c_allocator, "--no-cascade");
            if (c.PackageManagementRemoveOptionalDeps) try argv.append(std.heap.c_allocator, "--opt-deps");
            if (c.PackageManagementRemoveConfigs) try argv.append(std.heap.c_allocator, "--remove-config");
        }
        return argv.toOwnedSlice(std.heap.c_allocator);
    }

    fn removeAurArgv(names: []const []const u8, cfg: ?*const ShellyConfig) ![]const []const u8 {
        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer argv.deinit(std.heap.c_allocator);
        try argv.append(std.heap.c_allocator, "remove");
        try argv.append(std.heap.c_allocator, "aur");
        for (names) |name| try argv.append(std.heap.c_allocator, name);
        // `remove aur` has no --no-cascade: cascade is opt-in with --cascade.
        if (cfg) |c| {
            if (c.AurRemoveCascadeDelete) try argv.append(std.heap.c_allocator, "--cascade");
        }
        return argv.toOwnedSlice(std.heap.c_allocator);
    }

    fn on_install_step_complete(ctx: *anyopaque, success: bool) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (!success) {
            self.drainPendingInstalls();
            self.priv().install_running = false;
            self.update_selection_ui();
            return;
        }
        self.runNextInstall();
    }

    fn drainPendingInstalls(self: *Self) void {
        const p = self.priv();
        for (p.pending_installs.items) |pending| freePending(pending);
        p.pending_installs.clearRetainingCapacity();
    }

    fn freePending(pending: PendingInstall) void {
        for (pending.names) |name| std.heap.c_allocator.free(name);
        std.heap.c_allocator.free(pending.names);
        if (pending.remote.len > 0) std.heap.c_allocator.free(pending.remote);
    }

    const template_children = .{
        .{ "search_entry", @offsetOf(Private, "search_entry") },
        .{ "install_button", @offsetOf(Private, "install_button") },
        .{ "grid_overlay", @offsetOf(Private, "grid_overlay") },
        .{ "loading_box", @offsetOf(Private, "loading_box") },
        .{ "loading_spinner", @offsetOf(Private, "loading_spinner") },
        .{ "placeholder_box", @offsetOf(Private, "placeholder_box") },
        .{ "placeholder_icon", @offsetOf(Private, "placeholder_icon") },
        .{ "placeholder_title", @offsetOf(Private, "placeholder_title") },
        .{ "placeholder_subtitle", @offsetOf(Private, "placeholder_subtitle") },
        .{ "package_grid", @offsetOf(Private, "package_grid") },
        .{ "check_column", @offsetOf(Private, "check_column") },
        .{ "name_column", @offsetOf(Private, "name_column") },
        .{ "source_column", @offsetOf(Private, "source_column") },
        .{ "votes_column", @offsetOf(Private, "votes_column") },
        .{ "popularity_column", @offsetOf(Private, "popularity_column") },
        .{ "version_column", @offsetOf(Private, "version_column") },
        .{ "standard_toggle", @offsetOf(Private, "standard_toggle") },
        .{ "aur_toggle", @offsetOf(Private, "aur_toggle") },
        .{ "flatpak_toggle", @offsetOf(Private, "flatpak_toggle") },
        .{ "source_filter_button", @offsetOf(Private, "source_filter_button") },
        .{ "show_detail_pane_check", @offsetOf(Private, "show_detail_pane_check") },
        .{ "installed_only_check", @offsetOf(Private, "installed_only_check") },
        .{ "run_checks_check", @offsetOf(Private, "run_checks_check") },
        .{ "detail_revealer", @offsetOf(Private, "detail_revealer") },
        .{ "detail_stack", @offsetOf(Private, "detail_stack") },
    };

    const template_callbacks = .{
        .{ "on_search_activate", &on_search_activate },
        .{ "on_search_changed", &on_search_changed },
        .{ "on_install_clicked", &on_install_clicked },
        .{ "on_detail_pane", &on_detail_pane },
        .{ "on_installed_only_toggled", &on_installed_only_toggled },
        .{ "on_run_checks_toggled", &on_run_checks_toggled },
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
            inline for (template_callbacks) |cb| {
                gtk.Widget.Class.bindTemplateCallbackFull(wc, cb[0], @ptrCast(cb[1]));
            }
            gobject.Object.virtual_methods.dispose.implement(class, &dispose);
        }
    };

    pub fn deduplicateStandardResults(
        alloc: std.mem.Allocator,
        packages: []const Package,
        items: *std.ArrayListUnmanaged(SearchResult),
    ) !void {
        // one row per name: the first repository copy in configured order wins.
        // an installed package with no copy keeps its own row.
        var copies_by_name: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(RepositoryCopy)) = .empty;
        defer {
            var it = copies_by_name.valueIterator();
            while (it.next()) |list| list.deinit(alloc);
            copies_by_name.deinit(alloc);
        }
        for (packages) |pkg| {
            if (isInstalledRecord(pkg)) continue;
            const entry = try copies_by_name.getOrPut(alloc, pkg.Name);
            if (!entry.found_existing) entry.value_ptr.* = .empty;
            try entry.value_ptr.append(alloc, .{ .repository = pkg.Repository, .version = pkg.Version });
        }

        var row_by_name: std.StringHashMapUnmanaged(usize) = .empty;
        defer row_by_name.deinit(alloc);
        var deferred: std.ArrayListUnmanaged(*const Package) = .empty;
        defer deferred.deinit(alloc);
        for (packages) |*pkg| {
            const installed = isInstalledRecord(pkg.*);
            if (installed and copies_by_name.contains(pkg.Name)) {
                try deferred.append(alloc, pkg);
                continue;
            }
            if (row_by_name.contains(pkg.Name)) continue;
            const repository = if (installed) pkg.InstalledFrom orelse pkg.Repository else pkg.Repository;
            try row_by_name.put(alloc, pkg.Name, items.items.len);
            try items.append(alloc, .{
                .source = .standard,
                .name = try alloc.dupeSentinel(u8, pkg.Name, 0),
                .install_target = try packageTarget(alloc, pkg.Name, if (installed) "" else pkg.Repository),
                .version = try alloc.dupeSentinel(u8, pkg.Version, 0),
                .description = try alloc.dupeSentinel(u8, pkg.Description, 0),
                .repository = try alloc.dupeSentinel(u8, repository, 0),
                .installed = installed,
            });
        }

        for (deferred.items) |pkg| {
            const index = row_by_name.get(pkg.Name) orelse continue;
            const copies = copies_by_name.getPtr(pkg.Name) orelse continue;
            const choice = installedCopy(copies.items, pkg.*) orelse continue;
            const row = &items.items[index];
            if (row.installed) continue;
            row.installed = true;
            row.version = try alloc.dupeSentinel(u8, pkg.Version, 0);
            if (!choice.known) {
                row.repository = try alloc.dupeSentinel(u8, pkg.InstalledFrom orelse pkg.Repository, 0);
                row.install_target = try alloc.dupeSentinel(u8, pkg.Name, 0);
            }
            if (pkg.Description.len > 0 and row.description.len == 0) {
                row.description = try alloc.dupeSentinel(u8, pkg.Description, 0);
            }
        }
    }

    fn isInstalledRecord(pkg: Package) bool {
        return std.mem.eql(u8, pkg.Repository, "local") or pkg.Installed or pkg.InstallDate != null;
    }
};

test "deduplicateStandardResults keeps the first repository copy and marks it installed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var items: std.ArrayListUnmanaged(SearchResult) = .empty;
    const packages = [_]Package{
        .{ .Name = "foo", .Version = "1-1", .Repository = "local", .Installed = true, .InstalledFrom = "second" },
        .{ .Name = "foo", .Version = "1-1", .Repository = "first" },
        .{ .Name = "foo", .Version = "1-1", .Repository = "second" },
        .{ .Name = "foreign", .Version = "9-1", .Repository = "local", .Installed = true },
        .{ .Name = "bar", .Version = "2-1", .Repository = "extra" },
    };
    try ShellySearchPage.deduplicateStandardResults(alloc, &packages, &items);
    try std.testing.expectEqual(@as(usize, 3), items.items.len);
    // the surviving row is the top-priority copy; the origin stays in the detail pane.
    try std.testing.expectEqualStrings("first", items.items[0].repository);
    try std.testing.expectEqualStrings("first/foo", items.items[0].install_target);
    try std.testing.expect(items.items[0].installed);
    try std.testing.expectEqualStrings("foreign", items.items[1].name);
    try std.testing.expectEqualStrings("local", items.items[1].repository);
    try std.testing.expectEqualStrings("foreign", items.items[1].install_target);
    try std.testing.expect(items.items[1].installed);
    try std.testing.expectEqualStrings("extra/bar", items.items[2].install_target);
}

test "deduplicateStandardResults keeps configured repository order over alphabetical" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var items: std.ArrayListUnmanaged(SearchResult) = .empty;
    const packages = [_]Package{
        .{ .Name = "foo", .Version = "1-1.1", .Repository = "zz-top" },
        .{ .Name = "foo", .Version = "1-1", .Repository = "aa-low" },
    };
    try ShellySearchPage.deduplicateStandardResults(alloc, &packages, &items);
    try std.testing.expectEqual(@as(usize, 1), items.items.len);
    try std.testing.expectEqualStrings("zz-top", items.items[0].repository);
    try std.testing.expectEqualStrings("zz-top/foo", items.items[0].install_target);
    try std.testing.expectEqualStrings("1-1.1", items.items[0].version);
    try std.testing.expect(!items.items[0].installed);
}

test "appendAurResults maps AUR metadata into rows for either backend" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const packages = [_]AurPackage{
        .{
            .Id = 1,
            .Name = "kate-git",
            .PackageBaseId = 2,
            .PackageBase = "kate-git",
            .Version = "26.07.70-1",
            .Description = "Advanced text editor",
            .NumVotes = 6,
            .Popularity = 0,
            .FirstSubmitted = 1,
            .LastModified = 2,
            .UrlPath = "/cgit/aur.git/snapshot/kate-git.tar.gz",
        },
    };

    var items: std.ArrayListUnmanaged(SearchResult) = .empty;
    ShellySearchPage.appendAurResults(alloc, &packages, "Atoll", &items);

    try std.testing.expectEqual(@as(usize, 1), items.items.len);
    try std.testing.expectEqual(Source.aur, items.items[0].source);
    try std.testing.expectEqualStrings("kate-git", items.items[0].name);
    try std.testing.expectEqualStrings("kate-git", items.items[0].install_target);
    try std.testing.expectEqualStrings("Advanced text editor", items.items[0].description);
    try std.testing.expectEqualStrings("Atoll", items.items[0].repository);
    try std.testing.expect(!items.items[0].out_of_date);
    try std.testing.expectEqualStrings("kate-git", items.items[0].aur.?.Name);
}

test "deduplicateStandardResults prioritizes installed local package over sync package" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var items: std.ArrayListUnmanaged(SearchResult) = .empty;

    const packages = [_]Package{
        .{
            .Name = "plasma5support",
            .Version = "6.7.5-1.1",
            .Repository = "cachyos-extra-v3",
            .Description = "Support components for Plasma 5",
        },
        .{
            .Name = "plasma5support",
            .Version = "6.8.0-1",
            .Repository = "local",
            .Description = "Support components for Plasma 5",
        },
        .{
            .Name = "uninstalled-pkg",
            .Version = "1.2.3",
            .Repository = "extra",
            .Description = "An uninstalled package",
        },
    };

    try ShellySearchPage.deduplicateStandardResults(alloc, &packages, &items);

    try std.testing.expectEqual(@as(usize, 2), items.items.len);

    try std.testing.expectEqualStrings("plasma5support", items.items[0].name);
    try std.testing.expectEqualStrings("6.8.0-1", items.items[0].version);
    try std.testing.expectEqualStrings("local", items.items[0].repository);
    try std.testing.expect(items.items[0].installed);

    try std.testing.expectEqualStrings("uninstalled-pkg", items.items[1].name);
    try std.testing.expectEqualStrings("1.2.3", items.items[1].version);
    try std.testing.expectEqualStrings("extra", items.items[1].repository);
    try std.testing.expect(!items.items[1].installed);
}

test "deduplicateStandardResults preserves local package when local comes before sync" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var items: std.ArrayListUnmanaged(SearchResult) = .empty;

    const packages = [_]Package{
        .{
            .Name = "plasma5support",
            .Version = "6.8.0-1",
            .Repository = "local",
            .Description = "",
        },
        .{
            .Name = "plasma5support",
            .Version = "6.7.5-1.1",
            .Repository = "cachyos-extra-v3",
            .Description = "Support components for Plasma 5",
        },
    };

    try ShellySearchPage.deduplicateStandardResults(alloc, &packages, &items);

    try std.testing.expectEqual(@as(usize, 1), items.items.len);
    try std.testing.expectEqualStrings("plasma5support", items.items[0].name);
    try std.testing.expectEqualStrings("6.8.0-1", items.items[0].version);
    try std.testing.expectEqualStrings("local", items.items[0].repository);
    try std.testing.expectEqualStrings(
        "Support components for Plasma 5",
        items.items[0].description,
    );
    try std.testing.expect(items.items[0].installed);
}

test "deduplicateStandardResults handles empty package slice" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var items: std.ArrayListUnmanaged(SearchResult) = .empty;
    try ShellySearchPage.deduplicateStandardResults(alloc, &.{}, &items);
    try std.testing.expectEqual(@as(usize, 0), items.items.len);
}

test "removeStandardArgv maps config to CLI flags in order" {
    const cfg = ShellyConfig{
        .PackageManagementCascadeDelete = false,
        .PackageManagementRemoveOptionalDeps = true,
        .PackageManagementRemoveConfigs = true,
    };
    const argv = try ShellySearchPage.removeStandardArgv(&.{ "pkg-a", "pkg-b" }, &cfg);
    defer std.heap.c_allocator.free(argv);
    try std.testing.expectEqualSlices(
        []const u8,
        &[_][]const u8{ "remove", "standard", "pkg-a", "pkg-b", "--no-cascade", "--opt-deps", "--remove-config" },
        argv,
    );
}

test "removeStandardArgv appends only the configured flags" {
    const cfg = ShellyConfig{}; // cascade on, optional deps on, configs off
    const argv = try ShellySearchPage.removeStandardArgv(&.{"pkg-a"}, &cfg);
    defer std.heap.c_allocator.free(argv);
    try std.testing.expectEqualSlices(
        []const u8,
        &[_][]const u8{ "remove", "standard", "pkg-a", "--opt-deps" },
        argv,
    );
}

test "removeStandardArgv without a resolved config passes no flags" {
    const argv = try ShellySearchPage.removeStandardArgv(&.{ "pkg-a", "pkg-b" }, null);
    defer std.heap.c_allocator.free(argv);
    try std.testing.expectEqualSlices(
        []const u8,
        &[_][]const u8{ "remove", "standard", "pkg-a", "pkg-b" },
        argv,
    );
}

test "removeAurArgv uses the opt-in --cascade flag only" {
    const cfg = ShellyConfig{}; // AurRemoveCascadeDelete defaults on
    const argv = try ShellySearchPage.removeAurArgv(&.{"pkg-a"}, &cfg);
    defer std.heap.c_allocator.free(argv);
    try std.testing.expectEqualSlices(
        []const u8,
        &[_][]const u8{ "remove", "aur", "pkg-a", "--cascade" },
        argv,
    );

    const no_cascade = ShellyConfig{ .AurRemoveCascadeDelete = false };
    const plain = try ShellySearchPage.removeAurArgv(&.{"pkg-a"}, &no_cascade);
    defer std.heap.c_allocator.free(plain);
    try std.testing.expectEqualSlices(
        []const u8,
        &[_][]const u8{ "remove", "aur", "pkg-a" },
        plain,
    );
}

test "installAurArgv appends --check only when run checks are enabled" {
    const plain = try ShellySearchPage.installAurArgv(&.{"pkg-a"}, false);
    defer std.heap.c_allocator.free(plain);
    try std.testing.expectEqualSlices(
        []const u8,
        &[_][]const u8{ "install", "aur", "pkg-a" },
        plain,
    );

    const checked = try ShellySearchPage.installAurArgv(&.{"pkg-a"}, true);
    defer std.heap.c_allocator.free(checked);
    try std.testing.expectEqualSlices(
        []const u8,
        &[_][]const u8{ "install", "aur", "pkg-a", "--check" },
        checked,
    );
}

test "removing a standard result uses the bare package name" {
    const pkg = try SearchResultObject.new(.{ .source = .standard, .name = "foo", .install_target = "extra/foo", .installed = true });
    defer pkg.as(gobject.Object).unref();

    try std.testing.expectEqualStrings("foo", ShellySearchPage.transaction_target(pkg, .remove));
    try std.testing.expectEqualStrings("extra/foo", ShellySearchPage.transaction_target(pkg, .install));
}

test "selection toolbar action follows the installed state of the selection" {
    try @import("../helpers/gtk_test.zig").requireDisplay();
    const page = ShellySearchPage.new();
    _ = page.as(gobject.Object).refSink();
    defer page.as(gobject.Object).unref();
    const p = page.priv();

    const installed = try SearchResultObject.new(.{ .source = .standard, .name = "foo", .install_target = "extra/foo", .installed = true });
    defer installed.as(gobject.Object).unref();
    const available = try SearchResultObject.new(.{ .source = .standard, .name = "bar", .install_target = "extra/bar" });
    defer available.as(gobject.Object).unref();
    gio.ListStore.append(p.list_store, installed.as(gobject.Object));
    gio.ListStore.append(p.list_store, available.as(gobject.Object));
    const button = p.install_button.as(gtk.Widget);

    // Installed Only is off throughout.
    installed.setSelected(true);
    page.update_selection_ui();
    try std.testing.expectEqualStrings("Remove 1 Package(s)", std.mem.span(gtk.Button.getLabel(p.install_button).?));
    try std.testing.expect(gtk.Widget.hasCssClass(button, "destructive-action") != 0);

    available.setSelected(true);
    page.update_selection_ui();
    try std.testing.expectEqualStrings("Mixed selection", std.mem.span(gtk.Button.getLabel(p.install_button).?));
    try std.testing.expect(gtk.Widget.getSensitive(button) == 0);

    installed.setSelected(false);
    page.update_selection_ui();
    try std.testing.expectEqualStrings("Install 1 Package(s)", std.mem.span(gtk.Button.getLabel(p.install_button).?));
    try std.testing.expect(gtk.Widget.getSensitive(button) != 0);
    try std.testing.expect(gtk.Widget.hasCssClass(button, "suggested-action") != 0);
}
