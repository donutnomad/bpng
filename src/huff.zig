//! Length-limited Huffman codes (optimal: Moffat-Katajainen, package-merge when the limit bites).
const std = @import("std");

const max_syms = 288;

/// Compute optimal code lengths (`<= limit`) for `freq` into `lens`.
pub fn codeLengths(freq: []const u32, limit: u32, lens: []u8) void {
    // Sort key: count in the high bits, symbol in the low bits.
    var a: [max_syms]u64 = undefined;
    var n: usize = 0;
    for (freq, 0..) |f, i| {
        lens[i] = 0;
        if (f > 0) {
            a[n] = @as(u64, f) << 16 | i;
            n += 1;
        }
    }
    if (n <= 2) {
        for (a[0..n]) |x| lens[sym(x)] = 1;
        return;
    }
    std.sort.pdq(u64, a[0..n], {}, std.sort.asc(u64));

    var w: [max_syms]u32 = undefined;
    for (a[0..n], 0..) |x, i| w[i] = @intCast(x >> 16);
    w[0] += w[1];
    var root: usize = 0;
    var leaf: usize = 2;
    for (1..n - 1) |next| {
        if (leaf >= n or w[root] < w[leaf]) {
            w[next] = w[root];
            w[root] = @intCast(next);
            root += 1;
        } else {
            w[next] = w[leaf];
            leaf += 1;
        }
        if (leaf >= n or (root < next and w[root] < w[leaf])) {
            w[next] += w[root];
            w[root] = @intCast(next);
            root += 1;
        } else {
            w[next] += w[leaf];
            leaf += 1;
        }
    }
    w[n - 2] = 0;
    var i = n - 2;
    while (i > 0) {
        i -= 1;
        w[i] = w[w[i]] + 1;
    }
    var avail: i32 = 1;
    var used: i32 = 0;
    var depth: u32 = 0;
    var r: isize = @as(isize, @intCast(n)) - 2;
    var nx: isize = @as(isize, @intCast(n)) - 1;
    while (avail > 0) {
        while (r >= 0 and w[@intCast(r)] == depth) {
            used += 1;
            r -= 1;
        }
        while (avail > used) {
            w[@intCast(nx)] = depth;
            nx -= 1;
            avail -= 1;
        }
        avail = 2 * used;
        depth += 1;
        used = 0;
    }
    if (w[0] <= limit) {
        for (a[0..n], w[0..n]) |x, l| lens[sym(x)] = @intCast(l);
        return;
    }
    packageMerge(a[0..n], limit, lens);
}

inline fn sym(x: u64) usize {
    return @intCast(x & 0xffff);
}

fn packageMerge(a: []const u64, limit: u32, lens: []u8) void {
    const n = a.len;
    // is_leaf[k]: which items of level k's merged list are leaves.
    var is_leaf: [15][2 * max_syms]bool = undefined;
    var prev: [2 * max_syms]u64 = undefined;
    var np = n;
    for (a, 0..) |x, i| {
        prev[i] = x >> 16;
        is_leaf[0][i] = true;
    }
    for (1..limit) |k| {
        var cur: [2 * max_syms]u64 = undefined;
        var i: usize = 0;
        var j: usize = 0;
        var m: usize = 0;
        const pairs = np / 2;
        while (i < n or j < pairs) : (m += 1) {
            const pw = if (j < pairs) prev[2 * j] + prev[2 * j + 1] else std.math.maxInt(u64);
            const leaf = i < n and (a[i] >> 16) <= pw;
            is_leaf[k][m] = leaf;
            if (leaf) {
                cur[m] = a[i] >> 16;
                i += 1;
            } else {
                cur[m] = pw;
                j += 1;
            }
        }
        prev = cur;
        np = m;
    }
    var take = 2 * n - 2;
    var k: usize = limit;
    while (k > 0) {
        k -= 1;
        var leaves: usize = 0;
        for (is_leaf[k][0..take]) |l| leaves += @intFromBool(l);
        for (a[0..leaves]) |x| lens[sym(x)] += 1;
        take = 2 * (take - leaves);
    }
}

/// Canonical, bit-reversed codes ready for LSB-first output.
pub fn assignCodes(lens: []const u8, codes: []u16) void {
    var cnt: [17]u32 = @splat(0);
    for (lens) |l| cnt[l] += 1;
    cnt[0] = 0;
    var next: [17]u32 = @splat(0);
    var c: u32 = 0;
    for (1..16) |i| {
        c = (c + cnt[i - 1]) << 1;
        next[i] = c;
    }
    for (lens, 0..) |l, i| {
        codes[i] = if (l == 0) 0 else blk: {
            const v: u16 = @truncate(next[l]);
            next[l] += 1;
            break :blk @bitReverse(v) >> @intCast(16 - @as(u32, l));
        };
    }
}

test "limited codes are complete and bounded" {
    for ([_]u32{ 7, 9, 15 }) |limit| {
        var f: [60]u32 = @splat(0);
        var a: u32 = 1;
        var b: u32 = 1;
        for (f[0..38]) |*x| {
            x.* = a;
            const t = a + b;
            a = b;
            b = t;
        }
        var l: [60]u8 = undefined;
        codeLengths(&f, limit, &l);
        var kraft: u64 = 0;
        for (l) |x| {
            if (x > 0) kraft += @as(u64, 1) << @intCast(15 - x);
            try std.testing.expect(x <= limit);
        }
        try std.testing.expectEqual(@as(u64, 1 << 15), kraft);
    }
}
