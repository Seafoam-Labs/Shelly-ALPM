const std = @import("std");
const diagnostics = @import("diagnostics");
const bindings = @import("Shelly_Ui_Gtk");
const gtk = bindings.gtk;
const gobject = bindings.gobject;
const gio = bindings.gio;
const glib = bindings.glib;
const ShellyConfig = @import("../models/shelly_config.zig").ShellyConfig;
const ShellyTabs = @import("../models/shelly_config.zig").ShellyTabs;
const DayOfWeek = @import("../models/shelly_config.zig").DayOfWeek;
const NavMode = @import("../models/shelly_config.zig").NavMode;
const ThemeMode = @import("../models/shelly_config.zig").ThemeMode;
const ThemeVariant = @import("../models/shelly_config.zig").ThemeVariant;
const ConfigResolver = @import("../services/ui_config_resolver.zig").ConfigResolver;
const ConfigError = @import("../services/ui_config_resolver.zig").ConfigError;
const CliConfigResolver = @import("../services/cli_config_resolver.zig").CliConfigResolver;
const ShellyCommands = @import("../services/shelly_operation.zig").ShellyCommands;
const support_packages = @import("../services/support_packages.zig");
const runtime = @import("../services/runtime.zig");
const systemd_tray = @import("../services/systemd_tray.zig");
const tray_service = @import("../services/tray_service.zig");
const icon_fetcher = @import("../services/icon_fetcher.zig");
const support = @import("support.zig");
const datetime = @import("../helpers/datetime.zig");
const ShellyWindow = @import("../shelly_window.zig").ShellyWindow;
const project_links = @import("../helpers/project_links.zig");
const Toast = @import("../helpers/custom_ui_comps/toast.zig").Toast;
const VersionHistoryDialog = @import("../dialog/page/version_history.zig").VersionHistoryDialog;
const HistoryEntry = @import("../dialog/page/version_history.zig").Entry;
const AurWarningDialog = @import("../dialog/page/aur_warning.zig").AurWarningDialog;
const translations = @import("../helpers/translations.zig");
const a11y = @import("../helpers/a11y.zig");
const features = @import("../services/build_features.zig");
const github_token_store = @import("../services/github_token_store.zig");

pub const SettingsPage = ShellySettingsPage;

