//! Draws the screenshot with its annotations and background: what the
//! editor shows, at its size there, and what is copied or saved, at the
//! capture's own.
const std = @import("std");
const com = @import("../com.zig");
const d2d = @import("../d2d.zig");
const image = @import("../image.zig");
const model = @import("model.zig");
const assets_mod = @import("assets.zig");

const Annotation = model.Annotation;
const Background = model.Background;
const Matrix = d2d.Matrix;

/// Where the output goes on a canvas: its top left, and its scale.
pub const Place = struct { x: f64 = 0, y: f64 = 0, scale: f64 = 1 };

/// What is drawn besides the annotations.
pub const Look = struct {
    turns: u2 = 0,
    background: Background = .{},
};

/// What shows around a selected annotation, on the canvas.
pub const Selection = struct {
    center: d2d.Point,
    half_w: f32,
    half_h: f32,
    angle: f32,
    rotatable: bool,
    degrees: u32,
};

/// The text Windows found (`ocr.zig`), on the canvas: the screenshot dims
/// but for `words`, and `selected` is filled as selected text is.
pub const TextMarks = struct { words: []const d2d.Rect, selected: []const d2d.Rect };

/// The handle that turns a selection is this far above it.
pub const turn_handle = 30;

const Uploaded = struct { version: u32, bitmap: com.Object };

/// A canvas and what was uploaded to it.
const Surface = struct {
    cv: d2d.Canvas,
    blurred: ?com.Object = null,
    /// Everything under the annotations, for `base_key`.
    base: ?com.Object = null,
    base_key: u64 = 0,
    images: std.AutoHashMapUnmanaged(u32, Uploaded) = .empty,

    fn deinit(s: *Surface, gpa: std.mem.Allocator) void {
        com.release(s.blurred);
        com.release(s.base);
        var it = s.images.valueIterator();
        while (it.next()) |v| com.release(v.bitmap);
        s.images.deinit(gpa);
        s.cv.deinit();
    }

    fn bitmapOf(s: *Surface, gpa: std.mem.Allocator, a: *const assets_mod.Asset) !com.Object {
        if (s.images.get(a.id)) |u| {
            if (u.version == a.version) return u.bitmap;
            com.release(u.bitmap);
            _ = s.images.remove(a.id);
        }
        const bitmap = try s.cv.upload(a.pixels);
        errdefer com.release(bitmap);
        try s.images.put(gpa, a.id, .{ .version = a.version, .bitmap = bitmap });
        return bitmap;
    }
};

