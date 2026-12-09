//! The settings window: quick captures, and the shortcuts that start them.
const std = @import("std");
const myzig = @import("myzig");
const settings = @import("settings.zig");
const ui = myzig.ui;

/// What the app does for the window, once the frame asking for it ended.
pub const Request = enum { full, region, apply };

pub const Host = struct {
    ctx: *anyopaque,
    request: *const fn (ctx: *anyopaque, r: Request) void,
};

pub const Settings = struct {
    host: Host,
    /// The shortcuts shown, as `Ctrl+Alt+F`.
    shortcuts: [2]Keys = .{ .{}, .{} },
    /// The field that takes the next key combination.
    recording: ?settings.Action = null,
    message: []const u8 = "",
    failed: bool = false,

    pub const Keys = struct {
        buf: [48]u8 = undefined,
        len: usize = 0,

        pub fn text(k: *const Keys) []const u8 {
            return k.buf[0..k.len];
        }

        pub fn set(k: *Keys, s: []const u8) void {
            k.len = @min(s.len, k.buf.len);
            @memcpy(k.buf[0..k.len], s[0..k.len]);
        }
    };

    pub fn show(s: *Settings, shortcuts: settings.Shortcuts) void {
        s.shortcuts[0].set(shortcuts.full);
        s.shortcuts[1].set(shortcuts.region);
    }

    pub fn chosen(s: *const Settings) settings.Shortcuts {
        return .{ .full = s.shortcuts[0].text(), .region = s.shortcuts[1].text() };
    }

    pub fn say(s: *Settings, text: []const u8, failed: bool) void {
        s.message = text;
        s.failed = failed;
    }

    /// A key went down, with `held` modifiers, while a field records;
    /// false leaves it to the window (Tab goes on to the next control).
    pub fn key(s: *Settings, vk: u32, held: Held) bool {
        const action = s.recording orelse return false;
        if (vk == 0x09) return false;
        var buf: [48]u8 = undefined;
        if (combination(&buf, vk, held)) |k| s.shortcuts[@backingInt(action)].set(k);
        return true;
    }
};

pub const Held = struct { ctrl: bool = false, alt: bool = false, shift: bool = false, super: bool = false };

/// "Ctrl+Alt+F" of a virtual key and the modifiers held with it; null for
/// a key no shortcut uses.
fn combination(buf: []u8, vk: u32, held: Held) ?[]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    for ([_]bool{ held.ctrl, held.alt, held.shift, held.super }, [_][]const u8{ "Ctrl+", "Alt+", "Shift+", "Super+" }) |on, name| {
        if (on) w.writeAll(name) catch return null;
    }
    switch (vk) {
        'A'...'Z', '0'...'9' => w.writeByte(@intCast(vk)) catch return null,
        0x70...0x87 => w.print("F{d}", .{vk - 0x6F}) catch return null,
        0x2C => w.writeAll("PrintScreen") catch return null,
        else => return null,
    }
    return w.buffered();
}

