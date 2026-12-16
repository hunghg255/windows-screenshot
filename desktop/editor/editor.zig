//! The editor's state: the annotations of a capture, what is selected and
//! being drawn, dragged or typed, and what each action does to them.
//! `view.zig` shows it and turns the pointer and keys into these calls.
const std = @import("std");
const myzig = @import("myzig");
const d2d = @import("../d2d.zig");
const image = @import("../image.zig");
const model = @import("model.zig");
const scene_mod = @import("scene.zig");
const assets_mod = @import("assets.zig");
const emojis = @import("emojis.zig");
const ocr = @import("../ocr.zig");
const text_layer = @import("text_layer.zig");
const ui = myzig.ui;

const Annotation = model.Annotation;
const Point = model.Point;
pub const Tool = model.Tool;

/// What the app does for the editor, once the frame asking for it ended:
/// windows close and dialogs open from there.
pub const Request = enum { cancel, copy, save, insert, insert_background, detect_text };

pub const Host = struct {
    ctx: *anyopaque,
    request: *const fn (ctx: *anyopaque, r: Request) void,
};

pub const Grip = union(enum) { move, rotate, resize: model.Handle };

pub const Drag = struct {
    original: Annotation,
    preview: Annotation,
    grip: Grip,
    /// Where it began, on the capture, and in the window's points.
    start: Point,
    mouse: ui.Point,
    moved: bool = false,
};

