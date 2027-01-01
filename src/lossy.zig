//! Lossy compression towards a quality target.
//!
//! Three methods compete, each with its strength searched for by trial: `Job.indexed` maps pixels to
//! a palette, `Job.direct` keeps true colour and rounds filter residuals, and `Job.plain` replaces
//! every colour by its nearest palette entry. The first two choose every value by visible error +
//! lambda * bits, know which values continue an earlier match, and pass the remaining error on to
//! neighbouring pixels. `recolor` uses the first one on its own to keep to a number of colours.
const std = @import("std");
const Allocator = std.mem.Allocator;
const png = @import("png.zig");
const reduce = @import("reduce.zig");
const search = @import("search.zig");
const filter = @import("filter.zig");
const fast = @import("fast.zig");
const ssim2 = @import("ssim2.zig");
const quant = @import("quant.zig");
const df = @import("deflate.zig");
const par = @import("par.zig");
const fl = @import("fl.zig");
const Image = png.Image;
const Rgba = reduce.Rgba;
const Point = quant.Point;

/// Price in bits of a value that continues a match.
const match_bits = 0.2;
/// Price in bits of filtering a row unlike the one before.
const filter_change = 10;
/// Larger errors are not passed on in full, or they would smear.
const error_limit = 40;

// ---------------------------------------------------------------------------------------------
// Matches

/// Earlier occurrences of the last three bytes: position in the high half, the bytes in the low half.
const Recent = struct {
    const bits = 15;
    t: [1 << bits][2]u64,

    inline fn key(a: *const [3]u8) u32 {
        return @as(u32, a[0]) | @as(u32, a[1]) << 8 | @as(u32, a[2]) << 16;
    }
    inline fn find(r: *const Recent, v: u32) *const [2]u64 {
        return &r.t[(v *% 0x9e3779b1) >> (32 - bits)];
    }
    fn add(r: *Recent, d: []const u8, from: usize, to: usize, step: usize) void {
        var i = from;
        while (i <= to) : (i += step) if (i >= from + 3) {
            const v = key(d[i - 3 ..][0..3]);
            const e = &r.t[(v *% 0x9e3779b1) >> (32 - bits)];
            e.* = .{ @as(u64, i) << 32 | v, e[0] };
        };
    }
};

/// Matches that the row under construction could go on with. `stream` holds the finished rows, this
/// row's residuals go to `start`. The filter byte in front of them is not written yet.
const Live = struct {
    const n = 4;
    const U = @Vector(n, u32);
    /// Where each match continues, and how long it is so far.
    pos: U,
    len: U,
    stream: []const u8,
    start: u32,
    recent: *const Recent,

    fn init(stream: []const u8, start: usize, first: usize, stride: usize, f: u8, recent: *const Recent) Live {
        var l: Live = .{ .pos = @splat(@intCast(start)), .len = @splat(0), .stream = stream, .start = @intCast(start), .recent = recent };
        // The row above stays in the first slot for good.
        if (start > first + stride) {
            l.pos[0] = @intCast(start - stride);
            l.len[0] = @intFromBool(stream[start - stride - 1] == f);
        }
        return l;
    }
    /// The slots that can provide the next `step` bytes.
    inline fn ready(l: *const Live, comptime step: usize) u4 {
        const long: u4 = @bitCast(l.len >= @as(U, @splat(3)));
        const inside: u4 = @bitCast(l.pos < @as(U, @splat(l.start -| @as(u32, step))));
        return long & inside;
    }
    /// Account for the `step` bytes at `x` of the row that were just written to `res`.
    inline fn advance(l: *Live, res: []const u8, x: usize, comptime step: usize) void {
        const pos: [n]u32 = l.pos;
        var same: @Vector(n, bool) = l.pos < @as(U, @splat(l.start -| @as(u32, step)));
        inline for (0..step) |i| {
            var v: @Vector(n, u8) = undefined;
            inline for (0..n) |m| v[m] = l.stream[pos[m] + i];
            same = @select(bool, same, v == @as(@Vector(n, u8), @splat(res[x + i])), same);
        }
        l.len = @select(u32, same, l.len + @as(U, @splat(step)), @as(U, @splat(0)));
        l.pos = @min(l.pos + @as(U, @splat(step)), @as(U, @splat(l.start)));
        const alive: u4 = @bitCast(same);
        if (alive | 1 == 15) return;
        const end = x + step;
        if (end < 3) return;
        const m = @ctz(~(alive | 1));
        const v = Recent.key(res[end - 3 ..][0..3]);
        for (l.recent.find(v)) |e| {
            if (@as(u32, @truncate(e)) != v) continue;
            const p: u32 = @intCast(e >> 32);
            if (p < 3 or p >= l.start or l.start + end - p > df.max_dist) continue;
            if (@reduce(.Or, l.pos == @as(U, @splat(p)))) continue;
            const here = std.simd.iota(u32, n) == @as(U, @splat(@as(u32, m)));
            l.pos = @select(u32, here, @as(U, @splat(p)), l.pos);
            l.len = @select(u32, here, @as(U, @splat(3)), l.len);
            return;
        }
    }
};

inline fn paeth(a: i32, b: i32, c: i32) i32 {
    const p = a + b - c;
    const pa = @abs(p - a);
    const pb = @abs(p - b);
    const pc = @abs(p - c);
    return if (pa <= pb and pa <= pc) a else if (pb <= pc) b else c;
}

inline fn predict(f: u8, a: i32, b: i32, c: i32) i32 {
    return switch (f) {
        0 => 0,
        1 => a,
        2 => b,
        3 => (a + b) >> 1,
        else => paeth(a, b, c),
    };
}

/// Prices of residual bytes, stored so that a window around any value is contiguous.
const Prices = struct {
    const pad = 32;
    v: [256 + 2 * pad + 256]f32,
    least: f32,

    fn set(t: *Prices, v: *const [256]f32) void {
        t.least = std.mem.min(f32, v);
        for (&t.v, 0..) |*o, i| o.* = v[(i + 256 - pad) & 255];
    }
    inline fn at(t: *const Prices, r: i32) f32 {
        return t.v[@intCast((r & 255) + pad)];
    }
    /// Prices of `from`, `from + 1`, ...
    inline fn window(t: *const Prices, from: i32) [*]const f32 {
        return t.v[@intCast((from & 255) + pad)..].ptr;
    }
    /// Prices from counts. Values that are no multiple of `step` stay unattractive.
    fn learn(t: *Prices, hist: *[256]f32, step: usize) void {
        var sum: f32 = 0;
        for (hist) |*c| {
            c.* += 0.05;
            sum += c.*;
        }
        var v: [256]f32 = undefined;
        for (&v, hist, 0..) |*o, c, i| {
            o.* = std.math.clamp(@log2(sum / c), 1, 14);
            if (@min(i, 256 - i) % step != 0) o.* += 2;
        }
        t.set(&v);
    }
};

/// The filters worth another look, from their costs in the first pass.
fn favourites(costs: [5]f32) [5]bool {
    var r: [5]bool = @splat(false);
    for (0..2) |_| {
        var b: usize = 5;
        for (costs, 0..) |c, f| if (!r[f] and (b == 5 or c < costs[b])) {
            b = f;
        };
        r[b] = true;
    }
    return r;
}

/// Rows that share one price table, about what one DEFLATE block covers.
fn bandRows(stride: usize, h: usize) usize {
    return std.math.clamp((@as(usize, 1) << 15) / stride + 1, 1, h);
}

fn learnAll(prices: []Prices, stream: []const u8, lits: []const u8, stride: usize, h: usize, step: usize) void {
    const rows = bandRows(stride, h);
    for (prices, 0..) |*p, b| {
        var hist: [256]f32 = @splat(0);
        for (b * rows..@min((b + 1) * rows, h)) |y| {
            for (stream[y * stride + 1 ..][0 .. stride - 1], lits[y * (stride - 1) ..][0 .. stride - 1]) |v, l| hist[v] += @floatFromInt(l);
        }
        p.learn(&hist, step);
    }
}

