//! Fast LZ77 tokeniser: lazy matching over two hash tables and the previous distance.
//! Used to rank filter strategies (with per-row costs) and as the encoder of the fast levels.
const std = @import("std");
const Allocator = std.mem.Allocator;
const df = @import("deflate.zig");
const tb = @import("tables.zig");

const b4 = 14;
/// Consecutive misses, as a power of two, before the tokeniser takes longer steps.
const skip_shift = 4;
const b8 = 14;

inline fn rd64(p: [*]const u8) u64 {
    return std.mem.readInt(u64, p[0..8], .little);
}
inline fn rd32(p: [*]const u8) u32 {
    return std.mem.readInt(u32, p[0..4], .little);
}
inline fn hash4(w: u64) usize {
    return (@as(u32, @truncate(w)) *% 0x9E3779B1) >> (32 - b4);
}
/// Hash of the low 7 bytes.
inline fn hash7(w: u64) usize {
    return @intCast(((w << 8) *% 0x9E3779B97F4A7C15) >> (64 - b8));
}

const Match = struct { len: usize = 0, dist: usize = 0 };

/// log2 of the distance, roughly its price in extra bits.
inline fn dbits(dist: usize) usize {
    return @bitSizeOf(usize) - @clz(dist);
}

inline fn score(m: Match) isize {
    return @as(isize, @intCast(m.len * 6)) - @as(isize, @intCast(dbits(m.dist)));
}

/// Best quick match at `i`, which is then indexed. Entries at or after `i` are possible (a look-ahead
/// that was not consumed) and ignored.
inline fn best(t: *Tokenizer, d: []const u8, i: usize, rep: usize) Match {
    const s = d.ptr + i;
    const w = rd64(s);
    const max = @min(258, d.len - i);
    var r: Match = .{};
    const h4 = &t.t4[hash4(w)];
    const h8 = &t.t8[hash7(w)];
    const c4 = h4.*;
    const c8 = h8.*;
    h4.* = @intCast(i + 1);
    h8.* = @intCast(i + 1);
    // One question for all three candidates: mostly the answer is no, and then nothing else matters.
    const w4: u32 = @truncate(w);
    const any = @intFromBool(rd32(d.ptr + (c4 -| 1)) == w4) | @intFromBool(rd32(d.ptr + (c8 -| 1)) == w4) |
        (@intFromBool(rep != 0) & @intFromBool(rd32(s - rep) == w4));
    if (any == 0) return r;
    if (rep != 0 and rep <= i) {
        const x = rd64(s - rep) ^ w;
        if (x << 32 == 0) r = .{ .len = df.extend(s - rep, s, if (x == 0) 8 else @ctz(x) >> 3, max), .dist = rep };
    }
    if (c8 != 0 and c8 <= i and i + 1 - c8 <= df.max_dist) {
        const p = d.ptr + (c8 - 1);
        const x = rd64(p) ^ w;
        if (x << 32 == 0) {
            const m: Match = .{ .len = df.extend(p, s, if (x == 0) 8 else @ctz(x) >> 3, max), .dist = i + 1 - c8 };
            if (m.len > r.len) r = m;
        }
    }
    if (c4 != 0 and c4 != c8 and c4 <= i and r.len < 32 and i + 1 - c4 <= df.max_dist) {
        const p = d.ptr + (c4 - 1);
        const x = rd64(p) ^ w;
        if (x << 32 == 0) {
            const m: Match = .{ .len = df.extend(p, s, if (x == 0) 8 else @ctz(x) >> 3, max), .dist = i + 1 - c4 };
            if (r.len == 0 or score(m) > score(r)) r = m;
        }
    }
    r.len = @min(r.len, max);
    // A lone 4-byte match far away costs about as much as its literals.
    if (r.len < 4 or (r.len == 4 and r.dist > 8192)) r.len = 0;
    return r;
}

