//! The editor's window: the toolbar, the background's settings, the
//! screenshot, and the panels of a text and of the emoji.
const std = @import("std");
const myzig = @import("myzig");
const d2d = @import("../d2d.zig");
const widgets = @import("../widgets.zig");
const model = @import("model.zig");
const scene = @import("scene.zig");
const emojis = @import("emojis.zig");
const editor_mod = @import("editor.zig");
const text_layer = @import("text_layer.zig");
const ui = myzig.ui;

const Editor = editor_mod.Editor;
const Tool = model.Tool;
const Point = model.Point;

const panel_width = 272;
const footer_height = 36;
const around: u24 = 0x737373;

/// What the pointer looks like on the screenshot.
pub const Cursor = enum { none, arrow, cross, move, hand, ns, we, nwse, nesw, text };

const ToolInfo = struct { tool: Tool, icon: []const u8, label: []const u8, key: u8 };
const tools = [_]ToolInfo{
    .{ .tool = .select, .icon = "mouse-pointer-2", .label = "Select", .key = 'v' },
    .{ .tool = .line, .icon = "slash", .label = "Line", .key = 'l' },
    .{ .tool = .arrow, .icon = "move-up-right", .label = "Arrow", .key = 'a' },
    .{ .tool = .rectangle, .icon = "square", .label = "Rectangle (Shift for square)", .key = 'r' },
    .{ .tool = .circle, .icon = "circle", .label = "Circle", .key = 'c' },
    .{ .tool = .freehand, .icon = "pencil", .label = "Freehand", .key = 'p' },
    .{ .tool = .blur, .icon = "droplets", .label = "Blur pen", .key = 'b' },
    .{ .tool = .text, .icon = "type", .label = "Text", .key = 't' },
    .{ .tool = .emoji, .icon = "smile", .label = "Emoji", .key = 'e' },
};

pub fn view(e: *Editor, c: *ui.Context) void {
    const wells = wellOpen(e);
    keys(e, c, wells);
    const root = ui.div(c).column().sizeFull();
    defer root.end();
    const bar = toolbarHeight(c);
    toolbar(e, c, bar);
    {
        const body = ui.div(c).row().wFull().h(@max(0, c.size.h - bar - footer_height));
        defer body.end();
        if (e.reading) textPanel(e, c) else backgroundPanel(e, c);
        canvas(e, c, .{ .x = panel_width, .y = bar, .w = @max(1, c.size.w - panel_width), .h = @max(1, c.size.h - bar - footer_height) }, wells);
    }
    footer(e, c);
    if (e.editing != null) composer(e, c, bar);
    if (e.picker) picker(e, c, bar);
    if (e.detecting != null) detectingBadge(c, bar);
}

fn wellOpen(e: *const Editor) bool {
    return e.stroke_well.open or e.text_well.open or e.background_wells[0].open or e.background_wells[1].open;
}

// Keys.

fn keys(e: *Editor, c: *ui.Context, wells: bool) void {
    c.wants_keys = e.editing == null;
    // Escape closes a color picker first.
    if (!wells and c.shortcut(.{ .key = ui.Shortcut.escape })) {
        if (c.text_had_keys and e.editing == null) c.focus = 0 else e.escape();
    }
    if (e.editing != null and c.shortcut(.{ .key = ui.Shortcut.enter, .cmd = true })) e.composeDone();
    if (e.blocked() or c.text_had_keys) return;
    if (c.shortcut(.{ .key = 't', .cmd = true })) return e.toggleText();
    if (e.reading and c.shortcut(.{ .key = 'a', .cmd = true })) return e.selectAllText();
    if (c.shortcut(.{ .key = 'c', .cmd = true })) return if (e.textSelected()) e.copyText(false) else e.ask(.copy);
    if (c.shortcut(.{ .key = 's', .cmd = true })) return e.ask(.save);
    if (c.shortcut(.{ .key = 'r', .cmd = true })) return e.rotateScreenshot();
    if (c.shortcut(.{ .key = 'o', .cmd = true })) return e.ask(.insert);
    if (c.shortcut(.{ .key = ui.Shortcut.delete }) or c.shortcut(.{ .key = ui.Shortcut.backspace })) return e.remove();
    const k = c.input.key_down orelse return;
    if (c.input.ctrl or c.input.cmd or c.input.shift or altDown()) return;
    for (tools) |t| if (t.key == k) {
        e.chooseTool(t.tool);
        c.changed = true;
    };
}

extern "user32" fn GetKeyState(vk: i32) callconv(.winapi) i16;

fn altDown() bool {
    return GetKeyState(0x12) < 0;
}

// The toolbar.

fn toolbarHeight(c: *const ui.Context) f32 {
    return if (c.size.w >= 900) 56 else 100;
}

fn toolbar(e: *Editor, c: *ui.Context, height: f32) void {
    const th = c.theme;
    const bar = ui.div(c).column().wFull().h(height).justifyCenter().gap(6).bg(th.surface);
    defer bar.end();
    const one = height < 60;
    {
        const line = ui.div(c).row().wFull().px(12).gap(4).itemsCenter();
        defer line.end();
        for (tools) |t| toolButton(e, c, t);
        widgets.separator(c);
        if (widgets.iconButton(c, "scan-text", "Detect text (OCR) to select and copy (Ctrl+T)", .{ .active = e.reading, .disabled = e.busy or e.editing != null or e.picker })) e.toggleText();
        if (one) {
            properties(e, c);
            objectButtons(e, c);
        }
        ui.spacer(c);
        outputButtons(e, c);
    }
    if (!one) {
        const line = ui.div(c).row().wFull().px(12).gap(4).itemsCenter();
        defer line.end();
        properties(e, c);
        objectButtons(e, c);
    }
}

fn toolButton(e: *Editor, c: *ui.Context, t: ToolInfo) void {
    const tip = c.print("{s} ({c})", .{ t.label, std.ascii.toUpper(t.key) });
    if (widgets.iconButton(c, t.icon, tip, .{ .active = e.tool == t.tool and !e.reading, .disabled = e.busy or e.editing != null or e.picker })) e.chooseTool(t.tool);
}

