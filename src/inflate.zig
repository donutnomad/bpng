//! Fast zlib/DEFLATE decoder. The output size is known up front (it follows from the PNG header).
const std = @import("std");
const tb = @import("tables.zig");
const huff = @import("huff.zig");
const checksum = @import("checksum.zig");

pub const Error = error{ BadZlib, Truncated, Checksum, OutOfMemory };

const lbits = 11;
const dbits = 9;
// Entry: code bits to drop (0-7), extra-bit count (8-12), flags (13-15), payload (16-30), literal flag (31).
// Literals differ: first literal (8-15), second literal (16-23), how many there are (24-25).
const one_lit: u32 = 1 << 24;
const lit_flag: u32 = 1 << 31;
const exc: u32 = 1 << 15; // end of block, sub-table or invalid
const sub: u32 = 1 << 14;
const eob: u32 = 1 << 13;

/// Primary table plus worst-case sub-tables (each sub-table is at most 2^(15-bits) entries and
/// at least one symbol longer than `bits` starts it).
fn Table(comptime bits: comptime_int, comptime syms: comptime_int) type {
    return struct { t: [(1 << bits) + syms * (1 << (15 - bits))]u32 };
}
const LitTable = Table(lbits, 288);
const DistTable = Table(dbits, 32);

fn build(lens: []const u8, comptime bits: comptime_int, comptime dist: bool, t: []u32) Error!void {
    var cnt: [16]u32 = @splat(0);
    for (lens) |l| cnt[l] += 1;
    cnt[0] = 0;
    var used: u32 = 0;
    var left: i32 = 1;
    for (cnt[1..]) |c| {
        used += c;
        left = left * 2 - @as(i32, @intCast(c));
        if (left < 0) return error.BadZlib;
    }
    if (used == 0 and !dist) return error.BadZlib;
    if (left > 0 and used > 1) return error.BadZlib;
    @memset(t[0 .. 1 << bits], exc | 1);

    var codes: [288]u16 = undefined;
    huff.assignCodes(lens, codes[0..lens.len]);
    const pmask = (1 << bits) - 1;
    var maxlen: [1 << bits]u8 = undefined;
    var long = false;
    for (cnt[bits + 1 ..]) |c| long = long or c > 0;
    if (long) {
        @memset(&maxlen, 0);
        for (lens, codes[0..lens.len]) |l, c| if (l > bits) {
            maxlen[c & pmask] = @max(maxlen[c & pmask], l);
        };
    }
    var free: usize = 1 << bits;
    for (lens, 0..) |l, s| {
        if (l == 0) continue;
        const c: usize = codes[s];
        const e: u32 = if (dist)
            (if (s < 30) @as(u32, tb.dist_base[s]) << 16 | @as(u32, tb.dist_extra[s]) << 8 else exc)
        else if (s < 256)
            lit_flag | one_lit | @as(u32, @intCast(s)) << 8
        else if (s == 256)
            exc | eob
        else if (s < 286)
            @as(u32, tb.len_base[s - 257]) << 16 | @as(u32, tb.len_extra[s - 257]) << 8
        else
            exc;
        if (l <= bits) {
            var i = c;
            while (i < 1 << bits) : (i += @as(usize, 1) << @intCast(l)) t[i] = e | l;
        } else {
            const p = c & pmask;
            const sb: u5 = @intCast(maxlen[p] - bits);
            const size = @as(usize, 1) << sb;
            if (t[p] & sub == 0) {
                @memset(t[free..][0..size], exc | 1);
                t[p] = @as(u32, @intCast(free)) << 16 | exc | sub | @as(u32, sb) << 8 | bits;
                free += size;
            }
            const st = t[(t[p] >> 16)..][0..size];
            var i = c >> bits;
            while (i < size) : (i += @as(usize, 1) << @intCast(l - bits)) st[i] = e | (l - bits);
        }
    }
}

/// Let entries of the primary table yield two literals wherever both codes fit.
fn pairUp(t: *LitTable) void {
    var i: usize = 1 << lbits;
    while (i > 0) {
        i -= 1;
        const a = t.t[i];
        if (a & lit_flag == 0) continue;
        // The entry for the bits that follow has a smaller index, so it still stands for one symbol.
        const n = a & 255;
        const b = t.t[i >> @intCast(n)];
        if (i == 0 or b & lit_flag == 0 or n + (b & 255) > lbits) continue;
        t.t[i] = (a + (b & 255) + one_lit) | (b & 0xff00) << 8;
    }
}

/// Whether literals make up most of the code space.
fn literary(lens: []const u8) bool {
    var sum: u32 = 0;
    for (lens[0..256]) |l| sum += (@as(u32, 1) << 15 >> @intCast(l)) & 32767;
    return sum > 1 << 14;
}