/// Variance of luma around every pixel.
fn variance(gpa: Allocator, arena: Allocator, px: []const Rgba, w: usize, h: usize) ![]f32 {
    const out = try arena.alloc(f32, w * h);
    const r = 2;
    // Column sums of luma and its square over the rows around y.
    const luma = try gpa.alloc(f32, w * h);
    defer gpa.free(luma);
    for (luma, px) |*o, p| {
        const a = @as(f32, @floatFromInt(p[3])) / 255;
        o.* = a * (0.299 * @as(f32, @floatFromInt(p[0])) + 0.587 * @as(f32, @floatFromInt(p[1])) + 0.114 * @as(f32, @floatFromInt(p[2]))) + (1 - a) * 128;
    }
    const col = try gpa.alloc([2]f32, w);
    defer gpa.free(col);
    for (0..h) |y| {
        @memset(col, .{ 0, 0 });
        const y0 = y -| r;
        const y1 = @min(y + r + 1, h);
        for (y0..y1) |yy| for (col, luma[yy * w ..][0..w]) |*c, v| {
            c[0] += v;
            c[1] += v * v;
        };
        for (0..w) |x| {
            var s: f32 = 0;
            var ss: f32 = 0;
            const x0 = x -| r;
            const x1 = @min(x + r + 1, w);
            for (col[x0..x1]) |c| {
                s += c[0];
                ss += c[1];
            }
            const n: f32 = @floatFromInt((y1 - y0) * (x1 - x0));
            out[y * w + x] = @max(ss / n - (s / n) * (s / n), 0);
        }
    }
    return out;
}

/// What one attempt learned that helps the next one: prices, promising filters and the palette.
const State = struct {
    prices: []Prices,
    picks: [][5]bool,
    pal: quant.Palette = undefined,
    /// The palette fitted to the latest attempt, for the next one.
    fitted: ?quant.Palette = null,
    pal_rate: f32 = 0,
    step: usize = 1,
    /// Keep this step and only vary lambda.
    hold: ?usize = null,
    fresh: bool = true,
    /// The palette is new, so its codes are not in a good order yet.
    renumber: bool = false,
    /// `picks` are not known yet.
    survey: bool = false,

    /// Carry prices over to another step: the same multiples stay equally likely.
    fn restep(s: *State, step: usize) void {
        if (s.fresh or s.step == step) return;
        for (s.prices) |*p| {
            var v: [256]f32 = @splat(16);
            var q: usize = 0;
            while (q * step <= 128) : (q += 1) {
                const old = q * s.step;
                v[q * step] = if (old <= 128) p.at(@intCast(old)) else 14;
                v[(256 - q * step) & 255] = if (old <= 128) p.at(-@as(i32, @intCast(old))) else 14;
            }
            p.set(&v);
        }
    }

    fn init(gpa: Allocator, stride: usize, h: usize) !State {
        const rows = bandRows(stride, h);
        const prices = try gpa.alloc(Prices, (h + rows - 1) / rows);
        errdefer gpa.free(prices);
        return .{ .prices = prices, .picks = try gpa.alloc([5]bool, h) };
    }
    /// Start from what `o` knows, for a palette of `size` colours.
    fn copyFrom(s: *State, o: *const State, size: usize) void {
        @memcpy(s.picks, o.picks);
        s.pal = o.pal;
        s.fitted = null;
        s.pal_rate = 0;
        s.fresh = false;
        const ratio = @as(f32, @floatFromInt(o.pal.n)) / @as(f32, @floatFromInt(size));
        for (s.prices, o.prices) |*p, *q| {
            var v: [256]f32 = undefined;
            for (&v, 0..) |*x, i| {
                const r: f32 = @floatFromInt(@as(i32, @intCast(i)) - (if (i < 128) @as(i32, 0) else 256));
                x.* = @max(q.at(@intFromFloat(std.math.clamp(@round(r * ratio), -128, 127))) - @log2(ratio), 0.5);
            }
            p.set(&v);
        }
    }
    /// Start from what `o` learned on a sample of the image.
    fn sampled(s: *State, o: *const State) void {
        for (s.prices, 0..) |*p, i| p.* = o.prices[i * o.prices.len / s.prices.len];
        s.pal = o.pal;
        s.fitted = o.fitted;
        s.pal_rate = 0;
        s.step = o.step;
        s.fresh = false;
        s.survey = true;
    }
    fn deinit(s: *State, gpa: Allocator) void {
        gpa.free(s.prices);
        gpa.free(s.picks);
    }
};

/// A quantised image: samples or palette codes, their filters and the resulting DEFLATE input.
const Coded = struct {
    data: []u8,
    filters: []u8,
    stream: []u8,
    /// Which bytes of the stream (without filter bytes) were chosen as literals.
    lits: []u8,

    fn init(arena: Allocator, rb: usize, h: usize) !Coded {
        return .{ .data = try arena.alloc(u8, rb * h), .filters = try arena.alloc(u8, h), .stream = try arena.alloc(u8, (rb + 1) * h), .lits = try arena.alloc(u8, rb * h) };
    }
};

/// Everything the choice of one row's values depends on.
fn RowInput(comptime E: type) type {
    return struct {
        y: usize,
        prices: *const Prices,
        up: []const u8,
        err_in: []const E,
        /// Rows encoded so far; this one goes to `start`.
        stream: []const u8,
        start: usize,
        /// First byte of the stream whose content is known.
        first: usize,
        recent: *const Recent,
    };
}

/// Where the attempt with one filter puts its results.
fn Lane(comptime E: type) type {
    return struct { f: u8, err_out: []E, data: []u8, res: []u8, lit: []u8, cost: *f32 };
}

/// Encode all rows, each with the filter that turns out cheapest. `R` holds the image and has
/// `run(in, lanes)`; its diffused errors are `R.Error`s, `el` per row. `rb` is the row size and
/// `step` the pixel size in bytes. Large images are cut into bands that are encoded in parallel; the
/// cut depends on the size alone.
fn sweep(comptime R: type, rows: R, gpa: Allocator, rb: usize, h: usize, step: usize, el: usize, st: *State, every: bool, change: f32, out: *const Coded) !void {
    const Ctx = struct { rows: R, gpa: Allocator, rb: usize, h: usize, step: usize, el: usize, st: *State, every: bool, change: f32, out: *const Coded, bands: usize };
    const bands = std.math.clamp(rb / step * h / (128 << 10), 1, @max(h / 48, 1));
    try par.each(bands, Ctx{ .rows = rows, .gpa = gpa, .rb = rb, .h = h, .step = step, .el = el, .st = st, .every = every, .change = change, .out = out, .bands = bands }, struct {
        fn work(c: Ctx, band: usize) anyerror!void {
            const n = c.rb;
            const top = c.h * band / c.bands;
            const per = bandRows(n + 1, c.h);
            const recent = try c.gpa.create(Recent);
            defer c.gpa.destroy(recent);
            recent.t = @splat(@splat(0));
            const errs = try c.gpa.alloc(R.Error, 6 * c.el);
            defer c.gpa.free(errs);
            @memset(errs, std.mem.zeroes(R.Error));
            const tmp = try c.gpa.alloc(u8, 16 * n);
            defer c.gpa.free(tmp);
            const zero = tmp[15 * n ..];
            @memset(zero, 0);
            var cur: usize = 5; // which error row is the input
            for (top..c.h * (band + 1) / c.bands) |y| {
                const start = y * (n + 1) + 1;
                const in: RowInput(R.Error) = .{
                    .y = y,
                    .prices = &c.st.prices[y / per],
                    .up = if (y == top) zero else c.out.data[(y - 1) * n ..][0..n],
                    .err_in = errs[cur * c.el ..][0..c.el],
                    .stream = c.out.stream,
                    .start = start,
                    .first = top * (n + 1),
                    .recent = recent,
                };
                var best = std.math.inf(f32);
                var bf: usize = 0;
                var slot: usize = 0;
                var costs: [5]f32 = @splat(std.math.inf(f32));
                var lanes: [5]Lane(R.Error) = undefined;
                var m: usize = 0;
                for (0..5) |f| {
                    if (y == top and band > 0) {
                        if (f > 1) break; // the row above belongs to another band
                    } else if (!c.every and !c.st.picks[y][f]) continue;
                    const e = if (f == cur) 5 else f;
                    lanes[m] = .{ .f = @intCast(f), .err_out = errs[e * c.el ..][0..c.el], .data = tmp[f * n ..][0..n], .res = tmp[(5 + f) * n ..][0..n], .lit = tmp[(10 + f) * n ..][0..n], .cost = &costs[f] };
                    m += 1;
                }
                c.rows.run(&in, lanes[0..m]);
                for (costs, 0..) |cost, f| {
                    const j = cost + if (y > top and f != c.out.filters[y - 1]) c.change else 0;
                    if (j < best) {
                        best = j;
                        bf = f;
                        slot = if (f == cur) 5 else f;
                    }
                }
                cur = slot;
                if (c.every) c.st.picks[y] = favourites(costs);
                c.out.filters[y] = @intCast(bf);
                c.out.stream[start - 1] = @intCast(bf);
                @memcpy(c.out.data[y * n ..][0..n], tmp[bf * n ..][0..n]);
                @memcpy(c.out.stream[start..][0..n], tmp[(5 + bf) * n ..][0..n]);
                @memcpy(c.out.lits[y * n ..][0..n], tmp[(10 + bf) * n ..][0..n]);
                recent.add(c.out.stream, start, start + n, c.step);
            }
        }
    }.work);
}

