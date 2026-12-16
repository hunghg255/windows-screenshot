//! Drawing in memory with Direct2D, its text with DirectWrite and its
//! picture files with the Windows Imaging Component: pixels are
//! premultiplied BGRA, distances pixels.
const std = @import("std");
const com = @import("com.zig");

const Object = com.Object;
const GUID = com.GUID;
const call = com.call;
const make = com.make;

extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, flags: u32) callconv(.winapi) com.HRESULT;
extern "ole32" fn CoCreateInstance(clsid: *const GUID, outer: ?*anyopaque, ctx: u32, iid: *const GUID, out: *?Object) callconv(.winapi) com.HRESULT;
extern "d2d1" fn D2D1CreateFactory(kind: u32, iid: *const GUID, options: ?*const anyopaque, out: *?Object) callconv(.winapi) com.HRESULT;
extern "dwrite" fn DWriteCreateFactory(kind: u32, iid: *const GUID, out: *?Object) callconv(.winapi) com.HRESULT;

const pbgra = GUID.parse("6fddc324-4e03-4bfe-b185-3d77768dc910");

pub const Point = extern struct { x: f32, y: f32 };
pub const Rect = extern struct { left: f32, top: f32, right: f32, bottom: f32 };

pub const Color = extern struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32 = 1,

    pub fn hex(v: u24) Color {
        return .{ .r = @as(f32, @floatFromInt(v >> 16)) / 255, .g = @as(f32, @floatFromInt(v >> 8 & 255)) / 255, .b = @as(f32, @floatFromInt(v & 255)) / 255 };
    }
};

/// x' = x·a + y·c + dx, y' = x·b + y·d + dy.
pub const Matrix = extern struct {
    a: f32 = 1,
    b: f32 = 0,
    c: f32 = 0,
    d: f32 = 1,
    dx: f32 = 0,
    dy: f32 = 0,

    /// `m`, then `n`.
    pub fn then(m: Matrix, n: Matrix) Matrix {
        return .{
            .a = m.a * n.a + m.b * n.c,
            .b = m.a * n.b + m.b * n.d,
            .c = m.c * n.a + m.d * n.c,
            .d = m.c * n.b + m.d * n.d,
            .dx = m.dx * n.a + m.dy * n.c + n.dx,
            .dy = m.dx * n.b + m.dy * n.d + n.dy,
        };
    }

    pub fn rotation(angle: f32, x: f32, y: f32) Matrix {
        const s = @sin(angle);
        const c = @cos(angle);
        return .{ .a = c, .b = s, .c = -s, .d = c, .dx = x - x * c + y * s, .dy = y - x * s - y * c };
    }
};

const PixelFormat = extern struct { format: u32 = 87, alpha: u32 = 1 }; // B8G8R8A8, premultiplied
const RtProps = extern struct { kind: u32 = 0, format: PixelFormat = .{}, dpi_x: f32 = 96, dpi_y: f32 = 96, usage: u32 = 0, level: u32 = 0 };
const BitmapProps = extern struct { format: PixelFormat = .{}, dpi_x: f32 = 96, dpi_y: f32 = 96 };
const SizeU = extern struct { w: u32, h: u32 };
const StrokeProps = extern struct { start: u32 = 2, end: u32 = 2, dash_cap: u32 = 0, join: u32 = 2, miter: f32 = 10, dash: u32 = 0, offset: f32 = 0 };
const Stop = extern struct { at: f32, color: Color };
const Ellipse = extern struct { center: Point, rx: f32, ry: f32 };
const RoundedRect = extern struct { rect: Rect, rx: f32, ry: f32 };
const Layer = extern struct {
    bounds: Rect = .{ .left = -1e6, .top = -1e6, .right = 1e6, .bottom = 1e6 },
    mask: ?Object,
    antialias: u32 = 0,
    transform: Matrix = .{},
    opacity: f32 = 1,
    brush: ?Object = null,
    options: u32 = 0,
};
const TextMetrics = extern struct { left: f32, top: f32, width: f32, width_spaces: f32, height: f32, layout_w: f32, layout_h: f32, bidi: u32, lines: u32 };
const Overhang = extern struct { left: f32, top: f32, right: f32, bottom: f32 };

