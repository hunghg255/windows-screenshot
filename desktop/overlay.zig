//! Selecting a region: a topmost window over each display, showing what was
//! on it dimmed, and bright where the pointer selects. The selection spans
//! displays: it is kept in desktop pixels.
const std = @import("std");
const geometry = @import("geometry.zig");
const image = @import("image.zig");
const win32 = @import("win32.zig");

const Rect = geometry.Rect;
const Point = geometry.Point;
const HWND = win32.HWND;
const HANDLE = ?*anyopaque;
const RECT = extern struct { left: i32 = 0, top: i32 = 0, right: i32 = 0, bottom: i32 = 0 };
const PAINTSTRUCT = extern struct { hdc: HANDLE = null, erase: i32 = 0, rc: RECT = .{}, restore: i32 = 0, inc: i32 = 0, reserved: [32]u8 = @splat(0) };

extern "user32" fn BeginPaint(h: HWND, ps: *PAINTSTRUCT) callconv(.winapi) HANDLE;
extern "user32" fn EndPaint(h: HWND, ps: *const PAINTSTRUCT) callconv(.winapi) i32;
extern "user32" fn InvalidateRect(h: HWND, r: ?*const RECT, erase: i32) callconv(.winapi) i32;
extern "user32" fn SetCapture(h: HWND) callconv(.winapi) ?HWND;
extern "user32" fn ReleaseCapture() callconv(.winapi) i32;
extern "user32" fn SetForegroundWindow(h: HWND) callconv(.winapi) i32;
extern "user32" fn SetFocus(h: HWND) callconv(.winapi) ?HWND;
extern "user32" fn LoadCursorW(inst: HANDLE, id: usize) callconv(.winapi) HANDLE;
extern "user32" fn FillRect(dc: HANDLE, r: *const RECT, brush: HANDLE) callconv(.winapi) i32;
extern "user32" fn DrawTextW(dc: HANDLE, text: [*]const u16, len: i32, r: *RECT, flags: u32) callconv(.winapi) i32;
extern "user32" fn GetDpiForWindow(h: HWND) callconv(.winapi) u32;
extern "gdi32" fn GetStockObject(i: i32) callconv(.winapi) HANDLE;
extern "gdi32" fn CreateSolidBrush(color: u32) callconv(.winapi) HANDLE;
extern "gdi32" fn CreateFontW(h: i32, w: i32, esc: i32, ori: i32, weight: i32, italic: u32, underline: u32, strike: u32, charset: u32, out: u32, clip: u32, quality: u32, pitch: u32, face: [*:0]const u16) callconv(.winapi) HANDLE;
extern "gdi32" fn SetTextColor(dc: HANDLE, color: u32) callconv(.winapi) u32;
extern "gdi32" fn SetBkMode(dc: HANDLE, mode: i32) callconv(.winapi) i32;
extern "gdi32" fn RoundRect(dc: HANDLE, l: i32, t: i32, r: i32, b: i32, w: i32, h: i32) callconv(.winapi) i32;

const class = std.unicode.utf8ToUtf16LeStringLiteral("ScreenshotOverlay");
const idle_hint = std.unicode.utf8ToUtf16LeStringLiteral("Drag to select an area across screens · Esc to cancel");
const drag_hint = std.unicode.utf8ToUtf16LeStringLiteral("Release to capture · Esc to cancel");

/// Told when the selection ends; it may not destroy the selector, whose
/// window is in the middle of a message.
pub const Events = struct {
    ctx: *anyopaque,
    /// `region` in desktop pixels, not empty.
    selected: *const fn (ctx: *anyopaque, region: Rect) void,
    cancelled: *const fn (ctx: *anyopaque) void,
};

