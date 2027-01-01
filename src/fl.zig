//! Minimum and maximum of floats that are never NaN. `@min` and `@max` have rules for NaN that WebAssembly
//! has no instructions for, so that there every lane becomes a function call, and x86 needs three more.
//! ARM has just the right ones.
const builtin = @import("builtin");
const exact = builtin.cpu.arch == .aarch64;

inline fn pick(comptime T: type, c: anytype, a: T, b: T) T {
    return if (@typeInfo(T) == .vector) @select(@typeInfo(T).vector.child, c, a, b) else if (c) a else b;
}
pub inline fn min(a: anytype, b: @TypeOf(a)) @TypeOf(a) {
    return if (exact) @min(a, b) else pick(@TypeOf(a), b < a, b, a);
}
pub inline fn max(a: anytype, b: @TypeOf(a)) @TypeOf(a) {
    return if (exact) @max(a, b) else pick(@TypeOf(a), a < b, b, a);
}
pub inline fn clamp(x: f32, lo: f32, hi: f32) f32 {
    return max(lo, min(x, hi));
}
/// The smallest element.
pub inline fn of(comptime n: usize, v: @Vector(n, f32)) f32 {
    if (exact) return @reduce(.Min, v);
    if (n == 1) return v[0];
    const h = n / 2;
    const a: [n]f32 = v;
    return of(h, min(@as(@Vector(h, f32), a[0..h].*), @as(@Vector(h, f32), a[h..].*)));
}
/// Like `@round`, for which WebAssembly and x86 have no instruction.
pub inline fn round(x: f32) f32 {
    return if (exact) @round(x) else @trunc(x + @import("std").math.copysign(@as(f32, 0.49999997), x));
}