pub const Pixels = struct {
    width: u32,
    height: u32,
    bgra: []u8,

    pub fn deinit(p: Pixels, gpa: std.mem.Allocator) void {
        gpa.free(p.bgra);
    }
};

pub const Graphics = struct {
    d2d: Object,
    dwrite: Object,
    wic: Object,
    round: Object,
    dashed: Object,

    pub fn init() !Graphics {
        _ = CoInitializeEx(null, 0x2);
        var out: ?Object = null;
        try com.check(D2D1CreateFactory(0, &comptime GUID.parse("06152247-6f50-465a-9245-118bfd3b6007"), null, &out));
        const d2d = out orelse return error.Graphics;
        errdefer com.release(d2d);
        out = null;
        try com.check(DWriteCreateFactory(0, &comptime GUID.parse("b859ee5a-d838-4b5b-a2e8-1adc7d93db48"), &out));
        const dwrite = out orelse return error.Graphics;
        errdefer com.release(dwrite);
        out = null;
        try com.check(CoCreateInstance(&comptime GUID.parse("cacaf262-9370-4615-a13b-9f5539da4c0a"), null, 1, &comptime GUID.parse("ec5ec8a9-c395-4314-9c77-54d7a935ff70"), &out));
        const wic = out orelse return error.Graphics;
        errdefer com.release(wic);
        const none: ?[*]const f32 = null;
        const round = try make(d2d, 11, .{ @as(*const StrokeProps, &.{}), none, @as(u32, 0) });
        errdefer com.release(round);
        const dash = [_]f32{ 4, 3 };
        const dashed = try make(d2d, 11, .{ @as(*const StrokeProps, &.{ .start = 0, .end = 0, .join = 0, .dash = 5 }), @as(?[*]const f32, &dash), @as(u32, 2) });
        return .{ .d2d = d2d, .dwrite = dwrite, .wic = wic, .round = round, .dashed = dashed };
    }

    pub fn deinit(g: *Graphics) void {
        inline for (.{ g.dashed, g.round, g.wic, g.dwrite, g.d2d }) |o| com.release(o);
        g.* = undefined;
    }

    // Text.

    pub const Font = enum { text, emoji };

    /// Lines of text 1.25 times `size` apart, the first's baseline `size`
    /// below the top. Release it.
    pub fn layout(g: *const Graphics, gpa: std.mem.Allocator, str: []const u8, font: Font, size: f32) !Object {
        const wide = try std.unicode.utf8ToUtf16LeAlloc(gpa, str);
        defer gpa.free(wide);
        const L = std.unicode.utf8ToUtf16LeStringLiteral;
        const family: [*:0]const u16 = if (font == .text) L("Segoe UI") else L("Segoe UI Emoji");
        const locale: [*:0]const u16 = L("");
        const none: ?Object = null;
        const format = try make(g.dwrite, 15, .{ family, none, @as(u32, 400), @as(u32, 0), @as(u32, 5), size, locale });
        defer com.release(format);
        try call(format, 5, .{@as(u32, 1)}); // no wrapping
        try call(format, 10, .{ @as(u32, 1), size * 1.25, size }); // uniform lines
        return make(g.dwrite, 18, .{ wide.ptr, @as(u32, @intCast(wide.len)), format, @as(f32, 0), @as(f32, 0) });
    }

    /// What a text inks about its top left, at a font size of 1, and the
    /// room its lines take across.
    pub fn ink(g: *const Graphics, gpa: std.mem.Allocator, str: []const u8, font: Font) !Rect {
        const size = 100;
        const l = try g.layout(gpa, str, font, size);
        defer com.release(l);
        var m: TextMetrics = undefined;
        try call(l, 60, .{&m});
        var o: Overhang = undefined;
        try call(l, 61, .{&o});
        // What goes past the layout's empty box is what it inks.
        const bare = std.mem.trim(u8, str, " \t\r\n").len == 0;
        if (bare) return .{ .left = 0, .top = 0, .right = @max(0, m.width_spaces / size), .bottom = 1.25 };
        return .{ .left = @min(0, -o.left / size), .top = @min(1, -o.top / size), .right = @max(m.width_spaces, o.right) / size, .bottom = @max(0.1, o.bottom / size) };
    }

    // Pictures.

    /// A picture file's first frame, turned as its EXIF says. `limit`
    /// refuses sizes before their pixels are decoded.
    pub fn decode(g: *const Graphics, gpa: std.mem.Allocator, bytes: []const u8, limit: *const fn (w: f64, h: f64) bool) error{ NotAPicture, ImageTooLarge, OutOfMemory, Graphics }!Pixels {
        const stream = try make(g.wic, 14, .{});
        defer com.release(stream);
        try call(stream, 16, .{ bytes.ptr, @as(u32, @intCast(bytes.len)) });
        const vendor: ?*const GUID = null;
        const decoder = make(g.wic, 4, .{ stream, vendor, @as(u32, 0) }) catch return error.NotAPicture;
        defer com.release(decoder);
        const frame = make(decoder, 13, .{@as(u32, 0)}) catch return error.NotAPicture;
        defer com.release(frame);
        var w: u32 = 0;
        var h: u32 = 0;
        call(frame, 3, .{ &w, &h }) catch return error.NotAPicture;
        if (!limit(@floatFromInt(w), @floatFromInt(h))) return error.ImageTooLarge;
        const conv = try make(g.wic, 10, .{});
        defer com.release(conv);
        const nothing: ?*anyopaque = null;
        call(conv, 8, .{ frame, &pbgra, @as(u32, 0), nothing, @as(f64, 0), @as(u32, 0) }) catch return error.NotAPicture;
        const px: Pixels = .{ .width = w, .height = h, .bgra = try gpa.alloc(u8, @as(usize, w) * h * 4) };
        errdefer px.deinit(gpa);
        copySource(conv, px) catch return error.NotAPicture;
        const turned = try oriented(gpa, px, orientation(frame));
        if (turned.bgra.ptr != px.bgra.ptr) px.deinit(gpa);
        return turned;
    }

    /// The EXIF orientation of a decoded frame, 1 when it has none.
    fn orientation(frame: Object) u16 {
        const reader = make(frame, 8, .{}) catch return 1;
        defer com.release(reader);
        const L = std.unicode.utf8ToUtf16LeStringLiteral;
        const path: [*:0]const u16 = L("/app1/ifd/{ushort=274}");
        // A PROPVARIANT: its type, then its value 8 bytes in.
        var v: [4]u64 = @splat(0);
        call(reader, 5, .{ path, &v }) catch return 1;
        const b = std.mem.asBytes(&v);
        return if (std.mem.readInt(u16, b[0..2], .little) == 18) std.mem.readInt(u16, b[8..10], .little) else 1;
    }

    /// The pixels made `w` × `h`, each the average of those it covers.
    pub fn scaled(g: *const Graphics, gpa: std.mem.Allocator, px: Pixels, w: u32, h: u32) !Pixels {
        return resizeWith(g.wic, gpa, px, w, h, .fant);
    }
};