pub const ShellySettingsPage = extern struct {
    parent_instance: Parent,

    const Self = @This();
    pub const Parent = gtk.Box;
    const SupportFeature = support_packages.Feature;
    const SupportInstallStage = enum {
        dependencies,
        backend_standard,
        backend_aur,
    };

    pub const title: [:0]const u8 = "Settings";
    pub const icon_name: [:0]const u8 = "settings-symbolic";
    const resource_path = "/com/shellyorg/shelly/ui/settings_page.ui";

    const Private = struct {
        page_overlay: *gtk.Overlay,
        settings_stack: *gtk.Stack,

        // General
        aur_switch: *gtk.Switch,
        aur_row_label: *gtk.Label,
        aur_row_subtitle: *gtk.Label,
        aur_row_icon: *gtk.Image,
        language_drop: *gtk.DropDown,
        flatpak_switch: *gtk.Switch,
        recommended_switch: *gtk.Switch,
        appimage_switch: *gtk.Switch,
        fwupd_switch: *gtk.Switch,
        tray_switch: *gtk.Switch,
        tray_auto_switch: *gtk.Switch,
        tray_auto_switch_box: *gtk.Box,
        daily_schedule: *gtk.Switch,
        weekly_schedule_switch_box: *gtk.Box,
        tray_cron_switch: *gtk.Switch,
        tray_cron_box: *gtk.Box,
        use_ui: *gtk.Switch,
        use_ui_switch_box: *gtk.Box,
        terminal_update_box: *gtk.Box,
        terminal_update_drop: *gtk.DropDown,
        terminal_update_entry: *gtk.Entry,
        tray_interval_box: *gtk.Box,
        tray_interval_spin: *gtk.SpinButton,
        weekly_schedule_box: *gtk.Box,
        day_sun_check: *gtk.CheckButton,
        day_mon_check: *gtk.CheckButton,
        day_tue_check: *gtk.CheckButton,
        day_wed_check: *gtk.CheckButton,
        day_thu_check: *gtk.CheckButton,
        day_fri_check: *gtk.CheckButton,
        day_sat_check: *gtk.CheckButton,
        update_hour_spin: *gtk.SpinButton,
        update_minute_spin: *gtk.SpinButton,

        // Look & Feel
        shelly_icons_switch: *gtk.Switch,
        symbolic_tray_box: *gtk.Box,
        symbolic_tray_switch: *gtk.Switch,
        use_ui_for_update_switch: *gtk.Switch,

        tray_icon_button: *gtk.Button,
        tray_icon_clear_button: *gtk.Button,
        tray_updates_icon_button: *gtk.Button,
        tray_updates_icon_clear_button: *gtk.Button,
        default_page_box: *gtk.Box,
        default_page_drop: *gtk.DropDown,
        nav_mode_drop: *gtk.DropDown,
        theme_mode_drop: *gtk.DropDown,
        theme_variant_drop: *gtk.DropDown,
        system_titlebar_switch: *gtk.Switch,
        rounded_corners_switch: *gtk.Switch,

        // Advanced
        remove_cache_switch: *gtk.Switch,
        no_confirm_switch: *gtk.Switch,
        shelly_search_switch: *gtk.Switch,
        atoll_aur_switch: *gtk.Switch,
        appimage_upgrade_all_recheck_switch: *gtk.Switch,
        appimage_install_path_box: *gtk.Box,
        appimage_install_path_button: *gtk.Button,
        github_token_box: *gtk.Box,
        github_token_entry: *gtk.Entry,
        github_token_status: *gtk.Label,
        github_token_save_button: *gtk.Button,
        github_token_clear_button: *gtk.Button,

        // Bottom action bar
        save_button: *gtk.Button,
        changelog_button: *gtk.Button,
        corner_box: *gtk.Box,

        toast: *Toast,
        loaded: bool,
        save_guard: bool,
        save_source: c_uint,
        support_install_pending: ?SupportFeature,
        support_install_stage: SupportInstallStage,

        page_filter: PageFilter,

        var offset: c_int = 0;
    };

    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "ShellySettingsPage",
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
        p.save_guard = false;
        p.save_source = 0;
        p.support_install_pending = null;
        p.support_install_stage = .dependencies;
        p.page_filter = .{};

        populateDropdowns(p);

        _ = gtk.Button.signals.clicked.connect(p.save_button, *Self, &onSaveClicked, self, .{});
        _ = gtk.Button.signals.clicked.connect(p.changelog_button, *Self, &onChangelogClicked, self, .{});
        gtk.Widget.setCursorFromName(p.changelog_button.as(gtk.Widget), "pointer");
        // Devario builds have no project links in the navigation.
        if (features.builtWithDevario) gtk.Box.append(p.corner_box, project_links.build(.horizontal).as(gtk.Widget));

        _ = gtk.Button.signals.clicked.connect(p.tray_icon_button, *Self, &onPickTrayIcon, self, .{});
        _ = gtk.Button.signals.clicked.connect(p.tray_icon_clear_button, *Self, &onClearTrayIcon, self, .{});
        _ = gtk.Button.signals.clicked.connect(p.tray_updates_icon_button, *Self, &onPickTrayUpdatesIcon, self, .{});
        _ = gtk.Button.signals.clicked.connect(p.tray_updates_icon_clear_button, *Self, &onClearTrayUpdatesIcon, self, .{});

        _ = gtk.Button.signals.clicked.connect(p.appimage_install_path_button, *Self, &onPickAppImageInstallPath, self, .{});
        _ = gtk.Button.signals.clicked.connect(p.github_token_save_button, *Self, &onSaveGitHubToken, self, .{});
        _ = gtk.Button.signals.clicked.connect(p.github_token_clear_button, *Self, &onClearGitHubToken, self, .{});

        _ = gobject.Object.signals.notify.connect(
            p.daily_schedule.as(gobject.Object),
            *Self,
            &onScheduleNotify,
            self,
            .{ .detail = "active" },
        );
        _ = gobject.Object.signals.notify.connect(
            p.use_ui.as(gobject.Object),
            *Self,
            &onUseUiNotify,
            self,
            .{ .detail = "active" },
        );
        _ = gobject.Object.signals.notify.connect(
            p.tray_switch.as(gobject.Object),
            *Self,
            &onTrayNotify,
            self,
            .{ .detail = "active" },
        );
        _ = gobject.Object.signals.notify.connect(
            p.tray_auto_switch.as(gobject.Object),
            *Self,
            &onTrayAutoNotify,
            self,
            .{ .detail = "active" },
        );
        if (features.builtWithAtollOnly) {
            const aur_row_text = translations._("Enable Atoll");
            gtk.Label.setLabel(p.aur_row_label, aur_row_text);
            a11y.setName(p.aur_switch.as(gtk.Widget), aur_row_text);
            const aur_row_description = translations._("Browse the AUR through Seafoam Labs' Atoll service.");
            gtk.Label.setLabel(p.aur_row_subtitle, aur_row_description);
            a11y.setDescription(p.aur_switch.as(gtk.Widget), aur_row_description);
            gtk.Image.setFromIconName(p.aur_row_icon, "atoll-shark-symbolic");
        }
        hideUnbuiltRows(p);

        _ = gobject.Object.signals.notify.connect(
            p.aur_switch.as(gobject.Object),
            *Self,
            &onAurNotify,
            self,
            .{ .detail = "active" },
        );
        _ = gobject.Object.signals.notify.connect(
            p.nav_mode_drop.as(gobject.Object),
            *Self,
            &onNavModeChanged,
            self,
            .{ .detail = "selected" },
        );
        _ = gobject.Object.signals.notify.connect(
            p.theme_mode_drop.as(gobject.Object),
            *Self,
            &onThemeModeChanged,
            self,
            .{ .detail = "selected" },
        );
        _ = gobject.Object.signals.notify.connect(
            p.theme_variant_drop.as(gobject.Object),
            *Self,
            &onThemeVariantChanged,
            self,
            .{ .detail = "selected" },
        );
        _ = gobject.Object.signals.notify.connect(
            p.terminal_update_drop.as(gobject.Object),
            *Self,
            &onTerminalDropSelected,
            self,
            .{ .detail = "selected" },
        );
        _ = gobject.Object.signals.notify.connect(
            p.terminal_update_entry.as(gobject.Object),
            *Self,
            &onTerminalEntryText,
            self,
            .{ .detail = "text" },
        );
        _ = gobject.Object.signals.notify.connect(
            p.flatpak_switch.as(gobject.Object),
            *Self,
            &onFlatpakNotify,
            self,
            .{ .detail = "active" },
        );
        _ = gobject.Object.signals.notify.connect(
            p.appimage_switch.as(gobject.Object),
            *Self,
            &onAppImageNotify,
            self,
            .{ .detail = "active" },
        );
        _ = gobject.Object.signals.notify.connect(
            p.fwupd_switch.as(gobject.Object),
            *Self,
            &onFwupdNotify,
            self,
            .{ .detail = "active" },
        );

        const autosave_switches = .{
            p.recommended_switch,
            p.shelly_icons_switch,
            p.symbolic_tray_switch,
            p.system_titlebar_switch,
            p.rounded_corners_switch,
            p.tray_cron_switch,
            p.no_confirm_switch,
            p.shelly_search_switch,
            p.atoll_aur_switch,
            p.appimage_upgrade_all_recheck_switch,
            p.remove_cache_switch,
        };
        inline for (autosave_switches) |s| {
            _ = gobject.Object.signals.notify.connect(
                s.as(gobject.Object),
                *Self,
                &onAutosaveNotify,
                self,
                .{ .detail = "active" },
            );
        }
        _ = gobject.Object.signals.notify.connect(
            p.aur_switch.as(gobject.Object),
            *Self,
            &onAutosaveNotify,
            self,
            .{ .detail = "active", .after = true },
        );

        _ = gobject.Object.signals.notify.connect(
            p.default_page_drop.as(gobject.Object),
            *Self,
            &onAutosaveNotify,
            self,
            .{ .detail = "selected" },
        );
        _ = gobject.Object.signals.notify.connect(
            p.language_drop.as(gobject.Object),
            *Self,
            &onAutosaveNotify,
            self,
            .{ .detail = "selected" },
        );
        _ = gobject.Object.signals.notify.connect(
            p.nav_mode_drop.as(gobject.Object),
            *Self,
            &onAutosaveNotify,
            self,
            .{ .detail = "selected", .after = true },
        );
        _ = gobject.Object.signals.notify.connect(
            p.theme_mode_drop.as(gobject.Object),
            *Self,
            &onAutosaveNotify,
            self,
            .{ .detail = "selected", .after = true },
        );
        _ = gobject.Object.signals.notify.connect(
            p.theme_variant_drop.as(gobject.Object),
            *Self,
            &onAutosaveNotify,
            self,
            .{ .detail = "selected", .after = true },
        );

        const day_checks = .{
            p.day_sun_check,
            p.day_mon_check,
            p.day_tue_check,
            p.day_wed_check,
            p.day_thu_check,
            p.day_fri_check,
            p.day_sat_check,
        };
        inline for (day_checks) |c| {
            _ = gtk.CheckButton.signals.toggled.connect(c, *Self, &onAutosaveToggled, self, .{});
        }

        const spins = .{ p.tray_interval_spin, p.update_hour_spin, p.update_minute_spin };
        inline for (spins) |s| {
            _ = gtk.SpinButton.signals.value_changed.connect(s, *Self, &onAutosaveValueChanged, self, .{});
        }

        support.connectLifecycle(Self, self);

        const toast = Toast.new();
        gtk.Overlay.addOverlay(p.page_overlay, toast.as(gtk.Widget));
        p.toast = toast;
    }

    pub fn onMap(self: *Self) void {
        const p = self.priv();
        if (p.loaded) return;
        p.loaded = true;

        const version = std.fmt.allocPrintSentinel(std.heap.c_allocator, "v{f}", .{features.version}, 0) catch |err| {
            std.log.err("Could not display the Shelly version. {0s}\n\nTechnical details: {1s}", .{ diagnostics.cause(err), @errorName(err) });
            return;
        };
        defer std.heap.c_allocator.free(version);
        gtk.Button.setLabel(p.changelog_button, version);
        // The accessible name starts with the visible text, so voice control
        // can activate the button by saying the version.
        var name_buf: [256]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "{s}, {s}", .{ version, translations._("View Changelog") }) catch version;
        a11y.setName(p.changelog_button.as(gtk.Widget), name);

        const svc = obtainConfigService() catch |err| {
            std.log.warn("Could not open the settings service. {0s}\n\nTechnical details: {1s}", .{ diagnostics.cause(err), @errorName(err) });
            return;
        };
        const cfg = svc.get() catch |err| {
            std.log.warn("Could not load settings from the configured file. {0s}\n\nTechnical details: {1s}", .{ diagnostics.cause(err), @errorName(err) });
            return;
        };

        p.save_guard = true;
        defer p.save_guard = false;

        populatePageDropdown(p, cfg);
        applyConfig(p, cfg);
        updateGitHubTokenStatus(p);

        applyScheduleVisibility(p);
        applyTrayVisibility(p);
        applyThemeVariantVisibility(p);
    }

    pub fn onUnmap(self: *Self) void {
        const p = self.priv();
        if (p.save_source != 0) {
            _ = glib.Source.remove(p.save_source);
            p.save_source = 0;
        }
    }

    fn onSaveClicked(_: *gtk.Button, self: *Self) callconv(.c) void {
        self.save() catch |err| {
            std.log.err("Could not save settings to the configured file. {0s} Your latest changes were not saved.\n\nTechnical details: {1s}", .{ diagnostics.cause(err), @errorName(err) });
            self.priv().toast.show(.@"error", translations._("Could not save settings to the configured file. Your latest changes were not saved."));
            return;
        };
        self.priv().toast.show(.success, translations._("Settings saved"));
    }

    fn onSaveGitHubToken(_: *gtk.Button, self: *Self) callconv(.c) void {
        const p = self.priv();
        const token = std.mem.span(gtk.Editable.getText(p.github_token_entry.as(gtk.Editable)));
        if (token.len == 0) {
            p.toast.show(.@"error", translations._("Enter a GitHub token before saving"));
            return;
        }

        github_token_store.store(token) catch |err| {
            std.log.err("Could not save the GitHub token to the system keyring. Technical details: {s}", .{@errorName(err)});
            p.toast.show(.@"error", translations._("Could not save the GitHub token to the system keyring"));
            return;
        };
        if (!runtime.github_token_from_environment) {
            runtime.environ_map.put("GITHUB_TOKEN", token) catch |err| {
                std.log.err("The GitHub token was saved, but could not be made available to this Shelly session. Technical details: {s}", .{@errorName(err)});
                p.toast.show(.@"error", translations._("Token saved, but it will be available after restarting Shelly"));
                return;
            };
            runtime.github_token_from_secret_store = true;
        }
        runtime.github_token_store_load_failed = false;

        gtk.Editable.setText(p.github_token_entry.as(gtk.Editable), "");
        updateGitHubTokenStatus(p);
        p.toast.show(.success, translations._("GitHub token saved securely"));
    }

    fn onClearGitHubToken(_: *gtk.Button, self: *Self) callconv(.c) void {
        const p = self.priv();
        github_token_store.clear() catch |err| {
            std.log.err("Could not remove the GitHub token from the system keyring. Technical details: {s}", .{@errorName(err)});
            p.toast.show(.@"error", translations._("Could not remove the GitHub token from the system keyring"));
            return;
        };

        if (!runtime.github_token_from_environment) {
            _ = runtime.environ_map.swapRemove("GITHUB_TOKEN");
            runtime.github_token_from_secret_store = false;
        }
        runtime.github_token_store_load_failed = false;
        updateGitHubTokenStatus(p);
        p.toast.show(.success, translations._("Saved GitHub token removed"));
    }

    fn applyIconsToggle(previous: bool, current: bool) void {
        if (previous == current or !features.builtWithBackgroundServices) return;
        icon_fetcher.downloadIconsInBackground(std.heap.c_allocator, runtime.io, current);
    }

    fn save(self: *Self) !void {
        const p = self.priv();
        const svc = obtainConfigService() catch return;
        const cfg = svc.get() catch return;

        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena.deinit();

        var updated = cfg.*;
        collectIntoConfig(p, arena.allocator(), &updated);
        const icons_enabled_before = cfg.ShellyIconsEnabled;
        const terminal_warning = terminalNeedsWarning(cfg.TerminalForUpdate, updated.TerminalForUpdate);
        try svc.set(updated);
        try svc.save();
        applyIconsToggle(icons_enabled_before, updated.ShellyIconsEnabled);
        if (terminal_warning) {
            p.toast.show(.info, translations._(terminal_missing_warning));
        }

        const lang_value = language_entries[gtk.DropDown.getSelected(p.language_drop)].value;
        _ = translations.initWithLocale(lang_value);

        applyScheduleVisibility(p);
        applyTrayVisibility(p);
        applyThemeVariantVisibility(p);

        if (support.getWindow(ShellyWindow, self)) |win| {
            win.applyConfig();
            win.applyDefaultPage();
        }
    }

    fn autosave(self: *Self) void {
        const p = self.priv();
        if (p.save_guard or !p.loaded) return;

        if (p.save_source != 0) {
            _ = glib.Source.remove(p.save_source);
            p.save_source = 0;
        }

        const svc = obtainConfigService() catch return;
        const cfg = svc.get() catch return;

        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena.deinit();

        var updated = cfg.*;
        collectIntoConfig(p, arena.allocator(), &updated);
        const icons_enabled_before = cfg.ShellyIconsEnabled;
        const terminal_warning = terminalNeedsWarning(cfg.TerminalForUpdate, updated.TerminalForUpdate);

        const page_drop_stale =
            updated.RecommendedEnabled != cfg.RecommendedEnabled or
            updated.AurEnabled != cfg.AurEnabled or
            updated.FlatPackEnabled != cfg.FlatPackEnabled or
            updated.AppImageEnabled != cfg.AppImageEnabled or
            updated.FirmwareEnabled != cfg.FirmwareEnabled or
            updated.ShellySearchEnabled != cfg.ShellySearchEnabled or
            !std.mem.eql(u8, updated.Culture, cfg.Culture);

        svc.set(updated) catch {
            p.toast.show(.@"error", translations._("Could not save settings to the configured file. Your latest changes were not saved."));
            return;
        };
        svc.save() catch {
            p.toast.show(.@"error", translations._("Could not save settings to the configured file. Your latest changes were not saved."));
            return;
        };
        applyIconsToggle(icons_enabled_before, updated.ShellyIconsEnabled);
        if (terminal_warning) {
            p.toast.show(.info, translations._(terminal_missing_warning));
        }

        const lang_value = language_entries[gtk.DropDown.getSelected(p.language_drop)].value;
        _ = translations.initWithLocale(lang_value);

        p.save_guard = true;
        defer p.save_guard = false;

        if (page_drop_stale) {
            populatePageDropdown(p, &updated);
        }

        if (support.getWindow(ShellyWindow, self)) |win| {
            win.applyConfig();
        }
    }

    fn scheduleAutosave(self: *Self) void {
        const p = self.priv();
        if (p.save_guard or !p.loaded) return;
        if (p.save_source != 0) return;
        p.save_source = glib.timeoutAdd(300, &onAutosaveTimeout, self);
    }

    fn onAutosaveTimeout(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.priv().save_source = 0;
        self.autosave();
        return 0;
    }

    fn onAutosaveNotify(_: *gobject.Object, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
        self.autosave();
    }

    fn onFlatpakNotify(_: *gobject.Object, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
        self.onSupportNotify(.flatpak);
    }

    fn onAppImageNotify(_: *gobject.Object, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
        self.onSupportNotify(.appimage);
    }

    fn onFwupdNotify(_: *gobject.Object, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
        self.onSupportNotify(.fwupd);
    }

    fn onSupportNotify(self: *Self, feature: SupportFeature) void {
        const p = self.priv();
        if (p.save_guard or !p.loaded or p.support_install_pending != null) return;

        if (!getSwitch(supportSwitch(p, feature))) {
            self.autosave();
            return;
        }

        const svc = obtainConfigService() catch {
            self.restoreSupportSwitch(feature, false);
            return;
        };
        const cfg = svc.get() catch {
            self.restoreSupportSwitch(feature, false);
            return;
        };
        if (supportEnabled(cfg, feature)) return;

        const win = support.getWindow(ShellyWindow, self) orelse {
            self.restoreSupportSwitch(feature, false);
            return;
        };

        const selected = supportDependencies(feature);
        var package_buffer: [2][]const u8 = undefined;
        const packages = support_packages.missingPackages(
            std.heap.c_allocator,
            runtime.io,
            selected,
            &package_buffer,
        );

        p.support_install_pending = feature;
        p.support_install_stage = .dependencies;

        if (packages.len == 0) {
            onSupportInstallComplete(self, true);
            return;
        }

        const argv = ShellyCommands.install(std.heap.c_allocator, packages) catch {
            p.support_install_pending = null;
            self.restoreSupportSwitch(feature, false);
            p.toast.show(.@"error", supportStartFailureMessage(feature));
            return;
        };
        defer std.heap.c_allocator.free(argv);

        win.startTransaction(.{
            .title = supportInstallTitle(feature),
            .argv = argv,
            .packages = packages,
            .privileged = true,
            .on_complete = &onSupportInstallComplete,
            .ctx = self,
        });
    }

    fn onSupportInstallComplete(ctx: *anyopaque, success: bool) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        const p = self.priv();
        const feature = p.support_install_pending orelse return;

        switch (p.support_install_stage) {
            .dependencies => {
                if (!success) return self.finishSupportInstall(feature, false);
                if (feature == .flatpak) {
                    p.support_install_stage = .backend_standard;
                    _ = glib.idleAdd(&startSupportBackendIdle, self);
                    return;
                }
            },
            .backend_standard => {
                if (!success) {
                    p.support_install_stage = .backend_aur;
                    _ = glib.idleAdd(&startSupportBackendIdle, self);
                    return;
                }
            },
            .backend_aur => if (!success) return self.finishSupportInstall(feature, false),
        }

        self.finishSupportInstall(feature, true);
    }

    fn startSupportBackendIdle(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Self = @ptrCast(@alignCast(data.?));
        self.startSupportBackend();
        return 0;
    }

    fn startSupportBackend(self: *Self) void {
        const p = self.priv();
        const feature = p.support_install_pending orelse return;
        const packages = &.{support_packages.flatpakBackendPackage()};

        var backend_buffer: [1][]const u8 = undefined;
        const missing = support_packages.missingPackages(std.heap.c_allocator, runtime.io, packages, &backend_buffer);
        if (missing.len == 0) {
            onSupportInstallComplete(self, true);
            return;
        }

        const argv = switch (p.support_install_stage) {
            .backend_standard => ShellyCommands.install(std.heap.c_allocator, packages),
            .backend_aur => ShellyCommands.install_aur(std.heap.c_allocator, packages),
            .dependencies => unreachable,
        } catch {
            p.support_install_pending = null;
            self.restoreSupportSwitch(feature, false);
            p.toast.show(.@"error", supportStartFailureMessage(feature));
            return;
        };
        defer std.heap.c_allocator.free(argv);

        const win = support.getWindow(ShellyWindow, self) orelse {
            self.finishSupportInstall(feature, false);
            return;
        };
        win.startTransaction(.{
            .title = supportInstallTitle(feature),
            .argv = argv,
            .packages = packages,
            .privileged = true,
            .on_complete = &onSupportInstallComplete,
            .ctx = self,
        });
    }

    fn finishSupportInstall(self: *Self, feature: SupportFeature, success: bool) void {
        const p = self.priv();
        p.support_install_pending = null;

        if (!success) {
            self.restoreSupportSwitch(feature, false);
            p.toast.show(.@"error", supportFailureMessage(feature));
            return;
        }

        const save_result = switch (feature) {
            .flatpak => persistFeatureEnabled(.FlatPackEnabled, true),
            .appimage => persistFeatureEnabled(.AppImageEnabled, true),
            .fwupd => persistFeatureEnabled(.FirmwareEnabled, true),
        };
        save_result catch {
            self.restoreSupportSwitch(feature, false);
            p.toast.show(.@"error", translations._("Could not save settings to the configured file. Your latest changes were not saved."));
            return;
        };

        const svc = obtainConfigService() catch return;
        const cfg = svc.get() catch return;

        p.save_guard = true;
        defer p.save_guard = false;

        populatePageDropdown(p, cfg);

        if (support.getWindow(ShellyWindow, self)) |win| {
            win.applyConfig();
        }

        p.toast.show(.success, supportSuccessMessage(feature));
    }

    fn restoreSupportSwitch(self: *Self, feature: SupportFeature, enabled: bool) void {
        const p = self.priv();
        p.save_guard = true;
        defer p.save_guard = false;
        setSwitch(supportSwitch(p, feature), enabled);
    }

    fn supportSwitch(p: *Private, feature: SupportFeature) *gtk.Switch {
        return switch (feature) {
            .flatpak => p.flatpak_switch,
            .appimage => p.appimage_switch,
            .fwupd => p.fwupd_switch,
        };
    }

    fn supportEnabled(cfg: *const ShellyConfig, feature: SupportFeature) bool {
        return switch (feature) {
            .flatpak => cfg.FlatPackEnabled,
            .appimage => cfg.AppImageEnabled,
            .fwupd => cfg.FirmwareEnabled,
        };
    }

    fn supportDependencies(feature: SupportFeature) []const []const u8 {
        return support_packages.dependenciesForFeature(feature);
    }

    fn supportInstallTitle(feature: SupportFeature) [:0]const u8 {
        return switch (feature) {
            .flatpak => translations._("Installing Flatpak support"),
            .appimage => translations._("Installing AppImage support"),
            .fwupd => translations._("Installing Firmware support"),
        };
    }

    fn supportStartFailureMessage(feature: SupportFeature) [:0]const u8 {
        return switch (feature) {
            .flatpak => translations._("Could not start installing Flatpak support."),
            .appimage => translations._("Could not start installing AppImage support."),
            .fwupd => translations._("Could not start installing Firmware support."),
        };
    }

    fn supportFailureMessage(feature: SupportFeature) [:0]const u8 {
        return switch (feature) {
            .flatpak => translations._("Could not install Flatpak support."),
            .appimage => translations._("Could not install AppImage support."),
            .fwupd => translations._("Could not install Firmware support."),
        };
    }

    fn supportSuccessMessage(feature: SupportFeature) [:0]const u8 {
        return switch (feature) {
            .flatpak => translations._("Flatpak support enabled"),
            .appimage => translations._("AppImage support enabled"),
            .fwupd => translations._("Firmware support enabled"),
        };
    }

    fn onAutosaveToggled(_: *gtk.CheckButton, self: *Self) callconv(.c) void {
        self.autosave();
    }

    fn onAutosaveValueChanged(_: *gtk.SpinButton, self: *Self) callconv(.c) void {
        self.scheduleAutosave();
    }

    fn showChangelog(self: *Self) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena.deinit();
        const arena_alloc = arena.allocator();

        var threaded: std.Io.Threaded = .init(arena_alloc, .{});
        defer threaded.deinit();

        var http_client: std.http.Client = .{ .allocator = arena_alloc, .io = threaded.io() };
        defer http_client.deinit();

        const url = "https://api.github.com/repos/Seafoam-Labs/Shelly-ALPM/releases";
        var body: std.Io.Writer.Allocating = .init(arena_alloc);
        defer body.deinit();

        const fetch_result = http_client.fetch(.{
            .location = .{ .url = url },
            .response_writer = &body.writer,
        }) catch |err| {
            std.log.warn("Could not download the release notes. {0s}\n\nTechnical details: {1s}", .{ diagnostics.cause(err), @errorName(err) });
            return err;
        };
        if (fetch_result.status != .ok) {
            std.log.warn("Could not download the release notes: the server returned HTTP {0d}.", .{@backingInt(fetch_result.status)});
            return error.HttpRequestFailed;
        }

        const Release = struct {
            tag_name: []const u8 = "",
            body: []const u8 = "",
            published_at: []const u8 = "",
        };
        const parsed = std.json.parseFromSlice(
            []const Release,
            arena_alloc,
            body.written(),
            .{ .ignore_unknown_fields = true, .allocate = .alloc_always },
        ) catch |err| {
            std.log.warn("Could not read the release notes because the server response is invalid. {0s}\n\nTechnical details: {1s}", .{ diagnostics.cause(err), @errorName(err) });
            return err;
        };
        defer parsed.deinit();
        const releases = parsed.value;

        if (releases.len == 0) {
            self.priv().toast.show(.info, translations._("No changelog entries found"));
            return;
        }

        const c = std.heap.c_allocator;
        var entries: std.ArrayListUnmanaged(HistoryEntry) = .empty;
        defer {
            for (entries.items) |e| {
                c.free(e.version);
                c.free(e.date);
                c.free(e.note);
            }
            entries.deinit(c);
        }

        for (releases) |release| {
            const version = c.dupeSentinel(u8, release.tag_name, 0) catch continue;
            const date = datetime.extractDate(c, release.published_at) catch {
                c.free(version);
                continue;
            };
            const note = c.dupeSentinel(u8, if (release.body.len > 0) release.body else translations._("No details for this release"), 0) catch {
                c.free(version);
                c.free(date);
                continue;
            };
            entries.append(c, .{ .version = version, .date = date, .note = note }) catch {
                c.free(version);
                c.free(date);
                c.free(note);
                continue;
            };
        }

        if (entries.items.len == 0) {
            self.priv().toast.show(.@"error", translations._("Could not load the release notes."));
            return;
        }

        const owned = entries.toOwnedSlice(c) catch return;
        const dlg = VersionHistoryDialog.new(translations._("Changelog"), translations._("Shelly"), owned, &onCloseChangelog, self);

        if (support.getWindow(ShellyWindow, self)) |win| {
            win.showLockout(dlg.as(gtk.Widget));
        }
    }

    fn onChangelogClicked(_: *gtk.Button, self: *Self) callconv(.c) void {
        self.showChangelog() catch |err| {
            std.log.err("Could not load the release notes. {0s}\n\nTechnical details: {1s}", .{ diagnostics.cause(err), @errorName(err) });
            self.priv().toast.show(.@"error", translations._("Could not load the release notes."));
        };
    }

    fn onCloseChangelog(ctx: ?*anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx.?));
        if (support.getWindow(ShellyWindow, self)) |win| win.hideLockout();
    }

    fn onPickTrayIcon(_: *gtk.Button, self: *Self) callconv(.c) void {
        const dialog = gtk.FileDialog.new();
        gtk.FileDialog.setTitle(dialog, translations._("Select Tray Icon"));

        const root = gtk.Widget.getRoot(self.as(gtk.Widget));
        const parent: ?*gtk.Window = if (root) |r| gobject.ext.cast(gtk.Window, r) else null;

        gtk.FileDialog.open(
            dialog,
            parent,
            null,
            &onTrayIconSelected,
            self,
        );
    }

    fn onTrayIconSelected(
        source_object: ?*gobject.Object,
        result: *gio.AsyncResult,
        user_data: ?*anyopaque,
    ) callconv(.c) void {
        const dialog: *gtk.FileDialog = @ptrCast(@alignCast(source_object.?));
        defer gobject.Object.unref(gobject.ext.as(gobject.Object, dialog));

        var err: ?*glib.Error = null;
        const file = gtk.FileDialog.openFinish(dialog, result, &err);
        if (err) |e| {
            if (e.f_code != @backingInt(gio.IOErrorEnum.cancelled)) {
                std.log.warn("Could not select an icon file. {0f}", .{diagnostics.safe(e.f_message orelse "")});
            }
            glib.Error.free(e);
            return;
        }

        const f = file orelse return;
        defer gobject.Object.unref(gobject.ext.as(gobject.Object, f));

        const path_cstr = gio.File.getPath(f) orelse return;
        defer glib.free(path_cstr);
        const path_slice = std.mem.span(path_cstr);

        const self: *Self = @ptrCast(@alignCast(user_data.?));
        const p = self.priv();
        gtk.Button.setLabel(p.tray_icon_button, path_cstr);

        updateConfigField(.TrayIconPath, path_slice);
    }

    fn onClearTrayIcon(_: *gtk.Button, self: *Self) callconv(.c) void {
        const p = self.priv();
        gtk.Button.setLabel(p.tray_icon_button, translations._("Select Icon"));

        updateConfigField(.TrayIconPath, "");
    }

    fn onPickTrayUpdatesIcon(_: *gtk.Button, self: *Self) callconv(.c) void {
        const dialog = gtk.FileDialog.new();
        gtk.FileDialog.setTitle(dialog, translations._("Select Tray Updates Icon"));

        const root = gtk.Widget.getRoot(self.as(gtk.Widget));
        const parent: ?*gtk.Window = if (root) |r| gobject.ext.cast(gtk.Window, r) else null;

        gtk.FileDialog.open(
            dialog,
            parent,
            null,
            &onTrayUpdatesIconSelected,
            self,
        );
    }

    fn onTrayUpdatesIconSelected(
        source_object: ?*gobject.Object,
        result: *gio.AsyncResult,
        user_data: ?*anyopaque,
    ) callconv(.c) void {
        const dialog: *gtk.FileDialog = @ptrCast(@alignCast(source_object.?));
        defer gobject.Object.unref(gobject.ext.as(gobject.Object, dialog));

        var err: ?*glib.Error = null;
        const file = gtk.FileDialog.openFinish(dialog, result, &err);
        if (err) |e| {
            if (e.f_code != @backingInt(gio.IOErrorEnum.cancelled)) {
                std.log.warn("Could not select an icon file. {0f}", .{diagnostics.safe(e.f_message orelse "")});
            }
            glib.Error.free(e);
            return;
        }

        const f = file orelse return;
        defer gobject.Object.unref(gobject.ext.as(gobject.Object, f));

        const path_cstr = gio.File.getPath(f) orelse return;
        defer glib.free(path_cstr);
        const path_slice = std.mem.span(path_cstr);

        const self: *Self = @ptrCast(@alignCast(user_data.?));
        const p = self.priv();
        gtk.Button.setLabel(p.tray_updates_icon_button, path_cstr);

        updateConfigField(.TrayUpdatesIconPath, path_slice);
    }

    fn onClearTrayUpdatesIcon(_: *gtk.Button, self: *Self) callconv(.c) void {
        const p = self.priv();
        gtk.Button.setLabel(p.tray_updates_icon_button, translations._("Select Icon"));

        updateConfigField(.TrayUpdatesIconPath, "");
    }

    fn onPickAppImageInstallPath(_: *gtk.Button, self: *Self) callconv(.c) void {
        const dialog = gtk.FileDialog.new();
        gtk.FileDialog.setTitle(dialog, translations._("Select AppImage Install Directory"));

        const root = gtk.Widget.getRoot(self.as(gtk.Widget));
        const parent: ?*gtk.Window = if (root) |r| gobject.ext.cast(gtk.Window, r) else null;

        gtk.FileDialog.selectFolder(
            dialog,
            parent,
            null,
            &onAppImageFolderSelected,
            self,
        );
    }

    fn onAppImageFolderSelected(
        source_object: ?*gobject.Object,
        result: *gio.AsyncResult,
        user_data: ?*anyopaque,
    ) callconv(.c) void {
        const dialog: *gtk.FileDialog = @ptrCast(@alignCast(source_object.?));
        defer gobject.Object.unref(gobject.ext.as(gobject.Object, dialog));

        var err: ?*glib.Error = null;
        const file = gtk.FileDialog.selectFolderFinish(dialog, result, &err);
        if (err) |e| {
            if (e.f_code != @backingInt(gio.IOErrorEnum.cancelled)) {
                std.log.warn("Could not select the AppImage installation directory. {0f}", .{diagnostics.safe(e.f_message orelse "")});
            }
            glib.Error.free(e);
            return;
        }

        const f = file orelse return;
        defer gobject.Object.unref(gobject.ext.as(gobject.Object, f));

        const path_cstr = gio.File.getPath(f) orelse return;
        defer glib.free(path_cstr);
        const path_slice = std.mem.span(path_cstr);

        const self: *Self = @ptrCast(@alignCast(user_data.?));
        const p = self.priv();
        gtk.Button.setLabel(p.appimage_install_path_button, path_cstr);

        self.saveAppImageInstallPath(path_slice);
    }

    fn saveAppImageInstallPath(self: *Self, path: []const u8) void {
        const p = self.priv();
        var resolver = CliConfigResolver.init(std.heap.c_allocator, runtime.io, runtime.environ_map) catch {
            p.toast.show(.@"error", translations._("Could not save settings to the configured file. Your latest changes were not saved."));
            return;
        };
        defer resolver.deinit();

        resolver.writeAppImageInstallPath(path) catch |err| {
            std.log.err("Could not save the configured AppImage installation directory. {0s}\n\nTechnical details: {1s}", .{ diagnostics.cause(err), @errorName(err) });
            p.toast.show(.@"error", translations._("Could not save settings to the configured file. Your latest changes were not saved."));
        };
    }

    fn onScheduleNotify(_: *gobject.Object, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
        applyScheduleVisibility(self.priv());
        self.autosave();
    }

    fn onUseUiNotify(_: *gobject.Object, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
        const p = self.priv();
        // The update terminal only matters when the tray runs updates in a
        // terminal rather than in the UI.
        applyScheduleVisibility(p);
        const active = gtk.Switch.getActive(p.use_ui) != 0;
        updateConfigField(.UseUiForUpdate, active);
    }

    fn onTerminalDropSelected(_: *gobject.Object, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
        applyTerminalEntryVisibility(self.priv());
        self.autosave();
    }

    fn onTerminalEntryText(_: *gobject.Object, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
        self.scheduleAutosave();
    }

    fn onTrayNotify(_: *gobject.Object, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
        const p = self.priv();

        applyTrayVisibility(p);
        applyScheduleVisibility(p);

        const active = gtk.Switch.getActive(p.tray_switch) != 0;

        const svc = obtainConfigService() catch return;
        const cfg = svc.get() catch return;

        if (cfg.TrayEnabled == active) return;

        if (active) {
            tray_service.start(runtime.io, std.heap.c_allocator);
            updateConfigField(.TrayEnabled, active);
            p.toast.show(.success, translations._("Tray enabled"));
        } else {
            const stopped = tray_service.end(runtime.io, std.heap.c_allocator);
            updateConfigField(.TrayEnabled, active);

            systemd_tray.removeService(std.heap.c_allocator, runtime.io) catch |err| {
                std.log.err("Could not disable the tray autostart service. {0s}\n\nTechnical details: {1s}", .{ diagnostics.cause(err), @errorName(err) });
                p.toast.show(.@"error", translations._("The tray is disabled, but its autostart service could not be removed. It may start again at the next login."));
                return;
            };

            p.toast.show(if (stopped) .success else .info, translations._("Tray disabled"));

            gtk.Switch.setActive(p.tray_auto_switch, 0);
            updateConfigField(.TrayAutoStart, active);
        }
    }

    fn onTrayAutoNotify(_: *gobject.Object, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
        const p = self.priv();
        const active = gtk.Switch.getActive(p.tray_auto_switch) != 0;

        const svc = obtainConfigService() catch return;
        const cfg = svc.get() catch return;

        if (cfg.TrayAutoStart == active) return;

        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena.deinit();
        var threaded: std.Io.Threaded = .init(arena.allocator(), .{});
        defer threaded.deinit();

        if (active) {
            systemd_tray.addService(arena.allocator(), threaded.io()) catch |err| {
                std.log.err("Could not enable the tray autostart service. {0s}\n\nTechnical details: {1s}", .{ diagnostics.cause(err), @errorName(err) });
                gtk.Switch.setActive(p.tray_auto_switch, 0);
                p.toast.show(.@"error", translations._("Could not enable the tray autostart service."));
                return;
            };
            p.toast.show(.success, translations._("Systemd startup service added."));
        } else {
            systemd_tray.removeService(arena.allocator(), threaded.io()) catch |err| {
                std.log.err("Could not disable the tray autostart service. {0s}\n\nTechnical details: {1s}", .{ diagnostics.cause(err), @errorName(err) });
                gtk.Switch.setActive(p.tray_auto_switch, 1);
                p.toast.show(.@"error", translations._("Could not disable the tray autostart service."));
                return;
            };
            p.toast.show(.success, translations._("Systemd startup service removed."));
        }

        updateConfigField(.TrayAutoStart, active);
    }

    fn onAurNotify(_: *gobject.Object, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
        const p = self.priv();
        const active = gtk.Switch.getActive(p.aur_switch) != 0;
        if (!active) return;

        const svc = obtainConfigService() catch return;
        const cfg = svc.get() catch return;

        if (cfg.AurEnabled) return;
        if (cfg.AurWarningConfirmed) return;

        gtk.Switch.setActive(p.aur_switch, 0);

        const dialog = AurWarningDialog.new(&onAurConfirmationResponse, self);
        if (support.getWindow(ShellyWindow, self)) |win| {
            win.showLockout(dialog.as(gtk.Widget));
            dialog.focusCancel();
        }
    }

    fn onNavModeChanged(obj: *gobject.Object, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
        const dd: *gtk.DropDown = @ptrCast(@alignCast(obj));
        const idx = gtk.DropDown.getSelected(dd);
        if (idx >= nav_mode_entries.len) return;
        if (support.getWindow(ShellyWindow, self)) |win| {
            win.requestNav(nav_mode_entries[idx].value);
        }
    }

    fn onThemeModeChanged(obj: *gobject.Object, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
        const p = self.priv();
        const dd: *gtk.DropDown = @ptrCast(@alignCast(obj));
        const idx = gtk.DropDown.getSelected(dd);
        if (idx >= theme_mode_entries.len) return;
        applyThemeVariantVisibility(p);
        const vidx = gtk.DropDown.getSelected(p.theme_variant_drop);
        const variant = if (vidx < theme_variant_entries.len) theme_variant_entries[vidx].value else .follow_system;
        if (support.getWindow(ShellyWindow, self)) |win| {
            win.applyThemeNow(theme_mode_entries[idx].value, variant);
        }
    }

    fn onThemeVariantChanged(obj: *gobject.Object, _: *gobject.ParamSpec, self: *Self) callconv(.c) void {
        const p = self.priv();
        const dd: *gtk.DropDown = @ptrCast(@alignCast(obj));
        const idx = gtk.DropDown.getSelected(dd);
        if (idx >= theme_variant_entries.len) return;
        const midx = gtk.DropDown.getSelected(p.theme_mode_drop);
        const mode = if (midx < theme_mode_entries.len) theme_mode_entries[midx].value else .shelly;
        if (support.getWindow(ShellyWindow, self)) |win| {
            win.applyThemeNow(mode, theme_variant_entries[idx].value);
        }
    }

    fn onAurConfirmationResponse(ctx: ?*anyopaque, confirmed: bool) void {
        const self: *Self = @ptrCast(@alignCast(ctx.?));
        if (support.getWindow(ShellyWindow, self)) |win| win.hideLockout();
        if (!confirmed) return;

        updateConfigField(.AurWarningConfirmed, true);

        const p = self.priv();
        gtk.Switch.setActive(p.aur_switch, 1);
        p.toast.show(.success, translations._("AUR enabled"));
    }

    const template_children = .{
        .{ "page_overlay", @offsetOf(Private, "page_overlay") },
        .{ "settings_stack", @offsetOf(Private, "settings_stack") },

        // General
        .{ "aur_switch", @offsetOf(Private, "aur_switch") },
        .{ "aur_row_label", @offsetOf(Private, "aur_row_label") },
        .{ "aur_row_subtitle", @offsetOf(Private, "aur_row_subtitle") },
        .{ "aur_row_icon", @offsetOf(Private, "aur_row_icon") },
        .{ "language_drop", @offsetOf(Private, "language_drop") },
        .{ "flatpak_switch", @offsetOf(Private, "flatpak_switch") },
        .{ "recommended_switch", @offsetOf(Private, "recommended_switch") },
        .{ "appimage_switch", @offsetOf(Private, "appimage_switch") },
        .{ "fwupd_switch", @offsetOf(Private, "fwupd_switch") },
        .{ "tray_switch", @offsetOf(Private, "tray_switch") },
        .{ "tray_auto_switch", @offsetOf(Private, "tray_auto_switch") },
        .{ "tray_auto_switch_box", @offsetOf(Private, "tray_auto_switch_box") },
        .{ "daily_schedule", @offsetOf(Private, "daily_schedule") },
        .{ "weekly_schedule_switch_box", @offsetOf(Private, "weekly_schedule_switch_box") },
        .{ "tray_cron_switch", @offsetOf(Private, "tray_cron_switch") },
        .{ "tray_cron_box", @offsetOf(Private, "tray_cron_box") },
        .{ "use_ui", @offsetOf(Private, "use_ui") },
        .{ "use_ui_switch_box", @offsetOf(Private, "use_ui_switch_box") },
        .{ "terminal_update_box", @offsetOf(Private, "terminal_update_box") },
        .{ "terminal_update_drop", @offsetOf(Private, "terminal_update_drop") },
        .{ "terminal_update_entry", @offsetOf(Private, "terminal_update_entry") },
        .{ "tray_interval_box", @offsetOf(Private, "tray_interval_box") },
        .{ "tray_interval_spin", @offsetOf(Private, "tray_interval_spin") },
        .{ "weekly_schedule_box", @offsetOf(Private, "weekly_schedule_box") },
        .{ "day_sun_check", @offsetOf(Private, "day_sun_check") },
        .{ "day_mon_check", @offsetOf(Private, "day_mon_check") },
        .{ "day_tue_check", @offsetOf(Private, "day_tue_check") },
        .{ "day_wed_check", @offsetOf(Private, "day_wed_check") },
        .{ "day_thu_check", @offsetOf(Private, "day_thu_check") },
        .{ "day_fri_check", @offsetOf(Private, "day_fri_check") },
        .{ "day_sat_check", @offsetOf(Private, "day_sat_check") },
        .{ "update_hour_spin", @offsetOf(Private, "update_hour_spin") },
        .{ "update_minute_spin", @offsetOf(Private, "update_minute_spin") },

        // Look & Feel
        .{ "shelly_icons_switch", @offsetOf(Private, "shelly_icons_switch") },
        .{ "symbolic_tray_box", @offsetOf(Private, "symbolic_tray_box") },
        .{ "symbolic_tray_switch", @offsetOf(Private, "symbolic_tray_switch") },
        .{ "tray_icon_button", @offsetOf(Private, "tray_icon_button") },
        .{ "tray_icon_clear_button", @offsetOf(Private, "tray_icon_clear_button") },
        .{ "tray_updates_icon_button", @offsetOf(Private, "tray_updates_icon_button") },
        .{ "tray_updates_icon_clear_button", @offsetOf(Private, "tray_updates_icon_clear_button") },
        .{ "default_page_box", @offsetOf(Private, "default_page_box") },
        .{ "default_page_drop", @offsetOf(Private, "default_page_drop") },
        .{ "nav_mode_drop", @offsetOf(Private, "nav_mode_drop") },
        .{ "theme_mode_drop", @offsetOf(Private, "theme_mode_drop") },
        .{ "theme_variant_drop", @offsetOf(Private, "theme_variant_drop") },
        .{ "system_titlebar_switch", @offsetOf(Private, "system_titlebar_switch") },
        .{ "rounded_corners_switch", @offsetOf(Private, "rounded_corners_switch") },

        // Advanced
        .{ "remove_cache_switch", @offsetOf(Private, "remove_cache_switch") },
        .{ "no_confirm_switch", @offsetOf(Private, "no_confirm_switch") },
        .{ "shelly_search_switch", @offsetOf(Private, "shelly_search_switch") },
        .{ "atoll_aur_switch", @offsetOf(Private, "atoll_aur_switch") },
        .{ "appimage_upgrade_all_recheck_switch", @offsetOf(Private, "appimage_upgrade_all_recheck_switch") },
        .{ "appimage_install_path_box", @offsetOf(Private, "appimage_install_path_box") },
        .{ "appimage_install_path_button", @offsetOf(Private, "appimage_install_path_button") },
        .{ "github_token_box", @offsetOf(Private, "github_token_box") },
        .{ "github_token_entry", @offsetOf(Private, "github_token_entry") },
        .{ "github_token_status", @offsetOf(Private, "github_token_status") },
        .{ "github_token_save_button", @offsetOf(Private, "github_token_save_button") },
        .{ "github_token_clear_button", @offsetOf(Private, "github_token_clear_button") },

        // Bottom action bar
        .{ "save_button", @offsetOf(Private, "save_button") },
        .{ "changelog_button", @offsetOf(Private, "changelog_button") },
        .{ "corner_box", @offsetOf(Private, "corner_box") },
    };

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
        }

        pub fn as(class: *Class, comptime T: type) *T {
            return gobject.ext.as(T, class);
        }
    };
};