const Reader = struct {
    d: []const u8,
    p: usize = 2,
    buf: u64 = 0,
    n: u32 = 0,
    /// Phantom zero bytes supplied past the end of the input.
    over: u32 = 0,

    inline fn refill(r: *Reader) void {
        if (r.p + 8 <= r.d.len) {
            const w = std.mem.readInt(u64, r.d[r.p..][0..8], .little);
            r.buf |= w << @intCast(r.n);
            r.p += (63 - r.n) >> 3;
            r.n |= 56;
        } else r.slow();
    }
    fn slow(r: *Reader) void {
        while (r.n <= 56) : (r.n += 8) {
            if (r.p < r.d.len) {
                r.buf |= @as(u64, r.d[r.p]) << @intCast(r.n);
                r.p += 1;
            } else r.over += 1;
        }
    }
    inline fn take(r: *Reader, k: u32) usize {
        const v = r.buf & ((@as(u64, 1) << @intCast(k)) - 1);
        r.drop(k);
        return @intCast(v);
    }
    inline fn drop(r: *Reader, k: u32) void {
        r.buf >>= @intCast(k);
        r.n -= k;
    }
    fn truncated(r: *const Reader) bool {
        return r.over * 8 > r.n;
    }
    /// Return whole unread bytes to the input; the reader ends up byte-aligned.
    fn unread(r: *Reader) void {
        const whole = r.n / 8;
        r.p -= whole - @min(r.over, whole);
        r.* = .{ .d = r.d, .p = r.p };
    }
};

/// Bytes that must be writable past the expected output.
pub const slack = 300;

/// Inflate a zlib stream into `out[0..expect]`; `out` must have `slack` more bytes.
/// Too much or too little data and checksum mismatches are errors.
pub fn zlib(z: []const u8, out: []u8, expect: usize) Error!void {
    std.debug.assert(out.len >= expect + slack);
    const sum = try stream(z, out.ptr, expect, std.math.maxInt(usize), Whole{});
    if (sum != checksum.adler32(out[0..expect])) return error.Checksum;
}

/// All output goes to one buffer.
const Whole = struct {
    fn next(_: Whole, _: usize) [*]u8 {
        unreachable;
    }
    fn end(_: Whole, _: usize) void {}
};

/// How far back a match can reach.
pub const window = 32768;

/// Like [`zlib`], but in pieces, and returns the checksum for the caller to compare. Whenever the
/// buffer holds `step` bytes or a little more, `sink.next(n)` tells how many, and returns another
/// buffer that starts with a copy of the last [`window`] of them, where output continues. Every
/// buffer needs room for `step + slack` bytes, and `step` must exceed `window`. `sink.end(n)`
/// reports the size of the final piece.
pub fn stream(z: []const u8, first: [*]u8, total: usize, step: usize, sink: anytype) Error!u32 {
    var out: Output(@TypeOf(sink)) = .{ .base = first, .left = total, .step = step, .sink = sink };
    if (z.len < 6 or z[0] & 15 != 8 or (@as(u32, z[0]) * 256 + z[1]) % 31 != 0 or z[1] & 32 != 0) return error.BadZlib;
    var r: Reader = .{ .d = z };
    var t: Tables = undefined;
    t.fixed = false;
    while (!try oneBlock(&r, &t, &out)) {}
    if (out.n != out.left) return error.Truncated;
    sink.end(out.n);
    r.drop(r.n & 7);
    r.unread();
    if (z.len - r.p < 4) return error.Truncated;
    return std.mem.readInt(u32, z[r.p..][0..4], .big);
}

/// Decode only the blocks between the bits `from` and `to` of a zlib stream; `to` is null for the rest.
/// `buf` starts with `have` bytes of history, `len` bytes must follow, and `slack` more must be writable.
pub fn part(z: []const u8, from: usize, to: ?usize, buf: []u8, have: usize, len: usize) Error!void {
    std.debug.assert(buf.len >= have + len + slack);
    var out: Output(Whole) = .{ .base = buf.ptr, .n = have, .left = have + len, .step = std.math.maxInt(usize), .sink = .{} };
    var r: Reader = .{ .d = z, .p = from / 8 };
    r.refill();
    r.drop(@intCast(from % 8));
    var t: Tables = undefined;
    t.fixed = false;
    while (true) {
        const last = try oneBlock(&r, &t, &out);
        const at = (r.p + r.over) * 8 - r.n;
        if (to) |x| {
            if (last or at > x) return error.BadZlib;
            if (at == x) break;
        } else if (last) {
            // Only the checksum may follow.
            if ((at + 7) / 8 + 4 != z.len) return error.BadZlib;
            break;
        }
    }
    if (out.n != out.left) return error.Truncated;
}

