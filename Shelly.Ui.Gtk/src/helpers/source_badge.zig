const std = @import("std");
const bindings = @import("Shelly_Ui_Gtk");
const gtk = bindings.gtk;
const models = @import("../models/packages.zig");

/// A badge label in its base state, ready to be colored by `apply`.
pub fn new() *gtk.Label {
    const label = gtk.Label.new("");
    gtk.Widget.addCssClass(label.as(gtk.Widget), "src-badge");
    gtk.Widget.setValign(label.as(gtk.Widget), .center);
    return label;
}

/// Sets the badge text and color for `source`, replacing whatever source was
/// applied before: the factory reuses rows, so a stale class must go.
pub fn apply(label: *gtk.Label, source: models.PackageSource) void {
    const widget = label.as(gtk.Widget);
    inline for (std.enums.values(models.PackageSource)) |value| {
        gtk.Widget.removeCssClass(widget, value.cssClass());
    }
    gtk.Widget.addCssClass(widget, source.cssClass());
    gtk.Label.setLabel(label, source.label());
}
