//! SSIMULACRA2 perceptual quality score (100 = identical, 90 = visually lossless, 70 = high quality),
//! after the reference implementation in libjxl. Transparent images are judged on a dark and on a
//! light background and get the lower score.
//!
//! One deliberate difference: images with a side below 256 pixels have fewer than six scales, and the
//! reference then applies weights meant for other scales and colours, so that a crop can score 40
//! where the whole image scores 86. Here every weight stays with its own scale, and scales that
//! do not exist are taken to be like the coarsest one that does.
const std = @import("std");
const Allocator = std.mem.Allocator;
const par = @import("par.zig");
const fl = @import("fl.zig");

pub const Rgba = [4]u8;

const N = 8;
const V = @Vector(N, f32);
const scales = 6;

inline fn splat(x: f32) V {
    return @splat(x);
}

const Plane = []align(32) f32;

/// Three equally sized planes; rows are padded to whole vectors.
const Planes = struct {
    p: [3]Plane,
    w: usize,
    h: usize,
    stride: usize,

    fn init(a: Allocator, w: usize, h: usize) !Planes {
        const stride = std.mem.alignForward(usize, w, N);
        var r: Planes = .{ .p = undefined, .w = w, .h = h, .stride = stride };
        for (&r.p) |*p| p.* = try a.alignedAlloc(f32, .@"32", stride * h);
        return r;
    }
};

/// Cube root for the range the opsin transform needs.
inline fn cbrt(x: V) V {
    const U = @Vector(N, u32);
    // x^(-1/3) from the exponent, then three Newton steps, then y = x * r^2.
    const i: U = @bitCast(x);
    var r: V = @bitCast(@as(U, @splat(0x54a21d2a)) -% i / @as(U, @splat(3)));
    inline for (0..3) |_| r = r * (splat(4.0 / 3.0) - splat(1.0 / 3.0) * x * r * r * r);
    return x * r * r;
}

/// Linear RGB to the positive, rescaled XYB the metric works in.
fn xyb(lin: *const Planes, out: *Planes) void {
    const bias: f32 = 0.0037930732552754493;
    const cb = splat(0.15595420054924863); // cube root of the bias
    const n = lin.stride * lin.h;
    var i: usize = 0;
    while (i < n) : (i += N) {
        const r: V = lin.p[0][i..][0..N].*;
        const g: V = lin.p[1][i..][0..N].*;
        const b: V = lin.p[2][i..][0..N].*;
        const l = cbrt(splat(0.30) * r + splat(0.622) * g + splat(0.078) * b + splat(bias)) - cb;
        const m = cbrt(splat(0.23) * r + splat(0.692) * g + splat(0.078) * b + splat(bias)) - cb;
        const s = cbrt(splat(0.24342268924547819) * r + splat(0.20476744424496821) * g + splat(1 - 0.24342268924547819 - 0.20476744424496821) * b + splat(bias)) - cb;
        const y = splat(0.5) * (l + m);
        out.p[0][i..][0..N].* = splat(7) * (l - m) + splat(0.42);
        out.p[1][i..][0..N].* = y + splat(0.01);
        out.p[2][i..][0..N].* = s - y + splat(0.55);
    }
}

fn halve(a: Allocator, in: *const Planes) !Planes {
    const out: Planes = try .init(a, (in.w + 1) / 2, (in.h + 1) / 2);
    for (in.p, out.p) |s, d| for (0..out.h) |y| {
        const u = s[2 * y * in.stride ..][0..in.w];
        const v = s[@min(2 * y + 1, in.h - 1) * in.stride ..][0..in.w];
        const o = d[y * out.stride ..][0..out.stride];
        for (o[0..out.w], 0..) |*q, x| {
            const x1 = @min(2 * x + 1, in.w - 1);
            q.* = 0.25 * (u[2 * x] + u[x1] + v[2 * x] + v[x1]);
        }
        @memset(o[out.w..], 0);
    };
    return out;
}

const radius = 5;
const kernel: [radius + 1]f32 = blk: {
    var k: [radius + 1]f64 = undefined;
    var sum: f64 = 0;
    for (&k, 0..) |*x, i| {
        x.* = @exp(-@as(f64, i * i) / (2 * 1.5 * 1.5));
        sum += if (i == 0) x.* else 2 * x.*;
    }
    var r: [radius + 1]f32 = undefined;
    for (k, &r) |x, *o| o.* = @floatCast(x / sum);
    break :blk r;
};

