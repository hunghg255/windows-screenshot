//! Finds the text of a capture with Windows' own OCR (`Windows.Media.Ocr`),
//! on a thread of its own, so the editor stays responsive. Nothing leaves
//! the machine: the engine is part of Windows and reads the pixels here.
//!
//! WinRT is called through its raw ABI (vtables by index), as in
//! https://github.com/hunghg255/napi-zig-system-ocr (MIT): combase, shcore
//! and shlwapi load on first use, so no import library is needed.
//! The capture goes to the engine as a BMP in memory: `BitmapDecoder`
//! makes the `SoftwareBitmap` it reads.
const std = @import("std");
const com = @import("com.zig");
const text_layer = @import("editor/text_layer.zig");

const Object = com.Object;
const HRESULT = com.HRESULT;
const GUID = com.GUID;
const HSTRING = ?*anyopaque;
const WINAPI: std.builtin.CallingConvention = .winapi;

pub const TextLayer = text_layer.TextLayer;
pub const Word = text_layer.Word;

pub const Error = error{ TextDetectionUnavailable, NoTextLanguage, ImageTooLargeForText, TextDetectionFailed, Cancelled, OutOfMemory };

const IID_IAsyncInfo = GUID.parse("00000036-0000-0000-c000-000000000046");
const IID_IRandomAccessStream = GUID.parse("905a0fe1-bc53-11df-8c49-001e4fc686da");
const IID_IBitmapDecoderStatics = GUID.parse("438ccb26-bcef-4e95-bad6-23a822e58d01");
const IID_IBitmapFrameWithSoftwareBitmap = GUID.parse("fe287c9a-420c-4963-87ad-691436e08383");
const IID_IOcrEngineStatics = GUID.parse("5bffa85a-3384-3540-9940-699120d428a8");

// Vtable slots: IUnknown is 0..2, IInspectable 3..5, an interface's own
// methods start at 6.
const slot = struct {
    const query_interface = 0;
    // IAsyncInfo
    const async_status = 7;
    const async_error_code = 8;
    const async_cancel = 9;
    const async_close = 10;
    // IAsyncOperation<T>: 6 put_Completed, 7 get_Completed, 8 GetResults
    const async_get_results = 8;
    // IBitmapDecoderStatics
    const decoder_create_async = 14;
    // IBitmapFrameWithSoftwareBitmap
    const get_software_bitmap_async = 6;
    // IOcrEngineStatics
    const max_image_dimension = 6;
    const try_create_from_user_profile_languages = 10;
    // IOcrEngine
    const recognize_async = 6;
    // IOcrResult
    const result_lines = 6;
    const result_text_angle = 7;
    // IVectorView<T>
    const vector_get_at = 6;
    const vector_size = 7;
    // IOcrLine
    const line_words = 6;
    // IOcrWord
    const word_bounding_rect = 6;
    const word_text = 7;
    // IReference<double>
    const reference_value = 6;
};

const AsyncStatus = enum(i32) { started = 0, completed = 1, canceled = 2, failed = 3, _ };
const WinRect = extern struct { x: f32, y: f32, width: f32, height: f32 };

extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(WINAPI) ?*anyopaque;
extern "kernel32" fn GetProcAddress(module: ?*anyopaque, name: [*:0]const u8) callconv(WINAPI) ?*const anyopaque;
extern "kernel32" fn Sleep(ms: u32) callconv(WINAPI) void;

const Api = struct {
    RoInitialize: *const fn (i32) callconv(WINAPI) HRESULT,
    RoUninitialize: *const fn () callconv(WINAPI) void,
    RoGetActivationFactory: *const fn (HSTRING, *const GUID, *?*anyopaque) callconv(WINAPI) HRESULT,
    WindowsCreateString: *const fn ([*]const u16, u32, *HSTRING) callconv(WINAPI) HRESULT,
    WindowsDeleteString: *const fn (HSTRING) callconv(WINAPI) HRESULT,
    WindowsGetStringRawBuffer: *const fn (HSTRING, ?*u32) callconv(WINAPI) ?[*]const u16,
    SHCreateMemStream: *const fn (?[*]const u8, u32) callconv(WINAPI) ?*anyopaque,
    CreateRandomAccessStreamOverStream: *const fn (?*anyopaque, u32, *const GUID, *?*anyopaque) callconv(WINAPI) HRESULT,
};

