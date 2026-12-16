//! The text Windows found on a capture (`ocr.zig`): its words, where they
//! are, and the run of them the user selected. Pure: no Windows, no UI.
const std = @import("std");
const model = @import("model.zig");

const Point = model.Point;

pub const Word = struct {
    text: []const u8,
    /// On the capture, in pixels.
    left: f64,
    top: f64,
    right: f64,
    bottom: f64,
    /// Words of a line share it; lines come in reading order.
    line: u32,

    fn distance(w: Word, p: Point) f64 {
        const dx = @max(w.left - p.x, 0, p.x - w.right);
        const dy = @max(w.top - p.y, 0, p.y - w.bottom);
        return std.math.hypot(dx, dy);
    }
};

/// A run of words, from `anchor` (where the pointer pressed) to `focus`
/// (where it is), either way round.
pub const Range = struct {
    anchor: usize,
    focus: usize,

    pub fn first(r: Range) usize {
        return @min(r.anchor, r.focus);
    }

    pub fn last(r: Range) usize {
        return @max(r.anchor, r.focus);
    }

    pub fn has(r: Range, i: usize) bool {
        return i >= r.first() and i <= r.last();
    }
};

/// A language Windows reads text in: its BCP-47 tag, and its name.
pub const Language = struct { tag: []const u8, name: []const u8 };

pub const TextLayer = struct {
    /// Owns the words and their texts.
    arena: std.heap.ArenaAllocator,
    /// The language it was read in, and those it could be.
    language: Language = .{ .tag = "", .name = "" },
    languages: []const Language = &.{},
    words: []const Word = &.{},
    selection: ?Range = null,
    /// Where each word starts in `all` (`index`).
    starts: []const usize = &.{},

    pub fn deinit(t: *TextLayer) void {
        t.arena.deinit();
    }

    /// Finds where each word is in the whole text, once the words are in.
    pub fn index(t: *TextLayer) !void {
        const starts = try t.arena.allocator().alloc(usize, t.words.len);
        var at: usize = 0;
        for (t.words, starts) |w, *s| {
            s.* = at;
            at += w.text.len + 1;
        }
        t.starts = starts;
    }

    /// The bytes of the whole text words `r` are.
    pub fn bytes(t: *const TextLayer, r: Range) [2]usize {
        const last = r.last();
        return .{ t.starts[r.first()], t.starts[last] + t.words[last].text.len };
    }

    /// The words bytes `lo..hi` of the whole text touch, or null for none.
    pub fn wordsIn(t: *const TextLayer, lo: usize, hi: usize) ?Range {
        if (hi <= lo) return null;
        var first: ?usize = null;
        var last: usize = 0;
        for (t.words, t.starts, 0..) |w, s, i| {
            if (s >= hi) break;
            if (s + w.text.len <= lo) continue;
            if (first == null) first = i;
            last = i;
        }
        return .{ .anchor = first orelse return null, .focus = last };
    }

    pub fn empty(t: *const TextLayer) bool {
        return t.words.len == 0;
    }

    pub fn lineCount(t: *const TextLayer) usize {
        return if (t.words.len == 0) 0 else t.words[t.words.len - 1].line + 1;
    }

    /// The word under `p`, `slack` pixels around it included.
    pub fn wordAt(t: *const TextLayer, p: Point, slack: f64) ?usize {
        var best: ?usize = null;
        var nearest = slack;
        for (t.words, 0..) |w, i| {
            const d = w.distance(p);
            if (d <= nearest) {
                nearest = d;
                best = i;
                if (d == 0) break;
            }
        }
        return best;
    }

    /// The word a drag at `p` reaches: the nearest of the line `p` is
    /// level with, or else the nearest of all.
    pub fn closest(t: *const TextLayer, p: Point) ?usize {
        var best: ?usize = null;
        var nearest = std.math.inf(f64);
        // Level with a line: only how far sideways counts.
        for (t.words, 0..) |w, i| if (p.y >= w.top and p.y <= w.bottom) {
            const d = w.distance(p);
            if (d < nearest) {
                nearest = d;
                best = i;
            }
        };
        if (best != null) return best;
        for (t.words, 0..) |w, i| {
            const d = w.distance(p);
            if (d < nearest) {
                nearest = d;
                best = i;
            }
        }
        return best;
    }

    /// The words of the line of word `i`.
    pub fn lineOf(t: *const TextLayer, i: usize) Range {
        const line = t.words[i].line;
        var a = i;
        while (a > 0 and t.words[a - 1].line == line) a -= 1;
        var b = i;
        while (b + 1 < t.words.len and t.words[b + 1].line == line) b += 1;
        return .{ .anchor = a, .focus = b };
    }

    pub fn selectAll(t: *TextLayer) void {
        t.selection = if (t.words.len == 0) null else .{ .anchor = 0, .focus = t.words.len - 1 };
    }

    /// The text of words `r`: a space between the words of a line, a new
    /// line between lines. Caller frees it.
    pub fn text(t: *const TextLayer, gpa: std.mem.Allocator, r: Range) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        const words = t.words[r.first() .. r.last() + 1];
        for (words, 0..) |w, i| {
            if (i > 0) try out.append(gpa, if (words[i - 1].line == w.line) ' ' else '\n');
            try out.appendSlice(gpa, w.text);
        }
        return out.toOwnedSlice(gpa);
    }

    /// All the text, or null when there is none. Caller frees it.
    pub fn all(t: *const TextLayer, gpa: std.mem.Allocator) !?[]u8 {
        if (t.words.len == 0) return null;
        return try t.text(gpa, .{ .anchor = 0, .focus = t.words.len - 1 });
    }

    /// The text selected, or null. Caller frees it.
    pub fn selected(t: *const TextLayer, gpa: std.mem.Allocator) !?[]u8 {
        const r = t.selection orelse return null;
        return try t.text(gpa, r);
    }
};