/// Gaussian blur (sigma 1.5) of the product of two planes; outside the image everything is zero.
/// `y` may be null for a plain blur of `x`.
fn blur(gpa: Allocator, x: []align(32) const f32, y: ?[]align(32) const f32, w: usize, h: usize, stride: usize, out: []align(32) f32) !void {
    const pad = 16; // zeros on both sides of a row, at least `radius`
    const buf = try gpa.alloc(f32, (stride + 2 * pad) * (2 * radius + 1) + stride);
    defer gpa.free(buf);
    @memset(buf, 0);
    const width = stride + 2 * pad;
    const sum = buf[width * (2 * radius + 1) ..];
    // Horizontally blurred rows go through a ring of 2r+1 lines, each blurred vertically when complete.
    for (0..h + radius) |yy| {
        const line = buf[(yy % (2 * radius + 1)) * width ..][0..width];
        if (yy < h) {
            const row = line[pad..][0..stride];
            const a = x[yy * stride ..][0..stride];
            for (sum[0..w], 0..) |*q, i| q.* = if (y) |b| a[i] * b[yy * stride + i] else a[i];
            for (sum[w..stride]) |*q| q.* = 0;
            horizontal(sum[0..stride], w, row);
        } else @memset(line, 0);
        if (yy < radius) continue;
        const c = yy - radius;
        const o = out[c * stride ..][0..stride];
        var i: usize = 0;
        while (i < stride) : (i += N) {
            const at = struct {
                inline fn f(bf: []const f32, wd: usize, line_no: usize, k: usize) V {
                    return bf[(line_no % (2 * radius + 1)) * wd + pad + k ..][0..N].*;
                }
            }.f;
            var s = splat(kernel[0]) * at(buf, width, c, i);
            inline for (1..radius + 1) |k| {
                // Lines above the image are still zero in the ring during the first rows.
                const above = if (c >= k) at(buf, width, c - k, i) else splat(0);
                s += splat(kernel[k]) * (above + at(buf, width, c + k, i));
            }
            o[i..][0..N].* = s;
        }
    }
}

fn horizontal(in: []const f32, w: usize, out: []f32) void {
    var i: usize = 0;
    while (i < w) {
        if (i >= radius and i + N + radius <= in.len) {
            var s = splat(kernel[0]) * @as(V, in[i..][0..N].*);
            inline for (1..radius + 1) |k| s += splat(kernel[k]) * (@as(V, in[i - k ..][0..N].*) + @as(V, in[i + k ..][0..N].*));
            out[i..][0..N].* = s;
            i += N;
        } else {
            var s = kernel[0] * in[i];
            for (1..radius + 1) |k| s += kernel[k] * ((if (i >= k) in[i - k] else 0) + (if (i + k < w) in[i + k] else 0));
            out[i] = s;
            i += 1;
        }
    }
    for (out[w..]) |*q| q.* = 0;
}

const Scale = struct { x: Planes, mu: Planes, sq: Planes };

/// An image prepared for comparison, so that a reference can be scored against many candidates.
pub const Prepared = struct {
    s: [scales]Scale,
    n: usize,

    /// Memory comes from `arena`.
    fn init(gpa: Allocator, arena: Allocator, px: []const Rgba, w: usize, h: usize, background: f32) !Prepared {
        var lin: Planes = try .init(arena, w, h);
        var lut: [256]f32 = undefined;
        for (&lut, 0..) |*o, i| o.* = toLinear(@as(f32, @floatFromInt(i)) / 255);
        // Finer, with interpolation, for blended values.
        var fine: [1026]f32 = undefined;
        for (&fine, 0..) |*o, i| o.* = toLinear(@as(f32, @floatFromInt(i)) / 1024);
        for (0..h) |y| {
            for (px[y * w ..][0..w], 0..) |p, x| {
                const a = @as(f32, @floatFromInt(p[3])) / 255;
                inline for (0..3) |c| lin.p[c][y * lin.stride + x] = if (p[3] == 255) lut[p[c]] else v: {
                    const t = (a * @as(f32, @floatFromInt(p[c])) / 255 + (1 - a) * background) * 1024;
                    const i: usize = @intFromFloat(t);
                    break :v fine[i] + (fine[i + 1] - fine[i]) * (t - @floor(t));
                };
            }
            for (lin.p) |p| @memset(p[y * lin.stride + w ..][0 .. lin.stride - w], 0);
        }
        var r: Prepared = .{ .s = undefined, .n = 0 };
        while (r.n < scales and lin.w >= least_side and lin.h >= least_side) : (r.n += 1) {
            const s = &r.s[r.n];
            for ([_]*Planes{ &s.x, &s.mu, &s.sq }) |p| p.* = try .init(arena, lin.w, lin.h);
            xyb(&lin, &s.x);
            const Ctx = struct { gpa: Allocator, s: *Scale };
            try par.each(6, Ctx{ .gpa = gpa, .s = s }, struct {
                fn f(c: Ctx, i: usize) anyerror!void {
                    const x = &c.s.x;
                    const q = x.p[i % 3];
                    if (i < 3) try blur(c.gpa, q, null, x.w, x.h, x.stride, c.s.mu.p[i]) else try blur(c.gpa, q, q, x.w, x.h, x.stride, c.s.sq.p[i % 3]);
                }
            }.f);
            if (r.n + 1 < scales) lin = try halve(arena, &lin);
        }
        return r;
    }
};