pub const Scene = struct {
    gpa: std.mem.Allocator,
    g: *const d2d.Graphics,
    assets: *assets_mod.Assets,
    /// The capture, opaque; the caller's.
    original: d2d.Pixels,
    blurred: ?d2d.Pixels = null,
    preview: ?Surface = null,

    pub fn deinit(s: *Scene) void {
        if (s.preview) |*p| p.deinit(s.gpa);
        if (s.blurred) |b| b.deinit(s.gpa);
    }

    pub fn size(s: *const Scene) model.Size {
        return .{ .width = @floatFromInt(s.original.width), .height = @floatFromInt(s.original.height) };
    }

    /// What the editor shows, `w` × `h` pixels, `ui_scale` of them a point.
    /// Caller frees it.
    pub fn show(s: *Scene, gpa: std.mem.Allocator, w: u32, h: u32, around: d2d.Color, place: Place, look: Look, list: []const Annotation, selection: ?Selection, text: ?TextMarks, ui_scale: f32) ![]u8 {
        if (s.preview) |*p| if (p.cv.width != w or p.cv.height != h) {
            p.deinit(s.gpa);
            s.preview = null;
        };
        if (s.preview == null) s.preview = .{ .cv = try .init(s.g, w, h) };
        const sf = &s.preview.?;
        const cv = sf.cv;
        const out = try gpa.alloc(u8, @as(usize, w) * h * 4);
        errdefer gpa.free(out);
        const key = baseKey(place, look);
        if (sf.base == null or sf.base_key != key) {
            cv.begin();
            cv.clear(around);
            const drawn = s.drawBase(sf, place, look, true);
            try cv.end();
            try drawn;
            try cv.read(out);
            com.release(sf.base);
            sf.base = null;
            sf.base = try cv.upload(.{ .width = w, .height = h, .bgra = out });
            sf.base_key = key;
        }
        cv.begin();
        cv.image(sf.base.?, .{ .left = 0, .top = 0, .right = @floatFromInt(w), .bottom = @floatFromInt(h) }, false);
        const lit: anyerror!void = if (text) |t| lightWords(cv, sf.base.?, frameOf(s.size(), place, look), t.words) else {};
        const drawn = s.drawAll(sf, place, look, list);
        const marked: anyerror!void = if (text) |t| fillSelected(cv, t.selected, ui_scale) else {};
        const selected: anyerror!void = if (selection) |x| s.drawSelection(cv, x, ui_scale) else {};
        try cv.end();
        try lit;
        try drawn;
        try marked;
        try selected;
        try cv.read(out);
        return out;
    }

    /// The image to copy or save, at the capture's resolution.
    pub fn output(s: *Scene, look: Look, list: []const Annotation) !image.Image {
        const d = model.outputLayout(s.size(), look.turns, look.background).size;
        var sf: Surface = .{ .cv = try .init(s.g, @intFromFloat(d.width), @intFromFloat(d.height)) };
        defer sf.deinit(s.gpa);
        sf.cv.begin();
        const base = s.drawBase(&sf, .{}, look, false);
        const drawn = s.drawAll(&sf, .{}, look, list);
        try sf.cv.end();
        try base;
        try drawn;
        var out = try image.Image.alloc(s.gpa, sf.cv.width, sf.cv.height);
        errdefer out.deinit(s.gpa);
        try sf.cv.read(out.bgra);
        return out;
    }

    /// Draws each of `list` as an emoji, `side` pixels wide and high: null
    /// for one Windows has no colors for. Caller frees them.
    pub fn drawEmoji(s: *const Scene, gpa: std.mem.Allocator, side: u32, list: []const [2][]const u8, out: []?[]u8) !void {
        @memset(out, null);
        errdefer for (out) |px| if (px) |x| gpa.free(x);
        var cv: d2d.Canvas = try .init(s.g, side, side);
        defer cv.deinit();
        const black = try cv.solid(.hex(0));
        defer com.release(black);
        const px = try s.gpa.alloc(u8, @as(usize, side) * side * 4);
        defer s.gpa.free(px);
        const em = @as(f32, @floatFromInt(side)) * 0.72;
        const middle = @as(f32, @floatFromInt(side)) / 2;
        for (list, out) |emoji, *o| {
            const l = try s.g.layout(s.gpa, emoji[0], .emoji, em);
            defer com.release(l);
            const ink = try s.g.ink(s.gpa, emoji[0], .emoji);
            cv.begin();
            cv.clear(.{ .r = 0, .g = 0, .b = 0, .a = 0 });
            cv.text(.{ .x = middle - (ink.left + ink.right) / 2 * em, .y = middle - (ink.top + ink.bottom) / 2 * em }, l, black);
            try cv.end();
            try cv.read(px);
            var n: usize = 0;
            var i: usize = 0;
            while (i < px.len) : (i += 4) {
                if (px[i + 3] > 100 and @max(px[i], px[i + 1], px[i + 2]) - @min(px[i], px[i + 1], px[i + 2]) > 25) n += 1;
            }
            if (n > px.len / 4 / 100) o.* = try gpa.dupe(u8, px);
        }
    }

    // Under the annotations.

    fn drawBase(s: *Scene, sf: *Surface, place: Place, look: Look, smooth: bool) !void {
        const cv = sf.cv;
        const f = frameOf(s.size(), place, look);
        if (look.background.kind != .none) try s.drawBackground(sf, f.out, place.scale, look.background);
        try openFrame(cv, f);
        defer closeFrame(cv, f);
        cv.transform(f.matrix);
        const w: f32 = @floatFromInt(s.original.width);
        const h: f32 = @floatFromInt(s.original.height);
        const whole: d2d.Rect = .{ .left = 0, .top = 0, .right = w, .bottom = h };
        if (smooth and f.scale < 0.999) {
            // Scaled well first: Direct2D alone would skip pixels.
            const small = try s.g.scaled(s.gpa, s.original, atLeast1(w * f.scale), atLeast1(h * f.scale));
            defer small.deinit(s.gpa);
            const bitmap = try cv.upload(small);
            defer com.release(bitmap);
            cv.image(bitmap, whole, true);
        } else {
            const bitmap = try cv.upload(s.original);
            defer com.release(bitmap);
            cv.image(bitmap, whole, f.scale < 0.999);
        }
    }

    fn drawBackground(s: *Scene, sf: *Surface, r: d2d.Rect, scale: f64, b: Background) !void {
        const cv = sf.cv;
        const brush = if (b.kind == .gradient)
            try cv.gradient(.{ .x = r.left, .y = r.top }, .{ .x = r.right, .y = r.bottom }, .hex(b.color), .hex(b.end_color))
        else
            try cv.solid(.hex(b.color));
        defer com.release(brush);
        cv.fillRect(r, brush);
        if (b.kind != .image) return;
        const a = s.assets.get(b.asset) orelse return;
        // It covers the output, and what its blur brings in from outside.
        const sigma = b.blur * scale;
        const bleed: f32 = @floatCast(@ceil(sigma * 3));
        const w = r.right - r.left + bleed * 2;
        const h = r.bottom - r.top + bleed * 2;
        var cover: d2d.Canvas = try .init(s.g, atLeast1(w), atLeast1(h));
        defer cover.deinit();
        const bitmap = try cover.upload(a.pixels);
        defer com.release(bitmap);
        const pw: f32 = @floatFromInt(a.pixels.width);
        const ph: f32 = @floatFromInt(a.pixels.height);
        const k = @max(w / pw, h / ph);
        const x = (w - pw * k) / 2;
        const y = (h - ph * k) / 2;
        cover.begin();
        cover.clear(.hex(b.color));
        cover.image(bitmap, .{ .left = x, .top = y, .right = x + pw * k, .bottom = y + ph * k }, true);
        try cover.end();
        const px: d2d.Pixels = .{ .width = cover.width, .height = cover.height, .bgra = try s.gpa.alloc(u8, @as(usize, cover.width) * cover.height * 4) };
        defer px.deinit(s.gpa);
        try cover.read(px.bgra);
        try d2d.blur(s.gpa, px, sigma);
        const covered = try cv.upload(px);
        defer com.release(covered);
        const left = r.left - bleed;
        const top = r.top - bleed;
        cv.clip(r);
        cv.image(covered, .{ .left = left, .top = top, .right = left + @as(f32, @floatFromInt(px.width)), .bottom = top + @as(f32, @floatFromInt(px.height)) }, true);
        cv.unclip();
    }

    // The annotations.

    fn drawAll(s: *Scene, sf: *Surface, place: Place, look: Look, list: []const Annotation) !void {
        if (list.len == 0) return;
        const cv = sf.cv;
        const f = frameOf(s.size(), place, look);
        try openFrame(cv, f);
        defer closeFrame(cv, f);
        for (list) |a| if (a.kind == .blur) try s.drawBlur(sf, f.matrix, a);
        for (list) |a| if (a.kind != .blur) try s.draw(sf, f.matrix, a);
    }

    /// The capture blurred, shown through the stroke.
    fn drawBlur(s: *Scene, sf: *Surface, m: Matrix, a: Annotation) !void {
        const cv = sf.cv;
        if (s.blurred == null) {
            const px: d2d.Pixels = .{ .width = s.original.width, .height = s.original.height, .bgra = try s.gpa.dupe(u8, s.original.bgra) };
            errdefer px.deinit(s.gpa);
            try d2d.blur(s.gpa, px, 12);
            s.blurred = px;
        }
        if (sf.blurred == null) sf.blurred = try cv.upload(s.blurred.?);
        const t = a.transform;
        const own: Matrix = .{ .a = @floatCast(t.sx), .d = @floatCast(t.sy), .dx = @floatCast(t.x), .dy = @floatCast(t.y) };
        // The stroke moved; what it blurs stays.
        const brush = try cv.pattern(sf.blurred.?, .{ .a = 1 / own.a, .d = 1 / own.d, .dx = -own.dx / own.a, .dy = -own.dy / own.d });
        defer com.release(brush);
        cv.transform(own.then(m));
        const pts = try s.gpa.alloc(d2d.Point, a.points.len);
        defer s.gpa.free(pts);
        for (pts, a.points) |*p, q| p.* = point(q);
        try strokeOrDot(cv, pts, brush, @floatCast(a.width));
    }

    fn draw(s: *Scene, sf: *Surface, m: Matrix, a: Annotation) !void {
        const cv = sf.cv;
        const b = model.frameBounds(a);
        const c = point(b.center());
        cv.transform(if (a.angle() == 0) m else Matrix.rotation(@floatCast(a.angle()), c.x, c.y).then(m));
        if (a.kind == .image) {
            const bitmap = try sf.bitmapOf(s.gpa, s.assets.get(a.asset) orelse return error.MissingImage);
            return cv.image(bitmap, .{ .left = @floatCast(b.x), .top = @floatCast(b.y), .right = @floatCast(b.right), .bottom = @floatCast(b.bottom) }, true);
        }
        const width: f32 = @floatCast(a.width);
        const brush = try cv.solid(.hex(a.color));
        defer com.release(brush);
        switch (a.kind) {
            .line, .arrow => {
                const r = model.arrowOf(a);
                const shaft = [_]d2d.Point{ point(r.start), point(r.end) };
                const head = [_]d2d.Point{ point(r.head[0]), point(r.end), point(r.head[1]) };
                const both = [_][]const d2d.Point{ &shaft, &head };
                try cv.strokeLines(both[0..if (a.kind == .line) 1 else 2], brush, width);
            },
            .rectangle => {
                const p = point(a.transform.point(a.start));
                const q = point(a.transform.point(a.end));
                cv.strokeRect(.{ .left = @min(p.x, q.x), .top = @min(p.y, q.y), .right = @max(p.x, q.x), .bottom = @max(p.y, q.y) }, brush, width, .round);
            },
            .circle => {
                const e = model.ellipseOf(a);
                cv.strokeEllipse(point(e.center), @floatCast(e.rx), @floatCast(e.ry), brush, width);
            },
            .freehand => {
                const pts = try s.gpa.alloc(d2d.Point, a.points.len);
                defer s.gpa.free(pts);
                for (pts, a.points) |*p, q| p.* = point(a.transform.point(q));
                try strokeOrDot(cv, pts, brush, width);
            },
            .text, .emoji => {
                const l = try s.g.layout(s.gpa, a.content, if (a.kind == .text) .text else .emoji, @floatCast(a.size));
                defer com.release(l);
                cv.text(point(a.position), l, brush);
            },
            .blur, .image => unreachable,
        }
    }

    // The selection.

    /// Dims the screenshot, then shows the words as they are: the text
    /// stands out, as what can be selected.
    fn lightWords(cv: d2d.Canvas, base: com.Object, f: Frame, words: []const d2d.Rect) !void {
        const dim = try cv.solid(.{ .r = 0, .g = 0, .b = 0, .a = 0.3 });
        defer com.release(dim);
        cv.fillRound(f.rect, f.radius, dim);
        for (words) |r| {
            const part: d2d.Rect = .{ .left = @max(r.left, f.rect.left), .top = @max(r.top, f.rect.top), .right = @min(r.right, f.rect.right), .bottom = @min(r.bottom, f.rect.bottom) };
            if (part.right > part.left and part.bottom > part.top) cv.imagePart(base, part);
        }
    }

    /// The selected text, as a text field shows its selection.
    fn fillSelected(cv: d2d.Canvas, bands: []const d2d.Rect, k: f32) !void {
        if (bands.len == 0) return;
        const on = try cv.solid(.{ .r = 0.23, .g = 0.51, .b = 0.96, .a = 0.36 });
        defer com.release(on);
        for (bands) |r| cv.fillRound(r, 3 * k, on);
    }

    fn drawSelection(s: *const Scene, cv: d2d.Canvas, x: Selection, k: f32) anyerror!void {
        const white = try cv.solid(.hex(0xffffff));
        defer com.release(white);
        const dark = try cv.solid(.hex(0x0a0a0a));
        defer com.release(dark);
        const m = Matrix.rotation(x.angle, x.center.x, x.center.y);
        cv.transform(m);
        defer cv.transform(.{});
        const r: d2d.Rect = .{ .left = x.center.x - x.half_w, .top = x.center.y - x.half_h, .right = x.center.x + x.half_w, .bottom = x.center.y + x.half_h };
        cv.strokeRect(r, white, k, .round);
        cv.strokeRect(r, dark, k, .dashed);
        const turn: d2d.Point = .{ .x = x.center.x, .y = r.top - turn_handle * k };
        if (x.rotatable) {
            const stem = [_]d2d.Point{ .{ .x = x.center.x, .y = r.top }, turn };
            try cv.strokeLines(&.{&stem}, dark, 3 * k);
            try cv.strokeLines(&.{&stem}, white, k);
        }
        for (model.handles) |h| {
            const at: d2d.Point = .{ .x = x.center.x + @as(f32, @floatCast(h.hx())) * x.half_w, .y = x.center.y + @as(f32, @floatCast(h.hy())) * x.half_h };
            cv.fillRect(square(at, 5 * k), dark);
            cv.fillRect(square(at, 4 * k), white);
        }
        if (!x.rotatable) return;
        cv.fillEllipse(turn, 12 * k, 12 * k, white);
        cv.fillEllipse(turn, 11 * k, 11 * k, dark);
        // An arrow around the middle.
        var arc: [22]d2d.Point = undefined;
        for (&arc, 0..) |*p, i| {
            const t = -0.9 + 5.2 * @as(f32, @floatFromInt(i)) / 21;
            p.* = .{ .x = turn.x + 5 * k * @cos(t), .y = turn.y + 5 * k * @sin(t) };
        }
        const tip = arc[0];
        const head = [_]d2d.Point{ .{ .x = tip.x - 4 * k, .y = tip.y + 0.5 * k }, tip, .{ .x = tip.x + 1 * k, .y = tip.y - 4 * k } };
        try cv.strokeLines(&.{ &arc, &head }, white, 1.5 * k);
        // The angle, upright.
        const ly = r.top - 57 * k;
        const at: d2d.Point = .{ .x = x.center.x * m.a + ly * m.c + m.dx, .y = x.center.x * m.b + ly * m.d + m.dy };
        cv.transform(.{});
        var buf: [16]u8 = undefined;
        const label = std.fmt.bufPrint(&buf, "{d}°", .{x.degrees}) catch unreachable;
        const l = try s.g.layout(s.gpa, label, .text, 11 * k);
        defer com.release(l);
        const ink = try s.g.ink(s.gpa, label, .text);
        const w = ink.right * 11 * k;
        cv.fillRound(.{ .left = at.x - w / 2 - 4 * k, .top = at.y - 8 * k, .right = at.x + w / 2 + 4 * k, .bottom = at.y + 8 * k }, 3 * k, dark);
        cv.text(.{ .x = at.x - w / 2, .y = at.y - 7.5 * k }, l, white);
    }
};

