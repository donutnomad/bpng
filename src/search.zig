//! Filter search: rank whole-image strategies with a quick estimator, then refine row filters
//! under the prices of the actual DEFLATE result.
const std = @import("std");
const Allocator = std.mem.Allocator;
const png = @import("png.zig");
const filter = @import("filter.zig");
const df = @import("deflate.zig");
const Region = df.Region;
const par = @import("par.zig");
const Image = png.Image;

pub const Strategy = enum(u8) { none, sub, up, avg, paeth, sad, entropy, bigrams, source };

/// An image with chosen row filters and the resulting DEFLATE input.
pub const Filtered = struct {
    im: *const Image,
    filters: []u8,
    buf: []u8,
    /// Estimated or exact compressed size in bits, container overhead included.
    bits: f64 = std.math.inf(f64),

    pub fn init(gpa: Allocator, im: *const Image) !Filtered {
        const f = try gpa.alloc(u8, im.fmt.h);
        errdefer gpa.free(f);
        return .{ .im = im, .filters = f, .buf = try gpa.alloc(u8, im.fmt.h * (im.fmt.rowBytes() + 1)) };
    }
    pub fn deinit(f: *Filtered, gpa: Allocator) void {
        gpa.free(f.filters);
        gpa.free(f.buf);
    }
    pub fn copyFrom(f: *Filtered, o: *const Filtered) void {
        std.debug.assert(f.im == o.im);
        @memcpy(f.filters, o.filters);
        @memcpy(f.buf, o.buf);
        f.bits = o.bits;
    }
};

/// Bits outside the zlib stream that depend on the representation.
pub fn overhead(im: *const Image) f64 {
    var b: usize = 0;
    if (im.fmt.color == .indexed) {
        b += 12 + 3 * im.palette.len;
        var nt: usize = 0;
        for (im.palette, 0..) |c, i| if (c[3] != 255) {
            nt = i + 1;
        };
        if (nt > 0) b += 12 + nt;
    } else if (im.key != null) b += 12 + 2 * im.fmt.color.channels();
    return @floatFromInt(8 * b);
}

pub fn rowAt(im: *const Image, y: usize) []const u8 {
    const rb = im.fmt.rowBytes();
    return im.data[y * rb ..][0..rb];
}

/// Fill rows `y0..y1` of `out.filters` and `out.buf` for one strategy.
pub fn apply(gpa: Allocator, s: Strategy, out: *Filtered, y0: usize, y1: usize) !void {
    const im = out.im;
    const rb = im.fmt.rowBytes();
    const bpp = im.fmt.bpp();
    const tmp = try gpa.alloc(u8, rb * 2);
    defer gpa.free(tmp);
    @memset(tmp[0..rb], 0);
    var prev: []const u8 = if (y0 == 0) tmp[0..rb] else rowAt(im, y0 - 1);
    const trial = tmp[rb..];
    const seen: ?*[65536]u32 = if (s == .bigrams) try gpa.create([65536]u32) else null;
    defer if (seen) |x| gpa.destroy(x);
    if (seen) |x| @memset(x, 0);
    for (y0..y1) |y| {
        const cur = rowAt(im, y);
        const dst = out.buf[y * (rb + 1) ..][0 .. rb + 1];
        switch (s) {
            .none, .sub, .up, .avg, .paeth => {
                dst[0] = @backingInt(s);
                filter.row(dst[0], cur, prev, bpp, dst[1..]);
            },
            .source => {
                dst[0] = im.filters.?[y];
                filter.row(dst[0], cur, prev, bpp, dst[1..]);
            },
            else => {
                var best = std.math.inf(f64);
                for (0..5) |f| {
                    filter.row(@intCast(f), cur, prev, bpp, trial);
                    const v: f64 = switch (s) {
                        .sad => @floatFromInt(filter.sad(trial)),
                        .entropy => filter.entropy(trial),
                        else => @floatFromInt(filter.bigrams(trial, seen.?, @intCast(y * 5 + f + 1))),
                    };
                    if (v < best) {
                        best = v;
                        dst[0] = @intCast(f);
                        @memcpy(dst[1..], trial);
                    }
                }
            },
        }
        out.filters[y] = dst[0];
        prev = cur;
    }
}