fn properties(e: *Editor, c: *ui.Context) void {
    widgets.separator(c);
    const a = e.current();
    if (a) |x| if (x.kind == .image) return imageSize(e, c, x);
    const s = e.sizing();
    const enabled = !e.blocked();
    const colored = s.kind != .blur and s.kind != .emoji;
    var color: ui.Color = .hex(if (a) |x| (if (x.hasColor()) x.color else e.color) else e.color);
    if (enabled and colored) {
        if (ui.colorWell(c, &color, &e.stroke_well)) e.setColor(widgets.rgb(color));
    } else {
        e.stroke_well.open = false;
        widgets.swatch(c, color);
    }
    ui.text(c, "Size", .{ .size = 12, .color = c.theme.muted });
    var v: f32 = @floatCast(s.value);
    if (ui.slider(c, &v, .{ .min = @floatCast(s.min), .max = @floatCast(s.max), .width = .{ .px = 110 }, .label = "Size" }) and enabled) e.setSize(v);
    const n = ui.div(c).w(34);
    ui.textf(c, .{ .size = 12, .color = c.theme.muted }, "{d}", .{@round(s.value)});
    n.end();
}

fn imageSize(e: *Editor, c: *ui.Context, a: model.Annotation) void {
    const values = [2]f64{ a.image_width, a.image_height };
    for ([_]model.Axis{ .width, .height }, 0..) |axis, i| {
        const b = &e.size_fields[i];
        var buf: [32]u8 = undefined;
        const now = std.fmt.bufPrint(&buf, "{d}", .{@round(values[i] * 10) / 10}) catch "";
        if (!e.size_focused[i] and !std.mem.eql(u8, b.text(), now)) b.set(now);
        ui.text(c, if (i == 0) "W" else "H", .{ .size = 12, .color = c.theme.muted });
        const r = ui.textField(c, b, .{ .width = .{ .px = 72 }, .size = 13, .label = if (i == 0) "Image width" else "Image height", .disabled = e.busy });
        // Enter, or leaving the field, takes what was typed.
        if (r.submitted or (e.size_focused[i] and !r.focused)) {
            if (!std.mem.eql(u8, b.text(), now)) {
                if (std.fmt.parseFloat(f64, b.text())) |v| e.setImageSize(axis, v) else |_| e.say("Enter a size in pixels.");
                b.set("");
                c.changed = true;
            }
            if (r.submitted) c.focus = 0;
        }
        e.size_focused[i] = r.focused and !r.submitted;
    }
    if (widgets.iconButton(c, if (e.size_locked) "lock" else "lock-open", if (e.size_locked) "Keeps its proportions" else "Width and height change apart", .{ .active = e.size_locked })) e.size_locked = !e.size_locked;
}

fn objectButtons(e: *Editor, c: *ui.Context) void {
    widgets.separator(c);
    const blocked = e.blocked();
    if (widgets.iconButton(c, "rotate-cw", "Rotate screenshot 90° clockwise (Ctrl+R)", .{ .disabled = blocked or e.pending_emoji != null })) e.rotateScreenshot();
    if (widgets.iconButton(c, "image-plus", "Insert image (PNG, JPG, JPEG, SVG, WebP) (Ctrl+O)", .{ .disabled = blocked })) e.ask(.insert);
    if (widgets.iconButton(c, "trash-2", "Delete selected object (Delete)", .{ .disabled = blocked or e.selected == 0 })) e.remove();
}

fn outputButtons(e: *Editor, c: *ui.Context) void {
    const blocked = e.blocked();
    if (widgets.iconButton(c, "copy", "Copy image (Ctrl+C)", .{ .disabled = blocked, .look = .outline })) e.ask(.copy);
    if (widgets.iconButton(c, "download", "Save PNG (Ctrl+S)", .{ .disabled = blocked, .look = .primary })) e.ask(.save);
    if (widgets.iconButton(c, "x", "Cancel capture (Esc)", .{ .disabled = e.busy })) e.ask(.cancel);
}

// The background.

const gradients = blk: {
    var out: [model.presets.len]ui.Gradient = undefined;
    for (&out, model.presets) |*g, p| {
        g.* = .{ .stops = &.{ .{ .color = .hex(p.color), .at = 0 }, .{ .color = .hex(p.end_color), .at = 1 } }, .angle = 135 };
    }
    break :blk out;
};

