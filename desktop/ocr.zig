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
const tesseract = @import("tesseract.zig");
const d2d = @import("d2d.zig");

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
const IID_IGlobalizationPreferencesStatics = GUID.parse("01bf4326-ed37-4e96-b0e9-c1340d1ea158");
const IID_IOcrEngineStatics = GUID.parse("5bffa85a-3384-3540-9940-699120d428a8");
const IID_ILanguageFactory = GUID.parse("9b0252ac-0c27-44f8-b792-9793fb66c63e");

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
    const available_recognizer_languages = 7;
    const try_create_from_language = 9;
    const try_create_from_user_profile_languages = 10;
    // IOcrEngine
    const recognize_async = 6;
    const recognizer_language = 7;
    // IGlobalizationPreferencesStatics
    const user_languages = 9;
    // ILanguageFactory
    const create_language = 6;
    // ILanguage
    const language_tag = 6;
    const language_native_name = 8;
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

/// Reads the words of `j`'s pixels, in pixels of them, line by line.
fn recognize(j: *Job) Error!void {
    const layer = &j.layer;
    const cancel = &j.cancel;
    const a = loadApi() orelse return error.TextDetectionUnavailable;
    const s: Strings = .{ .a = a };
    const arena = layer.arena.allocator();
    // RO_INIT_MULTITHREADED
    const init = a.RoInitialize(1);
    if (init < 0) return error.TextDetectionUnavailable;
    defer a.RoUninitialize();

    const engines = try s.factory("Windows.Media.Ocr.OcrEngine", &IID_IOcrEngineStatics);
    defer com.release(engines);
    layer.languages = try withVietnamese(arena, try available(s, arena, engines));
    // Windows has no Vietnamese: it finds the lines in a language it has,
    // and Tesseract reads them.
    const vietnamese = readsVietnamese(j.language orelse if (userHasVietnamese(s, arena)) tesseract.language.tag else null, layer.languages);
    const maybe_engine = try engineFor(s, engines, j.language);
    defer com.release(maybe_engine);
    if (maybe_engine == null and !vietnamese) return error.NoTextLanguage;
    if (vietnamese) {
        layer.language = tesseract.language;
    } else if (get(?Object, maybe_engine.?, slot.recognizer_language) catch null) |language| {
        defer com.release(language);
        layer.language = try describe(s, arena, language);
    }

    // Small text reads better larger: the pixels are enlarged first, up to
    // what the engine takes.
    const limit = get(u32, engines, slot.max_image_dimension) catch max_side;
    const k = enlargement(j.width, j.height, limit);
    const w: u32 = @intFromFloat(@round(@as(f64, @floatFromInt(j.width)) * k));
    const h: u32 = @intFromFloat(@round(@as(f64, @floatFromInt(j.height)) * k));
    const pa = std.heap.page_allocator;
    const px: d2d.Pixels = .{ .width = j.width, .height = j.height, .bgra = j.pixels };
    const big = if (k > 1) d2d.enlarged(pa, px, w, h) catch px else px;
    defer if (big.bgra.ptr != px.bgra.ptr) big.deinit(pa);
    // From the enlarged pixels back to the capture's.
    const kx = @as(f64, @floatFromInt(big.width)) / @as(f64, @floatFromInt(j.width));
    const ky = @as(f64, @floatFromInt(big.height)) / @as(f64, @floatFromInt(j.height));
    var words = if (maybe_engine) |engine| try recognizeWords(s, arena, engine, big, cancel) else &.{};
    if (vietnamese) words = try tesseract.read(arena, big.width, big.height, big.bgra, words, cancel);
    const out = try arena.dupe(Word, words);
    for (out) |*x| {
        x.left /= kx;
        x.right /= kx;
        x.top /= ky;
        x.bottom /= ky;
    }
    layer.words = out;
}