const Interpolation = enum(u32) { fant = 3, cubic = 4 };

fn resizeWith(wic: Object, gpa: std.mem.Allocator, px: Pixels, w: u32, h: u32, mode: Interpolation) !Pixels {
    const source = try make(wic, 20, .{ px.width, px.height, &pbgra, px.width * 4, @as(u32, @intCast(px.bgra.len)), px.bgra.ptr });
    defer com.release(source);
    const scaler = try make(wic, 11, .{});
    defer com.release(scaler);
    try call(scaler, 8, .{ source, w, h, @backingInt(mode) });
    const out: Pixels = .{ .width = w, .height = h, .bgra = try gpa.alloc(u8, @as(usize, w) * h * 4) };
    errdefer out.deinit(gpa);
    try copySource(scaler, out);
    return out;
}

/// The pixels enlarged to `w` × `h`, smoothly (high quality cubic), on any
/// thread whose COM is initialized: no Direct2D needed.
pub fn enlarged(gpa: std.mem.Allocator, px: Pixels, w: u32, h: u32) !Pixels {
    var out: ?Object = null;
    try com.check(CoCreateInstance(&comptime GUID.parse("cacaf262-9370-4615-a13b-9f5539da4c0a"), null, 1, &comptime GUID.parse("ec5ec8a9-c395-4314-9c77-54d7a935ff70"), &out));
    const wic = out orelse return error.Graphics;
    defer com.release(wic);
    // High quality cubic came with Windows 10; Fant otherwise.
    return resizeWith(wic, gpa, px, w, h, .cubic) catch resizeWith(wic, gpa, px, w, h, .fant);
}

