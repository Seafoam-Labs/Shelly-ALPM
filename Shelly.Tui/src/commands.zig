const vaxis = @import("vaxis");

const std = @import("std");
const translations = @import("services/translations.zig");

// Application mouse operations.
pub const Mouse = struct {
    pub fn primaryPress(mouse: vaxis.Mouse) bool {
        return mouse.button == .left and mouse.type == .press;
    }
    pub fn wheelDown(mouse: vaxis.Mouse) ?bool {
        return switch (mouse.button) {
            .wheel_up => false,
            .wheel_down => true,
            else => null,
        };
    }

    pub fn scrollHelp(model: *@import("model.zig").Model, ctx: *vaxis.vxfw.EventContext, event: vaxis.vxfw.Event) !void {
        try model.help_panel.scroll.handleEvent(ctx, event);
    }

    pub const FocusTarget = enum { search, results, details };
    pub fn focusPane(model: *@import("model.zig").Model, ctx: *vaxis.vxfw.EventContext, tab: @import("model.zig").Tab, target: FocusTarget) !void {
        if (!model.allowsMousePaneFocus(tab, target)) return;
        switch (tab) {
            .packages => try @import("models/packages_model.zig").focusPane(model, ctx, target),
            .aur => try @import("models/aur_model.zig").focusPane(model, ctx, target),
            .flatpak => try @import("models/flatpak_model.zig").focusPane(model, ctx, target),
            .appimage => try @import("models/appimage_model.zig").focusPane(model, ctx, target),
            else => {},
        }
    }

    pub const SettingsTarget = union(enum) { control: usize, header: usize, language: usize };
    pub const BindingTarget = union(enum) { binding: usize, scroll_down: bool, save, cancel };
    pub const closePacfilePreview = @import("models/utilities_model.zig").closePreviewFromMouse;
    pub const repositoryControl = @import("models/utilities_model.zig").repositoryControl;
    pub const focusUtilityPane = @import("models/utilities_model.zig").focusPaneFromMouse;
    pub const selectUtilityResult = @import("models/utilities_model.zig").selectResultFromMouse;
    pub const retryPacfiles = @import("models/utilities_model.zig").retryPacfilesFromMouse;
    pub const previewPacfile = @import("models/utilities_model.zig").previewFromMouse;
    pub const moveUtilityFocus = @import("models/utilities_model.zig").moveActionFromMouse;
    pub const activateUtility = @import("models/utilities_model.zig").activateFromMouse;
    pub const setSizeDisplay = @import("models/utilities_model.zig").setSizeDisplayFromMouse;
    pub const editBinding = @import("models/settings_model.zig").editBindingFromMouse;
    pub const activateSetting = @import("models/settings_model.zig").onSettingsAction;
    pub const selectTab = @import("model.zig").Model.onTabSelected;
    pub const toggleHelp = @import("model.zig").Model.toggleHelpFromMouse;
    pub const selectAurRow = @import("models/aur_model.zig").selectRow;
    pub const selectFlatpakRow = @import("models/flatpak_model.zig").selectRow;
    pub const selectAppImageRow = @import("models/appimage_model.zig").selectRow;
    pub const selectPackageRow = @import("models/packages_model.zig").selectPackageRow;
    pub const markPackageRow = @import("models/packages_model.zig").markRow;
    pub const markAurRow = @import("models/aur_model.zig").markRow;
    pub fn markedAction(model: *@import("model.zig").Model, tab: @import("model.zig").Tab, action: PackageAction) !void {
        if (model.active != tab or model.help_open or model.overlay != null or model.operation_state.review_prompt != null) return;
        const operation: @import("services/shelly_operation.zig").Action = if (action == .install) .install else .remove;
        switch (tab) {
            .packages => if (model.packages_state.selected_packages.items.len > 0) try @import("models/packages_model.zig").openNativePrompt(model, operation),
            .aur => if (model.aur_state.aur_selection.items.len > 0) try @import("models/aur_model.zig").openAurPrompt(model, operation),
            else => {},
        }
    }

    pub const sortPackages = @import("models/packages_model.zig").sortBy;
    pub const OperationAction = enum { confirm, cancel, close, approve, decline };
    pub const operationAction = @import("models/operation_model.zig").runMouseOperationAction;
    pub const toggleRepositorySync = @import("models/operation_model.zig").toggleRepositorySync;
    pub const toggleUnusedDependencies = @import("models/operation_model.zig").toggleUnusedDependencies;
    pub const selectDependency = @import("models/operation_model.zig").selectDependencyFromMouse;
    pub const navigateReview = @import("models/operation_model.zig").handleReviewMouse;
    pub const updateAction = @import("models/updates_model.zig").runMouseAction;
    pub const scrollUpdates = @import("models/updates_model.zig").handleScrollEvent;
    pub const cancelAppImageSource = @import("models/appimage_model.zig").cancelSourceFromMouse;
    pub const configureSource = @import("models/appimage_model.zig").onConfigureClick;
    pub const selectPath = @import("models/appimage_model.zig").activateInstallPath;
    pub const activateSourceControl = @import("models/appimage_model.zig").activateSourceControl;
    pub const movePath = @import("models/appimage_model.zig").moveInstallSelection;
    pub const closePkgbuildPreview = @import("models/operation_model.zig").onPreviewBack;
    pub const previewPkgbuild = @import("models/aur_model.zig").onAurPreviewClick;
    pub const previousScreenshot = @import("models/flatpak_model.zig").onPreviousScreenshot;
    pub const nextScreenshot = @import("models/flatpak_model.zig").onNextScreenshot;
    pub const toggleCategories = @import("models/flatpak_model.zig").onFlatpakCategoryClick;
    pub const selectCategory = @import("models/flatpak_model.zig").onFlatpakCategorySelected;
};

