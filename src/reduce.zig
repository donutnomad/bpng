//! Lossless changes of pixel representation: bit depth, gray, alpha, colour key and palettes.
const std = @import("std");
const Allocator = std.mem.Allocator;
const png = @import("png.zig");
const Image = png.Image;

pub const Rgba = [4]u8;

pub const Options = struct {
    /// Colour under fully transparent pixels may change.
    alpha: bool = false,
    /// Try more palette orders and unpacked low-depth variants.
    thorough: bool = false,
    /// Only the first candidate is wanted; the others may be missing.
    first: bool = false,
};

/// Equivalent images worth compressing, most promising first. The input's own data may be reused.
pub fn candidates(arena: Allocator, im: Image, o: Options) ![]Image {
    const r = try convert(arena, im, o);
    // The source's filters are a useful starting point for whichever result has its exact rows.
    for (r) |*c| {
        const same = c.fmt.color == im.fmt.color and c.fmt.depth == im.fmt.depth and std.mem.eql(u8, c.data, im.data);
        c.filters = if (same) im.filters else null;
    }
    return r;
}

/// Whether a sample of rows already proves that no smaller representation exists: there are colours,
/// more than a palette holds, and transparency that neither a colour key nor an opaque format can express.
fn irreducible(arena: Allocator, im: Image, o: Options) !bool {
    const n = im.fmt.color.channels();
    if (im.fmt.depth != 8 or n < 3 or im.key != null or (n == 4 and o.alpha)) return false;
    const t = try arena.create(Colors);
    t.* = .{};
    const rb = im.fmt.rowBytes();
    const step = @max(im.fmt.h / 64, 1);
    var gray = true;
    var few = true;
    var simple = n == 4;
    var y: usize = 0;
    while (y < im.fmt.h) : (y += step) {
        const row = im.data[y * rb ..][0..rb];
        var i: usize = 0;
        while (i < rb) : (i += n) {
            const p: Rgba = .{ row[i], row[i + 1], row[i + 2], if (n == 4) row[i + 3] else 255 };
            gray = gray and p[0] == p[1] and p[0] == p[2];
            simple = simple and (p[3] == 0 or p[3] == 255);
            if (few and t.put(p) == null) few = false;
        }
        if (!gray and !few and !simple) return true;
    }
    return false;
}

/// Predicts, while an image is still being decoded, what [`candidates`] will make of it.
pub const Proof = struct {
    im: Image,
    t: *Colors,
    seen: usize = 0,
    gray: bool = true,
    few: bool = true,
    /// Neither partial transparency nor, in `solid`, any at all.
    simple: bool,
    solid: bool,

    pub const Kind = enum {
        /// Certain: nothing smaller can hold the image.
        same,
        /// Likely: it is opaque, and RGB will do.
        solid,
    };

    pub fn possible(im: *const Image, alpha: bool) bool {
        const n = im.fmt.color.channels();
        return im.fmt.depth == 8 and n >= 3 and im.key == null and (n == 3 or !alpha);
    }
    pub fn init(arena: Allocator, im: *const Image) !Proof {
        const t = try arena.create(Colors);
        t.* = .{};
        const rgba = im.fmt.color == .rgba;
        return .{ .im = im.*, .t = t, .simple = rgba, .solid = rgba };
    }
    /// What the first `h` rows say; null while they leave it open.
    pub fn kind(p: *Proof, h: usize) ?Kind {
        const n = p.im.fmt.color.channels();
        const rb = p.im.fmt.rowBytes();
        const d = p.im.data[p.seen * rb .. h * rb];
        p.seen = h;
        var i: usize = 0;
        var last: u32 = 0;
        while (i < d.len and (p.gray or p.few)) : (i += n) {
            if (n == 4) {
                // Runs of one colour are common where this takes long.
                const V = @Vector(8, u32);
                while (i + 32 <= d.len and @reduce(.And, @as(V, @bitCast(d[i..][0..32].*)) == @as(V, @splat(last)))) i += 32;
                if (i == d.len) break;
            }
            const c: Rgba = .{ d[i], d[i + 1], d[i + 2], if (n == 4) d[i + 3] else 255 };
            if (@as(u32, @bitCast(c)) == last) continue;
            last = @bitCast(c);
            p.gray = p.gray and c[0] == c[1] and c[0] == c[2];
            if (p.few and p.t.put(c) == null) p.few = false;
        }
        if (p.simple) {
            i = 3;
            while (i < d.len) : (i += 4) if (d[i] != 255) {
                p.solid = false;
                if (d[i] != 0) {
                    p.simple = false;
                    break;
                }
            };
        }
        if (p.gray or p.few) return null;
        return if (!p.simple) .same else if (p.solid) .solid else null;
    }
};

