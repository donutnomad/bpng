//! PNG container: parsing, pixel decoding and writing.
const std = @import("std");
const Allocator = std.mem.Allocator;
const inflate = @import("inflate.zig");
const filter = @import("filter.zig");
const checksum = @import("checksum.zig");
const par = @import("par.zig");

pub const signature = "\x89PNG\r\n\x1a\n";

pub const Error = error{ NotPng, BadChunk, BadCrc, BadHeader, BadPalette, BadFilter, MissingData, TooLarge } || inflate.Error;

pub const ColorType = enum(u8) {
    gray = 0,
    rgb = 2,
    indexed = 3,
    gray_alpha = 4,
    rgba = 6,

    pub fn channels(c: ColorType) usize {
        return switch (c) {
            .gray, .indexed => 1,
            .gray_alpha => 2,
            .rgb => 3,
            .rgba => 4,
        };
    }
};

/// Pixel layout of an image.
pub const Format = struct {
    w: u32,
    h: u32,
    color: ColorType,
    depth: u8,

    pub fn bitsPerPixel(f: Format) usize {
        return f.color.channels() * f.depth;
    }
    /// Distance to the "left" byte used by the filters.
    pub fn bpp(f: Format) usize {
        return @max(f.bitsPerPixel() / 8, 1);
    }
    pub fn rowBytes(f: Format) usize {
        return (@as(usize, f.w) * f.bitsPerPixel() + 7) / 8;
    }
    fn valid(f: Format) bool {
        const ok = switch (f.color) {
            .gray => f.depth == 1 or f.depth == 2 or f.depth == 4 or f.depth == 8 or f.depth == 16,
            .indexed => f.depth == 1 or f.depth == 2 or f.depth == 4 or f.depth == 8,
            else => f.depth == 8 or f.depth == 16,
        };
        return ok and f.w > 0 and f.h > 0 and f.w < 1 << 31 and f.h < 1 << 31;
    }
};

/// A decoded image: packed rows without filter bytes, never interlaced.
pub const Image = struct {
    fmt: Format,
    data: []u8,
    /// RGBA palette for indexed images.
    palette: []const [4]u8 = &.{},
    /// Colour key (`tRNS`) for gray and RGB images, in sample units.
    key: ?[3]u16 = null,
    /// Row filters of the source file, when they are known to fit this representation.
    filters: ?[]const u8 = null,
};

pub const Chunk = struct {
    name: [4]u8,
    data: []const u8,

    pub fn is(c: *const Chunk, n: *const [4]u8) bool {
        return std.mem.eql(u8, &c.name, n);
    }
    pub fn critical(c: *const Chunk) bool {
        return c.name[0] & 32 == 0;
    }
};

/// Parsed file structure. Slices point into the input.
pub const File = struct {
    fmt: Format,
    interlaced: bool,
    chunks: []Chunk,
    /// Concatenated IDAT payload.
    idat: []const u8,
    animated: bool,
};

pub fn parse(arena: Allocator, d: []const u8) Error!File {
    if (d.len < 8 or !std.mem.eql(u8, d[0..8], signature)) return error.NotPng;
    var chunks: std.ArrayList(Chunk) = .empty;
    var i: usize = 8;
    var idats: usize = 0;
    var total: usize = 0;
    var ended = false;
    while (!ended) {
        if (d.len - i < 12) return error.MissingData;
        const len = std.mem.readInt(u32, d[i..][0..4], .big);
        if (len > d.len - i - 12) return error.Truncated;
        const body = d[i + 4 ..][0 .. 4 + len];
        const c: Chunk = .{ .name = body[0..4].*, .data = body[4..] };
        if (checksum.crc32(0, body) != std.mem.readInt(u32, d[i + 8 + len ..][0..4], .big)) return error.BadCrc;
        for (c.name) |x| if (!std.ascii.isAlphabetic(x)) return error.BadChunk;
        try chunks.append(arena, c);
        if (c.is("IDAT")) {
            idats += 1;
            total += len;
        }
        ended = c.is("IEND");
        i += 12 + len;
    }
    const cs = chunks.items;
    if (!cs[0].is("IHDR") or cs[0].data.len != 13) return error.BadHeader;
    const h = cs[0].data;
    if (h[10] != 0 or h[11] != 0 or h[12] > 1) return error.BadHeader;
    const fmt: Format = .{
        .w = std.mem.readInt(u32, h[0..4], .big),
        .h = std.mem.readInt(u32, h[4..8], .big),
        .color = std.enums.fromInt(ColorType, h[9]) orelse return error.BadHeader,
        .depth = h[8],
    };
    if (!fmt.valid()) return error.BadHeader;
    if (idats == 0) return error.MissingData;
    var f: File = .{ .fmt = fmt, .interlaced = h[12] == 1, .chunks = cs, .idat = "", .animated = false };
    var buf: std.ArrayList(u8) = .empty;
    if (idats > 1) try buf.ensureTotalCapacityPrecise(arena, total);
    for (cs) |*c| {
        if (c.is("acTL")) f.animated = true;
        if (c.is("IDAT")) if (idats == 1) {
            f.idat = c.data;
        } else buf.appendSliceAssumeCapacity(c.data);
    }
    if (idats > 1) f.idat = buf.items;
    return f;
}