pub const Selector = struct {
    gpa: std.mem.Allocator,
    layout: geometry.Layout,
    events: Events,
    overlays: std.ArrayList(Overlay) = .empty,
    /// Where the drag began and is, while there is one.
    start: ?Point = null,
    at: Point = .{ .x = 0, .y = 0 },
    /// It ended: its windows are about to go.
    done: bool = false,

    const Overlay = struct { hwnd: HWND, bounds: Rect, bright: win32.Bitmap, dim: win32.Bitmap, back: win32.Bitmap };

    /// Covers the displays of `layout` with what `frames` captured of them.
    pub fn create(gpa: std.mem.Allocator, layout: geometry.Layout, frames: []const image.Image, events: Events) !*Selector {
        const s = try gpa.create(Selector);
        s.* = .{ .gpa = gpa, .layout = layout, .events = events };
        errdefer s.destroy();
        try s.overlays.ensureTotalCapacity(gpa, frames.len);
        win32.registerClass(class, wndProc, LoadCursorW(null, 32515)); // IDC_CROSS
        for (layout.list(), frames) |d, f| {
            const w: i32 = @intCast(f.width);
            const h: i32 = @intCast(f.height);
            var bright = try win32.Bitmap.init(w, h);
            errdefer bright.deinit();
            @memcpy(bright.pixels[0..f.bgra.len], f.bgra);
            var dim = try win32.Bitmap.init(w, h);
            errdefer dim.deinit();
            for (dim.pixels[0..f.bgra.len], f.bgra) |*out, v| out.* = @intCast(@as(u16, v) * 154 >> 8);
            var back = try win32.Bitmap.init(w, h);
            errdefer back.deinit();
            const hwnd = win32.popup(class, d.bounds) orelse return error.CaptureUnavailable;
            s.overlays.appendAssumeCapacity(.{ .hwnd = hwnd, .bounds = d.bounds, .bright = bright, .dim = dim, .back = back });
            win32.setOwner(hwnd, s);
        }
        // Shown together, with the keyboard in the one under the cursor.
        const c = win32.cursor();
        var focused = s.overlays.items[0].hwnd;
        for (s.overlays.items) |o| {
            win32.showInactive(o.hwnd);
            if (o.bounds.contains(c)) focused = o.hwnd;
        }
        _ = SetForegroundWindow(focused);
        _ = SetFocus(focused);
        return s;
    }

    pub fn destroy(s: *Selector) void {
        s.done = true;
        s.start = null;
        for (s.overlays.items) |*o| {
            win32.setOwner(o.hwnd, null);
            win32.destroyWindow(o.hwnd);
            o.bright.deinit();
            o.dim.deinit();
            o.back.deinit();
        }
        s.overlays.deinit(s.gpa);
        s.gpa.destroy(s);
    }

    fn of(s: *Selector, hwnd: HWND) ?*Overlay {
        for (s.overlays.items) |*o| if (o.hwnd == hwnd) return o;
        return null;
    }

    fn region(s: *const Selector) ?Rect {
        return s.layout.region(s.start orelse return null, s.at);
    }

    fn message(s: *Selector, hwnd: HWND, msg: u32, wp: usize) ?isize {
        switch (msg) {
            0x000F => s.paint(hwnd), // WM_PAINT
            0x0014 => return 1, // WM_ERASEBKGND
            0x0100 => if (wp == 0x1B) s.cancel(), // WM_KEYDOWN, VK_ESCAPE
            0x0201 => if (!s.done and s.start == null) { // WM_LBUTTONDOWN
                _ = SetCapture(hwnd);
                s.start = win32.cursor();
                s.at = s.start.?;
                s.invalidate(null);
            },
            0x0200 => if (s.start != null) s.follow(), // WM_MOUSEMOVE
            0x0202 => if (s.start != null) { // WM_LBUTTONUP
                s.follow();
                const r = s.region().?;
                s.start = null;
                _ = ReleaseCapture();
                if (r.width > 0 and r.height > 0) {
                    s.done = true;
                    s.events.selected(s.events.ctx, r);
                } else s.invalidate(null);
            },
            0x0215 => if (s.start != null) { // WM_CAPTURECHANGED
                s.start = null;
                s.invalidate(null);
            },
            else => return null,
        }
        return 0;
    }

    fn cancel(s: *Selector) void {
        if (s.done) return;
        s.done = true;
        s.events.cancelled(s.events.ctx);
    }

    fn follow(s: *Selector) void {
        const before = s.region().?;
        s.at = win32.cursor();
        const now = s.region().?;
        if (std.meta.eql(before, now)) return;
        const x = @min(before.x, now.x);
        const y = @min(before.y, now.y);
        s.invalidate(.{ .x = x, .y = y, .width = @max(before.right(), now.right()) - x, .height = @max(before.bottom(), now.bottom()) - y });
    }

    /// Paints again a part of the desktop, or all of it.
    fn invalidate(s: *Selector, part: ?Rect) void {
        for (s.overlays.items) |o| {
            if (part) |p| {
                const r: RECT = .{ .left = p.x - o.bounds.x, .top = p.y - o.bounds.y, .right = p.right() - o.bounds.x, .bottom = p.bottom() - o.bounds.y };
                _ = InvalidateRect(o.hwnd, &r, 0);
            } else _ = InvalidateRect(o.hwnd, null, 0);
        }
    }

    fn paint(s: *Selector, hwnd: HWND) void {
        var ps: PAINTSTRUCT = .{};
        const dc = BeginPaint(hwnd, &ps) orelse return;
        defer _ = EndPaint(hwnd, &ps);
        const o = s.of(hwnd) orelse return;
        const b = ps.rc;
        const w = b.right - b.left;
        const h = b.bottom - b.top;
        if (w <= 0 or h <= 0) return;
        o.back.copy(o.dim, b.left, b.top, w, h);
        if (s.region()) |r| if (r.width > 0 and r.height > 0) {
            const x = r.x - o.bounds.x;
            const y = r.y - o.bounds.y;
            const l = @max(x, b.left);
            const t = @max(y, b.top);
            o.back.copy(o.bright, l, t, @min(x + r.width, b.right) - l, @min(y + r.height, b.bottom) - t);
            const white = GetStockObject(0);
            const right = x + r.width;
            const bottom = y + r.height;
            for ([_]RECT{
                .{ .left = x, .top = y, .right = right, .bottom = y + 1 },
                .{ .left = x, .top = bottom - 1, .right = right, .bottom = bottom },
                .{ .left = x, .top = y, .right = x + 1, .bottom = bottom },
                .{ .left = right - 1, .top = y, .right = right, .bottom = bottom },
            }) |edge| _ = FillRect(o.back.dc, &edge, white);
        };
        s.hint(o);
        win32.blit(dc, o.back, b.left, b.top, w, h);
    }

    fn hint(s: *const Selector, o: *const Overlay) void {
        const dpi: i32 = @intCast(@max(96, GetDpiForWindow(o.hwnd)));
        const px = struct {
            fn of(v: i32, scale: i32) i32 {
                return @divTrunc(v * scale, 96);
            }
        }.of;
        const text: []const u16 = if (s.start != null) drag_hint else idle_hint;
        const dc = o.back.dc;
        const font = CreateFontW(-px(14, dpi), 0, 0, 0, 400, 0, 0, 0, 1, 0, 0, 5, 0, std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI"));
        defer win32.deleteObject(font);
        const brush = CreateSolidBrush(0x171717);
        defer win32.deleteObject(brush);
        const old_font = win32.selectObject(dc, font);
        defer _ = win32.selectObject(dc, old_font);
        const old_brush = win32.selectObject(dc, brush);
        defer _ = win32.selectObject(dc, old_brush);
        const old_pen = win32.selectObject(dc, GetStockObject(8)); // NULL_PEN
        defer _ = win32.selectObject(dc, old_pen);
        var r: RECT = .{};
        _ = DrawTextW(dc, text.ptr, @intCast(text.len), &r, 0x420); // DT_CALCRECT | DT_SINGLELINE
        const left = @divTrunc(o.bounds.width - r.right, 2);
        const top = px(24, dpi) + px(9, dpi);
        _ = RoundRect(dc, left - px(16, dpi), px(24, dpi), left + r.right + px(16, dpi), top + r.bottom + px(9, dpi), px(16, dpi), px(16, dpi));
        _ = SetBkMode(dc, 1);
        _ = SetTextColor(dc, 0xffffff);
        r = .{ .left = left, .top = top, .right = left + r.right, .bottom = top + r.bottom };
        _ = DrawTextW(dc, text.ptr, @intCast(text.len), &r, 0x120); // DT_NOCLIP | DT_SINGLELINE
    }
};

fn wndProc(hwnd: HWND, msg: u32, wp: usize, lp: isize) callconv(.winapi) isize {
    if (win32.ownerOf(Selector, hwnd)) |s| if (s.message(hwnd, msg, wp)) |r| return r;
    return win32.defWindowProc(hwnd, msg, wp, lp);
}