/// The words Windows reads on `big`, in its pixels, line by line.
fn recognizeWords(s: Strings, arena: std.mem.Allocator, engine: Object, big: d2d.Pixels, cancel: *const std.atomic.Value(bool)) Error![]const Word {
    const a = s.a;
    const pa = std.heap.page_allocator;
    const file = try bmp(pa, big.width, big.height, big.bgra);
    defer pa.free(file);
    if (cancel.load(.acquire)) return error.Cancelled;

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
    const width: f64 = @floatFromInt(big.width);
    const height: f64 = @floatFromInt(big.height);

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
        for (0..n) |wi| {
            var word_out: ?*anyopaque = null;
            try ok(com.callAs(HRESULT, list, slot.vector_get_at, .{ @as(u32, @intCast(wi)), &word_out }));
            const word = word_out orelse continue;
            defer com.release(word);
            const r = try get(WinRect, word, slot.word_bounding_rect);
            const hs = try get(HSTRING, word, slot.word_text);
            defer _ = a.WindowsDeleteString(hs);
            const t = try s.utf8(arena, hs);
            if (t.len == 0) continue;
            var x = turned(.{ .text = t, .left = r.x, .top = r.y, .right = @as(f64, r.x) + r.width, .bottom = @as(f64, r.y) + r.height, .line = line_index }, angle, width, height);
            x.left = std.math.clamp(x.left, 0, width);
            x.right = std.math.clamp(x.right, 0, width);
            x.top = std.math.clamp(x.top, 0, height);
            x.bottom = std.math.clamp(x.bottom, 0, height);
            if (x.right <= x.left or x.bottom <= x.top) continue;
            try words.append(arena, x);
            added = true;
        }
        if (added) line_index += 1;
    }
    return words.items;
}

/// Whether Tesseract reads the text in `tag`: it is Vietnamese, and
/// Windows cannot itself.
fn readsVietnamese(tag: ?[]const u8, languages: []const text_layer.Language) bool {
    if (languages.len == 0 or languages[languages.len - 1].tag.ptr != tesseract.language.tag.ptr) return false;
    return isVietnamese(tag orelse return false);
}

/// Whether Vietnamese is among the languages of the Windows profile:
/// the text is read in it until another is chosen.
fn userHasVietnamese(s: Strings, arena: std.mem.Allocator) bool {
    const prefs = s.factory("Windows.System.UserProfile.GlobalizationPreferences", &IID_IGlobalizationPreferencesStatics) catch return false;
    defer com.release(prefs);
    const list = getObject(prefs, slot.user_languages) catch return false;
    defer com.release(list);
    const n = get(u32, list, slot.vector_size) catch return false;
    for (0..n) |i| {
        var h: HSTRING = null;
        ok(com.callAs(HRESULT, list, slot.vector_get_at, .{ @as(u32, @intCast(i)), &h })) catch return false;
        defer _ = s.a.WindowsDeleteString(h);
        if (isVietnamese(s.utf8(arena, h) catch return false)) return true;
    }
    return false;
}

fn isVietnamese(tag: []const u8) bool {
    return std.mem.eql(u8, tag, "vi") or std.mem.startsWith(u8, tag, "vi-");
}

/// Windows' languages, and Tesseract's Vietnamese when it is not one.
fn withVietnamese(arena: std.mem.Allocator, languages: []const text_layer.Language) Error![]const text_layer.Language {
    for (languages) |l| if (isVietnamese(l.tag)) return languages;
    return std.mem.concat(arena, text_layer.Language, &.{ languages, &.{tesseract.language} });
}

/// How much to enlarge a capture before reading it: text a few times its
/// size reads much better (accents above all), up to the engine's largest
/// side and a size that reads in a moment.
pub fn enlargement(width: u32, height: u32, limit: u32) f64 {
    const side: f64 = @floatFromInt(@max(width, height));
    const pixels = @as(f64, @floatFromInt(width)) * @as(f64, @floatFromInt(height));
    const k = @min(3, @as(f64, @floatFromInt(limit)) / side, @sqrt(max_pixels / pixels));
    return if (k < 1.25) 1 else k;
}

/// The most pixels a capture is enlarged to.
const max_pixels = 12_000_000;

/// The engine for `tag`, or for the user's languages when there is none
/// (or no tag).
fn engineFor(s: Strings, engines: Object, tag: ?[]const u8) Error!?Object {
    if (tag) |t| if (t.len > 0) {
        if (languageObject(s, t)) |language| {
            defer com.release(language);
            var engine: ?*anyopaque = null;
            if (com.callAs(HRESULT, engines, slot.try_create_from_language, .{ language, &engine }) >= 0) if (engine) |e| return e;
        } else |_| {}
    };
    return get(?Object, engines, slot.try_create_from_user_profile_languages);
}

fn languageObject(s: Strings, tag: []const u8) !Object {
    var buf: [64]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(&buf, tag) catch return error.TextDetectionFailed;
    const factory = try s.factory("Windows.Globalization.Language", &IID_ILanguageFactory);
    defer com.release(factory);
    var h: HSTRING = null;
    try ok(s.a.WindowsCreateString(&buf, @intCast(n), &h));
    defer _ = s.a.WindowsDeleteString(h);
    var out: ?*anyopaque = null;
    try ok(com.callAs(HRESULT, factory, slot.create_language, .{ h, &out }));
    return out orelse error.TextDetectionFailed;
}