fn find(cs: []const Chunk, name: *const [4]u8) ?[]const u8 {
    for (cs) |*c| if (c.is(name)) return c.data;
    return null;
}

const adam7 = [7][4]u5{ .{ 0, 0, 8, 8 }, .{ 4, 0, 8, 8 }, .{ 0, 4, 4, 8 }, .{ 2, 0, 4, 4 }, .{ 0, 2, 2, 4 }, .{ 1, 0, 2, 2 }, .{ 0, 1, 1, 2 } };

/// Refuse images whose decoded size exceeds this many bytes.
pub var max_decoded: usize = if (@sizeOf(usize) < 8) 1 << 29 else 4 << 30;

/// Decode pixel data for `fmt` from a zlib stream; `filters` receives the row filters if given.
pub fn decodePixels(arena: Allocator, fmt: Format, interlaced: bool, z: []const u8, filters: ?[]u8) Error![]u8 {
    const rb = fmt.rowBytes();
    const h: usize = fmt.h;
    const size = std.math.mul(usize, rb + 1, h) catch return error.TooLarge;
    if (size > max_decoded) return error.TooLarge;
    var expect = size;
    if (interlaced) {
        expect = 0;
        for (adam7) |p| {
            const s = passFormat(fmt, p) orelse continue;
            expect += (s.rowBytes() + 1) * s.h;
        }
    }
    // DEFLATE cannot expand more than about 1032:1; reject absurd headers before allocating.
    if (expect / 1040 > z.len) return error.Truncated;
    if (!interlaced and size >= Stages.small) {
        var s: Stages = try .init(arena, z, fmt, filters);
        try s.run(Alone{}, 0);
        clearUnused(fmt, s.out);
        return s.out;
    }
    const raw = try arena.alloc(u8, expect + inflate.slack);
    try inflate.zlib(z, raw, expect);
    if (!interlaced) {
        if (filters) |fs| for (fs, 0..) |*f, y| {
            f.* = raw[y * (rb + 1)];
        };
        try unfilter(arena, raw, raw, fmt);
        clearUnused(fmt, raw[0 .. rb * h]);
        return raw[0 .. rb * h];
    }
    const out = try arena.alloc(u8, rb * h);
    @memset(out, 0);
    var r: usize = 0;
    const bits = fmt.bitsPerPixel();
    for (adam7) |p| {
        const s = passFormat(fmt, p) orelse continue;
        const srb = s.rowBytes();
        const src = raw[r..][0 .. (srb + 1) * s.h];
        r += src.len;
        try unfilter(arena, src, src, s);
        for (0..s.h) |y| {
            const sr = src[y * srb ..][0..srb];
            const dr = out[(p[1] + y * p[3]) * rb ..][0..rb];
            for (0..s.w) |x| {
                const dx = p[0] + x * p[2];
                if (bits >= 8) {
                    const k = bits / 8;
                    @memcpy(dr[dx * k ..][0..k], sr[x * k ..][0..k]);
                } else {
                    const sh: u3 = @intCast(8 - bits - x * bits % 8);
                    const v = (sr[x * bits / 8] >> sh) & @as(u8, @intCast((@as(u32, 1) << @intCast(bits)) - 1));
                    dr[dx * bits / 8] |= v << @intCast(8 - bits - dx * bits % 8);
                }
            }
        }
    }
    return out;
}

