//! Colour quantisation: a perceptually weighted colour space, colour statistics and palettes.
const std = @import("std");
const Allocator = std.mem.Allocator;
const par = @import("par.zig");
const fl = @import("fl.zig");
const Rgba = @import("reduce.zig").Rgba;

/// Luma, two chroma differences and opacity, weighted so that Euclidean distance approximates
/// visibility. Like in SSIMULACRA2, the colours are cube roots of cone responses (XYB). They are
/// scaled by opacity, so that invisible colours collapse into one point.
pub const Point = @Vector(4, f32);

/// Clear and solid pixels must stay so: one wrong pixel would show as a hole or a speck. Translucent
/// ones may use any palette entry.
pub const Kind = enum {
    clear,
    translucent,
    solid,

    fn of(alpha: u8) Kind {
        return if (alpha == 0) .clear else if (alpha == 255) .solid else .translucent;
    }
};

pub const Space = struct {
    wr: f32,
    wb: f32,
    wa: f32,
    linear: [256]f32,

    const C = @Vector(3, f32);
    const bias = 0.0037930732552754493;
    const root = 0.15595420054924863; // cube root of the bias
    /// About one unit per step of an 8-bit gray.
    const scale = 300;
    const cones = [3]C{ .{ 0.30, 0.23, 0.24342268924547819 }, .{ 0.622, 0.692, 0.20476744424496821 }, .{ 0.078, 0.078, 1 - 0.24342268924547819 - 0.20476744424496821 } };
    const inverse = [3][3]f32{
        .{ 11.031566904639865, -9.866943908131567, -0.16462299650829862 },
        .{ -3.254147381074425, 4.4187703775827245, -0.16462299650829956 },
        .{ -3.658851286713682, 2.712923045936093, 1.9459282407775886 },
    };
    /// Middle gray: what transparent pixels are compared with.
    const middle = 0.42 * scale;

    /// Weights of the red-green axis and of opacity.
    pub fn init(red: f32, opacity: f32) Space {
        var s: Space = .{ .wr = red, .wb = 1.2, .wa = opacity, .linear = undefined };
        for (&s.linear, 0..) |*o, i| {
            const v = @as(f32, @floatFromInt(i)) / 255;
            o.* = if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
        }
        return s;
    }
    pub fn from(s: *const Space, p: Rgba) Point {
        const a = @as(f32, @floatFromInt(p[3])) / 255;
        var x: C = @splat(bias);
        inline for (0..3) |c| x += cones[c] * @as(C, @splat(s.linear[p[c]]));
        // Cube root: exponent estimate, then Newton steps for its inverse.
        const U = @Vector(3, u32);
        var r: C = @bitCast(@as(U, @splat(0x54a21d2a)) -% @as(U, @bitCast(x)) / @as(U, @splat(3)));
        inline for (0..3) |_| r = r * (@as(C, @splat(4.0 / 3.0)) - @as(C, @splat(1.0 / 3.0)) * x * r * r * r);
        const v = (x * r * r - @as(C, @splat(root))) * @as(C, @splat(scale));
        const y = (v[0] + v[1]) / 2;
        return .{ (y - middle) * a, s.wr * (v[0] - v[1]) * a, s.wb * (v[2] - y) * a, s.wa * 255 * a };
    }
    pub fn kind(s: *const Space, q: Point) Kind {
        return if (q[3] == 0) .clear else if (q[3] == s.wa * 255) .solid else .translucent;
    }
    pub fn to(s: *const Space, q: Point) Rgba {
        var a = std.math.clamp(q[3] / (s.wa * 255), 0, 1);
        if (a < 2.0 / 255.0) return .{ 0, 0, 0, 0 };
        if (a > 252.5 / 255.0) a = 1;
        const y = q[0] / a + middle;
        const d = q[1] / s.wr / a / 2;
        const cone = [3]f32{ y + d, y - d, y + q[2] / s.wb / a };
        var x: [3]f32 = undefined;
        for (cone, &x) |v, *o| {
            const t = v / scale + root;
            o.* = t * t * t - bias;
        }
        var out: Rgba = .{ 0, 0, 0, @intFromFloat(@round(a * 255)) };
        for (inverse, out[0..3]) |m, *o| {
            const l = std.math.clamp(m[0] * x[0] + m[1] * x[1] + m[2] * x[2], 0, 1);
            const g = if (l <= 0.0031308) l * 12.92 else 1.055 * std.math.pow(f32, l, 1.0 / 2.4) - 0.055;
            o.* = @intFromFloat(@round(std.math.clamp(g * 255, 0, 255)));
        }
        return out;
    }
};

