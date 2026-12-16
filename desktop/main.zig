//! Screenshot is a private, local screenshot and annotation tool. Captures
//! stay in memory until the user copies or saves them.
//!
//! Everything here runs on the main thread: window events, timers, tray
//! clicks and global shortcuts. What a view or a window asks for runs from
//! a timer (`State.later`), where windows may close; file dialogs run a
//! nested loop, so what follows one checks that its capture is still there.
const std = @import("std");
const myzig = @import("myzig");
const d2d = @import("d2d.zig");
const editor_mod = @import("editor/editor.zig");
const assets = @import("editor/assets.zig");
const editor_view = @import("editor/view.zig");
const geometry = @import("geometry.zig");
const image = @import("image.zig");
const overlay = @import("overlay.zig");
const settings = @import("settings.zig");
const settings_view = @import("settings_view.zig");
const win32 = @import("win32.zig");

const Window = myzig.Window;
const Editor = editor_mod.Editor;
const ui = myzig.ui;

const theme = (ui.Palette{ .base = .neutral }).theme(true);

pub const CaptureMode = enum { full, region };

pub const State = struct {
    app: *myzig.App,
    gpa: std.mem.Allocator,
    io: std.Io,

    settings_window: ?*Window = null,
    settings_page: settings_view.Settings,

    /// The capture under way, if not 0.
    session: u32 = 0,
    serial: u32 = 0,
    layout: ?geometry.Layout = null,
    /// What was captured: the whole desktop while a region is selected.
    image: ?image.Image = null,
    selector: ?*overlay.Selector = null,
    /// The region selected, in desktop pixels.
    region: ?geometry.Rect = null,
    editor: ?*Editor = null,
    editor_window: ?*Window = null,

    settings: settings.Owned,
    warning: std.ArrayList(u8) = .empty,
    config_path: []const u8,
    registered: bool = false,
    host: win32.Host,
    tray: ?*myzig.Tray = null,
    quitting: bool = false,

    fn addWarning(s: *State, text: []const u8) void {
        if (text.len == 0) return;
        if (s.warning.items.len > 0) s.warning.append(s.gpa, ' ') catch {};
        s.warning.appendSlice(s.gpa, text) catch {};
        s.settings_page.say(s.warning.items, true);
    }

    // The settings window.

    fn showSettings(s: *State) void {
        if (s.settings_window) |w| {
            w.show();
            w.focus();
            return;
        }
        const w = s.app.newWindow(.{
            .title = "Screenshot",
            .width = 680,
            .height = 600,
            .min_width = 640,
            .min_height = 480,
            .theme = theme,
            .on_close_request = .of(s, State.closeSettings),
            .content = .{ .view = ui.View.init(&s.settings_page, settings_view.view) },
        }) catch |err| return report(err);
        s.settings_window = w;
        if (win32.hwndOf(w)) |h| win32.hook(h, .{ .ctx = s, .func = onWindowMessage });
        if (!s.app.headless()) w.focus();
    }

    fn closeSettings(s: *State, w: *Window) bool {
        if (s.quitting) return true;
        w.hide();
        return false;
    }

    fn onSettingsRequest(ctx: *anyopaque, r: settings_view.Request) void {
        const s: *State = @ptrCast(@alignCast(ctx));
        s.later(1, switch (r) {
            .full => .begin_full,
            .region => .begin_region,
            .apply => .apply_shortcuts,
        });
    }

    /// Registers the shortcuts the settings window shows, and saves them.
    fn applyShortcuts(s: *State) !void {
        const next = s.settings_page.chosen();
        const old = if (s.registered) s.settings.value.shortcuts else null;
        try settings.replaceShortcuts(&s.host, old, next);
        var updated = s.settings.value;
        updated.shortcuts = next;
        settings.persist(s.gpa, s.io, s.config_path, updated) catch {
            settings.replaceShortcuts(&s.host, next, old orelse s.settings.value.shortcuts) catch {};
            return error.SettingsNotSaved;
        };
        try s.settings.set(s.gpa, updated);
        s.registered = true;
        s.warning.clearRetainingCapacity();
    }

    // Capturing.

    /// Starts a capture of every display.
    fn beginCapture(s: *State, mode: CaptureMode, from_tray: bool) !void {
        if (s.session != 0) {
            // A new capture replaces the current one, unless the screen is
            // still being copied or a file dialog is open.
            if (s.selector != null) return;
            const e = s.editor orelse return;
            if (e.busy) {
                if (s.editor_window) |w| w.focus();
                return;
            }
        }
        const layout = try win32.desktopLayout();
        // What shows now must be gone from the screen before it is copied.
        const visible = s.editor_window != null or if (s.settings_window) |w| w.isVisible() else false;
        s.clearCapture();
        if (s.settings_window) |w| w.hide();
        s.serial +%= 1;
        if (s.serial == 0) s.serial = 1;
        s.session = s.serial;
        s.layout = layout;
        s.later(if (visible or from_tray) 220 else 1, if (mode == .full) .copy_full else .copy_region);
    }

    fn copyScreen(s: *State, mode: CaptureMode) !void {
        const layout = s.layout.?;
        var frames: [geometry.Layout.max_displays]image.Image = undefined;
        var n: usize = 0;
        defer for (frames[0..n]) |*f| f.deinit(s.gpa);
        for (layout.list()) |d| {
            frames[n] = try win32.captureDisplay(s.gpa, d);
            n += 1;
        }
        s.image = try image.composite(s.gpa, layout, frames[0..n]);
        if (mode == .full) return s.showEditor();
        s.selector = try .create(s.gpa, layout, frames[0..n], .{ .ctx = s, .selected = onSelected, .cancelled = onCancelled });
    }

    fn onSelected(ctx: *anyopaque, r: geometry.Rect) void {
        const s: *State = @ptrCast(@alignCast(ctx));
        s.region = r;
        s.later(1, .crop);
    }

    fn onCancelled(ctx: *anyopaque) void {
        const s: *State = @ptrCast(@alignCast(ctx));
        s.later(1, .clear);
    }

    fn crop(s: *State) !void {
        const r = s.layout.?.pixels(s.region orelse return);
        const whole = &s.image.?;
        if (!geometry.validRect(r, @intCast(whole.width), @intCast(whole.height))) return error.InvalidRegion;
        const part = try whole.crop(s.gpa, r);
        whole.deinit(s.gpa);
        s.image = part;
        s.closeSelector();
        try s.showEditor();
    }

    fn showEditor(s: *State) !void {
        const e = try Editor.create(s.gpa, s.image.?, .{ .ctx = s, .request = onEditorRequest });
        s.editor = e;
        if (s.settings.value.ocrLanguage) |l| e.text_language = s.gpa.dupe(u8, l) catch null;
        const w = try s.app.newWindow(.{
            .title = "Screenshot",
            .width = 1120,
            .height = 780,
            .min_width = 640,
            .min_height = 480,
            .theme = theme,
            .on_close = .{ .ctx = s, .func = editorClosed },
            .content = .{ .view = ui.View.init(e, editor_view.view) },
        });
        s.editor_window = w;
        if (win32.hwndOf(w)) |h| win32.hook(h, .{ .ctx = s, .func = onWindowMessage });
        if (!s.app.headless()) w.focus();
    }

    /// The user closed the editor: that ends its capture.
    fn editorClosed(ctx: *anyopaque, w: *Window) void {
        const s: *State = @ptrCast(@alignCast(ctx));
        if (s.editor_window != w) return;
        s.editor_window = null;
        s.later(1, .clear);
    }

    fn closeSelector(s: *State) void {
        const sel = s.selector orelse return;
        s.selector = null;
        sel.destroy();
    }

    fn clearCapture(s: *State) void {
        s.session = 0;
        s.closeSelector();
        // `editorClosed` finds it gone.
        const w = s.editor_window;
        s.editor_window = null;
        if (w) |x| x.close();
        if (s.editor) |e| e.destroy();
        s.editor = null;
        if (s.image) |*img| img.deinit(s.gpa);
        s.image = null;
        s.layout = null;
        s.region = null;
    }

    // What the editor asks for.

    fn onEditorRequest(ctx: *anyopaque, r: editor_mod.Request) void {
        const s: *State = @ptrCast(@alignCast(ctx));
        s.later(1, switch (r) {
            .cancel => .clear,
            .copy => .copy,
            .save => .save,
            .insert => .insert,
            .insert_background => .insert_background,
            .detect_text => .detect_text,
        });
    }

    fn png(s: *State, e: *Editor) ![]u8 {
        var out = try e.output();
        defer out.deinit(s.gpa);
        return image.encodePng(s.gpa, out);
    }

    fn copy(s: *State, e: *Editor) !void {
        const bytes = try s.png(e);
        defer s.gpa.free(bytes);
        myzig.clipboard.writeImage(s.gpa, bytes) catch return error.ClipboardUnavailable;
        e.saySuccess("Image copied to clipboard.");
    }

    fn save(s: *State, e: *Editor, id: u32) !void {
        const bytes = try s.png(e);
        defer s.gpa.free(bytes);
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const directory = s.settings.value.lastDirectory orelse win32.picturesDir(arena) orelse "";
        const name = try fileName(arena, s.io);
        const start = if (directory.len > 0) try std.fs.path.join(arena, &.{ directory, name }) else name;
        const path = try myzig.dialog.save(s.gpa, .{ .title = "Save screenshot", .name = start, .extensions = &.{"png"}, .create_directories = true });
        defer if (path) |p| s.gpa.free(p);
        if (s.session != id) return;
        const chosen = path orelse return e.say("Save cancelled. Your image is still here.");
        const target = if (std.ascii.endsWithIgnoreCase(chosen, ".png")) chosen else try std.fmt.allocPrint(arena, "{s}.png", .{chosen});
        std.Io.Dir.cwd().writeFile(s.io, .{ .sub_path = target, .data = bytes }) catch return error.SaveFailed;
        e.saySuccess("PNG saved.");
        var next = s.settings.value;
        next.lastDirectory = std.fs.path.dirname(target);
        s.settings.set(s.gpa, next) catch return;
        settings.persist(s.gpa, s.io, s.config_path, s.settings.value) catch
            s.addWarning("Image saved, but the last folder could not be remembered.");
    }

    /// Keeps the language text is detected in for the next captures.
    fn rememberTextLanguage(s: *State, tag: ?[]const u8) void {
        const now = s.settings.value.ocrLanguage;
        if (tag == null or (now != null and std.mem.eql(u8, now.?, tag.?))) return;
        var next = s.settings.value;
        next.ocrLanguage = tag;
        s.settings.set(s.gpa, next) catch return;
        settings.persist(s.gpa, s.io, s.config_path, s.settings.value) catch {};
    }

    fn insert(s: *State, e: *Editor, id: u32, background: bool) !void {
        const paths = try myzig.dialog.open(s.gpa, .{ .title = "Insert image", .extensions = &assets.extensions });
        defer if (paths) |p| myzig.dialog.freePaths(s.gpa, p);
        if (s.session != id) return;
        const list = paths orelse return e.say("Image selection cancelled.");
        if (list.len == 0) return e.say("Image selection cancelled.");
        e.insert(s.io, list[0], background);
    }

    // Timers.

    const Step = enum { begin_full, begin_region, apply_shortcuts, clear, copy_full, copy_region, crop, copy, save, insert, insert_background, detect_text, detect_poll };

    const Later = struct {
        state: *State,
        session: u32,
        step: Step,

        fn run(ctx: ?*anyopaque) callconv(.c) void {
            const l: *Later = @ptrCast(@alignCast(ctx.?));
            const s = l.state;
            const id = l.session;
            const step = l.step;
            s.gpa.destroy(l);
            switch (step) {
                .begin_full, .begin_region => return s.beginCapture(if (step == .begin_full) .full else .region, true) catch |err| s.sayInSettings(err),
                .apply_shortcuts => {
                    if (s.applyShortcuts()) s.settings_page.say("Shortcuts registered and saved.", false) else |err| s.sayInSettings(err);
                    if (s.settings_window) |w| w.redraw();
                    return;
                },
                else => {},
            }
            // The rest is of a capture, which may have ended.
            if (id == 0 or s.session != id) return;
            switch (step) {
                .clear => s.clearCapture(),
                .copy_full, .copy_region, .crop => {
                    const r = if (step == .crop) s.crop() else s.copyScreen(if (step == .copy_full) .full else .region);
                    r catch |err| {
                        s.clearCapture();
                        report(err);
                    };
                },
                .detect_text, .detect_poll => {
                    const e = s.editor orelse return;
                    if (step == .detect_text) {
                        s.rememberTextLanguage(e.text_language);
                        e.detectText() catch |err| {
                            e.say(message(err));
                            e.busy = false;
                        };
                    }
                    // Windows reads the text on a thread: see whether it is done.
                    if (e.detectingText()) s.later(40, .detect_poll);
                    if (s.editor_window) |w| w.redraw();
                },
                else => {
                    const e = s.editor orelse return;
                    const r = switch (step) {
                        .copy => s.copy(e),
                        .save => s.save(e, id),
                        else => s.insert(e, id, step == .insert_background),
                    };
                    // A dialog ran a loop: the capture may have ended there.
                    if (s.session != id) return;
                    r catch |err| e.say(message(err));
                    e.busy = false;
                    if (s.editor_window) |w| w.redraw();
                },
            }
        }
    };

    /// Runs a step once the window, view or menu asking for it is done.
    fn later(s: *State, ms: u64, step: Step) void {
        const l = s.gpa.create(Later) catch return;
        l.* = .{ .state = s, .session = s.session, .step = step };
        myzig.App.after(ms, l, Later.run);
    }

    fn sayInSettings(s: *State, err: anyerror) void {
        s.settings_page.say(message(err), true);
        if (s.settings_window) |w| if (w.isVisible()) return w.redraw();
        report(err);
    }

    // The tray, shortcuts and the system.

    /// Messages myzig's windows don't take as the app needs them: the
    /// editor's cursors, and the keys a shortcut's field records.
    fn onWindowMessage(ctx: *anyopaque, hwnd: win32.HWND, msg: u32, wp: usize, lp: isize) ?isize {
        const s: *State = @ptrCast(@alignCast(ctx));
        const wm_setcursor = 0x20;
        if (msg == wm_setcursor and lp & 0xffff == 1) {
            const e = s.editor orelse return null;
            const w = s.editor_window orelse return null;
            if (win32.hwndOf(w) != hwnd) return null;
            win32.setCursor(switch (e.cursor) {
                .none => return null,
                .arrow => 32512,
                .cross => 32515,
                .nwse => 32642,
                .nesw => 32643,
                .we => 32644,
                .ns => 32645,
                .move => 32646,
                .hand => 32649,
                .text => 32513,
            });
            return 1;
        }
        // Print Screen only tells when it goes up.
        const down = msg == 0x100 or msg == 0x104;
        if (down or (msg == 0x101 and wp == 0x2C)) {
            const w = s.settings_window orelse return null;
            if (win32.hwndOf(w) != hwnd or !s.settings_page.key(@intCast(wp), win32.held())) return null;
            w.redraw();
            return 0;
        }
        return null;
    }

    fn onHotkey(ctx: *anyopaque, action: settings.Action) void {
        const s: *State = @ptrCast(@alignCast(ctx));
        s.beginCapture(if (action == .full) .full else .region, false) catch |err| report(err);
    }

    fn onDisplaysChanged(ctx: *anyopaque) void {
        const s: *State = @ptrCast(@alignCast(ctx));
        // An open editor keeps its image.
        if (s.session == 0 or s.editor != null) return;
        if (win32.desktopLayout()) |now| {
            if (now.same(&(s.layout orelse return))) return;
        } else |_| {}
        s.later(1, .clear);
        report(error.DisplaysChanged);
    }

    fn trayFull(s: *State, _: *myzig.menu.Item) void {
        s.later(1, .begin_full);
    }

    fn trayRegion(s: *State, _: *myzig.menu.Item) void {
        s.later(1, .begin_region);
    }

    fn traySettings(s: *State, _: *myzig.menu.Item) void {
        s.showSettings();
    }

    fn trayQuit(s: *State, _: *myzig.menu.Item) void {
        s.quitting = true;
        s.app.quit();
    }

    fn secondInstance(s: *State, _: myzig.SecondInstance) void {
        if (s.editor_window) |w| {
            w.show();
            w.focus();
        } else if (s.selector == null) s.showSettings();
    }

    /// Opens the editor on a PNG file, to see it without capturing (tests).
    fn openFile(s: *State, path: []const u8) !void {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(s.io, path, s.gpa, .limited(64 << 20));
        defer s.gpa.free(bytes);
        var g = try d2d.Graphics.init();
        defer g.deinit();
        const px = try g.decode(s.gpa, bytes, &@import("editor/model.zig").validImageSize);
        s.image = .{ .width = px.width, .height = px.height, .bgra = px.bgra };
        s.session = 1;
        try s.showEditor();
    }
};