pub const Editor = struct {
    gpa: std.mem.Allocator,
    /// Texts and strokes, for as long as the capture lasts.
    arena: std.heap.ArenaAllocator,
    g: d2d.Graphics,
    assets: assets_mod.Assets,
    scene: scene_mod.Scene,
    host: Host,

    list: std.ArrayList(Annotation) = .empty,
    next_id: u32 = 1,
    selected: u32 = 0,
    look: scene_mod.Look = .{},

    tool: Tool = .arrow,
    color: u24 = 0xf43f5e,
    stroke: f64 = 4,
    blur_width: f64 = 32,
    text_size: f64 = 32,
    emoji_size: f64 = 48,

    draft: ?Annotation = null,
    stroke_points: std.ArrayList(Point) = .empty,
    drag: ?Drag = null,
    /// The text being typed.
    editing: ?Annotation = null,
    composer: ui.TextArea,
    /// The composer has just opened: it takes the keyboard.
    composer_opened: bool = false,
    picker: bool = false,
    pending_emoji: ?[]const u8 = null,
    /// The emoji drawn, `emoji_side` pixels wide: null, those Windows can't.
    emoji: [emojis.all.len]?[]u8 = @splat(null),
    emoji_side: u32 = 0,
    /// A file dialog is open, or an image is being written.
    busy: bool = false,
    message: []const u8 = "",
    message_buf: [96]u8 = undefined,
    success: bool = false,
    /// Changes whenever what is drawn does.
    revision: u64 = 1,

    /// The text Windows found on the capture, once asked.
    text: ?text_layer.TextLayer = null,
    /// The text shows over the capture, to select and copy.
    reading: bool = false,
    /// A drag is selecting words.
    selecting: bool = false,
    detecting: ?*ocr.Job = null,
    /// The language to detect text in (a tag, owned); null: the user's.
    text_language: ?[]u8 = null,
    /// The language list's state, in the panel.
    language_menu: ui.SelectState = .{},
    /// All the text found, to select in the panel.
    found: ui.TextArea,
    /// The panel's selection, as last matched to the words.
    found_synced: [2]usize = .{ 0, 0 },
    /// `revision` when text was last copied: the button says so till it changes.
    copied: u64 = 0,
    copied_all: bool = false,

    // The view's own.
    cursor: @import("view.zig").Cursor = .none,
    shown: u64 = 0,
    window_size: ui.Size = .{ .w = 0, .h = 0 },
    stroke_well: ui.ColorPicker = .{},
    text_well: ui.ColorPicker = .{},
    background_wells: [2]ui.ColorPicker = .{ .{}, .{} },
    size_fields: [2]ui.TextBuffer = .{ .{}, .{} },
    size_focused: [2]bool = .{ false, false },
    size_locked: bool = true,

    /// An editor of `original`, which stays the caller's.
    pub fn create(gpa: std.mem.Allocator, original: image.Image, host: Host) !*Editor {
        const e = try gpa.create(Editor);
        errdefer gpa.destroy(e);
        e.* = .{
            .gpa = gpa,
            .arena = .init(gpa),
            .g = try .init(),
            .assets = .{ .gpa = gpa },
            .scene = undefined,
            .host = host,
            .composer = .init(gpa, ""),
            .found = .init(gpa, ""),
        };
        e.scene = .{ .gpa = gpa, .g = &e.g, .assets = &e.assets, .original = .{ .width = original.width, .height = original.height, .bgra = original.bgra } };
        return e;
    }

    pub fn destroy(e: *Editor) void {
        if (e.detecting) |j| j.abandon(e.gpa);
        if (e.text) |*t| t.deinit();
        if (e.text_language) |l| e.gpa.free(l);
        e.found.deinit();
        e.freeEmoji();
        e.scene.deinit();
        e.assets.deinit();
        e.composer.deinit();
        e.list.deinit(e.gpa);
        e.stroke_points.deinit(e.gpa);
        e.g.deinit();
        e.arena.deinit();
        e.gpa.destroy(e);
    }

    pub fn size(e: *const Editor) model.Size {
        return e.scene.size();
    }

    pub fn touch(e: *Editor) void {
        e.revision += 1;
    }

    pub fn say(e: *Editor, text: []const u8) void {
        e.message = text;
        e.success = false;
    }

    pub fn saySuccess(e: *Editor, text: []const u8) void {
        e.message = text;
        e.success = true;
    }

    /// Whether the pointer or keys are doing something that must end first.
    pub fn blocked(e: *const Editor) bool {
        return e.busy or e.editing != null or e.picker or e.drag != null or e.draft != null;
    }

    // Annotations.

    pub fn find(e: *const Editor, id: u32) ?*Annotation {
        if (id == 0) return null;
        for (e.list.items) |*a| if (a.id == id) return a;
        return null;
    }

    /// The selected annotation, as it is dragged.
    pub fn current(e: *const Editor) ?Annotation {
        if (e.drag) |d| return d.preview;
        return if (e.find(e.selected)) |a| a.* else null;
    }

    fn newId(e: *Editor) u32 {
        e.next_id += 1;
        return e.next_id - 1;
    }

    fn add(e: *Editor, a: Annotation) void {
        e.list.append(e.gpa, a) catch return e.say("Not enough memory.");
        e.touch();
    }

    /// What to draw now, in the frame's memory.
    pub fn visible(e: *const Editor, arena: std.mem.Allocator) ![]const Annotation {
        var out: std.ArrayList(Annotation) = try .initCapacity(arena, e.list.items.len + 1);
        for (e.list.items) |a| {
            if (e.editing) |t| if (t.id == a.id) continue;
            out.appendAssumeCapacity(if (e.drag) |d| (if (d.preview.id == a.id) d.preview else a) else a);
        }
        if (e.draft) |d| out.appendAssumeCapacity(d);
        if (e.editing) |t| if (model.textError(t.content) == null and t.content.len > 0) out.appendAssumeCapacity(t);
        return out.items;
    }

    pub fn select(e: *Editor, id: u32) void {
        e.selected = id;
        e.touch();
        const a = e.find(id) orelse return;
        if (a.hasColor()) e.color = a.color;
        if (a.hasStroke()) e.stroke = a.width;
    }

    pub fn setTool(e: *Editor, tool: Tool) void {
        e.tool = tool;
        e.selected = 0;
        e.touch();
    }

    /// A tool chosen from the toolbar or by its key.
    pub fn chooseTool(e: *Editor, tool: Tool) void {
        e.pending_emoji = null;
        e.stopReading();
        e.setTool(tool);
        if (tool == .emoji) e.openPicker();
    }

    pub fn remove(e: *Editor) void {
        for (e.list.items, 0..) |a, i| if (a.id == e.selected) {
            _ = e.list.orderedRemove(i);
            break;
        };
        e.selected = 0;
        e.retain();
        e.touch();
    }

    fn retain(e: *Editor) void {
        e.assets.retain(e.list.items, e.look.background.asset);
    }

    pub fn rotateScreenshot(e: *Editor) void {
        if (e.blocked() or e.pending_emoji != null) return;
        e.look.turns +%= 1;
        e.say("");
        e.touch();
    }

    pub fn setBackground(e: *Editor, b: model.Background) void {
        e.look.background = b;
        e.retain();
        e.touch();
    }

    // Colors and sizes.

    pub fn setColor(e: *Editor, color: u24) void {
        e.color = color;
        if (e.find(e.selected)) |a| if (a.hasColor()) {
            a.color = color;
        };
        e.touch();
    }

    /// What the size slider sets.
    pub fn sizing(e: *const Editor) struct { kind: Tool, value: f64, min: f64, max: f64 } {
        const a = e.current();
        const kind: Tool = if (a) |x| switch (x.kind) {
            .text => .text,
            .emoji => .emoji,
            .blur => .blur,
            else => .line,
        } else e.tool;
        return switch (kind) {
            .text => .{ .kind = .text, .value = if (a) |x| x.size else e.text_size, .min = model.text_min, .max = model.text_max },
            .emoji => .{ .kind = .emoji, .value = if (a) |x| x.size else e.emoji_size, .min = model.emoji_min, .max = model.emoji_max },
            .blur => .{ .kind = .blur, .value = if (a) |x| x.width else e.blur_width, .min = 1, .max = 160 },
            else => .{ .kind = .line, .value = e.stroke, .min = 1, .max = 24 },
        };
    }

    pub fn setSize(e: *Editor, value: f64) void {
        const s = e.sizing();
        const v = std.math.clamp(@round(value), s.min, s.max);
        const a = e.find(e.selected);
        switch (s.kind) {
            .text => e.text_size = v,
            .emoji => e.emoji_size = v,
            .blur => e.blur_width = v,
            else => e.stroke = v,
        }
        if (a) |x| {
            var next = x.*;
            if (x.isGlyph()) {
                next.size = v;
                next = model.preserveOrigin(x.*, next);
            } else if (x.hasStroke() or x.kind == .blur) {
                next.width = v;
                if (x.kind == .arrow) next = model.preserveTip(x.*, next);
            }
            x.* = next;
        }
        e.touch();
    }

    pub fn setImageSize(e: *Editor, axis: model.Axis, value: f64) void {
        if (e.busy or e.drag != null) return;
        const a = e.find(e.selected) orelse return;
        if (a.kind != .image) return;
        const next = model.setImageSize(a.*, axis, value, e.size_locked, e.size()) catch |err| return e.say(message(err));
        a.* = next;
        e.sharpen(next);
        e.say("");
        e.touch();
    }

    fn sharpen(e: *Editor, a: Annotation) void {
        if (a.kind == .image) e.assets.sharpen(a.asset, a.image_width, a.image_height) catch |err| e.say(message(err));
    }

    // Drawing.

    /// The pointer pressed on the screenshot, at `p` of the capture.
    pub fn press(e: *Editor, p: Point) void {
        if (e.blocked()) return;
        switch (e.tool) {
            .select => {},
            .text => {
                e.select(0);
                e.compose(.{ .id = e.newId(), .kind = .text, .position = p, .color = e.color, .size = e.text_size });
            },
            .emoji => if (e.pending_emoji) |emoji| {
                const a: Annotation = .{ .id = e.newId(), .kind = .emoji, .position = p, .content = emoji, .size = e.emoji_size, .ink = e.ink(emoji, .emoji) };
                e.add(a);
                e.pending_emoji = null;
                e.setTool(.select);
                e.select(a.id);
            } else e.openPicker(),
            else => {
                e.select(0);
                e.stroke_points.clearRetainingCapacity();
                e.draft = .{
                    .id = e.newId(),
                    .kind = switch (e.tool) {
                        .line => .line,
                        .arrow => .arrow,
                        .rectangle => .rectangle,
                        .circle => .circle,
                        .freehand => .freehand,
                        else => .blur,
                    },
                    .color = e.color,
                    .width = if (e.tool == .blur) e.blur_width else e.stroke,
                    .start = p,
                    .end = p,
                };
                e.drawTo(p, false);
            },
        }
    }

    /// The pointer moved while drawing.
    pub fn drawTo(e: *Editor, p: Point, square: bool) void {
        const d = if (e.draft) |*x| x else return;
        switch (d.kind) {
            .freehand, .blur => {
                const pts = &e.stroke_points;
                if (pts.items.len > 0 and std.meta.eql(pts.items[pts.items.len - 1], p)) return;
                pts.append(e.gpa, p) catch return;
                d.points = pts.items;
            },
            else => d.end = model.shapeEnd(d.start, p, d.kind == .circle or (d.kind == .rectangle and square), e.size()),
        }
        e.touch();
    }

    /// The pointer let go: what was drawn is kept.
    pub fn drawEnd(e: *Editor) void {
        var d = e.draft orelse return;
        e.draft = null;
        e.touch();
        if (!d.nonEmpty()) return;
        if (d.points.len > 0) d.points = e.arena.allocator().dupe(Point, d.points) catch return e.say("Not enough memory.");
        e.add(d);
    }

    // Dragging.

    pub fn grab(e: *Editor, a: Annotation, grip: Grip, start: Point, mouse: ui.Point) void {
        if (e.blocked()) return;
        e.drag = .{ .original = a, .preview = a, .grip = grip, .start = start, .mouse = mouse };
    }

    /// The pointer moved, dragging, to `p` of the capture.
    pub fn dragTo(e: *Editor, p: Point, mouse: ui.Point, shift: bool) void {
        const d = if (e.drag) |*x| x else return;
        if (!d.moved and std.math.hypot(mouse.x - d.mouse.x, mouse.y - d.mouse.y) < 3) return;
        d.moved = true;
        const delta: Point = .{ .x = p.x - d.start.x, .y = p.y - d.start.y };
        const o = d.original;
        switch (d.grip) {
            .move => d.preview = model.moved(o, delta, e.size()),
            .resize => |h| d.preview = model.resized(o, h, delta, shift, e.size()),
            .rotate => {
                const angle = model.rotationFromPointer(o.angle(), model.frameBounds(o).center(), d.start, p, shift, d.preview.angle());
                d.preview.rotation = angle;
            },
        }
        e.touch();
    }

    pub fn dragEnd(e: *Editor, commit: bool) void {
        const d = e.drag orelse return;
        e.drag = null;
        e.touch();
        if (!commit or !d.moved) return;
        const a = e.find(d.preview.id) orelse return;
        a.* = d.preview;
        e.sharpen(d.preview);
    }

    // Text and emoji.

    fn ink(e: *const Editor, content: []const u8, font: d2d.Graphics.Font) model.Box {
        const r = e.g.ink(e.gpa, content, font) catch return (Annotation{ .id = 0, .kind = .text }).ink;
        return .{ .x = r.left, .y = r.top, .right = r.right, .bottom = r.bottom };
    }

    /// Opens the composer on a text.
    pub fn compose(e: *Editor, a: Annotation) void {
        e.editing = a;
        e.composer.reset(a.content);
        e.composer.select(0, a.content.len);
        e.composer_opened = true;
        e.touch();
    }

    /// The text in the composer changed, or its size or color did.
    pub fn composed(e: *Editor, next: Annotation, retyped: bool) void {
        const before = e.editing orelse return;
        var a = next;
        if (retyped) {
            const raw = e.composer.text(e.gpa);
            defer e.gpa.free(raw);
            const text = e.arena.allocator().alloc(u8, raw.len) catch return;
            a.content = text[0 .. raw.len - std.mem.replace(u8, raw, "\r", "", text)];
            a.ink = e.ink(a.content, .text);
        }
        e.editing = model.preserveOrigin(before, a);
        e.touch();
    }

    pub fn composeDone(e: *Editor) void {
        const a = e.editing orelse return;
        if (model.textError(a.content) != null) return;
        e.editing = null;
        e.touch();
        if (!a.nonEmpty()) return;
        if (e.find(a.id)) |old| old.* = a else e.add(a);
        e.setTool(.select);
        e.select(a.id);
    }

    pub fn composeCancel(e: *Editor) void {
        e.editing = null;
        e.touch();
    }

    pub fn openPicker(e: *Editor) void {
        e.picker = true;
    }

    /// Draws the emoji of the picker `side` pixels wide, once.
    pub fn drawEmoji(e: *Editor, side: u32) void {
        if (e.emoji_side == side) return;
        e.emoji_side = side;
        e.freeEmoji();
        e.scene.drawEmoji(e.gpa, side, &emojis.all, &e.emoji) catch {
            e.emoji = @splat(null);
            e.say("Could not draw the emoji.");
        };
    }

    fn freeEmoji(e: *Editor) void {
        for (&e.emoji) |*px| {
            if (px.*) |x| e.gpa.free(x);
            px.* = null;
        }
    }

    pub fn pick(e: *Editor, emoji: []const u8) void {
        e.pending_emoji = emoji;
        e.picker = false;
    }

    pub fn closePicker(e: *Editor) void {
        e.picker = false;
        e.pending_emoji = null;
        e.setTool(.select);
    }

    // What the app does.

    pub fn ask(e: *Editor, r: Request) void {
        if (r != .cancel) {
            if (e.blocked()) return;
            e.busy = true;
            e.say(if (r == .insert or r == .insert_background) "Opening image..." else "");
        }
        e.host.request(e.host.ctx, r);
    }

    /// Escape: ends what is going on, or else the capture.
    pub fn escape(e: *Editor) void {
        if (e.drag != null) return e.dragEnd(false);
        if (e.busy) return;
        if (e.reading) {
            const t = &e.text.?;
            if (t.selection != null) {
                t.selection = null;
                e.selecting = false;
                return e.touch();
            }
            return e.stopReading();
        }
        if (e.editing != null) return e.composeCancel();
        if (e.picker or e.pending_emoji != null) return e.closePicker();
        if (e.draft != null) {
            e.draft = null;
            return e.touch();
        }
        e.ask(.cancel);
    }

    /// Puts an image file on the capture, or behind it.
    pub fn insert(e: *Editor, io: std.Io, path: []const u8, as_background: bool) void {
        const asset = e.assets.open(&e.g, io, path) catch |err| return e.say(message(err));
        if (as_background) {
            var b = e.look.background;
            b.kind = .image;
            b.asset = asset.id;
            e.setBackground(b);
            return e.say("Background image added.");
        }
        const s = e.size();
        const scale = @min(1, s.width * 0.6 / asset.width, s.height * 0.6 / asset.height);
        const w = asset.width * scale;
        const h = asset.height * scale;
        const a: Annotation = .{ .id = e.newId(), .kind = .image, .asset = asset.id, .image_width = w, .image_height = h, .position = .{ .x = (s.width - w) / 2, .y = (s.height - h) / 2 } };
        e.add(a);
        e.sharpen(a);
        e.pending_emoji = null;
        e.setTool(.select);
        e.select(a.id);
        e.say("Image inserted. Drag handles to resize or rotate.");
    }

    // The text on the capture.

    /// Shows the text on the capture, finding it first; or hides it.
    pub fn toggleText(e: *Editor) void {
        if (e.blocked()) return;
        if (e.reading) return e.stopReading();
        if (e.text == null) return e.ask(.detect_text);
        e.startReading();
    }

    fn startReading(e: *Editor) void {
        e.pending_emoji = null;
        e.reading = true;
        e.selected = 0;
        const t = &e.text.?;
        if (t.empty()) e.say("No text found in this screenshot.") else e.say("");
        e.touch();
    }

    pub fn stopReading(e: *Editor) void {
        if (!e.reading) return;
        e.reading = false;
        e.selecting = false;
        if (e.text) |*t| t.selection = null;
        e.say("");
        e.touch();
    }

    /// Starts finding the text of the capture, on a thread (`.detect_text`).
    pub fn detectText(e: *Editor) !void {
        if (e.detecting != null) return;
        const o = e.scene.original;
        e.detecting = try ocr.Job.start(e.gpa, o.width, o.height, o.bgra, e.text_language);
        e.say("Detecting text...");
    }

    /// Whether the text is still being found; once found, it shows.
    pub fn detectingText(e: *Editor) bool {
        const j = e.detecting orelse return false;
        if (!j.finished()) return true;
        e.detecting = null;
        e.busy = false;
        const layer = j.take(e.gpa) catch |err| {
            e.say(message(err));
            return false;
        };
        e.text = layer;
        e.text.?.index() catch {};
        const all = e.text.?.all(e.gpa) catch null;
        defer if (all) |x| e.gpa.free(x);
        e.found.reset(all orelse "");
        e.startReading();
        if (!layer.empty()) e.saySuccess(e.foundMessage());
        return false;
    }

    fn foundMessage(e: *Editor) []const u8 {
        const n = e.text.?.lineCount();
        return std.fmt.bufPrint(&e.message_buf, "Found {d} line{s} of text. Drag over it to select · Ctrl+C: copy", .{ n, if (n == 1) "" else "s" }) catch "Text found.";
    }

    /// Detects the text again, in language `tag`.
    pub fn chooseTextLanguage(e: *Editor, tag: []const u8) void {
        if (e.blocked()) return;
        const t = if (e.text) |*x| x else return;
        if (std.mem.eql(u8, t.language.tag, tag)) return;
        const own = e.gpa.dupe(u8, tag) catch return e.say("Not enough memory.");
        if (e.text_language) |l| e.gpa.free(l);
        e.text_language = own;
        e.stopReading();
        t.deinit();
        e.text = null;
        e.found.reset("");
        e.found_synced = .{ 0, 0 };
        e.ask(.detect_text);
    }

    /// Selects words `r` of the text, or none; the panel selects them too.
    pub fn selectWords(e: *Editor, r: ?text_layer.Range) void {
        const t = if (e.text) |*x| x else return;
        if (std.meta.eql(t.selection, r)) return;
        t.selection = r;
        if (t.starts.len == t.words.len) {
            const b = if (r) |x| t.bytes(x) else [2]usize{ 0, 0 };
            e.found.select(b[0], b[1]);
            e.found_synced = b;
        }
        e.touch();
    }

    pub fn selectAllText(e: *Editor) void {
        const t = if (e.text) |*x| x else return;
        if (t.words.len > 0) e.selectWords(.{ .anchor = 0, .focus = t.words.len - 1 });
    }

    /// Text selected in the panel: its words are selected on the screenshot.
    pub fn panelSelected(e: *Editor) void {
        const t = if (e.text) |*x| x else return;
        if (t.starts.len != t.words.len) return;
        const now = [2]usize{ e.found.sel.lo(), e.found.sel.hi() };
        if (std.mem.eql(usize, &now, &e.found_synced)) return;
        e.found_synced = now;
        const r = t.wordsIn(now[0], now[1]);
        if (std.meta.eql(t.selection, r)) return;
        t.selection = r;
        e.touch();
    }

    /// Whether text was just copied, and nothing changed since.
    pub fn justCopied(e: *const Editor) bool {
        return e.copied == e.revision;
    }

    /// Whether words are selected.
    pub fn textSelected(e: *const Editor) bool {
        return e.reading and e.text != null and e.text.?.selection != null;
    }

    /// Puts the selected words, or all of them, on the clipboard.
    pub fn copyText(e: *Editor, everything: bool) void {
        const t = if (e.text) |*x| x else return;
        const str = (if (everything) t.all(e.gpa) else t.selected(e.gpa)) catch return e.say("Not enough memory.");
        const s = str orelse return e.say("Select some text first.");
        defer e.gpa.free(s);
        myzig.clipboard.writeText(s);
        e.saySuccess("Text copied to clipboard.");
        e.touch();
        e.copied = e.revision;
        e.copied_all = everything;
    }

    /// The finished image.
    pub fn output(e: *Editor) !image.Image {
        return e.scene.output(e.look, e.list.items);
    }
};