/// Shares of the error for the next pixel and the three below.
const spread = [4]f32{ 5.0 / 16.0, 4.5 / 16.0, 5.0 / 16.0, 1.5 / 16.0 };

// ---------------------------------------------------------------------------------------------
// Palette

const IndexRows = struct {
    w: usize,
    space: *const quant.Space,
    pal: *const quant.Palette,
    want: []const Point,
    pass_on: []const f32,
    mask: []const f32,
    lambda: f32,

    const Error = Point;

    /// One filter's progress along the row.
    const Walk = struct {
        f: u8,
        carry: Point = @splat(0),
        total: f32 = 0,
        run_len: usize = 0,
        live: Live,
        err_out: []Point,
        idx: []u8,
        res: []u8,
        lit: []u8,
    };

    /// Encode a row with every filter in `todo`. All advance together: each pixel waits for the error
    /// of the one before, and the processor can fill that time with the other filters' work.
    fn run(o: *const IndexRows, in: *const RowInput(Point), todo: []const Lane(Point)) void {
        var walks: [5]Walk = undefined;
        for (todo, walks[0..todo.len]) |*t, *z| {
            z.* = .{ .f = t.f, .live = .init(in.stream, in.start, in.first, o.w + 1, t.f, in.recent), .err_out = t.err_out, .idx = t.data, .res = t.res, .lit = t.lit };
            @memset(t.err_out, @splat(0));
        }
        @setEvalBranchQuota(20000);
        switch (todo.len) {
            inline 1, 2, 5 => |n| for (0..o.w) |x| {
                inline for (0..n) |i| o.pixel(in, &walks[i], x);
            },
            else => unreachable,
        }
        for (todo, walks[0..todo.len]) |*t, *z| t.cost.* = z.total;
    }

    inline fn pixel(o: *const IndexRows, in: *const RowInput(Point), z: *Walk, x: usize) void {
        const limit: Point = @splat(error_limit);
        const n = o.pal.n;
        const at = in.y * o.w + x;
        const lambda = o.lambda * o.mask[at];
        const go = lambda * match_bits;
        const t = o.want[at] + z.carry + in.err_in[x + 1];
        const pred = predict(z.f, if (x > 0) z.idx[x - 1] else 0, in.up[x], if (x > 0) in.up[x - 1] else 0);
        const base: usize = @intCast(pred);
        // Going on with a match is nearly free.
        var best = std.math.inf(f32);
        var pick: usize = 0;
        if (z.run_len >= 3) {
            const s = (base + z.res[x - 1]) & 255;
            if (s < n) {
                best = o.pal.distance(t, o.pal.slot[s]) + go;
                pick = s;
            }
        }
        var m = z.live.ready(1);
        while (m != 0) : (m &= m - 1) {
            const s = (base + in.stream[@as([4]u32, z.live.pos)[@ctz(m)]]) & 255;
            if (s < n) {
                const j = o.pal.distance(t, o.pal.slot[s]) + go;
                if (j < best) {
                    best = j;
                    pick = s;
                }
            }
        }
        var literal = false;
        if (best > lambda * in.prices.least) {
            const slot, const j = o.pal.cheapest(t, lambda, in.prices.window(-pred), in.prices.least, best);
            if (j <= best) {
                best = j;
                pick = o.pal.code[slot];
                literal = true;
            }
        }
        const kind = o.space.kind(o.want[at]);
        if (kind != .translucent and o.pal.at(o.pal.slot[pick])[3] != o.want[at][3]) {
            pick = o.pal.nearest(t, kind);
            best = o.pal.distance(t, o.pal.slot[pick]);
            literal = true;
        }
        z.total += best / o.mask[at];
        z.idx[x] = @intCast(pick);
        z.res[x] = @truncate(pick -% base);
        z.lit[x] = @intFromBool(literal);
        z.run_len = if (x > 0 and z.res[x - 1] == z.res[x]) z.run_len + 1 else 0;
        z.live.advance(z.res, x, 1);
        var e = fl.min(fl.max(t - o.pal.at(o.pal.slot[pick]), -limit), limit) * @as(Point, @splat(o.pass_on[at]));
        // Where a component is zero, errors fade away until they are denormal, and those take Intel
        // processors over a hundred cycles each.
        e = @select(f32, @abs(e) < @as(Point, @splat(1e-20)), @as(Point, @splat(0)), e);
        z.carry = e * @as(Point, @splat(spread[0]));
        z.err_out[x] += e * @as(Point, @splat(spread[1]));
        z.err_out[x + 1] += e * @as(Point, @splat(spread[2]));
        z.err_out[x + 2] += e * @as(Point, @splat(spread[3]));
    }
};

fn index(gpa: Allocator, arena: Allocator, s: *const quant.Space, want: []const Point, pass_on: []const f32, mask: []const f32, w: usize, h: usize, st: *State, lambda: f32) !Coded {
    const out: Coded = try .init(arena, w, h);
    if (st.fresh) {
        var v: [256]f32 = undefined;
        const flat = @log2(@as(f32, @floatFromInt(@max(st.pal.n, 2))));
        for (&v, 0..) |*o, i| o.* = @min(1 + 1.5 * @log2(1 + @as(f32, @floatFromInt(@min(i, 256 - i)))), flat);
        for (st.prices) |*p| p.set(&v);
    }
    const scouted = st.fresh;
    if (scouted) {
        try scout(gpa, s, want, mask, w, h, st);
        st.fresh = false;
        st.renumber = false;
        st.survey = false;
        st.fitted = null;
    }
    const passes: usize = if (scouted) scout_passes else if (st.renumber or st.survey) 2 else 1;
    if (!st.fresh and !st.renumber) if (st.fitted) |p| {
        st.pal = p;
    };
    st.fitted = null;
    for (0..passes) |pass| {
        const rows: IndexRows = .{ .w = w, .space = s, .pal = &st.pal, .want = want, .pass_on = pass_on, .mask = mask, .lambda = lambda };
        try sweep(IndexRows, rows, gpa, w, h, 1, w + 2, st, st.fresh or st.survey and pass == 0, lambda * filter_change, &out);
        if ((st.fresh or st.renumber) and pass == 0) {
            // Now that it is known which colours meet, number them accordingly.
            var order: [256]u8 = undefined;
            reduce.chainOrder(st.pal.n, out.data, w, &order);
            var code: [256]u8 = undefined;
            var slots: [256]u8 = undefined;
            for (order[0..st.pal.n], slots[0..st.pal.n], 0..) |c, *o, i| {
                code[c] = @intCast(i);
                o.* = st.pal.slot[c];
            }
            st.pal.recode(slots[0..st.pal.n]);
            for (out.data) |*i| i.* = code[i.*];
            restream(&out, w, h);
        }
        learnAll(st.prices, out.stream, out.lits, w + 1, h, 1);
        // The last pass's palette belongs to its indices.
        if (pass + 1 < passes) refit(&st.pal, out.data, s, want, mask);
    }
    st.fitted = st.pal;
    refit(&st.fitted.?, out.data, s, want, mask);
    st.fresh = false;
    st.survey = false;
    st.renumber = false;
    return out;
}