pub const Id = enum {
    quit,
    interrupt,
    configure_updates,
    help,
    next_tab,
    previous_tab,
    previous,
    next,
    details,
    back,
    search,
    select,
    mark,
    clear_selection,
    toggle_wrap,
    pacfile_compare,
    categories,
    previous_catalog_page,
    next_catalog_page,
    previous_screenshot,
    next_screenshot,
    install,
    remove,
    preview,
    close,
    confirm,
    cancel,
    refresh,
    refresh_list,
    sync_packages,
    sort_package_name,
    sort_package_repository,
    save_settings,
    filter,
    upgrade_all,
    upgrade_system,
    upgrade_aur,
    upgrade_flatpak,
    upgrade_appimage,
    approve,
    decline,
    page_up,
    page_down,
    half_page_up,
    half_page_down,
    narrow_view,
    widen_view,
    toggle_hidden,
    reset_binding,
    cancel_capture,
};

pub const Bindings = struct {
    configure_updates: vaxis.Key = .{ .codepoint = 'e' },
    quit: vaxis.Key = .{ .codepoint = 'c', .mods = .{ .ctrl = true } },
    interrupt: vaxis.Key = .{ .codepoint = 'c', .mods = .{ .ctrl = true } },
    help: vaxis.Key = .{ .codepoint = vaxis.Key.f1 },
    next_tab: vaxis.Key = .{ .codepoint = vaxis.Key.tab },
    previous_tab: vaxis.Key = .{ .codepoint = vaxis.Key.tab, .mods = .{ .shift = true } },
    previous: vaxis.Key = .{ .codepoint = vaxis.Key.up },
    next: vaxis.Key = .{ .codepoint = vaxis.Key.down },
    details: vaxis.Key = .{ .codepoint = vaxis.Key.right },
    back: vaxis.Key = .{ .codepoint = vaxis.Key.left },
    search: vaxis.Key = .{ .codepoint = '/' },
    select: vaxis.Key = .{ .codepoint = vaxis.Key.enter },
    mark: vaxis.Key = .{ .codepoint = vaxis.Key.space },
    previous_catalog_page: vaxis.Key = .{ .codepoint = '[' },
    next_catalog_page: vaxis.Key = .{ .codepoint = ']' },
    previous_screenshot: vaxis.Key = .{ .codepoint = '[' },
    next_screenshot: vaxis.Key = .{ .codepoint = ']' },
    categories: vaxis.Key = .{ .codepoint = 'g', .mods = .{ .ctrl = true } },
    pacfile_compare: vaxis.Key = .{ .codepoint = 'd' },
    toggle_wrap: vaxis.Key = .{ .codepoint = 'w' },
    clear_selection: vaxis.Key = .{ .codepoint = 'x', .mods = .{ .ctrl = true } },
    install: vaxis.Key = .{ .codepoint = 'i' },
    remove: vaxis.Key = .{ .codepoint = 'r' },
    preview: vaxis.Key = .{ .codepoint = 'p' },
    close: vaxis.Key = .{ .codepoint = 'q' },
    confirm: vaxis.Key = .{ .codepoint = vaxis.Key.enter },
    cancel: vaxis.Key = .{ .codepoint = 'q', .mods = .{ .ctrl = true } },
    refresh: vaxis.Key = .{ .codepoint = 'r' },
    save_settings: vaxis.Key = .{ .codepoint = 's', .mods = .{ .ctrl = true } },
    sort_package_name: vaxis.Key = .{ .codepoint = 'n', .mods = .{ .alt = true } },
    sort_package_repository: vaxis.Key = .{ .codepoint = 'o', .mods = .{ .alt = true } },
    sync_packages: vaxis.Key = .{ .codepoint = 's', .mods = .{ .alt = true } },
    refresh_list: vaxis.Key = .{ .codepoint = 'r', .mods = .{ .ctrl = true } },
    filter: vaxis.Key = .{ .codepoint = 'l', .mods = .{ .ctrl = true } },
    upgrade_all: vaxis.Key = .{ .codepoint = 'g' },
    upgrade_system: vaxis.Key = .{ .codepoint = 'u' },
    upgrade_aur: vaxis.Key = .{ .codepoint = 'a' },
    upgrade_flatpak: vaxis.Key = .{ .codepoint = 'f' },
    upgrade_appimage: vaxis.Key = .{ .codepoint = 'i' },
    approve: vaxis.Key = .{ .codepoint = 'y' },
    decline: vaxis.Key = .{ .codepoint = 'n' },
    page_up: vaxis.Key = .{ .codepoint = vaxis.Key.page_up },
    page_down: vaxis.Key = .{ .codepoint = vaxis.Key.page_down },
    half_page_up: vaxis.Key = .{ .codepoint = 'u', .mods = .{ .ctrl = true } },
    half_page_down: vaxis.Key = .{ .codepoint = 'd', .mods = .{ .ctrl = true } },
    narrow_view: vaxis.Key = .{ .codepoint = vaxis.Key.left, .mods = .{ .ctrl = true } },
    toggle_hidden: vaxis.Key = .{ .codepoint = '.' },
    widen_view: vaxis.Key = .{ .codepoint = vaxis.Key.right, .mods = .{ .ctrl = true } },
    reset_binding: vaxis.Key = .{ .codepoint = vaxis.Key.delete },
    cancel_capture: vaxis.Key = .{ .codepoint = vaxis.Key.escape },
};

/// Live bindings shared by dispatch and help/footer rendering. Settings will
/// be capable of replacing this later.
pub var bindings: Bindings = .{};

