//! COM without headers: methods called through an object's vtable, by index.
const std = @import("std");

pub const HRESULT = i32;
pub const Object = *anyopaque;

pub const GUID = extern struct {
    a: u32,
    b: u16,
    c: u16,
    d: [8]u8,

    /// "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx", at compile time.
    pub fn parse(comptime s: []const u8) GUID {
        @setEvalBranchQuota(10_000);
        const hex = struct {
            fn f(comptime t: []const u8) u64 {
                return std.fmt.parseInt(u64, t, 16) catch @compileError("bad GUID " ++ s);
            }
        }.f;
        return comptime blk: {
            var d: [8]u8 = undefined;
            d[0] = @intCast(hex(s[19..21]));
            d[1] = @intCast(hex(s[21..23]));
            for (0..6) |i| d[2 + i] = @intCast(hex(s[24 + i * 2 ..][0..2]));
            break :blk .{ .a = @intCast(hex(s[0..8])), .b = @intCast(hex(s[9..13])), .c = @intCast(hex(s[14..18])), .d = d };
        };
    }
};

/// Calls method `index` of `obj` with `args` after the object itself.
pub fn callAs(comptime R: type, obj: Object, index: usize, args: anytype) R {
    const info = @typeInfo(@TypeOf(args)).@"struct";
    const params = comptime blk: {
        var p: [info.field_types.len + 1]type = undefined;
        p[0] = Object;
        for (info.field_types, 0..) |t, i| p[i + 1] = t;
        break :blk p;
    };
    const F = @Fn(&params, &@splat(.{}), R, .{ .@"callconv" = .winapi });
    const vtbl: *const [*]const *const anyopaque = @ptrCast(@alignCast(obj));
    const f: *const F = @ptrCast(@alignCast(vtbl.*[index]));
    return @call(.auto, f, .{obj} ++ args);
}

/// A method that can fail.
pub fn call(obj: Object, index: usize, args: anytype) error{Graphics}!void {
    try check(callAs(HRESULT, obj, index, args));
}

/// A method that gives an object as its last argument.
pub fn make(obj: Object, index: usize, args: anytype) error{Graphics}!Object {
    var out: ?Object = null;
    const p: *?Object = &out;
    try call(obj, index, args ++ .{p});
    return out orelse error.Graphics;
}

pub fn check(hr: HRESULT) error{Graphics}!void {
    if (hr < 0) return error.Graphics;
}

pub fn release(obj: ?Object) void {
    if (obj) |o| _ = callAs(u32, o, 2, .{});
}
