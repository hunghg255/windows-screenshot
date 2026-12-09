//! The controls the app's windows share.
const std = @import("std");
const ui = @import("myzig").ui;

pub const IconButton = struct {
    active: bool = false,
    disabled: bool = false,
    look: enum { ghost, outline, primary } = .ghost,
};

/// A square button of an icon, named by its tooltip; true when clicked.
pub fn iconButton(c: *ui.Context, icon: []const u8, tip: []const u8, opts: IconButton) bool {
    const th = c.theme;
    ui.key(c, icon);
    const base: ?ui.Color = if (opts.look == .primary) th.accent else if (opts.active) th.track else null;
    const it = ui.pressable(c, .{
        .width = .{ .px = 36 },
        .height = .{ .px = 36 },
        .radius = 8,
        .align_items = .center,
        .justify = .center,
        .background = base,
        .border = if (opts.look == .outline) th.border else null,
        .opacity = if (opts.disabled) 0.4 else 1,
        .control = true,
    }, if (opts.disabled) null else if (opts.look == .primary) th.accent_hover else th.surface_hover);
    defer ui.end(c);
    c.describe(it.id, .{ .role = .button, .label = tip, .disabled = opts.disabled });
    ui.icon(c, icon, .{ .size = 18, .color = if (opts.look == .primary) th.accent_text else th.text });
    ui.tooltip(c, it, tip);
    if (opts.disabled or !it.clicked) return false;
    c.changed = true;
    return true;
}

/// One choice out of a few, across the room there is; true when it changes.
pub fn choice(c: *ui.Context, options: []const []const u8, selected: *usize, enabled: bool) bool {
    const th = c.theme;
    const box = ui.div(c).row().wFull().p(2).gap(2).rounded(9).bg(th.track);
    defer box.end();
    var changed = false;
    for (options, 0..) |name, i| {
        const on = selected.* == i;
        const it = ui.pressable(c, .{ .grow = 1, .padding = .xy(0, 6), .radius = 7, .align_items = .center, .background = if (on) th.background else null, .control = true }, if (on) null else th.surface_hover);
        defer ui.end(c);
        c.describe(it.id, .{ .role = .radio, .label = name, .checked = if (on) .on else .off });
        ui.text(c, name, .{ .size = 12, .weight = if (on) .semibold else .regular });
        if (it.clicked and enabled and !on) {
            selected.* = i;
            changed = true;
            c.changed = true;
        }
    }
    return changed;
}

/// A color that can't be changed now.
pub fn swatch(c: *ui.Context, color: ui.Color) void {
    const th = c.theme;
    const box = ui.div(c).p(4).rounded(8).bg(th.surface).border(th.border).opacity(0.45);
    defer box.end();
    _ = c.leaf(.{ .width = .{ .px = 36 }, .height = .{ .px = 20 }, .radius = 4, .background = color }, .none, null);
}

pub fn separator(c: *ui.Context) void {
    _ = c.leaf(.{ .width = .{ .px = 1 }, .height = .{ .px = 28 }, .background = c.theme.border }, .none, null);
}

pub fn rgb(c: ui.Color) u24 {
    var v: u24 = 0;
    for ([_]f32{ c.r, c.g, c.b }) |x| v = v << 8 | @as(u24, @intFromFloat(@round(std.math.clamp(x, 0, 1) * 255)));
    return v;
}