/// Best per-row mixture of already evaluated strategies: Viterbi over measured row costs with a
/// penalty (bits) for changing strategy, which stands for the match history a change throws away.
/// Returns the expected cost.
pub fn mix(gpa: Allocator, src: []const Filtered, costs: []const []const f32, penalty: f32, out: *Filtered) !f64 {
    const n = src.len;
    const h = out.filters.len;
    const stride = out.buf.len / h;
    std.debug.assert(n <= 16);
    const from = try gpa.alloc([16]u8, h);
    defer gpa.free(from);
    var acc: [16]f64 = @splat(0);
    for (0..h) |y| {
        var bi: usize = 0;
        for (1..n) |s| if (acc[s] < acc[bi]) {
            bi = s;
        };
        const sw = acc[bi] + penalty;
        for (0..n) |s| {
            const stay = y == 0 or acc[s] <= sw;
            from[y][s] = @intCast(if (stay) s else bi);
            acc[s] = (if (stay) acc[s] else sw) + costs[s][y];
        }
    }
    var s: usize = 0;
    for (1..n) |k| if (acc[k] < acc[s]) {
        s = k;
    };
    const total = acc[s];
    var y = h;
    while (y > 0) {
        y -= 1;
        out.filters[y] = src[s].filters[y];
        @memcpy(out.buf[y * stride ..][0..stride], src[s].buf[y * stride ..][0..stride]);
        s = from[y][s];
    }
    return total;
}

// ------------------------------------------------------------------------------------------------
// Price-guided row filters