fn toLinear(v: f32) f32 {
    return if (v <= 0.04045) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
}

/// Mean and 4-norm of each of the three error maps of one channel at one scale.
fn compare(gpa: Allocator, a: *const Scale, b: *const Scale, c: usize) ![6]f64 {
    const w = a.x.w;
    const stride = a.x.stride;
    const cross = try gpa.alignedAlloc(f32, .@"32", stride * a.x.h);
    defer gpa.free(cross);
    try blur(gpa, a.x.p[c], b.x.p[c], w, a.x.h, stride, cross);
    var sums: [6]f64 = @splat(0);
    for (0..a.x.h) |y| {
        var acc: [6]V = @splat(splat(0));
        var i: usize = 0;
        while (i < w) : (i += N) {
            const k = y * stride + i;
            const m1: V = a.mu.p[c][k..][0..N].*;
            const m2: V = b.mu.p[c][k..][0..N].*;
            const x1: V = a.x.p[c][k..][0..N].*;
            const x2: V = b.x.p[c][k..][0..N].*;
            const s11: V = a.sq.p[c][k..][0..N].*;
            const s22: V = b.sq.p[c][k..][0..N].*;
            const s12: V = cross[k..][0..N].*;
            const dm = m1 - m2;
            const num = (splat(1) - dm * dm) * (splat(2) * (s12 - m1 * m2) + splat(0.0009));
            const den = (s11 - m1 * m1) + (s22 - m2 * m2) + splat(0.0009);
            const e = (splat(1) + @abs(x2 - m2)) / (splat(1) + @abs(x1 - m1)) - splat(1);
            const live = @as(@Vector(N, u32), std.simd.iota(u32, N)) < @as(@Vector(N, u32), @splat(@intCast(@min(w - i, N))));
            const d = [3]V{ fl.max(splat(1) - num / den, splat(0)), fl.max(e, splat(0)), fl.max(-e, splat(0)) };
            inline for (0..3) |j| {
                const v = @select(f32, live, d[j], splat(0));
                acc[2 * j] += v;
                acc[2 * j + 1] += v * v * v * v;
            }
        }
        for (acc, &sums) |v, *s| s.* += @reduce(.Add, v);
    }
    const n: f64 = @floatFromInt(w * a.x.h);
    for (&sums, 0..) |*s, j| s.* = if (j % 2 == 0) s.* / n else std.math.sqrt(std.math.sqrt(s.* / n));
    return sums;
}

fn scorePrepared(gpa: Allocator, a: *const Prepared, b: *const Prepared) !f64 {
    var out: [3 * scales][6]f64 = undefined;
    const Ctx = struct { gpa: Allocator, a: *const Prepared, b: *const Prepared, out: *[3 * scales][6]f64 };
    try par.each(3 * a.n, Ctx{ .gpa = gpa, .a = a, .b = b, .out = &out }, struct {
        fn f(c: Ctx, i: usize) anyerror!void {
            c.out[i] = try compare(c.gpa, &c.a.s[i / 3], &c.b.s[i / 3], i % 3);
        }
    }.f);
    var sum: f64 = 0;
    for (0..3) |c| for (0..scales) |s| for (0..2) |n| for (0..3) |map| {
        const have = @min(s, a.n - 1);
        sum += weights[((c * scales + s) * 2 + n) * 3 + map] * out[3 * have + c][2 * map + n];
    };
    sum *= 0.9562382616834844;
    sum = 2.326765642916932 * sum - 0.020884521182843837 * sum * sum + 6.248496625763138e-05 * sum * sum * sum;
    return if (sum > 0) 100 - 10 * std.math.pow(f64, sum, 0.6276336467831387) else 100;
}

