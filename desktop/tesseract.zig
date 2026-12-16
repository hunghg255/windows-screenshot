//! Reads Vietnamese, which Windows' OCR has no language for, with
//! Tesseract (built from source by `third_party/tesseract/build.zig`) and
//! its Vietnamese model, both inside the executable. Nothing leaves the
//! machine, as with `ocr.zig`.
//!
//! Windows still finds where the lines are, which it does better on an
//! app's window; Tesseract reads each of them.
const std = @import("std");
const text_layer = @import("editor/text_layer.zig");

const Word = text_layer.Word;

pub const language: text_layer.Language = .{ .tag = "vi", .name = "Tiếng Việt" };

const model align(16) = @embedFile("vie.traineddata").*;

const Api = opaque {};
const Iterator = opaque {};
const PageIterator = opaque {};

// include/tesseract/capi.h
extern fn TessBaseAPICreate() callconv(.c) ?*Api;
extern fn TessBaseAPIDelete(*Api) callconv(.c) void;
extern fn TessBaseAPIInit5(*Api, [*]const u8, c_int, [*:0]const u8, c_int, ?*anyopaque, c_int, ?*anyopaque, ?*anyopaque, usize, c_int) callconv(.c) c_int;
extern fn TessBaseAPISetVariable(*Api, [*:0]const u8, [*:0]const u8) callconv(.c) c_int;
extern fn TessBaseAPISetPageSegMode(*Api, c_int) callconv(.c) void;
extern fn TessBaseAPISetImage(*Api, [*]const u8, c_int, c_int, c_int, c_int) callconv(.c) void;
extern fn TessBaseAPISetSourceResolution(*Api, c_int) callconv(.c) void;
extern fn TessBaseAPISetRectangle(*Api, c_int, c_int, c_int, c_int) callconv(.c) void;
extern fn TessBaseAPIRecognize(*Api, ?*anyopaque) callconv(.c) c_int;
extern fn TessBaseAPIGetIterator(*Api) callconv(.c) ?*Iterator;
extern fn TessResultIteratorDelete(*Iterator) callconv(.c) void;
extern fn TessResultIteratorNext(*Iterator, c_int) callconv(.c) c_int;
extern fn TessResultIteratorGetUTF8Text(*const Iterator, c_int) callconv(.c) ?[*:0]u8;
extern fn TessResultIteratorConfidence(*const Iterator, c_int) callconv(.c) f32;
extern fn TessResultIteratorGetPageIteratorConst(*const Iterator) callconv(.c) *const PageIterator;
extern fn TessPageIteratorBoundingBox(*const PageIterator, c_int, *c_int, *c_int, *c_int, *c_int) callconv(.c) c_int;
extern fn TessPageIteratorIsAtBeginningOf(*const PageIterator, c_int) callconv(.c) c_int;
// leptonica/src/pix.h
extern fn setMsgSeverity(c_int) callconv(.c) c_int;
extern fn TessDeleteText([*:0]const u8) callconv(.c) void;

const oem_lstm_only = 1;
const psm_single_line = 7;
const psm_sparse_text = 11;
const psm_raw_line = 13;
const ril_textline = 2;
const ril_word = 3;

/// Below this Tesseract is guessing: signs read so are icons, mostly.
const min_confidence = 30;

pub const Error = error{ TextDetectionFailed, Cancelled, OutOfMemory };

/// The words of a picture (`bgra`, `width` × `height`), in its pixels.
/// `found`: what Windows read there, for where the lines are; with none,
/// Tesseract looks for them. A line it makes nothing of stays as it was.
pub fn read(arena: std.mem.Allocator, width: u32, height: u32, bgra: []const u8, found: []const Word, cancel: *const std.atomic.Value(bool)) Error![]const Word {
    const pa = std.heap.page_allocator;
    const gray = try pa.alloc(u8, @as(usize, width) * height);
    defer pa.free(gray);
    for (gray, 0..) |*g, i| {
        const p = bgra[i * 4 ..][0..3];
        g.* = @intCast((@as(u32, p[0]) * 29 + @as(u32, p[1]) * 150 + @as(u32, p[2]) * 77) >> 8);
    }

    // Both write notes to stderr otherwise. 6: L_SEVERITY_NONE.
    _ = setMsgSeverity(6);
    const api = TessBaseAPICreate() orelse return error.OutOfMemory;
    defer TessBaseAPIDelete(api);
    if (TessBaseAPIInit5(api, &model, model.len, "vie", oem_lstm_only, null, 0, null, null, 0, 0) != 0) return error.TextDetectionFailed;
    _ = TessBaseAPISetVariable(api, "debug_file", "NUL");
    TessBaseAPISetImage(api, gray.ptr, @intCast(width), @intCast(height), 1, @intCast(width));
    TessBaseAPISetSourceResolution(api, 288);

    var words: std.ArrayList(Word) = .empty;
    var line: u32 = 0;
    if (found.len == 0) {
        TessBaseAPISetPageSegMode(api, psm_sparse_text);
        _ = try collect(arena, api, &words, &line);
        return words.items;
    }
    var rest = found;
    while (rest.len > 0) {
        if (cancel.load(.acquire)) return error.Cancelled;
        var n: usize = 1;
        while (n < rest.len and rest[n].line == rest[0].line) n += 1;
        const own = rest[0..n];
        rest = rest[n..];
        const r = lineRect(own, width, height);
        // As it is when its layout makes nothing of it.
        const read_it = for ([_]c_int{ psm_single_line, psm_raw_line }) |mode| {
            TessBaseAPISetPageSegMode(api, mode);
            TessBaseAPISetRectangle(api, r.left, r.top, r.width, r.height);
            if (try collect(arena, api, &words, &line)) break true;
        } else false;
        if (read_it) continue;
        for (own) |w| {
            var kept = w;
            kept.line = line;
            try words.append(arena, kept);
        }
        line += 1;
    }
    return words.items;
}

