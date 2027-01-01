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
    if (o.first and im.fmt.color.channels() == 1) if (try if (im.fmt.depth < 8) repack(arena, im, o) else recode(arena, im, o)) |r| return arena.dupe(Image, &.{r});
    const px = try toRgba(arena, im);
    if (o.alpha) for (px) |*p| if (p[3] == 0) {
        p.* = @splat(0);
    };
    const codes: ?[]const u8 = if (im.fmt.color.channels() == 1 and im.fmt.depth == 8) im.data else null;
    return fromRgba(arena, px, codes, im.fmt.w, im.fmt.h, o, if (im.fmt.color == .indexed) im.palette else &.{});
}

/// Colours that the samples of a gray or indexed image stand for.
pub fn sampleColors(im: *const Image) [256]Rgba {
    var lut: [256]Rgba = @splat(.{ 0, 0, 0, 255 });
    const top = (@as(u32, 1) << @intCast(im.fmt.depth)) - 1;
    if (im.fmt.color == .indexed) {
        @memcpy(lut[0..im.palette.len], im.palette);
    } else for (lut[0 .. top + 1], 0..) |*e, v| {
        const g: u8 = @intCast(v * (255 / top));
        e.* = .{ g, g, g, if (im.key != null and im.key.?[0] == v) 0 else 255 };
    }
    return lut;
}

/// What [`convert`] would put first for an image of less than 8 bits per pixel, without unpacking it:
/// whole bytes are translated through a table. Null if the bit depth has to change or a colour key must
/// be found.
fn repack(arena: Allocator, im: Image, o: Options) !?Image {
    const d: usize = im.fmt.depth;
    const per = 8 / d;
    const w: usize = im.fmt.w;
    const rb = im.fmt.rowBytes();
    const rest = w % per; // pixels in the last byte, if it is not full
    const full = w / per;
    const top = (@as(usize, 1) << @intCast(d)) - 1;
    var lut = sampleColors(&im);
    if (o.alpha) for (&lut) |*c| if (c[3] == 0) {
        c.* = @splat(0);
    };
    const sample = struct {
        inline fn at(b: usize, depth: usize, i: usize) usize {
            return b >> @intCast(8 - depth - i * depth) & (@as(usize, 1) << @intCast(depth)) - 1;
        }
    };
    var sets: [256]u16 = @splat(0);
    for (&sets, 0..) |*m, b| for (0..per) |i| {
        m.* |= @as(u16, 1) << @intCast(sample.at(b, d, i));
    };
    // Which samples occur, and the colours in order of appearance.
    const all: u16 = @intCast((@as(u32, 1) << @intCast(top + 1)) - 1);
    var seen: u16 = 0;
    var t: Colors = .{};
    var at: [16]u8 = @splat(0); // colour of each sample
    rows: for (0..im.fmt.h) |y| {
        const row = im.data[y * rb ..][0..rb];
        var i: usize = 0;
        while (i < rb) : (i += 1) {
            // Look at many bytes at once as long as nothing new turns up.
            if (i == full or sets[row[i]] & ~seen != 0) {
                for (0..if (i == full) rest else per) |k| {
                    const v = sample.at(row[i], d, k);
                    if (seen >> @intCast(v) & 1 != 0) continue;
                    seen |= @as(u16, 1) << @intCast(v);
                    at[v] = @intCast(t.put(lut[v]).?);
                }
                if (seen == all) break :rows;
            }
        }
    }
    const look = traits(t.list[0..t.n]);
    if (look.key == null and look.clear and o.alpha) return null;
    var r = im;
    r.key = null;
    r.palette = &.{};
    var to: [16]u8 = @splat(0); // new sample for each old one
    const lo = if (look.gray and (look.solid or look.key != null)) grayDepth(t.list[0..t.n], look.key) else 8;
    if (lo < 8) {
        if (lo != d) return null;
        const div: u8 = @intCast(255 / top);
        r.fmt.color = .gray;
        if (look.key) |k| r.key = .{ k[0] / div, 0, 0 };
        for (0..top + 1) |v| to[v] = t.list[at[v]][0] / div;
    } else {
        if (d != @as(usize, if (t.n <= 2) 1 else if (t.n <= 4) 2 else 4)) return null;
        r.fmt.color = .indexed;
        var order: [16]u8 = undefined;
        for (order[0..t.n], 0..) |*x, i| x.* = @intCast(i);
        std.sort.block(u8, order[0..t.n], Order{ .t = &t, .by = .luma }, Order.less);
        const pal = try arena.alloc(Rgba, t.n);
        var index: [16]u8 = undefined;
        for (order[0..t.n], pal, 0..) |c, *e, i| {
            index[c] = @intCast(i);
            e.* = t.list[c];
        }
        r.palette = pal;
        for (0..top + 1) |v| to[v] = index[at[v]];
    }
    var table: [256]u8 = @splat(0);
    var same = true;
    for (&table, 0..) |*x, b| {
        for (0..per) |i| {
            const v = sample.at(b, d, i);
            if (seen >> @intCast(v) & 1 != 0) x.* |= to[v] << @intCast(8 - d - i * d);
        }
    }
    for (0..top + 1) |v| same = same and (seen >> @intCast(v) & 1 == 0 or to[v] == v);
    if (same) return r; // the decoder has cleared unused bits
    r.data = try arena.alloc(u8, im.data.len);
    for (r.data, im.data) |*x, b| x.* = table[b];
    if (rest > 0) {
        const mask = @as(u8, 0xff) << @intCast(8 - rest * d);
        for (0..im.fmt.h) |y| r.data[y * rb + rb - 1] &= mask;
    }
    return r;
}

