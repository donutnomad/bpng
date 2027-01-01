//! DEFLATE encoder: cached binary-tree matches, price-driven optimal parsing,
//! dynamic-programming block splitting and optimised block headers.
const std = @import("std");
const Allocator = std.mem.Allocator;
const tb = @import("tables.zig");
const huff = @import("huff.zig");
const par = @import("par.zig");
const checksum = @import("checksum.zig");
const BitWriter = @import("bits.zig").BitWriter;

/// A literal (`0..255`) or a match (`match_flag | len << 16 | distance - 1`).
pub const Token = u32;
pub const match_flag: Token = 1 << 31;
pub inline fn matchToken(len: usize, d1: usize) Token {
    return match_flag | @as(u32, @intCast(len)) << 16 | @as(u32, @intCast(d1));
}
pub inline fn tokenLen(t: Token) usize {
    return if (t & match_flag != 0) t >> 16 & 511 else 1;
}

pub const nlit = 286;
pub const nsym = nlit + 30;

/// Symbol counts: literal/length symbols followed by distance symbols.
pub const Freq = struct {
    c: [nsym]u32 = @splat(0),

    pub inline fn add(f: *Freq, t: Token) void {
        if (t & match_flag != 0) {
            f.c[257 + @as(usize, tb.len_sym[t >> 16 & 511])] += 1;
            f.c[nlit + tb.distSym(t & 0x7fff)] += 1;
        } else f.c[t] += 1;
    }
    pub fn of(tokens: []const Token) Freq {
        var f: Freq = .{};
        for (tokens) |t| f.add(t);
        return f;
    }
    pub fn merge(f: *Freq, o: *const Freq) void {
        for (&f.c, o.c) |*a, b| a.* += b;
    }
    pub fn extraBits(f: *const Freq) u64 {
        var b: u64 = 0;
        for (tb.len_extra, f.c[257..nlit]) |e, n| b += @as(u64, e) * n;
        for (tb.dist_extra, f.c[nlit..]) |e, n| b += @as(u64, e) * n;
        return b;
    }
};

/// Count `d` as literals.
pub fn countBytes(d: []const u8, f: *Freq) void {
    // Separate tables avoid waiting for the previous increment of the same counter.
    var t: [4][256]u32 = @splat(@splat(0));
    var i: usize = 0;
    while (i + 4 <= d.len) : (i += 4) inline for (0..4) |k| {
        t[k][d[i + k]] += 1;
    };
    while (i < d.len) : (i += 1) t[0][d[i]] += 1;
    for (f.c[0..256], t[0], t[1], t[2], t[3]) |*c, p, q, r, s| c.* += p + q + r + s;
}

// ------------------------------------------------------------------------------------------------
// Prices

/// Fixed-point bits: `one` = one bit.
pub const one = 64;

/// Cost of every parsing decision in 1/64 bit, extra bits included.
pub const Prices = struct {
    lit: [256]u32,
    len: [259]u32,
    dist: [32]u32,

    fn fromSyms(p: *const [nsym]u32) Prices {
        var r: Prices = .{ .lit = p[0..256].*, .len = @splat(1 << 20), .dist = @splat(1 << 20) };
        for (3..259) |l| {
            const s = tb.len_sym[l];
            r.len[l] = p[257 + @as(usize, s)] + @as(u32, tb.len_extra[s]) * one;
        }
        for (0..30) |s| r.dist[s] = p[nlit + s] + @as(u32, tb.dist_extra[s]) * one;
        return r;
    }

    /// Entropy-based prices, never below the one bit a Huffman code needs. Unused symbols are priced as if seen `unseen` times.
    pub fn fromFreq(f: *const Freq, unseen: f32) Prices {
        var p: [nsym]u32 = undefined;
        inline for (.{ .{ 0, nlit }, .{ nlit, nsym } }) |r| {
            var sum: u32 = 1;
            for (f.c[r[0]..r[1]]) |c| sum += c;
            const lt = @log2(@as(f32, @floatFromInt(sum)));
            for (f.c[r[0]..r[1]], p[r[0]..r[1]]) |c, *o| {
                const x: f32 = if (c == 0) unseen else @floatFromInt(c);
                o.* = @intFromFloat(std.math.clamp(lt - @log2(x), 1.0, 16.0) * one);
            }
        }
        return fromSyms(&p);
    }

    /// Exact prices for a finished code; unused symbols get a high but finite price.
    pub fn fromLens(l: *const [nsym]u8) Prices {
        var p: [nsym]u32 = undefined;
        const ml = @as(u32, std.mem.max(u8, l[0..nlit])) + 1;
        const md = @max(@as(u32, std.mem.max(u8, l[nlit..])) + 1, 3);
        for (l, &p, 0..) |x, *o, s| o.* = one * (if (x != 0) @as(u32, x) else if (s < nlit) ml else md);
        return fromSyms(&p);
    }

    /// Generic starting prices from the byte histogram of the data to be parsed.
    pub fn initial(d: []const u8) Prices {
        var h: [256]u32 = @splat(0);
        for (d) |b| h[b] += 1;
        const lt = @log2(@as(f32, @floatFromInt(d.len + 1)));
        var p: [nsym]u32 = undefined;
        for (h, p[0..256]) |c, *o| {
            const x: f32 = @floatFromInt(@max(c, 1));
            o.* = @intFromFloat(std.math.clamp(lt - @log2(x) + 0.5, 1.0, 14.0) * one);
        }
        p[256] = 0;
        for (0..29) |s| p[257 + s] = @intFromFloat((3.5 + @as(f32, @floatFromInt(s)) * 0.2) * one);
        for (p[nlit..]) |*o| o.* = 4 * one;
        return fromSyms(&p);
    }
};

// ------------------------------------------------------------------------------------------------
// Match finding

/// Record the nearer that fits of the last two places with the same three-byte hash, if any, and return its length.
/// Without branches, because the answer is hard to predict.
inline fn triple(near: [2]i32, cur: i32, s: [*]const u8, w: u32, out: *std.ArrayList(u32)) usize {
    const cutoff = cur - (max_dist + 1);
    // A place out of range turns into `s` itself, which is always there to read.
    const d0: u32 = @intCast(if (near[0] > cutoff) cur - near[0] else 0);
    const d1: u32 = @intCast(if (near[1] > cutoff) cur - near[1] else 0);
    const fit0 = @intFromBool(d0 != 0) & @intFromBool((rd32(s - d0) ^ w) << 8 == 0) != 0;
    const fit1 = @intFromBool(d1 != 0) & @intFromBool((rd32(s - d1) ^ w) << 8 == 0) != 0;
    const fit: usize = @intFromBool(fit0) | @intFromBool(fit1);
    out.items.ptr[out.items.len] = 3 << 16 | ((if (fit0) d0 else d1) -% 1);
    out.items.len += fit;
    return 3 * fit;
}

const wmask = 32767;
/// Longest distance the finders use.
pub const max_dist = 32767;

inline fn rd32(p: [*]const u8) u32 {
    return std.mem.readInt(u32, p[0..4], .little);
}

/// Length of the common prefix of `a` and `b` up to `max`, given that `len` bytes already match.
pub inline fn extend(a: [*]const u8, b: [*]const u8, start: usize, max: usize) usize {
    var len = start;
    while (len + 8 <= max) : (len += 8) {
        const x = std.mem.readInt(u64, a[len..][0..8], .little) ^ std.mem.readInt(u64, b[len..][0..8], .little);
        if (x != 0) return len + (@ctz(x) >> 3);
    }
    while (len < max and a[len] == b[len]) len += 1;
    return len;
}

/// Candidate matches for a contiguous range (`len << 16 | distance - 1`), ascending in length.
pub const Matches = struct {
    start: usize = 0,
    idx: std.ArrayList(u32) = .empty,
    m: std.ArrayList(u32) = .empty,

    pub inline fn at(s: *const Matches, pos: usize) []const u32 {
        const i = pos - s.start;
        return s.m.items[s.idx.items[i]..s.idx.items[i + 1]];
    }
    pub fn deinit(s: *Matches, gpa: Allocator) void {
        s.idx.deinit(gpa);
        s.m.deinit(gpa);
    }
};

const h3_bits = 15;
const h4_bits = 16;

/// What a search records. `pareto` keeps the nearest match of each length. `slots` keeps the longest
/// match for every distance symbol, because a farther but more common symbol can be cheaper.
const Mode = enum { insert, pareto, slots };