/// Loads the entry points; null before Windows 10. Called on the worker,
/// one at a time (`Job` runs one detection).
fn loadApi() ?Api {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    const combase = LoadLibraryW(L("combase.dll")) orelse return null;
    const shlwapi = LoadLibraryW(L("shlwapi.dll")) orelse return null;
    const shcore = LoadLibraryW(L("shcore.dll")) orelse return null;
    var a: Api = undefined;
    inline for (@typeInfo(Api).@"struct".field_names) |name| {
        const module = if (std.mem.startsWith(u8, name, "SHCreate")) shlwapi else if (std.mem.startsWith(u8, name, "Create")) shcore else combase;
        const proc = GetProcAddress(module, name) orelse return null;
        @field(a, name) = @ptrCast(@alignCast(proc));
    }
    return a;
}

fn ok(hr: HRESULT) Error!void {
    if (hr < 0) return error.TextDetectionFailed;
}

fn get(comptime T: type, obj: Object, index: usize) Error!T {
    var out: T = undefined;
    try ok(com.callAs(HRESULT, obj, index, .{&out}));
    return out;
}

/// A getter of an object, which must be there.
fn getObject(obj: Object, index: usize) Error!Object {
    return (try get(?Object, obj, index)) orelse error.TextDetectionFailed;
}

fn queryInterface(obj: Object, iid: *const GUID) Error!Object {
    var out: ?Object = null;
    try ok(com.callAs(HRESULT, obj, slot.query_interface, .{ iid, &out }));
    return out orelse error.TextDetectionFailed;
}

/// Waits for an `IAsyncOperation<T>`, and gives its result. Cancelling
/// the job cancels it.
fn wait(op: Object, cancel: *const std.atomic.Value(bool)) Error!Object {
    const info = try queryInterface(op, &IID_IAsyncInfo);
    defer {
        _ = com.callAs(HRESULT, info, slot.async_close, .{});
        com.release(info);
    }
    while (true) switch (try get(AsyncStatus, info, slot.async_status)) {
        .started => {
            if (cancel.load(.acquire)) {
                _ = com.callAs(HRESULT, info, slot.async_cancel, .{});
                return error.Cancelled;
            }
            Sleep(2);
        },
        .completed => return getObject(op, slot.async_get_results),
        .canceled => return error.Cancelled,
        else => return error.TextDetectionFailed,
    };
}

const Strings = struct {
    a: Api,

    fn factory(s: Strings, comptime class: []const u8, iid: *const GUID) Error!Object {
        const wide = comptime std.unicode.utf8ToUtf16LeStringLiteral(class);
        var name: HSTRING = null;
        try ok(s.a.WindowsCreateString(wide, wide.len, &name));
        defer _ = s.a.WindowsDeleteString(name);
        var out: ?*anyopaque = null;
        if (s.a.RoGetActivationFactory(name, iid, &out) < 0) return error.TextDetectionUnavailable;
        return out orelse error.TextDetectionUnavailable;
    }

    fn utf8(s: Strings, arena: std.mem.Allocator, h: HSTRING) Error![]const u8 {
        if (h == null) return "";
        var len: u32 = 0;
        const p = s.a.WindowsGetStringRawBuffer(h, &len) orelse return "";
        return std.unicode.utf16LeToUtf8Alloc(arena, p[0..len]) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => "",
        };
    }
};

/// `bgra`, `width` × `height` top-down, as a 32-bit BMP file. Caller frees it.
pub fn bmp(gpa: std.mem.Allocator, width: u32, height: u32, bgra: []const u8) ![]u8 {
    const header = 14 + 40;
    const size = header + bgra.len;
    const out = try gpa.alloc(u8, size);
    @memset(out[0..header], 0);
    out[0] = 'B';
    out[1] = 'M';
    std.mem.writeInt(u32, out[2..6], @intCast(size), .little);
    std.mem.writeInt(u32, out[10..14], header, .little);
    std.mem.writeInt(u32, out[14..18], 40, .little);
    std.mem.writeInt(i32, out[18..22], @intCast(width), .little);
    // Negative: the first row is the top one.
    std.mem.writeInt(i32, out[22..26], -@as(i32, @intCast(height)), .little);
    std.mem.writeInt(u16, out[26..28], 1, .little);
    std.mem.writeInt(u16, out[28..30], 32, .little);
    std.mem.writeInt(u32, out[34..38], @intCast(bgra.len), .little);
    @memcpy(out[header..], bgra);
    return out;
}