const Tables = struct {
    lit: LitTable,
    dist: DistTable,
    /// The tables are those of the fixed code.
    fixed: bool,
};

/// Decode the next block; returns whether it was the last one.
fn oneBlock(r: *Reader, t: *Tables, out: anytype) Error!bool {
    const lt = &t.lit;
    const dt = &t.dist;
    r.refill();
    const last = r.take(1) == 1;
    switch (r.take(2)) {
        0 => {
            r.drop(r.n & 7);
            r.refill();
            const len = r.take(16);
            if (len ^ 0xffff != r.take(16)) return error.BadZlib;
            if (r.truncated()) return error.Truncated;
            r.unread();
            if (len > r.d.len - r.p) return error.Truncated;
            if (len > out.left - out.n) return error.BadZlib;
            var rest = r.d[r.p..][0..len];
            r.p += len;
            while (rest.len > 0) {
                const k = @min(rest.len, out.step - out.n);
                @memcpy(out.base[out.n..][0..k], rest[0..k]);
                rest = rest[k..];
                out.n += k;
                out.turn();
            }
        },
        1 => {
            if (!t.fixed) {
                var l: [288]u8 = @splat(8);
                @memset(l[144..256], 9);
                @memset(l[256..280], 7);
                const d: [32]u8 = @splat(5);
                try build(&l, lbits, false, &lt.t);
                try build(&d, dbits, true, &dt.t);
                t.fixed = true;
            }
            try huffBlock(r, lt, dt, out, false);
        },
        2 => {
            const hl = r.take(5) + 257;
            const hd = r.take(5) + 1;
            const hc = r.take(4) + 4;
            if (hl > 286) return error.BadZlib;
            var cl: [19]u8 = @splat(0);
            for (0..hc) |i| {
                r.refill();
                cl[tb.cl_order[i]] = @intCast(r.take(3));
            }
            var sym: [128][2]u8 = undefined;
            try clTable(&cl, &sym);
            var lens: [286 + 32]u8 = undefined;
            var i: usize = 0;
            while (i < hl + hd) {
                r.refill();
                const s, const l = sym[@intCast(r.buf & 127)];
                if (l == 0) return error.BadZlib;
                r.drop(l);
                const v: u8, const rep = switch (s) {
                    0...15 => .{ s, 1 },
                    16 => .{ if (i == 0) return error.BadZlib else lens[i - 1], 3 + r.take(2) },
                    17 => .{ 0, 3 + r.take(3) },
                    else => .{ 0, 11 + r.take(7) },
                };
                if (i + rep > hl + hd) return error.BadZlib;
                @memset(lens[i..][0..rep], v);
                i += rep;
            }
            if (lens[256] == 0) return error.BadZlib;
            t.fixed = false;
            try build(lens[0..hl], lbits, false, &lt.t);
            try build(lens[hl..][0..hd], dbits, true, &dt.t);
            try huffBlock(r, lt, dt, out, literary(lens[0..hl]));
        },
        else => return error.BadZlib,
    }
    if (r.truncated()) return error.Truncated;
    return last;
}

fn clTable(cl: *const [19]u8, sym: *[128][2]u8) Error!void {
    var kraft: u32 = 0;
    var used: u32 = 0;
    for (cl) |l| if (l > 0) {
        kraft += @as(u32, 128) >> @intCast(l);
        used += 1;
    };
    if (kraft > 128 or (kraft < 128 and used != 1)) return error.BadZlib;
    var codes: [19]u16 = undefined;
    huff.assignCodes(cl, &codes);
    @memset(sym, .{ 0, 0 });
    for (cl, codes, 0..) |l, c, s| if (l > 0) {
        var i: usize = c;
        while (i < 128) : (i += @as(usize, 1) << @intCast(l)) sym[i] = .{ @intCast(s), l };
    };
}

/// Where a stream goes: `n` bytes are in the current buffer, `left` belong there or in later ones.
fn Output(comptime Sink: type) type {
    return struct {
        base: [*]u8,
        n: usize = 0,
        left: usize,
        step: usize,
        sink: Sink,

        /// Move on to the next buffer if this one is full.
        fn turn(o: *@This()) void {
            if (o.n < o.step) return;
            o.base = o.sink.next(o.n);
            o.left -= o.n - window;
            o.n = window;
        }
    };
}

/// Decode one Huffman block. With `pairs`, a block that turns out to be long gets a table with two
/// literals per entry.
fn huffBlock(r: *Reader, lt: *LitTable, dt: *const DistTable, out: anytype, pairs: bool) Error!void {
    var single = pairs;
    while (true) {
        const stop = @min(if (single) out.n + (4 << 10) else out.step, out.step, out.left);
        out.n, const done = try block(r, lt, dt, out.base, out.n, out.left, stop);
        out.turn();
        if (done) return;
        if (single) pairUp(lt);
        single = false;
    }
}