/// Binary-tree match finder (hash of 4 bytes) with a two-way table for length-3 matches.
/// Positions are 16-bit offsets from `base`, which moves up 32 KiB at a time, to keep the tables small.
/// `far` is an offset that is always out of range.
const Bt = struct {
    base: usize,
    h3: [1 << h3_bits][2]i16,
    prev3: [32768]i16, // chain of equal 3-byte hashes, only kept for exhaustive searches
    h4: [1 << h4_bits]i16,
    child: [2 * 32768]i16,

    const far = -32768;

    fn reset(bt: *Bt) void {
        bt.base = 0;
        bt.each(struct {
            fn f(t: []i16) void {
                @memset(t, far);
            }
        }.f);
    }
    fn each(bt: *Bt, f: fn ([]i16) void) void {
        inline for (.{ std.mem.bytesAsSlice(i16, std.mem.sliceAsBytes(&bt.h3)), &bt.prev3, &bt.h4, &bt.child }) |t| f(t);
    }
    /// Make `base` fit positions from `pos` on.
    fn slide(bt: *Bt, pos: usize) void {
        while (pos >= bt.base + 32768) {
            bt.base += 32768;
            bt.each(slideTable);
        }
    }

    /// Insert `pos`; when `rec`, append its Pareto-optimal matches. Returns the longest length recorded.
    inline fn step(bt: *Bt, d: []const u8, pos: usize, nice_in: usize, depth_in: u32, short: u32, comptime mode: Mode, out: *std.ArrayList(u32), run: *u32) usize {
        const rec = mode != .insert;
        const hint = run.*;
        run.* = 0;
        const max = @min(d.len - pos, 258);
        if (max < 5) return 0;
        const nice = @min(nice_in, max);
        if (pos - bt.base >= 32768) bt.slide(pos);
        const s = d.ptr + pos;
        const w = rd32(s);
        const cur: i32 = @intCast(pos - bt.base);
        const at: usize = @intCast(cur);
        const cutoff = cur - (max_dist + 1); // nodes above this are in range
        var best: usize = 0;

        var slot: [32]u32 = undefined; // per distance symbol: len << 16 | distance - 1
        var held: u32 = 0; // a bit for each
        const e3 = &bt.h3[((w << 8) *% 0x1E35A7BD) >> (32 - h3_bits)];
        if (mode == .slots) {
            bt.prev3[at] = e3[0];
            var c: i32 = e3[0];
            var left = short;
            while (c > cutoff and left > 0) : (left -= 1) {
                const d1: u32 = @intCast(cur - c - 1);
                if ((rd32(s - d1 - 1) ^ w) << 8 == 0) {
                    best = 3;
                    const sym: u5 = @intCast(tb.distSym(d1));
                    slot[sym] = if (held >> sym & 1 == 0) 3 << 16 | d1 else slot[sym];
                    held |= @as(u32, 1) << sym;
                }
                const nx: i32 = bt.prev3[@intCast(c & wmask)];
                if (nx >= c) break;
                c = nx;
            }
        }
        if (mode == .pareto) best = triple(.{ e3[0], e3[1] }, cur, s, w, out);
        if (mode == .insert) bt.prev3[at] = e3[0];
        e3[1] = e3[0];
        e3[0] = @intCast(cur);

        const head = &bt.h4[(w *% 0x9E3779B1) >> (32 - h4_bits)];
        var node: i32 = head.*;
        head.* = @intCast(cur);
        const ch: [*]i16 = &bt.child;
        var lt: *i16 = &ch[2 * at];
        var gt: *i16 = &ch[2 * at + 1];
        var bl: usize = 0;
        var bg: usize = 0;
        var len: usize = 0;
        var depth = depth_in;
        if (mode != .slots and max == 258 and d.len - pos >= 258 + 8) {
            // The same walk as below without unpredictable branches: which way it goes is a coin toss.
            var top = @max(best, 3); // recorded matches must be longer
            const list = out.items.ptr;
            var n = out.items.len;
            while (node > cutoff and depth > 0) {
                depth -= 1;
                const dist: u32 = @intCast(cur - node);
                const p = s - dist;
                const kids = ch + 2 * @as(usize, @intCast(node & wmask));
                const less_kid = kids[0];
                const more_kid = kids[1];
                const x = std.mem.readInt(u64, p[len..][0..8], .big);
                const y = std.mem.readInt(u64, s[len..][0..8], .big);
                var less = x < y;
                if (x != y) {
                    len += @clz(x ^ y) >> 3;
                } else {
                    // In long repeats the previous position already established 257 of these bytes.
                    len = if (dist == hint and p[257] == s[257]) 258 else extend(p, s, len + 8, 258);
                    less = p[len] < s[len];
                }
                // Comparing eight bytes at a time may go past the longest match, which ends the walk.
                if (rec) {
                    list[n] = @as(u32, @intCast(@min(len, 258))) << 16 | (dist - 1);
                    n += @intFromBool(len > top);
                    top = @max(top, len);
                }
                if (len >= nice) {
                    if (len >= 258) run.* = dist;
                    lt.* = less_kid;
                    gt.* = more_kid;
                    out.items.len = n;
                    return if (rec) @min(top, 258) else 0;
                }
                (if (less) lt else gt).* = @intCast(node);
                lt = if (less) &kids[1] else lt;
                gt = if (less) gt else &kids[0];
                node = if (less) more_kid else less_kid;
                bl = if (less) len else bl;
                bg = if (less) bg else len;
                len = @min(bl, bg);
            }
            lt.* = far;
            gt.* = far;
            out.items.len = n;
            return if (top > 3) top else best;
        }
        while (true) {
            if (node <= cutoff or depth == 0) {
                lt.* = far;
                gt.* = far;
                if (mode == .slots) flush(&slot, held, out);
                return best;
            }
            depth -= 1;
            const dist: u32 = @intCast(cur - node);
            const p = s - dist;
            const kids = ch + 2 * @as(usize, @intCast(node & wmask));
            if (p[len] == s[len]) {
                // In long repeats the previous position already established 257 of these bytes.
                len = if (dist == hint and max == 258 and p[257] == s[257]) 258 else extend(p, s, len + 1, max);
                if (mode == .slots) {
                    const sym: u5 = @intCast(tb.distSym(dist - 1));
                    const old = if (held >> sym & 1 == 0) 2 << 16 else slot[sym];
                    slot[sym] = if (len > old >> 16) @as(u32, @intCast(len)) << 16 | (dist - 1) else old;
                    held |= @as(u32, @intFromBool(len > old >> 16)) << sym;
                    best = @max(best, len);
                } else if (rec and len > best and len >= 4) {
                    best = len;
                    out.appendAssumeCapacity(@as(u32, @intCast(len)) << 16 | (dist - 1));
                }
                if (len >= nice) {
                    if (len == 258) run.* = dist;
                    lt.* = kids[0];
                    gt.* = kids[1];
                    if (mode == .slots) flush(&slot, held, out);
                    return best;
                }
            }
            if (p[len] < s[len]) {
                lt.* = @intCast(node);
                lt = &kids[1];
                node = lt.*;
                bl = len;
                len = @min(len, bg);
            } else {
                gt.* = @intCast(node);
                gt = &kids[0];
                node = gt.*;
                bg = len;
                len = @min(len, bl);
            }
        }
    }
};

/// Hash-chain match finder, faster than the tree for shallow searches. One chain links equal 4-byte
/// strings, for the nearest matches; another equal 8-byte strings, for long ones behind many short ones.
/// Positions work as in `Bt`.
const Hc = struct {
    base: usize,
    h3: [1 << h3_bits][2]i16,
    h4: [1 << h4_bits]i16,
    h8: [1 << h8_bits]i16,
    prev4: [32768]i16,
    prev8: [32768]i16,

    const h8_bits = 15;

    fn reset(hc: *Hc) void {
        hc.base = 0;
        inline for (.{ std.mem.bytesAsSlice(i16, std.mem.sliceAsBytes(&hc.h3)), &hc.h4, &hc.h8, &hc.prev4, &hc.prev8 }) |t| @memset(t, Bt.far);
    }

    inline fn step(hc: *Hc, d: []const u8, pos: usize, nice_in: usize, depth_in: u32, _: u32, comptime mode: Mode, out: *std.ArrayList(u32), run: *u32) usize {
        const hint = run.*;
        run.* = 0;
        const max = @min(d.len - pos, 258);
        if (max < 8) return 0;
        if (pos - hc.base >= 32768) {
            while (pos - hc.base >= 32768) hc.base += 32768;
            inline for (.{ std.mem.bytesAsSlice(i16, std.mem.sliceAsBytes(&hc.h3)), &hc.h4, &hc.h8, &hc.prev4, &hc.prev8 }) |t| slideTable(t);
        }
        const s = d.ptr + pos;
        const w8 = std.mem.readInt(u64, s[0..8], .little);
        const w: u32 = @truncate(w8);
        const cur: i32 = @intCast(pos - hc.base);
        const at: usize = @intCast(cur);
        const e3 = &hc.h3[((w << 8) *% 0x1E35A7BD) >> (32 - h3_bits)];
        const e4 = &hc.h4[(w *% 0x9E3779B1) >> (32 - h4_bits)];
        const e8 = &hc.h8[@intCast((w8 *% 0x9E3779B97F4A7C15) >> (64 - h8_bits))];
        const near: [2]i32 = .{ e3[0], e3[1] };
        var c: i32 = e4.*;
        var c8: i32 = e8.*;
        e3.* = .{ @intCast(cur), @intCast(near[0]) };
        e4.* = @intCast(cur);
        e8.* = @intCast(cur);
        hc.prev4[at] = @intCast(c);
        hc.prev8[at] = @intCast(c8);
        if (mode == .insert) return 0;

        const cutoff = cur - (max_dist + 1);
        const nice = @min(nice_in, max);
        // In a long repeat the previous position already established 257 of these bytes.
        if (hint != 0 and max == 258 and (s - hint)[257] == s[257]) {
            run.* = hint;
            out.appendAssumeCapacity(258 << 16 | (hint - 1));
            return 258;
        }
        var best = triple(near, cur, s, w, out);
        var top: usize = 3; // longest so far, but at least what the hash promises
        var tail = w;
        var depth = depth_in;
        while (c > cutoff and depth > 0) : (depth -= 1) {
            const dist: u32 = @intCast(cur - c);
            const p = s - dist;
            // Only longer matches count, so look at their last bytes first.
            if (rd32(p + top - 3) == tail and rd32(p) == w) {
                const len = extend(p, s, 4, max);
                if (len > top) {
                    top = len;
                    best = len;
                    out.appendAssumeCapacity(@as(u32, @intCast(len)) << 16 | (dist - 1));
                    if (len >= nice) {
                        if (len == 258) run.* = dist;
                        return best;
                    }
                    tail = rd32(s + len - 3);
                }
            }
            c = hc.prev4[@intCast(c & wmask)];
        }
        // What the first chain left out: everything before `c`. Followed to its end, it left nothing out.
        if (c <= cutoff) return best;
        depth = depth_in / 2;
        while (c8 > cutoff and depth > 0) : (depth -= 1) {
            const dist: u32 = @intCast(cur - c8);
            const p = s - dist;
            if (rd32(p + top - 3) == tail and rd32(p) == w) {
                const len = extend(p, s, 4, max);
                if (len > top) {
                    top = len;
                    best = len;
                    out.appendAssumeCapacity(@as(u32, @intCast(len)) << 16 | (dist - 1));
                    if (len >= nice) {
                        if (len == 258) run.* = dist;
                        return best;
                    }
                    tail = rd32(s + len - 3);
                }
            }
            c8 = hc.prev8[@intCast(c8 & wmask)];
        }
        return best;
    }
};