pub fn view(s: *Settings, c: *ui.Context) void {
    const th = c.theme;
    const page = ui.div(c).column().sizeFull().px(32).py(28).gap(20);
    defer page.end();
    {
        const line = ui.div(c).row().wFull().itemsCenter().gap(12);
        defer line.end();
        _ = ui.image(c, .{ .key = "logo", .bytes = @embedFile("logo.png"), .size = .{ .w = 44, .h = 44 }, .label = "Screenshot logo" });
        const names = ui.div(c).column().gap(2);
        ui.heading(c, "Screenshot");
        ui.text(c, "Capture & shortcuts", .{ .size = 13, .color = th.muted });
        names.end();
        ui.spacer(c);
        const local = ui.div(c).row().gap(6).itemsCenter().px(10).py(5).roundedFull().border(th.border);
        defer local.end();
        ui.icon(c, "shield-check", .{ .size = 14, .color = th.muted });
        ui.text(c, "Local only", .{ .size = 12, .color = th.muted });
    }
    ui.text(c, "Capture all connected screens, or drag a region across screens.", .{ .size = 14, .color = th.muted, .wrap = true });
    {
        const line = ui.div(c).row().wFull().gap(12);
        defer line.end();
        for ([_][]const u8{ "Full screen", "Select region" }, [_][]const u8{ "monitor", "scan" }, [_]Request{ .full, .region }) |title, icon, r| {
            const cell = ui.div(c).column().grow();
            defer cell.end();
            if (ui.button(c, title, .{ .icon = icon, .variant = if (r == .full) .primary else .secondary, .width = .fill }).clicked) s.host.request(s.host.ctx, r);
        }
    }
    {
        const card = ui.div(c).column().wFull().p(20).gap(14).rounded(12).bg(th.surface).border(th.border);
        defer card.end();
        {
            const line = ui.div(c).row().gap(8).itemsCenter();
            defer line.end();
            ui.icon(c, "keyboard", .{ .size = 17 });
            ui.text(c, "Shortcuts", .{ .size = 15, .weight = .semibold });
        }
        ui.text(c, "Click a field, then press your key combination.", .{ .size = 13, .color = th.muted });
        s.recording = null;
        for ([_]settings.Action{ .full, .region }, [_][]const u8{ "Full screen", "Select region" }) |action, title| field(s, c, action, title);
        const line = ui.div(c).row().wFull().itemsCenter().justifyBetween();
        defer line.end();
        ui.text(c, "Captures all connected screens.", .{ .size = 12, .color = th.muted });
        if (ui.button(c, "Apply shortcuts", .{ .size = 13 }).clicked) s.host.request(s.host.ctx, .apply);
    }
    if (s.message.len > 0) ui.text(c, s.message, .{ .size = 13, .color = if (s.failed) th.danger else th.success, .wrap = true });
    ui.spacer(c);
    ui.text(c, "Closing this window keeps Screenshot in the tray.", .{ .size = 12, .color = th.muted });
}

fn field(s: *Settings, c: *ui.Context, action: settings.Action, title: []const u8) void {
    const th = c.theme;
    ui.keyed(c, action);
    const line = ui.div(c).row().wFull().itemsCenter().justifyBetween();
    defer line.end();
    ui.text(c, title, .{ .size = 14 });
    const box = c.open(.{ .width = .{ .px = 208 }, .height = .{ .px = 36 }, .padding = .xy(12, 0), .justify = .center, .radius = 8, .background = th.background, .border = th.border, .control = true }, null);
    const it = c.interact(box, .{ .focusable = true });
    c.describe(it.id, .{ .role = .button, .label = title });
    const text = s.shortcuts[@backingInt(action)].text();
    if (it.focused) {
        s.recording = action;
        const n = c.node(box);
        n.style.border = th.ring;
        n.style.border_width = 2;
    }
    ui.text(c, text, .{ .size = 14 });
    c.end();
}

const testing = std.testing;

test "key combinations as shortcuts are written" {
    var buf: [48]u8 = undefined;
    try testing.expectEqualStrings("Ctrl+Alt+F", combination(&buf, 'F', .{ .ctrl = true, .alt = true }).?);
    try testing.expectEqualStrings("Ctrl+Alt+Shift+Super+PrintScreen", combination(&buf, 0x2C, .{ .ctrl = true, .alt = true, .shift = true, .super = true }).?);
    try testing.expectEqualStrings("F24", combination(&buf, 0x87, .{}).?);
    try testing.expect(combination(&buf, 0x11, .{ .ctrl = true }) == null);
}

test "a field records the combination pressed in it" {
    const H = struct {
        var last: ?Request = null;
        fn request(_: *anyopaque, r: Request) void {
            last = r;
        }
    };
    var dummy: u8 = 0;
    var s: Settings = .{ .host = .{ .ctx = &dummy, .request = H.request } };
    s.show(settings.default_shortcuts);
    var t: ui.Tester = undefined;
    try t.init(testing.allocator, .init(&s, view), .{ .width = 680, .height = 600 });
    defer t.deinit();
    try testing.expect(!s.key('G', .{ .ctrl = true }));
    try t.clickText("Ctrl+Alt+R");
    try testing.expect(s.key('G', .{ .ctrl = true }));
    try testing.expect(s.key(0x11, .{ .ctrl = true }));
    t.frame();
    try testing.expect(t.hasText("Ctrl+G") and t.hasText("Ctrl+Alt+F"));
    try t.clickText("Apply shortcuts");
    try testing.expectEqual(Request.apply, H.last.?);
    try testing.expectEqualStrings("Ctrl+G", s.chosen().region);
    // The button took the keyboard.
    try testing.expect(s.recording == null);
}