/// "Screenshot-2026-10-20T04-43-07-123Z.png", in UTC.
fn fileName(arena: std.mem.Allocator, io: std.Io) ![]const u8 {
    const ms: u64 = @intCast(@max(0, std.Io.Clock.real.now(io).toMilliseconds()));
    const es: std.time.epoch.EpochSeconds = .{ .secs = ms / 1000 };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(arena, "Screenshot-{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}-{d:0>2}-{d:0>2}-{d:0>3}Z.png", .{
        yd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(), ms % 1000,
    });
}

/// The user-facing message of an error.
fn message(err: anyerror) []const u8 {
    return switch (err) {
        error.NoDisplays => "No connected displays.",
        error.InvalidDisplayGeometry => "Invalid display geometry.",
        error.DesktopTooLarge => "The combined desktop is too large (maximum 32 megapixels and 16384 pixels per edge). Reduce display resolution and try again.",
        error.DisplayUnavailable => "The selected display is no longer available.",
        error.CaptureUnavailable => "Screen capture is not available.",
        error.CaptureOutOfMemory => "Not enough memory to capture the display.",
        error.CaptureIncomplete => "The display did not provide a full-resolution frame.",
        error.DisplaysChanged => "Display configuration changed. Please capture again.",
        error.InvalidRegion => "Select a non-empty region containing a screen.",
        error.InvalidShortcuts => "Use two different shortcuts with a modifier and a letter, number or function key.",
        error.ShortcutInUse => "A shortcut is already in use by another app.",
        error.ShortcutRestoreFailed => "Could not restore the shortcuts. Open Settings and choose available shortcuts.",
        error.SettingsNotSaved => "Could not save the settings.",
        else => editor_mod.message(err),
    };
}