const DefaultPageEntry = struct {
    label: [:0]const u8,
    value: ShellyTabs,
};

const PageFilter = struct {
    recommended: bool = false,
    aur: bool = false,
    flatpak: bool = false,
    app_image: bool = false,
    shelly_search: bool = false,
    firmware: bool = false,

    fn fromConfig(cfg: *const ShellyConfig) PageFilter {
        return .{
            .recommended = cfg.RecommendedEnabled,
            .aur = cfg.AurEnabled,
            .flatpak = cfg.FlatPackEnabled,
            .app_image = cfg.AppImageEnabled,
            .shelly_search = cfg.ShellySearchEnabled,
            .firmware = cfg.FirmwareEnabled,
        };
    }
};

const default_page_entries = [_]DefaultPageEntry{
    .{ .label = "Recommended", .value = .recommend },
    .{ .label = "Packages", .value = .packages },
    .{ .label = "AUR", .value = .aur },
    .{ .label = "Flatpak", .value = .flatpak },
    .{ .label = "AppImage", .value = .app_image },
    .{ .label = "Shelly Search", .value = .shelly_search },
    .{ .label = "Update", .value = .update },
    .{ .label = "Firmware", .value = .firmware },
};

const NavModeEntry = struct {
    label: [:0]const u8,
    value: NavMode,
};

