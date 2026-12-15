//! The editor's annotations: their geometry, how they move, resize and
//! turn, and which one a point hits. Plain math, without drawing: every
//! coordinate is in pixels of the captured image, whatever the zoom and
//! however the screenshot is turned.
const std = @import("std");

pub const Point = struct {
    x: f64 = 0,
    y: f64 = 0,

    fn plus(a: Point, b: Point) Point {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }
};

pub const Size = struct { width: f64, height: f64 };

pub const Box = struct {
    x: f64,
    y: f64,
    right: f64,
    bottom: f64,

    pub fn width(b: Box) f64 {
        return b.right - b.x;
    }

    pub fn height(b: Box) f64 {
        return b.bottom - b.y;
    }

    pub fn center(b: Box) Point {
        return .{ .x = (b.x + b.right) / 2, .y = (b.y + b.bottom) / 2 };
    }

    pub fn padded(b: Box, by: f64) Box {
        return .{ .x = b.x - by, .y = b.y - by, .right = b.right + by, .bottom = b.bottom + by };
    }

    pub fn contains(b: Box, p: Point) bool {
        return p.x >= b.x and p.x <= b.right and p.y >= b.y and p.y <= b.bottom;
    }

    fn around(points: []const Point) Box {
        var b: Box = .{ .x = points[0].x, .y = points[0].y, .right = points[0].x, .bottom = points[0].y };
        for (points[1..]) |p| b = .{ .x = @min(b.x, p.x), .y = @min(b.y, p.y), .right = @max(b.right, p.x), .bottom = @max(b.bottom, p.y) };
        return b;
    }

    fn corners(b: Box) [4]Point {
        return .{ .{ .x = b.x, .y = b.y }, .{ .x = b.right, .y = b.y }, .{ .x = b.right, .y = b.bottom }, .{ .x = b.x, .y = b.bottom } };
    }
};

/// A scale, then a move.
pub const Transform = struct {
    x: f64 = 0,
    y: f64 = 0,
    sx: f64 = 1,
    sy: f64 = 1,

    pub fn point(t: Transform, p: Point) Point {
        return .{ .x = p.x * t.sx + t.x, .y = p.y * t.sy + t.y };
    }

    pub fn inverse(t: Transform, p: Point) Point {
        return .{ .x = (p.x - t.x) / t.sx, .y = (p.y - t.y) / t.sy };
    }

    pub fn box(t: Transform, b: Box) Box {
        return .{ .x = b.x * t.sx + t.x, .y = b.y * t.sy + t.y, .right = b.right * t.sx + t.x, .bottom = b.bottom * t.sy + t.y };
    }
};

pub const Tool = enum { select, line, arrow, rectangle, circle, freehand, blur, text, emoji };
pub const Kind = enum { line, arrow, rectangle, circle, freehand, blur, text, emoji, image };

pub const Annotation = struct {
    id: u32,
    kind: Kind,
    rotation: f64 = 0,
    /// 0xRRGGBB, of everything but blur, emoji and images.
    color: u24 = 0,

    // Drawings.
    /// The stroke's, in image pixels.
    width: f64 = 0,
    start: Point = .{},
    end: Point = .{},
    /// Of freehand and blur strokes; the editor's memory.
    points: []const Point = &.{},
    transform: Transform = .{},

    // Text and emoji, from their top left; images too.
    position: Point = .{},
    /// UTF-8, the editor's memory.
    content: []const u8 = "",
    /// The font's size in image pixels.
    size: f64 = 0,
    /// What the content inks about `position`, at a font size of 1.
    ink: Box = .{ .x = 0, .y = 0, .right = 1, .bottom = 1.25 },

    // Images.
    asset: u32 = 0,
    image_width: f64 = 0,
    image_height: f64 = 0,

    pub fn isGlyph(a: Annotation) bool {
        return a.kind == .text or a.kind == .emoji;
    }

    pub fn hasPosition(a: Annotation) bool {
        return a.isGlyph() or a.kind == .image;
    }

    pub fn hasColor(a: Annotation) bool {
        return switch (a.kind) {
            .blur, .emoji, .image => false,
            else => true,
        };
    }

    /// Whether the size slider sets its stroke.
    pub fn hasStroke(a: Annotation) bool {
        return switch (a.kind) {
            .line, .arrow, .rectangle, .circle, .freehand => true,
            else => false,
        };
    }

    pub fn canRotate(a: Annotation) bool {
        return switch (a.kind) {
            .image, .line, .arrow, .rectangle, .text, .emoji => true,
            else => false,
        };
    }

    pub fn angle(a: Annotation) f64 {
        return if (a.canRotate()) a.rotation else 0;
    }

    /// Whether there is anything to keep of it.
    pub fn nonEmpty(a: Annotation) bool {
        return switch (a.kind) {
            .image => a.image_width > 0 and a.image_height > 0,
            .text, .emoji => std.mem.trim(u8, a.content, " \t\r\n").len > 0,
            .freehand, .blur => a.points.len > 0,
            else => std.math.hypot(a.end.x - a.start.x, a.end.y - a.start.y) >= 2,
        };
    }
};

