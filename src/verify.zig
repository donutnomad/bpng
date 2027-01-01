//! Proof that a finished file shows the right picture.
//!
//! Decoding goes from front to back, but the encoder knows where DEFLATE blocks start. The pieces in
//! between are decoded side by side, each after the history that the encoder claims for it, and that
//! claim is compared with what the pieces before really contain. If all agree, a decoder that starts
//! at the front gets the same data. Undoing the row filters works likewise: every band of rows takes
//! the row above from the encoder, and the band before checks it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const png = @import("png.zig");
const df = @import("deflate.zig");
const par = @import("par.zig");
const inflate = @import("inflate.zig");
const filter = @import("filter.zig");
const reduce = @import("reduce.zig");
const checksum = @import("checksum.zig");
const Image = png.Image;

/// What the encoder says about its result. Nothing here is trusted.
pub const Claims = struct {
    /// The pixels in the file's representation; with `alpha_left` they are RGBA and the file is RGB.
    im: *const Image,
    alpha_left: bool = false,
    marks: []const df.Mark = &.{},
};

const band_bytes = 128 << 10;

/// Whether `file` decodes to the pixels of `im`. With `alpha`, transparent pixels may differ in colour.
pub fn shows(gpa: Allocator, im: *const Image, file: []const u8, alpha: bool, claims: Claims) !bool {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const f = try png.parse(arena, file);
    if (f.fmt.w != im.fmt.w or f.fmt.h != im.fmt.h) return false;
    const h: usize = f.fmt.h;
    const stride = f.fmt.rowBytes() + 1;
    var c: Check = .{ .gpa = gpa, .z = f.idat, .im = im, .alpha = alpha, .claims = claims, .size = stride * h, .got = undefined };
    c.bands = std.math.clamp(c.size / band_bytes, 1, h);
    if (claims.marks.len < 2 or f.interlaced or !std.meta.eql(f.fmt, claims.im.fmt)) {
        c.got = try png.decode(arena, &f);
    } else {
        c.got = .{ .fmt = f.fmt, .data = &.{} };
        try png.readColors(arena, &f, &c.got);
        c.raw = try gpa.alloc(u8, c.size);
        c.sums = try arena.alloc(u32, claims.marks.len);
    }
    defer gpa.free(c.raw);
    if (c.raw.len > 0) {
        const marks = claims.marks;
        const z = c.z;
        if (marks[0].bit != 16 or marks[0].at != 0 or z.len < 6 or z[0] != 0x78 or (@as(u32, z[0]) * 256 + z[1]) % 31 != 0 or z[1] & 32 != 0) return false;
        try par.each(marks.len, &c, Check.piece);
        var sum: u32 = 1;
        for (marks, c.sums, 0..) |*m, s, k| {
            if (!std.mem.eql(u8, m.history, c.raw[m.at - m.history.len .. m.at])) return false;
            sum = checksum.adlerJoin(sum, s, c.end(k) - m.at);
        }
        if (sum != std.mem.readInt(u32, z[z.len - 4 ..][0..4], .big)) return false;
    }
    try par.each(c.bands, &c, Check.rows);
    return !c.differs.load(.monotonic);
}

const Check = struct {
    gpa: Allocator,
    z: []const u8,
    im: *const Image,
    alpha: bool,
    claims: Claims,
    /// Bytes of filtered rows.
    size: usize,
    bands: usize = 1,
    /// The filtered rows, when they are decoded in pieces, with their checksums.
    raw: []u8 = &.{},
    sums: []u32 = &.{},
    /// The file's image. Without `raw` its data is complete.
    got: Image,
    differs: std.atomic.Value(bool) = .init(false),

    fn end(c: *const Check, k: usize) usize {
        return if (k + 1 < c.claims.marks.len) c.claims.marks[k + 1].at else c.size;
    }

    fn piece(c: *Check, k: usize) anyerror!void {
        const m = &c.claims.marks[k];
        const to = c.end(k);
        if (to < m.at or to > c.size or m.history.len > m.at) return error.BadZlib;
        const n = m.history.len;
        const buf = try c.gpa.alloc(u8, n + (to - m.at) + inflate.slack);
        defer c.gpa.free(buf);
        @memcpy(buf[0..n], m.history);
        try inflate.part(c.z, m.bit, if (k + 1 < c.claims.marks.len) c.claims.marks[k + 1].bit else null, buf, n, to - m.at);
        const d = buf[n..][0 .. to - m.at];
        c.sums[k] = checksum.adler32(d);
        @memcpy(c.raw[m.at..to], d);
    }

    fn rows(c: *Check, k: usize) anyerror!void {
        const h: usize = c.im.fmt.h;
        const y0 = h * k / c.bands;
        const y1 = h * (k + 1) / c.bands;
        const rb = c.got.fmt.rowBytes();
        var arena_state: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var got = c.got;
        got.fmt.h = @intCast(y1 - y0);
        if (c.raw.len > 0) {
            got.data = try arena.alloc(u8, rb * (y1 - y0));
            const claim = try arena.alloc(u8, rb);
            if (y0 > 0) c.claimed(y0 - 1, claim) else @memset(claim, 0);
            var above: []const u8 = claim;
            for (y0..y1) |y| {
                const src = c.raw[y * (rb + 1) ..][0 .. rb + 1];
                const dst = got.data[(y - y0) * rb ..][0..rb];
                @memcpy(dst, src[1..]);
                if (!filter.undo(src[0], dst, above, got.fmt.bpp())) return error.BadFilter;
                above = dst;
            }
            // The next band relies on this.
            if (y1 < h) {
                const last = try arena.alloc(u8, rb);
                c.claimed(y1 - 1, last);
                if (!std.mem.eql(u8, last, above)) return c.differs.store(true, .monotonic);
            }
        } else got.data = c.got.data[y0 * rb .. y1 * rb];
        var want = c.im.*;
        want.fmt.h = got.fmt.h;
        want.data = want.data[y0 * want.fmt.rowBytes() .. y1 * want.fmt.rowBytes()];
        if (!try same(arena, &want, &got, c.alpha)) c.differs.store(true, .monotonic);
    }

    /// Row `y` of the file's image, according to the encoder.
    fn claimed(c: *const Check, y: usize, out: []u8) void {
        const n = if (c.claims.alpha_left) @as(usize, c.im.fmt.w) * 4 else out.len;
        const row = c.claims.im.data[y * n ..][0..n];
        if (c.claims.alpha_left) _ = reduce.dropAlpha(row, out) else @memcpy(out, row);
    }
};

