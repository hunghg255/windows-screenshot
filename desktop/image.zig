//! Captured images: the desktop composite, a region of it, and the PNGs
//! that are copied and saved.
const std = @import("std");
const geometry = @import("geometry.zig");

/// Opaque BGRA pixels, top-down, as GDI gives them.
pub const Image = struct {
    width: u32,
    height: u32,
    bgra: []u8,

    pub fn alloc(gpa: std.mem.Allocator, width: u32, height: u32) !Image {
        const bytes = try gpa.alloc(u8, @as(usize, width) * height * 4);
        return .{ .width = width, .height = height, .bgra = bytes };
    }

    pub fn deinit(img: *Image, gpa: std.mem.Allocator) void {
        gpa.free(img.bgra);
        img.* = undefined;
    }

    fn row(img: Image, y: usize) []u8 {
        const stride = @as(usize, img.width) * 4;
        return img.bgra[y * stride ..][0..stride];
    }

    /// A copy of the pixels of `r`, which must lie inside the image.
    pub fn crop(img: Image, gpa: std.mem.Allocator, r: geometry.Rect) !Image {
        const out = try alloc(gpa, @intCast(r.width), @intCast(r.height));
        const x: usize = @intCast(r.x);
        for (0..out.height) |y| @memcpy(out.row(y), img.row(@as(usize, @intCast(r.y)) + y)[x * 4 ..][0 .. out.width * 4]);
        return out;
    }
};

/// The frames of `layout`'s displays, in its order, as one image: each
/// frame goes where its display is. Frames are in desktop pixels already.
pub fn composite(gpa: std.mem.Allocator, layout: geometry.Layout, frames: []const Image) !Image {
    if (frames.len != layout.count) return error.MissingFrame;
    var out = try Image.alloc(gpa, @intCast(layout.bounds.width), @intCast(layout.bounds.height));
    // Black where no display is.
    @memset(std.mem.bytesAsSlice(u32, out.bgra), 0xff000000);
    for (layout.list(), frames) |d, frame| {
        const r = layout.pixels(d.bounds);
        const w = @min(frame.width, @as(u32, @intCast(r.width)));
        const h = @min(frame.height, @as(u32, @intCast(r.height)));
        const x: usize = @intCast(r.x);
        for (0..h) |y| @memcpy(out.row(@as(usize, @intCast(r.y)) + y)[x * 4 ..][0 .. w * 4], frame.row(y)[0 .. w * 4]);
    }
    return out;
}

/// A PNG of the image: RGB, each row filtered with Sub, deflated fast.
pub fn encodePng(gpa: std.mem.Allocator, img: Image) ![]u8 {
    const flate = std.compress.flate;
    var idat: std.Io.Writer.Allocating = try .initCapacity(gpa, 1 << 16);
    defer idat.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const z = try gpa.create(flate.Compress);
    defer gpa.destroy(z);
    z.* = try .init(&idat.writer, window, .zlib, .fastest);

    const line = try gpa.alloc(u8, @as(usize, img.width) * 3 + 1);
    defer gpa.free(line);
    line[0] = 1; // Sub: each byte less the one of the pixel on its left
    for (0..img.height) |y| {
        const src = img.row(y);
        var prev: [3]u8 = .{ 0, 0, 0 };
        for (0..img.width) |x| {
            const px: [3]u8 = .{ src[x * 4 + 2], src[x * 4 + 1], src[x * 4] };
            for (0..3) |c| line[1 + x * 3 + c] = px[c] -% prev[c];
            prev = px;
        }
        try z.writer.writeAll(line);
    }
    try z.finish();

    var out: std.Io.Writer.Allocating = try .initCapacity(gpa, idat.written().len + 64);
    errdefer out.deinit();
    try out.writer.writeAll(png_signature);
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], img.width, .big);
    std.mem.writeInt(u32, ihdr[4..8], img.height, .big);
    ihdr[8..13].* = .{ 8, 2, 0, 0, 0 }; // 8 bits, RGB, deflate, filters, no interlace
    try chunk(&out.writer, "IHDR", &ihdr);
    try chunk(&out.writer, "IDAT", idat.written());
    try chunk(&out.writer, "IEND", "");
    return out.toOwnedSlice();
}

const png_signature = "\x89PNG\r\n\x1a\n";

fn chunk(out: *std.Io.Writer, kind: *const [4]u8, data: []const u8) !void {
    try out.writeInt(u32, @intCast(data.len), .big);
    try out.writeAll(kind);
    try out.writeAll(data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    try out.writeInt(u32, crc.final(), .big);
}

const testing = std.testing;

fn solid(gpa: std.mem.Allocator, w: u32, h: u32, b: u8, g: u8, r: u8) !Image {
    var img = try Image.alloc(gpa, w, h);
    var i: usize = 0;
    while (i < img.bgra.len) : (i += 4) img.bgra[i..][0..4].* = .{ b, g, r, 255 };
    return img;
}

test "frames go where their displays are" {
    const gpa = testing.allocator;
    const layout = try geometry.Layout.init(&.{
        .{ .id = 1, .bounds = .{ .x = 0, .y = 0, .width = 2, .height = 1 } },
        .{ .id = 2, .bounds = .{ .x = -1, .y = 0, .width = 1, .height = 2 } },
    });
    var a = try solid(gpa, 2, 1, 1, 2, 3);
    defer a.deinit(gpa);
    var b = try solid(gpa, 1, 2, 9, 9, 9);
    defer b.deinit(gpa);
    var out = try composite(gpa, layout, &.{ a, b });
    defer out.deinit(gpa);
    try testing.expectEqual(@as(u32, 3), out.width);
    try testing.expectEqual(@as(u32, 2), out.height);
    try testing.expectEqualSlices(u8, &.{ 9, 9, 9, 255, 1, 2, 3, 255, 1, 2, 3, 255 }, out.bgra[0..12]);
    try testing.expectEqualSlices(u8, &.{ 9, 9, 9, 255, 0, 0, 0, 255 }, out.bgra[12..20]);

    var part = try out.crop(gpa, .{ .x = 1, .y = 0, .width = 2, .height = 1 });
    defer part.deinit(gpa);
    try testing.expectEqualSlices(u8, a.bgra, part.bgra);
}

test "an encoded PNG inflates to its filtered rows" {
    const gpa = testing.allocator;
    var img = try solid(gpa, 3, 2, 10, 20, 30);
    defer img.deinit(gpa);
    img.bgra[4..8].* = .{ 0, 0, 255, 255 };
    const png = try encodePng(gpa, img);
    defer gpa.free(png);
    try testing.expectEqualSlices(u8, png_signature, png[0..8]);

    // The IDAT chunk follows the signature and IHDR (8 + 25 bytes).
    const len = std.mem.readInt(u32, png[33..37], .big);
    try testing.expectEqualStrings("IDAT", png[37..41]);
    var in: std.Io.Reader = .fixed(png[41..][0..len]);
    var buf: [std.compress.flate.max_window_len]u8 = undefined;
    var inflate: std.compress.flate.Decompress = .init(&in, .zlib, &buf);
    var rows: [20]u8 = undefined;
    try inflate.reader.readSliceAll(&rows);
    try testing.expectEqualSlices(u8, &.{ 1, 30, 20, 10, 225, 236, 246, 31, 20, 10 }, rows[0..10]);
}