const eps = 1e-8;

pub fn rotatePoint(p: Point, center: Point, angle: f64) Point {
    const x = p.x - center.x;
    const y = p.y - center.y;
    const c = @cos(angle);
    const s = @sin(angle);
    return .{ .x = center.x + x * c - y * s, .y = center.y + x * s + y * c };
}

pub fn normalizeAngle(angle: f64) f64 {
    return @mod(angle, 2 * std.math.pi);
}

/// Where a shape dragged from `start` to `end` ends; a square one stays in
/// the image.
pub fn shapeEnd(start: Point, end: Point, square: bool, image: Size) Point {
    if (!square) return end;
    const dx = end.x - start.x;
    const dy = end.y - start.y;
    const len = @min(
        @max(@abs(dx), @abs(dy)),
        if (dx < 0) start.x else image.width - start.x,
        if (dy < 0) start.y else image.height - start.y,
    );
    return .{ .x = start.x + (if (dx < 0) -len else len), .y = start.y + (if (dy < 0) -len else len) };
}

pub const Arrow = struct { start: Point, end: Point, head: [2]Point };

/// A line's or an arrow's ends as drawn, and the arrow's head.
pub fn arrowOf(a: Annotation) Arrow {
    const s = a.transform.point(a.start);
    const e = a.transform.point(a.end);
    const angle = std.math.atan2(e.y - s.y, e.x - s.x);
    const len = @min(std.math.hypot(e.x - s.x, e.y - s.y) * 0.6, @max(12, a.width * 3));
    var head: [2]Point = undefined;
    for (&head, [_]f64{ -std.math.pi / 6.0, std.math.pi / 6.0 }) |*h, off|
        h.* = .{ .x = e.x - len * @cos(angle + off), .y = e.y - len * @sin(angle + off) };
    return .{ .start = s, .end = e, .head = head };
}

pub const Ellipse = struct { center: Point, rx: f64, ry: f64 };

pub fn ellipseOf(a: Annotation) Ellipse {
    const r = @abs(a.end.x - a.start.x) / 2;
    return .{
        .center = a.transform.point(.{ .x = (a.start.x + a.end.x) / 2, .y = (a.start.y + a.end.y) / 2 }),
        .rx = r * a.transform.sx,
        .ry = r * a.transform.sy,
    };
}

fn pointsBox(points: []const Point) Box {
    return if (points.len == 0) .{ .x = 0, .y = 0, .right = 0, .bottom = 0 } else .around(points);
}

/// What it inks before it is turned.
pub fn frameBounds(a: Annotation) Box {
    const half = a.width / 2;
    return switch (a.kind) {
        .image => .{ .x = a.position.x, .y = a.position.y, .right = a.position.x + a.image_width, .bottom = a.position.y + a.image_height },
        .text, .emoji => {
            const x = a.position.x + a.ink.x * a.size;
            const y = a.position.y + a.ink.y * a.size;
            return .{ .x = x, .y = y, .right = @max(x + 2, a.position.x + a.ink.right * a.size), .bottom = @max(y + 2, a.position.y + a.ink.bottom * a.size) };
        },
        .rectangle, .line => Box.around(&.{ a.transform.point(a.start), a.transform.point(a.end) }).padded(half),
        .circle => {
            const e = ellipseOf(a);
            return (Box{ .x = e.center.x - e.rx, .y = e.center.y - e.ry, .right = e.center.x + e.rx, .bottom = e.center.y + e.ry }).padded(half);
        },
        .freehand => a.transform.box(pointsBox(a.points)).padded(half),
        .arrow => {
            const r = arrowOf(a);
            return Box.around(&.{ r.start, r.end, r.head[0], r.head[1] }).padded(half);
        },
        .blur => a.transform.box(pointsBox(a.points).padded(half)),
    };
}

/// What it inks as turned.
pub fn bounds(a: Annotation) Box {
    const b = frameBounds(a);
    if (a.angle() == 0) return b;
    var pts = b.corners();
    for (&pts) |*p| p.* = rotatePoint(p.*, b.center(), a.angle());
    return .around(&pts);
}

pub fn translated(a: Annotation, dx: f64, dy: f64) Annotation {
    var out = a;
    if (a.hasPosition()) {
        out.position = a.position.plus(.{ .x = dx, .y = dy });
    } else {
        out.transform.x += dx;
        out.transform.y += dy;
    }
    return out;
}