pub const Tokenizer = struct {
    t4: [1 << b4]u32,
    t8: [1 << b8]u32,

    pub fn reset(z: *Tokenizer) void {
        @memset(&z.t4, 0);
        @memset(&z.t8, 0);
    }
    /// Tokenise `d[start..end]`, writing at most `out.len` tokens. Returns the count and the end position.
    pub fn run(z: *Tokenizer, d: []const u8, start: usize, end_: usize, out: []df.Token, f: *df.Freq) struct { usize, usize } {
        std.debug.assert(end_ == d.len);
        var i = start;
        var n: usize = 0;
        var rep: usize = 0;
        const safe = d.len -| 16;
        var next: Match = .{};
        var have_next = false;
        var misses: usize = 0;
        while (n < out.len and i < safe) {
            var m = if (have_next) next else best(z, d, i, rep);
            have_next = false;
            if (m.len == 0) {
                // Look less often where nothing repeats.
                misses += 1;
                const k = @min(1 + (misses >> skip_shift), 8, out.len - n, safe - i);
                for (d[i..][0..k], out[n..][0..k]) |x, *o| {
                    f.c[x] += 1;
                    o.* = x;
                }
                n += k;
                i += k;
                continue;
            }
            misses = 0;
            if (m.len < 32 and i + 1 < safe) {
                next = best(z, d, i + 1, m.dist);
                have_next = true;
                if (next.len > 0 and score(next) > score(m) + 3) {
                    f.c[d[i]] += 1;
                    out[n] = d[i];
                    n += 1;
                    i += 1;
                    continue;
                }
                have_next = false;
            }
            m.len = @min(m.len, d.len - i);
            const t = df.matchToken(m.len, m.dist - 1);
            f.add(t);
            out[n] = t;
            n += 1;
            rep = m.dist;
            // Index the inside of the match sparsely.
            const end = i + m.len;
            var p = i + 2;
            const step: usize = if (m.len < 16) 1 else if (m.len < 64) 3 else 17;
            while (p < end and p < safe) : (p += step) {
                const w = rd64(d.ptr + p);
                z.t4[hash4(w)] = @intCast(p + 1);
                z.t8[hash7(w)] = @intCast(p + 1);
            }
            i = end;
        }
        while (n < out.len and i < d.len and i >= safe) {
            f.c[d[i]] += 1;
            out[n] = d[i];
            n += 1;
            i += 1;
        }
        return .{ n, i };
    }
};

/// Greedy single-probe tokeniser for the fastest level. `t` maps hashes to positions + 1.
pub const Greedy = struct {
    const bits = 14;
    t: [1 << bits]u32,

    inline fn hash(w: u64) usize {
        return @intCast(((w << 24) *% 0x9E3779B97F4A7C15) >> (64 - bits));
    }
    pub fn reset(z: *Greedy) void {
        @memset(&z.t, 0);
    }
    /// Index `d[a..b]` as history.
    pub fn warm(z: *Greedy, d: []const u8, a: usize, b: usize) void {
        var p = a;
        while (p < b and p + 8 <= d.len) : (p += 1) z.t[hash(rd64(d.ptr + p))] = @intCast(p + 1);
    }
    /// Tokenise from `start` like [`Tokenizer.run`].
    pub fn run(z: *Greedy, d: []const u8, start: usize, end: usize, out: []df.Token, f: *df.Freq) struct { usize, usize } {
        var i = start;
        var n: usize = 0;
        var rep: usize = 1;
        var misses: usize = 0;
        const safe = @min(end -| 8, d.len -| 16);
        while (n < out.len and i < safe) {
            const s = d.ptr + i;
            const w = rd64(s);
            const h = &z.t[hash(w)];
            const c = h.*;
            h.* = @intCast(i + 1);
            var dist: usize = 0;
            if (rep <= i and @as(u32, @truncate(rd64(s - rep) ^ w)) == 0) {
                dist = rep;
            } else if (c != 0 and i + 1 - c <= df.max_dist and @as(u32, @truncate(rd64(d.ptr + c - 1) ^ w)) == 0) {
                dist = i + 1 - c;
            }
            if (dist == 0) {
                misses += 1;
                const k = @min(1 + (misses >> skip_shift), 8, out.len - n, safe - i);
                for (d[i..][0..k], out[n..][0..k]) |x, *o| {
                    f.c[x] += 1;
                    o.* = x;
                }
                n += k;
                i += k;
                continue;
            }
            misses = 0;
            const len = df.extend(s - dist, s, 4, @min(258, end - i));
            const t = df.matchToken(len, dist - 1);
            f.add(t);
            out[n] = t;
            n += 1;
            rep = dist;
            i += len;
            if (i < safe) z.t[hash(rd64(d.ptr + i - 2))] = @intCast(i - 1);
        }
        while (n < out.len and i < end and i >= safe) {
            f.c[d[i]] += 1;
            out[n] = d[i];
            n += 1;
            i += 1;
        }
        return .{ n, i };
    }
};