/// Replace the live bindings table with a complete validated set.
pub fn apply(new_bindings: Bindings) void {
    bindings = new_bindings;
}

test "clearing selections does not shadow half-page scrolling" {
    const up: vaxis.Key = .{ .codepoint = 'u', .mods = .{ .ctrl = true } };
    const clear: vaxis.Key = .{ .codepoint = 'x', .mods = .{ .ctrl = true } };
    try std.testing.expect(matches(up, .half_page_up));
    try std.testing.expect(!matches(up, .clear_selection));
    try std.testing.expect(matches(clear, .clear_selection));
    try std.testing.expect(scrollKey(clear) == null);
    try std.testing.expectEqual(@as(u21, 'u'), scrollKey(up).?.codepoint);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("Ctrl+X", try label(arena.allocator(), .clear_selection));
}

fn binding(id: Id) vaxis.Key {
    return switch (id) {
        inline else => |tag| @field(bindings, @tagName(tag)),
    };
}

pub fn matches(key: vaxis.Key, id: Id) bool {
    const configured = binding(id);
    return key.matches(configured.codepoint, configured.mods);
}

pub fn label(arena: std.mem.Allocator, id: Id) std.mem.Allocator.Error![]const u8 {
    return keyLabel(arena, binding(id));
}

pub fn keyLabel(arena: std.mem.Allocator, key: vaxis.Key) std.mem.Allocator.Error![]const u8 {
    const name = if (key.codepoint >= vaxis.Key.f1 and key.codepoint <= vaxis.Key.f35)
        try std.fmt.allocPrint(arena, "F{d}", .{key.codepoint - vaxis.Key.f1 + 1})
    else switch (key.codepoint) {
        vaxis.Key.escape => "Esc",
        vaxis.Key.enter => "Enter",
        vaxis.Key.tab => "Tab",
        vaxis.Key.up => "↑",
        vaxis.Key.down => "↓",
        vaxis.Key.left => "←",
        vaxis.Key.right => "→",
        vaxis.Key.space => "Space",
        vaxis.Key.backspace => "Backspace",
        vaxis.Key.delete => "Delete",
        vaxis.Key.home => "Home",
        vaxis.Key.end => "End",
        vaxis.Key.insert => "Insert",
        vaxis.Key.page_up => "PgUp",
        vaxis.Key.page_down => "PgDn",
        else => try std.fmt.allocPrint(arena, "{u}", .{if (key.codepoint <= 127) std.ascii.toUpper(@as(u8, @intCast(key.codepoint))) else key.codepoint}),
    };
    return std.fmt.allocPrint(arena, "{s}{s}{s}{s}", .{
        if (key.mods.ctrl) "Ctrl+" else "", if (key.mods.alt) "Alt+" else "", if (key.mods.shift) "Shift+" else "", name,
    });
}

pub fn scrollKey(key: vaxis.Key) ?vaxis.Key {
    if (vimNavigationKey(key)) |mapped| return mapped;
    if (matches(key, .previous)) return .{ .codepoint = vaxis.Key.up };
    if (matches(key, .next)) return .{ .codepoint = vaxis.Key.down };
    if (matches(key, .back)) return .{ .codepoint = vaxis.Key.left };
    if (matches(key, .details)) return .{ .codepoint = vaxis.Key.right };
    if (matches(key, .page_up)) return .{ .codepoint = vaxis.Key.page_up };
    if (matches(key, .page_down)) return .{ .codepoint = vaxis.Key.page_down };
    if (matches(key, .half_page_up)) return .{ .codepoint = 'u', .mods = .{ .ctrl = true } };
    if (matches(key, .half_page_down)) return .{ .codepoint = 'd', .mods = .{ .ctrl = true } };
    return null;
}

pub const Global = union(enum) {
    quit,
    next_tab,
    previous_tab,
    select_tab: usize,
};

/// Shared application shortcuts. Plain digits remain available to text inputs.
pub fn global(key: vaxis.Key, tab_count: usize) ?Global {
    if (matches(key, .quit) or matches(key, .interrupt)) return .quit;
    if (matches(key, .previous_tab)) return .previous_tab;
    if (matches(key, .next_tab)) return .next_tab;
    for (0..@min(tab_count, 9)) |index| {
        if (key.matches('1' + @as(u21, @intCast(index)), .{ .alt = true }))
            return .{ .select_tab = index };
    }
    return null;
}

pub const Detail = enum { close, install, remove, preview };

pub const PackageAction = enum { install, remove };
pub fn packageAction(key: vaxis.Key) ?PackageAction {
    if (matches(key, .install)) return .install;
    if (matches(key, .remove)) return .remove;
    return null;
}

pub const PackageNavigation = enum { previous, next, details, search, select };
/// Only call outside editable inputs; never alias letters globally in matches().
pub fn vimNavigationKey(key: vaxis.Key) ?vaxis.Key {
    const aliases = .{ .{ 'h', vaxis.Key.left }, .{ 'j', vaxis.Key.down }, .{ 'k', vaxis.Key.up }, .{ 'l', vaxis.Key.right } };
    inline for (aliases) |alias| {
        if (key.matches(alias[0], .{})) return .{ .codepoint = alias[1] };
    }
    return null;
}