fn copySource(source: Object, out: Pixels) !void {
    const all: ?*const anyopaque = null;
    try call(source, 7, .{ all, out.width * 4, @as(u32, @intCast(out.bgra.len)), out.bgra.ptr });
}

/// The pixels shown upright, for an EXIF orientation; the same ones when
/// they are already.
fn oriented(gpa: std.mem.Allocator, px: Pixels, orientation: u16) !Pixels {
    if (orientation < 2 or orientation > 8) return px;
    const w = px.width;
    const h = px.height;
    const turned = orientation >= 5;
    const out: Pixels = .{ .width = if (turned) h else w, .height = if (turned) w else h, .bgra = try gpa.alloc(u8, px.bgra.len) };
    for (0..h) |y| for (0..w) |x| {
        const to: [2]usize = switch (orientation) {
            2 => .{ w - 1 - x, y },
            3 => .{ w - 1 - x, h - 1 - y },
            4 => .{ x, h - 1 - y },
            5 => .{ y, x },
            6 => .{ h - 1 - y, x },
            7 => .{ h - 1 - y, w - 1 - x },
            else => .{ y, w - 1 - x },
        };
        @memcpy(out.bgra[(to[1] * out.width + to[0]) * 4 ..][0..4], px.bgra[(y * w + x) * 4 ..][0..4]);
    };
    return out;
}

/// Blurs the pixels in place by the standard deviation `sigma`, as if
/// their edges went on forever: three box blurs.
pub fn blur(gpa: std.mem.Allocator, px: Pixels, sigma: f64) !void {
    const r: usize = @intFromFloat(@round(sigma * 3 * @sqrt(2 * std.math.pi) / 4 / 2 - 0.25));
    if (r == 0 or px.bgra.len == 0) return;
    const w: usize = px.width;
    const h: usize = px.height;
    const n: u32 = @intCast(2 * r + 1);
    const tmp = try gpa.alloc(u8, px.bgra.len);
    defer gpa.free(tmp);
    const sums = try gpa.alloc(u32, w * 4);
    defer gpa.free(sums);
    for (0..3) |_| {
        for (0..h) |y| {
            const src = px.bgra[y * w * 4 ..][0 .. w * 4];
            const dst = tmp[y * w * 4 ..][0 .. w * 4];
            var sum: @Vector(4, u32) = @splat(0);
            for (0..n) |i| sum += pixel(src, @min(w - 1, i -| r));
            for (0..w) |x| {
                dst[x * 4 ..][0..4].* = @as(@Vector(4, u8), @intCast((sum + @as(@Vector(4, u32), @splat(n / 2))) / @as(@Vector(4, u32), @splat(n))));
                sum += pixel(src, @min(w - 1, x + r + 1));
                sum -= pixel(src, x -| r);
            }
        }
        @memset(sums, n / 2);
        for (0..n) |i| for (sums, tmp[@min(h - 1, i -| r) * w * 4 ..][0 .. w * 4]) |*s, v| {
            s.* += v;
        };
        for (0..h) |y| {
            const out = px.bgra[y * w * 4 ..][0 .. w * 4];
            const add = tmp[@min(h - 1, y + r + 1) * w * 4 ..][0 .. w * 4];
            const sub = tmp[(y -| r) * w * 4 ..][0 .. w * 4];
            for (out, sums, add, sub) |*o, *s, a, b| {
                o.* = @intCast(s.* / n);
                s.* = s.* + a - b;
            }
        }
    }
}