/// `after` (a text or emoji laid out anew) with its placement point where
/// `before`'s is on the image.
pub fn preserveOrigin(before: Annotation, after: Annotation) Annotation {
    const angle = before.angle();
    if (angle == 0) return after;
    const o = rotatePoint(before.position, frameBounds(before).center(), angle);
    const n = rotatePoint(after.position, frameBounds(after).center(), angle);
    return translated(after, o.x - n.x, o.y - n.y);
}

/// `after` (an arrow with another stroke) with its tip where `before`'s is.
pub fn preserveTip(before: Annotation, after: Annotation) Annotation {
    const o = rotatePoint(arrowOf(before).end, frameBounds(before).center(), before.angle());
    const n = rotatePoint(arrowOf(after).end, frameBounds(after).center(), after.angle());
    return translated(after, o.x - n.x, o.y - n.y);
}

/// The angle of an annotation turned by dragging from `start` to
/// `current`; `snap` keeps it on steps of 15°.
pub fn rotationFromPointer(original: f64, center: Point, start: Point, current: Point, snap: bool, previous: f64) f64 {
    if (std.math.hypot(current.x - center.x, current.y - center.y) < 2 or std.math.hypot(start.x - center.x, start.y - center.y) < 2) return previous;
    var angle = original + std.math.atan2(current.y - center.y, current.x - center.x) - std.math.atan2(start.y - center.y, start.x - center.x);
    const step = std.math.pi / 12.0;
    if (snap) angle = @round(angle / step) * step;
    return normalizeAngle(angle);
}

/// Moved by `delta`: kept in the image if it was, and never all out of it.
pub fn moved(a: Annotation, delta: Point, image: Size) Annotation {
    const b = bounds(a);
    const in_x = b.x >= 0 and b.right <= image.width;
    const in_y = b.y >= 0 and b.bottom <= image.height;
    return translated(
        a,
        clamp(delta.x, if (in_x) -b.x else 2 - b.right, if (in_x) image.width - b.right else image.width - 2 - b.x),
        clamp(delta.y, if (in_y) -b.y else 2 - b.bottom, if (in_y) image.height - b.bottom else image.height - 2 - b.y),
    );
}

/// `std.math.clamp` for bounds that may cross: the lower one wins.
fn clamp(v: f64, lo: f64, hi: f64) f64 {
    return @max(lo, @min(hi, v));
}

pub const Handle = enum {
    nw,
    n,
    ne,
    e,
    se,
    s,
    sw,
    w,

    /// -1 to the left, 1 to the right, 0 in the middle.
    pub fn hx(h: Handle) f64 {
        return switch (h) {
            .nw, .w, .sw => -1,
            .ne, .e, .se => 1,
            else => 0,
        };
    }

    /// -1 at the top, 1 at the bottom.
    pub fn hy(h: Handle) f64 {
        return switch (h) {
            .nw, .n, .ne => -1,
            .sw, .s, .se => 1,
            else => 0,
        };
    }

    fn corner(h: Handle) bool {
        return h.hx() != 0 and h.hy() != 0;
    }
};

pub const handles = std.enums.values(Handle);

fn handlePoint(b: Box, h: Handle, opposite: bool) Point {
    const d: f64 = if (opposite) -1 else 1;
    const c = b.center();
    return .{ .x = c.x + d * h.hx() * b.width() / 2, .y = c.y + d * h.hy() * b.height() / 2 };
}

fn resizedBox(box: Box, h: Handle, delta: Point, uniform: bool) Box {
    const minimum = 2;
    var b = box;
    // A line-like box needs some room before it can grow.
    if (b.width() < 2 or b.height() < 2) {
        b.right = b.x + @max(2, b.width());
        b.bottom = b.y + @max(2, b.height());
    }
    const w = @max(2, b.width());
    const ht = @max(2, b.height());
    var sx: f64 = if (h.hx() != 0) @max(minimum / w, (w + h.hx() * delta.x) / w) else 1;
    var sy: f64 = if (h.hy() != 0) @max(minimum / ht, (ht + h.hy() * delta.y) / ht) else 1;
    if (uniform) {
        const scale = if (h.corner()) (if (@abs(sx - 1) >= @abs(sy - 1)) sx else sy) else if (h.hx() != 0) sx else sy;
        sx = @max(minimum / w, minimum / ht, scale);
        sy = sx;
    }
    const a = handlePoint(b, h, true);
    return .{ .x = a.x + (b.x - a.x) * sx, .right = a.x + (b.right - a.x) * sx, .y = a.y + (b.y - a.y) * sy, .bottom = a.y + (b.bottom - a.y) * sy };
}

pub const text_min = 12;
pub const text_max = 160;
pub const emoji_min = 16;
pub const emoji_max = 256;