/// What an error means to the user.
pub fn message(err: anyerror) []const u8 {
    return switch (err) {
        error.InvalidImageType => "Choose a valid PNG, JPG, JPEG, SVG or WebP image.",
        error.InvalidImage => "Could not read the image. WebP needs Windows' WebP Image Extensions.",
        error.ImageUnreadable => "Could not read the image.",
        error.FileTooLarge => "Choose an image smaller than 20 MiB.",
        error.ImageTooLarge => "Image exceeds the 24 megapixel / 16384 px limit.",
        error.ImageTooSmall => "Image dimensions must be at least 2 px.",
        error.ImageOutside => "That size would extend beyond the screenshot.",
        error.TooManyImages => "Too many images. Delete an image before inserting another.",
        error.OutOfMemory => "Not enough memory.",
        error.ClipboardUnavailable => "Could not copy the image to the clipboard.",
        error.SaveFailed => "Could not save the image.",
        error.TextDetectionUnavailable => "Text detection needs Windows 10 or later.",
        error.NoTextLanguage => "Windows has no text recognition for your languages. Add a language with its OCR feature in Settings > Time & language.",
        error.ImageTooLargeForText => "The screenshot is too large to detect text (10000 px per side at most).",
        error.TextDetectionFailed => "Could not detect text.",
        error.Cancelled => "Text detection was cancelled.",
        else => "Operation failed. Please try again.",
    };
}