fn backgroundPanel(e: *Editor, c: *ui.Context) void {
    const th = c.theme;
    ui.key(c, "background");
    const panel = ui.div(c).column().w(panel_width).hFull().p(16).gap(14).bg(th.background).scrollY();
    defer panel.end();
    var b = e.look.background;
    var changed = false;
    const enabled = !e.blocked();
    {
        const line = ui.div(c).row().wFull().itemsCenter().justifyBetween();
        defer line.end();
        ui.text(c, "Background", .{ .size = 14, .weight = .semibold });
        if (widgets.iconButton(c, "rotate-ccw", "Reset background", .{ .disabled = !enabled })) {
            b = .{};
            changed = true;
        }
    }
    label(c, "Style");
    {
        var kind: usize = @backingInt(b.kind);
        if (widgets.choice(c, &.{ "Off", "Color", "Gradient", "Image" }, &kind, enabled)) {
            b.kind = @fromBackingInt(@intCast(kind));
            changed = true;
        }
    }
    if (b.kind == .gradient) {
        label(c, "Presets");
        const line = ui.div(c).row().gap(8);
        defer line.end();
        for (model.presets, &gradients) |p, *g| {
            const on = p.color == b.color and p.end_color == b.end_color;
            ui.key(c, p.name);
            const it = ui.pressable(c, .{ .width = .{ .px = 30 }, .height = .{ .px = 30 }, .radius = 8, .gradient = g, .border = if (on) th.text else th.border, .border_width = if (on) 2 else 1, .control = true }, null);
            ui.tooltip(c, it, p.name);
            ui.end(c);
            if (it.clicked and enabled) {
                b.color = p.color;
                b.end_color = p.end_color;
                changed = true;
            }
        }
    }
    if (b.kind != .none) {
        for ([_]*u24{ &b.color, &b.end_color }, &e.background_wells, 0..) |value, *well, i| {
            if (i == 1 and b.kind != .gradient) {
                well.open = false;
                continue;
            }
            ui.keyed(c, i);
            const line = ui.div(c).row().wFull().itemsCenter().justifyBetween();
            defer line.end();
            label(c, if (i == 1) "End color" else if (b.kind == .image) "Base color" else "Color");
            var color: ui.Color = .hex(value.*);
            if (!enabled) {
                well.open = false;
                widgets.swatch(c, color);
            } else if (ui.colorWell(c, &color, well)) {
                value.* = widgets.rgb(color);
                changed = true;
            }
        }
    }
    if (b.kind == .image) {
        if (ui.button(c, if (b.asset != 0) "Replace background image" else "Choose background image", .{ .icon = "image-plus", .size = 13, .width = .fill, .disabled = !enabled }).clicked) e.ask(.insert_background);
        ui.text(c, "PNG, JPG, SVG or WebP. Stays on your device.", .{ .size = 12, .color = th.muted, .wrap = true });
        if (b.asset != 0 and ui.button(c, "Remove image", .{ .variant = .ghost, .size = 13, .width = .fill, .disabled = !enabled }).clicked) {
            b.asset = 0;
            changed = true;
        }
    }
    if (b.kind != .none) {
        const Row = struct { name: []const u8, value: *f64, max: f32, unit: []const u8 };
        const rows = [_]Row{
            .{ .name = "Padding", .value = &b.padding, .max = 30, .unit = "%" },
            .{ .name = "Corner radius", .value = &b.radius, .max = 100, .unit = "px" },
            .{ .name = "Background blur", .value = &b.blur, .max = 40, .unit = "px" },
        };
        for (rows[0..if (b.kind == .image) 3 else 2]) |r| {
            ui.key(c, r.name);
            const box = ui.div(c).column().wFull().gap(4);
            defer box.end();
            ui.textf(c, .{ .size = 12, .color = th.muted }, "{s} · {d}{s}", .{ r.name, r.value.*, r.unit });
            var v: f32 = @floatCast(r.value.*);
            if (ui.slider(c, &v, .{ .min = 0, .max = r.max, .width = .fill, .label = r.name }) and enabled and @round(v) != r.value.*) {
                r.value.* = @round(v);
                changed = true;
            }
        }
        ui.text(c, "Padding grows the image around the screenshot, which keeps its full resolution.", .{ .size = 12, .color = th.muted, .wrap = true });
    }
    if (changed) {
        e.setBackground(b);
        c.changed = true;
    }
}

// The text found.

fn textPanel(e: *Editor, c: *ui.Context) void {
    const th = c.theme;
    ui.key(c, "text");
    const panel = ui.div(c).column().w(panel_width).hFull().p(16).gap(12).bg(th.background).scrollY();
    defer panel.end();
    const t = &e.text.?;
    {
        const line = ui.div(c).row().wFull().itemsCenter().justifyBetween();
        defer line.end();
        {
            const title = ui.div(c).column().gap(2);
            defer title.end();
            ui.text(c, "Detected text", .{ .size = 14, .weight = .semibold });
            if (!t.empty()) {
                const lines = t.lineCount();
                ui.textf(c, .{ .size = 12, .color = th.muted }, "{d} line{s} · {d} word{s}", .{ lines, plural(lines), t.words.len, plural(t.words.len) });
            }
        }
        if (widgets.iconButton(c, "x", "Hide text (Esc)", .{})) return e.stopReading();
    }
    // Another language: the text is read again, and `t` is gone.
    if (languagePicker(e, c, t)) return;
    if (t.empty()) {
        const box = ui.div(c).column().wFull().p(16).gap(8).itemsCenter().rounded(10).bg(th.surface);
        defer box.end();
        ui.icon(c, "scan-text", .{ .size = 28, .color = th.muted });
        ui.text(c, "No text found", .{ .size = 13, .weight = .semibold });
        ui.text(c, "Windows found no text in this screenshot. Small or low-contrast text may not be read.", .{ .size = 12, .color = th.muted, .wrap = true });
        return;
    }
    ui.text(c, "Drag over the text on the screenshot, or select it here.", .{ .size = 12, .color = th.muted, .wrap = true });
    _ = ui.textArea(c, &e.found, .{ .width = .fill, .height = .{ .px = @max(120, c.size.h - toolbarHeight(c) - footer_height - 320) }, .size = 13, .read_only = true });
    // What is selected here shows on the screenshot too.
    e.panelSelected();
    const done = e.justCopied();
    const n = if (t.selection) |r| r.last() - r.first() + 1 else 0;
    const copy_one = if (done and !e.copied_all) "Copied" else if (n == 0) "Copy selection" else c.print("Copy {d} word{s}", .{ n, plural(n) });
    if (ui.button(c, copy_one, .{ .icon = if (done and !e.copied_all) "check" else "copy", .variant = .primary, .size = 13, .width = .fill, .disabled = n == 0 or e.busy }).clicked) e.copyText(false);
    if (ui.button(c, if (done and e.copied_all) "Copied" else "Copy all text", .{ .icon = if (done and e.copied_all) "check" else "copy", .size = 13, .width = .fill, .disabled = e.busy }).clicked) e.copyText(true);
    {
        const note = ui.div(c).row().wFull().gap(6).itemsCenter();
        defer note.end();
        ui.icon(c, "shield-check", .{ .size = 14, .color = th.muted });
        ui.text(c, "Read on this device by Windows.", .{ .size = 12, .color = th.muted, .wrap = true });
    }
}