fn resizeLocal(a: Annotation, b: Box, h: Handle, delta: Point, aspect: bool) Annotation {
    const uniform = a.isGlyph() or (aspect and h.corner());
    const fixed_stroke = switch (a.kind) {
        .line, .rectangle, .circle, .freehand => true,
        else => false,
    };
    const next = if (fixed_stroke)
        resizedBox(b.padded(-a.width / 2), h, delta, uniform).padded(a.width / 2)
    else
        resizedBox(b, h, delta, uniform);
    var sx = next.width() / b.width();
    var sy = next.height() / b.height();
    const toward_x = if (h.hx() < 0) -delta.x else delta.x;
    const toward_y = if (h.hy() < 0) -delta.y else delta.y;
    var out = a;
    switch (a.kind) {
        .image => {
            out.image_width *= sx;
            out.image_height *= sy;
        },
        .text => out.size = clamp(a.size * sx, text_min, text_max),
        .emoji => out.size = clamp(a.size * sx, emoji_min, emoji_max),
        else => {
            const t = a.transform;
            if (a.kind == .arrow) {
                // The shaft resizes; the head is made again at its stroke.
                const r = arrowOf(a);
                const shaft = Box.around(&.{ r.start, r.end });
                const target = resizedBox(shaft, h, delta, uniform);
                const w = shaft.width();
                const ht = shaft.height();
                sx = if (w > eps) target.width() / w else 1;
                sy = if (ht > eps) target.height() / ht else 1;
                if (uniform and (w <= eps or ht <= eps)) {
                    if (w > eps) sx = @max(2 / w, 1 + toward_x / w);
                    if (ht > eps) sy = @max(2 / ht, 1 + toward_y / ht);
                }
            }
            if (fixed_stroke) {
                // The stroke keeps its width: only its center line scales.
                const ow = b.width() - a.width;
                const oh = b.height() - a.width;
                const nw = next.width() - a.width;
                const nh = next.height() - a.width;
                sx = if (ow > eps) nw / ow else 1;
                sy = if (oh > eps) nh / oh else 1;
                if ((a.kind == .freehand or a.kind == .line) and uniform and (ow <= eps or oh <= eps)) {
                    // A side of no length doesn't hold the proportions.
                    if (ow > eps) sx = @max(2 / ow, 1 + toward_x / ow);
                    if (oh > eps) sy = @max(2 / oh, 1 + toward_y / oh);
                }
                if (a.kind == .rectangle) out.end = .{
                    .x = if (ow > eps) a.end.x else a.start.x + nw / t.sx,
                    .y = if (oh > eps) a.end.y else a.start.y + nh / t.sy,
                };
            }
            out.transform = .{ .x = t.x, .y = t.y, .sx = t.sx * sx, .sy = t.sy * sy };
        },
    }
    const nb = frameBounds(out);
    const o = rotatePoint(handlePoint(b, h, true), b.center(), a.angle());
    const n = rotatePoint(handlePoint(nb, h, true), nb.center(), a.angle());
    return translated(out, o.x - n.x, o.y - n.y);
}

/// Resized by dragging `h` by `delta`; `aspect` keeps the proportions. Its
/// opposite side stays, and it stays in the image if it was.
pub fn resized(a: Annotation, h: Handle, delta: Point, aspect: bool, image: Size) Annotation {
    if (delta.x == 0 and delta.y == 0) return a;
    const b = frameBounds(a);
    const world = bounds(a);
    var local = rotatePoint(delta, .{}, -a.angle());
    const tol = 1e-7;
    const in_x = world.x >= -tol and world.right <= image.width + tol;
    const in_y = world.y >= -tol and world.bottom <= image.height + tol;
    if (a.angle() == 0 and !a.hasPosition() and !(aspect and h.corner())) {
        // Each axis stops at the image's edge on its own.
        if (in_x and h.hx() < 0) local.x = @max(-world.x, local.x);
        if (in_x and h.hx() > 0) local.x = @min(image.width - world.right, local.x);
        if (in_y and h.hy() < 0) local.y = @max(-world.y, local.y);
        if (in_y and h.hy() > 0) local.y = @min(image.height - world.bottom, local.y);
    }
    const Fits = struct {
        in_x: bool,
        in_y: bool,
        image: Size,

        fn ok(f: @This(), c: Annotation) bool {
            if (c.kind == .image and !validImageSize(c.image_width, c.image_height)) return false;
            const x = bounds(c);
            return (!f.in_x or (x.x >= -tol and x.right <= f.image.width + tol)) and
                (!f.in_y or (x.y >= -tol and x.bottom <= f.image.height + tol));
        }
    };
    const fits: Fits = .{ .in_x = in_x, .in_y = in_y, .image = image };
    const whole = resizeLocal(a, b, h, local, aspect);
    if (fits.ok(whole)) return whole;
    // Along the drag, the last size that fits.
    var lo: f64 = 0;
    var hi: f64 = 1;
    var best = a;
    for (0..40) |_| {
        const mid = (lo + hi) / 2;
        const next = resizeLocal(a, b, h, .{ .x = local.x * mid, .y = local.y * mid }, aspect);
        if (fits.ok(next)) {
            lo = mid;
            best = next;
        } else hi = mid;
    }
    return best;
}