/// Hash-chain finder over a private window, able to un-insert the most recent rows.
/// Tables hold positions modulo 65536 so they stay in L1. A stale entry can only yield a wrong
/// distance, which the byte comparison then rejects or proves to be a real match.
const RowCoder = struct {
    head: [1 << 15]u16,
    prev: [1 << 15]u16,
    /// Chains by a 6-byte hash find long, distant matches that the short main chains miss.
    far: [1 << 14]u16,
    far_prev: [1 << 15]u16,

    const mask = 32767;

    fn reset(rc: *RowCoder) void {
        @memset(&rc.head, 0);
        @memset(&rc.prev, 0);
        @memset(&rc.far, 0);
        @memset(&rc.far_prev, 0);
    }
    inline fn hash(p: [*]const u8) usize {
        return ((std.mem.readInt(u32, p[0..4], .little) << 8) *% 0x1E35A7BD) >> 17;
    }
    inline fn hash6(p: [*]const u8) usize {
        return @intCast(((std.mem.readInt(u64, p[0..8], .little) << 16) *% 0x9E3779B97F4A7C15) >> 50);
    }
    inline fn add(rc: *RowCoder, w: []const u8, p: usize) void {
        const h = &rc.head[hash(w.ptr + p)];
        rc.prev[p & mask] = h.*;
        h.* = @truncate(p);
        const g = &rc.far[hash6(w.ptr + p)];
        rc.far_prev[p & mask] = g.*;
        g.* = @truncate(p);
    }

    /// Record matches for `w[pos..end]` into `m` and insert those positions.
    fn row(rc: *RowCoder, w: []const u8, pos: usize, end: usize, depth0: u32, nice: usize, m: *df.Matches, gpa: Allocator) !void {
        m.start = pos;
        m.idx.clearRetainingCapacity();
        m.m.clearRetainingCapacity();
        try m.idx.ensureTotalCapacity(gpa, end - pos + 1);
        var skip: usize = 0;
        for (pos..end) |p| {
            m.idx.appendAssumeCapacity(@intCast(m.m.items.len));
            if (end - p < 3) continue;
            const s = w.ptr + p;
            const p16: u16 = @truncate(p);
            var dist: usize = p16 -% rc.head[hash(s)];
            var fdist: usize = p16 -% rc.far[hash6(s)];
            rc.add(w, p);
            if (skip > 0) {
                skip -= 1;
                continue;
            }
            const max = @min(258, end - p);
            const reach = @min(p, df.max_dist);
            const w4 = std.mem.readInt(u32, s[0..4], .little);
            var best: usize = 2;
            var depth = depth0;
            try m.m.ensureUnusedCapacity(gpa, 260);
            // Distances must keep growing; anything else is a recycled slot.
            var last: usize = 0;
            while (dist > last and dist <= reach) {
                const q = s - dist;
                if (q[best] == s[best] and (std.mem.readInt(u32, q[0..4], .little) ^ w4) << 8 == 0) {
                    const len = df.extend(q, s, 3, max);
                    if (len > best) {
                        best = len;
                        m.m.appendAssumeCapacity(@intCast(len << 16 | dist - 1));
                        if (len >= nice or len == max) break;
                    }
                }
                last = dist;
                depth -= 1;
                if (depth == 0) break;
                dist = p16 -% rc.prev[(p - dist) & mask];
            }
            if (best < nice and best < max) {
                depth = 4;
                var flast: usize = last;
                if (fdist <= last) flast = 0;
                while (fdist > flast and fdist <= reach) {
                    const q = s - fdist;
                    if (fdist > last and q[best] == s[best]) {
                        const len = df.extend(q, s, 0, max);
                        if (len > best) {
                            best = len;
                            m.m.appendAssumeCapacity(@intCast(len << 16 | fdist - 1));
                            if (len >= nice) break;
                        }
                    }
                    flast = fdist;
                    depth -= 1;
                    if (depth == 0) break;
                    fdist = p16 -% rc.far_prev[(p - fdist) & mask];
                }
            }
            if (best >= nice) skip = best - 1;
        }
        m.idx.appendAssumeCapacity(@intCast(m.m.items.len));
    }

    /// Insert without searching.
    fn insert(rc: *RowCoder, w: []const u8, pos: usize, end: usize) void {
        for (pos..@max(end -| 2, pos)) |p| rc.add(w, p);
    }

    fn undo(rc: *RowCoder, w: []const u8, pos: usize, end: usize) void {
        var p = @max(end -| 2, pos);
        while (p > pos) {
            p -= 1;
            rc.head[hash(w.ptr + p)] = rc.prev[p & mask];
            rc.far[hash6(w.ptr + p)] = rc.far_prev[p & mask];
        }
    }
};

pub const Refine = struct {
    depth: u32 = 16,
    nice: usize = 64,
    /// Following rows (with their current filters) whose cost counts towards a row's choice:
    /// they lose matches when this row stops looking like them.
    ahead: usize = 0,
    /// Filters are not tried when their literals alone predict a cost beyond the best one by more
    /// than this many times the prediction's usual error.
    prune: f32 = 4,
    /// Filters whose cost in the ranking pass exceeded the row's best by this fraction are not tried.
    trust: f32 = 0.15,
};

pub const Refined = struct {
    /// Rows whose filter changed.
    changed: usize,
    /// Statistics per DEFLATE block, owned by the caller.
    regions: []Region,
    /// Size of those blocks in bits.
    bits: u64,
};

