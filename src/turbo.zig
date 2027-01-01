//! The fastest level: one filter strategy per band of rows, picked on a sample, and greedy matching.
//! Everything runs in parallel bands that are joined into a single DEFLATE stream.
const std = @import("std");
const Allocator = std.mem.Allocator;
const png = @import("png.zig");
const reduce = @import("reduce.zig");
const search = @import("search.zig");
const df = @import("deflate.zig");
const fast = @import("fast.zig");
const par = @import("par.zig");
const checksum = @import("checksum.zig");
const BitWriter = @import("bits.zig").BitWriter;
const Image = png.Image;

/// Small bands spread the work well, and the last one has to wait for the whole image; but each costs
/// some history and a choice of filters.
pub const min_band = 64 << 10;
fn bandBytes(total: usize) usize {
    return std.math.clamp(total / 32, 96 << 10, 512 << 10);
}
/// Size of each of the two samples that decide on the filters; small bands are looked at completely.
const part_bytes = 4 << 10;
const block_tokens = 24 << 10;
/// Bytes per block where only literals are used.
const block_plain = 64 << 10;
const strategies = [_]search.Strategy{ .none, .sub, .up, .paeth, .sad };

const Band = struct {
    y0: usize,
    y1: usize,
    w: BitWriter = .{},
    /// Has blocks without compression. Those start on a whole byte, so `w` must do so as well.
    stored: bool = false,
    adler: u32 = 1,
    strategy: search.Strategy = .none,
    /// What matches at the start of the band may refer to; empty if there are none.
    history: []u8 = &.{},
    /// Opens when `strategy` is known.
    chosen: par.Gate = .{},
};

/// Buffers for one band. They pass from band to band, because fresh memory is slow.
const Scratch = struct {
    pixels: []u8,
    filters: []u8,
    buf: []u8,
    tokens: []df.Token,
    table: fast.Greedy,
};

/// The work on one image, a job per band.
pub const Encoder = struct {
    gpa: Allocator,
    im: Image,
    /// Compress just the colours of the RGBA image `im`.
    drop_alpha: bool,
    fmt: png.Format,
    bands: []Band,
    /// Rows of history before a band, plus the row above those.
    above: usize,
    idle: [64]std.atomic.Value(?*Scratch) = @splat(.init(null)),

    pub fn init(gpa: Allocator, im: *const Image, drop_alpha: bool) !Encoder {
        var fmt = im.fmt;
        if (drop_alpha) fmt.color = .rgb;
        const h: usize = fmt.h;
        const stride = fmt.rowBytes() + 1;
        const n = std.math.clamp(stride * h / bandBytes(stride * h), 1, h);
        const bands = try gpa.alloc(Band, n);
        for (bands, 0..) |*b, k| b.* = .{ .y0 = h * k / n, .y1 = h * (k + 1) / n };
        return .{ .gpa = gpa, .im = im.*, .drop_alpha = drop_alpha, .fmt = fmt, .bands = bands, .above = (df.max_dist - 1) / stride + 2 };
    }
    pub fn deinit(e: *Encoder) void {
        for (e.bands) |*b| {
            b.w.deinit(e.gpa);
            e.gpa.free(b.history);
        }
        e.gpa.free(e.bands);
        for (&e.idle) |*x| if (x.load(.acquire)) |s| e.discard(s);
    }

    fn borrow(e: *Encoder) !*Scratch {
        for (&e.idle) |*x| if (x.swap(null, .acquire)) |s| return s;
        const rows = (e.fmt.h - 1) / e.bands.len + 1 + e.above;
        const rb = e.fmt.rowBytes();
        const s = try e.gpa.create(Scratch);
        errdefer e.gpa.destroy(s);
        s.pixels = if (e.drop_alpha) try e.gpa.alloc(u8, rows * rb) else &.{};
        errdefer e.gpa.free(s.pixels);
        s.filters = try e.gpa.alloc(u8, rows);
        errdefer e.gpa.free(s.filters);
        s.buf = try e.gpa.alloc(u8, rows * (rb + 1));
        errdefer e.gpa.free(s.buf);
        s.tokens = try e.gpa.alloc(df.Token, block_tokens);
        return s;
    }
    fn giveBack(e: *Encoder, s: *Scratch) void {
        for (&e.idle) |*x| if (x.cmpxchgStrong(null, s, .release, .monotonic) == null) return;
        e.discard(s);
    }
    fn discard(e: *Encoder, s: *Scratch) void {
        e.gpa.free(s.pixels);
        e.gpa.free(s.filters);
        e.gpa.free(s.buf);
        e.gpa.free(s.tokens);
        e.gpa.destroy(s);
    }

    /// Instead of [`run`], when the result no longer matters: the next band may wait for this one.
    pub fn skip(e: *Encoder, k: usize) void {
        e.bands[k].chosen.open();
    }

    /// Compress band `k`. Needs the pixels up to its end, and the preceding jobs started.
    /// Returns false if there was alpha that must not be dropped.
    pub fn run(e: *Encoder, k: usize) !bool {
        const b = &e.bands[k];
        defer b.chosen.open();
        const s = try e.borrow();
        defer e.giveBack(s);
        // Work on a small image of the band and the rows above that matter.
        const top = b.y0 -| e.above;
        const rb = e.fmt.rowBytes();
        var im: Image = .{ .fmt = e.fmt, .data = undefined };
        im.fmt.h = @intCast(b.y1 - top);
        if (e.drop_alpha) {
            im.data = s.pixels[0 .. (b.y1 - top) * rb];
            if (!reduce.dropAlpha(e.im.data[top * e.im.fmt.rowBytes() .. b.y1 * e.im.fmt.rowBytes()], im.data)) return false;
        } else im.data = e.im.data[top * rb .. b.y1 * rb];
        var f: search.Filtered = .{ .im = &im, .filters = s.filters[0..im.fmt.h], .buf = s.buf[0 .. im.fmt.h * (rb + 1)] };
        const y0 = b.y0 - top;
        const matches = try choose(e.gpa, &f, y0, &b.strategy);
        b.chosen.open();
        // The end of the band before serves as history.
        if (k > 0 and matches) {
            e.bands[k - 1].chosen.wait();
            // The first row of the image has nothing above, all others need the row before.
            try search.apply(e.gpa, e.bands[k - 1].strategy, &f, @intFromBool(top > 0), y0);
            const a = y0 * (rb + 1);
            b.history = try e.gpa.dupe(u8, f.buf[a -| df.max_dist..a]);
        }
        try encodeBand(e.gpa, b, s, f.buf, y0 * (rb + 1), matches, k + 1 == e.bands.len);
        return true;
    }

    /// Join the bands into a zlib stream owned by `gpa`, with a mark for each.
    pub fn finish(e: *const Encoder, marks: ?*df.Marks) ![]u8 {
        var total: usize = 64;
        for (e.bands) |*b| total += b.w.out.items.len + 8;
        var w: BitWriter = .{};
        errdefer w.deinit(e.gpa);
        try w.out.ensureTotalCapacity(e.gpa, total);
        w.put(0x0178, 16);
        var adler: u32 = 1;
        for (e.bands) |*b| {
            if (marks) |m| try m.add(e.gpa, w.pos(), b.y0 * (e.fmt.rowBytes() + 1), b.history);
            if (b.stored and w.n != 0) df.putEmpty(&w);
            w.append(&b.w);
            adler = checksum.adlerJoin(adler, b.adler, (b.y1 - b.y0) * (e.fmt.rowBytes() + 1));
        }
        w.alignByte();
        std.mem.writeInt(u32, w.out.addManyAsArrayAssumeCapacity(4), adler, .big);
        return w.out.toOwnedSlice(e.gpa);
    }
};