/// What the first attempt needs to know, from every pixel's nearest palette entry: an order of the codes,
/// prices, promising filters and better colours.
fn scout(gpa: Allocator, s: *const quant.Space, want: []const Point, mask: []const f32, w: usize, h: usize, st: *State) !void {
    const map = try gpa.alloc(u8, w * h);
    defer gpa.free(map);
    const Ctx = struct { pal: *const quant.Palette, want: []const Point, map: []u8, n: usize };
    const parts = @max(w * h >> 16, 1);
    try par.each(parts, Ctx{ .pal = &st.pal, .want = want, .map = map, .n = parts }, struct {
        fn f(c: Ctx, i: usize) anyerror!void {
            const free: [256]f32 = @splat(0);
            const a = c.want.len * i / c.n;
            const b = c.want.len * (i + 1) / c.n;
            var last: Point = @splat(1e9);
            var code: u8 = 0;
            for (c.want[a..b], c.map[a..b]) |q, *o| {
                if (@reduce(.Or, q != last)) {
                    code = c.pal.code[c.pal.cheapest(q, 0, &free, 0, std.math.inf(f32))[0]];
                    last = q;
                }
                o.* = code;
            }
        }
    }.f);
    var order: [256]u8 = undefined;
    reduce.chainOrder(st.pal.n, map, w, &order);
    var code: [256]u8 = undefined;
    var slots: [256]u8 = undefined;
    for (order[0..st.pal.n], slots[0..st.pal.n], 0..) |c, *o, i| {
        code[c] = @intCast(i);
        o.* = st.pal.slot[c];
    }
    st.pal.recode(slots[0..st.pal.n]);
    for (map) |*i| i.* = code[i.*];
    const res = try gpa.alloc(u8, 5 * w);
    defer gpa.free(res);
    const zero = try gpa.alloc(u8, w);
    defer gpa.free(zero);
    @memset(zero, 0);
    const per = bandRows(w + 1, h);
    for (st.prices, 0..) |*p, b| for (0..2) |_| {
        var hist: [256]f32 = @splat(0);
        for (b * per..@min((b + 1) * per, h)) |y| {
            var costs: [5]f32 = undefined;
            var low: usize = 0;
            for (&costs, 0..) |*c, f| {
                const o = res[f * w ..][0..w];
                filter.row(@intCast(f), map[y * w ..][0..w], if (y > 0) map[(y - 1) * w ..][0..w] else zero, 1, o);
                c.* = 0;
                // A residual like the one before or above probably continues a match.
                var before: u8 = 1;
                for (o) |v| {
                    c.* += if (v == before) 0.5 * p.at(v) else p.at(v);
                    before = v;
                }
                if (c.* < costs[low]) low = f;
            }
            st.picks[y] = favourites(costs);
            for (res[low * w ..][0..w]) |v| hist[v] += 1;
        }
        p.learn(&hist, 1);
    };
    refit(&st.pal, map, s, want, mask);
}
const scout_passes = 1;

/// Move every palette entry to the mean of the pixels that use it (the order stays).
fn refit(pal: *quant.Palette, idx: []const u8, s: *const quant.Space, want: []const Point, mask: []const f32) void {
    var sum: [256]@Vector(4, f64) = @splat(@splat(0));
    var n: [256]f64 = @splat(0);
    for (idx, want, mask) |i, q, hide| {
        const w = quant.share(hide);
        sum[i] += q * @as(Point, @splat(w));
        n[i] += w;
    }
    for (0..pal.n) |i| if (n[i] > 0) pal.move(s, i, @floatCast(sum[i] / @as(@Vector(4, f64), @splat(n[i]))));
    pal.arrange();
}

/// Residuals of indices that keep their filters.
fn restream(out: *const Coded, w: usize, h: usize) void {
    for (0..h) |y| {
        const f = out.filters[y];
        const row = out.data[y * w ..][0..w];
        for (row, out.stream[y * (w + 1) + 1 ..][0..w], 0..) |v, *r, x| {
            const up = if (y > 0) out.data[(y - 1) * w ..][0..w] else null;
            r.* = v -% @as(u8, @intCast(predict(f, if (x > 0) row[x - 1] else 0, if (up) |u| u[x] else 0, if (x > 0) (if (up) |u| u[x - 1] else 0) else 0)));
        }
    }
}

// ---------------------------------------------------------------------------------------------
// True colour

/// Importance of the channels' squared errors.
fn channelWeight(n: usize, c: usize) f32 {
    if (n < 3) return if (c == 1) 2 else 1;
    return switch (c) {
        0 => 0.35,
        1 => 1,
        2 => 0.3,
        else => 2,
    };
}

fn DirectRows(comptime n: usize) type {
    return struct {
        w: usize,
        orig: []const u8,
        pass_on: []const f32,
        care: []const f32,
        lambda: f32,
        step: f32,
        inverse: f32,

        const Error = f32;
        const alpha = n % 2 == 0;

        fn run(o: *const @This(), in: *const RowInput(f32), todo: []const Lane(f32)) void {
            for (todo) |*t| t.cost.* = switch (t.f) {
                inline 0...4 => |c| o.runWith(in, c, t.err_out, t.data, t.res, t.lit),
                else => unreachable,
            };
        }

        fn runWith(o: *const @This(), in: *const RowInput(f32), comptime f: u8, err_out: []f32, rec: []u8, res: []u8, lit: []u8) f32 {
            const orig = o.orig[in.y * o.w * n ..][0 .. o.w * n];
            const pass_on = o.pass_on[in.y * o.w ..][0..o.w];
            const limit = error_limit;
            const go = o.lambda * match_bits;
            var weight: [n]f32 = undefined;
            for (&weight, 0..) |*x, c| x.* = channelWeight(n, c);
            @memset(err_out[0 .. (o.w + 2) * n], 0);
            var carry: [n]f32 = @splat(0);
            var total: f32 = 0;
            var live: Live = .init(in.stream, in.start, in.first, o.w * n + 1, f, in.recent);
            var run_len: usize = 0;
            for (0..o.w) |x| {
                const i = x * n;
                const px = orig[i..][0..n];
                // Colours matter as far as they are visible.
                var wt = weight;
                for (&wt) |*v| v.* *= o.care[in.y * o.w + x];
                const listen: f32 = if (pass_on[x] == 0) 0 else 1;
                var pred: [n]i32 = undefined;
                var t: [n]f32 = undefined;
                inline for (0..n) |c| {
                    pred[c] = predict(f, if (x > 0) rec[i + c - n] else 0, in.up[i + c], if (x > 0) in.up[i + c - n] else 0);
                    t[c] = @as(f32, @floatFromInt(px[c])) + (carry[c] + in.err_in[n + i + c]) * listen;
                }
                // Fully transparent and fully opaque pixels stay so.
                const fixed = alpha and (px[n - 1] == 0 or px[n - 1] == 255);
                var best: f32 = 0;
                var pick: [n]i32 = undefined;
                var done: f32 = 0;
                inline for (if (n >= 3) ([_]usize{ 0, 1, 2, 3 })[0..n] else ([_]usize{ 0, 1 })[0..n]) |c| {
                    const p: f32 = @floatFromInt(pred[c]);
                    // Errors of green and blue are seen together.
                    if (n >= 3 and c == 2) t[2] -= 0.3 * done;
                    defer done = t[c] - @as(f32, @floatFromInt(pred[c] + pick[c]));
                    if (alpha and c == n - 1 and fixed) {
                        pick[c] = @as(i32, px[c]) - pred[c];
                        best += o.lambda * in.prices.at(pick[c]);
                    } else {
                        // Worth trying: the exact value, the multiples of the step around it, and zero.
                        const want = fl.clamp(fl.round(t[c] - p), -p, 255 - p);
                        const below = @floor(want * o.inverse) * o.step;
                        const tries = @Vector(4, f32){ 0, below, below + o.step, want };
                        const v = tries + @as(@Vector(4, f32), @splat(p));
                        const e = v - @as(@Vector(4, f32), @splat(t[c]));
                        const at: [4]i32 = @as(@Vector(4, i32), @intFromFloat(tries));
                        const bits: @Vector(4, f32) = .{ in.prices.at(at[0]), in.prices.at(at[1]), in.prices.at(at[2]), in.prices.at(at[3]) };
                        var j = e * e * @as(@Vector(4, f32), @splat(wt[c])) + bits * @as(@Vector(4, f32), @splat(o.lambda));
                        j = @select(f32, (v >= @as(@Vector(4, f32), @splat(0))) & (v <= @as(@Vector(4, f32), @splat(255))), j, @as(@Vector(4, f32), @splat(1e30)));
                        const m = fl.of(4, j);
                        pick[c] = at[@ctz(@as(u4, @bitCast(j == @as(@Vector(4, f32), @splat(m)))))];
                        best += m;
                    }
                }
                var literal = true;
                const Try = struct {
                    inline fn cost(s: *const [n]u8, pr: *const [n]i32, tt: *const [n]f32, ww: *const [n]f32, q: *const [n]u8, fx: bool) f32 {
                        var sum: f32 = 0;
                        inline for (0..n) |c| {
                            const v = (pr[c] + s[c]) & 255;
                            if (alpha and c == n - 1 and fx and v != q[c]) return std.math.inf(f32);
                            const e = @as(f32, @floatFromInt(v)) - tt[c];
                            sum += e * e * ww[c];
                        }
                        return sum;
                    }
                };
                var from: ?*const [n]u8 = null;
                if (run_len >= 1) {
                    const s = res[i - n ..][0..n];
                    const j = Try.cost(s, &pred, &t, &wt, px, fixed) + go;
                    if (j < best) {
                        best = j;
                        from = s;
                    }
                }
                var m = live.ready(n);
                while (m != 0) : (m &= m - 1) {
                    const s = in.stream[@as([4]u32, live.pos)[@ctz(m)]..][0..n];
                    const j = Try.cost(s, &pred, &t, &wt, px, fixed) + go;
                    if (j < best) {
                        best = j;
                        from = s;
                    }
                }
                if (from) |s| {
                    literal = false;
                    inline for (0..n) |c| pick[c] = ((pred[c] + s[c]) & 255) - pred[c];
                }
                total += best;
                inline for (0..n) |c| {
                    const v = pred[c] + pick[c];
                    rec[i + c] = @intCast(v);
                    res[i + c] = @truncate(@as(u32, @bitCast(pick[c])));
                    lit[i + c] = @intFromBool(literal);
                    const e = if (wt[c] == 0) 0 else fl.clamp(t[c] - @as(f32, @floatFromInt(v)), -limit, limit) * pass_on[x];
                    carry[c] = e * spread[0];
                    err_out[i + c] += e * spread[1];
                    err_out[n + i + c] += e * spread[2];
                    err_out[2 * n + i + c] += e * spread[3];
                }
                if (alpha and fixed) carry[n - 1] = 0;
                run_len = if (x > 0 and std.mem.eql(u8, res[i - n ..][0..n], res[i..][0..n])) run_len + 1 else 0;
                live.advance(res, i, n);
            }
            return total;
        }
    };
}