/// The words of a BMP, in pixels of its image, line by line.
fn recognize(layer: *TextLayer, file: []const u8, cancel: *const std.atomic.Value(bool)) Error!void {
    const a = loadApi() orelse return error.TextDetectionUnavailable;
    const s: Strings = .{ .a = a };
    const arena = layer.arena.allocator();
    // RO_INIT_MULTITHREADED
    const init = a.RoInitialize(1);
    if (init < 0) return error.TextDetectionUnavailable;
    defer a.RoUninitialize();

    const stream = a.SHCreateMemStream(file.ptr, @intCast(file.len)) orelse return error.OutOfMemory;
    defer com.release(stream);
    var ras: ?*anyopaque = null;
    try ok(a.CreateRandomAccessStreamOverStream(stream, 0, &IID_IRandomAccessStream, &ras));
    defer com.release(ras);

    const decoders = try s.factory("Windows.Graphics.Imaging.BitmapDecoder", &IID_IBitmapDecoderStatics);
    defer com.release(decoders);
    var decoder_op: ?*anyopaque = null;
    try ok(com.callAs(HRESULT, decoders, slot.decoder_create_async, .{ ras.?, &decoder_op }));
    defer com.release(decoder_op);
    const decoder = try wait(decoder_op.?, cancel);
    defer com.release(decoder);
    const frame = try queryInterface(decoder, &IID_IBitmapFrameWithSoftwareBitmap);
    defer com.release(frame);
    const bitmap_op = try getObject(frame, slot.get_software_bitmap_async);
    defer com.release(bitmap_op);
    const bitmap = try wait(bitmap_op, cancel);
    defer com.release(bitmap);

    const engines = try s.factory("Windows.Media.Ocr.OcrEngine", &IID_IOcrEngineStatics);
    defer com.release(engines);
    const engine = (try get(?Object, engines, slot.try_create_from_user_profile_languages)) orelse return error.NoTextLanguage;
    defer com.release(engine);

    if (cancel.load(.acquire)) return error.Cancelled;
    var recognize_op: ?*anyopaque = null;
    try ok(com.callAs(HRESULT, engine, slot.recognize_async, .{ bitmap, &recognize_op }));
    defer com.release(recognize_op);
    const result = try wait(recognize_op.?, cancel);
    defer com.release(result);

    // Turned text is measured as if it were level: its boxes turn back
    // around the middle of the image.
    var angle: f64 = 0;
    if (get(?Object, result, slot.result_text_angle) catch null) |reference| {
        defer com.release(reference);
        angle = get(f64, reference, slot.reference_value) catch 0;
    }
    const width, const height = bmpSize(file);

    var words: std.ArrayList(Word) = .empty;
    const lines = try getObject(result, slot.result_lines);
    defer com.release(lines);
    const line_count = try get(u32, lines, slot.vector_size);
    var line_index: u32 = 0;
    for (0..line_count) |i| {
        var line_out: ?*anyopaque = null;
        try ok(com.callAs(HRESULT, lines, slot.vector_get_at, .{ @as(u32, @intCast(i)), &line_out }));
        const line = line_out orelse continue;
        defer com.release(line);
        const list = try getObject(line, slot.line_words);
        defer com.release(list);
        const n = try get(u32, list, slot.vector_size);
        var added = false;
        for (0..n) |j| {
            var word_out: ?*anyopaque = null;
            try ok(com.callAs(HRESULT, list, slot.vector_get_at, .{ @as(u32, @intCast(j)), &word_out }));
            const word = word_out orelse continue;
            defer com.release(word);
            const r = try get(WinRect, word, slot.word_bounding_rect);
            const h = try get(HSTRING, word, slot.word_text);
            defer _ = a.WindowsDeleteString(h);
            const t = try s.utf8(arena, h);
            if (t.len == 0) continue;
            var w = turned(.{ .text = t, .left = r.x, .top = r.y, .right = @as(f64, r.x) + r.width, .bottom = @as(f64, r.y) + r.height, .line = line_index }, angle, width, height);
            w.left = std.math.clamp(w.left, 0, width);
            w.right = std.math.clamp(w.right, 0, width);
            w.top = std.math.clamp(w.top, 0, height);
            w.bottom = std.math.clamp(w.bottom, 0, height);
            if (w.right <= w.left or w.bottom <= w.top) continue;
            try words.append(arena, w);
            added = true;
        }
        if (added) line_index += 1;
    }
    layer.words = words.items;
}

fn bmpSize(file: []const u8) struct { f64, f64 } {
    const w = std.mem.readInt(i32, file[18..22], .little);
    const h = std.mem.readInt(i32, file[22..26], .little);
    return .{ @floatFromInt(@abs(w)), @floatFromInt(@abs(h)) };
}