/// Copy the colours of RGBA pixels as RGB. Returns whether all are opaque.
pub fn dropAlpha(rgba: []const u8, rgb: []u8) bool {
    const s = std.mem.bytesAsSlice([4]u8, rgba);
    const o = std.mem.bytesAsSlice([3]u8, rgb);
    var a: u8 = 255;
    for (s, o) |p, *q| {
        q.* = p[0..3].*;
        a &= p[3];
    }
    return a == 255;
}

fn convert(arena: Allocator, im: Image, o: Options) ![]Image {
    if (try irreducible(arena, im, o)) return arena.dupe(Image, &.{im});
    if (im.fmt.depth == 16) {
        const r = try narrow(arena, im);
        if (r.fmt.depth == 16) return arena.dupe(Image, &.{r});
        return convert(arena, r, o);
    }
    const px = try toRgba(arena, im);
    if (o.alpha) for (px) |*p| if (p[3] == 0) {
        p.* = @splat(0);
    };
    const codes: ?[]const u8 = if (im.fmt.color.channels() == 1 and im.fmt.depth == 8) im.data else null;
    return fromRgba(arena, px, codes, im.fmt.w, im.fmt.h, o, if (im.fmt.color == .indexed) im.palette else &.{});
}

/// 16-bit images: drop to 8 bits when lossless, otherwise remove redundant channels.
fn narrow(arena: Allocator, im: Image) !Image {
    const d = im.data;
    const n = im.fmt.color.channels();
    var low = true;
    var i: usize = 0;
    while (i < d.len) : (i += 2) low = low and d[i] == d[i + 1];
    var r = im;
    if (low) {
        r.fmt.depth = 8;
        r.data = try arena.alloc(u8, d.len / 2);
        for (r.data, 0..) |*o, k| o.* = d[2 * k];
        if (im.key) |k| {
            // A key that no 8-bit sample can equal never matched anything.
            for (k[0..n]) |x| if (x >> 8 != x & 255) {
                r.key = null;
            };
            if (r.key) |*q| for (q) |*x| {
                x.* &= 255;
            };
        }
        return r;
    }
    const alpha = n == 2 or n == 4;
    var gray = n >= 3;
    var solid = alpha;
    i = 0;
    while (i < d.len) : (i += 2 * n) {
        const p = d[i..][0 .. 2 * n];
        if (gray) gray = std.mem.eql(u8, p[0..2], p[2..4]) and std.mem.eql(u8, p[0..2], p[4..6]);
        if (solid) solid = p[2 * n - 2] == 255 and p[2 * n - 1] == 255;
    }
    if (im.key) |k| gray = gray and k[0] == k[1] and k[1] == k[2];
    if (!gray and !solid) return r;
    const keep_c: usize = if (gray) 1 else @min(n, 3) - @intFromBool(n == 2) * 1;
    const colors: usize = if (n == 2) 1 else keep_c;
    const keep_a = alpha and !solid;
    r.fmt.color = if (colors == 1) (if (keep_a) .gray_alpha else .gray) else (if (keep_a) .rgba else .rgb);
    const m = r.fmt.color.channels();
    r.data = try arena.alloc(u8, d.len / n * m);
    i = 0;
    var k: usize = 0;
    while (i < d.len) : (i += 2 * n) {
        @memcpy(r.data[k..][0 .. 2 * colors], d[i..][0 .. 2 * colors]);
        k += 2 * colors;
        if (keep_a) {
            r.data[k..][0..2].* = d[i + 2 * n - 2 ..][0..2].*;
            k += 2;
        }
    }
    return r;
}