const testing = std.testing;

const TestHost = struct {
    last: ?Request = null,

    fn request(ctx: *anyopaque, r: Request) void {
        const h: *TestHost = @ptrCast(@alignCast(ctx));
        h.last = r;
    }
};

/// A blank capture, 200 × 100, for tests.
pub const test_pixels: [200 * 100 * 4]u8 = @splat(255);

pub fn testEditor(host: *TestHost) !*Editor {
    return .create(testing.allocator, .{ .width = 200, .height = 100, .bgra = @constCast(&test_pixels) }, .{ .ctx = host, .request = TestHost.request });
}

pub const TestingHost = TestHost;

test "drawing keeps shapes and drops dots" {
    var h: TestHost = .{};
    const e = try testEditor(&h);
    defer e.destroy();
    e.press(.{ .x = 10, .y = 10 });
    e.drawTo(.{ .x = 10.5, .y = 10 }, false);
    e.drawEnd();
    try testing.expectEqual(@as(usize, 0), e.list.items.len);
    e.chooseTool(.freehand);
    e.press(.{ .x = 10, .y = 10 });
    e.drawTo(.{ .x = 30, .y = 10 }, false);
    e.drawTo(.{ .x = 30, .y = 10 }, false);
    e.drawEnd();
    try testing.expectEqual(@as(usize, 2), e.list.items[0].points.len);
    e.chooseTool(.circle);
    e.press(.{ .x = 50, .y = 50 });
    e.drawTo(.{ .x = 70, .y = 60 }, false);
    e.drawEnd();
    try testing.expectEqual(@as(f64, 70), e.list.items[1].end.y);
}