fn slideTable(t: []i16) void {
    const V = @Vector(16, i16);
    var i: usize = 0;
    while (i < t.len) : (i += 16) t[i..][0..16].* = @as(V, t[i..][0..16].*) -| @as(V, @splat(32767)) -| @as(V, @splat(1));
}

inline fn flush(slot: *const [32]u32, held: u32, out: *std.ArrayList(u32)) void {
    // Ascending by length; slots already ascend by distance, so equal lengths keep the nearest first.
    const to = out.items.ptr + out.items.len;
    var n: usize = 0;
    var left = held;
    while (left != 0) : (left &= left - 1) {
        const x = slot[@ctz(left)];
        var i = n;
        while (i > 0 and to[i - 1] >> 16 > x >> 16) : (i -= 1) to[i] = to[i - 1];
        to[i] = x;
        n += 1;
    }
    out.items.len += n;
}

/// Symbol statistics for the input up to `end` (from the previous region's end).
pub const Region = struct { end: usize, freq: Freq };

/// Drop the candidates from `n0` on that cannot pay off under `p`, even if prices shift by `slack`:
/// short matches dearer than their literals, and matches that a longer one beats on distance too.
fn thin(out: *std.ArrayList(u32), n0: usize, s: [*]const u8, p: *const Prices, slack: u32) void {
    var keep = n0;
    var lits: u32 = 0;
    var n: usize = 0;
    for (out.items[n0..]) |x| {
        const len = x >> 16;
        if (len <= 12) {
            while (n < len) : (n += 1) lits += p.lit[s[n]];
            if (p.len[len] + p.dist[tb.distSym(x & 0x7fff)] >= lits + slack) continue;
        }
        out.items[keep] = x;
        keep += 1;
    }
    out.items.len = keep;
    if (keep - n0 > 2) {
        var i = keep;
        var low: u32 = std.math.maxInt(u32);
        var top = keep; // kept candidates move to the end, then back
        while (i > n0) {
            i -= 1;
            const x = out.items[i];
            const c = p.dist[tb.distSym(x & 0x7fff)];
            if (low != std.math.maxInt(u32) and c >= low + slack) continue;
            low = @min(low, c);
            top -= 1;
            out.items[top] = x;
        }
        const m = keep - top;
        std.mem.copyForwards(u32, out.items[n0..][0..m], out.items[top..keep]);
        out.items.len = n0 + m;
    }
}

/// Find matches for `d[a..b]`, using the preceding 32 KiB as history. With `slots`, statistics in
/// `hint` (from an optimal parse, or none) weed out useless ones.
pub fn findMatches(gpa: Allocator, d: []const u8, a: usize, b: usize, o: Options, hint: []const Region) !Matches {
    if (o.chain) return find(Hc, gpa, d, a, b, o, hint, .pareto);
    return if (o.slots) find(Bt, gpa, d, a, b, o, hint, .slots) else find(Bt, gpa, d, a, b, o, hint, .pareto);
}

fn find(comptime Finder: type, gpa: Allocator, d: []const u8, a: usize, b: usize, o: Options, hint: []const Region, comptime mode: Mode) !Matches {
    const nice = o.nice;
    const depth = o.depth;
    var hi: usize = 0;
    var prices: Prices = undefined;
    var valid_to: usize = 0; // `prices` hold up to here
    const bt = try gpa.create(Finder);
    defer gpa.destroy(bt);
    bt.reset();
    const base = a -| max_dist;
    const w = d[base..];
    var r: Matches = .{ .start = a };
    errdefer r.deinit(gpa);
    try r.idx.ensureTotalCapacityPrecise(gpa, b - a + 1);
    try r.m.ensureTotalCapacity(gpa, (b - a) * 2 + 1024);
    var run: u32 = 0; // distance of a 258-byte match at the previous position
    for (0..a - base) |p| _ = bt.step(w, p, nice, depth, 0, .insert, &r.m, &run);
    var p = a - base;
    const end = b - base;
    while (p < end) {
        r.idx.appendAssumeCapacity(@intCast(r.m.items.len));
        try r.m.ensureUnusedCapacity(gpa, 260);
        const n0 = r.m.items.len;
        const best = bt.step(w, p, nice, depth, o.short, mode, &r.m, &run);
        if (mode == .slots and r.m.items.len > n0) {
            if (base + p >= valid_to) {
                if (hint.len == 0) {
                    valid_to = @min(base + p + (32 << 10), d.len);
                    prices = .initial(d[base + p .. valid_to]);
                } else {
                    while (hi + 1 < hint.len and hint[hi].end <= base + p) hi += 1;
                    prices = .fromFreq(&hint[hi].freq, 0.5);
                    valid_to = if (hi + 1 < hint.len) hint[hi].end else std.math.maxInt(usize);
                }
            }
            thin(&r.m, n0, w.ptr + p, &prices, o.slack);
        }
        p += 1;
        if (best >= nice and mode == .pareto) {
            // Inside a very long match nothing much better will turn up; just keep the tree current.
            // Exhaustive searches keep every position open so that long matches can start anywhere.
            const stop = @min(p + best - 1, end);
            while (p < stop) : (p += 1) {
                r.idx.appendAssumeCapacity(@intCast(r.m.items.len));
                _ = bt.step(w, p, nice, depth, 0, .insert, &r.m, &run);
            }
        }
    }
    r.idx.appendAssumeCapacity(@intCast(r.m.items.len));
    return r;
}

// ------------------------------------------------------------------------------------------------
// Parsing

/// Cost of the cheapest match starting here. `cost[l]` is the remaining cost after `l` bytes and `ms`
/// ascends in length. One sweep from the longest length down keeps the cheapest distance that reaches it.
inline fn bestMatch(ms: []const u32, p: *const Prices, cost: [*]const u32, room: usize) u32 {
    var r: u32 = std.math.maxInt(u32);
    var dc: u32 = std.math.maxInt(u32);
    var k = ms.len;
    while (k > 0) {
        k -= 1;
        const x = ms[k];
        dc = @min(dc, p.dist[tb.distSym(x & 0x7fff)]);
        var l: usize = @min(x >> 16, room);
        const stop: usize = if (k == 0) 2 else @min(ms[k - 1] >> 16, room);
        // A match may be cut to any shorter length, so vectors may reach below `stop`.
        const V = @Vector(8, u32);
        if (l >= 10 and l > stop + 2) {
            var low: V = @splat(std.math.maxInt(u32));
            while (l > stop and l >= 10) {
                const pl: V = p.len[l - 7 ..][0..8].*;
                const co: V = (cost + l - 7)[0..8].*;
                low = @min(low, pl + co);
                l -= 8;
            }
            r = @min(r, dc +| @reduce(.Min, low));
        }
        while (l > stop and l > 2) : (l -= 1) r = @min(r, dc + p.len[l] + cost[l]);
    }
    return r;
}