fn square(at: d2d.Point, half: f32) d2d.Rect {
    return .{ .left = at.x - half, .top = at.y - half, .right = at.x + half, .bottom = at.y + half };
}

fn point(p: model.Point) d2d.Point {
    return .{ .x = @floatCast(p.x), .y = @floatCast(p.y) };
}

fn atLeast1(v: f32) u32 {
    return @max(1, @as(u32, @intFromFloat(@round(v))));
}

fn strokeOrDot(cv: d2d.Canvas, pts: []const d2d.Point, brush: com.Object, width: f32) !void {
    if (pts.len == 0) return;
    for (pts[1..]) |p| {
        if (p.x != pts[0].x or p.y != pts[0].y) return cv.strokeLines(&.{pts}, brush, width);
    }
    cv.fillEllipse(pts[0], width / 2, width / 2, brush);
}

const Frame = struct {
    /// The output on the canvas.
    out: d2d.Rect,
    /// The screenshot in it.
    rect: d2d.Rect,
    radius: f32,
    scale: f32,
    /// From the capture's pixels to the canvas's.
    matrix: Matrix,
};

pub fn frameOf(size: model.Size, place: Place, look: Look) Frame {
    const d = model.turnedSize(size, look.turns);
    const l = model.outputLayout(size, look.turns, look.background);
    const k = place.scale * l.scale;
    const x: f32 = @floatCast(place.x + l.x * place.scale);
    const y: f32 = @floatCast(place.y + l.y * place.scale);
    const w: f32 = @floatCast(d.width * k);
    const h: f32 = @floatCast(d.height * k);
    const e: f32 = @floatCast(k);
    const sw: f32 = @floatCast(size.width);
    const sh: f32 = @floatCast(size.height);
    const turn: Matrix = switch (look.turns) {
        0 => .{},
        1 => .{ .a = 0, .b = 1, .c = -1, .d = 0, .dx = sh },
        2 => .{ .a = -1, .d = -1, .dx = sw, .dy = sh },
        3 => .{ .a = 0, .b = -1, .c = 1, .d = 0, .dy = sw },
    };
    return .{
        .out = .{
            .left = @floatCast(place.x),
            .top = @floatCast(place.y),
            .right = @floatCast(place.x + l.size.width * place.scale),
            .bottom = @floatCast(place.y + l.size.height * place.scale),
        },
        .rect = .{ .left = x, .top = y, .right = x + w, .bottom = y + h },
        .radius = if (look.background.kind == .none) 0 else @min(@as(f32, @floatCast(look.background.radius * place.scale)), w / 2, h / 2),
        .scale = e,
        .matrix = turn.then(.{ .a = e, .d = e, .dx = x, .dy = y }),
    };
}