/// Expand an image of at most 8 bits per sample.
pub fn toRgba(arena: Allocator, im: Image) ![]Rgba {
    const w: usize = im.fmt.w;
    const h: usize = im.fmt.h;
    const px = try arena.alloc(Rgba, w * h);
    const d = im.data;
    switch (im.fmt.color) {
        .rgba => @memcpy(std.mem.sliceAsBytes(px), d[0 .. w * h * 4]),
        .rgb => {
            for (px, 0..) |*p, i| p.* = .{ d[3 * i], d[3 * i + 1], d[3 * i + 2], 255 };
            if (im.key) |k| for (px) |*p| {
                if (p[0] == k[0] and p[1] == k[1] and p[2] == k[2]) p[3] = 0;
            };
        },
        .gray_alpha => for (px, 0..) |*p, i| {
            p.* = .{ d[2 * i], d[2 * i], d[2 * i], d[2 * i + 1] };
        },
        .gray, .indexed => {
            var lut: [256]Rgba = @splat(.{ 0, 0, 0, 255 });
            const depth: u4 = @intCast(im.fmt.depth);
            const top = (@as(u32, 1) << depth) - 1;
            if (im.fmt.color == .indexed) {
                @memcpy(lut[0..im.palette.len], im.palette);
            } else for (lut[0 .. top + 1], 0..) |*e, v| {
                const g: u8 = @intCast(v * (255 / top));
                e.* = .{ g, g, g, if (im.key != null and im.key.?[0] == v) 0 else 255 };
            }
            const rb = im.fmt.rowBytes();
            for (0..h) |y| {
                const row = d[y * rb ..][0..rb];
                const out = px[y * w ..][0..w];
                if (depth == 8) {
                    for (out, row) |*p, v| p.* = lut[v];
                } else for (out, 0..) |*p, x| {
                    const sh: u3 = @intCast(8 - depth - x * depth % 8);
                    p.* = lut[(row[x * depth / 8] >> sh) & top];
                }
            }
        },
    }
    return px;
}

/// Small exact colour table: colours in first-appearance order plus an index lookup.
const Colors = struct {
    list: [256]Rgba = undefined,
    count: [256]u32 = @splat(0),
    n: usize = 0,
    keys: [1024]u32 = undefined,
    vals: [1024]u16 = @splat(0), // index + 1

    inline fn slot(k: u32) usize {
        return (k *% 0x9E3779B1) >> 22;
    }
    /// Index of `c`, inserting it; null when a 257th colour shows up.
    inline fn put(t: *Colors, c: Rgba) ?usize {
        const k: u32 = @bitCast(c);
        var i = slot(k);
        while (t.vals[i] != 0) : (i = (i + 1) & 1023) if (t.keys[i] == k) return t.vals[i] - 1;
        if (t.n == 256) return null;
        t.keys[i] = k;
        t.list[t.n] = c;
        t.n += 1;
        t.vals[i] = @intCast(t.n);
        return t.n - 1;
    }
};