/// What transparent images are shown on.
const gray_levels = [_]f32{ 0.1, 0.9 };

/// Images need at least this width and height.
pub const least_side = 8;

/// A reference image to score candidates against.
pub const Reference = struct {
    arena: std.heap.ArenaAllocator,
    w: usize,
    h: usize,
    /// On a dark and a light background; only the first is used for opaque images.
    on: [2]Prepared,
    backgrounds: usize,

    pub fn init(gpa: Allocator, px: []const Rgba, w: usize, h: usize) !Reference {
        var r: Reference = .{ .arena = .init(gpa), .w = w, .h = h, .on = undefined, .backgrounds = 1 };
        errdefer r.arena.deinit();
        for (px) |p| if (p[3] != 255) {
            r.backgrounds = 2;
            break;
        };
        for (r.on[0..r.backgrounds], gray_levels[0..r.backgrounds]) |*q, bg| q.* = try .init(gpa, r.arena.allocator(), px, w, h, bg);
        return r;
    }
    pub fn deinit(r: *Reference) void {
        r.arena.deinit();
    }
    pub fn score(r: *const Reference, gpa: Allocator, px: []const Rgba) !f64 {
        var low: f64 = 100;
        for (r.on[0..r.backgrounds], gray_levels[0..r.backgrounds]) |*q, bg| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const b: Prepared = try .init(gpa, arena.allocator(), px, r.w, r.h, bg);
            low = @min(low, try scorePrepared(gpa, q, &b));
        }
        return low;
    }
};

test "scores" {
    const gpa = std.testing.allocator;
    var a: [64 * 48]Rgba = undefined;
    for (&a, 0..) |*p, i| p.* = .{ @truncate(i % 64 * 4), @truncate(i / 64 * 5), 90, 255 };
    var r: Reference = try .init(gpa, &a, 64, 48);
    defer r.deinit();
    try std.testing.expectApproxEqAbs(100, try r.score(gpa, &a), 1e-3);
    var last: f64 = 100;
    for ([_]u8{ 2, 8, 32 }) |step| {
        var b = a;
        for (&b) |*p| for (p[0..3]) |*x| {
            x.* = x.* / step * step;
        };
        const s = try r.score(gpa, &b);
        try std.testing.expect(s < last);
        last = s;
    }
    try std.testing.expect(last < 60);
}

const weights = [108]f64{
    0.0,                   0.0007376606707406586, 0.0,                0.0,                    0.0007793481682867309,  0.0,
    0.0,                   0.0004371155730107379, 0.0,                1.1041726426657346,     0.00066284834129271,    0.00015231632783718752,
    0.0,                   0.0016406437456599754, 0.0,                1.8422455520539298,     11.441172603757666,     0.0,
    0.0007989109436015163, 0.000176816438078653,  0.0,                1.8787594979546387,     10.94906990605142,      0.0,
    0.0007289346991508072, 0.9677937080626833,    0.0,                0.00014003424285435884, 0.9981766977854967,     0.00031949755934435053,
    0.0004550992113792063, 0.0,                   0.0,                0.0013648766163243398,  0.0,                    0.0,
    0.0,                   0.0,                   0.0,                7.466890328078848,      0.0,                    17.445833984131262,
    0.0006235601634041466, 0.0,                   0.0,                6.683678146179332,      0.00037724407979611296, 1.027889937768264,
    225.20515300849274,    0.0,                   0.0,                19.213238186143016,     0.0011401524586618361,  0.001237755635509985,
    176.39317598450694,    0.0,                   0.0,                24.43300999870476,      0.28520802612117757,    0.0004485436923833408,
    0.0,                   0.0,                   0.0,                34.77906344483772,      44.835625328877896,     0.0,
    0.0,                   0.0,                   0.0,                0.0,                    0.0,                    0.0,
    0.0,                   0.0008680556573291698, 0.0,                0.0,                    0.0,                    0.0,
    0.0,                   0.0005313191874358747, 0.0,                0.00016533814161379112, 0.0,                    0.0,
    0.0,                   0.0,                   0.0,                0.0004179171803251336,  0.0017290828234722833,  0.0,
    0.0020827005846636437, 0.0,                   0.0,                8.826982764996862,      23.19243343998926,      0.0,
    95.1080498811086,      0.9863978034400682,    0.9834382792465353, 0.0012286405048278493,  171.2667255897307,      0.9807858872435379,
    0.0,                   0.0,                   0.0,                0.0005130064588990679,  0.0,                    0.00010854057858411537,
};