/// Whether an image this large may be inserted.
pub fn validImageSize(width: f64, height: f64) bool {
    return width > 0 and height > 0 and width <= 16384 and height <= 16384 and width * height <= 24_000_000;
}

pub const Axis = enum { width, height };

/// An inserted image with one side set, about its center.
pub fn setImageSize(a: Annotation, axis: Axis, value: f64, locked: bool, image: Size) error{ ImageTooLarge, ImageTooSmall, ImageOutside }!Annotation {
    const scale = value / (if (axis == .width) a.image_width else a.image_height);
    const w = if (axis == .width) value else if (locked) a.image_width * scale else a.image_width;
    const h = if (axis == .height) value else if (locked) a.image_height * scale else a.image_height;
    if (!(w >= 2 and h >= 2)) return error.ImageTooSmall;
    if (!validImageSize(w, h)) return error.ImageTooLarge;
    const c = frameBounds(a).center();
    var next = a;
    next.image_width = w;
    next.image_height = h;
    next.position = .{ .x = c.x - w / 2, .y = c.y - h / 2 };
    const o = bounds(a);
    const b = bounds(next);
    const tol = 1e-7;
    const was_x = o.x >= -tol and o.right <= image.width + tol;
    const was_y = o.y >= -tol and o.bottom <= image.height + tol;
    if ((was_x and (b.x < -tol or b.right > image.width + tol)) or (was_y and (b.y < -tol or b.bottom > image.height + tol))) return error.ImageOutside;
    return next;
}

// Hitting.

pub fn segmentDistance(p: Point, a: Point, b: Point) f64 {
    const dx = b.x - a.x;
    const dy = b.y - a.y;
    const d = dx * dx + dy * dy;
    const t = std.math.clamp(((p.x - a.x) * dx + (p.y - a.y) * dy) / (if (d == 0) 1 else d), 0, 1);
    return std.math.hypot(p.x - a.x - t * dx, p.y - a.y - t * dy);
}

/// From a point to an ellipse about the origin.
pub fn ellipseDistance(p: Point, rx: f64, ry: f64) f64 {
    // In the first quadrant, the longer axis across.
    var x = @abs(p.x);
    var y = @abs(p.y);
    var major = rx;
    var minor = ry;
    if (major < minor) {
        std.mem.swap(f64, &major, &minor);
        std.mem.swap(f64, &x, &y);
    }
    if (minor < eps) return std.math.hypot(@max(0, x - major), y);
    if (y < 1e-10) {
        const gap = major * major - minor * minor;
        const qx = if (gap > 0) major * major * x / gap else major;
        if (qx < major) return std.math.hypot(qx - x, minor * @sqrt(@max(0, 1 - (qx / major) * (qx / major))));
        return @abs(x - major);
    }
    // The closest point is q = r² p / (λ + r²): find λ by bisection.
    const ratio = (major / minor) * (major / minor);
    const zx = x / major;
    const zy = y / minor;
    var lo = zy - 1;
    var hi = @max(0, std.math.hypot(ratio * zx, zy) - 1);
    for (0..80) |_| {
        const mid = (lo + hi) / 2;
        if (mid == lo or mid == hi) break;
        const u = ratio * zx / (mid + ratio);
        const v = zy / (mid + 1);
        if (u * u + v * v > 1) lo = mid else hi = mid;
    }
    const root = (lo + hi) / 2;
    return std.math.hypot(ratio * x / (root + ratio) - x, y / (root + 1) - y);
}

pub fn hits(a: Annotation, at: Point, tolerance: f64) bool {
    const p = if (a.angle() != 0) rotatePoint(at, frameBounds(a).center(), -a.angle()) else at;
    const t = tolerance + a.width / 2;
    switch (a.kind) {
        .image => return frameBounds(a).padded(tolerance).contains(p),
        .text, .emoji => return frameBounds(a).padded(2 + tolerance).contains(p),
        .line, .arrow => {
            const r = arrowOf(a);
            if (segmentDistance(p, r.start, r.end) <= t) return true;
            if (a.kind == .arrow) for (r.head) |h| if (segmentDistance(p, r.end, h) <= t) return true;
            return false;
        },
        .circle => {
            const e = ellipseOf(a);
            return ellipseDistance(.{ .x = p.x - e.center.x, .y = p.y - e.center.y }, e.rx, e.ry) <= t;
        },
        .freehand => {
            for (a.points, 0..) |v, i| if (segmentDistance(p, a.transform.point(a.points[i -| 1]), a.transform.point(v)) <= t) return true;
            return false;
        },
        .blur => {
            const q = a.transform.inverse(p);
            const reach = tolerance / @min(a.transform.sx, a.transform.sy) + a.width / 2;
            for (a.points, 0..) |v, i| if (segmentDistance(q, a.points[i -| 1], v) <= reach) return true;
            return false;
        },
        .rectangle => {
            const b = Box.around(&.{ a.transform.point(a.start), a.transform.point(a.end) });
            return b.padded(t).contains(p) and @min(@abs(p.x - b.x), @abs(p.x - b.right), @abs(p.y - b.y), @abs(p.y - b.bottom)) <= t;
        },
    }
}

