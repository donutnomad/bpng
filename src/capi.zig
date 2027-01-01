//! The C interface, declared and explained in lib/c/bpng.h. The Rust and Go packages are built on it.
const std = @import("std");
const bpng = @import("root.zig");
const gpa = if (@import("builtin").link_libc) std.heap.c_allocator else std.heap.smp_allocator;

/// A library does not write to the console of the program it is part of.
pub const std_options_debug_io: std.Io = .failing;
pub const panic = std.debug.no_panic;

const Code = enum(c_int) { ok, not_png, damaged, truncated, too_large, unsupported, bad_option, no_memory, internal };

fn code(e: anyerror) Code {
    return switch (e) {
        error.NotPng => .not_png,
        error.BadCrc, error.BadChunk, error.BadHeader, error.BadPalette, error.BadFilter, error.BadZlib, error.Checksum, error.BadAnimation => .damaged,
        error.Truncated, error.MissingData => .truncated,
        error.TooLarge => .too_large,
        error.DeepAnimation => .unsupported,
        error.BadOption => .bad_option,
        error.OutOfMemory => .no_memory,
        else => .internal,
    };
}

export fn bpng_error(c: c_int) [*:0]const u8 {
    return switch (std.enums.fromInt(Code, c) orelse return "unknown error") {
        .ok => "no error",
        .not_png => "not a PNG file",
        .damaged => "damaged PNG file",
        .truncated => "PNG file is cut short",
        .too_large => "image is too large",
        .unsupported => "16-bit animations are not supported",
        .bad_option => "option out of range",
        .no_memory => "not enough memory",
        .internal => "internal error",
    };
}

export fn bpng_version() [*:0]const u8 {
    return bpng.version;
}

export fn bpng_set_threads(n: usize) void {
    bpng.par.setThreads(n);
}

const strip = 1;
const alpha = 2;
const no_verify = 4;

export fn bpng_optimize(png: [*]const u8, len: usize, mode: c_int, value: c_int, effort: c_int, flags: c_uint, out: *?[*]u8, out_len: *usize) c_int {
    out.* = null;
    out_len.* = 0;
    var call: Call = .{ .png = png[0..len], .mode = mode, .value = value, .effort = effort, .flags = flags };
    // The stacks of calling threads can be as small as 128 KB, far less than the work needs.
    const t = std.Thread.spawn(.{ .stack_size = 16 << 20 }, Call.run, .{&call}) catch return @backingInt(Code.no_memory);
    t.join();
    const r = call.result catch |e| return @backingInt(code(e));
    out.* = r.ptr;
    out_len.* = r.len;
    return 0;
}

const Call = struct {
    png: []const u8,
    mode: c_int,
    value: c_int,
    effort: c_int,
    flags: c_uint,
    result: anyerror![]u8 = undefined,

    fn run(c: *Call) void {
        c.result = optimize(c.png, c.mode, c.value, c.effort, c.flags);
    }
};

fn optimize(png: []const u8, mode: c_int, value: c_int, effort: c_int, flags: c_uint) ![]u8 {
    if (effort < 0 or effort > 4 or flags > strip | alpha | no_verify) return error.BadOption;
    var o: bpng.encode.Options = .{ .level = @intCast(effort), .strip = flags & strip != 0, .alpha = flags & alpha != 0, .verify = flags & no_verify == 0 };
    switch (mode) {
        0 => {},
        1 => o.lossy = bpng.encode.lossyLevel(std.math.cast(usize, value) orelse 0) orelse return error.BadOption,
        2 => o.colors = if (value >= 2 and value <= 256) @intCast(value) else return error.BadOption,
        else => return error.BadOption,
    }
    const r = try bpng.encode.optimize(gpa, png, o);
    if (r.len < png.len) return r;
    gpa.free(r);
    return gpa.dupe(u8, png);
}

export fn bpng_free(p: ?[*]u8, len: usize) void {
    if (p) |x| gpa.free(x[0..len]);
}