fn openFrame(cv: d2d.Canvas, f: Frame) !void {
    if (f.radius > 0) try cv.clipRound(f.rect, f.radius) else cv.clip(f.rect);
}

fn closeFrame(cv: d2d.Canvas, f: Frame) void {
    cv.transform(.{});
    if (f.radius > 0) cv.unclipRound() else cv.unclip();
}

fn baseKey(place: Place, look: Look) u64 {
    var h = std.hash.Wyhash.init(look.turns);
    const b = look.background;
    h.update(std.mem.asBytes(&[_]f64{ place.x, place.y, place.scale, b.padding, b.radius, b.blur }));
    h.update(std.mem.asBytes(&[_]u32{ @backingInt(b.kind), b.color, b.end_color, b.asset }));
    return h.final();
}

const testing = std.testing;

const Fixture = struct {
    g: d2d.Graphics,
    assets: assets_mod.Assets,
    scene: Scene,

    /// A capture 80 × 60, black on its left half and white on its right.
    fn init(f: *Fixture) !void {
        const gpa = testing.allocator;
        f.g = try .init();
        f.assets = .{ .gpa = gpa };
        const px: d2d.Pixels = .{ .width = 80, .height = 60, .bgra = try gpa.alloc(u8, 80 * 60 * 4) };
        for (0..60) |y| for (0..80) |x| {
            const v: u8 = if (x < 40) 0 else 255;
            px.bgra[(y * 80 + x) * 4 ..][0..4].* = .{ v, v, v, 255 };
        };
        f.scene = .{ .gpa = gpa, .g = &f.g, .assets = &f.assets, .original = px };
    }

    fn deinit(f: *Fixture) void {
        f.scene.deinit();
        f.scene.original.deinit(testing.allocator);
        f.assets.deinit();
        f.g.deinit();
    }
};