fn report(err: anyerror) void {
    win32.errorBox(message(err));
}

pub fn main(init: std.process.Init) !void {
    win32.perMonitorDpi();
    const gpa = init.gpa;
    const io = init.io;
    var holder: Holder = .{};
    const app = try myzig.App.create(init, .{
        .name = "Screenshot",
        .id = "local.windows.screenshot",
        // The app lives in the tray when its windows close.
        .quit_on_last_window_closed = false,
        .on_second_instance = .of(&holder, Holder.second),
    });
    defer app.destroy();
    if (!app.requestSingleInstanceLock()) return;
    ui.app_icons.* = editor_view.icons;

    const dir = if (init.environ_map.get("SCREENSHOT_TEST_USER_DATA")) |d| try gpa.dupe(u8, d) else try myzig.appPath(gpa, .data, "Screenshot");
    defer gpa.free(dir);
    const config_path = try std.fs.path.join(gpa, &.{ dir, "settings.json" });
    defer gpa.free(config_path);
    const loaded = try settings.load(gpa, io, config_path);

    var state: State = .{
        .app = app,
        .gpa = gpa,
        .io = io,
        .settings = loaded.settings,
        .settings_page = .{ .host = .{ .ctx = undefined, .request = State.onSettingsRequest } },
        .config_path = config_path,
        .host = .{ .ctx = undefined, .on_hotkey = State.onHotkey, .on_displays_changed = State.onDisplaysChanged },
    };
    state.host.ctx = &state;
    state.settings_page.host.ctx = &state;
    state.settings_page.show(state.settings.value.shortcuts);
    defer {
        state.quitting = true;
        state.clearCapture();
        // Its window goes before it does.
        if (state.settings_window) |w| w.close();
        state.host.deinit();
        state.settings.deinit(gpa);
        state.warning.deinit(gpa);
    }
    holder.state = &state;
    state.addWarning(loaded.warning);

    if (app.headless()) {
        // Tests and snapshots take no shortcuts and put no icon in the tray.
        if (init.environ_map.get("SCREENSHOT_TEST_IMAGE")) |path| {
            try state.openFile(path);
            return app.run();
        }
    } else {
        state.host.init() catch |err| state.addWarning(message(err));
        if (settings.replaceShortcuts(&state.host, null, state.settings.value.shortcuts)) {
            state.registered = true;
        } else |err| state.addWarning(message(err));
        state.tray = app.newTray(.{
            .icon = @embedFile("tray.png"),
            .tooltip = "Screenshot",
            .menu = &.{
                .{ .label = "Full screen (all displays)", .click = .of(&state, State.trayFull) },
                .{ .label = "Select region across displays", .click = .of(&state, State.trayRegion) },
                .separator,
                .{ .label = "Settings", .click = .of(&state, State.traySettings) },
                .{ .label = "Quit", .click = .of(&state, State.trayQuit) },
            },
        }) catch |err| blk: {
            state.addWarning(@errorName(err));
            break :blk null;
        };
    }
    state.showSettings();
    try app.run();
}

/// Reaches the state from `AppOptions`, which are given before it exists.
const Holder = struct {
    state: ?*State = null,

    fn second(h: *Holder, si: myzig.SecondInstance) void {
        if (h.state) |s| s.secondInstance(si);
    }
};