const nav_mode_entries = [_]NavModeEntry{
    .{ .label = "Sidebar", .value = .sidebar },
    .{ .label = "Topbar", .value = .topbar },
};

const ThemeModeEntry = struct {
    label: [:0]const u8,
    value: ThemeMode,
};

const theme_mode_entries = [_]ThemeModeEntry{
    .{ .label = "Shelly", .value = .shelly },
    .{ .label = "System colors", .value = .system },
};

const ThemeVariantEntry = struct {
    label: [:0]const u8,
    value: ThemeVariant,
};

const theme_variant_entries = [_]ThemeVariantEntry{
    .{ .label = "Follow system", .value = .follow_system },
    .{ .label = "Dark", .value = .dark },
    .{ .label = "Light", .value = .light },
};

/// Terminal emulators offered in Settings. Keep in sync with
/// `terminal_candidates` in Shelly.Notifications.Zig/src/services/app_runner.zig.
const known_terminals = [_][:0]const u8{
    "alacritty",  "rio",   "ghostty",        "kitty",
    "konsole",    "kgx",   "gnome-terminal", "xfce4-terminal",
    "lxterminal", "xterm", "st",             "foot",
    "terminator",
};

/// The update-terminal dropdown layout: default first, then the known
/// terminals, then a custom entry that stores any binary name or path.
const terminal_default_index: c_uint = 0;
const terminal_custom_index: c_uint = known_terminals.len + 1;