/// Adds the words of what `api` is set to; false when there are none.
fn collect(arena: std.mem.Allocator, api: *Api, words: *std.ArrayList(Word), line: *u32) Error!bool {
    if (TessBaseAPIRecognize(api, null) != 0) return error.TextDetectionFailed;
    const it = TessBaseAPIGetIterator(api) orelse return false;
    defer TessResultIteratorDelete(it);
    const page = TessResultIteratorGetPageIteratorConst(it);
    const before = words.items.len;
    var line_start = before;
    while (true) {
        if (TessPageIteratorIsAtBeginningOf(page, ril_textline) != 0 and words.items.len > line_start) {
            line.* += 1;
            line_start = words.items.len;
        }
        if (TessResultIteratorGetUTF8Text(it, ril_word)) |raw| {
            defer TessDeleteText(raw);
            const text = std.mem.trim(u8, std.mem.span(raw), " \r\n\t");
            var l: c_int = 0;
            var t: c_int = 0;
            var r: c_int = 0;
            var b: c_int = 0;
            if (text.len > 0 and (hasLetter(text) or TessResultIteratorConfidence(it, ril_word) >= min_confidence) and
                TessPageIteratorBoundingBox(page, ril_word, &l, &t, &r, &b) != 0 and r > l and b > t)
                try words.append(arena, .{
                    .text = try arena.dupe(u8, text),
                    .left = @floatFromInt(l),
                    .top = @floatFromInt(t),
                    .right = @floatFromInt(r),
                    .bottom = @floatFromInt(b),
                    .line = line.*,
                });
        }
        if (TessResultIteratorNext(it, ril_word) == 0) break;
    }
    if (words.items.len > line_start) line.* += 1;
    return words.items.len > before;
}

fn hasLetter(text: []const u8) bool {
    // Vietnamese letters with accents begin with these in UTF-8.
    for (text) |c| if (std.ascii.isAlphanumeric(c) or (c >= 0xc3 and c <= 0xc6) or c == 0xe1) return true;
    return false;
}

const Rect = struct { left: c_int, top: c_int, width: c_int, height: c_int };

/// Around a line's words, with room for the accents Windows leaves out of
/// their boxes ("Ấ", "ệ").
fn lineRect(words: []const Word, width: u32, height: u32) Rect {
    var l = words[0];
    for (words[1..]) |w| {
        l.left = @min(l.left, w.left);
        l.top = @min(l.top, w.top);
        l.right = @max(l.right, w.right);
        l.bottom = @max(l.bottom, w.bottom);
    }
    const pad = (l.bottom - l.top) * 0.25;
    const left: c_int = @intFromFloat(@floor(@max(l.left - pad, 0)));
    const top: c_int = @intFromFloat(@floor(@max(l.top - pad, 0)));
    const right: c_int = @intFromFloat(@ceil(@min(l.right + pad, @as(f64, @floatFromInt(width)))));
    const bottom: c_int = @intFromFloat(@ceil(@min(l.bottom + pad, @as(f64, @floatFromInt(height)))));
    return .{ .left = left, .top = top, .width = @max(right - left, 1), .height = @max(bottom - top, 1) };
}

const testing = std.testing;

test "a line is read with room for its accents, within the picture" {
    const words = [_]Word{
        .{ .text = "a", .left = 10, .top = 20, .right = 30, .bottom = 40, .line = 0 },
        .{ .text = "b", .left = 40, .top = 16, .right = 98, .bottom = 36, .line = 0 },
    };
    try testing.expectEqual(Rect{ .left = 4, .top = 10, .width = 96, .height = 36 }, lineRect(&words, 100, 100));
}

test "the Vietnamese model loads, and a blank picture has no words" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const white: [64 * 32 * 4]u8 = @splat(255);
    const cancel: std.atomic.Value(bool) = .init(false);
    try testing.expectEqual(0, (try read(arena.allocator(), 64, 32, &white, &.{}, &cancel)).len);
}

test "Vietnamese keeps its accents, where Windows found a line" {
    const d2d = @import("d2d.zig");
    const com = @import("com.zig");
    const gpa = testing.allocator;
    var g = try d2d.Graphics.init();
    defer g.deinit();
    var cv = try d2d.Canvas.init(&g, 900, 120);
    defer cv.deinit();
    const expected = "có thể là vừa thanh toán xong";
    const layout = try g.layout(gpa, expected, .text, 40);
    defer com.release(layout);
    cv.begin();
    cv.clear(.hex(0xffffff));
    const black = try cv.solid(.hex(0x000000));
    defer com.release(black);
    cv.text(.{ .x = 20, .y = 30 }, layout, black);
    try cv.end();
    const px = try gpa.alloc(u8, 900 * 120 * 4);
    defer gpa.free(px);
    try cv.read(px);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const cancel: std.atomic.Value(bool) = .init(false);
    const found = [_]Word{.{ .text = "c6 thé lå vüa", .left = 18, .top = 35, .right = 700, .bottom = 85, .line = 0 }};
    const words = try read(arena.allocator(), 900, 120, px, &found, &cancel);
    var said: std.ArrayList(u8) = .empty;
    for (words, 0..) |w, i| {
        if (i > 0) try said.append(arena.allocator(), ' ');
        try said.appendSlice(arena.allocator(), w.text);
        try testing.expectEqual(0, w.line);
    }
    try testing.expectEqualStrings(expected, said.items);
}