fn pixelAt(img: image.Image, x: usize, y: usize) [3]u8 {
    return img.bgra[(y * img.width + x) * 4 ..][0..3].*;
}

test "an output without annotations is the capture's pixels" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var out = try f.scene.output(.{}, &.{});
    defer out.deinit(testing.allocator);
    try testing.expectEqualSlices(u8, f.scene.original.bgra, out.bgra);
}

test "annotations are drawn on the output, colors over blur" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const pts = [_]model.Point{ .{ .x = 20, .y = 30 }, .{ .x = 60, .y = 30 } };
    var out = try f.scene.output(.{}, &.{
        .{ .id = 1, .kind = .line, .color = 0xff0000, .width = 4, .start = .{ .x = 40, .y = 5 }, .end = .{ .x = 40, .y = 55 } },
        .{ .id = 2, .kind = .blur, .width = 20, .points = &pts },
    });
    defer out.deinit(testing.allocator);
    try testing.expectEqual([3]u8{ 0, 0, 255 }, pixelAt(out, 40, 30));
    // Blurred: neither black nor white near the edge, and untouched above.
    const mid = pixelAt(out, 46, 30)[0];
    try testing.expect(mid > 120 and mid < 240);
    try testing.expectEqual([3]u8{ 255, 255, 255 }, pixelAt(out, 46, 10));
}