test "a selected shape takes its color, width and drags" {
    var h: TestHost = .{};
    const e = try testEditor(&h);
    defer e.destroy();
    e.chooseTool(.rectangle);
    e.press(.{ .x = 20, .y = 20 });
    e.drawTo(.{ .x = 60, .y = 50 }, false);
    e.drawEnd();
    e.chooseTool(.select);
    const id = e.list.items[0].id;
    e.select(id);
    e.setColor(0x00ff00);
    e.setSize(10);
    try testing.expectEqual(@as(u24, 0x00ff00), e.find(id).?.color);
    try testing.expectEqual(@as(f64, 10), e.find(id).?.width);

    e.grab(e.current().?, .move, .{ .x = 20, .y = 20 }, .{ .x = 0, .y = 0 });
    e.dragTo(.{ .x = 30, .y = 25 }, .{ .x = 10, .y = 5 }, false);
    e.escape();
    try testing.expectEqual(@as(f64, 0), e.find(id).?.transform.x);
    e.grab(e.current().?, .move, .{ .x = 20, .y = 20 }, .{ .x = 0, .y = 0 });
    e.dragTo(.{ .x = 30, .y = 25 }, .{ .x = 10, .y = 5 }, false);
    e.dragEnd(true);
    try testing.expectEqual(@as(f64, 10), e.find(id).?.transform.x);
    e.remove();
    try testing.expectEqual(@as(usize, 0), e.list.items.len);
}

