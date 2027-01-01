//! PNG scanline filters: SIMD forward filters, reconstruction, and cheap row scores.
const std = @import("std");

pub const none = 0;
pub const sub = 1;
pub const up = 2;
pub const avg = 3;
pub const paeth = 4;

const N = 16;
const V = @Vector(N, u8);
const S = @Vector(N, i16);

inline fn paethV(a8: V, b8: V, c8: V) V {
    const a: S = @intCast(@as(@Vector(N, u16), a8));
    const b: S = @intCast(@as(@Vector(N, u16), b8));
    const c: S = @intCast(@as(@Vector(N, u16), c8));
    const pa = @abs(b - c);
    const pb = @abs(a - c);
    const pc = @abs(a + b - c - c);
    const bc = @select(u8, pb <= pc, b8, c8);
    return @select(u8, (pa <= pb) & (pa <= pc), a8, bc);
}

inline fn paeth1(a: u8, b: u8, c: u8) u8 {
    const p = @as(i32, a) + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    return if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
}

/// Filter one row into `out`. `prev` is all zeros for the first row.
pub fn row(f: u8, cur: []const u8, prev: []const u8, bpp: usize, out: []u8) void {
    const n = cur.len;
    switch (f) {
        none => @memcpy(out[0..n], cur),
        up => {
            var i: usize = 0;
            while (i + N <= n) : (i += N) out[i..][0..N].* = @as(V, cur[i..][0..N].*) -% @as(V, prev[i..][0..N].*);
            while (i < n) : (i += 1) out[i] = cur[i] -% prev[i];
        },
        sub => {
            const k = @min(bpp, n);
            @memcpy(out[0..k], cur[0..k]);
            var i = k;
            while (i + N <= n) : (i += N) out[i..][0..N].* = @as(V, cur[i..][0..N].*) -% @as(V, cur[i - bpp ..][0..N].*);
            while (i < n) : (i += 1) out[i] = cur[i] -% cur[i - bpp];
        },
        avg => {
            const k = @min(bpp, n);
            for (out[0..k], cur[0..k], prev[0..k]) |*o, x, b| o.* = x -% (b >> 1);
            var i = k;
            while (i + N <= n) : (i += N) {
                const a: V = cur[i - bpp ..][0..N].*;
                const b: V = prev[i..][0..N].*;
                out[i..][0..N].* = @as(V, cur[i..][0..N].*) -% ((a & b) +% ((a ^ b) >> @splat(1)));
            }
            while (i < n) : (i += 1) out[i] = cur[i] -% @as(u8, @intCast((@as(u16, cur[i - bpp]) + prev[i]) >> 1));
        },
        else => {
            const k = @min(bpp, n);
            for (out[0..k], cur[0..k], prev[0..k]) |*o, x, b| o.* = x -% b;
            var i = k;
            while (i + N <= n) : (i += N) {
                const x: V = cur[i..][0..N].*;
                out[i..][0..N].* = x -% paethV(cur[i - bpp ..][0..N].*, prev[i..][0..N].*, prev[i - bpp ..][0..N].*);
            }
            while (i < n) : (i += 1) out[i] = cur[i] -% paeth1(cur[i - bpp], prev[i], prev[i - bpp]);
        },
    }
}

/// Undo a filter in place. Returns false for an unknown filter type.
pub fn undo(f: u8, cur: []u8, prev: []const u8, bpp: usize) bool {
    switch (f) {
        none => {},
        up => for (cur, prev[0..cur.len]) |*x, b| {
            x.* +%= b;
        },
        sub, avg, paeth => switch (bpp) {
            1 => undoBytes(f, cur, prev),
            inline 2, 3, 4, 6, 8 => |k| undoSerial(k, f, cur, prev),
            else => return false,
        },
        else => return false,
    }
    return true;
}

/// One byte per pixel: plain registers beat vectors.
fn undoBytes(f: u8, cur: []u8, prev: []const u8) void {
    const above = prev[0..cur.len];
    var a: u8 = 0;
    switch (f) {
        sub => for (cur) |*x| {
            a +%= x.*;
            x.* = a;
        },
        avg => for (cur, above) |*x, b| {
            a = x.* +% ((a & b) +% ((a ^ b) >> 1));
            x.* = a;
        },
        else => {
            var c: i32 = 0;
            for (cur, above) |*x, up_byte| {
                const b: i32 = up_byte;
                const left: i32 = a;
                const pa = @abs(b - c);
                const pb = @abs(left - c);
                const pc = @abs(b - c + left - c);
                const p = if (pb <= pc) b else c;
                a = x.* +% @as(u8, @intCast(if (pa <= @min(pb, pc)) left else p));
                x.* = a;
                c = b;
            }
        },
    }
}