/// The language the text was read in; true when another was chosen, to
/// read the text again.
fn languagePicker(e: *Editor, c: *ui.Context, t: *const text_layer.TextLayer) bool {
    const th = c.theme;
    if (t.language.name.len == 0) return false;
    const line = ui.div(c).column().wFull().gap(4);
    defer line.end();
    label(c, "Language");
    if (t.languages.len < 2) {
        ui.text(c, t.language.name, .{ .size = 13 });
        ui.text(c, "Add a language with its OCR feature in Windows Settings > Time & language to read another.", .{ .size = 12, .color = th.muted, .wrap = true });
        return false;
    }
    const names = c.alloc().alloc([]const u8, t.languages.len) catch return false;
    var chosen: usize = 0;
    for (t.languages, names, 0..) |l, *n, i| {
        n.* = l.name;
        if (std.mem.eql(u8, l.tag, t.language.tag)) chosen = i;
    }
    const before = chosen;
    const r = ui.select(c, &chosen, names, &e.language_menu, .{ .width = .fill, .size = 13, .label = "Text language", .disabled = e.busy });
    if (!r.changed or chosen == before) return false;
    e.chooseTextLanguage(t.languages[chosen].tag);
    c.changed = true;
    return e.text == null;
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

/// Over the screenshot while Windows reads its text.
fn detectingBadge(c: *ui.Context, top: f32) void {
    const th = c.theme;
    const width = 190;
    const o = c.openOverlay(.{
        .absolute = true,
        .offset = .{ .x = panel_width + @max(0, (c.size.w - panel_width - width) / 2), .y = top + 16 },
        .width = .{ .px = width },
        .padding = .xy(14, 9),
        .gap = 10,
        .direction = .row,
        .align_items = .center,
        .justify = .center,
        .radius = 999,
        .background = th.surface,
        .border = th.border,
        .shadow = .{ .color = th.shadow, .blur = 18, .y = 6 },
    }, "detecting");
    _ = o;
    defer ui.end(c);
    ui.spinner(c, .{ .size = 16 });
    ui.text(c, "Detecting text…", .{ .size = 13, .weight = .semibold });
}

fn label(c: *ui.Context, str: []const u8) void {
    ui.text(c, str, .{ .size = 12, .color = c.theme.muted });
}

// The screenshot.

/// Where the screenshot is in the window, and back.
const Map = struct {
    place: scene.Place,
    /// Pixels of the canvas a point.
    k: f32,
    area: ui.Rect,
    frame: @TypeOf(scene.frameOf(undefined, undefined, undefined)),

    fn of(e: *const Editor, area: ui.Rect, k: f32) Map {
        const size = e.size();
        const d = model.outputLayout(size, e.look.turns, e.look.background).size;
        const aw: f64 = area.w;
        const ah: f64 = area.h;
        // At most a pixel of the window a pixel of the output: sharp, as
        // on the screen it came from, however the window's text is scaled.
        const s = @max(0.01, @min(1, (aw - 56) * k / d.width, (ah - 88) * k / d.height));
        const place: scene.Place = .{ .x = @round((aw * k - d.width * s) / 2), .y = @round((ah * k - d.height * s) / 2), .scale = s };
        return .{ .place = place, .k = k, .area = area, .frame = scene.frameOf(size, place, e.look) };
    }

    /// The canvas's pixel at a point of the window.
    fn pixel(m: Map, p: ui.Point) Point {
        return .{ .x = (p.x - m.area.x) * m.k, .y = (p.y - m.area.y) * m.k };
    }

    /// The capture's pixel at a point of the window.
    fn source(m: Map, p: ui.Point) Point {
        const at = m.pixel(p);
        const t = m.frame.matrix;
        const det: f64 = t.a * t.d - t.b * t.c;
        const x = at.x - t.dx;
        const y = at.y - t.dy;
        return .{ .x = (t.d * x - t.c * y) / det, .y = (t.a * y - t.b * x) / det };
    }

    fn onFrame(m: Map, p: ui.Point) bool {
        const at = m.pixel(p);
        const r = m.frame.rect;
        return at.x >= r.left and at.x <= r.right and at.y >= r.top and at.y <= r.bottom;
    }
};

fn clamped(p: Point, size: model.Size) Point {
    return .{ .x = std.math.clamp(p.x, 0, size.width), .y = std.math.clamp(p.y, 0, size.height) };
}

/// The most pixels of a side a picture is shown with.
const max_side = 2048;

const canvas_key = std.hash.Wyhash.hash(0, "screenshot.canvas");

fn canvas(e: *Editor, c: *ui.Context, area: ui.Rect, wells: bool) void {
    const k = @min(c.scale, max_side / area.w, max_side / area.h);
    const box = c.open(.{ .width = .{ .px = area.w }, .height = .{ .px = area.h }, .background = .hex(around), .clip = true }, "canvas");
    defer c.end();
    const it = c.interact(box, .{});
    c.describe(it.id, .{ .role = .image, .label = "Screenshot" });
    c.wants_moves = true;
    var m: Map = .of(e, area, k);
    // A press that closes a color picker does only that.
    pointer(e, c, m, c.hot == it.id and !wells);
    m = .of(e, area, k);
    if (c.hot == it.id) c.cursor = .arrow;
    e.cursor = if (c.hot == it.id or e.drag != null) cursorAt(e, m, c.input.mouse) else .none;

    const w: u32 = @max(1, @as(u32, @intFromFloat(@round(area.w * k))));
    const h: u32 = @max(1, @as(u32, @intFromFloat(@round(area.h * k))));
    var hash = std.hash.Wyhash.init(e.revision);
    hash.update(std.mem.asBytes(&[_]u32{ w, h }));
    const want = hash.final();
    const images = &c.text.images;
    if (e.shown != want or !images.decoded.contains(canvas_key)) {
        e.shown = want;
        if (render(e, c, images.gpa, m, w, h)) |px| {
            images.replace(canvas_key, .{ .width = w, .height = h, .w = w, .h = h, .bgra = px });
        } else |_| e.say("Could not render image.");
    }
    _ = c.leaf(.{ .width = .{ .px = area.w }, .height = .{ .px = area.h } }, .{ .image = .{ .key = canvas_key, .bytes = "" } }, null);
}

fn render(e: *Editor, c: *ui.Context, gpa: std.mem.Allocator, m: Map, w: u32, h: u32) ![]u8 {
    const list = try e.visible(c.alloc());
    return e.scene.show(gpa, w, h, .hex(around), m.place, e.look, list, if (e.reading) null else selection(e, m), try textMarks(e, c.alloc(), m), m.k);
}

/// The words found, on the canvas, while they show: runs of words, and
/// the selected ones, as a text field shows its selection.
fn textMarks(e: *const Editor, arena: std.mem.Allocator, m: Map) !?scene.TextMarks {
    if (!e.reading) return null;
    const t = &(e.text orelse return null);
    if (t.words.len == 0) return .{ .words = &.{}, .selected = &.{} };
    const all = try runs(t, arena, m, .{ .anchor = 0, .focus = t.words.len - 1 });
    const selected = if (t.selection) |r| try runs(t, arena, m, r) else &.{};
    return .{ .words = all, .selected = selected };
}

/// Words `r` on the canvas, those of a line next to each other as one.
fn runs(t: *const text_layer.TextLayer, arena: std.mem.Allocator, m: Map, r: text_layer.Range) ![]const d2d.Rect {
    const x = m.frame.matrix;
    const pad: f64 = 2 * m.k / m.frame.scale;
    var out: std.ArrayList(d2d.Rect) = .empty;
    var i = r.first();
    while (i <= r.last()) {
        const a = t.words[i];
        var top = a.top;
        var bottom = a.bottom;
        var j = i;
        while (j + 1 <= r.last()) {
            const b = t.words[j + 1];
            // Apart by more than a gap between words: another column.
            if (b.line != a.line or b.left - t.words[j].right > (bottom - top) * 1.5) break;
            j += 1;
            top = @min(top, b.top);
            bottom = @max(bottom, b.bottom);
        }
        try out.append(arena, canvasRect(x, a.left - pad, top - pad, t.words[j].right + pad, bottom + pad));
        i = j + 1;
    }
    return out.items;
}

fn canvasRect(x: anytype, x0: f64, y0: f64, x1: f64, y1: f64) d2d.Rect {
    const a = canvasPoint(x, x0, y0);
    const b = canvasPoint(x, x1, y1);
    return .{ .left = @min(a.x, b.x), .top = @min(a.y, b.y), .right = @max(a.x, b.x), .bottom = @max(a.y, b.y) };
}

/// A point of the capture on the canvas.
fn canvasPoint(t: anytype, px: f64, py: f64) d2d.Point {
    const x: f32 = @floatCast(px);
    const y: f32 = @floatCast(py);
    return .{ .x = x * t.a + y * t.c + t.dx, .y = x * t.b + y * t.d + t.dy };
}

/// What surrounds the selected annotation.
fn selection(e: *const Editor, m: Map) ?scene.Selection {
    if (e.editing != null) return null;
    const a = e.current() orelse return null;
    const b = model.frameBounds(a);
    const at = b.center();
    const t = m.frame.matrix;
    const x: f32 = @floatCast(at.x);
    const y: f32 = @floatCast(at.y);
    const turned = @mod(@round(a.angle() * 180 / std.math.pi), 360);
    return .{
        .center = .{ .x = x * t.a + y * t.c + t.dx, .y = x * t.b + y * t.d + t.dy },
        .half_w = @as(f32, @floatCast(b.width() / 2)) * m.frame.scale,
        .half_h = @as(f32, @floatCast(b.height() / 2)) * m.frame.scale,
        .angle = @as(f32, @floatCast(a.angle())) + @as(f32, @floatFromInt(e.look.turns)) * std.math.pi / 2,
        .rotatable = a.canRotate(),
        .degrees = @intFromFloat(turned),
    };
}

/// What of the selection is at a point of the window.
fn gripAt(e: *const Editor, m: Map, mouse: ui.Point) ?editor_mod.Grip {
    const s = selection(e, m) orelse return null;
    const at = m.pixel(mouse);
    const dx = at.x - s.center.x;
    const dy = at.y - s.center.y;
    const x = dx * @cos(s.angle) + dy * @sin(s.angle);
    const y = dy * @cos(s.angle) - dx * @sin(s.angle);
    if (s.rotatable and std.math.hypot(x, y + s.half_h + scene.turn_handle * m.k) <= 12 * m.k) return .rotate;
    var best: ?model.Handle = null;
    var nearest: f64 = 8 * m.k;
    for (model.handles) |h| {
        const d = @max(@abs(x - h.hx() * s.half_w), @abs(y - h.hy() * s.half_h));
        if (d <= nearest) {
            nearest = d;
            best = h;
        }
    }
    if (best) |h| return .{ .resize = h };
    return if (@abs(x) <= s.half_w and @abs(y) <= s.half_h) .move else null;
}

fn pointer(e: *Editor, c: *ui.Context, m: Map, over: bool) void {
    const mouse = c.input.mouse;
    const p = m.source(mouse);
    if (e.reading) return selectText(e, c, m, over);
    if (e.drag != null) {
        if (c.input.down or c.input.released) e.dragTo(p, mouse, c.input.shift);
        if (!c.input.down) {
            // Without a release, the button went up elsewhere.
            e.dragEnd(c.input.released);
            c.changed = true;
        }
        return;
    }
    if (e.draft != null) {
        e.drawTo(clamped(p, e.size()), c.input.shift);
        if (!c.input.down) {
            e.drawEnd();
            c.changed = true;
        }
        return;
    }
    if (!over or !c.input.pressed or e.blocked()) return;
    c.changed = true;
    if (e.tool != .select) {
        if (m.onFrame(mouse)) e.press(clamped(p, e.size()));
        return;
    }
    const double = c.input.click_count == 2;
    if (gripAt(e, m, mouse)) |grip| {
        const a = e.current().?;
        if (grip == .move and double and a.kind == .text) return e.compose(a);
        // A smaller annotation over the selected one is chosen instead.
        if (grip == .move) if (hit(e, m, p)) |top| if (top.id != a.id and areaOf(top) < areaOf(a)) {
            e.select(top.id);
            return e.grab(top, .move, p, mouse);
        };
        return e.grab(a, grip, p, mouse);
    }
    const a = (if (m.onFrame(mouse)) hit(e, m, p) else null) orelse return e.select(0);
    e.select(a.id);
    if (double and a.kind == .text) return e.compose(a);
    e.grab(a, .move, p, mouse);
}

/// The pointer over the text found: a press on a word starts a selection,
/// a drag extends it, a double press takes the line.
fn selectText(e: *Editor, c: *ui.Context, m: Map, over: bool) void {
    const t = &(e.text orelse return);
    const p = m.source(c.input.mouse);
    if (e.selecting) {
        if (t.closest(p)) |i| if (t.selection) |r| e.selectWords(.{ .anchor = r.anchor, .focus = i });
        if (!c.input.down) e.selecting = false;
        c.changed = true;
        return;
    }
    if (!over or !c.input.pressed or e.blocked()) return;
    c.changed = true;
    // A press near the text starts there, as in a document.
    const i = (if (m.onFrame(c.input.mouse)) t.wordAt(p, near(m)) else null) orelse return e.selectWords(null);
    if (c.input.click_count >= 3) return e.selectAllText();
    if (c.input.click_count == 2) return e.selectWords(t.lineOf(i));
    e.selectWords(.{ .anchor = i, .focus = i });
    e.selecting = true;
}

/// How near a word, in pixels of the capture, the pointer shows a text cursor.
fn slack(m: Map) f64 {
    return 6 * m.k / m.frame.scale;
}

/// How near a word a press starts selecting.
fn near(m: Map) f64 {
    return 28 * m.k / m.frame.scale;
}

fn areaOf(a: model.Annotation) f64 {
    const b = model.frameBounds(a);
    return b.width() * b.height();
}

fn hit(e: *const Editor, m: Map, p: Point) ?model.Annotation {
    return model.hitTest(e.list.items, p, 5 * m.k / m.frame.scale);
}

fn cursorAt(e: *const Editor, m: Map, mouse: ui.Point) Cursor {
    if (e.reading) {
        if (e.selecting) return .text;
        const t = &(e.text orelse return .arrow);
        return if (m.onFrame(mouse) and t.wordAt(m.source(mouse), slack(m)) != null) .text else .arrow;
    }
    const grip = if (e.drag) |d| d.grip else if (e.blocked()) return .arrow else blk: {
        if (e.tool != .select) return if (m.onFrame(mouse)) .cross else .arrow;
        break :blk gripAt(e, m, mouse) orelse return if (m.onFrame(mouse) and hit(e, m, m.source(mouse)) != null) .move else .arrow;
    };
    switch (grip) {
        .move => return .move,
        .rotate => return .hand,
        .resize => |h| {
            const s = selection(e, m) orelse return .arrow;
            const turn = std.math.atan2(h.hy(), h.hx()) + s.angle;
            return switch (@as(u2, @intCast(@mod(@as(i32, @intFromFloat(@round(turn / (std.math.pi / 4.0)))), 4)))) {
                0 => .we,
                1 => .nwse,
                2 => .ns,
                3 => .nesw,
            };
        },
    }
}

// The footer.

fn footer(e: *Editor, c: *ui.Context) void {
    const th = c.theme;
    const bar = ui.div(c).row().wFull().h(footer_height).px(16).gap(16).itemsCenter().justifyBetween().bg(th.surface).clip();
    defer bar.end();
    const l = model.outputLayout(e.size(), e.look.turns, e.look.background);
    const d = l.size;
    ui.textf(c, .{ .size = 12, .color = th.muted }, "{d} × {d} px · {s}", .{ d.width, d.height, if (e.look.background.kind == .none) "Original resolution" else if (l.scale == 1) "Screenshot at full resolution" else "Screenshot scaled to fit" });
    const hint = if (e.pending_emoji != null)
        "Click the image to place the emoji · Esc to discard"
    else if (e.message.len > 0)
        e.message
    else if (e.reading)
        "Drag over text to select · Double-click: line · Ctrl+A: all · Ctrl+C: copy text · Esc: back"
    else
        "Ctrl+C: copy · Ctrl+S: save · Ctrl+R: rotate · Ctrl+O: insert image · Hover a tool for its key · Delete: remove · Esc: cancel";
    const success = e.success and e.pending_emoji == null;
    ui.text(c, hint, .{ .size = 12, .color = if (success) th.success else th.muted, .weight = if (success) .semibold else .regular });
}

// The panels over the screenshot.

/// Opens a panel at the right; `ui.end` it.
fn openPanel(c: *ui.Context, key: []const u8, top: f32) void {
    const th = c.theme;
    const o = c.openOverlay(.{
        .absolute = true,
        .offset = .{ .x = @max(8, c.size.w - 340 - 24), .y = top + 16 },
        .width = .{ .px = 340 },
        .padding = .all(16),
        .gap = 12,
        .radius = 12,
        .background = th.surface,
        .border = th.border,
        .shadow = .{ .color = th.shadow, .blur = 24, .y = 8 },
    }, key);
    // Presses on it don't reach the screenshot.
    _ = c.interact(o, .{});
}

fn panelTitle(c: *ui.Context, title: []const u8) bool {
    const line = ui.div(c).row().wFull().itemsCenter().justifyBetween();
    defer line.end();
    ui.text(c, title, .{ .size = 15, .weight = .semibold });
    return widgets.iconButton(c, "x", "Close (Esc)", .{});
}

fn composer(e: *Editor, c: *ui.Context, top: f32) void {
    const th = c.theme;
    openPanel(c, "composer", top);
    defer ui.end(c);
    if (panelTitle(c, "Text")) return e.composeCancel();
    label(c, "Content");
    const r = ui.textArea(c, &e.composer, .{ .width = .fill, .height = .{ .px = 130 }, .size = 14, .placeholder = "Enter text" });
    if (r.changed) {
        e.composed(e.editing.?, true);
        c.changed = true;
    }
    if (e.composer_opened) {
        e.composer_opened = false;
        c.focus = e.composer.id;
        c.changed = true;
    } else if (c.focus == 0) c.focus = e.composer.id;
    var a = e.editing.?;
    const problem = model.textError(a.content);
    if (problem) |p| ui.text(c, p, .{ .size = 12, .color = th.danger, .wrap = true });
    ui.textf(c, .{ .size = 12, .color = th.muted }, "Font size · {d}", .{@round(a.size)});
    var v: f32 = @floatCast(a.size);
    if (ui.slider(c, &v, .{ .min = model.text_min, .max = model.text_max, .width = .fill, .label = "Font size" })) {
        a.size = @round(v);
        e.text_size = a.size;
        e.composed(a, false);
    }
    {
        const line = ui.div(c).row().wFull().itemsCenter().justifyBetween();
        defer line.end();
        label(c, "Text color");
        var color: ui.Color = .hex(a.color);
        if (ui.colorWell(c, &color, &e.text_well)) {
            a.color = widgets.rgb(color);
            e.color = a.color;
            e.composed(a, false);
        }
    }
    ui.text(c, "Enter: new line · Ctrl+Enter: done · Esc: discard", .{ .size = 12, .color = th.muted, .wrap = true });
    if (ui.button(c, "Done", .{ .variant = .primary, .width = .fill, .disabled = problem != null }).clicked) e.composeDone();
}

fn picker(e: *Editor, c: *ui.Context, top: f32) void {
    const th = c.theme;
    openPanel(c, "picker", top);
    defer ui.end(c);
    if (panelTitle(c, "Choose an emoji")) return e.closePicker();
    ui.text(c, "Choose an emoji, then click the image to place it.", .{ .size = 12, .color = th.muted, .wrap = true });
    _ = c.open(.{ .width = .fill, .max_height = @max(120, c.size.h - top - 160), .scroll = true, .gap = 2 }, "emoji");
    defer c.end();
    const size = 32;
    const side: u32 = @intFromFloat(@round(size * c.scale));
    e.drawEmoji(side);
    const images = &c.text.images;
    var n: usize = 0;
    var line: ?ui.Div = null;
    for (emojis.all, e.emoji, 0..) |emoji, drawn, i| {
        const px = drawn orelse continue;
        if (n % 6 == 0) {
            if (line) |l| l.end();
            line = ui.div(c).row().gap(2);
        }
        n += 1;
        ui.keyed(c, i);
        const it = ui.pressable(c, .{ .width = .{ .px = 48 }, .height = .{ .px = 44 }, .radius = 8, .align_items = .center, .justify = .center, .control = true }, th.surface_hover);
        c.describe(it.id, .{ .role = .button, .label = emoji[1] });
        const key = std.hash.Wyhash.hash(side, emoji[0]);
        if (!images.decoded.contains(key)) if (images.gpa.dupe(u8, px)) |own| {
            images.put(key, .{ .width = side, .height = side, .w = side, .h = side, .bgra = own });
        } else |_| {};
        _ = c.leaf(.{ .width = .{ .px = size }, .height = .{ .px = size } }, .{ .image = .{ .key = key, .bytes = "" } }, null);
        ui.tooltip(c, it, emoji[1]);
        ui.end(c);
        if (it.clicked) {
            e.pick(emoji[0]);
            c.changed = true;
        }
    }
    if (line) |l| l.end();
}

// Icons.

const icon_names = [_][]const u8{ "scan-text", "check", "x", "lock", "lock-open", "rotate-cw", "rotate-ccw", "image-plus", "trash-2", "copy", "download", "monitor", "scan", "keyboard", "shield-check" };

/// Lucide's icons, by name (`ui.app_icons`).
pub fn icons(name: []const u8) ?[]const u8 {
    inline for (icon_names) |n| if (std.mem.eql(u8, n, name)) return comptime ui.lucide.svg(n);
    inline for (tools) |t| if (std.mem.eql(u8, t.icon, name)) return comptime ui.lucide.svg(t.icon);
    return null;
}

const testing = std.testing;

const Fixture = struct {
    host: editor_mod.TestingHost = .{},
    e: *Editor = undefined,
    t: ui.Tester = undefined,

    /// A capture 200 × 100 in a window 1100 × 700: shown at its size, its
    /// top left at (585, 310).
    fn init(f: *Fixture) !void {
        ui.app_icons.* = icons;
        f.e = try editor_mod.testEditor(&f.host);
        try f.t.init(testing.allocator, .init(f.e, view), .{ .width = 1100, .height = 700, .scale = 1, .dark = true });
    }

    fn deinit(f: *Fixture) void {
        f.t.deinit();
        f.e.destroy();
    }
};

const left = 272 + (1100 - 272 - 200) / 2;
const upper = 56 + (700 - 56 - 36 - 100) / 2;

test "an arrow is drawn where the pointer goes" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.t.drag(left + 10, upper + 20, left + 90, upper + 60);
    try testing.expectEqual(@as(usize, 1), f.e.list.items.len);
    const a = f.e.list.items[0];
    try testing.expect(a.kind == .arrow);
    try testing.expectApproxEqAbs(@as(f64, 10), a.start.x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 60), a.end.y, 0.01);
    // Pressing outside the screenshot draws nothing.
    f.t.drag(left - 100, upper, left + 50, upper + 50);
    try testing.expectEqual(@as(usize, 1), f.e.list.items.len);
}