fn knownTerminalIndex(value: []const u8) ?c_uint {
    for (known_terminals, 0..) |term, i| {
        if (std.mem.eql(u8, value, term)) return @intCast(i + 1);
    }
    return null;
}

/// Mirrors `isCommandAvailable` in Shelly.Notifications.Zig app_runner.zig so
/// Settings can warn about a terminal that could never be launched; the tray
/// still checks again at update time and falls back.
fn terminalCommandAvailable(command: []const u8) bool {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.isAbsolute(command)) {
        cwd.access(runtime.io, command, .{ .execute = true }) catch return false;
        return true;
    }
    const path_env = runtime.environ_map.get("PATH") orelse "/usr/bin:/bin";
    var it = std.mem.tokenizeScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const full = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, command }) catch continue;
        cwd.access(runtime.io, full, .{ .execute = true }) catch continue;
        return true;
    }
    return false;
}

const language_entries = [_]struct {
    label: [:0]const u8,
    value: [:0]const u8,
}{
    .{ .label = "System Default", .value = "" },
    .{ .label = "English", .value = "en" },
    .{ .label = "Bulgarian", .value = "bg_BG" },
    .{ .label = "Català", .value = "ca" },
    .{ .label = "Deutsch", .value = "de_DE" },
    .{ .label = "Español", .value = "es" },
    .{ .label = "Français", .value = "fr_FR" },
    .{ .label = "Magyar", .value = "hu_HU" },
    .{ .label = "日本語", .value = "ja_JP" },
    .{ .label = "Polski", .value = "pl" },
    .{ .label = "Português (Brasil)", .value = "pt_BR" },
    .{ .label = "Português (Portugal)", .value = "pt_PT" },
    .{ .label = "Русский", .value = "ru_RU" },
    .{ .label = "Türkçe", .value = "tr_TR" },
    .{ .label = "中文（简体）", .value = "zh_CN" },
    .{ .label = "Bahasa Indonesia", .value = "id" },
};

