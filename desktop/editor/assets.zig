//! The images inserted in a capture: PNG, JPG and WebP files as their
//! pixels, SVG ones drawn at the size they are shown.
const std = @import("std");
const myzig = @import("myzig");
const d2d = @import("../d2d.zig");
const model = @import("model.zig");

pub const extensions = [_][]const u8{ "png", "jpg", "jpeg", "svg", "webp" };
pub const byte_limit = 20 * 1024 * 1024;
const memory_limit = 128 * 1024 * 1024;
const svg_limit = 1_000_000;

pub const Asset = struct {
    id: u32,
    pixels: d2d.Pixels,
    /// The SVG document, for one.
    svg: []u8 = &.{},
    /// Tells its pixels from its earlier ones.
    version: u32 = 0,
    width: f64,
    height: f64,

    fn deinit(a: *Asset, gpa: std.mem.Allocator) void {
        a.pixels.deinit(gpa);
        gpa.free(a.svg);
    }
};

pub const Error = error{ InvalidImageType, InvalidImage, ImageTooLarge, FileTooLarge, TooManyImages, ImageUnreadable, OutOfMemory, Graphics };

pub const Assets = struct {
    gpa: std.mem.Allocator,
    list: std.ArrayList(Asset) = .empty,
    next: u32 = 1,

    pub fn deinit(as: *Assets) void {
        for (as.list.items) |*a| a.deinit(as.gpa);
        as.list.deinit(as.gpa);
    }

    pub fn get(as: *const Assets, id: u32) ?*Asset {
        for (as.list.items) |*a| if (a.id == id) return a;
        return null;
    }

    fn memory(as: *const Assets) usize {
        var n: usize = 0;
        for (as.list.items) |a| n += a.pixels.bgra.len;
        return n;
    }

    /// The image of a file the user chose.
    pub fn open(as: *Assets, g: *const d2d.Graphics, io: std.Io, path: []const u8) Error!*Asset {
        const ext = std.fs.path.extension(path);
        for (extensions) |e| {
            if (ext.len > 0 and std.ascii.eqlIgnoreCase(e, ext[1..])) break;
        } else return error.InvalidImageType;
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, as.gpa, .limited(byte_limit + 1)) catch |err| return switch (err) {
            error.StreamTooLong => error.FileTooLarge,
            error.OutOfMemory => error.OutOfMemory,
            else => error.ImageUnreadable,
        };
        defer as.gpa.free(bytes);
        if (bytes.len == 0 or bytes.len > byte_limit) return error.FileTooLarge;
        return as.add(g, bytes, std.ascii.eqlIgnoreCase(ext, ".svg"));
    }

    pub fn add(as: *Assets, g: *const d2d.Graphics, bytes: []const u8, is_svg: bool) Error!*Asset {
        const gpa = as.gpa;
        var a: Asset = undefined;
        if (is_svg) {
            const size = try svgSize(bytes);
            try as.room(@ceil(size.width) * @ceil(size.height) * 4, 0);
            const px = try drawSvg(gpa, bytes, size.width, size.height);
            errdefer px.deinit(gpa);
            a = .{ .id = as.next, .pixels = px, .svg = try gpa.dupe(u8, bytes), .width = size.width, .height = size.height };
        } else {
            const px = g.decode(gpa, bytes, &model.validImageSize) catch |err| return switch (err) {
                error.NotAPicture => error.InvalidImage,
                else => |e| e,
            };
            errdefer px.deinit(gpa);
            try as.room(@floatFromInt(px.bgra.len), 0);
            a = .{ .id = as.next, .pixels = px, .width = @floatFromInt(px.width), .height = @floatFromInt(px.height) };
        }
        errdefer a.deinit(gpa);
        try as.list.append(gpa, a);
        as.next += 1;
        return &as.list.items[as.list.items.len - 1];
    }

    fn room(as: *const Assets, bytes: f64, freed: usize) Error!void {
        if (@as(f64, @floatFromInt(as.memory() - freed)) + bytes > memory_limit) return error.TooManyImages;
    }

    /// Draws an SVG again at the size it is shown, so that it stays sharp.
    pub fn sharpen(as: *Assets, id: u32, width: f64, height: f64) Error!void {
        const a = as.get(id) orelse return;
        if (a.svg.len == 0) return;
        const w = @ceil(width);
        const h = @ceil(height);
        if (!model.validImageSize(w, h)) return;
        if (a.pixels.width == @as(u32, @intFromFloat(w)) and a.pixels.height == @as(u32, @intFromFloat(h))) return;
        try as.room(w * h * 4, a.pixels.bgra.len);
        const px = try drawSvg(as.gpa, a.svg, w, h);
        a.pixels.deinit(as.gpa);
        a.pixels = px;
        a.version += 1;
    }

    /// Lets go of the images nothing shows.
    pub fn retain(as: *Assets, list: []const model.Annotation, background: u32) void {
        var i: usize = 0;
        while (i < as.list.items.len) {
            const id = as.list.items[i].id;
            const used = id == background or for (list) |x| {
                if (x.kind == .image and x.asset == id) break true;
            } else false;
            if (used) {
                i += 1;
            } else {
                as.list.items[i].deinit(as.gpa);
                _ = as.list.orderedRemove(i);
            }
        }
    }
};

