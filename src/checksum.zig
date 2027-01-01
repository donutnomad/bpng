//! CRC-32 (ARMv8 instructions or slice-by-16) and Adler-32.
const std = @import("std");
const builtin = @import("builtin");

const T: [16][256]u32 = blk: {
    @setEvalBranchQuota(100_000);
    var t: [16][256]u32 = undefined;
    for (0..256) |i| {
        var c: u32 = i;
        for (0..8) |_| c = if (c & 1 != 0) 0xEDB88320 ^ (c >> 1) else c >> 1;
        t[0][i] = c;
    }
    for (1..16) |j| for (0..256) |i| {
        const p = t[j - 1][i];
        t[j][i] = (p >> 8) ^ t[0][p & 255];
    };
    break :blk t;
};

const has_crc = builtin.cpu.arch == .aarch64 and builtin.cpu.has(.aarch64, .crc);

/// Continue a CRC-32 (`crc` is the finished value of the preceding bytes, 0 to start).
pub fn crc32(crc: u32, d: []const u8) u32 {
    var c = ~crc;
    var i: usize = 0;
    if (has_crc) {
        while (i + 8 <= d.len) : (i += 8) {
            const w = std.mem.readInt(u64, d[i..][0..8], .little);
            c = asm ("crc32x %[r:w], %[c:w], %[w]"
                : [r] "=r" (-> u32),
                : [c] "r" (c),
                  [w] "r" (w),
            );
        }
    } else while (i + 16 <= d.len) : (i += 16) {
        const w = d[i..][0..16];
        const x = c ^ std.mem.readInt(u32, w[0..4], .little);
        c = T[15][x & 255] ^ T[14][x >> 8 & 255] ^ T[13][x >> 16 & 255] ^ T[12][x >> 24];
        inline for (4..16) |k| c ^= T[15 - k][w[k]];
    }
    while (i < d.len) : (i += 1) c = (c >> 8) ^ T[0][(c ^ d[i]) & 255];
    return ~c;
}

const M = 65521;

pub fn adler32(d: []const u8) u32 {
    var a: u32 = 1;
    var b: u32 = 0;
    const V8 = @Vector(16, u8);
    const V16 = @Vector(16, u16);
    const V32 = @Vector(16, u32);
    const mul: V16 = .{ 16, 15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1 };
    var i: usize = 0;
    while (i < d.len) {
        const end = @min(d.len, i + 5552 / 16 * 16);
        var va: V32 = @splat(0); // byte sums
        var vp: V32 = @splat(0); // sums of `va` at each group start
        var vb: V32 = @splat(0);
        var groups: u32 = 0;
        while (i + 16 <= end) : (i += 16) {
            const v: V8 = d[i..][0..16].*;
            const w: V16 = v;
            vp +%= va;
            va +%= @as(V32, w);
            vb +%= @as(V32, w * mul);
            groups += 1;
        }
        const pre: u64 = @reduce(.Add, @as(@Vector(16, u64), vp));
        b = @intCast((b + @as(u64, groups) * 16 * a + 16 * pre + @reduce(.Add, vb)) % M);
        a = (a + @reduce(.Add, va)) % M;
        while (i < end) : (i += 1) {
            a += d[i];
            b += a;
        }
        a %= M;
        b %= M;
    }
    return b << 16 | a;
}

/// Checksum of the concatenation of two buffers with checksums `x` and `y`; `len` is the second's size.
pub fn adlerJoin(x: u32, y: u32, len: usize) u32 {
    const n: u64 = len % M;
    const a = ((x & 0xffff) + (y & 0xffff) + M - 1) % M;
    const b = ((x >> 16) + (y >> 16) + n * ((x & 0xffff) + M - 1)) % M;
    return @intCast(b << 16 | a);
}

test "known vectors" {
    try std.testing.expectEqual(@as(u32, 0xCBF43926), crc32(0, "123456789"));
    try std.testing.expectEqual(@as(u32, 0x11E60398), adler32("Wikipedia"));
    var d: [20011]u8 = undefined;
    for (&d, 0..) |*x, i| x.* = @as(u8, @truncate(i * i >> 3)) | 0x80;
    var a: u32 = 1;
    var b: u32 = 0;
    for (d) |x| {
        a = (a + x) % M;
        b = (b + a) % M;
    }
    try std.testing.expectEqual(b << 16 | a, adler32(&d));
    try std.testing.expectEqual(adler32(&d), adlerJoin(adler32(d[0..7777]), adler32(d[7777..]), d.len - 7777));
    try std.testing.expectEqual(crc32(0, &d), crc32(crc32(0, d[0..7777]), d[7777..]));
    try std.testing.expectEqual(std.hash.Crc32.hash(&d), crc32(0, &d));
}