/// The same for 8-bit images with one channel.
fn recode(arena: Allocator, im: Image, o: Options) !?Image {
    var lut = sampleColors(&im);
    if (o.alpha) for (&lut) |*c| if (c[3] == 0) {
        c.* = @splat(0);
    };
    var counts: [4][256]u32 = @splat(@splat(0));
    var i: usize = 0;
    while (i + 4 <= im.data.len) : (i += 4) inline for (0..4) |k| {
        counts[k][im.data[i + k]] += 1;
    };
    while (i < im.data.len) : (i += 1) counts[0][im.data[i]] += 1;
    var left: usize = 0;
    for (0..256) |v| left += @intFromBool(counts[0][v] | counts[1][v] | counts[2][v] | counts[3][v] != 0);
    // Colours in order of appearance.
    const t = try arena.create(Colors);
    t.* = .{};
    var at: [256]u8 = @splat(0);
    var seen: [256]bool = @splat(false);
    i = 0;
    while (left > 0) : (i += 1) {
        const v = im.data[i];
        if (seen[v]) continue;
        seen[v] = true;
        left -= 1;
        at[v] = @intCast(t.put(lut[v]).?);
    }
    const look = traits(t.list[0..t.n]);
    if (look.key == null and look.clear and o.alpha) return null;
    var r = im;
    r.key = null;
    r.palette = &.{};
    var to: [256]u8 = undefined;
    const lo = if (look.gray and (look.solid or look.key != null) and t.n <= 16) grayDepth(t.list[0..t.n], look.key) else 8;
    if (lo < 8) {
        const div: u8 = @intCast(255 / ((@as(u32, 1) << @intCast(lo)) - 1));
        r.fmt.color = .gray;
        r.fmt.depth = lo;
        if (look.key) |k| r.key = .{ k[0] / div, 0, 0 };
        for (&to, at) |*x, c| x.* = t.list[c][0] / div;
    } else {
        r.fmt.color = .indexed;
        r.fmt.depth = if (t.n <= 2) 1 else if (t.n <= 4) 2 else if (t.n <= 16) 4 else 8;
        var order: [256]u8 = undefined;
        for (order[0..t.n], 0..) |*x, k| x.* = @intCast(k);
        std.sort.block(u8, order[0..t.n], Order{ .t = t, .by = .luma }, Order.less);
        const pal = try arena.alloc(Rgba, t.n);
        var index: [256]u8 = undefined;
        for (order[0..t.n], pal, 0..) |c, *e, k| {
            index[c] = @intCast(k);
            e.* = t.list[c];
        }
        r.palette = pal;
        for (&to, at) |*x, c| x.* = index[c];
    }
    var same = r.fmt.depth == 8;
    for (to, seen, 0..) |x, s, v| same = same and (!s or x == v);
    if (same) return r;
    const v = try arena.alloc(u8, im.data.len);
    for (v, im.data) |*x, b| x.* = to[b];
    r.data = if (r.fmt.depth < 8) try pack(arena, v, im.fmt.w, im.fmt.h, r.fmt.depth) else v;
    return r;
}

const Traits = struct {
    gray: bool,
    solid: bool,
    /// Transparency is all or nothing, and there is just one transparent colour or `key` is null.
    clear: bool,
    /// The transparent colour, if no opaque pixel has it.
    key: ?Rgba,
};