test "keys choose tools, and nothing while a text is typed" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.t.keyEdge('r', true);
    try testing.expectEqual(Tool.rectangle, f.e.tool);
    f.t.keyEdge('t', true);
    f.t.click(left + 20, upper + 20);
    try testing.expect(f.e.editing != null and f.t.hasText("Content"));
    f.t.typeText("lab");
    f.t.keyEdge('l', true);
    try testing.expectEqualStrings("lab", f.e.editing.?.content);
    try testing.expectEqual(Tool.text, f.e.tool);
    try testing.expect(f.t.shortcut(.{ .key = ui.Shortcut.enter, .cmd = true }));
    try testing.expect(f.e.editing == null);
    try testing.expectEqualStrings("lab", f.e.list.items[0].content);
    // Selected: pressed inside, it moves; doubly, it is edited.
    const at = model.frameBounds(f.e.list.items[0]).center();
    const x: f32 = left + @as(f32, @floatCast(at.x));
    const y: f32 = upper + @as(f32, @floatCast(at.y));
    f.t.drag(x, y, x + 30, y + 10);
    try testing.expectApproxEqAbs(@as(f64, 50), f.e.list.items[0].position.x, 0.01);
    f.t.doubleClick(x + 30, y + 10);
    try testing.expect(f.e.editing != null);
    f.t.frame();
    try testing.expect(f.t.shortcut(.{ .key = ui.Shortcut.escape }));
    try testing.expect(f.e.editing == null and f.host.last == null);
}

