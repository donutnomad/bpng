//! bpng for browsers: a page writes a file into memory from `alloc`, calls `optimize`, and reads
//! the answer. One call at a time; see docs/worker.js.
const std = @import("std");
const bpng = @import("root.zig");
const gpa = std.heap.wasm_allocator;

/// A page has no console to write to.
pub const std_options_debug_io: std.Io = .failing;

var result: []u8 = &.{};
var failure: []const u8 = "";

export fn alloc(n: usize) ?[*]u8 {
    return (gpa.alloc(u8, n) catch return null).ptr;
}
export fn free(p: [*]u8, n: usize) void {
    gpa.free(p[0..n]);
}

/// Modes: 0 lossless, 1 lossy level `value` (1 to 5), 2 at most `value` colours.
/// Returns whether it worked; `resultPtr`/`resultLen` or `errorPtr`/`errorLen` then say what came out.
export fn optimize(p: [*]const u8, n: usize, mode: u32, value: u32, level: u32) bool {
    gpa.free(result);
    result = &.{};
    result = bpng.encode.optimize(gpa, p[0..n], .{
        .level = @intCast(@min(level, 4)),
        .strip = true,
        .lossy = if (mode == 1) bpng.encode.lossyLevel(std.math.clamp(value, 1, 5)) else null,
        .colors = if (mode == 2) @intCast(std.math.clamp(value, 2, 256)) else null,
    }) catch |e| {
        failure = @errorName(e);
        return false;
    };
    return true;
}
export fn resultPtr() [*]const u8 {
    return result.ptr;
}
export fn resultLen() usize {
    return result.len;
}
export fn errorPtr() [*]const u8 {
    return failure.ptr;
}
export fn errorLen() usize {
    return failure.len;
}