fn quantize(comptime n: usize, gpa: Allocator, arena: Allocator, orig: []const u8, pass_on: []const f32, care: []const f32, w: usize, h: usize, st: *State, step: usize, lambda: f32) !Coded {
    const out: Coded = try .init(arena, w * n, h);
    if (st.fresh) {
        // Start with a comb: only multiples of the step are cheap.
        var v: [256]f32 = undefined;
        for (&v, 0..) |*o, i| {
            const r = @min(i, 256 - i);
            const q: f32 = @floatFromInt((r + step / 2) / step);
            o.* = @min((if (q == 0) @as(f32, 1.5) else 2.5 + 0.9 * q) + @as(f32, if (r % step == 0) 0 else 5), 15);
        }
        for (st.prices) |*p| p.set(&v);
    }
    const rows: DirectRows(n) = .{ .w = w, .orig = orig, .pass_on = pass_on, .care = care, .lambda = lambda, .step = @floatFromInt(step), .inverse = 1 / @as(f32, @floatFromInt(step)) };
    for (0..if (st.fresh or st.survey) 2 else 1) |pass| {
        try sweep(DirectRows(n), rows, gpa, w * n, h, n, (w + 2) * n, st, (st.fresh or st.survey) and pass == 0, 0, &out);
        learnAll(st.prices, out.stream, out.lits, w * n + 1, h, step);
    }
    st.fresh = false;
    st.survey = false;
    return out;
}

// ---------------------------------------------------------------------------------------------
// Search for the target

/// One attempt; owns its image.
const Shot = struct {
    arena: std.heap.ArenaAllocator,
    im: Image,
    colors: usize,
    score: f64,
    bits: f64,

    /// Size corrected for quality beyond the target, at less than its real price: a smaller file is
    /// what was asked for.
    fn worth(s: *const Shot, target: f64) f64 {
        return s.bits * @exp(-0.02 * (s.score - target));
    }
};

/// How to spend palette entries and how to dither: `lean` compresses best, `faithful` is closest to the
/// original, and `rich` gets the highest scores by dithering more.
const Taste = enum { lean, faithful, rich };

/// The image prepared for mapping to palettes.
const Look = struct {
    space: *const quant.Space,
    tree: *const quant.Tree,
    want: []const Point,
    pass_on: []const f32,
    /// How well each pixel's surroundings hide errors: a factor for lambda, about 1 on average.
    mask: []const f32,

    fn init(gpa: Allocator, arena: Allocator, px: []const Rgba, w: usize, h: usize, t: Taste) !Look {
        const space = try arena.create(quant.Space);
        space.* = if (t == .lean) .init(4, 0.2) else .init(5, 0.4);
        const want = try arena.alloc(Point, px.len);
        for (want, px) |*q, p| q.* = space.from(p);
        const mask = try variance(gpa, arena, px, w, h);
        const pass_on = try arena.alloc(f32, px.len);
        for (mask, pass_on) |*v, *o| {
            // Passed-on errors keep the average right, and grain hides them. Where there is none they
            // either avoid visible steps or save bytes by staying away.
            o.* = switch (t) {
                .lean => 0.3 * v.* / (v.* + 0.5),
                .faithful => 0.3,
                .rich => 0.6,
            };
            v.* = @sqrt(@sqrt((v.* + 20) / 100));
        }
        const tree = try arena.create(quant.Tree);
        // Large areas of one colour must not claim all entries for invisible nuances.
        tree.* = try .init(gpa, try .init(arena, gpa, px, mask, space, if (t == .lean) 0.7 else 1), space);
        return .{ .space = space, .tree = tree, .want = want, .mask = mask, .pass_on = pass_on };
    }
};

/// Looks made on demand, from the pixels or from those of a larger image that this is a sample of.
/// Not for concurrent use.
const Looks = struct {
    gpa: Allocator,
    arena: Allocator,
    px: []const Rgba,
    w: usize,
    h: usize,
    whole: ?*Looks = null,
    made: [3]?Look = @splat(null),

    fn get(l: *Looks, t: Taste) anyerror!*const Look {
        const o = &l.made[@backingInt(t)];
        if (o.* == null) o.* = if (l.whole) |b| look: {
            var r = (try b.get(t)).*;
            r.want = try strips(Point, l.arena, r.want, l.w, b.h, l.h);
            r.pass_on = try strips(f32, l.arena, r.pass_on, l.w, b.h, l.h);
            r.mask = try strips(f32, l.arena, r.mask, l.w, b.h, l.h);
            break :look r;
        } else try .init(l.gpa, l.arena, l.px, l.w, l.h, t);
        return &o.*.?;
    }
};