test "the selected shape resizes by its handles, also turned" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.t.keyEdge('r', true);
    f.t.drag(left + 40, upper + 30, left + 100, upper + 70);
    f.t.keyEdge('v', true);
    f.t.click(left + 40, upper + 50);
    const b = model.frameBounds(f.e.current().?);
    f.t.drag(left + @as(f32, @floatCast(b.right)), upper + @as(f32, @floatCast(b.bottom)), left + 120, upper + 90);
    const r = model.frameBounds(f.e.current().?);
    try testing.expectApproxEqAbs(@as(f64, 120), r.right, 1);
    try testing.expectApproxEqAbs(@as(f64, 90), r.bottom, 1);
    try testing.expect(f.t.shortcut(.{ .key = 'r', .cmd = true }));
    try testing.expectEqual(@as(u2, 1), f.e.look.turns);
    // Now 100 × 200, its top left at (636, 260).
    const m: Map = .of(f.e, .{ .x = 272, .y = 56, .w = 828, .h = 608 }, 1);
    try testing.expectEqual(@as(f64, 364), m.place.x);
    const p = m.source(.{ .x = 636 + 90, .y = 260 + 20 });
    try testing.expectApproxEqAbs(@as(f64, 20), p.x, 0.01);
    try testing.expectApproxEqAbs(@as(f64, 10), p.y, 0.01);
}