fn pixel(row: []const u8, x: usize) @Vector(4, u32) {
    const p: @Vector(4, u8) = row[x * 4 ..][0..4].*;
    return p;
}

/// Pixels being drawn on, between `begin` and `end`.
pub const Canvas = struct {
    g: *const Graphics,
    rt: Object,
    bitmap: Object,
    width: u32,
    height: u32,

    pub fn init(g: *const Graphics, width: u32, height: u32) !Canvas {
        const bitmap = try make(g.wic, 17, .{ width, height, &pbgra, @as(u32, 2) });
        errdefer com.release(bitmap);
        const rt = try make(g.d2d, 13, .{ bitmap, @as(*const RtProps, &.{}) });
        com.callAs(void, rt, 34, .{@as(u32, 2)}); // grayscale text
        return .{ .g = g, .rt = rt, .bitmap = bitmap, .width = width, .height = height };
    }

    pub fn deinit(cv: *Canvas) void {
        com.release(cv.rt);
        com.release(cv.bitmap);
        cv.* = undefined;
    }

    pub fn begin(cv: Canvas) void {
        com.callAs(void, cv.rt, 48, .{});
        cv.transform(.{});
    }

    pub fn end(cv: Canvas) !void {
        const none: ?*u64 = null;
        try call(cv.rt, 49, .{ none, none });
    }

    pub fn read(cv: Canvas, out: []u8) !void {
        try copySource(cv.bitmap, .{ .width = cv.width, .height = cv.height, .bgra = out });
    }

    pub fn transform(cv: Canvas, m: Matrix) void {
        com.callAs(void, cv.rt, 30, .{&m});
    }

    pub fn clear(cv: Canvas, color: Color) void {
        com.callAs(void, cv.rt, 47, .{&color});
    }

    pub fn solid(cv: Canvas, color: Color) !Object {
        const none: ?*const anyopaque = null;
        return make(cv.rt, 8, .{ &color, none });
    }

    pub fn gradient(cv: Canvas, from: Point, to: Point, a: Color, b: Color) !Object {
        const stops = [_]Stop{ .{ .at = 0, .color = a }, .{ .at = 1, .color = b } };
        const coll = try make(cv.rt, 9, .{ @as([*]const Stop, &stops), @as(u32, 2), @as(u32, 0), @as(u32, 0) });
        defer com.release(coll);
        const ends = [_]Point{ from, to };
        const none: ?*const anyopaque = null;
        return make(cv.rt, 10, .{ @as([*]const Point, &ends), none, coll });
    }

    /// Pixels to draw on this canvas alone.
    pub fn upload(cv: Canvas, px: Pixels) !Object {
        return make(cv.rt, 4, .{ SizeU{ .w = px.width, .h = px.height }, px.bgra.ptr, px.width * 4, @as(*const BitmapProps, &.{}) });
    }

    /// A brush of a bitmap, which `inverse` turns from its own place.
    pub fn pattern(cv: Canvas, bitmap: Object, inverse: Matrix) !Object {
        const props = [_]u32{ 0, 0, 1 }; // edges clamped, linear
        const none: ?*const anyopaque = null;
        const brush = try make(cv.rt, 7, .{ bitmap, @as([*]const u32, &props), none });
        com.callAs(void, brush, 5, .{&inverse});
        return brush;
    }

    pub fn image(cv: Canvas, bitmap: Object, to: Rect, smooth: bool) void {
        const all: ?*const Rect = null;
        com.callAs(void, cv.rt, 26, .{ bitmap, &to, @as(f32, 1), @as(u32, @intFromBool(smooth)), all });
    }

    /// Part `r` of `bitmap`, drawn where it is: a bitmap as large as the canvas.
    pub fn imagePart(cv: Canvas, bitmap: Object, r: Rect) void {
        com.callAs(void, cv.rt, 26, .{ bitmap, &r, @as(f32, 1), @as(u32, 0), &r });
    }

    pub fn fillRect(cv: Canvas, r: Rect, brush: Object) void {
        com.callAs(void, cv.rt, 17, .{ &r, brush });
    }

    pub fn fillRound(cv: Canvas, r: Rect, radius: f32, brush: Object) void {
        com.callAs(void, cv.rt, 19, .{ &RoundedRect{ .rect = r, .rx = radius, .ry = radius }, brush });
    }

    pub const Line = enum { round, dashed };

    pub fn strokeRect(cv: Canvas, r: Rect, brush: Object, width: f32, style: Line) void {
        com.callAs(void, cv.rt, 16, .{ &r, brush, width, cv.strokeStyle(style) });
    }

    fn strokeStyle(cv: Canvas, s: Line) Object {
        return if (s == .round) cv.g.round else cv.g.dashed;
    }

    pub fn strokeEllipse(cv: Canvas, center: Point, rx: f32, ry: f32, brush: Object, width: f32) void {
        com.callAs(void, cv.rt, 20, .{ &Ellipse{ .center = center, .rx = rx, .ry = ry }, brush, width, cv.g.round });
    }

    pub fn fillEllipse(cv: Canvas, center: Point, rx: f32, ry: f32, brush: Object) void {
        com.callAs(void, cv.rt, 21, .{ &Ellipse{ .center = center, .rx = rx, .ry = ry }, brush });
    }

    /// Strokes the lines through each list of points, with round joins.
    pub fn strokeLines(cv: Canvas, lists: []const []const Point, brush: Object, width: f32) !void {
        const geometry = try make(cv.g.d2d, 10, .{});
        defer com.release(geometry);
        const sink = try make(geometry, 17, .{});
        defer com.release(sink);
        for (lists) |pts| {
            if (pts.len == 0) continue;
            com.callAs(void, sink, 5, .{ pts[0], @as(u32, 1) });
            com.callAs(void, sink, 6, .{ pts.ptr + 1, @as(u32, @intCast(pts.len - 1)) });
            com.callAs(void, sink, 8, .{@as(u32, 0)});
        }
        try call(sink, 9, .{});
        com.callAs(void, cv.rt, 22, .{ geometry, brush, width, cv.g.round });
    }

    pub fn text(cv: Canvas, at: Point, layout: Object, brush: Object) void {
        com.callAs(void, cv.rt, 28, .{ at, layout, brush, @as(u32, 4) }); // color fonts
    }

    /// Draws only in `r` until `unclip`, in device pixels when the
    /// transform is the identity.
    pub fn clip(cv: Canvas, r: Rect) void {
        com.callAs(void, cv.rt, 45, .{ &r, @as(u32, 1) });
    }

    pub fn unclip(cv: Canvas) void {
        com.callAs(void, cv.rt, 46, .{});
    }

    /// Draws only in the rounded rectangle until `unclipRound`.
    pub fn clipRound(cv: Canvas, r: Rect, radius: f32) !void {
        const mask = try make(cv.g.d2d, 6, .{&RoundedRect{ .rect = r, .rx = radius, .ry = radius }});
        defer com.release(mask);
        const layer: ?Object = null;
        com.callAs(void, cv.rt, 40, .{ &Layer{ .mask = mask }, layer });
    }

    pub fn unclipRound(cv: Canvas) void {
        com.callAs(void, cv.rt, 41, .{});
    }
};