/// Decode a Huffman block until its end or until more than `pause` bytes are out. Returns the new
/// output position and whether the block is finished.
///
/// `base` has `expect + slack` writable bytes. `o <= pause <= expect` is checked before every symbol
/// group, a group writes at most eight literals, and copies overrun a checked end by at most 16 bytes.
fn block(rp: *Reader, lt: *const LitTable, dt: *const DistTable, base: [*]u8, start: usize, expect: usize, pause: usize) Error!struct { usize, bool } {
    const l: [*]const u32 = &lt.t;
    const d: [*]const u32 = &dt.t;
    const lm = (1 << lbits) - 1;
    const dm = (1 << dbits) - 1;
    var r = rp.*; // keep the bit buffer in registers
    defer rp.* = r;
    var o = start;
    while (true) {
        r.refill();
        if (o > pause) return if (o > expect) error.BadZlib else .{ o, false };
        var e = l[@intCast(r.buf & lm)];
        if (e & lit_flag != 0) {
            // Four primary codes leave at least 8 of the 56 bits.
            inline for (0..4) |k| {
                r.drop(e & 255);
                std.mem.writeInt(u16, base[o..][0..2], @truncate(e >> 8), .little);
                o += e >> 24 & 3;
                if (k == 3) break;
                e = l[@intCast(r.buf & lm)];
                if (e & lit_flag == 0) break;
            }
            if (e & lit_flag != 0) continue;
            r.refill();
        }
        if (e & exc != 0) {
            @branchHint(.unlikely);
            if (e & sub != 0) {
                r.drop(e & 255);
                e = l[(e >> 16) + @as(usize, @intCast(r.buf & ((@as(u64, 1) << @intCast(e >> 8 & 15)) - 1)))];
            }
            if (e & lit_flag != 0) {
                r.drop(e & 255);
                base[o] = @truncate(e >> 8);
                o += 1;
                continue;
            }
            if (e & exc != 0) {
                if (e & eob == 0 or o > expect) return error.BadZlib;
                r.drop(e & 255);
                return .{ o, true };
            }
        }
        r.drop(e & 255);
        const len = (e >> 16) + r.take(e >> 8 & 31);
        e = d[@intCast(r.buf & dm)];
        if (e & exc != 0) {
            @branchHint(.unlikely);
            if (e & sub == 0) return error.BadZlib;
            r.drop(e & 255);
            e = d[(e >> 16) + @as(usize, @intCast(r.buf & ((@as(u64, 1) << @intCast(e >> 8 & 15)) - 1)))];
            if (e & exc != 0) return error.BadZlib;
        }
        r.drop(e & 255);
        const dist = (e >> 16) + r.take(e >> 8 & 31);
        if (dist > o or len > expect -| o) return error.BadZlib;
        copy(base + o, dist, len);
        o += len;
    }
}

inline fn copy(dst0: [*]u8, dist: usize, len: usize) void {
    var dst = dst0;
    const end = @intFromPtr(dst0) + len;
    var src: [*]const u8 = dst - dist;
    if (dist >= 16) {
        while (true) {
            dst[0..16].* = src[0..16].*;
            dst += 16;
            src += 16;
            if (@intFromPtr(dst) >= end) return;
        }
    } else if (dist == 1) {
        const v: @Vector(16, u8) = @splat(src[0]);
        while (true) {
            dst[0..16].* = v;
            dst += 16;
            if (@intFromPtr(dst) >= end) return;
        }
    }
    if (dist < 8) {
        // Expand the period to at least 8 bytes, then move 8 at a time.
        for (0..16) |k| dst[k] = src[k];
        src = dst;
        dst += ([8]u8{ 0, 8, 8, 9, 8, 10, 12, 14 })[dist];
    }
    while (@intFromPtr(dst) < end) {
        dst[0..8].* = src[0..8].*;
        dst += 8;
        src += 8;
    }
}

test "stored stream, truncation and size mismatch" {
    const gpa = std.testing.allocator;
    const stored = [_]u8{ 0x78, 0x01, 0x01, 0x03, 0x00, 0xfc, 0xff, 'a', 'b', 'c', 0x02, 0x4d, 0x01, 0x27 };
    const out = try gpa.alloc(u8, 3 + slack);
    defer gpa.free(out);
    try zlib(&stored, out, 3);
    try std.testing.expectEqualStrings("abc", out[0..3]);
    try std.testing.expectError(error.Truncated, zlib(stored[0..12], out, 3));
    try std.testing.expectError(error.BadZlib, zlib(&stored, out, 2));
}
