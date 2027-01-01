//! LSB-first bit writer used by DEFLATE.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const BitWriter = struct {
    out: std.ArrayList(u8) = .empty,
    /// The `n < 8` bits that do not fill a byte yet.
    buf: u64 = 0,
    n: u6 = 0,

    /// Every write needs this much capacity beyond its own bytes.
    pub const spare = 16;

    pub fn deinit(w: *BitWriter, gpa: Allocator) void {
        w.out.deinit(gpa);
    }

    /// Bits written so far.
    pub fn pos(w: *const BitWriter) usize {
        return w.out.items.len * 8 + w.n;
    }

    /// Append the low `n` bits of `v` (`n <= 56`, higher bits zero). Capacity must be reserved.
    pub inline fn put(w: *BitWriter, v: u64, n: u32) void {
        const buf = w.buf | v << w.n;
        const t: u32 = @as(u32, w.n) + n;
        std.debug.assert(w.out.capacity - w.out.items.len >= 8);
        std.mem.writeInt(u64, w.out.items.ptr[w.out.items.len..][0..8], buf, .little);
        w.out.items.len += t >> 3;
        w.buf = buf >> @intCast(t & 56);
        w.n = @intCast(t & 7);
    }

    pub fn alignByte(w: *BitWriter) void {
        if (w.n > 0) w.put(0, 8 - @as(u32, w.n));
    }

    /// Append another bit stream that starts at any bit. Capacity must be reserved.
    pub fn append(w: *BitWriter, o: *const BitWriter) void {
        const s = o.out.items;
        if (w.n == 0) {
            w.out.appendSliceAssumeCapacity(s);
        } else if (s.len > 0) {
            // Each output byte joins the top of one input byte with the bottom of the next.
            const V = @Vector(16, u8);
            const up: @Vector(16, u3) = @splat(@intCast(w.n));
            const down: @Vector(16, u3) = @splat(@intCast(8 - @as(u8, w.n)));
            const d = w.out.addManyAsSliceAssumeCapacity(s.len);
            d[0] = s[0] << @intCast(w.n) | @as(u8, @truncate(w.buf));
            var i: usize = 1;
            while (i + 16 <= s.len) : (i += 16) d[i..][0..16].* = @as(V, s[i..][0..16].*) << up | @as(V, s[i - 1 ..][0..16].*) >> down;
            while (i < s.len) : (i += 1) d[i] = s[i] << @intCast(w.n) | s[i - 1] >> @intCast(8 - @as(u8, w.n));
            w.buf = s[s.len - 1] >> @intCast(8 - @as(u8, w.n));
        }
        w.put(o.buf, o.n);
    }
};

test "joined streams equal one stream" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();
    for (0..50) |_| {
        var one: BitWriter = .{};
        defer one.deinit(gpa);
        var two: [2]BitWriter = @splat(.{});
        defer for (&two) |*w| w.deinit(gpa);
        try one.out.ensureTotalCapacity(gpa, 4096);
        for (&two) |*w| {
            try w.out.ensureTotalCapacity(gpa, 4096);
            for (0..r.uintLessThan(usize, 100)) |_| {
                const n = r.uintAtMost(u6, 56);
                const v = r.int(u64) & ((@as(u64, 1) << n) - 1);
                one.put(v, n);
                w.put(v, n);
            }
        }
        two[0].append(&two[1]);
        one.alignByte();
        two[0].alignByte();
        try std.testing.expectEqualSlices(u8, one.out.items, two[0].out.items);
    }
}