fn passFormat(f: Format, p: [4]u5) ?Format {
    var s = f;
    s.w = (f.w + p[2] - 1 -| p[0]) / p[2];
    s.h = (f.h + p[3] - 1 -| p[1]) / p[3];
    return if (s.w == 0 or s.h == 0) null else s;
}

/// Decoding as a pipeline: one thread inflates into a few small buffers, a second one takes the rows
/// from there, undoes their filters and stores them, and others can start on the finished rows.
/// Small buffers stay in the cache, unlike a complete copy of the filtered data.
const Stages = struct {
    z: []const u8,
    fmt: Format,
    /// Finished rows go here.
    out: []u8,
    filters: ?[]u8,
    ring: []u8,
    /// Twice the number of buffers handed over, plus one after the last.
    full: par.Progress = .{},
    ends: [slots]usize = undefined,
    /// Buffers emptied.
    empty: par.Progress = .{},
    /// Held by whoever is emptying buffers.
    busy: std.atomic.Value(bool) = .init(false),
    /// Row being pieced together from two or more buffers.
    part: []u8,
    have: usize = 0,
    y: usize = 0,
    sum: u32 = 1,
    want_sum: u32 = 0,
    bad_data: ?Error = null,
    bad_rows: ?Error = null,

    const slots = 6;
    const piece = 128 << 10;
    const slot_len = inflate.window + piece + inflate.slack;
    /// Below this size threads cost more than they save.
    const small = 192 << 10;

    fn init(arena: Allocator, z: []const u8, fmt: Format, filters: ?[]u8) Allocator.Error!Stages {
        const rb = fmt.rowBytes();
        return .{
            .z = z,
            .fmt = fmt,
            .out = try arena.alloc(u8, rb * fmt.h),
            .filters = filters,
            .ring = try arena.alloc(u8, slots * slot_len),
            .part = try arena.alloc(u8, rb + 1),
        };
    }

    /// `follower.run(i)` is called for `i < jobs`; see [`decodeWith`].
    fn run(s: *Stages, follower: anytype, jobs: usize) Error!void {
        const Ctx = struct { s: *Stages, f: @TypeOf(follower) };
        try @as(Error!void, @errorCast(par.each(2 + jobs, Ctx{ .s = s, .f = follower }, struct {
            fn f(c: Ctx, i: usize) anyerror!void {
                switch (i) {
                    0 => c.s.inflateAll(c.f),
                    1 => {
                        var seen: u32 = 0;
                        while (seen & 1 == 0) {
                            seen = c.s.full.next(seen);
                            while (c.s.busy.swap(true, .acquire)) std.atomic.spinLoopHint();
                            c.s.drain(c.f);
                            c.s.busy.store(false, .release);
                        }
                        c.f.end(c.s.failure() == null);
                    },
                    else => try c.f.run(i - 2),
                }
            }
        }.f)));
        if (s.failure()) |e| return e;
    }

    fn failure(s: *const Stages) ?Error {
        if (s.bad_data) |e| return e;
        if (s.bad_rows) |e| return e;
        return if (s.sum != s.want_sum) error.Checksum else null;
    }

    fn slot(s: *Stages, k: usize) [*]u8 {
        return s.ring[k % slots * slot_len ..].ptr;
    }

    fn inflateAll(s: *Stages, follower: anytype) void {
        const Sink = struct {
            s: *Stages,
            f: @TypeOf(follower),
            fn hand(c: @This(), n: usize, last: u1) u32 {
                const k = c.s.full.v.load(.monotonic) / 2;
                c.s.ends[k % slots] = n;
                c.s.full.set(2 * (k + 1) + last);
                return k;
            }
            pub fn next(c: @This(), n: usize) [*]u8 {
                const k = c.hand(n, 0);
                while (true) {
                    const e = c.s.empty.v.load(.acquire);
                    if (k + 1 - e < slots) break;
                    // All full. Empty them here if the other thread is not at it (there may be none).
                    if (c.s.busy.swap(true, .acquire)) {
                        _ = c.s.empty.next(e);
                    } else {
                        c.s.drain(c.f);
                        c.s.busy.store(false, .release);
                    }
                }
                const to = c.s.slot(k + 1);
                @memcpy(to[0..inflate.window], c.s.slot(k)[n - inflate.window ..][0..inflate.window]);
                return to;
            }
            pub fn end(c: @This(), n: usize) void {
                _ = c.hand(n, 1);
            }
        };
        s.want_sum = inflate.stream(s.z, s.slot(0), (s.fmt.rowBytes() + 1) * s.fmt.h, inflate.window + piece, Sink{ .s = s, .f = follower }) catch |e| {
            s.bad_data = e;
            s.full.set(s.full.v.load(.monotonic) | 1);
            return;
        };
    }

    /// Process all full buffers.
    fn drain(s: *Stages, follower: anytype) void {
        while (true) {
            const k = s.empty.v.load(.monotonic);
            if (k == s.full.v.load(.acquire) / 2) return;
            // The first buffer has no history in front.
            const d = s.slot(k)[if (k == 0) 0 else inflate.window..s.ends[k % slots]];
            if (s.bad_rows == null) s.take(d) catch |e| {
                s.bad_rows = e;
            };
            if (s.bad_rows == null) follower.rows(s.y);
            s.empty.set(k + 1);
        }
    }

    fn take(s: *Stages, all: []const u8) Error!void {
        s.sum = checksum.adlerJoin(s.sum, checksum.adler32(all), all.len);
        const stride = s.part.len;
        var d = all;
        while (d.len > 0) {
            if (s.have == 0 and d.len >= stride) {
                try s.row(d[0..stride]);
                d = d[stride..];
                continue;
            }
            const k = @min(stride - s.have, d.len);
            @memcpy(s.part[s.have..][0..k], d[0..k]);
            d = d[k..];
            s.have += k;
            if (s.have == stride) {
                try s.row(s.part);
                s.have = 0;
            }
        }
    }

    fn row(s: *Stages, src: []const u8) Error!void {
        const rb = src.len - 1;
        const dst = s.out[s.y * rb ..][0..rb];
        @memcpy(dst, src[1..]);
        const f = src[0];
        if (s.filters) |fs| fs[s.y] = f;
        if (s.y > 0) {
            if (!filter.undo(f, dst, s.out[(s.y - 1) * rb ..][0..rb], s.fmt.bpp())) return error.BadFilter;
        } else {
            // Above the first row there are zeros. `src` may be `part`, but is no longer needed.
            @memset(s.part, 0);
            if (!filter.undo(f, dst, s.part[1..], s.fmt.bpp())) return error.BadFilter;
        }
        s.y += 1;
    }
};