/// Share of a pixel in the choice of palette colours: a little more where errors show. Weighting them in
/// full would leave too few colours for busy areas.
pub fn share(hide: f32) f32 {
    return 1 / @sqrt(@sqrt(hide));
}

/// Distinct (or, for photos, finely binned) colours of an image with their frequencies.
pub const Colors = struct {
    p: []Point,
    n: []f32,
    kind: []Kind,

    /// A colour that occurs n times weighs n^`power`. `hides` tells how well the surroundings of each
    /// pixel hide errors.
    pub fn init(arena: Allocator, gpa: Allocator, px: []const Rgba, hides: []const f32, s: *const Space, power: f32) !Colors {
        const bits = 17;
        const Slot = struct { key: u32, used: bool, n: f32, sum: Point };
        const t = try gpa.alloc(Slot, 1 << bits);
        defer gpa.free(t);
        // Keep more bits per channel as long as the table has room.
        var mask: u32 = 0xffffffff;
        for ([_]u32{ 0xffffffff, 0xfefefefe, 0xfcfcfcfc, 0xf8f8f8f8 }) |m| {
            mask = m;
            @memset(t, .{ .key = 0, .used = false, .n = 0, .sum = @splat(0) });
            var used: usize = 0;
            const full = for (px, hides) |p, hide| {
                // Clear, translucent and solid colours do not mix.
                var e: Rgba = @bitCast(@as(u32, @bitCast(p)) & mask);
                e[3] = switch (Kind.of(p[3])) {
                    .clear => 0,
                    .translucent => @max(e[3], 1),
                    .solid => 255,
                };
                const key: u32 = @bitCast(e);
                var h = (key *% 0x9e3779b1) >> (32 - bits);
                while (t[h].used and t[h].key != key) h = (h + 1) & ((1 << bits) - 1);
                if (!t[h].used) {
                    used += 1;
                    if (used > 24 << 10) break true;
                    t[h] = .{ .key = key, .used = true, .n = 0, .sum = @splat(0) };
                }
                const w = share(hide);
                t[h].n += w;
                t[h].sum += s.from(p) * @as(Point, @splat(w));
            } else false;
            if (!full) break;
        }
        var n: usize = 0;
        for (t) |*e| n += @intFromBool(e.used and e.n > 0);
        const r: Colors = .{ .p = try arena.alloc(Point, n), .n = try arena.alloc(f32, n), .kind = try arena.alloc(Kind, n) };
        n = 0;
        for (t) |*e| if (e.used and e.n > 0) {
            r.p[n] = e.sum / @as(Point, @splat(e.n));
            r.kind[n] = .of(@as(Rgba, @bitCast(e.key))[3]);
            r.n[n] = std.math.pow(f32, e.n, power);
            n += 1;
        };
        return r;
    }
};

const N = 8;
const V = @Vector(N, f32);