/// Compress `im` into a zlib stream owned by `gpa`.
pub fn encode(gpa: Allocator, im: *const Image, marks: ?*df.Marks) ![]u8 {
    var e: Encoder = try .init(gpa, im, false);
    defer e.deinit();
    try par.each(e.bands.len, &e, struct {
        fn f(x: *Encoder, k: usize) anyerror!void {
            _ = try x.run(k);
        }
    }.f);
    return e.finish(marks);
}

/// Filter the rows from `y0` on with the best strategy. Returns whether looking for matches is worth it.
fn choose(gpa: Allocator, f: *search.Filtered, y0: usize, best: *search.Strategy) !bool {
    const h = f.filters.len;
    const rows = h - y0;
    const stride = f.buf.len / h;
    // Score every strategy on a few stretches of rows (or on everything when that is little).
    const parts: usize = if (rows * stride > 9 * part_bytes) 2 else 1;
    const per = if (parts == 1 and rows * stride <= 9 * part_bytes) rows else @min(@max(part_bytes / stride, 2), rows);
    var best_bits = std.math.inf(f64);
    var matches = true;
    for (strategies) |s| {
        var bits: f64 = 0;
        var matched: usize = 0;
        var seen: usize = 0;
        for (0..parts) |i| {
            const a = y0 + (rows - per) * (2 * i + 1) / (2 * parts);
            const b = @min(a + per, h);
            try search.apply(gpa, s, f, a, b);
            const q = try fast.quick(gpa, f.buf[a * stride .. b * stride]);
            bits += q.bits;
            matched += q.matched;
            seen += (b - a) * stride;
        }
        if (bits < best_bits) {
            best_bits = bits;
            best.* = s;
            matches = matched * 32 > seen;
        }
    }
    try search.apply(gpa, best.*, f, y0, h);
    return matches;
}

/// Compress `d[a..]`, using what precedes it as history.
fn encodeBand(gpa: Allocator, b: *Band, s: *Scratch, d: []const u8, a: usize, matches: bool, last: bool) !void {
    b.adler = checksum.adler32(d[a..]);
    var i = a;
    if (matches) {
        s.table.reset();
        s.table.warm(d, a -| df.max_dist, a);
    }
    while (i < d.len) {
        var f: df.Freq = .{};
        var tokens: []df.Token = &.{};
        const start = i;
        if (matches) {
            const n, i = s.table.run(d, i, d.len, s.tokens, &f);
            tokens = s.tokens[0..n];
        } else {
            i = @min(i + block_plain, d.len);
            df.countBytes(d[start..i], &f);
        }
        const block: df.Block = .{ .start = start, .end = i, .tokens = tokens, .freq = f, .code = .best(&f, 0) };
        b.stored = b.stored or df.isStored(&block);
        try df.writeBlock(gpa, d, &block, last and i == d.len, &b.w);
    }
}