const Alone = struct {
    fn rows(_: Alone, _: usize) void {}
    fn end(_: Alone, _: bool) void {}
    fn run(_: Alone, _: usize) anyerror!void {}
};

/// Undo row filters, compacting rows (dropping filter bytes) towards the start of `out`, which may be `raw`.
fn unfilter(arena: Allocator, raw: []const u8, out: []u8, fmt: Format) Error!void {
    const rb = fmt.rowBytes();
    const zero = try arena.alloc(u8, rb);
    @memset(zero, 0);
    var prev: []const u8 = zero;
    for (0..fmt.h) |y| {
        const f = raw[y * (rb + 1)];
        const dst = out[y * rb ..][0..rb];
        @memmove(dst, raw[y * (rb + 1) + 1 ..][0..rb]);
        if (!filter.undo(f, dst, prev, fmt.bpp())) return error.BadFilter;
        prev = dst;
    }
}

/// Palette and transparency for the file's colour type.
pub fn readColors(arena: Allocator, f: *const File, im: *Image) Error!void {
    const trns = find(f.chunks, "tRNS");
    switch (f.fmt.color) {
        .indexed => {
            const p = find(f.chunks, "PLTE") orelse return error.BadPalette;
            if (p.len % 3 != 0 or p.len == 0 or p.len > 768) return error.BadPalette;
            const pal = try arena.alloc([4]u8, p.len / 3);
            for (pal, 0..) |*e, i| e.* = .{ p[3 * i], p[3 * i + 1], p[3 * i + 2], 255 };
            if (trns) |t| {
                if (t.len > pal.len) return error.BadPalette;
                for (t, pal[0..t.len]) |a, *e| e[3] = a;
            }
            im.palette = pal;
        },
        .gray, .rgb => if (trns) |t| {
            const n = f.fmt.color.channels();
            if (t.len != 2 * n) return error.BadPalette;
            var k: [3]u16 = @splat(0);
            for (k[0..n], 0..) |*x, i| x.* = std.mem.readInt(u16, t[2 * i ..][0..2], .big);
            im.key = k;
        },
        else => {},
    }
}