fn drawSvg(gpa: std.mem.Allocator, bytes: []const u8, width: f64, height: f64) Error!d2d.Pixels {
    const w: u32 = @intFromFloat(@ceil(width));
    const h: u32 = @intFromFloat(@ceil(height));
    const px = myzig.ui.rasterizeSvg(gpa, bytes, w, h, .black) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidImage;
    return .{ .width = w, .height = h, .bgra = px };
}

/// The size an SVG document gives itself, in pixels.
fn svgSize(bytes: []const u8) Error!model.Size {
    if (bytes.len > svg_limit or !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidImage;
    const at = std.mem.find(u8, bytes, "<svg") orelse return error.InvalidImage;
    const end = std.mem.findScalarPos(u8, bytes, at, '>') orelse return error.InvalidImage;
    const tag = bytes[at..end];
    var box: ?model.Size = null;
    if (attribute(tag, "viewBox")) |v| {
        var n: [4]f64 = undefined;
        var count: usize = 0;
        var it = std.mem.tokenizeAny(u8, v, " ,\t\r\n");
        while (it.next()) |p| : (count += 1) {
            if (count == 4) return error.InvalidImage;
            n[count] = std.fmt.parseFloat(f64, p) catch return error.InvalidImage;
        }
        if (count == 4) box = .{ .width = n[2], .height = n[3] };
    }
    const w = length(attribute(tag, "width")) orelse if (box) |b| b.width else return error.InvalidImage;
    const h = length(attribute(tag, "height")) orelse if (box) |b| b.height else return error.InvalidImage;
    if (!(w >= 1 and h >= 1)) return error.InvalidImage;
    if (!model.validImageSize(@ceil(w), @ceil(h))) return error.ImageTooLarge;
    return .{ .width = w, .height = h };
}

fn attribute(tag: []const u8, name: []const u8) ?[]const u8 {
    var from: usize = 0;
    while (std.mem.findPos(u8, tag, from, name)) |i| {
        from = i + name.len;
        if (i == 0 or !std.ascii.isWhitespace(tag[i - 1])) continue;
        const rest = std.mem.trimStart(u8, tag[from..], " \t\r\n");
        if (rest.len == 0 or rest[0] != '=') continue;
        const value = std.mem.trimStart(u8, rest[1..], " \t\r\n");
        if (value.len < 2 or (value[0] != '"' and value[0] != '\'')) continue;
        const close = std.mem.findScalarPos(u8, value, 1, value[0]) orelse return null;
        return value[1..close];
    }
    return null;
}

fn length(value: ?[]const u8) ?f64 {
    const v = std.mem.trim(u8, value orelse return null, " \t\r\n");
    var n = v.len;
    while (n > 0 and std.ascii.isAlphabetic(v[n - 1])) n -= 1;
    const number = std.fmt.parseFloat(f64, v[0..n]) catch return null;
    const Unit = struct { []const u8, f64 };
    const units = [_]Unit{ .{ "", 1 }, .{ "px", 1 }, .{ "in", 96 }, .{ "cm", 96.0 / 2.54 }, .{ "mm", 96.0 / 25.4 }, .{ "pt", 96.0 / 72.0 }, .{ "pc", 16 } };
    for (units) |u| if (std.mem.eql(u8, u[0], v[n..])) return number * u[1];
    return null;
}

const testing = std.testing;

test "an SVG's size" {
    const a = try svgSize("<?xml version='1.0'?><svg xmlns='x' stroke-width=\"9\" width=\"2in\" height='50px'></svg>");
    try testing.expectEqual(@as(f64, 192), a.width);
    try testing.expectEqual(@as(f64, 50), a.height);
    const b = try svgSize("<svg viewBox=\"0 0 24,12\" width=\"100%\">");
    try testing.expectEqual(@as(f64, 24), b.width);
    try testing.expectEqual(@as(f64, 12), b.height);
    try testing.expectError(error.InvalidImage, svgSize("<html></html>"));
    try testing.expectError(error.ImageTooLarge, svgSize("<svg width='20000' height='10'>"));
}

test "images are added, drawn again at another size and let go" {
    const gpa = testing.allocator;
    var g = try d2d.Graphics.init();
    defer g.deinit();
    var as: Assets = .{ .gpa = gpa };
    defer as.deinit();
    const svg = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"8\" height=\"8\"><rect width=\"8\" height=\"8\" fill=\"#00ff00\"/></svg>";
    const a = try as.add(&g, svg, true);
    try testing.expectEqual([4]u8{ 0, 255, 0, 255 }, a.pixels.bgra[4 * 9 ..][0..4].*);
    const id = a.id;
    try as.sharpen(id, 16, 12);
    try testing.expectEqual(@as(u32, 16), as.get(id).?.pixels.width);
    try testing.expectError(error.InvalidImage, as.add(&g, "not a picture", false));
    as.retain(&.{}, id);
    try testing.expect(as.get(id) != null);
    as.retain(&.{}, 0);
    try testing.expect(as.get(id) == null);
}