/// The annotation a point hits, the topmost first; blurs are under all
/// the others, whenever they were made.
pub fn hitTest(list: []const Annotation, at: Point, tolerance: f64) ?Annotation {
    for ([_]bool{ false, true }) |blur| {
        var i = list.len;
        while (i > 0) {
            i -= 1;
            if ((list[i].kind == .blur) == blur and hits(list[i], at, tolerance)) return list[i];
        }
    }
    return null;
}

// The screenshot turned by quarters.

/// A point of the image where it shows on the turned screenshot.
pub fn scenePoint(p: Point, image: Size, turns: u2) Point {
    return switch (turns) {
        0 => p,
        1 => .{ .x = image.height - p.y, .y = p.x },
        2 => .{ .x = image.width - p.x, .y = image.height - p.y },
        3 => .{ .x = p.y, .y = image.width - p.x },
    };
}

pub fn turnedSize(image: Size, turns: u2) Size {
    return if (turns % 2 == 1) .{ .width = image.height, .height = image.width } else image;
}

/// The largest output a background grows to: past it, the screenshot
/// shrinks inside the output instead.
pub const max_output_side = 16384;
pub const max_output_pixels = 64_000_000;

/// The output, and where the turned screenshot is in it, `scale` of its
/// pixels each of the output's.
pub const OutputLayout = struct { size: Size, x: f64 = 0, y: f64 = 0, scale: f64 = 1 };

/// The screenshot keeps its pixels: a background grows the output around
/// it, `padding` percent of the output each side, the screenshot at whole
/// pixels so that it stays sharp. An output past the limits keeps the
/// screenshot's size and shrinks it instead.
pub fn outputLayout(image: Size, turns: u2, b: Background) OutputLayout {
    const d = turnedSize(image, turns);
    const inset = b.inset();
    if (inset <= 0) return .{ .size = d };
    const w = @round(d.width / (1 - inset * 2));
    const h = @round(d.height / (1 - inset * 2));
    if (w > max_output_side or h > max_output_side or w * h > max_output_pixels)
        return .{ .size = d, .x = d.width * inset, .y = d.height * inset, .scale = 1 - inset * 2 };
    return .{ .size = .{ .width = w, .height = h }, .x = @floor((w - d.width) / 2), .y = @floor((h - d.height) / 2) };
}

/// A point of the turned screenshot on the image.
pub fn sourcePoint(p: Point, image: Size, turns: u2) Point {
    return scenePoint(p, turnedSize(image, turns), 0 -% turns);
}

// The background around the screenshot.

pub const Background = struct {
    kind: enum { none, color, gradient, image } = .none,
    color: u24 = 0x6366f1,
    end_color: u24 = 0xec4899,
    /// Percent of each side.
    padding: f64 = 12,
    radius: f64 = 16,
    blur: f64 = 0,
    asset: u32 = 0,

    pub fn inset(b: Background) f64 {
        return if (b.kind == .none) 0 else b.padding / 100;
    }
};

pub const Preset = struct { name: []const u8, color: u24, end_color: u24 };
pub const presets = [_]Preset{
    .{ .name = "Sunset", .color = 0x6366f1, .end_color = 0xec4899 },
    .{ .name = "Ocean", .color = 0x0c4a6e, .end_color = 0x22d3ee },
    .{ .name = "Forest", .color = 0x14532d, .end_color = 0xa3e635 },
    .{ .name = "Peach", .color = 0xfb7185, .end_color = 0xfed7aa },
    .{ .name = "Midnight", .color = 0x0f172a, .end_color = 0x475569 },
    .{ .name = "Lavender", .color = 0x7c3aed, .end_color = 0xddd6fe },
};

/// Why a text can't be kept, if it can't.
pub fn textError(s: []const u8) ?[]const u8 {
    if ((std.unicode.utf8CountCodepoints(s) catch 0) > 2000) return "Use at most 2,000 characters.";
    if (std.mem.countScalar(u8, s, '\n') >= 20) return "Use at most 20 lines.";
    return null;
}

const testing = std.testing;
const near = struct {
    fn f(want: f64, got: f64) !void {
        try testing.expectApproxEqAbs(want, got, 1e-6);
    }
}.f;
const canvas: Size = .{ .width = 800, .height = 600 };