pub const Palette = struct {
    /// Coordinates by component, padded with far-away points.
    c: [4][256]f32 align(32),
    n: usize,
    /// Entries stay near their order along `axis` for the search; the image refers to them by code.
    code: [256]u8,
    slot: [256]u8,
    /// Unit vector of the direction in which the entries differ most. Entries roughly ascend along it.
    /// `below[b]` is the maximum in all blocks before `b`, `above[b]` the minimum from block `b` on,
    /// which lets a search stop early.
    axis: Point,
    below: [256 / N + 1]f32,
    above: [256 / N + 1]f32,
    /// Block where that search starts, by the position along the axis / 2.
    near: [160]u8,
    /// By slot, like the coordinates.
    rgba: [256]Rgba,

    pub inline fn at(p: *const Palette, i: usize) Point {
        return .{ p.c[0][i], p.c[1][i], p.c[2][i], p.c[3][i] };
    }
    /// Use these points, rounded to real colours and sorted by luma; duplicates disappear.
    pub fn set(p: *Palette, s: *const Space, pts: []const Point) void {
        var q: [256]Point = undefined;
        var n: usize = 0;
        for (pts) |v| {
            const c = s.to(v);
            for (p.rgba[0..n]) |o| {
                if (std.mem.eql(u8, &o, &c)) break;
            } else {
                p.rgba[n] = c;
                n += 1;
            }
        }
        // Transparent entries first, then by luma, so that neighbouring indices look alike.
        std.mem.sort(Rgba, p.rgba[0..n], s, struct {
            fn f(sp: *const Space, a: Rgba, b: Rgba) bool {
                return sp.from(a)[0] + @as(f32, @floatFromInt(a[3])) < sp.from(b)[0] + @as(f32, @floatFromInt(b[3]));
            }
        }.f);
        for (p.rgba[0..n], q[0..n]) |c, *o| o.* = s.from(c);
        p.n = n;
        p.axis = principal(q[0..n]);
        // The codes keep that order; the slots follow the axis.
        var order: [256]struct { f32, u8 } = undefined;
        for (q[0..n], order[0..n], 0..) |v, *o, i| o.* = .{ p.along(v), @intCast(i) };
        std.mem.sort(@TypeOf(order[0]), order[0..n], {}, struct {
            fn f(_: void, a: @TypeOf(order[0]), b: @TypeOf(order[0])) bool {
                return a[0] < b[0];
            }
        }.f);
        const colors = p.rgba;
        for (0..256) |i| {
            const from: usize = if (i < n) order[i][1] else i;
            p.code[i] = @intCast(from);
            p.slot[from] = @intCast(i);
            if (i < n) p.rgba[i] = colors[from];
            inline for (0..4) |c| p.c[c][i] = if (i < n) q[from][c] else 1e6;
        }
        p.arrange();
    }

    inline fn along(p: *const Palette, q: Point) f32 {
        return @reduce(.Add, q * p.axis);
    }

    fn principal(q: []const Point) Point {
        var mean: Point = @splat(0);
        for (q) |v| mean += v;
        mean /= @splat(@floatFromInt(@max(q.len, 1)));
        var cov: [4]Point = @splat(@splat(0));
        for (q) |v| {
            const d = v - mean;
            inline for (0..4) |i| cov[i] += d * @as(Point, @splat(d[i]));
        }
        var axis: Point = .{ 1, 0.01, 0.01, 0.01 };
        for (0..12) |_| {
            var v: Point = @splat(0);
            inline for (0..4) |i| v += cov[i] * @as(Point, @splat(axis[i]));
            const len = @sqrt(@reduce(.Add, v * v));
            if (len < 1e-6) return .{ 1, 0, 0, 0 };
            axis = v / @as(Point, @splat(len));
        }
        return if (axis[0] < 0) -axis else axis;
    }

    /// Make sure that there is an entry of this kind, at the expense of the most similar one if there are
    /// `most` already.
    fn provide(p: *Palette, s: *const Space, kind: Kind, most: usize) void {
        var alike: usize = 0;
        for (p.slot[0..p.n], 0..) |s_i, i| {
            const c = p.rgba[s_i];
            const o = p.rgba[p.slot[alike]];
            if (Kind.of(c[3]) == kind) return;
            if (if (kind == .clear) c[3] < o[3] else c[3] > o[3]) alike = i;
        }
        var pts: [256]Point = undefined;
        for (0..p.n) |i| pts[i] = p.at(p.slot[i]);
        var v = pts[alike];
        if (kind == .clear) v = @splat(0) else v[3] = s.wa * 255;
        const n = @min(p.n + 1, most);
        pts[if (n > p.n) p.n else alike] = v;
        p.set(s, pts[0..n]);
    }

    /// The code nearest to `q` among the entries of a kind.
    pub fn nearest(p: *const Palette, q: Point, kind: Kind) usize {
        var best: usize = 0;
        var low = std.math.inf(f32);
        for (p.rgba[0..p.n], 0..) |c, i| if (Kind.of(c[3]) == kind and p.distance(q, i) < low) {
            low = p.distance(q, i);
            best = i;
        };
        return p.code[best];
    }

    /// Move the entry with this code to `q`, but not to another kind.
    pub fn move(p: *Palette, s: *const Space, code: usize, q: Point) void {
        const i = p.slot[code];
        var v = q;
        switch (Kind.of(p.rgba[i][3])) {
            .clear => return,
            .translucent => {},
            .solid => v[3] = s.wa * 255,
        }
        p.rgba[i] = s.to(v);
        v = s.from(p.rgba[i]);
        inline for (0..4) |c| p.c[c][i] = v[c];
    }

    /// Give code `k` to slot `order[k]`.
    pub fn recode(p: *Palette, order: []const u8) void {
        for (order, 0..) |s, i| {
            p.slot[i] = s;
            p.code[s] = @intCast(i);
        }
    }

    /// Codes in the order of the most similar entries of `old`.
    pub fn follow(p: *Palette, old: *const Palette) void {
        var rank: [256]struct { u8, u8 } = undefined;
        const free: [256]f32 = @splat(0);
        for (rank[0..p.n], 0..) |*r, i| {
            const near, _ = old.cheapest(p.at(p.slot[i]), 0, &free, 0, std.math.inf(f32));
            r.* = .{ old.code[near], @intCast(i) };
        }
        std.mem.sort(@TypeOf(rank[0]), rank[0..p.n], {}, struct {
            fn f(_: void, a: @TypeOf(rank[0]), b: @TypeOf(rank[0])) bool {
                return if (a[0] != b[0]) a[0] < b[0] else a[1] < b[1];
            }
        }.f);
        var order: [256]u8 = undefined;
        for (rank[0..p.n], order[0..p.n]) |r, *o| o.* = p.slot[r[1]];
        p.recode(order[0..p.n]);
    }

    /// Colours by code.
    pub fn list(p: *const Palette, arena: Allocator) ![]Rgba {
        const out = try arena.alloc(Rgba, p.n);
        for (out, p.slot[0..p.n]) |*o, s| o.* = p.rgba[s];
        return out;
    }

    /// Update the search aids after the coordinates changed.
    pub fn arrange(p: *Palette) void {
        const blocks = (p.n + N - 1) / N;
        p.below[0] = -std.math.inf(f32);
        p.above[blocks] = std.math.inf(f32);
        var pos: [256]f32 = undefined;
        for (pos[0..p.n], 0..) |*o, i| o.* = p.along(p.at(i));
        for (0..blocks) |b| p.below[b + 1] = @max(p.below[b], std.mem.max(f32, pos[b * N .. @min((b + 1) * N, p.n)]));
        var b = blocks;
        while (b > 0) : (b -= 1) p.above[b - 1] = @min(p.above[b], std.mem.min(f32, pos[(b - 1) * N .. @min(b * N, p.n)]));
        var i: usize = 0;
        for (&p.near, 0..) |*o, y| {
            while (i + 1 < p.n and pos[i] < level(y)) i += 1;
            o.* = @intCast(i / N);
        }
    }
    inline fn level(y: usize) f32 {
        return (@as(f32, @floatFromInt(y)) - 80) * 2;
    }

    pub inline fn distance(p: *const Palette, q: Point, i: usize) f32 {
        const e = q - p.at(i);
        return @reduce(.Add, e * e);
    }

    /// The slot with the lowest distance + `rate` * price of its code, and that cost, provided that it
    /// is below `limit`. No price is below `least`.
    pub inline fn cheapest(p: *const Palette, q: Point, rate: f32, prices: [*]const f32, least: f32, limit: f32) struct { usize, f32 } {
        const y = p.along(q);
        var lo: usize = p.near[@intFromFloat(fl.clamp(y / 2 + 80, 0, 159))];
        var hi = lo; // blocks lo..hi are done
        var low: V = @splat(std.math.inf(f32));
        var where: @Vector(N, u32) = @splat(0);
        var bound: f32 = std.math.inf(f32);
        const lam: V = @splat(rate);
        const floor = rate * least;
        var up = true;
        while (true) {
            var b: usize = undefined;
            if (up) b = hi else {
                lo -= 1;
                b = lo;
            }
            if (up) hi += 1;
            const i = b * N;
            var w: V = undefined;
            inline for (0..N) |m| w[m] = prices[p.code[i + m]];
            var d = lam * w;
            inline for (0..4) |c| {
                const e = @as(V, p.c[c][i..][0..N].*) - @as(V, @splat(q[c]));
                d += e * e;
            }
            const less = d < low;
            low = @select(f32, less, d, low);
            where = @select(u32, less, @as(@Vector(N, u32), @splat(@intCast(i))), where);
            bound = fl.of(N, low);
            // Next: the nearer side, unless even its best possible cost is too high.
            const gap = [2]f32{ fl.max(y - p.below[lo], 0), fl.max(p.above[hi] - y, 0) }; // down, up
            up = gap[1] <= gap[0];
            const g = fl.min(gap[0], gap[1]);
            if (!(g * g + floor < fl.min(bound, limit))) break;
        }
        const lane = @ctz(@as(u8, @bitCast(low == @as(V, @splat(bound)))));
        return .{ @as([N]u32, where)[lane] + lane, bound };
    }

    /// Lloyd iterations over the colour statistics where a colour also pays `rate` per bit of its
    /// index: rare colours that are close to others vanish.
    fn settle(p: *Palette, gpa: Allocator, s: *const Space, col: *const Colors, rate: f32, rounds: usize) !void {
        const parts = @min(col.p.len / 1024 + 1, 32);
        const Acc = struct { sum: [256]Point, n: [256]f32, top: [256]f32, top_at: [256]Point, clear: [256]f32, solid: [256]f32 };
        const acc = try gpa.alloc(Acc, parts);
        defer gpa.free(acc);
        var price: [256]f32 = @splat(0);
        for (0..rounds) |_| {
            const Ctx = struct { p: *const Palette, col: *const Colors, acc: []Acc, price: *const [256]f32 };
            try par.each(parts, Ctx{ .p = p, .col = col, .acc = acc, .price = &price }, struct {
                fn f(c: Ctx, i: usize) anyerror!void {
                    const a = &c.acc[i];
                    a.* = .{ .sum = @splat(@splat(0)), .n = @splat(0), .top = @splat(0), .top_at = undefined, .clear = @splat(0), .solid = @splat(0) };
                    const m = c.col.p.len;
                    for (c.col.p[m * i / c.acc.len .. m * (i + 1) / c.acc.len], c.col.n[m * i / c.acc.len .. m * (i + 1) / c.acc.len], c.col.kind[m * i / c.acc.len .. m * (i + 1) / c.acc.len]) |q, w, kind| {
                        const slot, _ = c.p.cheapest(q, 1, c.price, 0, std.math.inf(f32));
                        const b = c.p.code[slot];
                        a.sum[b] += q * @as(Point, @splat(w));
                        a.n[b] += w;
                        switch (kind) {
                            .clear => a.clear[b] += w,
                            .translucent => {},
                            .solid => a.solid[b] += w,
                        }
                        if (w > a.top[b]) {
                            a.top[b] = w;
                            a.top_at[b] = q;
                        }
                    }
                }
            }.f);
            const t = &acc[0];
            for (acc[1..]) |*a| {
                for (&t.sum, a.sum) |*x, y| x.* += y;
                for (&t.n, a.n) |*x, y| x.* += y;
                for (&t.clear, a.clear) |*x, y| x.* += y;
                for (&t.solid, a.solid) |*x, y| x.* += y;
                for (&t.top, &t.top_at, a.top, a.top_at) |*x, *at_x, y, at_y| if (y > x.*) {
                    x.* = y;
                    at_x.* = at_y;
                };
            }
            var total: f32 = 0;
            for (t.n) |x| total += x;
            var pts: [256]Point = undefined;
            var n: usize = 0;
            for (0..p.n) |i| if (t.n[i] > 0) {
                // Large even areas keep their exact colour.
                pts[n] = if (t.top[i] > 0.5 * t.n[i]) t.top_at[i] else t.sum[i] / @as(Point, @splat(t.n[i]));
                if (t.solid[i] > 0 and t.solid[i] >= t.clear[i]) pts[n][3] = s.wa * 255 else if (t.clear[i] > 0) pts[n] = @splat(0);
                price[n] = rate * @log2(total / t.n[i]);
                n += 1;
            };
            // Prices follow their colours through the sort, except where rounding merges two.
            const old = pts;
            const old_price = price;
            p.set(s, pts[0..n]);
            for (0..p.n) |i| {
                var best: usize = 0;
                var d: f32 = std.math.inf(f32);
                for (old[0..n], 0..) |q, j| {
                    const e = q - p.at(p.slot[i]);
                    const v = @reduce(.Add, e * e);
                    if (v < d) {
                        d = v;
                        best = j;
                    }
                }
                price[i] = old_price[best];
            }
        }
    }
};