/// `codes`, if any, holds one byte per pixel that determines its colour. `orig` is the source's palette.
pub fn fromRgba(arena: Allocator, px: []const Rgba, codes: ?[]const u8, w: u32, h: u32, o: Options, orig: []const Rgba) ![]Image {
    var out: std.ArrayList(Image) = .empty;
    var t: *Colors = try arena.create(Colors);
    t.* = .{};
    const idx = try arena.alloc(u8, px.len);
    const few = if (codes) |cs| blk: {
        var map: [256]u16 = @splat(256);
        for (cs, idx, px) |c, *q, p| {
            if (map[c] == 256) map[c] = @intCast(t.put(p).?);
            q.* = @intCast(map[c]);
        }
        for (idx) |i| t.count[i] += 1;
        break :blk true;
    } else blk: {
        var last: Rgba = .{ px[0][0] ^ 1, 0, 0, 0 };
        var li: usize = 0;
        break :blk for (px, idx) |p, *q| {
            if (@as(u32, @bitCast(p)) != @as(u32, @bitCast(last))) {
                li = t.put(p) orelse break false;
                last = p;
            }
            q.* = @intCast(li);
            t.count[li] += 1;
        } else true;
    };

    var or_diff: u8 = 0; // r^g | r^b over all colours
    var min_a: u8 = 255;
    var mid_a = false;
    var clear: ?Rgba = null; // the only transparent colour
    var clears = true; // ... if there is just one
    const colors = if (few) t.list[0..t.n] else px;
    for (colors) |p| {
        or_diff |= (p[0] ^ p[1]) | (p[0] ^ p[2]);
        min_a = @min(min_a, p[3]);
        if (p[3] != 255) {
            if (p[3] == 0) {
                if (clear) |c| clears = clears and @as(u32, @bitCast(c)) == @as(u32, @bitCast(p)) else clear = p;
            } else mid_a = true;
        }
    }
    const gray = or_diff == 0;
    const solid = min_a == 255;

    // Colour key: usable when transparency is all-or-nothing and its colour is not used opaquely.
    var key: ?Rgba = null;
    if (!solid and !mid_a and clears) {
        const c = clear.?;
        key = c;
        for (colors) |p| if (p[3] == 255 and p[0] == c[0] and p[1] == c[1] and p[2] == c[2]) {
            key = null;
            break;
        };
        if (key == null and o.alpha) key = unusedColor(px, gray);
    }

    // Indexed first: when it applies it usually wins.
    if (few) try indexed(arena, &out, t, idx, w, h, o, orig);
    if (few and o.first and !(gray and t.n <= 16)) return out.items; // nothing goes in front of it

    const with_a = !solid and key == null;
    const color: png.ColorType = if (gray) (if (with_a) .gray_alpha else .gray) else (if (with_a) .rgba else .rgb);
    var im: Image = .{ .fmt = .{ .w = w, .h = h, .color = color, .depth = 8 }, .data = undefined };
    if (key) |k| im.key = if (gray) .{ k[0], 0, 0 } else .{ k[0], k[1], k[2] };
    const n = color.channels();
    im.data = try arena.alloc(u8, px.len * n);
    switch (color) {
        .rgba => @memcpy(im.data, std.mem.sliceAsBytes(px)),
        .rgb => for (px, 0..) |p, i| {
            im.data[3 * i ..][0..3].* = p[0..3].*;
        },
        .gray_alpha => for (px, 0..) |p, i| {
            im.data[2 * i ..][0..2].* = .{ p[0], p[3] };
        },
        else => for (px, im.data) |p, *q| {
            q.* = p[0];
        },
    }
    if (o.alpha) if (key) |k| for (px, 0..) |p, i| if (p[3] == 0) {
        @memcpy(im.data[i * n ..][0..n], k[0..n]);
    };
    if (color == .gray and t.n <= 16 and few) {
        const lo = grayDepth(im.data);
        if (lo < 8) {
            const div: u8 = @intCast(255 / ((@as(u32, 1) << @intCast(lo)) - 1));
            const v = try arena.alloc(u8, px.len);
            for (im.data, v) |x, *q| q.* = x / div;
            var pk = im;
            pk.fmt.depth = lo;
            if (pk.key) |*k| k[0] /= div;
            pk.data = try pack(arena, v, w, h, lo);
            try out.insert(arena, 0, pk);
        }
    }
    try out.append(arena, im);
    return out.items;
}

/// `px` in the representation of `like`, which must be able to hold every pixel.
pub fn express(arena: Allocator, px: []const Rgba, w: u32, h: u32, like: *const Image) !Image {
    var im = like.*;
    im.fmt.w = w;
    im.fmt.h = h;
    im.filters = null;
    const v = try arena.alloc(u8, px.len * im.fmt.color.channels());
    switch (im.fmt.color) {
        .indexed => {
            const t = try arena.create(Colors);
            t.* = .{};
            for (im.palette) |c| _ = t.put(c);
            for (px, v) |p, *q| q.* = @intCast(t.put(p).?);
        },
        .gray => {
            const div: u8 = @intCast(255 / ((@as(u32, 1) << @intCast(im.fmt.depth)) - 1));
            for (px, v) |p, *q| q.* = if (p[3] == 0) @intCast(im.key.?[0]) else p[0] / div;
        },
        .gray_alpha => for (px, 0..) |p, i| {
            v[2 * i ..][0..2].* = .{ p[0], p[3] };
        },
        .rgb => for (px, 0..) |p, i| {
            v[3 * i ..][0..3].* = if (p[3] == 0) .{ @intCast(im.key.?[0]), @intCast(im.key.?[1]), @intCast(im.key.?[2]) } else p[0..3].*;
        },
        .rgba => @memcpy(v, std.mem.sliceAsBytes(px)),
    }
    im.data = if (im.fmt.depth < 8) try pack(arena, v, w, h, im.fmt.depth) else v;
    return im;
}

fn grayDepth(samples: []const u8) u8 {
    var r: u8 = 1;
    for (samples) |v| {
        if (r < 2 and v != 0 and v != 255) r = 2;
        if (r < 4 and v % 85 != 0) r = 4;
        if (v % 17 != 0) return 8;
    }
    return r;
}