test "a turned screenshot swaps its sides and turns its annotations" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var out = try f.scene.output(.{ .turns = 1 }, &.{
        .{ .id = 1, .kind = .line, .color = 0x00ff00, .width = 6, .start = .{ .x = 5, .y = 10 }, .end = .{ .x = 30, .y = 10 } },
    });
    defer out.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 60), out.width);
    try testing.expectEqual(@as(u32, 80), out.height);
    // (15, 10) goes to (60 - 10, 15).
    try testing.expectEqual([3]u8{ 0, 255, 0 }, pixelAt(out, 50, 15));
    try testing.expectEqual([3]u8{ 0, 0, 0 }, pixelAt(out, 10, 10));
    try testing.expectEqual([3]u8{ 255, 255, 255 }, pixelAt(out, 10, 70));
}

test "a background grows the output and keeps the screenshot's pixels" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var out = try f.scene.output(.{ .background = .{ .kind = .color, .color = 0x0000ff, .padding = 10, .radius = 0 } }, &.{});
    defer out.deinit(testing.allocator);
    // 80 × 60 inside 100 × 75, at (10, 7), pixel for pixel.
    try testing.expectEqual(@as(u32, 100), out.width);
    try testing.expectEqual(@as(u32, 75), out.height);
    try testing.expectEqual([3]u8{ 255, 0, 0 }, pixelAt(out, 2, 2));
    try testing.expectEqual([3]u8{ 255, 0, 0 }, pixelAt(out, 95, 70));
    const o = f.scene.original;
    for (0..o.height) |y| try testing.expectEqualSlices(u8, o.bgra[y * o.width * 4 ..][0 .. o.width * 4], out.bgra[((y + 7) * out.width + 10) * 4 ..][0 .. o.width * 4]);
    var g = try f.scene.output(.{ .background = .{ .kind = .gradient, .color = 0x000000, .end_color = 0xffffff, .padding = 20, .radius = 100 } }, &.{});
    defer g.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 133), g.width);
    try testing.expect(pixelAt(g, 1, 1)[0] < 30 and pixelAt(g, 131, 98)[0] > 225);
}