test "a screenshot shows a pixel of the window a pixel, on any display" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    // At 150%, 200 × 100 pixels still take 200 × 100 of the window's pixels.
    const m: Map = .of(f.e, .{ .x = 272, .y = 56, .w = 828, .h = 608 }, 1.5);
    try testing.expectEqual(@as(f64, 1), m.place.scale);
    try testing.expectEqual(@as(f32, 200), m.frame.rect.right - m.frame.rect.left);
    // A background grows what is shown, and the screenshot stays whole.
    f.e.setBackground(.{ .kind = .color, .padding = 10 });
    const b: Map = .of(f.e, .{ .x = 272, .y = 56, .w = 828, .h = 608 }, 1.5);
    try testing.expectEqual(@as(f32, 250), b.frame.out.right - b.frame.out.left);
    try testing.expectEqual(@as(f32, 200), b.frame.rect.right - b.frame.rect.left);
}

test "copy, save, delete and escape by key" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.t.drag(left + 10, upper + 20, left + 90, upper + 60);
    f.t.keyEdge('v', true);
    f.t.click(left + 50, upper + 40);
    try testing.expect(f.e.selected != 0);
    try testing.expect(f.t.shortcut(.{ .key = ui.Shortcut.delete }));
    try testing.expectEqual(@as(usize, 0), f.e.list.items.len);
    try testing.expect(f.t.shortcut(.{ .key = 'c', .cmd = true }));
    try testing.expectEqual(editor_mod.Request.copy, f.host.last.?);
    f.e.busy = false;
    try testing.expect(f.t.shortcut(.{ .key = 's', .cmd = true }));
    try testing.expectEqual(editor_mod.Request.save, f.host.last.?);
    f.e.busy = false;
    try testing.expect(f.t.shortcut(.{ .key = ui.Shortcut.escape }));
    try testing.expectEqual(editor_mod.Request.cancel, f.host.last.?);
}

