const std = @import("std");
const bindings = @import("Shelly_Ui_Gtk");
const gtk = bindings.gtk;
const graphene = bindings.graphene;
const glib = bindings.glib;
const gobject = bindings.gobject;
const support = @import("support.zig");
const Toast = @import("../helpers/custom_ui_comps/toast.zig").Toast;
const WrapLayout = @import("../helpers/custom_ui_comps/wrap_layout.zig").WrapLayout;
const c_string = @import("../helpers/c_string.zig");
const a11y = @import("../helpers/a11y.zig");
const translations = @import("../helpers/translations.zig");
const ShellyWindow = @import("../shelly_window.zig").ShellyWindow;
const ShellyCli = @import("../services/shelly_cli.zig").ShellyCli;
const package_lists = @import("../services/package_lists.zig");
const IconResolver = @import("../services/icon_resolver.zig").IconResolver;
const Package = @import("../models/packages.zig").Package;
const RecommendCategory = @import("../models/recommendation.zig").RecommendCategory;
const recommendations = @import("../services/recommendations.zig");
const runtime = @import("../services/runtime.zig");

pub const RecommendPage = extern struct {
    parent_instance: Parent,

    const Self = @This();
    pub const Parent = gtk.Box;

    pub const title: [:0]const u8 = "Recommended";
    pub const icon_name: [:0]const u8 = "star-filled-rounded-symbolic";
    const resource_path = "/com/shellyorg/shelly/ui/recommend_page.ui";

    const Private = struct {
        refresh_button: *gtk.Button,
        recommend_stack: *gtk.Stack,
        loading_page: *gtk.Box,
        loading_spinner: *gtk.Spinner,
        list_page: *gtk.ScrolledWindow,
        content_box: *gtk.Box,
        empty_page: *gtk.Box,
        header_row: *gtk.Box,
        chip_box: *gtk.Box,
        grid_box: *gtk.Box,
        selection_revealer: *gtk.Revealer,
        selected_label: *gtk.Label,
        selected_names_label: *gtk.Label,
        clear_button: *gtk.Button,
        install_selected_button: *gtk.Button,
        page_overlay: *gtk.Overlay,
        toast: *Toast,

        resolver: IconResolver,
        arena: ?*std.heap.ArenaAllocator,
        generation: u64,
        loaded: bool,
        loading: bool,
        spinner_source: c_uint,
        // hash of the sections the cards show, 0 without cards.
        shown_hash: u64,
        // the icon_state the cards were built with.
        shown_icons: ?bool,

        // Packages picked up for a batch install, keyed by name. The keys are
        // owned by the c allocator because the page arena they were read from
        // is torn down on every reload while the selection outlives it.
        selection: std.StringHashMapUnmanaged(void) = .empty,
        // Toggle buttons of the cards currently on screen. Cards are destroyed
        // and rebuilt whenever the list reloads, so this lives only as long
        // as the current cards do.
        checks: std.ArrayListUnmanaged(*gtk.ToggleButton) = .empty,
        // The sections behind the chips (in `arena`) and the chip whose grid
        // is shown. The chip's name is kept in the c allocator so a reload
        // can find it again.
        categories: []const CategorySection,
        active_category: ?usize,
        active_name: ?[]u8,
        // Whether the drag selects or clears; the first card it meets decides.
        drag_selects: ?bool,
        dragging: bool,
        // Where the last drag event left the pointer, in the grid.
        drag_x: f64,
        drag_y: f64,

        var offset: c_int = 0;
    };

    const CategorySection = struct {
        name: []const u8,
        packages: []Package,
    };

    const LoadJob = struct {
        page: *Self,
        generation: u64,
        force: bool,
        show_saved: bool,
        load_icons: bool,
    };

    const LoadResult = struct {
        page: *Self,
        categories: []CategorySection,
        arena: ?*std.heap.ArenaAllocator,
        resolver: ?IconResolver,
        generation: u64,
        // no newer listing follows this one.
        last: bool,
        failed: bool,
    };

    const spinner_delay_ms = 300;

    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "ShellyRecommendPage",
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
        // Chips wrap onto more lines instead of scrolling sideways.
        gtk.Widget.setLayoutManager(self.priv().chip_box.as(gtk.Widget), WrapLayout.new(8, 8).as(gtk.LayoutManager));
        const p = self.priv();
        p.loaded = false;
        p.loading = false;
        p.spinner_source = 0;
        p.shown_hash = 0;
        p.shown_icons = null;
        p.arena = null;
        p.generation = 0;
        p.resolver = IconResolver.init(std.heap.c_allocator);
        p.categories = &.{};
        p.active_category = null;
        p.active_name = null;
        p.drag_selects = null;
        p.dragging = false;

        // Capture, so a drag that starts on a card selects instead of clicking.
        const drag = gtk.GestureDrag.new();
        gtk.EventController.setPropagationPhase(drag.as(gtk.EventController), .capture);
        _ = gtk.GestureDrag.signals.drag_begin.connect(drag, *Self, &on_drag_begin, self, .{});
        _ = gtk.GestureDrag.signals.drag_update.connect(drag, *Self, &on_drag_update, self, .{});
        gtk.Widget.addController(p.grid_box.as(gtk.Widget), drag.as(gtk.EventController));

        const toast = Toast.new();
        gtk.Overlay.addOverlay(p.page_overlay, toast.as(gtk.Widget));
        p.toast = toast;

        support.connectLifecycle(Self, self);
    }

    pub fn onMap(self: *Self) void {
        const p = self.priv();
        if (p.loaded) return;
        p.loaded = true;
        triggerReload(self, false, true);
    }

    pub fn onUnmap(self: *Self) void {
        const p = self.priv();
        if (!p.loaded) return;
        p.loaded = false;
        p.generation += 1;
        self.cancel_spinner();
        p.loading = false;
        // The cards stay, so a visit with an unchanged listing rebuilds nothing.
        gtk.Widget.setSensitive(p.refresh_button.as(gtk.Widget), 1);
    }

    extern fn malloc_trim(pad: usize) c_int;

    fn load_worker(job: LoadJob) void {
        // a listing needs much more memory than its rows; give the rest back.
        defer _ = malloc_trim(0);
        const alloc = std.heap.c_allocator;
        var threaded: std.Io.Threaded = .init(alloc, .{});
        defer threaded.deinit();
        const cli = ShellyCli{ .allocator = alloc, .io = threaded.io() };

        var category_arena: std.heap.ArenaAllocator = .init(alloc);
        defer category_arena.deinit();
        const categories = if (job.force)
            recommendations.reload(category_arena.allocator(), threaded.io(), runtime.environ_map)
        else
            recommendations.load(category_arena.allocator(), threaded.io(), runtime.environ_map);

        var resolver: ?IconResolver = null;
        if (job.load_icons) {
            resolver = IconResolver.init(alloc);
            resolver.?.load(runtime.io, runtime.environ_map) catch {};
        }

        var slot: package_lists.Slot = undefined;
        slot.init(false);
        const saved = slot.read(cli);
        defer if (saved) |list| list.deinit(alloc);
        const saved_hash: ?u64 = if (saved) |list| list.cached.stamp else null;
        if (job.show_saved) {
            if (saved) |list| post_lists(job, categories, list.parsed.value, &resolver, false);
        }

        const fetched = package_lists.fetch(cli, false) catch {
            post_result(job, &.{}, null, &resolver, true, true);
            return;
        };
        defer fetched.deinit();
        const lists = fetched.lists();
        post_lists(job, categories, lists, &resolver, true);
        slot.update(cli, lists, lists.hash(), saved_hash);
    }

    fn post_lists(
        job: LoadJob,
        categories: []const RecommendCategory,
        lists: package_lists.PackageLists,
        resolver: *?IconResolver,
        last: bool,
    ) void {
        const arena = std.heap.c_allocator.create(std.heap.ArenaAllocator) catch return;
        arena.* = .init(std.heap.c_allocator);
        const sections = make_sections(arena.allocator(), categories, lists) catch {
            free_arena(arena);
            if (last) post_result(job, &.{}, null, resolver, true, true);
            return;
        };
        // without the installed packages every card would offer an install.
        post_result(job, sections, arena, resolver, last, lists.Installed == null);
    }

    /// the sections own their strings, so the lists can be freed after this.
    fn make_sections(
        alloc: std.mem.Allocator,
        categories: []const RecommendCategory,
        lists: package_lists.PackageLists,
    ) ![]CategorySection {
        var scratch: std.heap.ArenaAllocator = .init(std.heap.c_allocator);
        defer scratch.deinit();

        var installed: std.StringHashMapUnmanaged(void) = .empty;
        if (lists.Installed) |rows| {
            for (rows) |row| try installed.put(scratch.allocator(), row.Name, {});
        }
        var available: std.StringHashMapUnmanaged(*const package_lists.PackageRow) = .empty;
        for (lists.Available) |*row| {
            // repository copies come in priority order; keep the first.
            const entry = try available.getOrPut(scratch.allocator(), row.Name);
            if (!entry.found_existing) entry.value_ptr.* = row;
        }

        var sections: std.ArrayListUnmanaged(CategorySection) = .empty;
        for (categories) |cat| {
            var pkgs: std.ArrayListUnmanaged(Package) = .empty;
            for (cat.packages) |name| {
                const row = available.get(name) orelse continue;
                try pkgs.append(alloc, .{
                    .Name = try alloc.dupe(u8, row.Name),
                    .Version = try alloc.dupe(u8, row.Version),
                    .Description = try alloc.dupe(u8, row.Description),
                    .Installed = installed.contains(name),
                });
            }
            if (pkgs.items.len == 0) continue;
            try sections.append(alloc, .{ .name = try alloc.dupe(u8, cat.name), .packages = pkgs.items });
        }
        return sections.items;
    }

    /// The version a card shows: no epoch and no package release.
    fn short_version(v: []const u8) []const u8 {
        var rest = v;
        if (std.mem.indexOfScalar(u8, rest, ':')) |colon| {
            const epoch = rest[0..colon];
            var digits = epoch.len > 0;
            for (epoch) |c| digits = digits and std.ascii.isDigit(c);
            if (digits) rest = rest[colon + 1 ..];
        }
        if (std.mem.lastIndexOfScalar(u8, rest, '-')) |dash| rest = rest[0..dash];
        return rest;
    }

    /// The sections with one more at the end that holds every package once, by name.
    fn with_all(alloc: std.mem.Allocator, sections: []const CategorySection) ![]const CategorySection {
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var packages: std.ArrayListUnmanaged(Package) = .empty;
        for (sections) |section| for (section.packages) |pkg| {
            const entry = try seen.getOrPut(alloc, pkg.Name);
            if (!entry.found_existing) try packages.append(alloc, pkg);
        };
        std.mem.sort(Package, packages.items, {}, struct {
            fn less(_: void, a: Package, b: Package) bool {
                return std.mem.lessThan(u8, a.Name, b.Name);
            }
        }.less);
        const out = try alloc.alloc(CategorySection, sections.len + 1);
        @memcpy(out[0..sections.len], sections);
        out[sections.len] = .{ .name = translations._("All"), .packages = packages.items };
        return out;
    }

    /// The section a chip row opens on: the wanted one by name, else the
    /// first, else none.
    fn active_chip(sections: []const CategorySection, wanted: ?[]const u8) ?usize {
        if (wanted) |name| for (sections, 0..) |section, i| {
            if (std.mem.eql(u8, section.name, name)) return i;
        };
        return if (sections.len > 0) 0 else null;
    }

    /// The selected names in alphabetical order, joined for the selection bar.
    fn selection_summary(alloc: std.mem.Allocator, selection: *const std.StringHashMapUnmanaged(void)) ![:0]u8 {
        const names = try alloc.alloc([]const u8, selection.count());
        defer alloc.free(names);
        var it = selection.keyIterator();
        var i: usize = 0;
        while (it.next()) |key| : (i += 1) names[i] = key.*;
        std.mem.sort([]const u8, names, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        for (names, 0..) |name, n| {
            if (n > 0) try out.appendSlice(alloc, ", ");
            try out.appendSlice(alloc, name);
        }
        return out.toOwnedSliceSentinel(alloc, 0);
    }

    /// covers everything a card shows, so an equal hash needs no new cards.
    fn sections_hash(sections: []const CategorySection) u64 {
        var hasher: std.hash.Wyhash = .init(0);
        for (sections) |section| {
            std.hash.autoHashStrat(&hasher, section.name, .Deep);
            std.hash.autoHash(&hasher, section.packages.len);
            for (section.packages) |pkg| {
                std.hash.autoHashStrat(&hasher, pkg.Name, .Deep);
                std.hash.autoHashStrat(&hasher, pkg.Version, .Deep);
                std.hash.autoHashStrat(&hasher, pkg.Description, .Deep);
                std.hash.autoHash(&hasher, pkg.Installed);
            }
        }
        return hasher.final();
    }

    fn post_result(
        job: LoadJob,
        categories: []CategorySection,
        arena: ?*std.heap.ArenaAllocator,
        resolver: *?IconResolver,
        last: bool,
        failed: bool,
    ) void {
        const result = std.heap.c_allocator.create(LoadResult) catch {
            if (arena) |a| free_arena(a);
            return;
        };
        result.* = .{
            .page = job.page,
            .categories = categories,
            .arena = arena,
            .resolver = resolver.*,
            .generation = job.generation,
            .last = last,
            .failed = failed,
        };
        resolver.* = null;
        _ = glib.idleAdd(&onLoadComplete, result);
    }

    fn free_result(result: *LoadResult) void {
        if (result.resolver) |*resolver| resolver.deinit();
        if (result.arena) |a| free_arena(a);
        std.heap.c_allocator.destroy(result);
    }

    fn free_arena(arena: *std.heap.ArenaAllocator) void {
        arena.deinit();
        std.heap.c_allocator.destroy(arena);
    }

    fn onLoadComplete(data: ?*anyopaque) callconv(.c) c_int {
        const result: *LoadResult = @ptrCast(@alignCast(data.?));
        defer free_result(result);
        const page = result.page;
        const p = page.priv();

        if (result.generation != p.generation) return 0;

        if (result.last) {
            p.loading = false;
            gtk.Widget.setSensitive(p.refresh_button.as(gtk.Widget), 1);
        }
        if (result.resolver) |resolver| {
            p.resolver.deinit();
            p.resolver = resolver;
            result.resolver = null;
        }

        // a failed reload leaves the cards as they are.
        if (result.failed and p.shown_hash != 0) {
            refresh_icons(page);
            p.toast.show(.warning, translations._("Had an issue loading your packages. Check if you have a db lock."));
            return 0;
        }
        if (result.categories.len == 0) {
            if (!result.last) return 0;
            clear_cards(page);
            page.cancel_spinner();
            show_empty(page);
            return 0;
        }

        const hash = sections_hash(result.categories);
        if (hash == p.shown_hash) {
            refresh_icons(page);
            return 0;
        }

        clear_cards(page);
        p.arena = result.arena;
        result.arena = null;
        p.shown_hash = hash;
        buildSections(page, result.categories);
        hide_loading(page);
        return 0;
    }

    fn clear_grid(self: *Self) void {
        const p = self.priv();
        while (gtk.Widget.getFirstChild(p.grid_box.as(gtk.Widget))) |c| gtk.Box.remove(p.grid_box, c);
        p.checks.clearRetainingCapacity();
    }

    /// the cards point into the arena, so both go together.
    fn clear_cards(self: *Self) void {
        const p = self.priv();
        while (gtk.Widget.getFirstChild(p.chip_box.as(gtk.Widget))) |c| gtk.Box.remove(p.chip_box, c);
        clear_grid(self);
        gtk.Widget.setVisible(p.header_row.as(gtk.Widget), 0);
        p.shown_hash = 0;
        p.categories = &.{};
        p.active_category = null;
        if (p.arena) |a| free_arena(a);
        p.arena = null;
    }

    /// Remembers the chip by name, so a reload with new rows opens on it.
    fn set_active(self: *Self, index: ?usize) void {
        const p = self.priv();
        p.active_category = index;
        const i = index orelse return;
        const name = p.categories[i].name;
        if (p.active_name) |old| {
            if (std.mem.eql(u8, old, name)) return;
            std.heap.c_allocator.free(old);
            p.active_name = null;
        }
        p.active_name = std.heap.c_allocator.dupe(u8, name) catch null;
    }

    fn buildSections(self: *Self, sections: []const CategorySection) void {
        const p = self.priv();

        // Prune before the cards are built so every card toggle shows the
        // final state: names installed since the last listing, or gone from
        // it entirely, cannot reach the batch install.
        const arena = p.arena orelse return;
        var installable: std.StringHashMapUnmanaged(void) = .empty;
        for (sections) |cat| {
            for (cat.packages) |*pkg| {
                if (!pkg.Installed) installable.put(arena.allocator(), pkg.Name, {}) catch {};
            }
        }
        finalize_selection(self, &installable);

        const categories = with_all(arena.allocator(), sections) catch sections;
        p.categories = categories;
        gtk.Widget.setVisible(p.header_row.as(gtk.Widget), @intFromBool(categories.len > 0));
        set_active(self, active_chip(categories, p.active_name));

        // One chip per category, in one group.
        var first: ?*gtk.ToggleButton = null;
        for (categories, 0..) |cat, i| {
            var nbuf: [256]u8 = undefined;
            var cbuf: [24]u8 = undefined;
            const chip_content = gtk.Box.new(.horizontal, 8);
            gtk.Box.append(chip_content, gtk.Label.new(c_string.cstr(&nbuf, cat.name)).as(gtk.Widget));
            const count = gtk.Label.new(std.fmt.bufPrintSentinel(&cbuf, "{d}", .{cat.packages.len}, 0) catch "");
            gtk.Widget.addCssClass(count.as(gtk.Widget), "dim-label");
            gtk.Box.append(chip_content, count.as(gtk.Widget));
            const chip = gtk.ToggleButton.new();
            gtk.Button.setChild(chip.as(gtk.Button), chip_content.as(gtk.Widget));
            gtk.Widget.addCssClass(chip.as(gtk.Widget), "chip");
            if (first) |f| gtk.ToggleButton.setGroup(chip, f) else first = chip;
            gobject.Object.setData(chip.as(gobject.Object), "chip-index", @ptrFromInt(i + 1));
            gobject.Object.setData(chip.as(gobject.Object), "page", self);
            if (p.active_category == i) gtk.ToggleButton.setActive(chip, 1);
            _ = gtk.ToggleButton.signals.toggled.connect(chip, ?*anyopaque, &on_chip_toggled, null, .{});
            gtk.Box.append(p.chip_box, chip.as(gtk.Widget));
        }
        gtk.Widget.setVisible(p.chip_box.as(gtk.Widget), @intFromBool(first != null));

        show_category(self);
    }

    /// Null with icons turned off, otherwise whether the icon set is loaded.
    fn icon_state(self: *Self) ?bool {
        return if (runtime.shellyIconsEnabled()) self.priv().resolver.loaded else null;
    }

    fn refresh_icons(self: *Self) void {
        if (self.priv().shown_icons != icon_state(self)) show_category(self);
    }

    /// Rebuilds the one grid for the active chip.
    fn show_category(self: *Self) void {
        const p = self.priv();
        clear_grid(self);
        p.shown_icons = icon_state(self);
        const index = p.active_category orelse return;
        const cat = p.categories[index];

        const flow = gtk.FlowBox.new();
        gtk.FlowBox.setSelectionMode(flow, .none);
        gtk.FlowBox.setColumnSpacing(flow, 6);
        gtk.FlowBox.setRowSpacing(flow, 6);
        gtk.FlowBox.setHomogeneous(flow, 1);
        gtk.FlowBox.setMinChildrenPerLine(flow, 1);
        gtk.FlowBox.setMaxChildrenPerLine(flow, 6);

        for (cat.packages) |*pkg| {
            const child = gtk.FlowBoxChild.new();
            gtk.FlowBoxChild.setChild(child, makeCard(self, pkg));
            // The card takes the focus itself.
            gtk.Widget.setFocusable(child.as(gtk.Widget), 0);
            gtk.FlowBox.append(flow, child.as(gtk.Widget));
        }
        gtk.Box.append(p.grid_box, flow.as(gtk.Widget));
    }

    fn on_chip_toggled(chip: *gtk.ToggleButton, _: ?*anyopaque) callconv(.c) void {
        if (gtk.ToggleButton.getActive(chip) == 0) return;
        const page_ptr = gobject.Object.getData(chip.as(gobject.Object), "page") orelse return;
        const self: *Self = @ptrCast(@alignCast(page_ptr));
        const index_ptr = gobject.Object.getData(chip.as(gobject.Object), "chip-index") orelse return;
        const index = @intFromPtr(index_ptr) - 1;
        const p = self.priv();
        if (p.active_category == index) return;
        set_active(self, index);
        show_category(self);
    }

    /// A recommended app: a toggle that selects it for the batch install,
    /// or, once installed, a plain card with a remove button.
    fn makeCard(self: *Self, pkg: *const Package) *gtk.Widget {
        const p = self.priv();

        const body = gtk.Box.new(.vertical, 8);
        const head = gtk.Box.new(.horizontal, 12);
        // keep the name clear of the badge or remove button in the corner.
        gtk.Widget.setMarginEnd(head.as(gtk.Widget), 28);

        if (runtime.shellyIconsEnabled()) {
            const image = gtk.Image.new();
            if (p.resolver.resolve(pkg.Name)) |path| {
                gtk.Image.setFromFile(image, path);
            } else {
                gtk.Image.setFromIconName(image, "package-x-generic");
            }
            gtk.Image.setPixelSize(image, 48);
            gtk.Widget.setValign(image.as(gtk.Widget), .center);
            gtk.Widget.addCssClass(image.as(gtk.Widget), "icon-dropshadow");
            gtk.Box.append(head, image.as(gtk.Widget));
        }

        const titles = gtk.Box.new(.vertical, 2);
        gtk.Widget.setValign(titles.as(gtk.Widget), .center);
        gtk.Widget.setHexpand(titles.as(gtk.Widget), 1);

        var buf: [256]u8 = undefined;
        const title_label = gtk.Label.new(c_string.cstr(&buf, pkg.Name));
        gtk.Label.setXalign(title_label, 0);
        gtk.Label.setEllipsize(title_label, .end);
        // FlowBox fits cards per row by natural width, so cap the text.
        gtk.Label.setMaxWidthChars(title_label, 18);
        gtk.Widget.addCssClass(title_label.as(gtk.Widget), "heading");
        gtk.Box.append(titles, title_label.as(gtk.Widget));

        var vbuf: [128]u8 = undefined;
        const version_label = gtk.Label.new(c_string.cstr(&vbuf, short_version(pkg.Version)));
        gtk.Label.setXalign(version_label, 0);
        gtk.Label.setEllipsize(version_label, .end);
        gtk.Widget.addCssClass(version_label.as(gtk.Widget), "caption");
        gtk.Widget.addCssClass(version_label.as(gtk.Widget), "dim-label");
        const version_row = gtk.Box.new(.horizontal, 8);
        gtk.Box.append(version_row, version_label.as(gtk.Widget));
        if (pkg.Installed) {
            const tag = gtk.Box.new(.horizontal, 4);
            gtk.Widget.addCssClass(tag.as(gtk.Widget), "caption");
            gtk.Widget.addCssClass(tag.as(gtk.Widget), "status-success");
            gtk.Box.append(tag, gtk.Image.newFromIconName("object-select-symbolic").as(gtk.Widget));
            gtk.Box.append(tag, gtk.Label.new(translations._("Installed")).as(gtk.Widget));
            gtk.Box.append(version_row, tag.as(gtk.Widget));
        }
        gtk.Box.append(titles, version_row.as(gtk.Widget));

        gtk.Box.append(head, titles.as(gtk.Widget));
        gtk.Box.append(body, head.as(gtk.Widget));

        if (pkg.Description.len > 0) {
            var dbuf: [512]u8 = undefined;
            const desc_label = gtk.Label.new(c_string.cstr(&dbuf, pkg.Description));
            gtk.Label.setXalign(desc_label, 0);
            gtk.Label.setWrap(desc_label, 1);
            gtk.Label.setLines(desc_label, 2);
            gtk.Label.setEllipsize(desc_label, .end);
            gtk.Label.setMaxWidthChars(desc_label, 26);
            gtk.Widget.addCssClass(desc_label.as(gtk.Widget), "dim-label");
            gtk.Box.append(body, desc_label.as(gtk.Widget));
        }

        const name: [:0]const u8 = if (p.arena) |a|
            a.allocator().dupeSentinel(u8, pkg.Name, 0) catch ""
        else
            "";

        const overlay = gtk.Overlay.new();
        gtk.Overlay.setChild(overlay, body.as(gtk.Widget));

        var tbuf: [160]u8 = undefined;
        const full_version = c_string.cstr(&tbuf, pkg.Version);

        if (pkg.Installed) {
            const remove_button = gtk.Button.newFromIconName("edit-delete-symbolic");
            gtk.Widget.setHalign(remove_button.as(gtk.Widget), .end);
            gtk.Widget.setValign(remove_button.as(gtk.Widget), .start);
            gtk.Widget.addCssClass(remove_button.as(gtk.Widget), "flat");
            gtk.Widget.addCssClass(remove_button.as(gtk.Widget), "circular");
            gtk.Widget.addCssClass(remove_button.as(gtk.Widget), "rec-remove");
            gtk.Widget.setTooltipText(remove_button.as(gtk.Widget), translations._("Remove package"));
            a11y.setName(remove_button.as(gtk.Widget), translations._("Remove package"));
            gobject.Object.setData(remove_button.as(gobject.Object), "pkg-name", @ptrCast(@constCast(name.ptr)));
            gobject.Object.setData(remove_button.as(gobject.Object), "page", self);
            _ = gtk.Button.signals.clicked.connect(remove_button, ?*anyopaque, &on_remove_clicked, null, .{});
            gtk.Overlay.addOverlay(overlay, remove_button.as(gtk.Widget));

            const card = gtk.Box.new(.vertical, 0);
            gtk.Box.append(card, overlay.as(gtk.Widget));
            gtk.Widget.addCssClass(card.as(gtk.Widget), "rec-card");
            gtk.Widget.setTooltipText(card.as(gtk.Widget), full_version);
            return card.as(gtk.Widget);
        }

        const badge = gtk.Image.newFromIconName("object-select-symbolic");
        gtk.Widget.setHalign(badge.as(gtk.Widget), .end);
        gtk.Widget.setValign(badge.as(gtk.Widget), .start);
        gtk.Widget.addCssClass(badge.as(gtk.Widget), "rec-badge");
        gtk.Overlay.addOverlay(overlay, badge.as(gtk.Widget));

        const card = gtk.ToggleButton.new();
        gtk.Button.setChild(card.as(gtk.Button), overlay.as(gtk.Widget));
        gtk.Widget.addCssClass(card.as(gtk.Widget), "rec-card");
        gtk.Widget.setTooltipText(card.as(gtk.Widget), full_version);
        a11y.setName(card.as(gtk.Widget), pkg.Name);
        gobject.Object.setData(card.as(gobject.Object), "pkg-name", @ptrCast(@constCast(name.ptr)));
        gobject.Object.setData(card.as(gobject.Object), "page", self);
        gtk.ToggleButton.setActive(card, @intFromBool(p.selection.contains(pkg.Name)));
        _ = gtk.ToggleButton.signals.toggled.connect(card, ?*anyopaque, &on_card_toggled, null, .{});
        p.checks.append(std.heap.c_allocator, card) catch {};
        return card.as(gtk.Widget);
    }

    fn on_remove_clicked(button: *gtk.Button, _: ?*anyopaque) callconv(.c) void {
        const page_ptr = gobject.Object.getData(button.as(gobject.Object), "page") orelse return;
        const self: *Self = @ptrCast(@alignCast(page_ptr));
        const name_ptr = gobject.Object.getData(button.as(gobject.Object), "pkg-name") orelse return;
        const name: []const u8 = std.mem.span(@as([*:0]const u8, @ptrCast(name_ptr)));

        const names = [_][]const u8{name};
        const argv = [_][]const u8{ "remove", "standard", name };

        if (support.getWindow(ShellyWindow, self)) |win| {
            win.startTransaction(.{
                .title = "Removing package",
                .argv = &argv,
                .packages = &names,
                .on_complete = &on_transaction_complete,
                .privileged = true,
                .ctx = self,
            });
        }
    }

    /// Builds the CLI argv for a batch install of `names`, mirroring the
    /// Packages page: `install standard` followed by one argument per name.
    /// A name that is already installed is dropped; if that empties the
    /// selection no argv is produced and the caller must not start a
    /// transaction.
    pub fn build_install_argv(
        alloc: std.mem.Allocator,
        names: []const []const u8,
        installed: []const []const u8,
    ) !std.ArrayListUnmanaged([]const u8) {
        var argv = std.ArrayListUnmanaged([]const u8).empty;
        errdefer argv.deinit(alloc);

        for (names) |name| {
            var is_installed = false;
            for (installed) |have| {
                if (std.mem.eql(u8, name, have)) {
                    is_installed = true;
                    break;
                }
            }
            if (!is_installed) try argv.append(alloc, name);
        }
        if (argv.items.len == 0) return argv;

        // a saved listing may not know of a newer install.
        try argv.insertSlice(alloc, 0, &.{ "install", "standard", "--needed" });
        return argv;
    }

    /// Toggled handlers fire for programmatic changes too, so the selection
    /// always follows the card toggles rather than the other way around.
    fn on_card_toggled(check: *gtk.ToggleButton, _: ?*anyopaque) callconv(.c) void {
        const page_ptr = gobject.Object.getData(check.as(gobject.Object), "page") orelse return;
        const self: *Self = @ptrCast(@alignCast(page_ptr));
        const name_ptr = gobject.Object.getData(check.as(gobject.Object), "pkg-name") orelse return;
        const name: []const u8 = std.mem.span(@as([*:0]const u8, @ptrCast(name_ptr)));

        const p = self.priv();
        if (gtk.ToggleButton.getActive(check) != 0) {
            if (p.selection.contains(name)) return;
            const owned = std.heap.c_allocator.dupeSentinel(u8, name, 0) catch return;
            p.selection.put(std.heap.c_allocator, owned, {}) catch {
                std.heap.c_allocator.free(owned);
                return;
            };
        } else if (p.selection.fetchRemove(name)) |entry| {
            free_key(entry.key);
        }
        self.update_action_bar();
    }

    /// Releases a key previously put into the selection map.
    fn free_key(name: []const u8) void {
        const z: [*:0]const u8 = @ptrCast(name.ptr);
        std.heap.c_allocator.free(@constCast(std.mem.span(z)));
    }

    fn clear_selection(self: *Self) void {
        const p = self.priv();
        var it = p.selection.keyIterator();
        while (it.next()) |key| free_key(key.*);
        p.selection.clearRetainingCapacity();
        self.update_action_bar();
    }

    /// Brings the selection in line with a rebuilt listing: only names it
    /// still offers as installable survive. A null set (no cards at all)
    /// clears everything.
    fn finalize_selection(self: *Self, installable: ?*const std.StringHashMapUnmanaged(void)) void {
        const p = self.priv();
        var stale: std.ArrayListUnmanaged([]const u8) = .empty;
        defer stale.deinit(std.heap.c_allocator);

        var it = p.selection.keyIterator();
        while (it.next()) |key| {
            const keep = if (installable) |set| set.contains(key.*) else false;
            if (!keep) stale.append(std.heap.c_allocator, key.*) catch {};
        }
        for (stale.items) |name| {
            _ = p.selection.remove(name);
            free_key(name);
        }
        self.update_action_bar();
    }

    fn update_action_bar(self: *Self) void {
        const p = self.priv();
        const count = p.selection.count();
        gtk.Revealer.setRevealChild(p.selection_revealer, @intFromBool(count > 0));
        // Room for the bar over the last row, only while it shows, so the
        // page does not scroll when everything fits.
        gtk.Widget.setMarginBottom(p.content_box.as(gtk.Widget), if (count > 0) 96 else 8);
        if (count == 0) return;

        var buf: [96]u8 = undefined;
        const text = translations.fillCount(&buf, translations.ngettextCount("{d} app selected", "{d} apps selected", count), count);
        gtk.Label.setLabel(p.selected_label, text);

        const names = selection_summary(std.heap.c_allocator, &p.selection) catch null;
        defer if (names) |n| std.heap.c_allocator.free(n);
        gtk.Label.setLabel(p.selected_names_label, if (names) |n| n.ptr else "");

        var ibuf: [96]u8 = undefined;
        const install = translations.fillCount(&ibuf, translations._("Install {d}"), count);
        gtk.Button.setLabel(p.install_selected_button, install);
    }

    fn on_drag_begin(drag: *gtk.GestureDrag, x: f64, y: f64, self: *Self) callconv(.c) void {
        const p = self.priv();
        p.drag_selects = null;
        p.dragging = false;
        p.drag_x = x;
        p.drag_y = y;
        // A touch drag scrolls the page.
        if (gtk.GestureSingle.getCurrentSequence(drag.as(gtk.GestureSingle)) != null) _ = gtk.Gesture.setState(drag.as(gtk.Gesture), .denied);
    }

    fn on_drag_update(drag: *gtk.GestureDrag, dx: f64, dy: f64, self: *Self) callconv(.c) void {
        const p = self.priv();
        if (!p.dragging) {
            if (gtk.Widget.dragCheckThreshold(p.grid_box.as(gtk.Widget), 0, 0, @intFromFloat(dx), @intFromFloat(dy)) == 0) return;
            _ = gtk.Gesture.setState(drag.as(gtk.Gesture), .claimed);
            p.dragging = true;
        }
        var x: f64 = 0;
        var y: f64 = 0;
        _ = gtk.GestureDrag.getStartPoint(drag, &x, &y);
        x += dx;
        y += dy;
        // A fast drag reports far apart points; visit the cards between them.
        const steps = @max(1, @ceil(std.math.hypot(x - p.drag_x, y - p.drag_y) / 16));
        var i: f64 = 0;
        while (i <= steps) : (i += 1) {
            self.drag_over(std.math.lerp(p.drag_x, x, i / steps), std.math.lerp(p.drag_y, y, i / steps));
        }
        p.drag_x = x;
        p.drag_y = y;
    }

    fn drag_over(self: *Self, x: f64, y: f64) void {
        const p = self.priv();
        // Pick from the page, so cards scrolled away or under the selection
        // bar are not hit.
        const point: graphene.Point = .{ .f_x = @floatCast(x), .f_y = @floatCast(y) };
        var on_page: graphene.Point = undefined;
        if (gtk.Widget.computePoint(p.grid_box.as(gtk.Widget), self.as(gtk.Widget), &point, &on_page) == 0) return;
        const hit = gtk.Widget.pick(self.as(gtk.Widget), on_page.f_x, on_page.f_y, .{}) orelse return;
        if (gtk.Widget.isAncestor(hit, p.grid_box.as(gtk.Widget)) == 0) return;
        const card = gobject.ext.cast(gtk.ToggleButton, gtk.Widget.getAncestor(hit, gtk.ToggleButton.getGObjectType()) orelse return) orelse return;
        const selects = p.drag_selects orelse (gtk.ToggleButton.getActive(card) == 0);
        p.drag_selects = selects;
        gtk.ToggleButton.setActive(card, @intFromBool(selects));
    }

    fn on_clear_selection_clicked(self: *Self) callconv(.c) void {
        const p = self.priv();
        for (p.checks.items) |check| gtk.ToggleButton.setActive(check, 0);
        // Deactivating dropped every name that had a card through
        // on_card_toggled; this sweeps up the rest and the owned keys.
        self.clear_selection();
    }

    fn on_install_selected_clicked(self: *Self) callconv(.c) void {
        const p = self.priv();
        if (p.selection.count() == 0) return;

        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        defer names.deinit(std.heap.c_allocator);
        var it = p.selection.keyIterator();
        while (it.next()) |key| names.append(std.heap.c_allocator, key.*) catch break;

        // No installed lookup here: buildSections already pruned the
        // selection against the data this listing was built from. That can be
        // the saved list, so a package installed elsewhere since then may
        // still be in it until the refresh; --needed skips it.
        var argv = build_install_argv(std.heap.c_allocator, names.items, &.{}) catch return;
        defer argv.deinit(std.heap.c_allocator);
        if (argv.items.len == 0) return;

        if (support.getWindow(ShellyWindow, self)) |win| {
            win.startTransaction(.{
                .title = translations._("Installing packages"),
                .argv = argv.items,
                .packages = names.items,
                .on_complete = &on_transaction_complete,
                .privileged = true,
                .ctx = self,
            });
        }
    }

    fn on_transaction_complete(ctx: *anyopaque, success: bool) void {
        if (!success) return;
        const self: *Self = @ptrCast(@alignCast(ctx));
        const p = self.priv();
        if (!p.loaded) return;
        triggerReload(self, false, false);
    }

    fn triggerReload(self: *Self, force: bool, show_saved: bool) void {
        const p = self.priv();
        p.loading = true;
        p.generation += 1;
        gtk.Widget.setSensitive(p.refresh_button.as(gtk.Widget), 0);

        self.cancel_spinner();
        if (force) {
            clear_cards(self);
            show_loading(self);
        } else if (p.shown_hash == 0) {
            p.spinner_source = glib.timeoutAdd(spinner_delay_ms, &on_spinner_delay, self);
        }

        const job: LoadJob = .{
            .page = self,
            .generation = p.generation,
            .force = force,
            .show_saved = show_saved,
            .load_icons = runtime.shellyIconsEnabled() and !p.resolver.loaded,
        };
        const thread = std.Thread.spawn(.{}, load_worker, .{job}) catch {
            p.loading = false;
            gtk.Widget.setSensitive(p.refresh_button.as(gtk.Widget), 1);
            self.cancel_spinner();
            if (p.shown_hash == 0) show_empty(self);
            return;
        };
        thread.detach();
    }

    fn on_spinner_delay(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Self = @ptrCast(@alignCast(data orelse return 0));
        self.priv().spinner_source = 0;
        show_loading(self);
        return 0;
    }

    fn cancel_spinner(self: *Self) void {
        const p = self.priv();
        if (p.spinner_source == 0) return;
        _ = glib.Source.remove(p.spinner_source);
        p.spinner_source = 0;
    }

    fn on_refresh_clicked(self: *Self) callconv(.c) void {
        triggerReload(self, true, false);
    }

    fn show_loading(self: *Self) void {
        const p = self.priv();
        gtk.Spinner.start(p.loading_spinner);
        gtk.Stack.setVisibleChild(p.recommend_stack, p.loading_page.as(gtk.Widget));
    }

    fn hide_loading(self: *Self) void {
        const p = self.priv();
        self.cancel_spinner();
        gtk.Spinner.stop(p.loading_spinner);
        gtk.Stack.setVisibleChild(p.recommend_stack, p.list_page.as(gtk.Widget));
    }

    fn show_empty(self: *Self) void {
        const p = self.priv();
        finalize_selection(self, null);
        gtk.Spinner.stop(p.loading_spinner);
        gtk.Stack.setVisibleChild(p.recommend_stack, p.empty_page.as(gtk.Widget));
    }

    const template_children = .{
        .{ "page_overlay", @offsetOf(Private, "page_overlay") },
        .{ "refresh_button", @offsetOf(Private, "refresh_button") },
        .{ "recommend_stack", @offsetOf(Private, "recommend_stack") },
        .{ "loading_page", @offsetOf(Private, "loading_page") },
        .{ "loading_spinner", @offsetOf(Private, "loading_spinner") },
        .{ "list_page", @offsetOf(Private, "list_page") },
        .{ "content_box", @offsetOf(Private, "content_box") },
        .{ "empty_page", @offsetOf(Private, "empty_page") },
        .{ "selected_label", @offsetOf(Private, "selected_label") },
        .{ "clear_button", @offsetOf(Private, "clear_button") },
        .{ "install_selected_button", @offsetOf(Private, "install_selected_button") },
        .{ "header_row", @offsetOf(Private, "header_row") },
        .{ "chip_box", @offsetOf(Private, "chip_box") },
        .{ "grid_box", @offsetOf(Private, "grid_box") },
        .{ "selection_revealer", @offsetOf(Private, "selection_revealer") },
        .{ "selected_names_label", @offsetOf(Private, "selected_names_label") },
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
            gtk.Widget.Class.bindTemplateCallbackFull(wc, "on_refresh_clicked", @ptrCast(&on_refresh_clicked));
            gtk.Widget.Class.bindTemplateCallbackFull(wc, "on_clear_selection_clicked", @ptrCast(&on_clear_selection_clicked));
            gtk.Widget.Class.bindTemplateCallbackFull(wc, "on_install_selected_clicked", @ptrCast(&on_install_selected_clicked));
        }

        pub fn as(class: *Class, comptime T: type) *T {
            return gobject.ext.as(T, class);
        }
    };
};