const testing = std.testing;

test "a canvas draws where it is told" {
    const gpa = testing.allocator;
    var g = try Graphics.init();
    defer g.deinit();
    var cv = try Canvas.init(&g, 40, 20);
    defer cv.deinit();
    cv.begin();
    cv.clear(.hex(0x000000));
    const red = try cv.solid(.hex(0xff0000));
    defer com.release(red);
    cv.fillRect(.{ .left = 0, .top = 0, .right = 10, .bottom = 20 }, red);
    try cv.strokeLines(&.{&.{ .{ .x = 20, .y = 10 }, .{ .x = 30, .y = 10 } }}, red, 4);
    try cv.end();
    const px = try gpa.alloc(u8, 40 * 20 * 4);
    defer gpa.free(px);
    try cv.read(px);
    const at = struct {
        fn f(p: []const u8, x: usize, y: usize) [4]u8 {
            return p[(y * 40 + x) * 4 ..][0..4].*;
        }
    }.f;
    try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, at(px, 5, 5));
    try testing.expectEqual([4]u8{ 0, 0, 0, 255 }, at(px, 12, 10));
    try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, at(px, 25, 10));
    try testing.expectEqual([4]u8{ 0, 0, 0, 255 }, at(px, 25, 15));
}

test "text inks below its top, wider as it is longer" {
    const gpa = testing.allocator;
    var g = try Graphics.init();
    defer g.deinit();
    const a = try g.ink(gpa, "Tiếng Việt", .text);
    const b = try g.ink(gpa, "Tiếng Việt\nTiếng Việt, dài hơn", .text);
    try testing.expect(a.right > 3 and b.right > a.right);
    try testing.expect(a.bottom > 0.9 and a.bottom < 1.4 and b.bottom > a.bottom + 1.2);
    const e = try g.ink(gpa, "😀", .emoji);
    try testing.expect(e.right > 0.8 and e.right < 2);
}