/// The longest match with the cost [`bestMatch`] found.
fn matchOfCost(want: u32, ms: []const u32, p: *const Prices, cost: [*]const u32, room: usize) Token {
    var dc: u32 = std.math.maxInt(u32);
    var d1: u32 = 0;
    var k = ms.len;
    while (k > 0) {
        k -= 1;
        const x = ms[k];
        const c = p.dist[tb.distSym(x & 0x7fff)];
        if (c < dc) {
            dc = c;
            d1 = x & 0x7fff;
        }
        var l: usize = @min(x >> 16, room);
        const stop: usize = if (k == 0) 2 else @min(ms[k - 1] >> 16, room);
        while (l > stop and l > 2) : (l -= 1) if (dc + p.len[l] + cost[l] == want) return matchToken(l, d1);
    }
    unreachable;
}

/// Reusable buffers.
pub const Scratch = struct {
    cost: std.ArrayList(u32) = .empty,
    pick: std.ArrayList(Token) = .empty,
    pub fn deinit(s: *Scratch, gpa: Allocator) void {
        s.cost.deinit(gpa);
        s.pick.deinit(gpa);
    }
};

/// Stands for "some match, to be worked out if the parse comes by here".
const lazy: Token = match_flag;

/// Cheapest way to code one position whose matches are all short, `lit` being the literal's cost.
/// Ties go to the literal, then to the longest match.
inline fn bestShort(ms: []const u32, p: *const Prices, cost: [*]const u32, lit: u32, byte: u8) struct { cost: u32, token: Token } {
    // Cost, inverted length and distance in one integer make the comparison branch-free.
    var r: u64 = @as(u64, lit) << 32 | byte;
    var dc: u32 = std.math.maxInt(u32);
    var d1: u32 = 0;
    var k = ms.len;
    var l: usize = ms[k - 1] >> 16;
    while (k > 0) {
        k -= 1;
        const x = ms[k];
        const c = p.dist[tb.distSym(x & 0x7fff)];
        d1 = if (c < dc) x & 0x7fff else d1;
        dc = @min(dc, c);
        const stop: usize = if (k == 0) 2 else ms[k - 1] >> 16;
        while (l > stop) : (l -= 1) r = @min(r, @as(u64, dc + p.len[l] + cost[l]) << 32 | match_flag | @as(u32, @intCast(511 - l)) << 16 | d1);
    }
    const t: u32 = @truncate(r);
    return .{ .cost = @intCast(r >> 32), .token = if (t & match_flag != 0) t ^ (511 << 16) else t };
}

/// Cheapest cost (1/64 bit) of `d[a..b]` under `p`, starting from `tail` at `b`. `s.cost` keeps the table.
pub fn priceRange(gpa: Allocator, d: []const u8, a: usize, b: usize, m: *const Matches, p: *const Prices, s: *Scratch) !u32 {
    const n = b - a;
    try s.cost.resize(gpa, n + 1);
    const cost = s.cost.items;
    cost[n] = 0;
    var i = n;
    var run: usize = 0; // positions from here on that all have a full match at distance `run_d`
    var run_d: u32 = 0;
    while (i > 0) {
        i -= 1;
        const lit = p.lit[d[a + i]] + cost[i + 1];
        const ms = m.at(a + i);
        if (ms.len > 0 and ms[ms.len - 1] >> 16 == 258 and n - i >= 258) {
            const x = ms[ms.len - 1] & 0x7fff;
            run = if (x == run_d) run + 1 else 1;
            run_d = x;
            if (run > 300) {
                // Matches inside a uniform repeat can be reordered freely and an optimal parse of one
                // this long has a full-length match, so it may as well come first.
                cost[i] = @min(lit, p.dist[tb.distSym(x)] + p.len[258] + cost[i + 258]);
                continue;
            }
        } else run = 0;
        const c = if (ms.len == 0) lit else @min(lit, bestMatch(ms, p, cost.ptr + i, n - i));
        cost[i] = c;
    }
    return cost[0];
}

/// Optimal parse of `d[a..b]` under `p`, appended to `out`; symbol counts are added to `f`.
pub fn parse(gpa: Allocator, d: []const u8, a: usize, b: usize, m: *const Matches, p: *const Prices, s: *Scratch, out: *std.ArrayList(Token), f: *Freq) !void {
    const n = b - a;
    try s.cost.resize(gpa, n + 1);
    try s.pick.resize(gpa, n);
    const cost = s.cost.items;
    const pick = s.pick.items;
    cost[n] = 0;
    var i = n;
    var run: usize = 0; // as in `priceRange`
    var run_d: u32 = 0;
    while (i > 0) {
        i -= 1;
        const x = d[a + i];
        const lit = p.lit[x] + cost[i + 1];
        const ms = m.at(a + i);
        if (ms.len == 0) {
            cost[i] = lit;
            pick[i] = x;
            run = 0;
            continue;
        }
        const top = ms[ms.len - 1];
        if (top >> 16 <= 12 and n - i >= 12) {
            const r = bestShort(ms, p, cost.ptr + i, lit, x);
            cost[i] = r.cost;
            pick[i] = r.token;
            run = 0;
            continue;
        }
        if (top >> 16 == 258 and n - i >= 258) {
            const d1 = top & 0x7fff;
            run = if (d1 == run_d) run + 1 else 1;
            run_d = d1;
            if (run > 300) {
                const c = p.dist[tb.distSym(d1)] + p.len[258] + cost[i + 258];
                cost[i] = @min(lit, c);
                pick[i] = if (c < lit) matchToken(258, d1) else x;
                continue;
            }
        } else run = 0;
        const c = bestMatch(ms, p, cost.ptr + i, n - i);
        cost[i] = @min(lit, c);
        pick[i] = if (c <= lit) lazy else x;
    }
    try out.ensureUnusedCapacity(gpa, n);
    while (i < n) {
        var t = pick[i];
        if (t == lazy) t = matchOfCost(cost[i], m.at(a + i), p, cost.ptr + i, n - i);
        f.add(t);
        out.appendAssumeCapacity(t);
        i += tokenLen(t);
    }
}

// ------------------------------------------------------------------------------------------------
// Block headers

pub const Header = struct {
    lens: [nsym]u8,
    syms: [nsym][2]u8 = undefined, // code-length symbol, extra value
    nsyms: usize = 0,
    cl: [19]u8 = @splat(0),
    hlit: usize,
    hdist: usize,
    hclen: usize = 0,
    bits: u64 = std.math.maxInt(u64),
};

fn used(l: []const u8, min: usize) usize {
    var n = l.len;
    while (n > min and l[n - 1] == 0) n -= 1;
    return n;
}

/// Optimal run-length coding of the code lengths: DP under iterated code-length prices.
fn header(lens: *const [nsym]u8, effort: u32) Header {
    const hlit = used(lens[0..nlit], 257);
    const hdist = used(lens[nlit..], 1);
    var buf: [nsym]u8 = undefined;
    @memcpy(buf[0..hlit], lens[0..hlit]);
    @memcpy(buf[hlit..][0..hdist], lens[nlit..][0..hdist]);
    const v = buf[0 .. hlit + hdist];
    const n = v.len;
    var run: [nsym]u32 = undefined; // equal-value run starting here
    run[n - 1] = 1;
    var i = n - 1;
    while (i > 0) {
        i -= 1;
        run[i] = if (v[i] == v[i + 1]) run[i + 1] + 1 else 1;
    }
    var price: [19]u32 = @splat(4);
    price[0] = 3;
    price[18] = 3;
    var best: Header = .{ .lens = lens.*, .hlit = hlit, .hdist = hdist };
    for (0..@max(effort, 1)) |_| {
        var cost: [nsym + 1]u32 = undefined;
        var ch: [nsym][2]u8 = undefined; // symbol, run length
        cost[n] = 0;
        i = n;
        while (i > 0) {
            i -= 1;
            var c = price[v[i]] + cost[i + 1];
            var k: [2]u8 = .{ v[i], 1 };
            const r = run[i];
            if (v[i] == 0) {
                var l: usize = 3;
                while (l <= @min(r, 138)) : (l += 1) {
                    const sy: u8 = if (l <= 10) 17 else 18;
                    const x = price[sy] + tb.cl_extra[sy] + cost[i + l];
                    if (x < c) {
                        c = x;
                        k = .{ sy, @intCast(l) };
                    }
                }
            }
            if (i > 0 and v[i] == v[i - 1]) {
                var l: usize = 3;
                while (l <= @min(r, 6)) : (l += 1) {
                    const x = price[16] + 2 + cost[i + l];
                    if (x < c) {
                        c = x;
                        k = .{ 16, @intCast(l) };
                    }
                }
            }
            cost[i] = c;
            ch[i] = k;
        }
        var h: Header = .{ .lens = lens.*, .hlit = hlit, .hdist = hdist };
        var f: [19]u32 = @splat(0);
        i = 0;
        while (i < n) {
            const s, const l = ch[i];
            h.syms[h.nsyms] = .{ s, switch (s) {
                16, 17 => l - 3,
                18 => l - 11,
                else => 0,
            } };
            h.nsyms += 1;
            f[s] += 1;
            i += l;
        }
        // A one-symbol code-length code is not accepted by every decoder; keep two.
        var kinds: u32 = 0;
        for (f) |x| kinds += @intFromBool(x > 0);
        if (kinds < 2) f[if (f[0] > 0) 1 else 0] = 1;
        huff.codeLengths(&f, 7, &h.cl);
        h.hclen = 19;
        while (h.hclen > 4 and h.cl[tb.cl_order[h.hclen - 1]] == 0) h.hclen -= 1;
        h.bits = 14 + 3 * h.hclen;
        for (h.syms[0..h.nsyms]) |s| h.bits += h.cl[s[0]] + tb.cl_extra[s[0]];
        if (h.bits >= best.bits) break;
        const mx = std.mem.max(u8, &h.cl);
        for (&price, h.cl) |*p, l| p.* = if (l == 0) mx + 1 else l;
        best = h;
    }
    return best;
}