fn shape(kind: Kind, x0: f64, y0: f64, x1: f64, y1: f64) Annotation {
    return .{ .id = 1, .kind = kind, .width = 4, .start = .{ .x = x0, .y = y0 }, .end = .{ .x = x1, .y = y1 } };
}

test "a square shape stays in the image" {
    const e = shapeEnd(.{ .x = 700, .y = 100 }, .{ .x = 790, .y = 400 }, true, canvas);
    try near(800, e.x);
    try near(200, e.y);
    const free = shapeEnd(.{ .x = 10, .y = 10 }, .{ .x = 30, .y = 15 }, false, canvas);
    try near(15, free.y);
}

test "an arrow's head is short on a short arrow" {
    const r = arrowOf(shape(.arrow, 0, 0, 10, 0));
    try near(10 - 6 * @cos(std.math.pi / 6.0), r.head[0].x);
    const long = arrowOf(shape(.arrow, 0, 0, 100, 0));
    try near(100 - 12 * @cos(std.math.pi / 6.0), long.head[1].x);
}

test "bounds include the stroke and the turn" {
    const b = frameBounds(shape(.rectangle, 10, 20, 110, 70));
    try near(8, b.x);
    try near(112, b.right);
    var a = shape(.rectangle, 10, 20, 110, 70);
    a.rotation = std.math.pi / 2.0;
    const t = bounds(a);
    try near(60 - 27, t.x);
    try near(45 + 52, t.bottom);
}

test "moving keeps a shape in the image" {
    const a = moved(shape(.rectangle, 10, 20, 110, 70), .{ .x = -500, .y = 5000 }, canvas);
    const b = bounds(a);
    try near(0, b.x);
    try near(600, b.bottom);
    // One already across an edge may go on, but not all the way out.
    const out = bounds(moved(shape(.rectangle, -50, 20, 110, 70), .{ .x = -5000, .y = 0 }, canvas));
    try near(2, out.right);
}

test "resizing keeps the stroke, the opposite side and the image's edge" {
    const a = shape(.rectangle, 100, 100, 200, 200);
    const r = frameBounds(resized(a, .e, .{ .x = 50, .y = 0 }, false, canvas));
    try near(98, r.x);
    try near(252, r.right);
    try near(202, r.bottom);
    const edge = frameBounds(resized(a, .se, .{ .x = 5000, .y = 10 }, false, canvas));
    try near(800, edge.right);
    try near(212, edge.bottom);
    const square = frameBounds(resized(a, .se, .{ .x = 100, .y = 20 }, true, canvas));
    try near(square.width(), square.height());
}

test "resizing a turned shape keeps its far corner on the image" {
    var a = shape(.rectangle, 300, 200, 400, 260);
    a.rotation = 0.5;
    const b = frameBounds(a);
    const before = rotatePoint(.{ .x = b.x, .y = b.y }, b.center(), 0.5);
    const n = frameBounds(resized(a, .se, .{ .x = 30, .y = 20 }, false, canvas));
    const after = rotatePoint(.{ .x = n.x, .y = n.y }, n.center(), 0.5);
    try near(before.x, after.x);
    try near(before.y, after.y);
}

test "a resized arrow keeps its head's size" {
    const a = resized(shape(.arrow, 100, 100, 200, 100), .e, .{ .x = 100, .y = 0 }, false, canvas);
    const r = arrowOf(a);
    try near(12, std.math.hypot(r.end.x - r.head[0].x, r.end.y - r.head[0].y));
    try testing.expect(r.end.x > 290);
}

test "text resizes within its sizes, emoji within theirs" {
    const t: Annotation = .{ .id = 1, .kind = .text, .size = 32, .content = "x", .position = .{ .x = 10, .y = 10 }, .ink = .{ .x = 0, .y = 0.2, .right = 2, .bottom = 1.2 } };
    try near(text_min, resized(t, .se, .{ .x = -1000, .y = -1000 }, false, canvas).size);
    try testing.expect(resized(t, .se, .{ .x = 1000, .y = 1000 }, false, .{ .width = 4000, .height = 4000 }).size == text_max);
}

test "turning follows the pointer and snaps" {
    const c: Point = .{ .x = 0, .y = 0 };
    try near(std.math.pi / 2.0, rotationFromPointer(0, c, .{ .x = 10, .y = 0 }, .{ .x = 0, .y = 10 }, false, 0));
    try near(std.math.pi / 12.0, rotationFromPointer(0, c, .{ .x = 10, .y = 0 }, .{ .x = 10, .y = 2.2 }, true, 0));
    try near(1, rotationFromPointer(0, c, .{ .x = 10, .y = 0 }, .{ .x = 1, .y = 0 }, false, 1));
}