test "an emoji is picked and placed; a background is chosen" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.t.keyEdge('e', true);
    f.t.frame();
    try testing.expect(f.t.hasText("Choose an emoji"));
    f.t.click(1100 - 340 - 24 + 16 + 20, 56 + 16 + 110);
    try testing.expectEqualStrings(emojis.all[0][0], f.e.pending_emoji.?);
    f.t.click(left + 60, upper + 40);
    try testing.expectEqual(@as(usize, 1), f.e.list.items.len);
    try f.t.clickText("Gradient");
    try testing.expect(f.e.look.background.kind == .gradient);
    f.t.frame();
    try testing.expect(f.t.hasText("Presets"));
}

test "found text is selected by dragging over it, and hidden by Escape" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    var layer: text_layer.TextLayer = .{ .arena = .init(testing.allocator) };
    layer.words = try layer.arena.allocator().dupe(text_layer.Word, &.{
        .{ .text = "Xin", .left = 10, .top = 10, .right = 40, .bottom = 30, .line = 0 },
        .{ .text = "chào", .left = 50, .top = 10, .right = 90, .bottom = 30, .line = 0 },
        .{ .text = "bạn", .left = 10, .top = 50, .right = 40, .bottom = 70, .line = 1 },
    });
    f.e.text = layer;
    try f.e.text.?.index();
    f.e.found.reset("Xin chào\nbạn");
    f.e.toggleText();
    try testing.expect(f.e.reading);
    f.t.frame();
    try testing.expect(f.t.hasText("Detected text"));
    // From "chào" down to "bạn": nothing is drawn.
    f.t.drag(left + 60, upper + 20, left + 20, upper + 60);
    try testing.expectEqual(@as(usize, 0), f.e.list.items.len);
    const r = f.e.text.?.selection.?;
    try testing.expectEqual(@as(usize, 1), r.first());
    try testing.expectEqual(@as(usize, 2), r.last());
    try testing.expect(f.e.textSelected());
    // The panel selects the same text...
    try testing.expectEqual(@as(usize, 4), f.e.found.sel.lo());
    try testing.expectEqual(@as(usize, 15), f.e.found.sel.hi());
    // ...and what it selects shows on the screenshot.
    f.e.found.select(0, 2);
    f.t.frame();
    try testing.expectEqual(@as(usize, 0), f.e.text.?.selection.?.last());
    f.e.selectWords(.{ .anchor = 1, .focus = 2 });
    // A double press takes the line.
    f.t.doubleClick(left + 20, upper + 20);
    try testing.expectEqual(@as(usize, 1), f.e.text.?.selection.?.last());
    try testing.expect(f.t.shortcut(.{ .key = 'a', .cmd = true }));
    try testing.expectEqual(@as(usize, 2), f.e.text.?.selection.?.last());
    // Escape drops the selection, then the text, then nothing else.
    try testing.expect(f.t.shortcut(.{ .key = ui.Shortcut.escape }));
    try testing.expect(f.e.reading and f.e.text.?.selection == null);
    try testing.expect(f.t.shortcut(.{ .key = ui.Shortcut.escape }));
    try testing.expect(!f.e.reading and f.host.last == null);
    // Shown again, without detecting it again; a tool hides it.
    try testing.expect(f.t.shortcut(.{ .key = 't', .cmd = true }));
    try testing.expect(f.e.reading and f.host.last == null);
    f.t.keyEdge('r', true);
    try testing.expect(!f.e.reading and f.e.tool == .rectangle);
}

test "text is detected once, when first asked" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    f.e.toggleText();
    try testing.expectEqual(editor_mod.Request.detect_text, f.host.last.?);
    try testing.expect(f.e.busy and !f.e.reading);
}