/// Flatten counts so that equal code lengths form runs (after zopfli's `OptimizeHuffmanForRle`).
fn smooth(all: []u32) void {
    var n = all.len;
    while (n > 0 and all[n - 1] == 0) n -= 1;
    if (n == 0) return;
    const c = all[0..n];
    var keep: [nsym + 1]bool = @splat(false);
    var i: usize = 0;
    while (i < n) {
        var j = i;
        while (j < n and c[j] == c[i]) j += 1;
        if (j - i >= @as(usize, if (c[i] == 0) 5 else 7)) @memset(keep[i..j], true);
        i = j;
    }
    var stride: usize = 0;
    var sum: usize = 0;
    var limit: u32 = c[0];
    for (0..n + 1) |k| {
        if (k == n or keep[k] or @max(c[k], limit) - @min(c[k], limit) >= 4) {
            if (stride >= 4 or (stride >= 3 and sum == 0)) {
                const avg = if (sum == 0) 0 else @max((sum + stride / 2) / stride, 1);
                @memset(c[k - stride .. k], @intCast(avg));
            }
            stride = 0;
            sum = 0;
            limit = if (k + 4 < n) @intCast((@as(u64, c[k]) + c[k + 1] + c[k + 2] + c[k + 3] + 2) / 4) else if (k < n) c[k] else 0;
        }
        stride += 1;
        if (k < n) sum += c[k];
    }
}

fn lensFor(f: *const Freq) [nsym]u8 {
    var l: [nsym]u8 = undefined;
    var g = f.c;
    // Always emit a complete literal code (at least two symbols).
    var kinds: u32 = 0;
    for (g[0..nlit]) |x| kinds += @intFromBool(x > 0);
    if (kinds < 2) g[if (g[0] > 0) 1 else 0] += 1;
    huff.codeLengths(g[0..nlit], 15, l[0..nlit]);
    huff.codeLengths(g[nlit..], 15, l[nlit..]);
    return l;
}

fn bodyBits(f: *const Freq, l: *const [nsym]u8) u64 {
    var b = f.extraBits();
    for (f.c, l) |c, x| b += @as(u64, c) * x;
    return b;
}

const fixed_lens: [nsym]u8 = blk: {
    var l: [nsym]u8 = @splat(8);
    @memset(l[144..256], 9);
    @memset(l[256..280], 7);
    @memset(l[nlit..], 5);
    break :blk l;
};

/// Best code for a block with these counts (end-of-block excluded) and its exact size.
pub const Code = struct {
    fixed: bool,
    h: Header,
    bits: u64,

    pub fn best(freq: *const Freq, effort: u32) Code {
        var f = freq.*;
        f.c[256] = 1;
        const l = lensFor(&f);
        var r: Code = .{ .fixed = false, .h = header(&l, if (effort == 0) 1 else 3), .bits = 0 };
        r.bits = 3 + r.h.bits + bodyBits(&f, &l);
        if (effort > 0) {
            var g = f;
            smooth(g.c[0..nlit]);
            smooth(g.c[nlit..]);
            g.c[256] = @max(g.c[256], 1);
            // Smoothing never zeroes a used symbol: averages of non-zero sums are at least one.
            const l2 = lensFor(&g);
            const h2 = header(&l2, 3);
            const b2 = 3 + h2.bits + bodyBits(&f, &l2);
            if (b2 < r.bits) r = .{ .fixed = false, .h = h2, .bits = b2 };
        }
        const fx = 3 + bodyBits(&f, &fixed_lens);
        if (fx <= r.bits) {
            r.fixed = true;
            r.h.lens = fixed_lens;
            r.bits = fx;
        }
        return r;
    }
};

// ------------------------------------------------------------------------------------------------
// Block splitting

const F8 = @Vector(8, f32);

inline fn xlog2x(n: @Vector(8, u32)) F8 {
    @setFloatMode(.optimized);
    const x: F8 = @floatFromInt(n);
    const b: @Vector(8, u32) = @bitCast(x + @as(F8, @splat(1e-9)));
    const e: @Vector(8, i32) = @bitCast((b >> @splat(23)) -% @as(@Vector(8, u32), @splat(127)));
    const m: F8 = @bitCast((b & @as(@Vector(8, u32), @splat(0x7fffff))) | @as(@Vector(8, u32), @splat(0x3f800000)));
    // Quartic fit of log2 on [1, 2).
    var l = @as(F8, @splat(-0.08001090)) * m + @as(F8, @splat(0.63825681));
    l = l * m + @as(F8, @splat(-2.11185581));
    l = l * m + @as(F8, @splat(4.06793322));
    l = l * m + @as(F8, @splat(-2.51432332));
    return x * (@as(F8, @floatFromInt(e)) + l);
}

/// Approximate size in bits of a dynamic block with the given counts.
pub fn estimate(f: *const [nsym]u32) f32 {
    @setFloatMode(.optimized);
    const U8 = @Vector(8, u32);
    var pad: [40]u32 = @splat(0);
    pad[0..6].* = f[nlit - 6 .. nlit].*;
    pad[8..38].* = f[nlit..].*;
    var acc_l: F8 = @splat(0);
    var acc_d: F8 = @splat(0);
    var used_l: U8 = @splat(0);
    var tot_l: U8 = @splat(0);
    var i: usize = 0;
    while (i < nlit - 6 + 8) : (i += 8) {
        const v: U8 = if (i < nlit - 6) f[i..][0..8].* else pad[0..8].*;
        acc_l += xlog2x(v);
        used_l += @select(u32, v != @as(U8, @splat(0)), @as(U8, @splat(1)), @as(U8, @splat(0)));
        tot_l += v;
    }
    var used_d: U8 = @splat(0);
    var tot_d: U8 = @splat(0);
    i = 8;
    while (i < 40) : (i += 8) {
        const v: U8 = pad[i..][0..8].*;
        acc_d += xlog2x(v);
        used_d += @select(u32, v != @as(U8, @splat(0)), @as(U8, @splat(1)), @as(U8, @splat(0)));
        tot_d += v;
    }
    const nl: f32 = @floatFromInt(@reduce(.Add, tot_l));
    const nd: f32 = @floatFromInt(@reduce(.Add, tot_d));
    const totals = xlog2x(.{ @reduce(.Add, tot_l), @reduce(.Add, tot_d), 0, 0, 0, 0, 0, 0 });
    const n_used: f32 = @floatFromInt(@reduce(.Add, used_l) + @reduce(.Add, used_d));
    // Every coded symbol takes at least one bit. The constants fit header sizes and Huffman loss of real blocks.
    return @max(totals[0] - @reduce(.Add, acc_l), nl) + @max(totals[1] - @reduce(.Add, acc_d), nd) +
        220 + @min(5 * n_used, 230 + 0.7 * n_used);
}

/// Choose block boundaries as token indices (excluding 0, including `tokens.len`): exact DP over
/// `chunk`-token pieces with at most `span` pieces per block.
pub fn split(gpa: Allocator, tokens: []const Token, chunk: usize, span: usize) ![]usize {
    const n = @max(std.math.divCeil(usize, tokens.len, chunk) catch unreachable, 1);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const hs = try a.alloc(Freq, n);
    const costs = try a.alloc(f32, n * span);
    const Ctx = struct { tokens: []const Token, chunk: usize, span: usize, hs: []Freq, costs: []f32 };
    const ctx: Ctx = .{ .tokens = tokens, .chunk = chunk, .span = span, .hs = hs, .costs = costs };
    for (hs, 0..) |*h, i| h.* = .of(tokens[i * chunk .. @min((i + 1) * chunk, tokens.len)]);
    if (n > 1) try par.each(std.math.divCeil(usize, n, 8) catch unreachable, ctx, struct {
        fn f(c: Ctx, g: usize) anyerror!void {
            for (g * 8..@min((g + 1) * 8, c.hs.len)) |i| {
                var acc: Freq = .{};
                for (c.hs[i..@min(i + c.span, c.hs.len)], c.costs[i * c.span ..][0..@min(c.span, c.hs.len - i)]) |*h, *o| {
                    acc.merge(h);
                    o.* = estimate(&acc.c);
                }
            }
        }
    }.f) else costs[0] = 0;
    const best = try a.alloc(f64, n + 1);
    const from = try a.alloc(usize, n + 1);
    @memset(best, std.math.inf(f64));
    best[0] = 0;
    for (0..n) |i| for (costs[i * span ..][0..@min(span, n - i)], i + 1..) |c, j| {
        const v = best[i] + c;
        if (v < best[j]) {
            best[j] = v;
            from[j] = i;
        }
    };
    var out: std.ArrayList(usize) = .empty;
    var j = n;
    while (j > 0) : (j = from[j]) try out.append(gpa, @min(j * chunk, tokens.len));
    std.mem.reverse(usize, out.items);
    try mergeBlocks(a, tokens, &out);
    return out.toOwnedSlice(gpa);
}