const Job = struct {
    gpa: Allocator,
    px: []const Rgba,
    im: Image,
    ref: ssim2.Reference,
    target: f64,
    debug: bool,
    /// So few colours that a palette is always better.
    few: bool,
    looks: *Looks,
    /// Error diffusion and weight of errors for true colour.
    pass_on: []const f32,
    care: []const f32,

    fn finish(j: *const Job, shot: *Shot, stream: []const u8) !void {
        const a = shot.arena.allocator();
        shot.score = try j.ref.score(j.gpa, try reduce.toRgba(a, shot.im));
        if (shot.score >= j.target) {
            var blocks = try df.optimize(j.gpa, stream, .{ .nice = 258, .depth = 12, .iters = 1, .rounds = 1, .first = 1 }, &.{});
            defer blocks.deinit(j.gpa);
            shot.bits = @floatFromInt(blocks.bits());
        } else shot.bits = try fast.estimate(j.gpa, stream, false, null);
        shot.bits += search.overhead(&shot.im);
    }

    fn indexed(j: *const Job, look: *const Look, st: *State, size: usize, lambda: f32) !Shot {
        var shot: Shot = .{ .arena = .init(j.gpa), .im = undefined, .colors = 0, .score = 0, .bits = 0 };
        errdefer shot.arena.deinit();
        const a = shot.arena.allocator();
        const w = j.im.fmt.w;
        const h = j.im.fmt.h;
        if (st.fresh or st.pal_rate == 0 or size == 256 and @abs(@log2(lambda / st.pal_rate)) > 0.3) {
            const old = st.pal;
            st.pal = try look.tree.palette(size, lambda * 2);
            if (!st.fresh) st.pal.follow(&old);
            st.renumber = true;
            st.pal_rate = lambda;
        }
        const r = try index(j.gpa, a, look.space, look.want, look.pass_on, look.mask, w, h, st, lambda);
        const pal = &st.pal;
        // The highest codes may be unused; gaps in between cost next to nothing.
        var used: usize = 0;
        for (r.data) |i| used = @max(used, i);
        used += 1;
        shot.im = .{ .fmt = .{ .w = w, .h = h, .color = .indexed, .depth = 8 }, .data = r.data, .palette = (try pal.list(a))[0..used], .filters = r.filters };
        shot.colors = used;
        try j.finish(&shot, r.stream);
        if (j.debug) std.debug.print("  at most {d} colours: {d}, lambda {d:.2}: score {d:.2}, est {d:.0} bytes ({d:.0})\n", .{ size, pal.n, lambda, shot.score, shot.bits / 8, shot.worth(j.target) / 8 });
        return shot;
    }

    /// Every colour goes to its nearest palette entry wherever it occurs, which preserves all
    /// repetitions of the original. `x` is the coarseness, 256 / palette size.
    fn plain(j: *const Job, look: *const Look, _: *State, _: usize, x: f32) !Shot {
        var shot: Shot = .{ .arena = .init(j.gpa), .im = undefined, .colors = 0, .score = 0, .bits = 0 };
        errdefer shot.arena.deinit();
        const a = shot.arena.allocator();
        const w = j.im.fmt.w;
        const h = j.im.fmt.h;
        const pal = try look.tree.palette(@intFromFloat(std.math.clamp(@round(256 / x), 2, 256)), 0);
        const free: [256]f32 = @splat(0);
        const stream = try j.gpa.alloc(u8, (@as(usize, w) + 1) * h);
        defer j.gpa.free(stream);
        const idx = try a.alloc(u8, j.px.len);
        const Memo = struct { c: Rgba, i: u8 };
        var memo: [1 << 12]Memo = @splat(.{ .c = .{ 0, 0, 0, 1 }, .i = 0 });
        for (&memo) |*m| m.i = pal.code[pal.cheapest(look.space.from(m.c), 0, &free, 0, std.math.inf(f32))[0]];
        for (idx, j.px, look.want) |*o, c, q| {
            const m = &memo[(@as(u32, @bitCast(c)) *% 0x9e3779b1) >> 20];
            if (!std.mem.eql(u8, &m.c, &c)) {
                m.* = .{ .c = c, .i = pal.code[pal.cheapest(q, 0, &free, 0, std.math.inf(f32))[0]] };
                const kind = look.space.kind(q);
                if (kind != .translucent and pal.at(pal.slot[m.i])[3] != q[3]) m.i = @intCast(pal.nearest(q, kind));
            }
            o.* = m.i;
        }
        for (0..h) |y| {
            stream[y * (w + 1)] = 0;
            @memcpy(stream[y * (w + 1) + 1 ..][0..w], idx[y * w ..][0..w]);
        }
        shot.im = .{ .fmt = .{ .w = w, .h = h, .color = .indexed, .depth = 8 }, .data = idx, .palette = try pal.list(a) };
        shot.colors = pal.n;
        try j.finish(&shot, stream);
        if (j.debug) std.debug.print("  plain {d}: score {d:.2}, est {d:.0} bytes ({d:.0})\n", .{ pal.n, shot.score, shot.bits / 8, shot.worth(j.target) / 8 });
        return shot;
    }

    fn stepOf(x: f32) usize {
        return @intFromFloat(@max(@round(@sqrt(x)), 1));
    }

    fn direct(j: *const Job, _: *const Look, st: *State, _: usize, x: f32) !Shot {
        var shot: Shot = .{ .arena = .init(j.gpa), .im = j.im, .colors = 0, .score = 0, .bits = 0 };
        errdefer shot.arena.deinit();
        const a = shot.arena.allocator();
        const w = j.im.fmt.w;
        const h = j.im.fmt.h;
        const step = st.hold orelse stepOf(x);
        const lambda = x / 25;
        st.restep(step);
        st.step = step;
        const r = switch (j.im.fmt.color.channels()) {
            inline 1, 2, 3, 4 => |n| try quantize(n, j.gpa, a, j.im.data, j.pass_on, j.care, w, h, st, step, lambda),
            else => unreachable,
        };
        shot.im.data = r.data;
        shot.im.filters = r.filters;
        try j.finish(&shot, r.stream);
        if (j.debug) std.debug.print("  step {d}, lambda {d:.2}: score {d:.2}, est {d:.0} bytes ({d:.0})\n", .{ step, lambda, shot.score, shot.bits / 8, shot.worth(j.target) / 8 });
        return shot;
    }
};

/// Search along one parameter for the coarsest attempt that still reaches the target.
const Shoot = fn (*const Job, *const Look, *State, usize, f32) anyerror!Shot;
const Line = struct {
    j: *const Job,
    shoot: *const Shoot,
    taste: Taste,
    look: *const Look,
    size: usize,
    st: State,
    /// Next parameter to try, as a logarithm.
    x: f32,
    least: f32 = -8,
    best: ?Shot = null,
    best_x: f32 = 0,
    good: ?struct { f32, f32 } = null, // score and parameter
    bad: ?struct { f32, f32 } = null,
    /// Worth of the most recent attempt, whether good enough or not.
    promise: f64 = std.math.inf(f64),
    done: bool = false,

    fn init(j: *const Job, shoot: *const Shoot, taste: Taste, size: usize, first: f32) !Line {
        const w = j.im.fmt.w;
        const stride = if (shoot == &Job.direct) w * j.im.fmt.color.channels() + 1 else if (shoot == &Job.indexed) w + 1 else 1;
        return .{ .j = j, .shoot = shoot, .taste = taste, .look = try j.looks.get(taste), .size = size, .st = try .init(j.gpa, stride, j.im.fmt.h), .x = @log2(first) };
    }
    fn deinit(l: *Line) void {
        l.st.deinit(l.j.gpa);
        if (l.best) |*b| b.arena.deinit();
        l.best = null;
    }

    fn step(l: *Line) !void {
        if (l.done) return;
        var slope: f32 = -7; // score per doubling, before anything better is known
        const tolerance = 0.4;
        const target: f32 = @floatCast(l.j.target);
        const x = l.x;
        var s = try l.shoot(l.j, l.look, &l.st, l.size, @exp2(x));
        const score: f32 = @floatCast(s.score);
        l.promise = s.bits * @exp(-0.035 * (s.score - l.j.target));
        if (score >= target) {
            // Where the score hardly depends on the setting, move faster.
            if (l.good) |g| if (l.bad == null and x - g[1] > 0.05) {
                slope = std.math.clamp((score - g[0]) / (x - g[1]), -10, -1.5);
            };
            l.good = .{ score, x };
            if (l.best == null or s.worth(l.j.target) < l.best.?.worth(l.j.target)) {
                if (l.best) |*b| b.arena.deinit();
                l.best = s;
                l.best_x = x;
            } else s.arena.deinit();
            if (score < target + tolerance) l.done = true;
        } else {
            if (l.bad) |b| if (l.good == null and b[1] - x > 0.4) {
                slope = std.math.clamp((score - b[0]) / (x - b[1]), -10, 0);
                // A palette that hardly improves will not get there. True colour does in the end.
                if (l.shoot == &Job.direct) slope = @min(slope, -2.5) else if (slope > -1.4) l.done = true;
            };
            l.bad = .{ score, x };
            s.arena.deinit();
        }
        if (l.shoot == &Job.direct and l.st.hold == null) if (l.good) |g| if (l.bad) |b| {
            // Between two whole steps only lambda is left to adjust.
            const step_size = Job.stepOf(@exp2(g[1]));
            if (Job.stepOf(@exp2(b[1])) == step_size + 1) {
                l.st.hold = step_size;
                l.bad = null;
                slope = -4;
            }
        };
        const aimed: f32 = target + tolerance / 2.0;
        if (l.good) |g| {
            if (l.bad) |b| {
                const t = std.math.clamp((g[0] - aimed) / @max(g[0] - b[0], 1e-3), 0.1, 0.9);
                l.x = g[1] + (b[1] - g[1]) * t;
                if (@abs(b[1] - g[1]) < 0.02) l.done = true;
            } else l.x = g[1] + @min(@max((aimed - g[0]) / slope, 0.1), 3);
        } else {
            l.x = l.bad.?[1] - @min(@max((l.bad.?[0] - aimed) / slope, 0.45), 3);
        }
        if (x <= l.least and l.x < x or l.x > 14) l.done = true;
        l.x = @max(l.x, l.least);
    }
    fn run(l: *Line, tries: usize) !void {
        for (0..tries) |_| try l.step();
    }
    fn beats(l: *const Line, o: ?*const Line) bool {
        const a = l.best orelse return false;
        const b = o orelse return true;
        return a.worth(l.j.target) < b.best.?.worth(l.j.target);
    }
};