test "build_install_argv installs every selected package in one transaction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var argv = try RecommendPage.build_install_argv(arena.allocator(), &.{ "firefox", "htop" }, &.{});
    defer argv.deinit(arena.allocator());

    try std.testing.expectEqual(@as(usize, 5), argv.items.len);
    try std.testing.expectEqualStrings("install", argv.items[0]);
    try std.testing.expectEqualStrings("standard", argv.items[1]);
    try std.testing.expectEqualStrings("--needed", argv.items[2]);
    try std.testing.expectEqualStrings("firefox", argv.items[3]);
    try std.testing.expectEqualStrings("htop", argv.items[4]);
}

test "build_install_argv drops packages installed since the selection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var argv = try RecommendPage.build_install_argv(
        arena.allocator(),
        &.{ "htop", "neofetch", "git" },
        &.{"neofetch"},
    );
    defer argv.deinit(arena.allocator());

    try std.testing.expectEqual(@as(usize, 5), argv.items.len);
    try std.testing.expectEqualStrings("install", argv.items[0]);
    try std.testing.expectEqualStrings("standard", argv.items[1]);
    try std.testing.expectEqualStrings("--needed", argv.items[2]);
    try std.testing.expectEqualStrings("htop", argv.items[3]);
    try std.testing.expectEqualStrings("git", argv.items[4]);
}