/// Join neighbouring blocks while that makes the exactly coded result smaller.
fn mergeBlocks(a: Allocator, tokens: []const Token, cuts: *std.ArrayList(usize)) !void {
    const Part = struct { f: Freq, bits: u64, gain: i64 = 0, joint: u64 = 0 };
    const parts = try a.alloc(Part, cuts.items.len);
    var t0: usize = 0;
    for (parts, cuts.items) |*p, c| {
        p.* = .{ .f = .of(tokens[t0..c]), .bits = 0 };
        t0 = c;
    }
    try par.each(parts.len, parts, struct {
        fn f(ps: []Part, i: usize) anyerror!void {
            ps[i].bits = Code.best(&ps[i].f, 0).bits;
        }
    }.f);
    const joint = struct {
        fn f(ps: []Part, i: usize) anyerror!void {
            var m = ps[i].f;
            m.merge(&ps[i + 1].f);
            ps[i].joint = Code.best(&m, 0).bits;
            ps[i].gain = @as(i64, @intCast(ps[i].bits + ps[i + 1].bits)) - @as(i64, @intCast(ps[i].joint));
        }
    }.f;
    try par.each(parts.len - 1, parts, joint);
    var n = parts.len;
    while (n > 1) {
        var b: usize = 0;
        for (parts[0 .. n - 1], 0..) |*p, i| if (p.gain > parts[b].gain) {
            b = i;
        };
        if (parts[b].gain <= 0) break;
        parts[b].f.merge(&parts[b + 1].f);
        parts[b].bits = parts[b].joint;
        std.mem.copyForwards(Part, parts[b + 1 .. n - 1], parts[b + 2 .. n]);
        _ = cuts.orderedRemove(b);
        n -= 1;
        if (b + 1 < n) try joint(parts, b);
        if (b > 0) try joint(parts, b - 1);
    }
}

// ------------------------------------------------------------------------------------------------
// Emission

/// A finished block covering `start..end` of the input.
pub const Block = struct {
    start: usize,
    end: usize,
    tokens: []Token,
    freq: Freq,
    code: Code,

    pub fn bits(b: *const Block) u64 {
        return @min(b.code.bits, storedBits(b.end - b.start));
    }
};

pub const Blocks = struct {
    items: []Block,
    pub fn deinit(b: *Blocks, gpa: Allocator) void {
        for (b.items) |x| gpa.free(x.tokens);
        gpa.free(b.items);
        b.items = &.{};
    }
    pub fn bits(b: *const Blocks) u64 {
        var s: u64 = 0;
        for (b.items) |*x| s += x.bits();
        return s;
    }
};

fn storedBits(n: usize) u64 {
    // Alignment costs at most 7 bits; charge it.
    return @as(u64, n) * 8 + @as(u64, @max((n + 65534) / 65535, 1)) * 42;
}

/// Whether [`writeBlock`] will put the bytes there as they are.
pub fn isStored(b: *const Block) bool {
    return storedBits(b.end - b.start) <= b.code.bits;
}

/// An empty block, which ends on a whole byte. Needs capacity for 5 bytes.
pub fn putEmpty(w: *BitWriter) void {
    w.put(0, 3);
    w.alignByte();
    w.put(0xffff0000, 32);
}

/// Append one block to `w`. Without tokens, all its bytes are literals.
pub fn writeBlock(gpa: Allocator, d: []const u8, b: *const Block, last: bool, w: *BitWriter) !void {
    try w.out.ensureUnusedCapacity(gpa, @intCast(b.bits() / 8 + 64));
    if (isStored(b)) {
        var rest = d[b.start..b.end];
        while (true) {
            const c = rest[0..@min(rest.len, 65535)];
            rest = rest[c.len..];
            w.put(@intFromBool(last and rest.len == 0), 3);
            w.alignByte();
            w.put(c.len, 16);
            w.put(~c.len & 0xffff, 16);
            w.alignByte();
            w.out.appendSliceAssumeCapacity(c);
            if (rest.len == 0) return;
        }
    }
    const h = &b.code.h;
    w.put(@intFromBool(last), 1);
    if (b.code.fixed) w.put(1, 2) else {
        w.put(2, 2);
        w.put(h.hlit - 257, 5);
        w.put(h.hdist - 1, 5);
        w.put(h.hclen - 4, 4);
        for (tb.cl_order[0..h.hclen]) |s| w.put(h.cl[s], 3);
        var cc: [19]u16 = undefined;
        huff.assignCodes(&h.cl, &cc);
        for (h.syms[0..h.nsyms]) |s| {
            w.put(cc[s[0]], h.cl[s[0]]);
            w.put(s[1], tb.cl_extra[s[0]]);
        }
    }
    const l = &h.lens;
    // The fixed code has two reserved symbols (286, 287) that take part in code assignment.
    var full: [288]u8 = @splat(if (b.code.fixed) 8 else 0);
    full[0..nlit].* = l[0..nlit].*;
    var lit: [288]u16 = undefined;
    huff.assignCodes(&full, &lit);
    var dc: [30]u16 = undefined;
    huff.assignCodes(l[nlit..], &dc);
    var lt: [259][2]u32 = undefined; // length codes with their extra bits folded in
    for (3..259) |i| {
        const s: usize = tb.len_sym[i];
        const n = l[257 + s];
        lt[i] = .{ lit[257 + s] | @as(u32, @intCast(i - tb.len_base[s])) << @intCast(n), @as(u32, n) + tb.len_extra[s] };
    }
    // The pointers in `w` would be reloaded after every write.
    var q = w.*;
    if (b.tokens.len == 0) {
        // Three literals have at most 45 bits.
        var codes: [256]u32 = undefined;
        for (&codes, lit[0..256], l[0..256]) |*c, x, n| c.* = @as(u32, x) << 8 | n;
        const s = d[b.start..b.end];
        var i: usize = 0;
        while (i + 3 <= s.len) : (i += 3) {
            const x = codes[s[i]];
            const y = codes[s[i + 1]];
            const z = codes[s[i + 2]];
            const nx = x & 255;
            const ny = nx + (y & 255);
            q.put(x >> 8 | @as(u64, y >> 8) << @intCast(nx) | @as(u64, z >> 8) << @intCast(ny), ny + (z & 255));
        }
        for (s[i..]) |x| q.put(lit[x], l[x]);
    } else for (b.tokens) |t| {
        if (t & match_flag != 0) {
            // At most 20 bits for the length, 28 for the distance.
            const v = lt[t >> 16 & 511];
            const d1 = t & 0x7fff;
            const s = tb.distSym(d1);
            const n = l[nlit + s];
            q.put(v[0] | (dc[s] | @as(u64, d1 + 1 - tb.dist_base[s]) << @intCast(n)) << @intCast(v[1]), v[1] + n + tb.dist_extra[s]);
        } else q.put(lit[t], l[t]);
    }
    w.* = q;
    w.put(lit[256], l[256]);
}

/// Serialise blocks as a zlib stream.
pub fn emit(gpa: Allocator, d: []const u8, all: []const Block) ![]u8 {
    return emitMarked(gpa, d, all, null);
}

/// A place in a zlib stream where decoding could start, given what comes before.
pub const Mark = struct {
    /// Position in the stream, in bits, and in the decoded data.
    bit: usize,
    at: usize,
    /// The decoded data in front, as far as matches from here on may refer to it.
    history: []u8 = &.{},
};

pub const Marks = struct {
    list: std.ArrayList(Mark) = .empty,

    pub fn add(m: *Marks, gpa: Allocator, bit: usize, at: usize, history: []const u8) !void {
        try m.list.ensureUnusedCapacity(gpa, 1);
        m.list.appendAssumeCapacity(.{ .bit = bit, .at = at, .history = try gpa.dupe(u8, history) });
    }
    pub fn deinit(m: *Marks, gpa: Allocator) void {
        for (m.list.items) |*x| gpa.free(x.history);
        m.list.deinit(gpa);
    }
};