fn populateDropdowns(p: *ShellySettingsPage.Private) void {
    const nav_strings = gtk.StringList.new(null);
    inline for (nav_mode_entries) |entry| {
        gtk.StringList.append(nav_strings, entry.label);
    }
    gtk.DropDown.setModel(p.nav_mode_drop, nav_strings.as(gio.ListModel));

    const theme_mode_strings = gtk.StringList.new(null);
    inline for (theme_mode_entries, 0..) |_, index| {
        const label = switch (index) {
            0 => translations._("Shelly"),
            1 => translations._("System colors"),
            else => translations._("Shelly"),
        };
        gtk.StringList.append(theme_mode_strings, label);
    }
    gtk.DropDown.setModel(p.theme_mode_drop, theme_mode_strings.as(gio.ListModel));

    const theme_variant_strings = gtk.StringList.new(null);
    inline for (theme_variant_entries, 0..) |_, index| {
        const label = switch (index) {
            0 => translations._("Follow system"),
            1 => translations._("Dark"),
            2 => translations._("Light"),
            else => translations._("Follow system"),
        };
        gtk.StringList.append(theme_variant_strings, label);
    }
    gtk.DropDown.setModel(p.theme_variant_drop, theme_variant_strings.as(gio.ListModel));

    const lang_strings = gtk.StringList.new(null);
    inline for (language_entries, 0..) |entry, index| {
        // Indonesian is an autonym and does not require translation.
        const label = if (std.mem.eql(u8, entry.value, "id")) entry.label else switch (index) {
            0 => translations._("System Default"),
            1 => translations._("English"),
            2 => translations._("Bulgarian"),
            3 => translations._("Català"),
            4 => translations._("Deutsch"),
            5 => translations._("Español"),
            6 => translations._("Français"),
            7 => translations._("Magyar"),
            8 => translations._("日本語"),
            9 => translations._("Polski"),
            10 => translations._("Português (Brasil)"),
            11 => translations._("Português (Portugal)"),
            12 => translations._("Русский"),
            13 => translations._("Türkçe"),
            14 => translations._("中文（简体）"),
            else => translations._("System Default"),
        };
        gtk.StringList.append(lang_strings, label);
    }
    gtk.DropDown.setModel(p.language_drop, lang_strings.as(gio.ListModel));

    const terminal_strings = gtk.StringList.new(null);
    gtk.StringList.append(terminal_strings, translations._("Default (auto-detect)"));
    inline for (known_terminals) |term| {
        gtk.StringList.append(terminal_strings, term);
    }
    gtk.StringList.append(terminal_strings, translations._("Custom…"));
    gtk.DropDown.setModel(p.terminal_update_drop, terminal_strings.as(gio.ListModel));
}

/// Shows the free-form command entry only while "Custom…" is selected.
fn applyTerminalEntryVisibility(p: *ShellySettingsPage.Private) void {
    const custom = gtk.DropDown.getSelected(p.terminal_update_drop) == terminal_custom_index;
    gtk.Widget.setVisible(p.terminal_update_entry.as(gtk.Widget), @intFromBool(custom));
}

/// Reflects a stored TerminalForUpdate value in the dropdown and entry.
/// Anything that is neither empty nor a known terminal is custom.
fn applyTerminalSelection(p: *ShellySettingsPage.Private, value: []const u8) void {
    if (value.len == 0) {
        gtk.DropDown.setSelected(p.terminal_update_drop, terminal_default_index);
    } else if (knownTerminalIndex(value)) |idx| {
        gtk.DropDown.setSelected(p.terminal_update_drop, idx);
    } else {
        gtk.DropDown.setSelected(p.terminal_update_drop, terminal_custom_index);
        const z = std.heap.c_allocator.dupeSentinel(u8, value, 0) catch return;
        defer std.heap.c_allocator.free(z);
        gtk.Editable.setText(p.terminal_update_entry.as(gtk.Editable), z);
    }
    applyTerminalEntryVisibility(p);
}

fn collectTerminalUpdate(p: *ShellySettingsPage.Private, allocator: std.mem.Allocator) ![]const u8 {
    const idx = gtk.DropDown.getSelected(p.terminal_update_drop);
    if (idx <= terminal_default_index or idx > terminal_custom_index) return "";
    if (idx < terminal_custom_index) return known_terminals[idx - 1];

    const text = std.mem.span(gtk.Editable.getText(p.terminal_update_entry.as(gtk.Editable)));
    return allocator.dupe(u8, std.mem.trim(u8, text, " \t"));
}

/// True when a newly stored terminal cannot be launched, so Settings can warn
/// while the tray still re-checks and falls back when it runs the update.
fn terminalNeedsWarning(previous: []const u8, updated: []const u8) bool {
    if (updated.len == 0) return false;
    if (std.mem.eql(u8, previous, updated)) return false;
    return !terminalCommandAvailable(updated);
}

const terminal_missing_warning = "The selected terminal was not found on this system. Updates will try it first and fall back to another terminal.";

fn hideSettingsRow(widget: anytype) void {
    if (gtk.Widget.getParent(widget.as(gtk.Widget))) |row| hideRow(row);
}

/// Hides a settings row, and its whole section (heading and card) when the
/// build left that card with no visible rows.
fn hideRow(row: *gtk.Widget) void {
    gtk.Widget.setVisible(row, @intFromBool(false));
    const card = gtk.Widget.getParent(row) orelse return;
    var child = gtk.Widget.getFirstChild(card);
    while (child) |c| : (child = gtk.Widget.getNextSibling(c)) {
        if (gtk.Widget.getVisible(c) != 0) return;
    }
    if (gtk.Widget.getParent(card)) |section| gtk.Widget.setVisible(section, @intFromBool(false));
}

fn hideUnbuiltRows(p: *ShellySettingsPage.Private) void {
    if (!features.builtWithAur) {
        hideSettingsRow(p.aur_switch);
        hideSettingsRow(p.atoll_aur_switch);
    }
    if (!features.builtWithAtoll) hideSettingsRow(p.atoll_aur_switch);
    if (!features.builtWithFlatpak) hideSettingsRow(p.flatpak_switch);
    if (!features.builtWithRecommend) hideSettingsRow(p.recommended_switch);
    if (!features.builtWithAppImage) {
        hideSettingsRow(p.appimage_switch);
        hideRow(p.appimage_install_path_box.as(gtk.Widget));
        hideSettingsRow(p.appimage_upgrade_all_recheck_switch);
    }
    if (!features.builtWithShellySearch) hideSettingsRow(p.shelly_search_switch);
    if (!features.builtWithFwupd) hideSettingsRow(p.fwupd_switch);
}

