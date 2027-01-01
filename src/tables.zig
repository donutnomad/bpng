//! DEFLATE symbol tables shared by the encoder and the decoder.
pub const len_base = [29]u16{ 3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258 };
pub const len_extra = [29]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0 };
pub const dist_base = [30]u16{ 1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577 };
pub const dist_extra = [30]u8{ 0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13 };
pub const cl_order = [19]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };
pub const cl_extra = [19]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2, 3, 7 };

/// Match length -> length symbol index (0..28).
pub const len_sym: [259]u8 = blk: {
    var t: [259]u8 = @splat(0);
    for (0..29) |s| {
        for (0..@as(usize, 1) << len_extra[s]) |k| {
            const l = len_base[s] + k;
            if (l <= 258) t[l] = s;
        }
    }
    t[258] = 28;
    break :blk t;
};

const dist_syms: [512]u8 = blk: {
    @setEvalBranchQuota(10_000);
    var t: [512]u8 = @splat(0);
    for (0..30) |s| {
        var d: usize = dist_base[s] - 1;
        const e = d + (1 << dist_extra[s]);
        while (d < e) : (d += if (d < 256) 1 else 128) {
            t[if (d < 256) d else 256 + (d >> 7)] = s;
        }
    }
    break :blk t;
};

/// Distance symbol for `d1 = distance - 1`.
pub inline fn distSym(d1: usize) usize {
    return dist_syms[if (d1 < 256) d1 else 256 + (d1 >> 7)];
}