/// Like [`emit`], and adds marks at fairly even distances to `marks`.
pub fn emitMarked(gpa: Allocator, d: []const u8, all: []const Block, marks: ?*Marks) ![]u8 {
    var next: usize = 0; // where the next mark is due
    const apart = @max(d.len / 32, 64 << 10);
    // Adjacent stored blocks share one header.
    const merged = try gpa.dupe(Block, all);
    defer gpa.free(merged);
    var nb: usize = 0;
    for (all) |b| {
        if (nb > 0 and isStored(&merged[nb - 1]) and isStored(&b)) {
            merged[nb - 1].end = b.end;
            merged[nb - 1].code.bits = std.math.maxInt(u64);
        } else {
            merged[nb] = b;
            nb += 1;
        }
    }
    const blocks = merged[0..nb];
    var w: BitWriter = .{};
    errdefer w.deinit(gpa);
    var total: u64 = 0;
    var stored = false;
    for (blocks) |*b| {
        total += b.bits();
        stored = stored or isStored(b);
    }
    try w.out.ensureTotalCapacity(gpa, @intCast(total / 8 + 64 * (blocks.len + 1)));
    w.put(0xDA78, 16); // 32K window, "best compression" hint
    if (blocks.len > 1 and total > 1 << 21 and !stored) {
        const parts = try gpa.alloc(BitWriter, blocks.len);
        defer gpa.free(parts);
        @memset(parts, .{});
        defer for (parts) |*p| p.deinit(gpa);
        const Ctx = struct { gpa: Allocator, d: []const u8, b: []const Block, w: []BitWriter };
        try par.each(blocks.len, Ctx{ .gpa = gpa, .d = d, .b = blocks, .w = parts }, struct {
            fn f(c: Ctx, i: usize) anyerror!void {
                try writeBlock(c.gpa, c.d, &c.b[i], i + 1 == c.b.len, &c.w[i]);
            }
        }.f);
        for (parts, blocks) |*p, *b| {
            try w.out.ensureUnusedCapacity(gpa, p.out.items.len + 16);
            try mark(gpa, marks, &w, d, b.start, &next, apart);
            w.append(p);
        }
    } else for (blocks, 0..) |*b, i| {
        try mark(gpa, marks, &w, d, b.start, &next, apart);
        try writeBlock(gpa, d, b, i + 1 == blocks.len, &w);
    }
    try w.out.ensureUnusedCapacity(gpa, 16);
    w.alignByte();
    std.mem.writeInt(u32, w.out.addManyAsArrayAssumeCapacity(4), checksum.adler32(d), .big);
    return w.out.toOwnedSlice(gpa);
}

fn mark(gpa: Allocator, marks: ?*Marks, w: *const BitWriter, d: []const u8, at: usize, next: *usize, apart: usize) !void {
    const m = marks orelse return;
    if (at < next.*) return;
    try m.add(gpa, w.pos(), at, d[at -| max_dist..at]);
    next.* = at + apart;
}

// ------------------------------------------------------------------------------------------------
// Optimal encoder

pub const Options = struct {
    nice: usize = 258,
    depth: u32 = 100,
    /// Offer the parser the longest match of every distance symbol, not just the nearest per length.
    slots: bool = false,
    /// With `slots`: how many three-byte matches to look at.
    short: u32 = 8,
    /// Search hash chains instead of trees; not together with `slots`.
    chain: bool = false,
    /// Parse/price iterations per block and round.
    iters: u32 = 5,
    /// Re-split rounds.
    rounds: u32 = 2,
    /// Parses of each window before the first split, when statistics are at hand.
    first: u32 = 2,
    /// With `slots`: how far prices may drift (1/64 bit) before a match dropped early could have mattered.
    slack: u32 = 4 * one,
};

/// Match caches for a whole buffer, in independent segments (their borders do not constrain blocks).
pub const Cache = struct {
    seg: usize,
    ms: []Matches,

    /// A cache whose segments are still to be searched.
    fn empty(gpa: Allocator, d: []const u8, o: Options) !Cache {
        // Independent of the thread count, so that results are the same everywhere.
        // Chains warm up on the preceding window cheaply, so they can afford smaller segments.
        const parts: usize = if (o.chain) 32 else 16;
        const seg = std.math.clamp(d.len / parts + 1, 128 << 10, 1 << 20);
        const ms = try gpa.alloc(Matches, @max((d.len + seg - 1) / seg, 1));
        @memset(ms, .{});
        return .{ .seg = seg, .ms = ms };
    }
    pub fn deinit(c: *Cache, gpa: Allocator) void {
        for (c.ms) |*m| m.deinit(gpa);
        gpa.free(c.ms);
    }
    /// Parse `d[a..b]`, which may straddle segments.
    fn parseRange(c: *const Cache, gpa: Allocator, d: []const u8, a: usize, b: usize, p: *const Prices, s: *Scratch, out: *std.ArrayList(Token)) !Freq {
        var f: Freq = .{};
        const k0 = a / c.seg;
        const n = (b - 1) / c.seg + 1 - k0;
        if (n == 1) {
            try parse(gpa, d, a, b, &c.ms[k0], p, s, out, &f);
            return f;
        }
        const Piece = struct { f: Freq = .{}, tokens: std.ArrayList(Token) = .empty };
        const pieces = try gpa.alloc(Piece, n);
        defer gpa.free(pieces);
        @memset(pieces, .{});
        defer for (pieces) |*x| x.tokens.deinit(gpa);
        const Ctx = struct { c: *const Cache, gpa: Allocator, d: []const u8, a: usize, b: usize, k0: usize, p: *const Prices, out: []Piece };
        try par.each(n, Ctx{ .c = c, .gpa = gpa, .d = d, .a = a, .b = b, .k0 = k0, .p = p, .out = pieces }, struct {
            fn piece(x: Ctx, i: usize) anyerror!void {
                const k = x.k0 + i;
                var own: Scratch = .{};
                defer own.deinit(x.gpa);
                try parse(x.gpa, x.d, @max(x.a, k * x.c.seg), @min(x.b, (k + 1) * x.c.seg), &x.c.ms[k], x.p, &own, &x.out[i].tokens, &x.out[i].f);
            }
        }.piece);
        for (pieces) |*x| {
            f.merge(&x.f);
            try out.appendSlice(gpa, x.tokens.items);
        }
        return f;
    }
};

/// Optimise one block: alternate pricing and parsing, keep the smallest exact result.
fn refine(gpa: Allocator, d: []const u8, c: *const Cache, a: usize, b: usize, seed: *const Freq, iters: u32) !Block {
    var s: Scratch = .{};
    defer s.deinit(gpa);
    var best: ?Block = null;
    errdefer if (best) |x| gpa.free(x.tokens);
    var prices: Prices = .fromFreq(seed, 0.5);
    var stale: u32 = 0;
    for (0..iters) |it| {
        var tokens: std.ArrayList(Token) = .empty;
        defer tokens.deinit(gpa);
        try tokens.ensureTotalCapacity(gpa, (b - a) / 3 + 16);
        const f = try c.parseRange(gpa, d, a, b, &prices, &s, &tokens);
        const code: Code = .best(&f, 1);
        // Entropy prices explore; the finished code's exact lengths polish.
        prices = if (it % 3 == 2) .fromLens(&code.h.lens) else .fromFreq(&f, 0.4);
        if (best == null or code.bits < best.?.code.bits) {
            const gain = if (best) |x| x.code.bits - code.bits else code.bits;
            const own = try tokens.toOwnedSlice(gpa);
            if (best) |x| gpa.free(x.tokens);
            best = .{ .start = a, .end = b, .tokens = own, .freq = f, .code = code };
            stale = if (gain > code.bits >> 13) 0 else stale + 1;
        } else stale += 1;
        if (stale >= 3) break;
    }
    return best.?;
}

/// Encode `d` with optimal parsing; [`emit`] serialises the result.
pub fn optimize(gpa: Allocator, d: []const u8, o: Options, hint: []const Region) !Blocks {
    var cache: Cache = try .empty(gpa, d, o);
    defer cache.deinit(gpa);
    var tokens: std.ArrayList(Token) = .empty;
    defer tokens.deinit(gpa);
    try firstParse(gpa, d, &cache, o, hint, &tokens);
    return polish(gpa, d, &cache, o, &tokens);
}