test "a text is typed, kept and edited" {
    var h: TestHost = .{};
    const e = try testEditor(&h);
    defer e.destroy();
    e.chooseTool(.text);
    e.press(.{ .x = 20, .y = 20 });
    e.composer.setText("Xin chào\r\nbạn");
    e.composed(e.editing.?, true);
    try testing.expectEqualStrings("Xin chào\nbạn", e.editing.?.content);
    e.composeDone();
    try testing.expectEqual(Tool.select, e.tool);
    try testing.expectEqual(e.selected, e.list.items[0].id);
    e.compose(e.list.items[0]);
    e.composer.setText("");
    e.composed(e.editing.?, true);
    e.escape();
    try testing.expectEqualStrings("Xin chào\nbạn", e.list.items[0].content);
}

test "an emoji is picked, then placed" {
    var h: TestHost = .{};
    const e = try testEditor(&h);
    defer e.destroy();
    e.chooseTool(.emoji);
    try testing.expect(e.picker);
    e.drawEmoji(32);
    try testing.expect(e.emoji[0] != null);
    e.pick("😀");
    e.press(.{ .x = 50, .y = 20 });
    try testing.expectEqualStrings("😀", e.list.items[0].content);
    try testing.expect(e.pending_emoji == null and e.selected == e.list.items[0].id);
}