test "build_install_argv declines to start a transaction with nothing to install" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var empty = try RecommendPage.build_install_argv(arena.allocator(), &.{}, &.{});
    defer empty.deinit(arena.allocator());
    try std.testing.expectEqual(@as(usize, 0), empty.items.len);

    var all_installed = try RecommendPage.build_install_argv(arena.allocator(), &.{"htop"}, &.{"htop"});
    defer all_installed.deinit(arena.allocator());
    try std.testing.expectEqual(@as(usize, 0), all_installed.items.len);
}

test "sections hold the first copy of each listed package and its installed state" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const categories = [_]RecommendCategory{
        .{ .name = "Tools", .packages = &.{ "foo", "missing", "bar" } },
        .{ .name = "Empty", .packages = &.{"missing"} },
    };
    const lists: package_lists.PackageLists = .{
        .Available = &.{
            .{ .Name = "foo", .Version = "2-1", .Repository = "first", .Description = "text" },
            .{ .Name = "foo", .Version = "1-1", .Repository = "second" },
            .{ .Name = "bar", .Version = "3-1" },
        },
        .Installed = &.{.{ .Name = "bar" }},
    };
    const sections = try RecommendPage.make_sections(arena.allocator(), &categories, lists);
    try std.testing.expectEqual(@as(usize, 1), sections.len);
    try std.testing.expectEqualStrings("Tools", sections[0].name);
    try std.testing.expectEqual(@as(usize, 2), sections[0].packages.len);
    try std.testing.expectEqualStrings("2-1", sections[0].packages[0].Version);
    try std.testing.expectEqualStrings("text", sections[0].packages[0].Description);
    try std.testing.expect(!sections[0].packages[0].Installed);
    try std.testing.expect(sections[0].packages[1].Installed);
}