/// Split into blocks and optimise each, starting from the parse in `tokens`.
fn polish(gpa: Allocator, d: []const u8, cache: *const Cache, o: Options, tokens: *std.ArrayList(Token)) !Blocks {
    var best: Blocks = .{ .items = &.{} };
    errdefer best.deinit(gpa);
    var best_bits: u64 = std.math.maxInt(u64);
    for (0..@max(o.rounds, 1)) |_| {
        const chunk = std.math.clamp(tokens.items.len / 400, 256, 4096);
        const cuts = try split(gpa, tokens.items, chunk, 128);
        defer gpa.free(cuts);
        const Job = struct { a: usize, b: usize, f: Freq, tokens: []const Token };
        const jobs = try gpa.alloc(Job, cuts.len);
        defer gpa.free(jobs);
        var t0: usize = 0;
        var pos: usize = 0;
        for (jobs, cuts) |*j, c| {
            const start = pos;
            var f: Freq = .{};
            for (tokens.items[t0..c]) |t| {
                f.add(t);
                pos += tokenLen(t);
            }
            j.* = .{ .a = start, .b = pos, .f = f, .tokens = tokens.items[t0..c] };
            t0 = c;
        }
        var next: Blocks = .{ .items = try gpa.alloc(Block, jobs.len) };
        for (next.items) |*b| b.tokens = &.{};
        errdefer next.deinit(gpa);
        // Largest first keeps the threads evenly busy to the end.
        const order = try gpa.alloc(usize, jobs.len);
        defer gpa.free(order);
        for (order, 0..) |*x, i| x.* = i;
        std.sort.block(usize, order, @as([]const Job, jobs), struct {
            fn before(js: []const Job, x: usize, y: usize) bool {
                return js[x].b - js[x].a > js[y].b - js[y].a;
            }
        }.before);
        const Ctx = struct { gpa: Allocator, d: []const u8, c: *const Cache, jobs: []Job, order: []const usize, out: []Block, old: []const Block, iters: u32 };
        try par.each(jobs.len, Ctx{ .gpa = gpa, .d = d, .c = cache, .jobs = jobs, .order = order, .out = next.items, .old = best.items, .iters = o.iters }, struct {
            fn f(c: Ctx, nth: usize) anyerror!void {
                const i = c.order[nth];
                const j = &c.jobs[i];
                // A block that survived the re-split unchanged has already converged.
                for (c.old) |*b| if (b.start == j.a and b.end == j.b) {
                    c.out[i] = b.*;
                    c.out[i].tokens = &.{};
                    c.out[i].tokens = try c.gpa.dupe(Token, b.tokens);
                    return;
                };
                c.out[i] = try refine(c.gpa, c.d, c.c, j.a, j.b, &j.f, c.iters);
            }
        }.f);
        const bits = next.bits();
        if (bits >= best_bits) {
            next.deinit(gpa);
            break;
        }
        best.deinit(gpa);
        best = next;
        best_bits = bits;
        tokens.clearRetainingCapacity();
        for (best.items) |b| try tokens.appendSlice(gpa, b.tokens);
    }
    return best;
}

/// First parse in windows small enough for the statistics to be local. Windows of one cache segment
/// run in sequence, each priced by its predecessor's result. Each segment is searched for matches
/// right before.
fn firstParse(gpa: Allocator, d: []const u8, cache: *Cache, o: Options, hint: []const Region, tokens: *std.ArrayList(Token)) !void {
    const parts = try gpa.alloc(std.ArrayList(Token), cache.ms.len);
    defer gpa.free(parts);
    @memset(parts, .empty);
    defer for (parts) |*p| p.deinit(gpa);
    const Ctx = struct { gpa: Allocator, d: []const u8, c: *Cache, o: Options, hint: []const Region, out: []std.ArrayList(Token) };
    try par.each(parts.len, Ctx{ .gpa = gpa, .d = d, .c = cache, .o = o, .hint = hint, .out = parts }, struct {
        fn f(c: Ctx, i: usize) anyerror!void {
            const win = 64 << 10;
            var a = i * c.c.seg;
            const end = @min(a + c.c.seg, c.d.len);
            c.c.ms[i] = try findMatches(c.gpa, c.d, a, end, c.o, c.hint);
            var s: Scratch = .{};
            defer s.deinit(c.gpa);
            const out = &c.out[i];
            var p: Prices = undefined;
            var fresh = true;
            while (a < end) {
                const b = @min(a + win, end);
                if (c.hint.len > 0) {
                    const mid = a + (b - a) / 2;
                    p = for (c.hint) |*h| {
                        if (h.end > mid) break .fromFreq(&h.freq, 0.5);
                    } else .fromFreq(&c.hint[c.hint.len - 1].freq, 0.5);
                } else if (fresh) p = .initial(c.d[a..b]);
                const n0 = out.items.len;
                if (fresh and c.hint.len == 0 and c.o.first == 1) {
                    // Generic prices are only good enough to get better ones from a sample.
                    const fr = try c.c.parseRange(c.gpa, c.d, a, @min(a + (16 << 10), b), &p, &s, out);
                    p = .fromFreq(&fr, 0.5);
                }
                for (0..c.o.first) |_| {
                    out.items.len = n0;
                    const fr = try c.c.parseRange(c.gpa, c.d, a, b, &p, &s, out);
                    p = .fromFreq(&fr, 0.5);
                }
                fresh = false;
                a = b;
            }
        }
    }.f);
    var n: usize = 0;
    for (parts) |p| n += p.items.len;
    try tokens.ensureTotalCapacity(gpa, n);
    for (parts) |p| tokens.appendSliceAssumeCapacity(p.items);
}

fn roundTrip(d: []const u8, o: Options) !usize {
    const gpa = std.testing.allocator;
    const inflate = @import("inflate.zig");
    var b = try optimize(gpa, d, o, &.{});
    defer b.deinit(gpa);
    const z = try emit(gpa, d, b.items);
    defer gpa.free(z);
    const out = try gpa.alloc(u8, d.len + inflate.slack);
    defer gpa.free(out);
    try inflate.zlib(z, out, d.len);
    try std.testing.expectEqualSlices(u8, d, out[0..d.len]);
    return z.len;
}

fn expectAtMost(limit: usize, got: usize) !void {
    if (got <= limit) return;
    std.debug.print("expected at most {d} bytes, got {d}\n", .{ limit, got });
    return error.TestUnexpectedResult;
}

test "log2 fit" {
    for (1..100_000) |i| {
        const x: f32 = @floatFromInt(i);
        const v = xlog2x(@splat(@intCast(i)));
        try std.testing.expectApproxEqRel(x * @log2(x) + 1, v[0] + 1, 1e-3);
    }
}

test "round trips" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    for ([_]usize{ 1, 2, 3, 4, 5, 6, 100, 65535, 65536, 300_000 }) |n| {
        const d = try gpa.alloc(u8, n);
        defer gpa.free(d);
        @memset(d, 0);
        try expectAtMost(13 + n / 500, try roundTrip(d, .{}));
        r.bytes(d); // incompressible: must fall back to stored blocks
        try expectAtMost(n + 11 + n / 6000, try roundTrip(d, .{}));
        for (d) |*x| x.* = r.int(u8) & 3;
        _ = try roundTrip(d, .{});
        for (d, 0..) |*x, i| x.* = if (r.int(u8) < 20) r.int(u8) else @truncate(i / 7 % 13);
        _ = try roundTrip(d, .{ .nice = 32, .depth = 8, .iters = 2, .rounds = 1 });
        _ = try roundTrip(d, .{ .slots = true });
        for (d, 0..) |*x, i| x.* = if (i < n / 2) r.int(u8) else 'x'; // stored next to compressed
        _ = try roundTrip(d, .{});
    }
}

test "matches are real, and the longest when searching deep" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(11);
    const r = prng.random();
    const d = try gpa.alloc(u8, 4000);
    defer gpa.free(d);
    for (0..6) |kind| {
        r.bytes(d);
        if (kind < 2) {
            for (d) |*x| x.* &= if (kind == 0) 1 else 7;
        } else {
            // Copies from before, their lengths mostly around the limit, and many of the same place.
            var i: usize = 300;
            while (i < d.len) {
                const len = @min(if (kind < 5) r.intRangeAtMost(usize, 246, 270) else r.intRangeAtMost(usize, 3, 40), d.len - i);
                const from = r.uintLessThan(usize, if (kind < 4) 2 else i);
                for (0..len) |k| d[i + k] = d[from + k];
                i += len + r.uintLessThan(usize, 3);
            }
        }
        for ([_]Options{ .{}, .{ .depth = 1 << 20 }, .{ .chain = true }, .{ .slots = true }, .{ .slots = true, .depth = 1 << 20, .slack = 1 << 20 } }, 0..) |o, nth| {
            var m = try findMatches(gpa, d, 0, d.len, o, &.{});
            defer m.deinit(gpa);
            var skip: usize = 0; // nothing is recorded inside the longest matches
            for (0..d.len) |i| {
                const room = @min(d.len - i, 258);
                var top: usize = 0;
                for (m.at(i)) |x| {
                    const len = x >> 16;
                    const dist = (x & 0xffff) + 1;
                    try std.testing.expect(len >= 3 and len <= room and dist <= @min(i, max_dist) and len >= top);
                    try std.testing.expectEqualSlices(u8, d[i - dist ..][0..len], d[i..][0..len]);
                    top = len;
                }
                if (nth % 3 != 1 or room < 5) continue;
                if (skip > 0) {
                    skip -= 1;
                    continue;
                }
                var longest: usize = 0;
                for (0..i) |j| longest = @max(longest, extend(d.ptr + j, d.ptr + i, 0, room));
                // Of three bytes only the last two places are known, or the last 48.
                if (longest > 3) try std.testing.expectEqual(longest, top);
                if (longest >= @min(room, 258) and !o.slots) skip = longest - 1;
            }
        }
    }
}