test "images, emoji, text and shapes are drawn" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"8\" height=\"8\"><rect width=\"8\" height=\"8\" fill=\"#0000ff\"/></svg>";
    const a = try f.assets.add(&f.g, svg, true);
    var out = try f.scene.output(.{}, &.{
        .{ .id = 1, .kind = .image, .asset = a.id, .position = .{ .x = 4, .y = 4 }, .image_width = 8, .image_height = 8 },
        .{ .id = 2, .kind = .emoji, .content = "😀", .size = 24, .position = .{ .x = 8, .y = 26 } },
        .{ .id = 3, .kind = .text, .content = "HHH", .color = 0xff0000, .size = 24, .position = .{ .x = 42, .y = 2 } },
        .{ .id = 4, .kind = .circle, .color = 0xff00ff, .width = 4, .start = .{ .x = 50, .y = 35 }, .end = .{ .x = 70, .y = 55 } },
    });
    defer out.deinit(testing.allocator);
    try testing.expectEqual([3]u8{ 255, 0, 0 }, pixelAt(out, 8, 8));
    try testing.expectEqual([3]u8{ 255, 0, 255 }, pixelAt(out, 50, 45));
    var yellow: usize = 0;
    for (26..56) |y| for (8..40) |x| {
        const p = pixelAt(out, x, y);
        if (p[2] > 200 and p[1] > 120 and p[0] < 120) yellow += 1;
    };
    try testing.expect(yellow > 50);
    var red: usize = 0;
    for (2..30) |y| for (42..80) |x| {
        if (std.meta.eql(pixelAt(out, x, y), .{ 0, 0, 255 })) red += 1;
    };
    try testing.expect(red > 20);
    var drawn: [2]?[]u8 = undefined;
    try f.scene.drawEmoji(testing.allocator, 32, &.{ .{ "😀", "" }, .{ "a", "" } }, &drawn);
    defer for (drawn) |px| if (px) |x| testing.allocator.free(x);
    try testing.expect(drawn[0] != null and drawn[1] == null);
}