/// Rough compressed size of `d` in bits, by greedy matching, and the number of bytes in matches.
pub fn quick(gpa: Allocator, d: []const u8) !struct { bits: f64, matched: usize } {
    const z = try gpa.create(Greedy);
    defer gpa.destroy(z);
    z.reset();
    const buf = try gpa.alloc(df.Token, 8 << 10);
    defer gpa.free(buf);
    var total: f64 = 0;
    var literals: usize = 0;
    var i: usize = 0;
    while (i < d.len) {
        var f: df.Freq = .{};
        _, i = z.run(d, i, d.len, buf, &f);
        total += df.estimate(&f.c) + @as(f64, @floatFromInt(f.extraBits()));
        for (f.c[0..256]) |c| literals += c;
    }
    return .{ .bits = total, .matched = d.len - literals };
}

/// Estimated compressed size of `d` in bits. `rows` receives each row's share (rows are
/// `d.len / rows.len` bytes),
/// `greedy` trades accuracy for speed.
pub fn estimate(gpa: Allocator, d: []const u8, greedy: bool, rows: ?[]f32) !f64 {
    return if (greedy) estimateWith(Greedy, gpa, d, rows) else estimateWith(Tokenizer, gpa, d, rows);
}

fn estimateWith(comptime T: type, gpa: Allocator, d: []const u8, rows: ?[]f32) !f64 {
    const z = try gpa.create(T);
    defer gpa.destroy(z);
    z.reset();
    const buf = try gpa.alloc(df.Token, 16 << 10);
    defer gpa.free(buf);
    if (rows) |r| @memset(r, 0);
    const stride = if (rows) |r| d.len / r.len else 1;
    var total: f64 = 0;
    var i: usize = 0;
    while (i < d.len) {
        var f: df.Freq = .{};
        const n, const end = z.run(d, i, d.len, buf, &f);
        total += df.estimate(&f.c) + @as(f64, @floatFromInt(f.extraBits()));
        if (rows) |r| {
            const p: df.Prices = .fromFreq(&f, 0.5);
            var y = i / stride;
            var left = (y + 1) * stride - i; // bytes to the end of row `y`
            var sum: u32 = 0; // of row `y`
            for (buf[0..n]) |t| {
                if (t & df.match_flag == 0) {
                    sum += p.lit[t];
                    left -= 1;
                    if (left > 0) continue;
                } else {
                    // Spread a match over the rows it covers.
                    var len = df.tokenLen(t);
                    const cost = p.len[len] + p.dist[tb.distSym(t & 0x7fff)];
                    if (len < left) {
                        sum += cost;
                        left -= len;
                        continue;
                    }
                    const per = @as(f32, @floatFromInt(cost)) / @as(f32, @floatFromInt(len));
                    while (len >= left) {
                        r[y] += @as(f32, @floatFromInt(sum)) + per * @as(f32, @floatFromInt(left));
                        len -= left;
                        sum = 0;
                        y += 1;
                        left = stride;
                    }
                    if (len > 0) r[y] += per * @as(f32, @floatFromInt(len));
                    left -= len;
                    continue;
                }
                r[y] += @floatFromInt(sum);
                sum = 0;
                y += 1;
                left = stride;
            }
            if (sum > 0) r[y] += @floatFromInt(sum);
        }
        i = end;
    }
    if (rows) |r| for (r) |*x| {
        x.* /= df.one;
    };
    return total;
}

test "tokens reproduce the input" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    for ([_]usize{ 1, 15, 17, 40, 1000, 100_000 }) |n| for (0..4) |kind| {
        const d = try gpa.alloc(u8, n);
        defer gpa.free(d);
        for (d, 0..) |*x, i| x.* = switch (kind) {
            0 => 0,
            1 => r.int(u8),
            2 => r.int(u8) & 1,
            else => if (r.int(u8) < 9) r.int(u8) else @truncate(i % 300 / 3),
        };
        const z = try gpa.create(Tokenizer);
        defer gpa.destroy(z);
        z.reset();
        var buf: [777]df.Token = undefined;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        var i: usize = 0;
        while (i < n) {
            var f: df.Freq = .{};
            const k, const end = z.run(d, i, d.len, &buf, &f);
            for (buf[0..k]) |t| {
                if (t & df.match_flag == 0) try out.append(gpa, @intCast(t)) else for (0..df.tokenLen(t)) |_| {
                    try out.append(gpa, out.items[out.items.len - 1 - (t & 0x7fff)]);
                }
            }
            i = end;
            try std.testing.expectEqual(i, out.items.len);
        }
        try std.testing.expectEqualSlices(u8, d, out.items);
        var rows: [1]f32 = undefined;
        const e = try estimate(gpa, d, kind == 1, &rows);
        try std.testing.expect(rows[0] <= e + 64);
    };
}