/// How much searching to do.
const Effort = struct {
    /// Attempts per search line.
    tries: usize,
    /// Fractions of the full palette to try as well, and how many of them to pursue.
    parts: []const f32,
    pursue: usize,
    /// Try both tastes.
    both: bool = false,
    /// Images with more than four times as many pixels are searched on a sample of this size.
    sample: usize,

    fn of(level: u8, pixels: usize) Effort {
        // Small images are cheap, and with them every byte is a larger share.
        const l = if (pixels < 100 << 10) level + 1 else level;
        return switch (l) {
            0, 1 => .{ .tries = 4, .parts = &.{ 0.6, 0.33 }, .pursue = 1, .sample = 64 << 10 },
            2 => .{ .tries = 5, .parts = &.{ 0.7, 0.48, 0.33, 0.2 }, .pursue = 1, .sample = 256 << 10 },
            3 => .{ .tries = 7, .parts = &.{ 0.8, 0.64, 0.5, 0.4, 0.3, 0.2, 0.13 }, .pursue = 3, .both = true, .sample = 1 << 20 },
            else => .{ .tries = 10, .parts = &.{ 0.9, 0.8, 0.7, 0.6, 0.5, 0.42, 0.35, 0.29, 0.24, 0.19, 0.14, 0.1 }, .pursue = 6, .both = true, .sample = @min(1 << 40, std.math.maxInt(usize) / 2) },
        };
    }
};

/// Outcome of trying all methods.
const Found = struct {
    /// The best line, and the one with the full palette unless that is the best.
    best: Line,
    full: ?Line,

    fn deinit(f: *Found) void {
        f.best.deinit();
        if (f.full) |*l| l.deinit();
    }
};

/// Try all methods; null if none reaches the target.
fn explore(j: *const Job, effort: Effort) !?Found {
    var plain: Line = try .init(j, Job.plain, .lean, 0, 4);
    defer plain.deinit();
    plain.least = 0;
    var direct: Line = try .init(j, Job.direct, .lean, 0, 100);
    defer direct.deinit();
    direct.least = 0;
    direct.done = j.few;
    var full: Line = try .init(j, Job.indexed, .lean, 256, 1);
    defer full.deinit();

    // First every method at full palette size, true colour with just one attempt.
    const Todo = struct { line: *Line, tries: usize };
    const go = struct {
        fn f(t: []const Todo, i: usize) anyerror!void {
            try t[i].line.run(t[i].tries);
        }
    }.f;
    try par.each(3, @as([]const Todo, &.{ .{ .line = &full, .tries = effort.tries }, .{ .line = &direct, .tries = 1 }, .{ .line = &plain, .tries = effort.tries + 2 } }), go);
    if (full.best == null or effort.both) {
        var rich: Line = try .init(j, Job.indexed, .rich, 256, @exp2(if (full.best == null) -1 else full.best_x));
        defer rich.deinit();
        try rich.run(effort.tries);
        if (rich.beats(if (full.best != null) &full else null)) std.mem.swap(Line, &full, &rich);
    }

    // Fewer colours need a finer rate weight and may still win.
    var lines: [16]Line = undefined;
    var todo: [17]Todo = undefined;
    var n: usize = 0;
    defer for (lines[0..n]) |*l| l.deinit();
    if (full.best) |b| for (effort.parts) |part| {
        const size: usize = @intFromFloat(@round(@as(f32, @floatFromInt(b.colors)) * part));
        if (size < 2 or size == b.colors) continue;
        lines[n] = try .init(j, Job.indexed, full.taste, size, @exp2(full.best_x));
        lines[n].st.copyFrom(&full.st, size);
        todo[n] = .{ .line = &lines[n], .tries = 1 };
        n += 1;
    };
    var bar = std.math.inf(f64);
    for ([_]?Shot{ full.best, plain.best }) |s| if (s) |b| {
        bar = @min(bar, b.worth(j.target));
    };
    const worthwhile = direct.promise < 1.1 * bar;
    todo[n] = .{ .line = &direct, .tries = if (worthwhile) effort.tries else 0 };
    try par.each(n + 1, @as([]const Todo, todo[0 .. n + 1]), go);
    std.mem.sort(Todo, todo[0..n], {}, struct {
        fn f(_: void, a: Todo, c: Todo) bool {
            return a.line.promise < c.line.promise;
        }
    }.f);
    for (todo[0..n]) |*t| t.tries = effort.tries - 1;
    try par.each(@min(n, effort.pursue), @as([]const Todo, todo[0..n]), go);

    var best: ?*Line = null;
    for ([_]*Line{ &plain, &full, &direct }) |l| if (l.beats(best)) {
        best = l;
    };
    for (lines[0..n]) |*l| if (l.beats(best)) {
        best = l;
    };
    if (best == null and !j.few) {
        try direct.run(10);
        if (direct.best != null) best = &direct;
    }
    const b = best orelse return null;
    const r: Found = .{ .best = b.*, .full = if (b != &full) full else null };
    // Ownership moves to the result.
    for ([_]*Line{ b, &full }) |l| {
        l.best = null;
        l.st = .{ .prices = &.{}, .picks = &.{} };
    }
    return r;
}

/// Evenly spread strips of an image with about `pixels` pixels.
fn strips(comptime T: type, arena: Allocator, d: []const T, stride: usize, h: usize, rows: usize) ![]T {
    const out = try arena.alloc(T, stride * rows);
    const n = @max(rows / strip, 1);
    for (0..n) |i| {
        const from = (h - strip) * i / @max(n - 1, 1);
        @memcpy(out[stride * strip * i ..][0 .. stride * strip], d[stride * from ..][0 .. stride * strip]);
    }
    return out;
}
const strip = 16;