test "vim aliases preserve search text and modified shortcuts" {
    try std.testing.expect(global(.{ .codepoint = vaxis.Key.escape }, 3) == null);
    try std.testing.expectEqual(Global.quit, global(.{ .codepoint = 'c', .mods = .{ .ctrl = true } }, 3).?);
    try std.testing.expectEqual(PackageNavigation.next, packageNavigation(.{ .codepoint = 'j' }, false).?);
    try std.testing.expectEqual(PackageNavigation.previous, packageNavigation(.{ .codepoint = 'k' }, false).?);
    try std.testing.expectEqual(PackageNavigation.details, packageNavigation(.{ .codepoint = 'l' }, false).?);
    try std.testing.expect(leavesPackageDetails(.{ .codepoint = 'h' }));
    for ("hjkl") |letter| {
        try std.testing.expect(packageNavigation(.{ .codepoint = letter }, true) == null);
        try std.testing.expect(vimNavigationKey(.{ .codepoint = letter, .mods = .{ .ctrl = true } }) == null);
        try std.testing.expect(vimNavigationKey(.{ .codepoint = letter, .mods = .{ .alt = true } }) == null);
    }
    try std.testing.expectEqual(vaxis.Key.down, scrollKey(.{ .codepoint = 'j' }).?.codepoint);
    try std.testing.expectEqual(vaxis.Key.up, scrollKey(.{ .codepoint = 'k' }).?.codepoint);
}

pub fn packageNavigation(key: vaxis.Key, searching: bool) ?PackageNavigation {
    if (!searching) if (vimNavigationKey(key)) |mapped| return packageNavigation(mapped, false);
    if (matches(key, .previous)) return .previous;
    if (matches(key, .next)) return .next;
    if (matches(key, .select)) return .select;
    if (!searching) {
        if (matches(key, .details)) return .details;
        if (matches(key, .search)) return .search;
    }
    return null;
}

pub fn leavesPackageDetails(key: vaxis.Key) bool {
    if (key.matches('h', .{})) return true;
    return matches(key, .back) or matches(key, .close);
}
pub fn detail(key: vaxis.Key) ?Detail {
    if (matches(key, .close)) return .close;
    if (matches(key, .preview)) return .preview;
    if (matches(key, .install)) return .install;
    if (matches(key, .remove)) return .remove;
    return null;
}

pub fn closesResult(key: vaxis.Key) bool {
    return matches(key, .confirm) or matches(key, .close);
}

pub fn refreshes(key: vaxis.Key) bool {
    return matches(key, .refresh);
}

pub const Updates = enum { refresh, upgrade_all, upgrade_system, upgrade_aur, upgrade_flatpak, upgrade_appimage };
pub fn updates(key: vaxis.Key) ?Updates {
    if (refreshes(key)) return .refresh;
    if (matches(key, .upgrade_all)) return .upgrade_all;
    if (matches(key, .upgrade_system)) return .upgrade_system;
    if (matches(key, .upgrade_aur)) return .upgrade_aur;
    if (matches(key, .upgrade_flatpak)) return .upgrade_flatpak;
    if (matches(key, .upgrade_appimage)) return .upgrade_appimage;
    return null;
}

pub fn closesPreview(key: vaxis.Key) bool {
    return matches(key, .close);
}

pub const Review = enum { approve, decline };
pub fn review(key: vaxis.Key) ?Review {
    if (matches(key, .approve)) return .approve;
    if (matches(key, .decline) or matches(key, .close)) return .decline;
    return null;
}

pub fn togglesInstalled(key: vaxis.Key) bool {
    return matches(key, .filter);
}

pub fn refreshesList(key: vaxis.Key) bool {
    return matches(key, .refresh_list);
}

pub const Choice = enum { previous, next, confirm, close };
pub fn choice(key: vaxis.Key) ?Choice {
    if (matches(key, .previous)) return .previous;
    if (matches(key, .next)) return .next;
    if (matches(key, .confirm)) return .confirm;
    if (matches(key, .close)) return .close;
    return null;
}

pub const SettingsAction = enum { previous, next, toggle, save, reload };
pub fn settings(key: vaxis.Key) ?SettingsAction {
    if (matches(key, .save_settings)) return .save;
    if (matches(key, .previous)) return .previous;
    if (matches(key, .next)) return .next;
    if (matches(key, .confirm) or matches(key, .mark)) return .toggle;
    if (matches(key, .refresh)) return .reload;
    return null;
}

/// Scroll review/output without sending navigation keys to password input.
pub fn scrollsOperation(key: vaxis.Key) bool {
    return scrollKey(key) != null;
}

pub const Mode = enum { appimage, search, packages, details, aur, flatpak, updates, utilities, settings, authentication, confirmation, running, result, review, preview_document, answers, choice, help };
pub const Context = struct {
    utilities_action: [:0]const u8 = "",
    repositories: bool = false,
    repository_editing: bool = false,
    repository_selected: bool = false,
    utilities_has_results: bool = false,
    utilities_results: bool = false,
    utilities_size_display: bool = false,
    pacfile_preview: bool = false,
    pacfile_can_compare: bool = false,
    removal_confirmation: bool = false,
    repository_confirmation: bool = false,
    appimage_source: bool = false,
    appimage_configure_selected: bool = false,
    appimage_path: bool = false,
    appimage_path_editing: bool = false,
    hidden_files: bool = false,
    authenticating: bool = false,
    quit_blocked: bool = false,
    source_wrap: bool = true,
    settings_save_selected: bool = false,
    settings_cycle_selected: bool = false,
    settings_header_open: bool = false,
    settings_discard_selected: bool = false,
    settings_keybindings: bool = false,
    settings_keybindings_button: bool = false,
    settings_binding_selected: bool = false,
    settings_capture: bool = false,
    multiple_choices: bool = false,
    preview_button: bool = false,
    mode: Mode = .search,
    installed_only: bool = false,
    browsing_list: bool = false,
    categories_available: bool = false,
    catalog_available: bool = false,
    catalog_previous: bool = false,
    catalog_next: bool = false,
    screenshots_navigable: bool = false,
    screenshot_retry: bool = false,
    category_choice: bool = false,
    installable: bool = false,
    removable: bool = false,
    preview: bool = false,
    split_details: bool = false,
    scrollable: bool = false,
    upgrade_system: bool = false,
    upgrade_aur: bool = false,
    upgrade_flatpak: bool = false,
    upgrade_appimage: bool = false,
    upgrade_all: bool = false,
    selected_count: usize = 0,
    selected_installed: usize = 0,
    tab_count: usize = 0,
};