fn traits(colors: []const Rgba) Traits {
    var or_diff: u8 = 0; // r^g | r^b over all colours
    var min_a: u8 = 255;
    var mid_a = false;
    var clear: ?Rgba = null; // the only transparent colour
    var clears = true; // ... if there is just one
    for (colors) |p| {
        or_diff |= (p[0] ^ p[1]) | (p[0] ^ p[2]);
        min_a = @min(min_a, p[3]);
        if (p[3] != 255) {
            if (p[3] == 0) {
                if (clear) |c| clears = clears and @as(u32, @bitCast(c)) == @as(u32, @bitCast(p)) else clear = p;
            } else mid_a = true;
        }
    }
    // Colour key: usable when transparency is all-or-nothing and its colour is not used opaquely.
    var r: Traits = .{ .gray = or_diff == 0, .solid = min_a == 255, .clear = min_a != 255 and !mid_a and clears, .key = null };
    if (r.clear) {
        const c = clear.?;
        r.key = c;
        for (colors) |p| if (p[3] == 255 and p[0] == c[0] and p[1] == c[1] and p[2] == c[2]) {
            r.key = null;
            break;
        };
    }
    return r;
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
            const lut = sampleColors(&im);
            const rb = im.fmt.rowBytes();
            switch (im.fmt.depth) {
                inline 1, 2, 4 => |depth| {
                    // Whole bytes at a time.
                    const per = 8 / depth;
                    const table = try arena.create([256][per]Rgba);
                    for (table, 0..) |*e, b| for (e, 0..) |*p, i| {
                        p.* = lut[b >> @intCast(8 - depth - i * depth) & ((1 << depth) - 1)];
                    };
                    for (0..h) |y| {
                        const row = d[y * rb ..][0..rb];
                        const out = px[y * w ..][0..w];
                        for (row[0 .. w / per], 0..) |b, i| out[i * per ..][0..per].* = table[b];
                        const rest = w % per;
                        if (rest > 0) @memcpy(out[w - rest ..], table[row[rb - 1]][0..rest]);
                    }
                },
                else => for (px, d[0 .. w * h]) |*p, v| {
                    p.* = lut[v];
                },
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
        const n = 16;
        const V = @Vector(n, u32);
        var i: usize = 0;
        break :blk while (i < px.len) {
            const p = px[i];
            const li = t.put(p) orelse break false;
            const from = i;
            // Runs of one colour are common where there are few.
            const all: V = @splat(@bitCast(p));
            while (i + n <= px.len) : (i += n) {
                const eq = @as(V, @bitCast(px[i..][0..n].*)) == all;
                idx[i..][0..n].* = @splat(@intCast(li));
                if (!@reduce(.And, eq)) {
                    i += @ctz(~@as(u16, @bitCast(eq)));
                    break;
                }
            } else while (i < px.len and @as(u32, @bitCast(px[i])) == @as(u32, @bitCast(p))) : (i += 1) idx[i] = @intCast(li);
            t.count[li] += @intCast(i - from);
        } else true;
    };

    const look = traits(if (few) t.list[0..t.n] else px);
    const gray = look.gray;
    const solid = look.solid;
    const key = if (look.key == null and look.clear and o.alpha) unusedColor(px, gray) else look.key;

    // Indexed first: when it applies it usually wins.
    const with_a = !solid and key == null;
    const lo = if (few and gray and !with_a and t.n <= 16) grayDepth(t.list[0..t.n], key) else 8;
    if (few and !(o.first and lo < 8)) try indexed(arena, &out, t, idx, w, h, o, orig);
    if (few and o.first and lo == 8) return out.items; // nothing goes in front of it

    const color: png.ColorType = if (gray) (if (with_a) .gray_alpha else .gray) else (if (with_a) .rgba else .rgb);
    var im: Image = .{ .fmt = .{ .w = w, .h = h, .color = color, .depth = 8 }, .data = undefined };
    if (key) |k| im.key = if (gray) .{ k[0], 0, 0 } else .{ k[0], k[1], k[2] };
    if (lo < 8) {
        const div: u8 = @intCast(255 / ((@as(u32, 1) << @intCast(lo)) - 1));
        var map: [256]u8 = undefined;
        for (t.list[0..t.n], map[0..t.n]) |c, *x| x.* = (if (c[3] == 0) key.?[0] else c[0]) / div;
        const v = try arena.alloc(u8, px.len);
        for (idx, v) |x, *q| q.* = map[x];
        var pk = im;
        pk.fmt.depth = lo;
        if (pk.key) |*k| k[0] /= div;
        pk.data = try pack(arena, v, w, h, lo);
        try out.insert(arena, 0, pk);
        if (o.first) return out.items;
    }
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

/// The lowest depth that can hold these shades of gray, with `key` in place of the transparent ones.
fn grayDepth(colors: []const Rgba, key: ?Rgba) u8 {
    var r: u8 = 1;
    for (colors) |c| {
        const v = if (c[3] == 0 and key != null) key.?[0] else c[0];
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
    switch (depth) {
        inline 1, 2, 4 => |d| {
            const per = 8 / d;
            const W = @Int(.unsigned, 8 * per);
            // Moves sample i from byte i to its place in the topmost byte.
            const gather: W = comptime blk: {
                var m: W = 0;
                for (0..per) |i| m |= @as(W, 1) << @intCast((8 * per - d * (i + 1)) - 8 * i);
                break :blk m;
            };
            for (0..h) |y| {
                const in = v[y * w ..][0..w];
                const o = out[y * rb ..][0..rb];
                for (o[0 .. w / per], 0..) |*x, i| x.* = @intCast(std.mem.readInt(W, in[i * per ..][0..per], .little) *% gather >> (8 * per - 8));
                if (w % per > 0) {
                    var x: u8 = 0;
                    for (in[w / per * per ..], 0..) |s, i| x |= s << @intCast(8 - d - i * d);
                    o[rb - 1] = x;
                }
            }
        },
        else => unreachable,
    }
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