fn isPageEntryEnabled(entry: DefaultPageEntry, filter: PageFilter) bool {
    if (!features.builtWith(entry.value)) return false;

    return switch (entry.value) {
        .recommend => filter.recommended,
        .packages => true,
        .aur => filter.aur,
        .flatpak => filter.flatpak,
        .app_image => filter.app_image,
        .shelly_search => filter.shelly_search,
        .update => true,
        .firmware => filter.firmware,
    };
}

fn pageEntryLabel(entry: DefaultPageEntry) [:0]const u8 {
    return switch (entry.value) {
        .recommend => translations._("Recommended"),
        .packages => translations._("Packages"),
        .aur => translations._("AUR"),
        .flatpak => translations._("Flatpak"),
        .app_image => translations._("AppImage"),
        .shelly_search => translations._("Shelly Search"),
        .update => translations._("Update"),
        .firmware => translations._("Firmware"),
    };
}

fn populatePageDropdown(p: *ShellySettingsPage.Private, cfg: *const ShellyConfig) void {
    p.page_filter = PageFilter.fromConfig(cfg);
    const page_strings = gtk.StringList.new(null);
    for (default_page_entries) |entry| {
        if (!isPageEntryEnabled(entry, p.page_filter)) continue;
        gtk.StringList.append(page_strings, pageEntryLabel(entry));
    }
    gtk.DropDown.setModel(p.default_page_drop, page_strings.as(gio.ListModel));
    // Replacing the model resets the selection, so restore it.
    // Callers must hold save_guard: this emits notify::selected.
    gtk.DropDown.setSelected(
        p.default_page_drop,
        defaultPageIndex(cfg.DefaultPageDropDown, p.page_filter),
    );
}

fn obtainConfigService() !*ConfigResolver {
    return runtime.config orelse ConfigError.NotLoaded;
}

fn updateConfigField(
    comptime field: std.meta.FieldEnum(ShellyConfig),
    value: std.meta.fieldInfo(ShellyConfig, field).type,
) void {
    const svc = obtainConfigService() catch return;
    const cfg = svc.get() catch return;
    var updated = cfg.*;
    @field(updated, @tagName(field)) = value;
    svc.set(updated) catch |set_err| {
        std.log.err("Could not update setting {0f}. {1s}\n\nTechnical details: {2s}", .{ diagnostics.safe(@tagName(field)), diagnostics.cause(set_err), @errorName(set_err) });
        return;
    };
    svc.save() catch |save_err| {
        std.log.err("Could not save settings to the configured file. {0s} Your latest changes were not saved.\n\nTechnical details: {1s}", .{ diagnostics.cause(save_err), @errorName(save_err) });
    };
}

fn persistFeatureEnabled(
    comptime field: std.meta.FieldEnum(ShellyConfig),
    enabled: bool,
) !void {
    const svc = try obtainConfigService();
    const cfg = try svc.get();
    var updated = cfg.*;
    @field(updated, @tagName(field)) = enabled;
    try svc.set(updated);
    try svc.save();
}

fn applyConfig(p: *ShellySettingsPage.Private, cfg: *ShellyConfig) void {
    setSwitch(p.aur_switch, cfg.AurEnabled);
    setSwitch(p.flatpak_switch, cfg.FlatPackEnabled);
    setSwitch(p.recommended_switch, cfg.RecommendedEnabled);
    setSwitch(p.appimage_switch, cfg.AppImageEnabled);
    setSwitch(p.fwupd_switch, cfg.FirmwareEnabled);
    setSwitch(p.tray_switch, cfg.TrayEnabled);
    setSwitch(p.tray_auto_switch, cfg.TrayAutoStart);
    setSwitch(p.daily_schedule, cfg.UseWeeklySchedule);
    setSwitch(p.tray_cron_switch, cfg.TrayRunAsCron);
    setSwitch(p.use_ui, cfg.UseUiForUpdate);
    applyTerminalSelection(p, cfg.TerminalForUpdate);

    gtk.SpinButton.setValue(p.tray_interval_spin, @floatFromInt(cfg.TrayCheckIntervalHours));

    setCheck(p.day_sun_check, daySelected(cfg, .sunday));
    setCheck(p.day_mon_check, daySelected(cfg, .monday));
    setCheck(p.day_tue_check, daySelected(cfg, .tuesday));
    setCheck(p.day_wed_check, daySelected(cfg, .wednesday));
    setCheck(p.day_thu_check, daySelected(cfg, .thursday));
    setCheck(p.day_fri_check, daySelected(cfg, .friday));
    setCheck(p.day_sat_check, daySelected(cfg, .saturday));

    const parsed_time = datetime.parseTime(cfg.Time);
    gtk.SpinButton.setValue(p.update_hour_spin, @floatFromInt(parsed_time.hour));
    gtk.SpinButton.setValue(p.update_minute_spin, @floatFromInt(parsed_time.minute));

    // Look & Feel
    setSwitch(p.shelly_icons_switch, cfg.ShellyIconsEnabled);
    setSwitch(p.symbolic_tray_switch, cfg.UseSymbolicTray);

    gtk.DropDown.setSelected(p.nav_mode_drop, navModeIndex(cfg.NavMode));
    gtk.DropDown.setSelected(p.theme_mode_drop, themeModeIndex(cfg.ThemeMode));
    gtk.DropDown.setSelected(p.theme_variant_drop, themeVariantIndex(cfg.ThemeVariant));
    setSwitch(p.system_titlebar_switch, cfg.UseSystemTitlebar);
    setSwitch(p.rounded_corners_switch, cfg.RoundedWindowCorners);
    gtk.DropDown.setSelected(p.language_drop, languageIndex(cfg.Culture));

    setButtonLabel(p.tray_icon_button, std.heap.c_allocator, cfg.TrayIconPath, translations._("Select Icon"));
    setButtonLabel(p.tray_updates_icon_button, std.heap.c_allocator, cfg.TrayUpdatesIconPath, translations._("Select Icon"));

    // Advanced
    setSwitch(p.no_confirm_switch, cfg.NoConfirm);
    setSwitch(p.shelly_search_switch, cfg.ShellySearchEnabled);
    setSwitch(p.atoll_aur_switch, cfg.AtollAurEnabled or features.builtWithAtollOnly);
    setSwitch(p.appimage_upgrade_all_recheck_switch, cfg.AppImageUpgradeAllRecheck);
    setSwitch(p.remove_cache_switch, cfg.PackageManagementRemoveConfigs);

    applyAppImageInstallPath(p);
}

fn applyAppImageInstallPath(p: *ShellySettingsPage.Private) void {
    const allocator = std.heap.c_allocator;
    var resolver = CliConfigResolver.init(allocator, runtime.io, runtime.environ_map) catch {
        setButtonLabel(p.appimage_install_path_button, allocator, "", translations._("Select Directory"));
        return;
    };
    defer resolver.deinit();

    const path = resolver.readAppImageInstallPath() catch |err| {
        std.log.warn("Could not read the configured AppImage installation directory. {0s}\n\nTechnical details: {1s}", .{ diagnostics.cause(err), @errorName(err) });
        setButtonLabel(p.appimage_install_path_button, allocator, "", translations._("Select Directory"));
        return;
    };
    defer if (path) |value| allocator.free(value);

    setButtonLabel(p.appimage_install_path_button, allocator, path orelse "", translations._("Select Directory"));
}

fn updateGitHubTokenStatus(p: *ShellySettingsPage.Private) void {
    const message = if (runtime.github_token_from_environment)
        translations._("Using GITHUB_TOKEN from the environment")
    else if (runtime.github_token_from_secret_store)
        translations._("Saved in the system keyring")
    else if (runtime.github_token_store_load_failed)
        translations._("Could not read the system keyring")
    else
        translations._("No GitHub token saved");
    gtk.Label.setLabel(p.github_token_status, message);
}

fn setButtonLabel(b: *gtk.Button, allocator: std.mem.Allocator, value: []const u8, default: [:0]const u8) void {
    if (value.len == 0) {
        gtk.Button.setLabel(b, default);
        return;
    }

    const dup = allocator.dupeSentinel(u8, value, 0) catch {
        gtk.Button.setLabel(b, default);
        return;
    };
    defer allocator.free(dup);

    gtk.Button.setLabel(b, dup);
}

fn collectIntoConfig(p: *ShellySettingsPage.Private, allocator: std.mem.Allocator, cfg: *ShellyConfig) void {
    cfg.Culture = language_entries[gtk.DropDown.getSelected(p.language_drop)].value;

    cfg.AurEnabled = getSwitch(p.aur_switch);
    cfg.FlatPackEnabled = getSwitch(p.flatpak_switch);
    cfg.RecommendedEnabled = getSwitch(p.recommended_switch);
    cfg.AppImageEnabled = getSwitch(p.appimage_switch);
    cfg.FirmwareEnabled = getSwitch(p.fwupd_switch);
    cfg.TrayEnabled = getSwitch(p.tray_switch);
    cfg.TrayAutoStart = getSwitch(p.tray_auto_switch);
    cfg.UseWeeklySchedule = getSwitch(p.daily_schedule);
    cfg.TrayRunAsCron = getSwitch(p.tray_cron_switch);
    cfg.UseUiForUpdate = getSwitch(p.use_ui);
    cfg.TerminalForUpdate = collectTerminalUpdate(p, allocator) catch cfg.TerminalForUpdate;

    cfg.TrayCheckIntervalHours = gtk.SpinButton.getValueAsInt(p.tray_interval_spin);

    cfg.DaysOfWeek = collectDays(p, allocator) catch cfg.DaysOfWeek;

    cfg.Time = datetime.formatTime(
        allocator,
        gtk.SpinButton.getValueAsInt(p.update_hour_spin),
        gtk.SpinButton.getValueAsInt(p.update_minute_spin),
    ) catch cfg.Time;

    cfg.ShellyIconsEnabled = getSwitch(p.shelly_icons_switch);
    cfg.UseSymbolicTray = getSwitch(p.symbolic_tray_switch);

    const idx = gtk.DropDown.getSelected(p.default_page_drop);
    if (idx != std.math.maxInt(u32)) {
        if (pageEntryValue(idx, p.page_filter)) |page| {
            cfg.DefaultPageDropDown = page;
        }
    }

    const nav_idx = gtk.DropDown.getSelected(p.nav_mode_drop);
    if (nav_idx != std.math.maxInt(u32) and nav_idx < nav_mode_entries.len) {
        cfg.NavMode = nav_mode_entries[nav_idx].value;
    }

    const theme_mode_idx = gtk.DropDown.getSelected(p.theme_mode_drop);
    if (theme_mode_idx != std.math.maxInt(u32) and theme_mode_idx < theme_mode_entries.len) {
        cfg.ThemeMode = theme_mode_entries[theme_mode_idx].value;
    }

    const theme_variant_idx = gtk.DropDown.getSelected(p.theme_variant_drop);
    if (theme_variant_idx != std.math.maxInt(u32) and theme_variant_idx < theme_variant_entries.len) {
        cfg.ThemeVariant = theme_variant_entries[theme_variant_idx].value;
    }
    cfg.UseSystemTitlebar = getSwitch(p.system_titlebar_switch);
    cfg.RoundedWindowCorners = getSwitch(p.rounded_corners_switch);

    // Advanced
    cfg.NoConfirm = getSwitch(p.no_confirm_switch);
    cfg.ShellySearchEnabled = getSwitch(p.shelly_search_switch);
    cfg.AtollAurEnabled = getSwitch(p.atoll_aur_switch);
    cfg.AppImageUpgradeAllRecheck = getSwitch(p.appimage_upgrade_all_recheck_switch);
    cfg.PackageManagementRemoveConfigs = getSwitch(p.remove_cache_switch);
}