pub const Entry = struct { id: Id, short: []const u8, description: []const u8 };
fn add(arena: std.mem.Allocator, list: *std.ArrayList(Entry), id: Id, short: [:0]const u8, description: [:0]const u8) !void {
    try list.append(arena, .{ .id = id, .short = translations._(short), .description = translations._(description) });
}

/// Context and live bindings are evaluated on every render, including while an
/// operation completes in the background.
pub fn entries(arena: std.mem.Allocator, context: Context) std.mem.Allocator.Error![]const Entry {
    var list: std.ArrayList(Entry) = .empty;
    if (context.appimage_source) {
        try add(arena, &list, .previous, translations.N_("Previous"), translations.N_("Previous update-source control"));
        try add(arena, &list, .next, translations.N_("Next"), translations.N_("Next update-source control"));
        try add(arena, &list, .confirm, translations.N_("Select"), translations.N_("Change the selected update-source control"));
        try add(arena, &list, .cancel_capture, translations.N_("Cancel"), translations.N_("Discard the update-source draft"));
        return list.toOwnedSlice(arena);
    }
    if (context.appimage_path) {
        if (!context.appimage_path_editing) try add(arena, &list, .toggle_hidden, if (context.hidden_files) translations.N_("Hide hidden") else translations.N_("Show hidden"), translations.N_("Toggle hidden files and folders in the AppImage browser"));
        try add(arena, &list, .confirm, translations.N_("Open/Install"), translations.N_("Open a folder or review AppImage installation"));
        try add(arena, &list, .cancel_capture, translations.N_("Cancel"), translations.N_("Return to installed AppImages"));
        return list.toOwnedSlice(arena);
    }
    if (context.mode == .search or context.mode == .packages or context.mode == .aur or context.mode == .flatpak or context.mode == .appimage or context.mode == .settings or (context.mode == .details and context.split_details)) {
        try add(arena, &list, .narrow_view, translations.N_("Narrow panel"), translations.N_("Reduce left panel width (package pages and Settings)"));
        try add(arena, &list, .widen_view, translations.N_("Widen panel"), translations.N_("Increase left panel width (package pages and Settings)"));
    }
    if (context.categories_available) try add(arena, &list, .categories, translations.N_("Categories"), translations.N_("Choose a category. All categories clears the filter"));
    if (context.screenshots_navigable) {
        try add(arena, &list, .previous_screenshot, translations.N_("Previous image"), translations.N_("Show the previous Flatpak screenshot"));
        try add(arena, &list, .next_screenshot, translations.N_("Next image"), translations.N_("Show the next Flatpak screenshot"));
    }
    if (context.screenshot_retry) try add(arena, &list, .refresh_list, translations.N_("Retry image"), translations.N_("Retry loading the Flatpak screenshot"));
    switch (context.mode) {
        .search, .packages => {
            try add(arena, &list, .refresh_list, translations.N_("Refresh"), translations.N_("Reload available and installed packages"));
            try add(arena, &list, .sync_packages, translations.N_("Sync"), translations.N_("Synchronize package databases and reload the list"));
            try add(arena, &list, .sort_package_name, translations.N_("Sort by name"), translations.N_("Sort by package name or reverse the name order"));
            try add(arena, &list, .sort_package_repository, translations.N_("Sort by repository"), translations.N_("Sort by repository or reverse the repository order"));
            if (context.mode == .packages and context.selected_count > 0)
                try add(arena, &list, .clear_selection, translations.N_("Clear"), translations.N_("Clear all package selections, including entries hidden by filters"));
            if (context.mode == .search) {
                try add(arena, &list, .previous, translations.N_("Browse"), translations.N_("Move from search into the package list"));
                try add(arena, &list, .next, translations.N_("Browse"), translations.N_("Move from search into the package list (also Esc)"));
            }
            try add(arena, &list, .select, translations.N_("Select"), translations.N_("Toggle selection of the highlighted package"));
            if (context.installable) try add(arena, &list, .install, translations.N_("Install"), translations.N_("Install/reinstall selection, or the highlighted package (list focus)"));
            if (context.removable) try add(arena, &list, .remove, translations.N_("Remove"), translations.N_("Remove installed selections, or the highlighted installed package (list focus)"));
            if (context.mode == .packages) {
                try add(arena, &list, .previous, translations.N_("Previous"), translations.N_("Previous package (also k); at the first row, return to search"));
                try add(arena, &list, .next, translations.N_("Next"), translations.N_("Next package (also j)"));
                try add(arena, &list, .details, translations.N_("Details"), translations.N_("Focus package details (also l); h returns to the list"));
                try add(arena, &list, .search, translations.N_("Search"), translations.N_("Return to editing the search field"));
                try add(arena, &list, .mark, translations.N_("Select"), translations.N_("Toggle selection (alternative to Enter)"));
            }
            try add(arena, &list, .filter, if (context.installed_only) translations.N_("All") else translations.N_("Installed"), translations.N_("Toggle all / installed packages; selection survives filtering"));
        },
        .details => {
            if (context.preview_button) try add(arena, &list, .confirm, translations.N_("View PKGBUILD"), translations.N_("Activate the PKGBUILD preview button"));
            if (context.scrollable) {
                try add(arena, &list, .previous, translations.N_("Scroll up"), translations.N_("Scroll package details up (also k)"));
                try add(arena, &list, .next, translations.N_("Scroll down"), translations.N_("Scroll package details down (also j)"));
            }
            if (context.installable) try add(arena, &list, .install, translations.N_("Install"), translations.N_("Install/reinstall selection, or the displayed package"));
            if (context.removable) try add(arena, &list, .remove, translations.N_("Remove"), translations.N_("Remove installed selections, or the displayed installed package"));
            if (context.preview) try add(arena, &list, .preview, translations.N_("PKGBUILD"), translations.N_("Preview the PKGBUILD and supplied related files"));
            if (context.split_details) try add(arena, &list, .back, translations.N_("Packages"), translations.N_("Return to the selected package"));
            try add(arena, &list, .close, translations.N_("Back"), translations.N_("Close details and return to browsing"));
        },
        .aur, .flatpak => {
            try add(arena, &list, .confirm, if (context.mode == .aur and context.browsing_list) translations.N_("Select") else if (context.mode == .aur and !context.installed_only and !context.browsing_list) translations.N_("Search") else translations.N_("Details"), if (context.mode == .aur and context.browsing_list) translations.N_("Toggle selection of the highlighted AUR package") else if (context.mode == .aur and !context.installed_only and !context.browsing_list) translations.N_("Submit the AUR search; Enter on an unchanged query opens details") else translations.N_("Open details of the highlighted entry"));
            if (context.mode == .aur and context.browsing_list) {
                if (context.selected_count > 0) try add(arena, &list, .clear_selection, translations.N_("Clear"), translations.N_("Clear all AUR selections, including other search results"));
                try add(arena, &list, .mark, translations.N_("Select"), translations.N_("Toggle selection (alternative to Enter)"));
                if (context.installable) try add(arena, &list, .install, translations.N_("Install"), translations.N_("Install/reinstall selected AUR packages, or the highlighted package"));
                if (context.removable) try add(arena, &list, .remove, translations.N_("Remove"), translations.N_("Remove installed AUR selections, or the highlighted installed package"));
                if (context.preview) try add(arena, &list, .preview, translations.N_("PKGBUILD"), translations.N_("Preview source in the details pane"));
                try add(arena, &list, .details, translations.N_("Details"), translations.N_("Focus AUR package details"));
                try add(arena, &list, .search, translations.N_("Search"), translations.N_("Return to editing the AUR query"));
            }
            if (context.mode == .flatpak and context.browsing_list) {
                try add(arena, &list, .details, translations.N_("Details"), translations.N_("Focus Flatpak details"));
                try add(arena, &list, .search, translations.N_("Search"), translations.N_("Return to editing the filter"));
                if (context.installable) try add(arena, &list, .install, translations.N_("Install"), translations.N_("Choose a remote and installation scope"));
                if (context.removable) try add(arena, &list, .remove, translations.N_("Remove"), translations.N_("Remove the highlighted Flatpak"));
            }
            if (context.catalog_available and context.browsing_list) {
                if (context.catalog_previous) try add(arena, &list, .previous_catalog_page, translations.N_("Previous page"), translations.N_("Load the previous AUR catalog page"));
                if (context.catalog_next) try add(arena, &list, .next_catalog_page, translations.N_("Next page"), translations.N_("Load the next AUR catalog page"));
            }
            try add(arena, &list, .previous, translations.N_("Previous"), translations.N_("Previous result"));
            try add(arena, &list, .next, translations.N_("Next"), translations.N_("Next result"));
            try add(arena, &list, .filter, if (context.installed_only) translations.N_("All") else translations.N_("Installed"), translations.N_("Toggle browsing / installed packages"));
            if (context.mode == .flatpak or context.installed_only or context.catalog_available) try add(arena, &list, .refresh_list, translations.N_("Refresh"), translations.N_("Refresh the current package list"));
        },
        .utilities => {
            if (context.repositories) {
                if (context.repository_editing) {
                    try add(arena, &list, .confirm, translations.N_("Continue"), translations.N_("Advance through the repository fields or review the addition"));
                    try add(arena, &list, .cancel_capture, translations.N_("Cancel"), translations.N_("Back to the repository list"));
                } else if (!context.utilities_results) {
                    try add(arena, &list, .details, translations.N_("Repositories"), translations.N_("Focus the repository list"));
                    try add(arena, &list, .previous, translations.N_("Previous"), translations.N_("Select the previous Utility"));
                    try add(arena, &list, .next, translations.N_("Next"), translations.N_("Select the next Utility"));
                } else {
                    try add(arena, &list, .install, translations.N_("Add"), translations.N_("Add a repository"));
                    if (context.repository_selected) try add(arena, &list, .remove, translations.N_("Remove"), translations.N_("Review removal of the selected repository"));
                    try add(arena, &list, .refresh_list, translations.N_("Refresh"), translations.N_("Reload configured repositories"));
                    try add(arena, &list, .back, translations.N_("Actions"), translations.N_("Focus the Utilities actions"));
                }
            } else if (context.utilities_size_display) {
                try add(arena, &list, .confirm, context.utilities_action, context.utilities_action);
                if (context.utilities_results) {
                    try add(arena, &list, .previous, translations.N_("Previous"), translations.N_("Select the previous display mode"));
                    try add(arena, &list, .next, translations.N_("Next"), translations.N_("Select the next display mode"));
                    try add(arena, &list, .back, translations.N_("Actions"), translations.N_("Focus the Utilities actions"));
                } else {
                    try add(arena, &list, .details, translations.N_("Options"), translations.N_("Focus the display mode options"));
                    try add(arena, &list, .previous, translations.N_("Previous"), translations.N_("Select the previous Utility"));
                    try add(arena, &list, .next, translations.N_("Next"), translations.N_("Select the next Utility"));
                }
            } else if (context.pacfile_preview) {
                try add(arena, &list, .close, translations.N_("Back"), translations.N_("Return to pacfile results"));
                try add(arena, &list, .previous, translations.N_("Scroll up"), translations.N_("Scroll the diff up"));
                try add(arena, &list, .next, translations.N_("Scroll down"), translations.N_("Scroll the diff down"));
                try add(arena, &list, .toggle_wrap, if (context.source_wrap) translations.N_("Unwrap") else translations.N_("Wrap"), translations.N_("Toggle diff wrapping"));
            } else {
                try add(arena, &list, .confirm, context.utilities_action, context.utilities_action);
                if (context.utilities_has_results) try add(arena, &list, .refresh, translations.N_("Rescan"), translations.N_("Refresh the pacfile list"));
                if (context.pacfile_can_compare) try add(arena, &list, .pacfile_compare, translations.N_("Diff"), translations.N_("Compare the selected pacfile with the active configuration"));
                try add(arena, &list, .previous, translations.N_("Previous"), translations.N_("Move up in the active pane"));
                try add(arena, &list, .next, translations.N_("Next"), translations.N_("Move down in the active pane"));
                if (context.utilities_has_results) try add(arena, &list, if (context.utilities_results) .back else .details, if (context.utilities_results) translations.N_("Actions") else translations.N_("Details"), translations.N_("Switch between actions and results"));
            }
            if (!context.repository_editing and !context.utilities_size_display and (context.utilities_results or context.pacfile_preview)) {
                try add(arena, &list, .page_up, translations.N_("Page up"), translations.N_("Move up by a page"));
                try add(arena, &list, .page_down, translations.N_("Page down"), translations.N_("Move down by a page"));
            }
        },
        .updates => {
            if (context.upgrade_all) try add(arena, &list, .upgrade_all, translations.N_("Update all"), translations.N_("Upgrade all enabled package sources"));
            if (context.upgrade_system) try add(arena, &list, .upgrade_system, translations.N_("System"), translations.N_("Upgrade native system packages"));
            if (context.upgrade_aur) try add(arena, &list, .upgrade_aur, translations.N_("AUR"), translations.N_("Upgrade AUR packages with PKGBUILD review"));
            if (context.upgrade_flatpak) try add(arena, &list, .upgrade_flatpak, translations.N_("Flatpak"), translations.N_("Upgrade system and user Flatpaks"));
            if (context.upgrade_appimage) try add(arena, &list, .upgrade_appimage, translations.N_("AppImages"), translations.N_("Upgrade all configured AppImages with available updates"));
            try add(arena, &list, .refresh, translations.N_("Refresh"), translations.N_("Check for updates again"));
            try add(arena, &list, .previous, translations.N_("Up"), translations.N_("Scroll updates up"));
            try add(arena, &list, .next, translations.N_("Down"), translations.N_("Scroll updates down"));
            try add(arena, &list, .page_up, translations.N_("Page up"), translations.N_("Scroll updates up half a page"));
            try add(arena, &list, .page_down, translations.N_("Page down"), translations.N_("Scroll updates down half a page"));
        },
        .appimage => {
            if (context.appimage_configure_selected) try add(arena, &list, .confirm, translations.N_("Configure"), translations.N_("Configure the selected AppImage update source"));
            if (context.removable) try add(arena, &list, .configure_updates, translations.N_("Configure updates"), translations.N_("Edit the selected AppImage update source"));
            try add(arena, &list, .install, translations.N_("Install"), translations.N_("Install an AppImage from a local path"));
            if (context.removable) try add(arena, &list, .remove, translations.N_("Remove"), translations.N_("Remove the selected AppImage"));
            try add(arena, &list, .previous, translations.N_("Up"), translations.N_("Previous AppImage or scroll up"));
            try add(arena, &list, .next, translations.N_("Down"), translations.N_("Next AppImage or scroll down"));
            try add(arena, &list, if (context.split_details) .back else .details, if (context.split_details) translations.N_("Back") else translations.N_("Details"), translations.N_("Move between the list and details"));
            try add(arena, &list, .refresh_list, translations.N_("Refresh"), translations.N_("Reload installed AppImages"));
        },
        .settings => {
            if (context.settings_capture) {
                try add(arena, &list, .cancel_capture, translations.N_("Cancel"), translations.N_("Cancel key capture without changing the binding"));
            } else if (context.settings_header_open) {
                try add(arena, &list, .previous, translations.N_("Previous"), translations.N_("Previous header style"));
                try add(arena, &list, .next, translations.N_("Next"), translations.N_("Next header style"));
                try add(arena, &list, .confirm, translations.N_("Select"), translations.N_("Use this header style in the pending settings"));
                try add(arena, &list, .cancel_capture, translations.N_("Back"), translations.N_("Close the dropdown without changing the style"));
            } else {
                try add(arena, &list, .previous, translations.N_("Previous"), translations.N_("Previous setting or command"));
                try add(arena, &list, .next, translations.N_("Next"), translations.N_("Next setting or command"));
                if (!context.settings_keybindings and (context.settings_keybindings_button or context.settings_cycle_selected)) {
                    try add(arena, &list, .details, translations.N_("Edit"), translations.N_("Focus the expanded editor (also l); Left or h returns to settings"));
                }
                const action: [:0]const u8 = if (context.settings_save_selected) translations.N_("Save") else if (context.settings_discard_selected) translations.N_("Discard") else if (context.settings_keybindings or context.settings_keybindings_button or context.settings_cycle_selected) translations.N_("Select") else translations.N_("Toggle");
                try add(arena, &list, .confirm, action, if (context.settings_keybindings) translations.N_("Capture a replacement key") else translations.N_("Activate the selected preference or action"));
                try add(arena, &list, .mark, action, translations.N_("Activate the selected setting or action (alternative)"));
                if (context.settings_binding_selected) try add(arena, &list, .reset_binding, translations.N_("Default"), translations.N_("Restore the selected command's default binding without saving"));
                if (context.settings_keybindings) try add(arena, &list, .close, translations.N_("Back"), translations.N_("Return to preferences, keeping pending edits"));
                try add(arena, &list, .save_settings, translations.N_("Save"), translations.N_("Save and apply pending settings"));
                try add(arena, &list, .refresh, translations.N_("Reload"), translations.N_("Discard pending edits and reload saved preferences"));
            }
        },
        .authentication, .confirmation => {
            if (context.repository_confirmation) try add(arena, &list, .mark, translations.N_("Toggle refresh"), translations.N_("Toggle skipping the package database refresh"));
            if (context.removal_confirmation) try add(arena, &list, .mark, translations.N_("Toggle"), translations.N_("Toggle removal of unused dependencies"));
            try add(arena, &list, .confirm, translations.N_("Run"), translations.N_("Confirm and run the operation"));
            try add(arena, &list, .cancel, translations.N_("Back"), translations.N_("Dismiss confirmation without starting the operation"));
            if (context.mode == .confirmation) try add(arena, &list, .close, translations.N_("Back"), translations.N_("Dismiss confirmation without starting the operation"));
        },
        .running => {
            if (context.authenticating) try add(arena, &list, .cancel, translations.N_("Cancel auth"), translations.N_("Interrupt sudo authentication; typed credentials are sent without echo"));
        },
        .result => {
            try add(arena, &list, .confirm, translations.N_("Close"), translations.N_("Dismiss the operation result"));
            try add(arena, &list, .close, translations.N_("Close"), translations.N_("Dismiss the operation result"));
        },
        .review => {
            try add(arena, &list, .approve, translations.N_("Approve"), translations.N_("Approve the current transaction or PKGBUILD review"));
            try add(arena, &list, .decline, translations.N_("Decline"), translations.N_("Decline the current review"));
            try add(arena, &list, .close, translations.N_("Decline"), translations.N_("Decline the current review (alternative)"));
            try add(arena, &list, .toggle_wrap, if (context.source_wrap) translations.N_("Unwrap") else translations.N_("Wrap"), translations.N_("Toggle source wrapping (enabled by default)"));
        },
        .preview_document => {
            try add(arena, &list, .toggle_wrap, if (context.source_wrap) translations.N_("Unwrap") else translations.N_("Wrap"), translations.N_("Toggle source wrapping (enabled by default)"));
            if (!context.source_wrap) {
                try add(arena, &list, .back, translations.N_("Left"), translations.N_("Scroll source horizontally left"));
                try add(arena, &list, .details, translations.N_("Right"), translations.N_("Scroll source horizontally right"));
            }
            try add(arena, &list, .refresh, translations.N_("Retry"), translations.N_("Fetch the PKGBUILD preview again"));
            try add(arena, &list, .close, translations.N_("Back"), translations.N_("Return to package details"));
        },
        .answers => {
            try add(arena, &list, .previous, translations.N_("Previous"), translations.N_("Highlight the previous dependency"));
            try add(arena, &list, .next, translations.N_("Next"), translations.N_("Highlight the next dependency"));
            if (context.multiple_choices) try add(arena, &list, .mark, translations.N_("Toggle"), translations.N_("Check or uncheck an optional dependency"));
            try add(arena, &list, .confirm, translations.N_("Submit"), if (context.multiple_choices) translations.N_("Submit checked dependencies; leave all unchecked to install none") else translations.N_("Submit the highlighted provider"));
        },
        .choice => {
            try add(arena, &list, .previous, translations.N_("Previous"), translations.N_("Previous choice"));
            try add(arena, &list, .next, translations.N_("Next"), translations.N_("Next choice"));
            try add(arena, &list, .confirm, translations.N_("Confirm"), if (context.category_choice) translations.N_("Apply the highlighted category") else translations.N_("Confirm the chosen remote and scope"));
            try add(arena, &list, .close, translations.N_("Back"), translations.N_("Return without confirming"));
        },
        .help => {},
    }
    if (context.mode == .help or context.scrollable or context.mode == .review) {
        try add(arena, &list, .page_up, translations.N_("Page up"), translations.N_("Scroll up by a page"));
        try add(arena, &list, .page_down, translations.N_("Page down"), translations.N_("Scroll down by a page"));
        if (context.mode != .details and context.mode != .answers) {
            try add(arena, &list, .previous, translations.N_("Scroll up"), translations.N_("Scroll review/output up"));
            try add(arena, &list, .next, translations.N_("Scroll down"), translations.N_("Scroll review/output down"));
        }
    }
    return list.toOwnedSlice(arena);
}

test "catalog shortcuts are limited to available Atoll pages in list focus" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]Context{
        .{ .mode = .aur, .browsing_list = true, .catalog_available = true, .catalog_next = true },
        .{ .mode = .aur, .browsing_list = true },
        .{ .mode = .aur, .catalog_available = true, .catalog_next = true },
    }, 0..) |context, index| {
        var found = false;
        for (try entries(arena.allocator(), context)) |entry| {
            if (entry.id == .next_catalog_page) found = true;
            try std.testing.expect(entry.id != .previous_catalog_page);
        }
        try std.testing.expectEqual(index == 0, found);
    }
}