/// Settle the method on a sample of `rows` rows, then only adjust it to the whole image. Null if that
/// misses the target.
fn sampled(j: *const Job, effort: Effort, rows: usize, tries: usize) !?Shot {
    var arena_state: std.heap.ArenaAllocator = .init(j.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const w = j.looks.w;
    const h = j.looks.h;
    const px = try strips(Rgba, arena, j.px, w, h, rows);
    var looks: Looks = .{ .gpa = j.gpa, .arena = arena, .px = px, .w = w, .h = rows, .whole = j.looks };
    var part = j.*;
    part.px = px;
    part.looks = &looks;
    part.pass_on = try strips(f32, arena, j.pass_on, w, h, rows);
    part.care = try strips(f32, arena, j.care, w, h, rows);
    part.im.fmt.h = @intCast(rows);
    part.im.data = try strips(u8, arena, j.im.data, j.im.fmt.rowBytes(), h, rows);
    part.ref = try .init(j.gpa, px, @intCast(w), rows);
    defer part.ref.deinit();
    var found = try explore(&part, effort) orelse return null;
    defer found.deinit();
    if (j.debug) std.debug.print(" whole image\n", .{});

    const f = &found.best;
    const palettes = f.shoot == &Job.indexed;
    const g = if (palettes and found.full != null) &found.full.? else f;
    var line: Line = try .init(j, g.shoot, g.taste, g.size, @exp2(g.best_x));
    defer line.deinit();
    line.least = g.least;
    line.st.sampled(&g.st);
    try line.run(tries);
    if (line.best == null) try line.run(tries);
    const b = line.best orelse return null;
    if (palettes and f.size < 256) {
        // The same share of the colours that the whole image needs.
        const share = @as(f32, @floatFromInt(f.best.?.colors)) / @as(f32, @floatFromInt(g.best.?.colors));
        const size: usize = @intFromFloat(@round(@as(f32, @floatFromInt(b.colors)) * share));
        var fewer: Line = try .init(j, Job.indexed, g.taste, @max(size, 2), @exp2(line.best_x + f.best_x - g.best_x));
        defer fewer.deinit();
        fewer.st.copyFrom(&line.st, size);
        try fewer.run(tries);
        if (fewer.beats(&line)) std.mem.swap(?Shot, &line.best, &fewer.best);
    }
    const r = line.best;
    line.best = null;
    return r;
}

/// The image with 8 bits per sample and as few channels as it needs. Rounding 16-bit samples is far
/// below what the score can see.
fn lean(arena: Allocator, im: Image) !struct { px: []Rgba, im: Image } {
    const px = if (im.fmt.depth < 16) try reduce.toRgba(arena, im) else px: {
        const n = im.fmt.color.channels();
        const px = try arena.alloc(Rgba, @as(usize, im.fmt.w) * im.fmt.h);
        for (px, 0..) |*p, i| {
            const d = im.data[2 * n * i ..][0 .. 2 * n];
            var v: [4]u16 = undefined;
            for (v[0..n], 0..) |*x, c| x.* = std.mem.readInt(u16, d[2 * c ..][0..2], .big);
            const hidden = if (im.key) |key| std.mem.eql(u16, v[0..n], key[0..n]) else false;
            for (v[0..n]) |*x| x.* = @intCast((@as(u32, x.*) * 255 + 32767) / 65535);
            p.* = switch (n) {
                1, 2 => .{ @intCast(v[0]), @intCast(v[0]), @intCast(v[0]), if (n == 2) @intCast(v[1]) else 255 },
                else => .{ @intCast(v[0]), @intCast(v[1]), @intCast(v[2]), if (n == 4) @intCast(v[3]) else 255 },
            };
            if (hidden) p[3] = 0;
        }
        break :px px;
    };
    var gray = true;
    var solid = true;
    for (px) |p| {
        gray = gray and p[0] == p[1] and p[1] == p[2];
        solid = solid and p[3] == 255;
    }
    var r: Image = .{ .fmt = im.fmt, .data = undefined };
    r.fmt.depth = 8;
    r.fmt.color = if (gray) (if (solid) .gray else .gray_alpha) else if (solid) .rgb else .rgba;
    const n = r.fmt.color.channels();
    r.data = try arena.alloc(u8, px.len * n);
    for (px, 0..) |*p, i| {
        const d = r.data[n * i ..][0..n];
        @memcpy(d[0..if (gray) 1 else 3], p[0..if (gray) 1 else 3]);
        if (!solid) d[n - 1] = p[3];
    }
    return .{ .px = px, .im = r };
}

/// The image in at most `most` colours that looks most like the original, short of details that cost much
/// and show little. Null if it has no more colours anyway.
pub fn recolor(gpa: Allocator, arena: Allocator, source: Image, most: usize, level: u8) !?Image {
    const r = try lean(arena, source);
    const w: usize = r.im.fmt.w;
    const h: usize = r.im.fmt.h;
    if (source.fmt.depth <= 8 and try few(gpa, r.px, most)) return null;
    const look: Look = try .init(gpa, arena, r.px, w, h, .faithful);
    var st: State = try .init(gpa, w + 1, h);
    defer st.deinit(gpa);
    const lambda = 0.125;
    st.pal = try look.tree.palette(most, lambda * 2);
    st.renumber = true;
    // Prices and colours settle when the work is repeated.
    var arenas: [2]std.heap.ArenaAllocator = .{ .init(gpa), .init(gpa) };
    defer for (&arenas) |*a| a.deinit();
    var out: Coded = undefined;
    for (0..if (level < 3) 1 else 3) |i| {
        const a = &arenas[i % 2];
        _ = a.reset(.retain_capacity);
        out = try index(gpa, a.allocator(), look.space, look.want, look.pass_on, look.mask, w, h, &st, lambda);
    }
    var used: usize = 0;
    for (out.data) |i| used = @max(used, i);
    return .{
        .fmt = .{ .w = r.im.fmt.w, .h = r.im.fmt.h, .color = .indexed, .depth = 8 },
        .data = try arena.dupe(u8, out.data),
        .palette = (try st.pal.list(arena))[0 .. used + 1],
        .filters = try arena.dupe(u8, out.filters),
    };
}

/// Whether there are at most `most` colours. All invisible ones count as one.
fn few(gpa: Allocator, px: []const Rgba, most: usize) !bool {
    var seen: std.AutoHashMapUnmanaged(Rgba, void) = .empty;
    defer seen.deinit(gpa);
    var last: ?Rgba = null;
    for (px) |p| {
        const c: Rgba = if (p[3] == 0) @splat(0) else p;
        if (last) |l| if (std.mem.eql(u8, &l, &c)) continue;
        last = c;
        try seen.put(gpa, c, {});
        if (seen.count() > most) return false;
    }
    return true;
}

/// The image close to `source` with a score of at least `target` that promises the smallest file.
/// Null if there is none.
pub fn approximate(gpa: Allocator, arena: Allocator, source: Image, target: f64, level: u8, debug: bool) !?Image {
    if (@min(source.fmt.w, source.fmt.h) < ssim2.least_side) return null;
    const plain8 = try lean(arena, source);
    const px = plain8.px;
    // Nothing can be left out of so few colours, and exact compression finds all there is.
    if (try few(gpa, px, 4)) return null;
    const im = plain8.im;
    const w: usize = im.fmt.w;
    const h: usize = im.fmt.h;
    const effort: Effort = .of(level, px.len);
    var looks: Looks = .{ .gpa = gpa, .arena = arena, .px = px, .w = w, .h = h };
    var j: Job = .{ .gpa = gpa, .px = px, .im = im, .ref = try .init(gpa, px, w, h), .target = target, .debug = debug, .few = source.fmt.color == .indexed or source.fmt.depth < 8, .looks = &looks, .pass_on = undefined, .care = undefined };
    defer j.ref.deinit();
    const pass_on = try variance(gpa, arena, px, w, h);
    const care = try arena.alloc(f32, px.len);
    for (pass_on, care) |*v, *c| {
        // An error in an even area lasts until something else happens there, and noise would be both
        // visible and expensive: get the colour right once and leave it.
        const even = v.* < 0.01;
        c.* = if (even) 40 else std.math.pow(f32, (v.* + 20) / 100, -0.15);
        // Grain hides diffused errors, and texture needs none.
        v.* = if (even) 0 else (0.8 - 0.7 * v.* / (v.* + 20)) * v.* / (v.* + 0.3);
    }
    j.pass_on = pass_on;
    j.care = care;

    var result: ?Shot = null;
    defer if (result) |*r| r.arena.deinit();
    const rows = @max((effort.sample / w + strip) / strip * strip, 256);
    if (rows * 4 <= h) result = try sampled(&j, effort, rows, if (level < 3) 4 else 6);
    if (result == null) {
        var found = try explore(&j, effort) orelse return null;
        defer found.deinit();
        std.mem.swap(?Shot, &result, &found.best.best);
    }

    const s = &result.?;
    var out = s.im;
    out.data = try arena.dupe(u8, s.im.data);
    out.palette = try arena.dupe(Rgba, s.im.palette);
    if (s.im.filters) |f| out.filters = try arena.dupe(u8, f);
    return out;
}
