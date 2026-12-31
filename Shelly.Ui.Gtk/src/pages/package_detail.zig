const std = @import("std");
const bindings = @import("Shelly_Ui_Gtk");
const gtk = bindings.gtk;
const gio = bindings.gio;
const glib = bindings.glib;
const gobject = bindings.gobject;
const c_string = @import("../helpers/c_string.zig");
const linkMarkup = @import("../helpers/link_markup.zig").linkMarkup;
const support = @import("support.zig");
const runtime = @import("../services/runtime.zig");
const ShellyCli = @import("../services/shelly_cli.zig").ShellyCli;
const Package = @import("../models/packages.zig").Package;
const packageName = @import("../models/packages.zig").packageName;
const SizeConverter = @import("../helpers/size_converts.zig").SizeConverter;
const ShellyWindow = @import("../shelly_window.zig").ShellyWindow;
const Option = @import("../services/shelly_operation.zig").Option;
const MultiSelectDialog = @import("../dialog/page/multiselect.zig").MultiSelectDialog;
const translations = @import("../helpers/translations.zig");
const a11y = @import("../helpers/a11y.zig");

pub const PackageDetail = extern struct {
    parent_instance: Parent,
    const Self = @This();
    pub const Parent = gtk.Box;
    const resource_path = "/com/shellyorg/shelly/ui/package_detail.ui";

    const Private = struct {
        content_box: *gtk.Box,
        icon: *gtk.Image,
        name_label: *gtk.Label,
        description_label: *gtk.Label,
        spec_box: *gtk.Box,
        sections_box: *gtk.Box,

        reinstall_action: *gio.SimpleAction,
        add_ignore_action: *gio.SimpleAction,
        add_hold_action: *gio.SimpleAction,
        add_explicit_action: *gio.SimpleAction,
        mark_dependency_action: *gio.SimpleAction,
        install_opt_deps_action: *gio.SimpleAction,

        current_package: ?Package,

        back_button: *gtk.Button,
        actions_button: *gtk.MenuButton,

        debounce_source: c_uint,
        base_installed: bool,
        update: ?Package,
        nav_stack: std.ArrayListUnmanaged([]const u8),
        pending_name: [256]u8,
        pending_len: usize,
        generation: u64,
        arena: ?*std.heap.ArenaAllocator,
        var offset: c_int = 0;
    };

    pub const getGObjectType = gobject.ext.defineClass(Self, .{
        .name = "ShellyPackageDetail",
        .instanceInit = &init,
        .classInit = &Class.init,
        .parent_class = &Class.parent,
        .private = .{ .Type = Private, .offset = &Private.offset },
    });

    fn priv(self: *Self) *Private {
        return gobject.ext.impl_helpers.getPrivate(self, Private, Private.offset);
    }

    pub fn as(self: *Self, comptime T: type) *T {
        return gobject.ext.as(T, self);
    }

    fn init(self: *Self, _: *Class) callconv(.c) void {
        gtk.Widget.initTemplate(self.as(gtk.Widget));
        const p = self.priv();
        p.generation = 0;
        p.arena = null;
        p.debounce_source = 0;
        p.pending_len = 0;
        p.current_package = null;
        p.update = null;

        const group = gio.SimpleActionGroup.new();

        p.reinstall_action = addAction(self, group, "reinstall", &onReinstall);
        p.add_ignore_action = addAction(self, group, "addignore", &onAddIgnore);
        p.add_hold_action = addAction(self, group, "addhold", &onAddHold);
        p.add_explicit_action = addAction(self, group, "addexplicit", &onAddExplicit);
        p.mark_dependency_action = addAction(self, group, "dependency", &onMarkDependency);
        p.install_opt_deps_action = addAction(self, group, "installoptdeps", &onInstallOptDeps);

        gtk.Widget.insertActionGroup(self.as(gtk.Widget), "detail", group.as(gio.ActionGroup));
        _ = gtk.Button.signals.clicked.connect(p.back_button, *Self, &onBackClicked, self, .{});
        group.as(gobject.Object).unref();
    }

    fn addAction(
        self: *Self,
        group: *gio.SimpleActionGroup,
        name: [:0]const u8,
        handler: *const fn (*gio.SimpleAction, ?*glib.Variant, *Self) callconv(.c) void,
    ) *gio.SimpleAction {
        const action = gio.SimpleAction.new(name, null);
        _ = gio.SimpleAction.signals.activate.connect(action, *Self, handler, self, .{});
        gio.ActionMap.addAction(group.as(gio.ActionMap), action.as(gio.Action));
        action.as(gobject.Object).unref(); // group holds the ref now
        return action;
    }

    pub fn new() *Self {
        return gobject.ext.newInstance(Self, .{});
    }

    pub fn showPackage(self: *Self, name: []const u8, is_installed: bool, icon_path: ?[:0]const u8) void {
        const p = self.priv();
        self.clearUpdate();
        p.base_installed = is_installed;
        self.showPackageInternal(name, is_installed, icon_path);
        updateNav(self);
    }

    /// shows an update from the update check, because a lookup by name returns
    /// the installed version. `package` must stay valid until `clearUpdate`.
    pub fn showUpdate(self: *Self, package: Package) void {
        const p = self.priv();
        clearNavStack(self);
        p.update = package;
        p.base_installed = false;
        self.showPackageInternal(package.Name, false, null);
        updateNav(self);
    }

    pub fn clearUpdate(self: *Self) void {
        clearNavStack(self);
        self.priv().update = null;
    }

    /// the package the pane was opened for, below any dependency it moved to.
    pub fn rootTarget(self: *Self) []const u8 {
        const p = self.priv();
        if (p.nav_stack.items.len > 0) return p.nav_stack.items[0];
        return p.pending_name[0..p.pending_len];
    }

    /// shows that package's new state, unless the pane moved to a dependency.
    pub fn refreshPackage(self: *Self, name: []const u8, is_installed: bool, icon_path: ?[:0]const u8) void {
        const p = self.priv();
        if (p.nav_stack.items.len > 0) {
            p.base_installed = is_installed;
            return;
        }
        self.showPackage(name, is_installed, icon_path);
    }

    fn showPackageInternal(self: *Self, name: []const u8, is_installed: bool, icon_path: ?[:0]const u8) void {
        const p = self.priv();
        const len = @min(name.len, p.pending_name.len);
        @memset(&p.pending_name, 0);
        @memcpy(p.pending_name[0..len], name[0..len]);
        p.pending_len = len;
        const icons_on = runtime.shellyIconsEnabled();
        gtk.Widget.setVisible(p.icon.as(gtk.Widget), @intFromBool(icons_on));
        if (icons_on) {
            if (icon_path) |path| {
                gtk.Image.setFromFile(p.icon, path);
            } else {
                gtk.Image.setFromIconName(p.icon, "package-x-generic");
            }
        }
        var buf: [256]u8 = undefined;
        gtk.Label.setLabel(p.name_label, c_string.cstr(&buf, packageName(name)));
        gtk.Label.setLabel(p.description_label, translations._("Loading..."));
        clearBox(p.spec_box);
        clearBox(p.sections_box);
        gio.SimpleAction.setEnabled(p.reinstall_action, @intFromBool(is_installed));
        gio.SimpleAction.setEnabled(p.add_explicit_action, @intFromBool(is_installed));
        gio.SimpleAction.setEnabled(p.mark_dependency_action, @intFromBool(is_installed));
        gio.SimpleAction.setEnabled(p.add_hold_action, @intFromBool(is_installed));
        gio.SimpleAction.setEnabled(p.install_opt_deps_action, 0);
        if (p.debounce_source != 0) {
            _ = glib.Source.remove(p.debounce_source);
            p.debounce_source = 0;
        }
        if (p.nav_stack.items.len == 0) {
            if (p.update) |package| {
                p.generation += 1;
                populate(self, package);
                return;
            }
        }
        p.debounce_source = glib.timeoutAdd(150, &onDebounce, self);
    }

    fn onDebounce(data: ?*anyopaque) callconv(.c) c_int {
        const self: *Self = @ptrCast(@alignCast(data.?));
        const p = self.priv();
        p.debounce_source = 0;

        const name = p.pending_name[0..p.pending_len];

        p.generation += 1;
        const gen = p.generation;

        const name_copy = std.heap.c_allocator.dupe(u8, name) catch return 0;
        const thread = std.Thread.spawn(.{}, worker, .{ self, name_copy, gen }) catch {
            std.heap.c_allocator.free(name_copy);
            return 0;
        };
        thread.detach();

        return 0;
    }

    fn worker(page: *Self, name: []const u8, gen: u64) void {
        defer std.heap.c_allocator.free(name);

        const arena_ptr = std.heap.c_allocator.create(std.heap.ArenaAllocator) catch return;
        arena_ptr.* = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        const alloc = arena_ptr.allocator();

        var threaded: std.Io.Threaded = .init(alloc, .{});
        defer threaded.deinit();
        const cli = ShellyCli{ .allocator = alloc, .io = threaded.io() };

        const parsed = cli.get_package_details(name) catch {
            arena_ptr.deinit();
            std.heap.c_allocator.destroy(arena_ptr);
            return;
        };

        postResult(page, parsed.value, arena_ptr, gen);
    }

    const Result = struct { page: *Self, package: Package, arena: *std.heap.ArenaAllocator, generation: u64 };

    fn postResult(page: *Self, package: Package, arena: *std.heap.ArenaAllocator, gen: u64) void {
        const r = std.heap.c_allocator.create(Result) catch {
            arena.deinit();
            std.heap.c_allocator.destroy(arena);
            return;
        };
        r.* = .{ .page = page, .package = package, .arena = arena, .generation = gen };
        _ = glib.idleAdd(&onComplete, r);
    }

    fn onComplete(data: ?*anyopaque) callconv(.c) c_int {
        const r: *Result = @ptrCast(@alignCast(data.?));
        defer std.heap.c_allocator.destroy(r);
        const p = r.page.priv();

        if (r.generation != p.generation) {
            r.arena.deinit();
            std.heap.c_allocator.destroy(r.arena);
            return 0;
        }

        if (p.arena) |old| {
            old.deinit();
            std.heap.c_allocator.destroy(old);
        }
        p.arena = r.arena;
        p.current_package = r.package;
        gio.SimpleAction.setEnabled(p.install_opt_deps_action, @intFromBool(r.package.OptDepends.len > 0));
        populate(r.page, r.package);
        return 0;
    }

    fn populate(self: *Self, package: Package) void {
        const p = self.priv();
        var buf: [512]u8 = undefined;

        gtk.Label.setLabel(p.name_label, c_string.cstr(&buf, package.Name));
        p.name_label.setSelectable(1);
        gtk.Label.setLabel(p.description_label, c_string.cstr(&buf, package.Description));
        p.description_label.setSelectable(1);

        var sbuf: [32]u8 = undefined;

        clearBox(p.spec_box);
        addSpecRow(p.spec_box, translations._("Version"), package.Version);
        if (package.Installed) {
            var origin_buf: [256]u8 = undefined;
            const origin = package.InstalledFrom orelse translations._("Unknown");
            const origin_text = if (package.InstalledFromInferred)
                std.fmt.bufPrint(&origin_buf, "{s} ({s})", .{ origin, translations._("inferred") }) catch origin
            else
                origin;
            addSpecRow(p.spec_box, translations._("Installed From"), origin_text);
        } else {
            addSpecRow(p.spec_box, translations._("Repository"), package.Repository);
        }
        if (package.InstalledSize > 0 or p.update == null) addSpecRow(p.spec_box, translations._("Installed Size"), SizeConverter.convert_null_term(&sbuf, package.InstalledSize));
        if (package.DownloadSize > 0) addSpecSize(p.spec_box, translations._("Download Size"), package.DownloadSize);
        if (package.BuildDate.len > 0) addSpecRow(p.spec_box, translations._("Build Date"), package.BuildDate);
        if (package.InstallReason.len > 0) addSpecRow(p.spec_box, translations._("Install Reason"), package.InstallReason);

        if (package.Url) |u| if (u.len > 0) addUrlSpecRow(p.spec_box, translations._("URL"), u);

        clearBox(p.sections_box);
        var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        if (package.AvailableFrom.len > 1 or (package.Installed and package.AvailableFrom.len > 0)) {
            var copies: std.ArrayListUnmanaged([]const u8) = .empty;
            for (package.AvailableFrom) |copy| {
                const text = std.fmt.allocPrint(alloc, "{s} {s}", .{ copy.Repository, copy.Version }) catch continue;
                copies.append(alloc, text) catch continue;
            }
            addSpecList(p.spec_box, alloc, translations._("Available From"), copies.items);
        }

        addSpecList(p.spec_box, alloc, translations._("Licenses"), package.Licenses);
        addSpecList(p.spec_box, alloc, translations._("Provides"), package.Provides);
        addSpecList(p.spec_box, alloc, translations._("Conflicts"), package.Conflicts);

        addListSection(p.sections_box, self, translations._("Depends"), package.Depends, null);
        addListSection(
            p.sections_box,
            self,
            translations._("Optional Depends"),
            package.OptDepends,
            package.OptDependsInstalled,
        );
        addListSection(p.sections_box, self, translations._("Required By"), package.RequiredBy, null);
    }

    fn addSpecRow(box: *gtk.Box, label: []const u8, value: []const u8) void {
        var lbuf: [64]u8 = undefined;
        var vbuf: [512]u8 = undefined;
        const row = gtk.Box.new(.horizontal, 8);
        gtk.Widget.setMarginTop(row.as(gtk.Widget), 10);
        gtk.Widget.setMarginBottom(row.as(gtk.Widget), 10);
        gtk.Widget.addCssClass(row.as(gtk.Widget), "spec-row");
        const key = gtk.Label.new(c_string.cstr(&lbuf, label));
        gtk.Widget.setHalign(key.as(gtk.Widget), .start);
        gtk.Label.setXalign(key, 0);
        gtk.Widget.addCssClass(key.as(gtk.Widget), "dim-label");
        gtk.Box.append(row, key.as(gtk.Widget));
        const val = gtk.Label.new(c_string.cstr(&vbuf, value));
        gtk.Widget.setHalign(val.as(gtk.Widget), .end);
        gtk.Widget.setHexpand(val.as(gtk.Widget), 1);
        gtk.Label.setXalign(val, 1);
        gtk.Label.setEllipsize(val, .end);
        gtk.Label.setSelectable(val, 1);
        gtk.Widget.addCssClass(val.as(gtk.Widget), "spec-value");
        gtk.Box.append(row, val.as(gtk.Widget));
        gtk.Box.append(box, row.as(gtk.Widget));
    }

    fn addUrlSpecRow(box: *gtk.Box, label: []const u8, value: []const u8) void {
        var lbuf: [64]u8 = undefined;
        const row = gtk.Box.new(.horizontal, 8);
        gtk.Widget.setMarginTop(row.as(gtk.Widget), 10);
        gtk.Widget.setMarginBottom(row.as(gtk.Widget), 10);
        gtk.Widget.addCssClass(row.as(gtk.Widget), "spec-row");
        const key = gtk.Label.new(c_string.cstr(&lbuf, label));
        gtk.Widget.setHalign(key.as(gtk.Widget), .start);
        gtk.Label.setXalign(key, 0);
        gtk.Widget.addCssClass(key.as(gtk.Widget), "dim-label");
        gtk.Box.append(row, key.as(gtk.Widget));
        const val = gtk.Label.new(null);
        const markup = linkMarkup(std.heap.c_allocator, value) catch return;
        defer std.heap.c_allocator.free(markup);
        gtk.Label.setMarkup(val, markup);
        gtk.Widget.setHalign(val.as(gtk.Widget), .end);
        gtk.Widget.setHexpand(val.as(gtk.Widget), 1);
        gtk.Label.setXalign(val, 1);
        gtk.Label.setEllipsize(val, .end);
        gtk.Label.setSelectable(val, 1);
        gtk.Box.append(row, val.as(gtk.Widget));
        gtk.Box.append(box, row.as(gtk.Widget));
    }

    fn addSpecList(box: *gtk.Box, allocator: std.mem.Allocator, label: []const u8, items: []const []const u8) void {
        if (items.len == 0) return;
        var joined: std.ArrayListUnmanaged(u8) = .empty;
        defer joined.deinit(allocator);
        for (items, 0..) |item, i| {
            if (i > 0) joined.appendSlice(allocator, ", ") catch return;
            joined.appendSlice(allocator, item) catch return;
        }
        joined.append(allocator, 0) catch return;
        const value: [:0]const u8 = joined.items[0 .. joined.items.len - 1 :0];
        addUrlSpecRowRaw(box, label, value);
    }

    fn addUrlSpecRowRaw(box: *gtk.Box, label: []const u8, value: [:0]const u8) void {
        var lbuf: [64]u8 = undefined;
        const row = gtk.Box.new(.horizontal, 8);
        gtk.Widget.setMarginTop(row.as(gtk.Widget), 10);
        gtk.Widget.setMarginBottom(row.as(gtk.Widget), 10);
        gtk.Widget.addCssClass(row.as(gtk.Widget), "spec-row");
        const key = gtk.Label.new(c_string.cstr(&lbuf, label));
        gtk.Widget.setHalign(key.as(gtk.Widget), .start);
        gtk.Widget.setValign(key.as(gtk.Widget), .start);
        gtk.Label.setXalign(key, 0);
        gtk.Widget.addCssClass(key.as(gtk.Widget), "dim-label");
        gtk.Box.append(row, key.as(gtk.Widget));
        const val = gtk.Label.new(value);
        gtk.Widget.setHalign(val.as(gtk.Widget), .end);
        gtk.Widget.setHexpand(val.as(gtk.Widget), 1);
        gtk.Label.setXalign(val, 1);
        gtk.Label.setWrap(val, 1);
        gtk.Label.setJustify(val, .right);
        gtk.Label.setSelectable(val, 1);
        gtk.Widget.addCssClass(val.as(gtk.Widget), "spec-value");
        gtk.Box.append(row, val.as(gtk.Widget));
        gtk.Box.append(box, row.as(gtk.Widget));
    }

    fn addListSection(
        box: *gtk.Box,
        page: *PackageDetail,
        title: []const u8,
        items: []const []const u8,
        installed_states: ?[]const bool,
    ) void {
        if (items.len == 0) return;

        var buf: [64]u8 = undefined;
        const header = std.fmt.bufPrintSentinel(&buf, "{s} ({d})", .{ title, items.len }, 0) catch translations._("Section");
        const expander = gtk.Expander.new(header);
        gtk.Expander.setExpanded(expander, 0);
        gtk.Widget.addCssClass(expander.as(gtk.Widget), "spec-expander");

        const list = gtk.Box.new(.vertical, 0);
        gtk.Widget.setMarginStart(list.as(gtk.Widget), 8);

        for (items, 0..) |item, index| {
            const dep_name = stripVersion(item);
            const is_installed = if (installed_states) |states|
                index < states.len and states[index]
            else
                false;

            const navigable = std.mem.indexOf(u8, dep_name, ".so") == null and dep_name.len > 0;

            if (navigable) {
                const row_btn = gtk.Button.new();
                gtk.Widget.addCssClass(row_btn.as(gtk.Widget), "flat");
                gtk.Widget.addCssClass(row_btn.as(gtk.Widget), "dep-row");
                gtk.Widget.setHalign(row_btn.as(gtk.Widget), .fill);
                var ibuf: [256]u8 = undefined;
                const lbl = gtk.Label.new(c_string.cstr(&ibuf, item));
                gtk.Widget.setHalign(lbl.as(gtk.Widget), .start);
                gtk.Widget.setHexpand(lbl.as(gtk.Widget), 1);
                gtk.Label.setXalign(lbl, 0);
                gtk.Label.setEllipsize(lbl, .end);
                gtk.Widget.addCssClass(lbl.as(gtk.Widget), "spec-value");
                const row_content = gtk.Box.new(.horizontal, 8);
                gtk.Box.append(row_content, lbl.as(gtk.Widget));
                appendInstalledIndicator(row_content, is_installed);
                gtk.Button.setChild(row_btn, row_content.as(gtk.Widget));
                const name_owned = std.heap.c_allocator.dupeSentinel(u8, dep_name, 0) catch continue;
                gobject.Object.setDataFull(row_btn.as(gobject.Object), "dep-name", name_owned.ptr, &freeDepName);
                gobject.Object.setData(row_btn.as(gobject.Object), "page", page);
                _ = gtk.Button.signals.clicked.connect(row_btn, ?*anyopaque, &onDepClicked, null, .{});
                gtk.Box.append(list, row_btn.as(gtk.Widget));
            } else {
                const row = gtk.Box.new(.horizontal, 8);
                var ibuf: [256]u8 = undefined;
                const lbl = gtk.Label.new(c_string.cstr(&ibuf, item));
                gtk.Widget.setHalign(lbl.as(gtk.Widget), .start);
                gtk.Widget.setHexpand(lbl.as(gtk.Widget), 1);
                gtk.Label.setXalign(lbl, 0);
                gtk.Label.setEllipsize(lbl, .end);
                gtk.Label.setSelectable(lbl, 1);
                gtk.Widget.addCssClass(lbl.as(gtk.Widget), "spec-value");
                gtk.Widget.addCssClass(lbl.as(gtk.Widget), "dim-label");
                gtk.Widget.addCssClass(lbl.as(gtk.Widget), "dep-row-static");
                gtk.Box.append(row, lbl.as(gtk.Widget));
                appendInstalledIndicator(row, is_installed);
                gtk.Box.append(list, row.as(gtk.Widget));
            }
        }

        if (items.len > 8) {
            const scroll = gtk.ScrolledWindow.new();
            gtk.ScrolledWindow.setChild(scroll, list.as(gtk.Widget));
            gtk.ScrolledWindow.setPolicy(scroll, .never, .automatic);
            gtk.ScrolledWindow.setMinContentHeight(scroll, 200);
            gtk.ScrolledWindow.setMaxContentHeight(scroll, 300);
            gtk.ScrolledWindow.setPropagateNaturalHeight(scroll, 0);
            gtk.Expander.setChild(expander, scroll.as(gtk.Widget));
        } else {
            gtk.Expander.setChild(expander, list.as(gtk.Widget));
        }

        gtk.Box.append(box, expander.as(gtk.Widget));
    }

    fn appendInstalledIndicator(row: *gtk.Box, installed: bool) void {
        if (!installed) return;
        const icon = gtk.Image.newFromIconName("object-select-symbolic");
        gtk.Widget.setTooltipText(icon.as(gtk.Widget), translations._("Installed"));
        a11y.setName(icon.as(gtk.Widget), translations._("Installed"));
        gtk.Box.append(row, icon.as(gtk.Widget));
    }

    fn freeDepName(ptr: ?*anyopaque) callconv(.c) void {
        const p: [*:0]u8 = @ptrCast(ptr orelse return);
        std.heap.c_allocator.free(std.mem.span(p));
    }

    fn onDepClicked(button: *gtk.Button, _: ?*anyopaque) callconv(.c) void {
        const name_ptr = gobject.Object.getData(button.as(gobject.Object), "dep-name") orelse return;
        const name: [*:0]const u8 = @ptrCast(name_ptr);
        const page_ptr = gobject.Object.getData(button.as(gobject.Object), "page") orelse return;
        const self: *PackageDetail = @ptrCast(@alignCast(page_ptr));
        self.navigateToDep(std.mem.span(name));
    }

    fn navigateToDep(self: *Self, name: []const u8) void {
        const p = self.priv();

        const current = p.pending_name[0..p.pending_len];
        const owned = std.heap.c_allocator.dupe(u8, current) catch return;
        p.nav_stack.append(std.heap.c_allocator, owned) catch {
            std.heap.c_allocator.free(owned);
            return;
        };
        self.showPackageInternal(name, false, null);
        updateNav(self);
    }

    fn onBackClicked(_: *gtk.Button, self: *Self) callconv(.c) void {
        const p = self.priv();
        const prev = p.nav_stack.pop() orelse return;
        defer std.heap.c_allocator.free(prev);

        const at_root_after = p.nav_stack.items.len == 0;
        const installed = if (at_root_after) p.base_installed else false;
        self.showPackageInternal(prev, installed, null);
        updateNav(self);
    }

    fn updateNav(self: *Self) void {
        const p = self.priv();
        const at_root = p.nav_stack.items.len == 0;
        gtk.Widget.setVisible(p.back_button.as(gtk.Widget), @intFromBool(!at_root));
        gtk.Widget.setVisible(p.actions_button.as(gtk.Widget), @intFromBool(at_root and p.update == null));
    }

    fn clearNavStack(self: *Self) void {
        const p = self.priv();
        for (p.nav_stack.items) |name| std.heap.c_allocator.free(name);
        p.nav_stack.clearRetainingCapacity();
    }

    fn stripVersion(item: []const u8) []const u8 {
        const desc_end = std.mem.indexOfScalar(u8, item, ':') orelse item.len;
        var name = std.mem.trim(u8, item[0..desc_end], " ");

        const ops = [_][]const u8{ ">=", "<=", "=", ">", "<" };
        var cut: usize = name.len;
        for (ops) |op| {
            if (std.mem.indexOf(u8, name, op)) |idx| {
                if (idx < cut) cut = idx;
            }
        }
        return std.mem.trim(u8, name[0..cut], " ");
    }

    fn addSpecSize(box: *gtk.Box, label: []const u8, bytes: i64) void {
        var buf: [32]u8 = undefined;
        const formatted = SizeConverter.convert_null_term(&buf, bytes);
        addSpecRow(box, label, formatted);
    }

    fn onReinstall(_: *gio.SimpleAction, _: ?*glib.Variant, self: *Self) callconv(.c) void {
        const p = self.priv();

        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(std.heap.c_allocator);
        argv.append(std.heap.c_allocator, "install") catch return;
        argv.append(std.heap.c_allocator, "standard") catch return;
        argv.append(std.heap.c_allocator, p.pending_name[0..p.pending_len]) catch return;

        if (support.getWindow(ShellyWindow, self)) |win| {
            win.startTransaction(.{
                .title = translations._("Reinstalling package"),
                .argv = argv.items,
                .packages = &.{p.pending_name[0..p.pending_len]},
                .on_complete = &onActionComplete,
                .privileged = true,
                .ctx = self,
            });
        }
    }

    fn onAddIgnore(_: *gio.SimpleAction, _: ?*glib.Variant, self: *Self) callconv(.c) void {
        const p = self.priv();

        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(std.heap.c_allocator);
        argv.append(std.heap.c_allocator, "mark") catch return;
        argv.append(std.heap.c_allocator, "ignore") catch return;
        argv.append(std.heap.c_allocator, "--add") catch return;
        argv.append(std.heap.c_allocator, packageName(p.pending_name[0..p.pending_len])) catch return;

        if (support.getWindow(ShellyWindow, self)) |win| {
            win.startTransaction(.{
                .title = translations._("Adding to package ignore"),
                .argv = argv.items,
                .packages = &.{packageName(p.pending_name[0..p.pending_len])},
                .on_complete = &onActionComplete,
                .privileged = true,
                .ctx = self,
            });
        }
    }

    fn onAddHold(_: *gio.SimpleAction, _: ?*glib.Variant, self: *Self) callconv(.c) void {
        const p = self.priv();

        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(std.heap.c_allocator);
        argv.append(std.heap.c_allocator, "mark") catch return;
        argv.append(std.heap.c_allocator, "hold") catch return;
        argv.append(std.heap.c_allocator, "--add") catch return;
        argv.append(std.heap.c_allocator, packageName(p.pending_name[0..p.pending_len])) catch return;

        if (support.getWindow(ShellyWindow, self)) |win| {
            win.startTransaction(.{
                .title = translations._("Adding to package to hold"),
                .argv = argv.items,
                .packages = &.{packageName(p.pending_name[0..p.pending_len])},
                .on_complete = &onActionComplete,
                .privileged = true,
                .ctx = self,
            });
        }
    }

    fn onAddExplicit(_: *gio.SimpleAction, _: ?*glib.Variant, self: *Self) callconv(.c) void {
        const p = self.priv();

        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(std.heap.c_allocator);
        argv.append(std.heap.c_allocator, "mark") catch return;
        argv.append(std.heap.c_allocator, "explicit") catch return;
        argv.append(std.heap.c_allocator, packageName(p.pending_name[0..p.pending_len])) catch return;

        if (support.getWindow(ShellyWindow, self)) |win| {
            win.startTransaction(.{
                .title = translations._("Making Package Explicit"),
                .argv = argv.items,
                .packages = &.{packageName(p.pending_name[0..p.pending_len])},
                .on_complete = &onActionComplete,
                .privileged = true,
                .ctx = self,
            });
        }
    }

    fn onMarkDependency(_: *gio.SimpleAction, _: ?*glib.Variant, self: *Self) callconv(.c) void {
        const p = self.priv();

        var argv: std.ArrayListUnmanaged([]const u8) = .empty;
        defer argv.deinit(std.heap.c_allocator);
        argv.append(std.heap.c_allocator, "mark") catch return;
        argv.append(std.heap.c_allocator, "dependency") catch return;
        argv.append(std.heap.c_allocator, packageName(p.pending_name[0..p.pending_len])) catch return;

        if (support.getWindow(ShellyWindow, self)) |win| {
            win.startTransaction(.{
                .title = translations._("Making Package Dependency"),
                .argv = argv.items,
                .packages = &.{packageName(p.pending_name[0..p.pending_len])},
                .on_complete = &onActionComplete,
                .privileged = true,
                .ctx = self,
            });
        }
    }

    fn onInstallOptDeps(_: *gio.SimpleAction, _: ?*glib.Variant, self: *Self) callconv(.c) void {
        const p = self.priv();
        const pkg = p.current_package orelse return;
        if (pkg.OptDepends.len == 0) return;

        const alloc = (p.arena orelse return).allocator();

        const options = alloc.alloc(Option, pkg.OptDepends.len) catch return;
        for (pkg.OptDepends, 0..) |dep, i| {
            const is_inst = i < pkg.OptDependsInstalled.len and pkg.OptDependsInstalled[i];
            options[i] = .{
                .index = i,
                .name = stripVersion(dep),
                .description = blk: {
                    const colon = std.mem.indexOfScalar(u8, dep, ':') orelse break :blk "";
                    break :blk std.mem.trim(u8, dep[colon + 1 ..], " ");
                },
                .is_installed = is_inst,
                .is_selected = false,
            };
        }

        const dialog = MultiSelectDialog.new(
            alloc,
            translations._("Select Optional Dependencies to Install"),
            translations._("Cancel"),
            options,
            &onOptDepsResponse,
            self,
        );
        gtk.Widget.setHexpand(dialog.as(gtk.Widget), 1);
        gtk.Widget.setVexpand(dialog.as(gtk.Widget), 1);

        if (support.getWindow(ShellyWindow, self)) |win| {
            win.showLockout(dialog.as(gtk.Widget));
        }
    }

    fn onOptDepsResponse(ctx: ?*anyopaque, confirmed: bool, selected: []const usize) void {
        const self: *Self = @ptrCast(@alignCast(ctx.?));
        const p = self.priv();
        const pkg = p.current_package orelse return;

        if (support.getWindow(ShellyWindow, self)) |win| {
            win.hideLockout();
            if (!confirmed or selected.len == 0) return;

            var argv: std.ArrayListUnmanaged([]const u8) = .empty;
            defer argv.deinit(std.heap.c_allocator);
            argv.append(std.heap.c_allocator, "install") catch return;
            argv.append(std.heap.c_allocator, "standard") catch return;
            for (selected) |idx| {
                if (idx >= pkg.OptDepends.len) continue;
                if (idx < pkg.OptDependsInstalled.len and pkg.OptDependsInstalled[idx]) continue;
                const name = stripVersion(pkg.OptDepends[idx]);
                const owned = std.heap.c_allocator.dupe(u8, name) catch return;
                argv.append(std.heap.c_allocator, owned) catch {
                    std.heap.c_allocator.free(owned);
                    return;
                };
            }
            defer {
                for (argv.items[2..]) |s| std.heap.c_allocator.free(s);
            }
            if (argv.items.len <= 2) return;

            win.startTransaction(.{
                .title = translations._("Installing optional dependencies"),
                .argv = argv.items,
                .packages = argv.items[2..],
                .on_complete = &onActionComplete,
                .privileged = true,
                .ctx = self,
            });
        }
    }

    fn onActionComplete(_: *anyopaque, _: bool) void {}

    fn clearBox(box: *gtk.Box) void {
        while (gtk.Widget.getFirstChild(box.as(gtk.Widget))) |child| {
            gtk.Box.remove(box, child);
        }
    }

    fn finalize(self: *Self) callconv(.c) void {
        const p = self.priv();
        if (p.debounce_source != 0) {
            _ = glib.Source.remove(p.debounce_source);
            p.debounce_source = 0;
        }
        if (p.arena) |a| {
            a.deinit();
            std.heap.c_allocator.destroy(a);
            p.arena = null;
        }
        const parent_class: *gobject.Object.Class = @ptrCast(Class.parent);
        gobject.Object.virtual_methods.finalize.call(parent_class, self.as(gobject.Object));
    }

    const template_children = .{
        .{ "icon", @offsetOf(Private, "icon") },
        .{ "name_label", @offsetOf(Private, "name_label") },
        .{ "description_label", @offsetOf(Private, "description_label") },
        .{ "spec_box", @offsetOf(Private, "spec_box") },
        .{ "sections_box", @offsetOf(Private, "sections_box") },
        .{ "content_box", @offsetOf(Private, "content_box") },
        .{ "back_button", @offsetOf(Private, "back_button") },
        .{ "actions_button", @offsetOf(Private, "actions_button") },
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
            gobject.Object.virtual_methods.finalize.implement(class, &finalize);
        }
    };
};