test "the section hash follows what a card shows" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const categories = [_]RecommendCategory{.{ .name = "Tools", .packages = &.{"foo"} }};
    const base: package_lists.PackageRow = .{ .Name = "foo", .Version = "1-1", .Description = "text" };
    const hashOf = struct {
        fn run(alloc: std.mem.Allocator, cats: []const RecommendCategory, row: package_lists.PackageRow, installed: bool) !u64 {
            const lists: package_lists.PackageLists = .{
                .Available = &.{row},
                .Installed = if (installed) &.{row} else &.{},
            };
            return RecommendPage.sections_hash(try RecommendPage.make_sections(alloc, cats, lists));
        }
    }.run;

    const expected = try hashOf(arena.allocator(), &categories, base, false);
    try std.testing.expectEqual(expected, try hashOf(arena.allocator(), &categories, base, false));

    var other_repository = base;
    other_repository.Repository = "extra";
    try std.testing.expectEqual(expected, try hashOf(arena.allocator(), &categories, other_repository, false));

    var changed = base;
    changed.Version = "2-1";
    try std.testing.expect(expected != try hashOf(arena.allocator(), &categories, changed, false));
    changed = base;
    changed.Description = "other";
    try std.testing.expect(expected != try hashOf(arena.allocator(), &categories, changed, false));
    try std.testing.expect(expected != try hashOf(arena.allocator(), &categories, base, true));
    const renamed = [_]RecommendCategory{.{ .name = "Other", .packages = &.{"foo"} }};
    try std.testing.expect(expected != try hashOf(arena.allocator(), &renamed, base, false));
}