/// Whether two images of the same size show the same pixels.
fn same(arena: Allocator, a: *const Image, b: *const Image, alpha: bool) !bool {
    if (!alpha and a.fmt.color == b.fmt.color and a.fmt.depth == b.fmt.depth and a.fmt.color != .indexed and a.key == null and b.key == null) {
        return std.mem.eql(u8, a.data, b.data);
    }
    if (a.fmt.depth < 8 and a.fmt.depth == b.fmt.depth) return samePacked(a, b, alpha);
    if (a.fmt.depth <= 8 and b.fmt.depth <= 8) {
        for (try reduce.toRgba(arena, a.*), try reduce.toRgba(arena, b.*)) |x, y| {
            if (@as(u32, @bitCast(x)) != @as(u32, @bitCast(y)) and !(alpha and x[3] == 0 and y[3] == 0)) return false;
        }
        return true;
    }
    for (0..@as(usize, a.fmt.w) * a.fmt.h) |i| {
        const x = wide(a, i);
        const y = wide(b, i);
        if (!std.mem.eql(u16, &x, &y) and !(alpha and x[3] == 0 and y[3] == 0)) return false;
    }
    return true;
}

/// The same for two images with equally many, less than 8 bits per pixel: every pair of bytes is
/// looked into just once.
fn samePacked(a: *const Image, b: *const Image, alpha: bool) bool {
    const d: usize = a.fmt.depth;
    const ca = reduce.sampleColors(a);
    const cb = reduce.sampleColors(b);
    const top = (@as(usize, 1) << @intCast(d)) - 1;
    var equal: [16]u16 = @splat(0); // by samples of `a`, a bit for each of `b`
    for (equal[0 .. top + 1], ca[0 .. top + 1]) |*e, x| for (cb[0 .. top + 1], 0..) |y, v| {
        if (std.mem.eql(u8, &x, &y) or (alpha and x[3] == 0 and y[3] == 0)) e.* |= @as(u16, 1) << @intCast(v);
    };
    var known: [65536 / 64]u64 = @splat(0); // pairs of bytes that show the same
    const rb = a.fmt.rowBytes();
    const rest = @as(usize, a.fmt.w) * d % 8;
    for (0..a.fmt.h) |y| for (a.data[y * rb ..][0..rb], b.data[y * rb ..][0..rb], 1..) |x, z, n| {
        const k = @as(usize, x) << 8 | z;
        if (known[k / 64] >> @intCast(k % 64) & 1 != 0) continue;
        const used = if (n == rb and rest > 0) rest else 8;
        var i: usize = 0;
        while (i < used) : (i += d) {
            const sh: u3 = @intCast(8 - d - i);
            if (equal[x >> sh & top] >> @intCast(z >> sh & top) & 1 == 0) return false;
        }
        if (used == 8) known[k / 64] |= @as(u64, 1) << @intCast(k % 64);
    };
    return true;
}

/// Pixel `i` as 16-bit RGBA (images of 8 or 16 bits per sample).
fn wide(im: *const Image, i: usize) [4]u16 {
    const n = im.fmt.color.channels();
    var s: [4]u16 = undefined;
    for (0..n) |k| s[k] = if (im.fmt.depth == 16) std.mem.readInt(u16, im.data[2 * (i * n + k) ..][0..2], .big) else im.data[i * n + k];
    const keyed = if (im.key) |k| std.mem.eql(u16, s[0..n], k[0..n]) else false;
    if (im.fmt.depth == 8) for (s[0..n]) |*x| {
        x.* *= 257;
    };
    const a: u16 = if (n == 2) s[1] else if (n == 4) s[3] else if (keyed) 0 else 65535;
    return if (n < 3) .{ s[0], s[0], s[0], a } else .{ s[0], s[1], s[2], a };
}