test "Indonesian is a selectable language and round trips through culture lookup" {
    const index = languageIndex("id");
    try std.testing.expect(index != 0);
    try std.testing.expectEqualStrings("id", language_entries[index].value);
    try std.testing.expectEqualStrings("Bahasa Indonesia", language_entries[index].label);
    try std.testing.expectEqual(index, languageIndex("ID"));
    try std.testing.expectEqual(@as(c_uint, 0), languageIndex(null));
    try std.testing.expectEqual(@as(c_uint, 0), languageIndex("unknown"));
}

test "Flatpak support uses libflatpak and the configured companion backend" {
    const packages = support_packages.dependenciesForFeature(.flatpak);
    try std.testing.expectEqualStrings("flatpak", packages[0]);

    const argv = try ShellyCommands.install(std.testing.allocator, packages);
    defer std.testing.allocator.free(argv);
    try std.testing.expectEqualSlices(
        []const u8,
        &.{ "install", "standard", "flatpak" },
        argv,
    );

    const backend = &.{support_packages.flatpakBackendPackage()};
    const standard_argv = try ShellyCommands.install(std.testing.allocator, backend);
    defer std.testing.allocator.free(standard_argv);
    try std.testing.expectEqualSlices(
        []const u8,
        &.{ "install", "standard", features.flatpak_backend_package },
        standard_argv,
    );

    const aur_argv = try ShellyCommands.install_aur(std.testing.allocator, backend);
    defer std.testing.allocator.free(aur_argv);
    try std.testing.expectEqualSlices(
        []const u8,
        &.{ "install", "aur", features.flatpak_backend_package },
        aur_argv,
    );
}

test "AppImage support installs fuse2" {
    const packages = support_packages.dependenciesForFeature(.appimage);
    try std.testing.expectEqualStrings("fuse2", packages[0]);

    const argv = try ShellyCommands.install(std.testing.allocator, packages);
    defer std.testing.allocator.free(argv);
    try std.testing.expectEqualSlices(
        []const u8,
        &.{ "install", "standard", "fuse2" },
        argv,
    );
}

test "Firmware support installs fwupd without a backend stage" {
    const packages = support_packages.dependenciesForFeature(.fwupd);
    try std.testing.expectEqualSlices(
        []const u8,
        &.{"fwupd"},
        packages,
    );

    const argv = try ShellyCommands.install(std.testing.allocator, packages);
    defer std.testing.allocator.free(argv);
    try std.testing.expectEqualSlices(
        []const u8,
        &.{ "install", "standard", "fwupd" },
        argv,
    );
}

test "Firmware is a selectable default page only while enabled" {
    if (!features.builtWithFwupd) return error.SkipZigTest;

    const entry = DefaultPageEntry{ .label = "Firmware", .value = .firmware };
    const disabled = PageFilter{};
    const enabled = PageFilter{ .firmware = true };

    try std.testing.expect(!isPageEntryEnabled(entry, disabled));
    try std.testing.expect(isPageEntryEnabled(entry, enabled));

    const idx = defaultPageIndex(.firmware, enabled);
    try std.testing.expectEqual(@as(?ShellyTabs, .firmware), pageEntryValue(idx, enabled));
    try std.testing.expectEqualStrings("Firmware", pageEntryLabel(entry));
}

fn applyScheduleVisibility(p: *ShellySettingsPage.Private) void {
    const tray_enabled = gtk.Switch.getActive(p.tray_switch) != 0;
    if (!tray_enabled) {
        gtk.Widget.setVisible(p.weekly_schedule_switch_box.as(gtk.Widget), 0);
        gtk.Widget.setVisible(p.tray_cron_box.as(gtk.Widget), 0);
        gtk.Widget.setVisible(p.weekly_schedule_box.as(gtk.Widget), 0);
        gtk.Widget.setVisible(p.tray_interval_box.as(gtk.Widget), 0);
        gtk.Widget.setVisible(p.use_ui_switch_box.as(gtk.Widget), 0);
        gtk.Widget.setVisible(p.terminal_update_box.as(gtk.Widget), 0);
        return;
    }

    gtk.Widget.setVisible(p.weekly_schedule_switch_box.as(gtk.Widget), 1);
    const daily_enabled = gtk.Switch.getActive(p.daily_schedule) != 0;
    gtk.Widget.setVisible(p.tray_cron_box.as(gtk.Widget), @intFromBool(daily_enabled));
    gtk.Widget.setVisible(p.weekly_schedule_box.as(gtk.Widget), @intFromBool(daily_enabled));
    gtk.Widget.setVisible(p.tray_interval_box.as(gtk.Widget), @intFromBool(!daily_enabled));
    // A terminal is only used when the tray runs updates outside the UI.
    const use_ui_enabled = gtk.Switch.getActive(p.use_ui) != 0;
    gtk.Widget.setVisible(p.terminal_update_box.as(gtk.Widget), @intFromBool(!use_ui_enabled));
}

fn applyTrayVisibility(p: *ShellySettingsPage.Private) void {
    const enabled = gtk.Switch.getActive(p.tray_switch) != 0;
    gtk.Widget.setVisible(p.tray_auto_switch_box.as(gtk.Widget), @intFromBool(enabled));
    gtk.Widget.setVisible(p.symbolic_tray_box.as(gtk.Widget), @intFromBool(enabled));
}

/// System colors follow the desktop, so the color variant row is only
/// shown for the built-in theme. The stored variant is left untouched.
fn applyThemeVariantVisibility(p: *ShellySettingsPage.Private) void {
    const idx = gtk.DropDown.getSelected(p.theme_mode_drop);
    const mode = if (idx < theme_mode_entries.len) theme_mode_entries[idx].value else .shelly;
    const row = gtk.Widget.getParent(p.theme_variant_drop.as(gtk.Widget)) orelse return;
    gtk.Widget.setVisible(row, @intFromBool(mode == .shelly));
}

fn setSwitch(s: *gtk.Switch, value: bool) void {
    gtk.Switch.setActive(s, @intFromBool(value));
}

fn getSwitch(s: *gtk.Switch) bool {
    return gtk.Switch.getActive(s) != 0;
}

fn setCheck(c: *gtk.CheckButton, value: bool) void {
    gtk.CheckButton.setActive(c, @intFromBool(value));
}

fn getCheck(c: *gtk.CheckButton) bool {
    return gtk.CheckButton.getActive(c) != 0;
}

fn daySelected(cfg: *const ShellyConfig, day: DayOfWeek) bool {
    for (cfg.DaysOfWeek) |d| {
        if (d == day) return true;
    }
    return false;
}

fn collectDays(p: *ShellySettingsPage.Private, allocator: std.mem.Allocator) ![]DayOfWeek {
    var buf: [7]DayOfWeek = undefined;
    var len: usize = 0;

    const checks = .{
        .{ p.day_sun_check, DayOfWeek.sunday },
        .{ p.day_mon_check, DayOfWeek.monday },
        .{ p.day_tue_check, DayOfWeek.tuesday },
        .{ p.day_wed_check, DayOfWeek.wednesday },
        .{ p.day_thu_check, DayOfWeek.thursday },
        .{ p.day_fri_check, DayOfWeek.friday },
        .{ p.day_sat_check, DayOfWeek.saturday },
    };
    inline for (checks) |entry| {
        if (getCheck(entry[0])) {
            buf[len] = entry[1];
            len += 1;
        }
    }

    return allocator.dupe(DayOfWeek, buf[0..len]);
}

fn languageIndex(culture: ?[]const u8) c_uint {
    const value = culture orelse return 0;
    for (language_entries, 0..) |entry, i| {
        if (entry.value.len == 0) {
            if (value.len == 0) return @intCast(i);
            continue;
        }
        if (std.ascii.eqlIgnoreCase(value, entry.value)) return @intCast(i);
    }
    return 0;
}

fn defaultPageIndex(page: ShellyTabs, filter: PageFilter) c_uint {
    var filtered_idx: c_uint = 0;
    for (default_page_entries) |entry| {
        if (!isPageEntryEnabled(entry, filter)) continue;
        if (entry.value == page) return filtered_idx;
        filtered_idx += 1;
    }
    return 0;
}

fn pageEntryValue(index: c_uint, filter: PageFilter) ?ShellyTabs {
    var filtered_idx: c_uint = 0;
    for (default_page_entries) |entry| {
        if (!isPageEntryEnabled(entry, filter)) continue;
        if (filtered_idx == index) return entry.value;
        filtered_idx += 1;
    }
    return null;
}

fn navModeIndex(mode: NavMode) c_uint {
    inline for (nav_mode_entries, 0..) |entry, i| {
        if (entry.value == mode) return @intCast(i);
    }
    return 0;
}

fn themeModeIndex(mode: ThemeMode) c_uint {
    inline for (theme_mode_entries, 0..) |entry, i| {
        if (entry.value == mode) return @intCast(i);
    }
    return 0;
}

fn themeVariantIndex(variant: ThemeVariant) c_uint {
    inline for (theme_variant_entries, 0..) |entry, i| {
        if (entry.value == variant) return @intCast(i);
    }
    return 0;
}

test "a missing config service is reported instead of crashing the page" {
    const previous = runtime.config;
    defer runtime.config = previous;

    runtime.config = null;
    try std.testing.expectError(ConfigError.NotLoaded, obtainConfigService());
}