/// Palettes of every size, from one sequence of binary splits.
pub const Tree = struct {
    gpa: Allocator,
    s: *const Space,
    col: Colors,
    /// Splits in order: `centers[i]` replaces the box `parent[i]`'s centre by two.
    split: [256]struct { box: usize, a: Point, b: Point },
    root: Point,
    n: usize,

    const Box = struct { lo: usize, hi: usize, sse: f64, axis: Point };

    pub fn init(gpa: Allocator, col: Colors, s: *const Space) !Tree {
        var t: Tree = .{ .gpa = gpa, .s = s, .col = col, .split = undefined, .root = undefined, .n = 1 };
        var boxes: [256]Box = undefined;
        boxes[0], t.root = measure(&col, 0, col.p.len);
        const order = try gpa.alloc(struct { f32, u32 }, col.p.len);
        defer gpa.free(order);
        const tp = try gpa.alloc(Point, col.p.len);
        defer gpa.free(tp);
        const tn = try gpa.alloc(f32, col.p.len);
        defer gpa.free(tn);
        const tk = try gpa.alloc(Kind, col.p.len);
        defer gpa.free(tk);
        while (t.n < 256) {
            var b: usize = 0;
            for (boxes[0..t.n], 0..) |x, i| if (x.sse > boxes[b].sse) {
                b = i;
            };
            const x = boxes[b];
            if (x.hi - x.lo < 2 or x.sse <= 0) break;
            const o = order[0 .. x.hi - x.lo];
            for (o, x.lo..) |*e, i| e.* = .{ @reduce(.Add, col.p[i] * x.axis), @intCast(i) };
            std.mem.sortUnstable(@TypeOf(o[0]), o, {}, struct {
                fn f(_: void, p: @TypeOf(o[0]), q: @TypeOf(o[0])) bool {
                    return p[0] < q[0];
                }
            }.f);
            // The cut that leaves the least variance along the axis.
            var total: f64 = 0;
            var weight: f64 = 0;
            for (o) |e| {
                total += e[0] * col.n[e[1]];
                weight += col.n[e[1]];
            }
            var cut: usize = 1;
            var best: f64 = -1;
            var sl: f64 = 0;
            var wl: f64 = 0;
            for (o[0 .. o.len - 1], 1..) |e, i| {
                sl += e[0] * col.n[e[1]];
                wl += col.n[e[1]];
                const gain = sl * sl / wl + (total - sl) * (total - sl) / (weight - wl);
                if (gain > best or best < 0) {
                    best = gain;
                    cut = i;
                }
            }
            for (o, tp[0..o.len], tn[0..o.len], tk[0..o.len]) |e, *p, *n, *q| {
                p.* = col.p[e[1]];
                n.* = col.n[e[1]];
                q.* = col.kind[e[1]];
            }
            @memcpy(col.p[x.lo..x.hi], tp[0..o.len]);
            @memcpy(col.n[x.lo..x.hi], tn[0..o.len]);
            @memcpy(col.kind[x.lo..x.hi], tk[0..o.len]);
            boxes[b], const ca = measure(&col, x.lo, x.lo + cut);
            boxes[t.n], const cb = measure(&col, x.lo + cut, x.hi);
            t.split[t.n] = .{ .box = b, .a = ca, .b = cb };
            t.n += 1;
        }
        return t;
    }

    fn measure(col: *const Colors, lo: usize, hi: usize) struct { Box, Point } {
        var w: f64 = 0;
        var m: @Vector(4, f64) = @splat(0);
        for (col.p[lo..hi], col.n[lo..hi]) |p, n| {
            w += n;
            m += @as(@Vector(4, f64), p) * @as(@Vector(4, f64), @splat(n));
        }
        m /= @splat(w);
        const mean: Point = @floatCast(m);
        var cov: [4]Point = @splat(@splat(0));
        for (col.p[lo..hi], col.n[lo..hi]) |p, n| {
            const d = p - mean;
            inline for (0..4) |i| cov[i] += d * @as(Point, @splat(d[i] * n));
        }
        // Principal axis by power iteration.
        var axis: Point = .{ cov[0][0] + 1e-3, cov[1][1] + 2e-3, cov[2][2] + 3e-3, cov[3][3] + 1e-3 };
        axis /= @splat(@reduce(.Max, axis)); // or the squares below might overflow
        for (0..12) |_| {
            var v: Point = @splat(0);
            inline for (0..4) |i| v += cov[i] * @as(Point, @splat(axis[i]));
            const len = @sqrt(@reduce(.Add, v * v));
            if (len < 1e-12) break;
            axis = v / @as(Point, @splat(len));
        }
        return .{ .{ .lo = lo, .hi = hi, .sse = cov[0][0] + cov[1][1] + cov[2][2] + cov[3][3], .axis = axis }, mean };
    }

    /// A palette of about `size` entries at most that is worth its rate.
    pub fn palette(t: *const Tree, size: usize, rate: f32) !Palette {
        var pts: [256]Point = undefined;
        pts[0] = t.root;
        const n = @min(size, t.n);
        for (1..n) |i| {
            pts[t.split[i].box] = t.split[i].a;
            pts[i] = t.split[i].b;
        }
        var p: Palette = undefined;
        p.set(t.s, pts[0..n]);
        try p.settle(t.gpa, t.s, &t.col, rate, 8);
        for ([_]Kind{ .clear, .solid }) |kind| if (std.mem.indexOfScalar(Kind, t.col.kind, kind) != null) p.provide(t.s, kind, size);
        return p;
    }
};