const testing = std.testing;

fn sample() !TextLayer {
    var t: TextLayer = .{ .arena = .init(testing.allocator) };
    const words = try t.arena.allocator().dupe(Word, &.{
        .{ .text = "Xin", .left = 10, .top = 10, .right = 40, .bottom = 30, .line = 0 },
        .{ .text = "chào", .left = 50, .top = 10, .right = 90, .bottom = 30, .line = 0 },
        .{ .text = "bạn", .left = 10, .top = 50, .right = 40, .bottom = 70, .line = 1 },
        .{ .text = "nhé", .left = 50, .top = 50, .right = 80, .bottom = 70, .line = 1 },
    });
    t.words = words;
    return t;
}

test "words are found under the pointer, and nearby when dragging" {
    var t = try sample();
    defer t.deinit();
    try testing.expectEqual(@as(?usize, 1), t.wordAt(.{ .x = 60, .y = 20 }, 0));
    try testing.expectEqual(@as(?usize, null), t.wordAt(.{ .x = 45, .y = 40 }, 2));
    try testing.expectEqual(@as(?usize, 0), t.wordAt(.{ .x = 42, .y = 20 }, 3));
    // Level with the second line, far to its right: its last word.
    try testing.expectEqual(@as(?usize, 3), t.closest(.{ .x = 300, .y = 60 }));
    // Below everything: the nearest word.
    try testing.expectEqual(@as(?usize, 2), t.closest(.{ .x = 0, .y = 200 }));
    try testing.expectEqual(@as(usize, 2), t.lineCount());
}

test "words map to the bytes of the whole text, and back" {
    var t = try sample();
    defer t.deinit();
    try t.index();
    // "Xin chào\nbạn nhé": "chào" is bytes 4..9, "bạn" 10..15.
    try testing.expectEqual([2]usize{ 4, 15 }, t.bytes(.{ .anchor = 2, .focus = 1 }));
    const r = t.wordsIn(5, 11).?;
    try testing.expectEqual(@as(usize, 1), r.first());
    try testing.expectEqual(@as(usize, 2), r.last());
    try testing.expect(t.wordsIn(3, 4) == null);
    try testing.expect(t.wordsIn(6, 6) == null);
}

test "the selected words become text, lines and all" {
    var t = try sample();
    defer t.deinit();
    const gpa = testing.allocator;
    try testing.expect(try t.selected(gpa) == null);
    t.selection = .{ .anchor = 2, .focus = 1 };
    const s = (try t.selected(gpa)).?;
    defer gpa.free(s);
    try testing.expectEqualStrings("chào\nbạn", s);
    const line = t.lineOf(3);
    try testing.expectEqual(@as(usize, 2), line.first());
    try testing.expectEqual(@as(usize, 3), line.last());
    t.selectAll();
    const everything = (try t.all(gpa)).?;
    defer gpa.free(everything);
    try testing.expectEqualStrings("Xin chào\nbạn nhé", everything);
    try testing.expect(t.selection.?.has(0) and t.selection.?.has(3));
}