test "escape ends what is going on before the capture" {
    var h: TestHost = .{};
    const e = try testEditor(&h);
    defer e.destroy();
    e.press(.{ .x = 1, .y = 1 });
    e.escape();
    try testing.expect(e.draft == null and h.last == null);
    e.chooseTool(.emoji);
    e.escape();
    try testing.expect(!e.picker and e.tool == .select and h.last == null);
    e.busy = true;
    e.escape();
    try testing.expect(h.last == null);
    e.busy = false;
    e.escape();
    try testing.expectEqual(Request.cancel, h.last.?);
}

test "an image is inserted within the capture" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.svg", .data = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"400\" height=\"100\"><rect width=\"400\" height=\"100\" fill=\"red\"/></svg>" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.gif", .data = "gif" });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const svg = try std.fs.path.join(gpa, &.{ dir, "a.svg" });
    defer gpa.free(svg);
    const gif = try std.fs.path.join(gpa, &.{ dir, "a.gif" });
    defer gpa.free(gif);
    var h: TestHost = .{};
    const e = try testEditor(&h);
    defer e.destroy();
    e.insert(io, svg, false);
    const a = e.current().?;
    try testing.expectEqual(@as(f64, 120), a.image_width);
    try testing.expectEqual(@as(f64, 40), a.position.x);
    e.setImageSize(.width, 100);
    try testing.expectEqual(@as(f64, 25), e.current().?.image_height);
    e.insert(io, svg, true);
    try testing.expect(e.look.background.kind == .image);
    e.remove();
    try testing.expectEqual(@as(usize, 1), e.assets.list.items.len);
    e.insert(io, gif, false);
    try testing.expectEqualStrings(message(error.InvalidImageType), e.message);
}

test "another language reads the text again" {
    var h: TestHost = .{};
    const e = try testEditor(&h);
    defer e.destroy();
    var layer: text_layer.TextLayer = .{ .arena = .init(testing.allocator) };
    const ar = layer.arena.allocator();
    layer.languages = try ar.dupe(text_layer.Language, &.{ .{ .tag = "en-US", .name = "English" }, .{ .tag = "vi", .name = "Tiếng Việt" } });
    layer.language = layer.languages[0];
    layer.words = try ar.dupe(text_layer.Word, &.{.{ .text = "Vi", .left = 1, .top = 1, .right = 9, .bottom = 9, .line = 0 }});
    e.text = layer;
    e.toggleText();
    try testing.expect(e.reading);
    // The same one: nothing happens.
    e.chooseTextLanguage("en-US");
    try testing.expect(e.text != null and h.last == null);
    e.chooseTextLanguage(e.text.?.languages[1].tag);
    try testing.expect(e.text == null and !e.reading and e.busy);
    try testing.expectEqualStrings("vi", e.text_language.?);
    try testing.expectEqual(Request.detect_text, h.last.?);
}