/// Bits after the last pixel of a row may have any value; nothing else should have to care.
fn clearUnused(fmt: Format, data: []u8) void {
    const used = fmt.w * fmt.bitsPerPixel() % 8;
    if (used == 0) return;
    const rb = fmt.rowBytes();
    var i = rb - 1;
    while (i < data.len) : (i += rb) data[i] &= @as(u8, 0xff) << @intCast(8 - used);
}

/// Decode the default image completely.
pub fn decode(arena: Allocator, f: *const File) Error!Image {
    const filters = if (f.interlaced) null else try arena.alloc(u8, f.fmt.h);
    var im: Image = .{ .fmt = f.fmt, .data = try decodePixels(arena, f.fmt, f.interlaced, f.idat, filters), .filters = filters };
    try readColors(arena, f, &im);
    return im;
}

/// Like [`decode`], while other threads already work on the rows that are done. `follower` has
/// `begin(*const Image) !usize`, the number of jobs it wants (called only if the image suits this);
/// `rows(n)`, called whenever the first `n` rows are ready; `end(ok)`, called when no more will come;
/// and `run(i)`, which does one job and may wait for rows. It may fail with OutOfMemory only.
pub fn decodeWith(arena: Allocator, f: *const File, follower: anytype) Error!Image {
    const rb = f.fmt.rowBytes();
    const size = std.math.mul(usize, rb + 1, f.fmt.h) catch return error.TooLarge;
    if (f.interlaced or size < Stages.small or size > max_decoded or size / 1040 > f.idat.len) return decode(arena, f);
    const filters = try arena.alloc(u8, f.fmt.h);
    var s: Stages = try .init(arena, f.idat, f.fmt, filters);
    var im: Image = .{ .fmt = f.fmt, .data = s.out, .filters = filters };
    try readColors(arena, f, &im);
    try s.run(follower, try follower.begin(&im));
    clearUnused(f.fmt, im.data); // below 8 bits nobody has started on the rows yet
    return im;
}

// ------------------------------------------------------------------------------------------------
// Writing

pub const Writer = struct {
    gpa: Allocator,
    out: std.ArrayList(u8) = .empty,

    pub fn chunk(w: *Writer, name: *const [4]u8, parts: []const []const u8) Allocator.Error!void {
        var n: usize = 0;
        for (parts) |p| n += p.len;
        try w.out.ensureUnusedCapacity(w.gpa, n + 12);
        std.mem.writeInt(u32, w.out.addManyAsArrayAssumeCapacity(4), @intCast(n), .big);
        const s = w.out.items.len;
        w.out.appendSliceAssumeCapacity(name);
        for (parts) |p| w.out.appendSliceAssumeCapacity(p);
        const c = checksum.crc32(0, w.out.items[s..]);
        std.mem.writeInt(u32, w.out.addManyAsArrayAssumeCapacity(4), c, .big);
    }

    pub fn header(w: *Writer, f: Format) Allocator.Error!void {
        try w.out.appendSlice(w.gpa, signature);
        var h: [13]u8 = @splat(0);
        std.mem.writeInt(u32, h[0..4], f.w, .big);
        std.mem.writeInt(u32, h[4..8], f.h, .big);
        h[8] = f.depth;
        h[9] = @backingInt(f.color);
        try w.chunk("IHDR", &.{&h});
    }

    /// PLTE and tRNS as required by the image.
    pub fn palette(w: *Writer, im: *const Image) Allocator.Error!void {
        if (im.fmt.color == .indexed) {
            var p: [768]u8 = undefined;
            var t: [256]u8 = undefined;
            var nt: usize = 0;
            for (im.palette, 0..) |e, i| {
                p[3 * i ..][0..3].* = e[0..3].*;
                t[i] = e[3];
                if (e[3] != 255) nt = i + 1;
            }
            try w.chunk("PLTE", &.{p[0 .. 3 * im.palette.len]});
            if (nt > 0) try w.chunk("tRNS", &.{t[0..nt]});
        } else if (im.key) |k| {
            var t: [6]u8 = undefined;
            for (k, 0..) |x, i| std.mem.writeInt(u16, t[2 * i ..][0..2], x, .big);
            try w.chunk("tRNS", &.{t[0 .. 2 * im.fmt.color.channels()]});
        }
    }
};