/// A language's tag, and its name in itself ("Tiếng Việt").
fn describe(s: Strings, arena: std.mem.Allocator, language: Object) Error!text_layer.Language {
    const tag = try get(HSTRING, language, slot.language_tag);
    defer _ = s.a.WindowsDeleteString(tag);
    const name = get(HSTRING, language, slot.language_native_name) catch null;
    defer _ = s.a.WindowsDeleteString(name);
    const t = try s.utf8(arena, tag);
    const n = try s.utf8(arena, name);
    return .{ .tag = t, .name = if (n.len > 0) n else t };
}

/// The languages Windows can read here (`AvailableRecognizerLanguages`).
fn available(s: Strings, arena: std.mem.Allocator, engines: Object) Error![]const text_layer.Language {
    const view = (get(?Object, engines, slot.available_recognizer_languages) catch return &.{}) orelse return &.{};
    defer com.release(view);
    const n = try get(u32, view, slot.vector_size);
    var out: std.ArrayList(text_layer.Language) = .empty;
    for (0..n) |i| {
        var item: ?*anyopaque = null;
        try ok(com.callAs(HRESULT, view, slot.vector_get_at, .{ @as(u32, @intCast(i)), &item }));
        const language = item orelse continue;
        defer com.release(language);
        try out.append(arena, try describe(s, arena, language));
    }
    return out.items;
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
    /// A copy of the capture's, and the language asked for.
    pixels: []u8,
    width: u32,
    height: u32,
    language: ?[]u8,
    thread: std.Thread,
    done: std.atomic.Value(bool) = .init(false),
    cancel: std.atomic.Value(bool) = .init(false),
    layer: TextLayer,
    err: ?Error = null,

    /// Starts on a copy of `bgra`, in `language` (a tag) or else the
    /// user's. `gpa` must be the main thread's: the thread allocates from
    /// pages of its own.
    pub fn start(gpa: std.mem.Allocator, width: u32, height: u32, bgra: []const u8, language: ?[]const u8) !*Job {
        if (width > max_side or height > max_side) return error.ImageTooLargeForText;
        const pa = std.heap.page_allocator;
        const j = try gpa.create(Job);
        errdefer gpa.destroy(j);
        const pixels = try pa.dupe(u8, bgra);
        errdefer pa.free(pixels);
        const tag = if (language) |l| try pa.dupe(u8, l) else null;
        errdefer if (tag) |t| pa.free(t);
        j.* = .{ .pixels = pixels, .width = width, .height = height, .language = tag, .thread = undefined, .layer = .{ .arena = .init(pa) } };
        j.thread = try std.Thread.spawn(.{}, run, .{j});
        return j;
    }

    fn run(j: *Job) void {
        recognize(j) catch |err| {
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
        const pa = std.heap.page_allocator;
        pa.free(j.pixels);
        if (j.language) |t| pa.free(t);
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

test "a capture is enlarged before it is read, within the engine's limits" {
    try testing.expectEqual(@as(f64, 3), enlargement(800, 600, 10000));
    // 1920 × 1080: as much as 12 megapixels allow; 4K is left as it is.
    const k = enlargement(1920, 1080, 10000);
    try testing.expectApproxEqAbs(@sqrt(12_000_000.0 / (1920.0 * 1080.0)), k, 1e-9);
    try testing.expect(k > 2.4 and k < 2.45);
    try testing.expectEqual(@as(f64, 1), enlargement(3840, 2160, 10000));
    // The engine's side; too little to be worth it.
    try testing.expectApproxEqAbs(@as(f64, 10000.0 / 4000.0), enlargement(4000, 300, 10000), 1e-9);
    try testing.expectEqual(@as(f64, 1), enlargement(9000, 1000, 10000));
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

test "Vietnamese is offered once, and read by Tesseract when chosen" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    const all = try withVietnamese(ar, &.{.{ .tag = "en-US", .name = "English" }});
    try testing.expectEqual(2, all.len);
    try testing.expectEqualStrings("vi", all[1].tag);
    try testing.expect(readsVietnamese("vi", all));
    try testing.expect(!readsVietnamese("en-US", all));
    try testing.expect(!readsVietnamese(null, all));
    // One Windows reads itself.
    const own = try withVietnamese(ar, &.{.{ .tag = "vi-VN", .name = "Tiếng Việt" }});
    try testing.expectEqual(1, own.len);
    try testing.expect(!readsVietnamese("vi", own));
}