test "short_version drops the epoch and package release" {
    try std.testing.expectEqualStrings("5.3.0", RecommendPage.short_version("17:5.3.0-1"));
    try std.testing.expectEqualStrings("5.6.2", RecommendPage.short_version("2:5.6.2-2.1"));
    try std.testing.expectEqualStrings("161.0", RecommendPage.short_version("161.0-1.1"));
    try std.testing.expectEqualStrings("1.0", RecommendPage.short_version("1.0"));
}

fn test_section(name: []const u8) RecommendPage.CategorySection {
    return .{ .name = name, .packages = &.{} };
}

test "with_all ends with every package once, by name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tools = [_]Package{ .{ .Name = "krita" }, .{ .Name = "foo" } };
    var more = [_]Package{ .{ .Name = "foo" }, .{ .Name = "bar" } };
    const sections = try RecommendPage.with_all(arena.allocator(), &.{
        .{ .name = "Tools", .packages = &tools },
        .{ .name = "More", .packages = &more },
    });
    try std.testing.expectEqual(3, sections.len);
    try std.testing.expectEqualStrings("Tools", sections[0].name);
    const all = sections[2].packages;
    try std.testing.expectEqual(3, all.len);
    try std.testing.expectEqualStrings("bar", all[0].Name);
    try std.testing.expectEqualStrings("foo", all[1].Name);
    try std.testing.expectEqualStrings("krita", all[2].Name);
}

test "active_chip keeps the wanted category by name" {
    const sections = [_]RecommendPage.CategorySection{ test_section("A"), test_section("B"), test_section("C") };
    try std.testing.expectEqual(@as(?usize, 2), RecommendPage.active_chip(&sections, "C"));
}

test "active_chip falls back to the first chip" {
    const sections = [_]RecommendPage.CategorySection{ test_section("A"), test_section("B") };
    try std.testing.expectEqual(@as(?usize, 0), RecommendPage.active_chip(&sections, "gone"));
    try std.testing.expectEqual(@as(?usize, 0), RecommendPage.active_chip(&sections, null));
    try std.testing.expectEqual(@as(?usize, null), RecommendPage.active_chip(&.{}, null));
}

test "selection_summary lists sorted names" {
    var selection: std.StringHashMapUnmanaged(void) = .empty;
    defer selection.deinit(std.testing.allocator);
    for ([_][]const u8{ "krita", "blender", "gimp" }) |name| try selection.put(std.testing.allocator, name, {});
    const summary = try RecommendPage.selection_summary(std.testing.allocator, &selection);
    defer std.testing.allocator.free(summary);
    try std.testing.expectEqualStrings("blender, gimp, krita", summary);
}
