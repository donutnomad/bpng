//! bpng: PNG optimisation library.
pub const version = "0.1.0";

pub const bits = @import("bits.zig");
pub const huff = @import("huff.zig");
pub const checksum = @import("checksum.zig");
pub const par = @import("par.zig");
pub const inflate = @import("inflate.zig");
pub const deflate = @import("deflate.zig");
pub const fast = @import("fast.zig");
pub const filter = @import("filter.zig");
pub const png = @import("png.zig");
pub const reduce = @import("reduce.zig");
pub const turbo = @import("turbo.zig");
pub const search = @import("search.zig");
pub const ssim2 = @import("ssim2.zig");
pub const quant = @import("quant.zig");
pub const lossy = @import("lossy.zig");
pub const apng = @import("apng.zig");
pub const verify = @import("verify.zig");
pub const encode = @import("encode.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("tests.zig");
}