test "a larger text keeps its turned origin" {
    var a: Annotation = .{ .id = 1, .kind = .text, .size = 20, .rotation = 1, .position = .{ .x = 50, .y = 60 }, .content = "a", .ink = .{ .x = 0, .y = 0, .right = 3, .bottom = 1 } };
    const before = rotatePoint(a.position, frameBounds(a).center(), 1);
    var big = a;
    big.size = 40;
    a = preserveOrigin(a, big);
    const after = rotatePoint(a.position, frameBounds(a).center(), 1);
    try near(before.x, after.x);
    try near(before.y, after.y);
}

test "points hit strokes, not what they enclose" {
    const r = shape(.rectangle, 100, 100, 200, 200);
    try testing.expect(hits(r, .{ .x = 100, .y = 150 }, 5));
    try testing.expect(!hits(r, .{ .x = 150, .y = 150 }, 5));
    const c = shape(.circle, 100, 100, 200, 200);
    try testing.expect(hits(c, .{ .x = 200, .y = 150 }, 5));
    try testing.expect(!hits(c, .{ .x = 150, .y = 150 }, 5));
    const l = shape(.line, 0, 0, 100, 100);
    try testing.expect(hits(l, .{ .x = 52, .y = 48 }, 5));
    try testing.expect(!hits(l, .{ .x = 80, .y = 20 }, 5));
}

test "the distance to an ellipse" {
    try near(5, ellipseDistance(.{ .x = 15, .y = 0 }, 10, 5));
    try near(5, ellipseDistance(.{ .x = 0, .y = 0 }, 10, 5));
    try near(10, ellipseDistance(.{ .x = 12, .y = 16 }, 10, 10));
}

test "colors are hit before the blur under them" {
    const pts = [_]Point{ .{ .x = 0, .y = 50 }, .{ .x = 100, .y = 50 } };
    const blur: Annotation = .{ .id = 2, .kind = .blur, .width = 30, .points = &pts };
    const line = shape(.line, 50, 0, 50, 100);
    try testing.expectEqual(@as(u32, 1), hitTest(&.{ line, blur }, .{ .x = 50, .y = 50 }, 5).?.id);
    try testing.expectEqual(@as(u32, 2), hitTest(&.{ line, blur }, .{ .x = 10, .y = 50 }, 5).?.id);
    try testing.expect(hitTest(&.{ line, blur }, .{ .x = 10, .y = 90 }, 5) == null);
}

test "points of a turned screenshot map back to the image" {
    for (0..4) |i| {
        const t: u2 = @intCast(i);
        const p: Point = .{ .x = 30, .y = 70 };
        const back = sourcePoint(scenePoint(p, canvas, t), canvas, t);
        try near(p.x, back.x);
        try near(p.y, back.y);
    }
    const p = scenePoint(.{ .x = 0, .y = 0 }, canvas, 1);
    try near(600, p.x);
    try near(0, p.y);
}

test "an image's side sets the other when locked" {
    const a: Annotation = .{ .id = 1, .kind = .image, .image_width = 100, .image_height = 50, .position = .{ .x = 350, .y = 275 } };
    const n = try setImageSize(a, .width, 200, true, canvas);
    try near(100, n.image_height);
    try near(300, n.position.x);
    try testing.expectError(error.ImageTooSmall, setImageSize(a, .height, 1, false, canvas));
    try testing.expectError(error.ImageOutside, setImageSize(a, .width, 900, false, canvas));
}

test "a background grows the output around the screenshot's pixels" {
    const s: Size = .{ .width = 1920, .height = 1080 };
    try testing.expectEqual(OutputLayout{ .size = s }, outputLayout(s, 0, .{}));
    const l = outputLayout(s, 1, .{ .kind = .color, .padding = 10 });
    try testing.expectEqual(@as(f64, 1350), l.size.width);
    try testing.expectEqual(@as(f64, 2400), l.size.height);
    try testing.expectEqual(@as(f64, 135), l.x);
    try testing.expectEqual(@as(f64, 1), l.scale);
    // Too large to grow: the screenshot shrinks as before.
    const big = outputLayout(.{ .width = 15000, .height = 2000 }, 0, .{ .kind = .color, .padding = 20 });
    try testing.expectEqual(@as(f64, 15000), big.size.width);
    try testing.expectApproxEqAbs(@as(f64, 0.6), big.scale, 1e-9);
    try testing.expectEqual(@as(f64, 3000), big.x);
}

test "texts too long or of too many lines" {
    try testing.expect(textError("Xin chào\nbạn") == null);
    const lines: [20]u8 = @splat('\n');
    try testing.expect(textError(&lines) != null);
    const long: [2001]u8 = @splat('a');
    try testing.expect(textError(&long) != null);
    try testing.expect(textError(long[0..2000]) == null);
}