fn undoSerial(comptime k: usize, f: u8, cur: []u8, prev: []const u8) void {
    // Three-byte pixels go through four lanes; the spare lane is ignored.
    const L = if (k == 3) 4 else k;
    const P = @Vector(L, u8);
    const I = @Vector(L, i16);
    const ops = struct {
        inline fn load(p: []const u8, i: usize) P {
            if (k != 3) return p[i..][0..k].*;
            const w: u32 = if (i + 4 <= p.len) std.mem.readInt(u32, p[i..][0..4], .little) else std.mem.readInt(u24, p[i..][0..3], .little);
            return @bitCast(std.mem.nativeToLittle(u32, w));
        }
        inline fn store(p: []u8, i: usize, v: P) void {
            if (k != 3) {
                p[i..][0..k].* = v;
                return;
            }
            const w = std.mem.littleToNative(u32, @bitCast(v));
            std.mem.writeInt(u16, p[i..][0..2], @truncate(w), .little);
            p[i + 2] = @truncate(w >> 16);
        }
    };
    var a: P = @splat(0);
    const n = cur.len / k * k; // rows are always whole multiples of bpp except for sub-byte depths (k = 1)
    var i: usize = 0;
    switch (f) {
        sub => while (i < n) : (i += k) {
            a +%= ops.load(cur, i);
            ops.store(cur, i, a);
        },
        avg => while (i < n) : (i += k) {
            const b = ops.load(prev[0..cur.len], i);
            // floor((a + b) / 2) without widening
            a = ops.load(cur, i) +% ((a & b) +% ((a ^ b) >> @splat(1)));
            ops.store(cur, i, a);
        },
        else => {
            var c: P = @splat(0);
            while (i < n) : (i += k) {
                const b = ops.load(prev[0..cur.len], i);
                const wa: I = @intCast(@as(@Vector(L, u16), a));
                const wb: I = @intCast(@as(@Vector(L, u16), b));
                const wc: I = @intCast(@as(@Vector(L, u16), c));
                const pa = @abs(wb - wc);
                const pb = @abs(wa - wc);
                const pc = @abs(wa + wb - wc - wc);
                const p = @select(u8, (pa <= pb) & (pa <= pc), a, @select(u8, pb <= pc, b, c));
                a = ops.load(cur, i) +% p;
                ops.store(cur, i, a);
                c = b;
            }
        },
    }
}

/// Sum of absolute differences of a filtered row, bytes taken as signed (the classic heuristic).
pub fn sad(r: []const u8) u64 {
    var s: u64 = 0;
    var i: usize = 0;
    while (i < r.len) {
        // 16-bit lanes hold 256 bytes' worth of values up to 128 without overflow.
        const end = @min(r.len, i + N * 256);
        var acc: @Vector(N, u16) = @splat(0);
        while (i + N <= end) : (i += N) {
            const v: @Vector(N, i8) = @bitCast(@as(V, r[i..][0..N].*));
            acc += @abs(v);
        }
        s += @reduce(.Add, @as(@Vector(N, u32), acc));
        while (i < end) : (i += 1) s += @abs(@as(i8, @bitCast(r[i])));
    }
    return s;
}

/// Order-0 entropy of a filtered row, in bits.
pub fn entropy(r: []const u8) f32 {
    if (r.len > 0 and r.len <= 32) {
        // Clearing and reading 256 counters would take longer than comparing every pair.
        var sum: f32 = 0;
        for (r) |x| {
            var c: u32 = 0;
            for (r) |y| c += @intFromBool(x == y);
            sum += @log2(@as(f32, @floatFromInt(c)));
        }
        const len: f32 = @floatFromInt(r.len);
        return len * @log2(len) - sum;
    }
    var h: [256]u32 = @splat(0);
    for (r) |b| h[b] += 1;
    var s: f32 = 0;
    for (h) |c| if (c > 1) {
        const x: f32 = @floatFromInt(c);
        s += x * @log2(x);
    };
    const n: f32 = @floatFromInt(r.len);
    return n * @log2(n) - s;
}

/// Number of distinct byte pairs in a filtered row. `seen` is scratch: 65536 stamps.
pub fn bigrams(r: []const u8, seen: *[65536]u32, stamp: u32) u32 {
    var c: u32 = 0;
    if (r.len < 2) return 0;
    for (r[0 .. r.len - 1], r[1..]) |a, b| {
        const s = &seen[@as(usize, a) << 8 | b];
        c += @intFromBool(s.* != stamp);
        s.* = stamp;
    }
    return c;
}

test "filters invert" {
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    for ([_]usize{ 1, 2, 3, 4, 6, 8 }) |bpp| for ([_]usize{ 1, 2, 7, 16, 33, 100 }) |px| {
        var cur: [800]u8 = undefined;
        var prev: [800]u8 = undefined;
        var out: [800]u8 = undefined;
        r.bytes(&cur);
        r.bytes(&prev);
        const n = bpp * px;
        for (0..5) |f| {
            row(@intCast(f), cur[0..n], prev[0..n], bpp, &out);
            // Check against the specification, byte by byte.
            for (0..n) |i| {
                const a: u8 = if (i >= bpp) cur[i - bpp] else 0;
                const c: u8 = if (i >= bpp) prev[i - bpp] else 0;
                const p = switch (f) {
                    0 => 0,
                    1 => a,
                    2 => prev[i],
                    3 => @as(u8, @intCast((@as(u16, a) + prev[i]) / 2)),
                    else => paeth1(a, prev[i], c),
                };
                try std.testing.expectEqual(cur[i] -% p, out[i]);
            }
            try std.testing.expect(undo(@intCast(f), out[0..n], prev[0..n], bpp));
            try std.testing.expectEqualSlices(u8, cur[0..n], out[0..n]);
        }
        var s: u64 = 0;
        for (cur) |x| s += @min(x, 256 - @as(u32, x));
        try std.testing.expectEqual(s, sad(&cur));
    };
}