/// The box around `w` turned `degrees` clockwise about the middle of the
/// image: where a word Windows measured level is on the capture.
pub fn turned(w: Word, degrees: f64, width: f64, height: f64) Word {
    if (degrees == 0 or !std.math.isFinite(degrees)) return w;
    const r = std.math.degreesToRadians(degrees);
    const cx = width / 2;
    const cy = height / 2;
    var out = w;
    out.left = std.math.inf(f64);
    out.top = std.math.inf(f64);
    out.right = -std.math.inf(f64);
    out.bottom = -std.math.inf(f64);
    for ([_][2]f64{ .{ w.left, w.top }, .{ w.right, w.top }, .{ w.right, w.bottom }, .{ w.left, w.bottom } }) |p| {
        const dx = p[0] - cx;
        const dy = p[1] - cy;
        const x = cx + @cos(r) * dx - @sin(r) * dy;
        const y = cy + @sin(r) * dx + @cos(r) * dy;
        out.left = @min(out.left, x);
        out.right = @max(out.right, x);
        out.top = @min(out.top, y);
        out.bottom = @max(out.bottom, y);
    }
    return out;
}

/// Windows' OCR reads images up to this many pixels a side.
pub const max_side = 10000;

/// A detection under way on its thread. The main thread polls `done`,
/// then takes the words with `take`.
pub const Job = struct {
    file: []u8,
    thread: std.Thread,
    done: std.atomic.Value(bool) = .init(false),
    cancel: std.atomic.Value(bool) = .init(false),
    layer: TextLayer,
    err: ?Error = null,

    /// Starts on a copy of `bgra`. `gpa` must be the main thread's: the
    /// thread allocates from pages of its own.
    pub fn start(gpa: std.mem.Allocator, width: u32, height: u32, bgra: []const u8) !*Job {
        if (width > max_side or height > max_side) return error.ImageTooLargeForText;
        const j = try gpa.create(Job);
        errdefer gpa.destroy(j);
        const file = try bmp(std.heap.page_allocator, width, height, bgra);
        errdefer std.heap.page_allocator.free(file);
        j.* = .{ .file = file, .thread = undefined, .layer = .{ .arena = .init(std.heap.page_allocator) } };
        j.thread = try std.Thread.spawn(.{}, run, .{j});
        return j;
    }

    fn run(j: *Job) void {
        recognize(&j.layer, j.file, &j.cancel) catch |err| {
            j.err = err;
        };
        j.done.store(true, .release);
    }

    pub fn finished(j: *const Job) bool {
        return j.done.load(.acquire);
    }

    /// The words found, once `finished`; the job is gone after.
    pub fn take(j: *Job, gpa: std.mem.Allocator) Error!TextLayer {
        j.thread.join();
        const err = j.err;
        const layer = j.layer;
        std.heap.page_allocator.free(j.file);
        gpa.destroy(j);
        if (err) |e| {
            var l = layer;
            l.deinit();
            return e;
        }
        return layer;
    }

    /// Stops it, waiting for its thread.
    pub fn abandon(j: *Job, gpa: std.mem.Allocator) void {
        j.cancel.store(true, .release);
        var layer = j.take(gpa) catch return;
        layer.deinit();
    }
};

const testing = std.testing;

test "a capture becomes a top-down 32-bit BMP" {
    const px = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8 };
    const file = try bmp(testing.allocator, 2, 1, &px);
    defer testing.allocator.free(file);
    try testing.expectEqualStrings("BM", file[0..2]);
    try testing.expectEqual(@as(usize, 62), file.len);
    try testing.expectEqual(@as(i32, -1), std.mem.readInt(i32, file[22..26], .little));
    const w, const h = bmpSize(file);
    try testing.expectEqual(@as(f64, 2), w);
    try testing.expectEqual(@as(f64, 1), h);
    try testing.expectEqualSlices(u8, &px, file[54..]);
}

test "a word measured level turns back onto the capture" {
    const w: Word = .{ .text = "a", .left = 40, .top = 45, .right = 60, .bottom = 55, .line = 0 };
    try testing.expectEqual(w, turned(w, 0, 100, 100));
    const t = turned(w, 90, 100, 100);
    try testing.expectApproxEqAbs(@as(f64, 45), t.left, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 40), t.top, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 55), t.right, 1e-9);
    try testing.expectApproxEqAbs(@as(f64, 60), t.bottom, 1e-9);
}