test "what the editor shows is the output, scaled in place" {
    const gpa = testing.allocator;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const line: Annotation = .{ .id = 1, .kind = .line, .color = 0xff0000, .width = 8, .start = .{ .x = 10, .y = 30 }, .end = .{ .x = 70, .y = 30 } };
    const sel: Selection = .{ .center = .{ .x = 60, .y = 50 }, .half_w = 20, .half_h = 12, .angle = 0, .rotatable = true, .degrees = 0 };
    for ([_]?Selection{ null, sel }) |s| {
        const out = try f.scene.show(gpa, 120, 100, .hex(0x737373), .{ .x = 40, .y = 35, .scale = 0.5 }, .{}, &.{line}, s, null, 1);
        defer gpa.free(out);
        const img: image.Image = .{ .width = 120, .height = 100, .bgra = out };
        try testing.expectEqual([3]u8{ 0x73, 0x73, 0x73 }, pixelAt(img, 5, 5));
        try testing.expectEqual([3]u8{ 0, 0, 255 }, pixelAt(img, 50, 50));
        try testing.expectEqual([3]u8{ 255, 255, 255 }, pixelAt(img, 70, 58));
        if (s != null) try testing.expectEqual([3]u8{ 255, 255, 255 }, pixelAt(img, 40, 38));
    }
}