fn unusedColor(px: []const Rgba, gray: bool) ?Rgba {
    if (gray) {
        var seen: [256]bool = @splat(false);
        for (px) |p| if (p[3] != 0) {
            seen[p[0]] = true;
        };
        // Prefer values that still allow a low bit depth.
        for ([_]usize{ 255, 85, 17, 1 }) |step| {
            var v: usize = 0;
            while (v < 256) : (v += step) if (!seen[v]) {
                const g: u8 = @intCast(v);
                return .{ g, g, g, 0 };
            };
        }
        return null;
    }
    // Any value of (r, g=0, b=0..255) unused by opaque pixels will do.
    var r: u32 = 0;
    while (r < 256) : (r += 1) {
        var seen: [256]bool = @splat(false);
        for (px) |p| if (p[3] != 0 and p[0] == r and p[1] == 0) {
            seen[p[2]] = true;
        };
        for (seen, 0..) |s, b| if (!s) return .{ @intCast(r), 0, @intCast(b), 0 };
    }
    return null;
}

fn pack(arena: Allocator, v: []const u8, w: u32, h: u32, depth: u8) ![]u8 {
    if (depth == 8) return arena.dupe(u8, v);
    const rb = (@as(usize, w) * depth + 7) / 8;
    const out = try arena.alloc(u8, rb * h);
    @memset(out, 0);
    for (0..h) |y| for (v[y * w ..][0..w], 0..) |x, i| {
        out[y * rb + i * depth / 8] |= x << @intCast(8 - depth - i * depth % 8);
    };
    return out;
}

fn luma(c: Rgba) u32 {
    return @as(u32, c[0]) * 299 + @as(u32, c[1]) * 587 + @as(u32, c[2]) * 114;
}

const Order = struct {
    t: *const Colors,
    by: enum { luma, count },
    fn less(o: Order, a: u8, b: u8) bool {
        const x = o.t.list[a];
        const y = o.t.list[b];
        // Translucent entries first keeps tRNS short.
        if ((x[3] == 255) != (y[3] == 255)) return y[3] == 255;
        if (o.by == .count) return o.t.count[a] > o.t.count[b];
        if (x[3] != y[3]) return x[3] < y[3];
        return luma(x) < luma(y);
    }
};

fn indexed(arena: Allocator, out: *std.ArrayList(Image), t: *const Colors, idx: []const u8, w: u32, h: u32, o: Options, orig: []const Rgba) !void {
    const n = t.n;
    const depth: u8 = if (n <= 2) 1 else if (n <= 4) 2 else if (n <= 16) 4 else 8;
    var orders: [4][256]u8 = undefined;
    var k: usize = 0;
    for (0..n) |i| orders[0][i] = @intCast(i);
    std.sort.block(u8, orders[0][0..n], Order{ .t = t, .by = .luma }, Order.less);
    k = 1;
    if (n > 2 and !o.first) {
        chain(t, idx, w, &orders[k]);
        k += 1;
        if (o.thorough) {
            for (0..n) |i| orders[k][i] = @intCast(i);
            std.sort.block(u8, orders[k][0..n], Order{ .t = t, .by = .count }, Order.less);
            k += 1;
        }
        if (orig.len >= n and o.thorough) {
            var m: usize = 0;
            var used: [256]bool = @splat(false);
            for (orig) |c| for (t.list[0..n], 0..) |e, i| if (!used[i] and std.mem.eql(u8, &e, &c)) {
                used[i] = true;
                orders[k][m] = @intCast(i);
                m += 1;
                break;
            };
            if (m == n) k += 1;
        }
    }
    for (orders[0..k]) |*ord| {
        var map: [256]u8 = undefined;
        const pal = try arena.alloc(Rgba, n);
        for (ord[0..n], 0..) |c, i| {
            map[c] = @intCast(i);
            pal[i] = t.list[c];
        }
        const v = try arena.alloc(u8, idx.len);
        for (idx, v) |x, *q| q.* = map[x];
        const im: Image = .{ .fmt = .{ .w = w, .h = h, .color = .indexed, .depth = depth }, .palette = pal, .data = try pack(arena, v, w, h, depth) };
        try out.append(arena, im);
        // Unpacked indices sometimes give LZ77 better-aligned matches.
        if (depth < 8 and o.thorough and ord == &orders[0]) {
            var un = im;
            un.fmt.depth = 8;
            un.data = v;
            try out.append(arena, un);
        }
    }
}