/// Re-choose every row's filter by its cost under the prices of `regions` (statistics of the current `f`).
/// Rows are processed in parallel bands whose history is the current encoding. The result includes the
/// statistics and size of the new encoding, so no separate trial compression is needed.
/// `gaps` carries each row's relative lead of the best filter between rounds (start with zeros):
/// clear-cut rows in unchanged surroundings are not examined again.
/// `known` has the row costs of whole-image filters from the ranking pass (null where not run).
pub fn refineFilters(gpa: Allocator, f: *Filtered, regions: []const Region, gaps: []f32, known: [5]?[]const f32, o: Refine) !Refined {
    const h: usize = f.im.fmt.h;
    const stride = f.im.fmt.rowBytes() + 1;
    const total = f.buf.len;
    const prices = try gpa.alloc(df.Prices, regions.len);
    defer gpa.free(prices);
    for (prices, regions) |*p, *r| p.* = .fromFreq(&r.freq, 0.5);
    const bands = std.math.clamp(total / std.math.clamp(total / 8, 4 << 10, 192 << 10), 1, @min(h, 64));
    const old = try gpa.dupe(u8, f.buf);
    defer gpa.free(old);
    const Ctx = struct {
        gpa: Allocator,
        f: *Filtered,
        old: []const u8,
        regions: []const Region,
        prices: []const df.Prices,
        gaps: []f32,
        known: [5]?[]const f32,
        o: Refine,
        bands: usize,
        h: usize,
        stride: usize,
        changed: std.atomic.Value(usize) = .init(0),
        bits: std.atomic.Value(usize) = .init(0),
        found: []std.ArrayList(Region),

        fn band(c: *@This(), k: usize) anyerror!void {
            const y0 = c.h * k / c.bands;
            const y1 = c.h * (k + 1) / c.bands;
            const im = c.f.im;
            const bpp = im.fmt.bpp();
            const a = y0 * c.stride;
            const hist = @min(a, df.max_dist);
            const w = try c.gpa.alloc(u8, hist + (y1 - y0) * c.stride + 16);
            defer c.gpa.free(w);
            // Hashes near the end of a row look into the next one, which may not be written yet.
            @memset(w[hist..], 0);
            @memcpy(w[0..hist], c.old[a - hist ..][0..hist]);
            const rc = try c.gpa.create(RowCoder);
            defer c.gpa.destroy(rc);
            rc.reset();
            rc.insert(w, 0, hist);
            const tmp = try c.gpa.alloc(u8, 6 * c.stride);
            defer c.gpa.free(tmp);
            const zero = tmp[5 * c.stride ..];
            @memset(zero, 0);
            var m: df.Matches = .{};
            defer m.deinit(c.gpa);
            var own_m: [5]df.Matches = @splat(.{});
            defer for (&own_m) |*x| x.deinit(c.gpa);
            var kept: df.Matches = .{ .start = hist }; // of the chosen rows
            defer kept.deinit(c.gpa);
            try kept.idx.ensureTotalCapacityPrecise(c.gpa, (y1 - y0) * c.stride + 1);
            var s: df.Scratch = .{};
            defer s.deinit(c.gpa);
            var bi: usize = 0;
            var changed: usize = 0;
            var err: f32 = 0.05; // running relative error of literal-only predictions
            for (y0..y1) |y| {
                const mid = y * c.stride + c.stride / 2;
                while (bi + 1 < c.regions.len and c.regions[bi].end <= mid) bi += 1;
                const p = &c.prices[bi];
                const pos = hist + (y - y0) * c.stride;
                const end = pos + c.stride;
                const dst = w[pos..end];
                const cur = rowAt(im, y);
                const prev = if (y == 0) zero[1..] else rowAt(im, y - 1);
                const was = c.f.filters[y];
                if (c.gaps[y] > 0.01) {
                    // Settled last time, and so are its neighbours (a changed row resets their gaps).
                    @memcpy(dst, c.old[y * c.stride ..][0..c.stride]);
                    try rc.row(w, pos, end, c.o.depth, c.o.nice, &m, c.gpa);
                    try keep(c.gpa, &kept, &m);
                    continue;
                }
                var limit = std.math.inf(f32);
                for (c.known) |k2| if (k2) |costs| {
                    limit = @min(limit, costs[y]);
                };
                limit = limit * (1 + c.o.trust) + 40;
                // Literal-only cost ranks the filters cheaply.
                var lit: [5]f32 = undefined;
                for (&lit, 0..) |*l, ft| {
                    const cand = tmp[ft * c.stride ..][0..c.stride];
                    cand[0] = @intCast(ft);
                    filter.row(cand[0], cur, prev, bpp, cand[1..]);
                    var sum: u64 = 0;
                    for (cand) |x| sum += p.lit[x];
                    l.* = @floatFromInt(sum);
                }
                var order: [5]u8 = .{ 0, 1, 2, 3, 4 };
                std.sort.insertion(u8, &order, lit, struct {
                    fn less(l: [5]f32, x: u8, z: u8) bool {
                        return l[x] < l[z];
                    }
                }.less);
                const none_yet = std.math.floatMax(f32);
                var own: [5]f32 = @splat(none_yet);
                var low = none_yet;
                var ratio: f32 = 0; // actual over literal-only cost, of the best filter so far
                for (0..6) |t| {
                    // The current filter goes first so that ties keep it.
                    const ft = if (t == 0) was else order[t - 1];
                    if (own[ft] != none_yet) continue;
                    if (t > 0) if (c.known[ft]) |costs| if (costs[y] > limit) continue;
                    // Where matches save little, a filter with much dearer literals cannot win.
                    const guess = lit[ft] * ratio;
                    if (guess > low * (1 + c.o.prune * err)) continue;
                    @memcpy(dst, tmp[ft * c.stride ..][0..c.stride]);
                    try rc.row(w, pos, end, c.o.depth, c.o.nice, &own_m[ft], c.gpa);
                    own[ft] = @floatFromInt(try df.priceRange(c.gpa, w, pos, end, &own_m[ft], p, &s));
                    rc.undo(w, pos, end);
                    if (t > 0) err += (@abs(own[ft] - guess) / @max(guess, 1) - err) * 0.03;
                    if (own[ft] < low) {
                        low = own[ft];
                        ratio = low / lit[ft];
                    }
                    // A row that is all matches already cannot improve noticeably.
                    if (t == 0 and low < @as(f32, @floatFromInt(c.stride / 258 + 2)) * 6 * df.one) break;
                }
                const la = @min(c.o.ahead, y1 - 1 - y);
                for (1..la + 1) |k2| @memcpy(w[pos + k2 * c.stride ..][0..c.stride], c.old[(y + k2) * c.stride ..][0..c.stride]);
                var best = none_yet;
                var second = none_yet;
                var bf: u8 = was;
                for (0..6) |t| {
                    const ft = if (t == 0) was else order[t - 1];
                    if (t > 0 and ft == was) continue;
                    var cost = own[ft];
                    if (cost == none_yet) continue;
                    if (la > 0) {
                        // Only close contenders deserve a look ahead.
                        if (cost > low * 1.03 + 100 * df.one) continue;
                        @memcpy(dst, tmp[ft * c.stride ..][0..c.stride]);
                        rc.insert(w, pos, end);
                        for (1..la + 1) |k2| {
                            const q = pos + k2 * c.stride;
                            try rc.row(w, q, q + c.stride, c.o.depth, c.o.nice, &m, c.gpa);
                            cost += @floatFromInt(try df.priceRange(c.gpa, w, q, q + c.stride, &m, p, &s));
                        }
                        var k2 = la + 1;
                        while (k2 > 0) {
                            k2 -= 1;
                            rc.undo(w, pos + k2 * c.stride, end + k2 * c.stride);
                        }
                    }
                    if (cost < best) {
                        second = best;
                        best = cost;
                        bf = ft;
                    } else second = @min(second, cost);
                }
                c.gaps[y] = if (second == none_yet) 1 else (second - best) / low;
                @memcpy(dst, tmp[bf * c.stride ..][0..c.stride]);
                rc.insert(w, pos, end);
                try keep(c.gpa, &kept, &own_m[bf]);
                if (bf != was) {
                    changed += 1;
                    for (@max(y -| 1, y0)..@min(y + 2, y1)) |z| c.gaps[z] = 0; // own band only: keeps results deterministic
                }
                c.f.filters[y] = bf;
            }
            @memcpy(c.f.buf[a..][0 .. (y1 - y0) * c.stride], w[hist..][0 .. (y1 - y0) * c.stride]);
            _ = c.changed.fetchAdd(changed, .monotonic);
            try c.measure(k, w, hist, a, &kept, &s);
        }

        fn keep(gpa_: Allocator, all: *df.Matches, m: *const df.Matches) !void {
            const base: u32 = @intCast(all.m.items.len);
            for (m.idx.items[0 .. m.idx.items.len - 1]) |i| all.idx.appendAssumeCapacity(base + i);
            try all.m.appendSlice(gpa_, m.m.items);
        }

        /// Parse the finished band into blocks and record their statistics.
        fn measure(c: *@This(), k: usize, w: []const u8, hist: usize, a: usize, m: *df.Matches, s: *df.Scratch) !void {
            m.idx.appendAssumeCapacity(@intCast(m.m.items.len));
            const n = m.idx.items.len - 1;
            // Row searches stop at the row's end; let matches that got there run on.
            for (0..n) |i| {
                const to_end = c.stride - i % c.stride;
                for (m.m.items[m.idx.items[i]..m.idx.items[i + 1]]) |*x| if (x.* >> 16 == to_end) {
                    const q = w.ptr + hist + i;
                    const len = df.extend(q - (x.* & 0x7fff) - 1, q, to_end, @min(258, n - i));
                    x.* = @as(u32, @intCast(len)) << 16 | (x.* & 0x7fff);
                };
            }
            var tokens: std.ArrayList(df.Token) = .empty;
            defer tokens.deinit(c.gpa);
            var pos: usize = 0;
            for (c.regions, c.prices) |*r, *p| {
                if (r.end <= a + pos) continue;
                const to = @min(r.end - a, n);
                var fr: df.Freq = .{};
                try df.parse(c.gpa, w, hist + pos, hist + to, m, p, s, &tokens, &fr);
                pos = to;
                if (pos == n) break;
            }
            const cuts = try df.split(c.gpa, tokens.items, std.math.clamp(tokens.items.len / 400, 256, 4096), 128);
            defer c.gpa.free(cuts);
            var from: usize = 0;
            var t0: usize = 0;
            var bits: u64 = 0;
            var again: std.ArrayList(df.Token) = .empty;
            defer again.deinit(c.gpa);
            for (cuts) |t1| {
                var fr: df.Freq = .{};
                var to = from;
                for (tokens.items[t0..t1]) |t| {
                    fr.add(t);
                    to += df.tokenLen(t);
                }
                const p: df.Prices = .fromFreq(&fr, 0.5);
                fr = .{};
                again.clearRetainingCapacity();
                try df.parse(c.gpa, w, hist + from, hist + to, m, &p, s, &again, &fr);
                bits += df.Code.best(&fr, 0).bits;
                try c.found[k].append(c.gpa, .{ .end = a + to, .freq = fr });
                from = to;
                t0 = t1;
            }
            _ = c.bits.fetchAdd(@intCast(bits), .monotonic);
        }
    };
    const found = try gpa.alloc(std.ArrayList(Region), bands);
    defer gpa.free(found);
    @memset(found, .empty);
    defer for (found) |*x| x.deinit(gpa);
    var ctx: Ctx = .{ .gpa = gpa, .found = found, .f = f, .old = old, .regions = regions, .prices = prices, .gaps = gaps, .known = known, .o = o, .bands = bands, .h = h, .stride = stride };
    try par.each(bands, &ctx, Ctx.band);
    var out: std.ArrayList(Region) = .empty;
    errdefer out.deinit(gpa);
    for (found) |x| try out.appendSlice(gpa, x.items);
    return .{ .changed = ctx.changed.load(.monotonic), .regions = try out.toOwnedSlice(gpa), .bits = ctx.bits.load(.monotonic) };
}