test "a blur keeps flat colors and spreads an edge" {
    const gpa = testing.allocator;
    var px: Pixels = .{ .width = 60, .height = 4, .bgra = try gpa.alloc(u8, 60 * 4 * 4) };
    defer px.deinit(gpa);
    for (0..4) |y| for (0..60) |x| {
        px.bgra[(y * 60 + x) * 4 ..][0..4].* = if (x < 30) .{ 0, 0, 0, 255 } else .{ 200, 200, 200, 255 };
    };
    try blur(gpa, px, 4);
    try testing.expectEqual(@as(u8, 0), px.bgra[0]);
    try testing.expectEqual(@as(u8, 200), px.bgra[59 * 4]);
    try testing.expectEqual(@as(u8, 255), px.bgra[30 * 4 + 3]);
    const mid = px.bgra[29 * 4];
    try testing.expect(mid > 70 and mid < 130);
}

test "EXIF's orientations" {
    const gpa = testing.allocator;
    var bytes = [_]u8{ 1, 1, 1, 1, 2, 2, 2, 2 };
    const px: Pixels = .{ .width = 2, .height = 1, .bgra = &bytes };
    const t = try oriented(gpa, px, 6);
    defer t.deinit(gpa);
    try testing.expectEqual(@as(u32, 1), t.width);
    try testing.expectEqual(@as(u8, 1), t.bgra[0]);
    const u = try oriented(gpa, px, 8);
    defer u.deinit(gpa);
    try testing.expectEqual(@as(u8, 2), u.bgra[0]);
    try testing.expectEqual(px.bgra.ptr, (try oriented(gpa, px, 1)).bgra.ptr);
}

test "pixels are enlarged, off Direct2D" {
    const gpa = std.testing.allocator;
    var g = try Graphics.init();
    defer g.deinit();
    var px = [_]u8{ 0, 0, 0, 255, 255, 255, 255, 255, 0, 0, 0, 255, 255, 255, 255, 255 };
    const big = try enlarged(gpa, .{ .width = 2, .height = 2, .bgra = &px }, 8, 8);
    defer big.deinit(gpa);
    try std.testing.expectEqual(@as(u32, 8), big.width);
    // Black on the left, white on the right (and grays between on Windows,
    // whose scaler is cubic: Wine's is not).
    try std.testing.expect(big.bgra[0] < 40 and big.bgra[7 * 4] > 215);
    try std.testing.expectEqual(@as(usize, 8 * 8 * 4), big.bgra.len);
}