/// Order colours so that neighbouring pixels get close indices: greedy insertion by co-occurrence
/// (Zeng's palette reordering), which suits the Sub/Up/Paeth filters.
fn chain(t: *const Colors, idx: []const u8, w: u32, out: *[256]u8) void {
    var order: [256]u8 = undefined;
    chainOrder(t.n, idx, w, &order);
    // Keep translucent entries in front so tRNS stays short.
    var k: usize = 0;
    for ([_]bool{ false, true }) |opaque_pass| for (order[0..t.n]) |c| {
        if ((t.list[c][3] == 255) == opaque_pass) {
            out[k] = c;
            k += 1;
        }
    };
}

/// The order itself: `out[k]` is the colour that gets index `k`.
pub fn chainOrder(n: usize, idx: []const u8, w: usize, out: *[256]u8) void {
    var co: [256][256]u32 = undefined;
    for (co[0..n]) |*r| @memset(r[0..n], 0);
    for (idx[1..], idx[0 .. idx.len - 1]) |a, b| co[a][b] += 1;
    if (idx.len > w) for (idx[w..], idx[0 .. idx.len - w]) |a, b| {
        co[a][b] += 1;
    };
    for (0..n) |i| for (0..i) |j| {
        const s = co[i][j] + co[j][i];
        co[i][j] = s;
        co[j][i] = s;
    };
    var ring: [512]u8 = undefined;
    var lo: usize = 256;
    var hi: usize = 257;
    var start: usize = 0;
    var count: [256]u32 = @splat(0);
    for (idx) |i| count[i] += 1;
    for (1..n) |i| if (count[i] > count[start]) {
        start = i;
    };
    ring[256] = @intCast(start);
    var left: [256]bool = @splat(true);
    left[start] = false;
    var sum: [256]u64 = undefined; // affinity to everything placed so far
    for (sum[0..n], 0..) |*s, i| s.* = co[start][i];
    for (1..n) |placed| {
        var best: usize = 0;
        var bs: i64 = -1;
        for (0..n) |i| if (left[i] and @as(i64, @intCast(sum[i])) > bs) {
            bs = @intCast(sum[i]);
            best = i;
        };
        // Put it on the end it is closer to, weighting placed colours by distance.
        var delta: i64 = 0;
        for (ring[lo..hi], 0..) |c, j| {
            delta += (@as(i64, @intCast(placed)) + 1 - 2 * (@as(i64, @intCast(j)) + 1)) * co[best][c];
        }
        if (delta > 0) {
            lo -= 1;
            ring[lo] = @intCast(best);
        } else {
            ring[hi] = @intCast(best);
            hi += 1;
        }
        left[best] = false;
        for (sum[0..n], 0..) |*s, i| s.* += co[best][i];
    }
    @memcpy(out[0..n], ring[lo..hi]);
}

fn expectSame(a: Allocator, px: []const Rgba, im: Image, alpha: bool) !void {
    const q = try toRgba(a, im);
    try std.testing.expectEqual(px.len, q.len);
    for (px, q) |x, y| if (!(alpha and x[3] == 0 and y[3] == 0)) try std.testing.expectEqual(x, y);
}

test "every candidate reproduces the pixels" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();
    for (0..200) |round| {
        const w = r.intRangeAtMost(u32, 1, 40);
        const h = r.intRangeAtMost(u32, 1, 40);
        const px = try a.alloc(Rgba, w * h);
        var pal: [300]Rgba = undefined;
        const n = ([_]usize{ 1, 2, 3, 4, 5, 16, 17, 200, 256, 257, 300 })[round % 11];
        for (&pal) |*p| {
            r.bytes(p);
            if (round & 1 != 0) p[3] = 255 else if (round & 2 != 0) p[3] = if (r.boolean()) 0 else 255;
            if (round & 4 != 0) p[0..3].* = @splat(p[0] / 17 * 17);
            if (p[3] == 0 and round & 8 != 0) p[0..3].* = .{ 9, 9, 9 };
        }
        for (px) |*p| p.* = pal[r.uintLessThan(usize, n)];
        for ([_]bool{ false, true }) |alpha| {
            const cs = try candidates(a, .{ .fmt = .{ .w = w, .h = h, .color = .rgba, .depth = 8 }, .data = std.mem.sliceAsBytes(try a.dupe(Rgba, px)) }, .{ .alpha = alpha, .thorough = true });
            for (cs) |c| try expectSame(a, px, c, alpha);
        }
    }
}
