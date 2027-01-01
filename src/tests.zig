//! End-to-end tests: whole files in every PNG format through the optimiser and back.
const std = @import("std");
const png = @import("png.zig");
const par = @import("par.zig");
const df = @import("deflate.zig");
const reduce = @import("reduce.zig");
const ssim2 = @import("ssim2.zig");
const encode = @import("encode.zig");
const filter = @import("filter.zig");
const inflate = @import("inflate.zig");
const turbo = @import("turbo.zig");
const verify = @import("verify.zig");
const Allocator = std.mem.Allocator;
const Image = png.Image;
const Rgba = reduce.Rgba;
const gpa = std.testing.allocator;

const formats = [_]struct { png.ColorType, u8 }{
    .{ .gray, 1 },    .{ .gray, 2 }, .{ .gray, 4 },    .{ .gray, 8 },       .{ .gray, 16 },
    .{ .rgb, 8 },     .{ .rgb, 16 }, .{ .indexed, 1 }, .{ .indexed, 2 },    .{ .indexed, 4 },
    .{ .indexed, 8 }, .{ .rgba, 8 }, .{ .rgba, 16 },   .{ .gray_alpha, 8 }, .{ .gray_alpha, 16 },
};

const adam7 = [7][4]u32{ .{ 0, 0, 8, 8 }, .{ 4, 0, 8, 8 }, .{ 0, 4, 4, 8 }, .{ 2, 0, 4, 4 }, .{ 0, 2, 2, 4 }, .{ 1, 0, 2, 2 }, .{ 0, 1, 1, 2 } };

/// Smooth shapes with some noise; alpha is 0 on the left and 255 on the right.
fn sample(x: u32, y: u32, c: usize, alpha: bool, depth: u8) u16 {
    const noise = (x *% 0x9e3779b1 ^ y *% 0x85ebca6b ^ @as(u32, @intCast(c)) *% 0xc2b2ae35) *% 0x27d4eb2f >> 24;
    const v: u32 = if (alpha) (x * 40 -| 60) else (x * 5 + y * (3 + @as(u32, @intCast(c))) + noise / 16) % 256;
    const full = @as(u32, @min(v, 255)) * 257 + if (depth == 16 and !alpha) noise % 200 else 0;
    return @intCast(@min(full, 65535) >> @intCast(16 - depth));
}

const Source = struct { file: []u8, im: Image };

fn source(arena: Allocator, color: png.ColorType, depth: u8, w: u32, h: u32, interlaced: bool, keyed: bool) !Source {
    const fmt: png.Format = .{ .w = w, .h = h, .color = color, .depth = depth };
    const n = color.channels();
    const palette = try arena.alloc(Rgba, @as(usize, 1) << @min(depth, 8));
    for (palette, 0..) |*p, i| p.* = .{ @truncate(i * 7), @truncate(255 - i), @truncate(i * 31), if (i % 5 == 3) @truncate(i * 11) else 255 };
    var im: Image = .{ .fmt = fmt, .data = try arena.alloc(u8, fmt.rowBytes() * h), .palette = if (color == .indexed) palette else &.{} };
    @memset(im.data, 0);
    if (keyed) im.key = .{ sample(1, 0, 0, false, depth), sample(1, 0, 1, false, depth), sample(1, 0, 2, false, depth) };
    const put = struct {
        fn f(row: []u8, i: usize, bits: u8, v: u16) void {
            if (bits == 16) std.mem.writeInt(u16, row[2 * i ..][0..2], v, .big) else if (bits == 8) {
                row[i] = @intCast(v);
            } else row[i * bits / 8] |= @as(u8, @intCast(v)) << @intCast(8 - bits - i * bits % 8);
        }
    }.f;
    var raw: std.ArrayList(u8) = .empty;
    const whole = [1][4]u32{.{ 0, 0, 1, 1 }};
    for (if (interlaced) @as([]const [4]u32, &adam7) else &whole) |p| {
        if (p[0] >= w or p[1] >= h) continue;
        const pw = (w - p[0] + p[2] - 1) / p[2];
        const row = try arena.alloc(u8, (pw * n * depth + 7) / 8);
        var y = p[1];
        while (y < h) : (y += p[3]) {
            @memset(row, 0);
            for (0..pw) |i| for (0..n) |c| {
                const x = p[0] + @as(u32, @intCast(i)) * p[2];
                const v = sample(x, y, c, (n == 2 or n == 4) and c == n - 1, depth);
                put(row, i * n + c, depth, v);
                put(im.data[y * fmt.rowBytes() ..][0..fmt.rowBytes()], x * n + c, depth, v);
            };
            try raw.append(arena, 0);
            try raw.appendSlice(arena, row);
        }
    }
    var blocks = try df.optimize(gpa, raw.items, .{ .nice = 32, .depth = 4, .iters = 1, .rounds = 1, .first = 1 }, &.{});
    defer blocks.deinit(gpa);
    const z = try df.emit(gpa, raw.items, blocks.items);
    defer gpa.free(z);
    var out: png.Writer = .{ .gpa = arena };
    try out.header(fmt);
    if (interlaced) {
        out.out.items[8 + 8 + 12] = 1;
        const crc = @import("checksum.zig").crc32(0, out.out.items[12..29]);
        std.mem.writeInt(u32, out.out.items[29..33], crc, .big);
    }
    try out.palette(&im);
    try out.chunk("IDAT", &.{z});
    try out.chunk("IEND", &.{});
    return .{ .file = out.out.items, .im = im };
}

fn decode(arena: Allocator, file: []const u8) !Image {
    const f = try png.parse(arena, file);
    return png.decode(arena, &f);
}

/// The pixel in 16 bits per channel.
fn wide(im: *const Image, i: usize) [4]u16 {
    const n = im.fmt.color.channels();
    const w = im.fmt.w;
    const row = im.data[i / w * im.fmt.rowBytes() ..][0..im.fmt.rowBytes()];
    var v: [4]u16 = undefined;
    const depth: u32 = im.fmt.depth;
    for (v[0..n], i % w * n..) |*o, k| o.* = if (depth == 16) std.mem.readInt(u16, row[2 * k ..][0..2], .big) else row[k * depth / 8] >> @intCast(8 - depth - k * depth % 8) & @as(u8, @intCast((@as(u32, 1) << @intCast(depth)) - 1));
    if (im.fmt.color == .indexed) {
        const p = im.palette[v[0]];
        return .{ @as(u16, p[0]) * 257, @as(u16, p[1]) * 257, @as(u16, p[2]) * 257, @as(u16, p[3]) * 257 };
    }
    const hidden = if (im.key) |k| std.mem.eql(u16, v[0..n], k[0..n]) else false;
    const up: u16 = @intCast(65535 / ((@as(u32, 1) << @intCast(depth)) - 1));
    for (v[0..n]) |*x| x.* *= up;
    return switch (n) {
        1 => .{ v[0], v[0], v[0], if (hidden) 0 else 65535 },
        2 => .{ v[0], v[0], v[0], v[1] },
        3 => .{ v[0], v[1], v[2], if (hidden) 0 else 65535 },
        else => v,
    };
}

fn expectEqualPixels(a: *const Image, b: *const Image) !void {
    try std.testing.expectEqual(a.fmt.w, b.fmt.w);
    try std.testing.expectEqual(a.fmt.h, b.fmt.h);
    for (0..@as(usize, a.fmt.w) * a.fmt.h) |i| try std.testing.expectEqual(wide(a, i), wide(b, i));
}

test "lossless in every format" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (formats) |f| for ([_]bool{ false, true }) |interlaced| for ([_]bool{ false, true }) |keyed| {
        if (keyed and f[0] != .gray and f[0] != .rgb) continue;
        for ([_][2]u32{ .{ 1, 1 }, .{ 3, 2 }, .{ 9, 5 }, .{ 40, 33 } }, 0..) |size, i| {
            defer _ = arena_state.reset(.retain_capacity);
            const s = try source(arena, f[0], f[1], size[0], size[1], interlaced, keyed);
            const read = try decode(arena, s.file);
            try expectEqualPixels(&s.im, &read);
            for (0..if (i == 3) 5 else 3) |level| {
                const out = try encode.optimize(gpa, s.file, .{ .level = @intCast(level) });
                defer gpa.free(out);
                const got = try decode(arena, out);
                try expectEqualPixels(&s.im, &got);
            }
        }
    };
}

test "lossy keeps its promises in every format" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (formats) |f| for ([_]bool{ false, true }) |keyed| {
        if (keyed and f[0] != .gray and f[0] != .rgb) continue;
        for ([_][2]u32{ .{ 1, 1 }, .{ 7, 60 }, .{ 8, 8 }, .{ 300, 9 }, .{ 61, 47 } }) |size| for ([_]f64{ 40, 85 }) |target| {
            defer _ = arena_state.reset(.retain_capacity);
            const s = try source(arena, f[0], f[1], size[0], size[1], false, keyed);
            const out = try encode.optimize(gpa, s.file, .{ .level = 1, .lossy = target });
            defer gpa.free(out);
            const got = try decode(arena, out);
            if (@min(size[0], size[1]) < ssim2.least_side) {
                try expectEqualPixels(&s.im, &got);
                continue;
            }
            const px = try arena.alloc(Rgba, @as(usize, size[0]) * size[1]);
            for (px, 0..) |*p, i| {
                const a = wide(&s.im, i);
                const b = wide(&got, i);
                for (p, a) |*o, v| o.* = @intCast((@as(u32, v) * 255 + 32767) / 65535);
                // What was invisible or solid stays so.
                if ((a[3] == 0 or a[3] == 65535) and a[3] != b[3]) {
                    std.debug.print("{t}{d} keyed {} {d}x{d} target {d} pixel {d}: {any} -> {any} as {t}{d} key {any}\n", .{ f[0], f[1], keyed, size[0], size[1], target, i, a, b, got.fmt.color, got.fmt.depth, got.key });
                    return error.OpacityChanged;
                }
            }
            var r: ssim2.Reference = try .init(gpa, px, size[0], size[1]);
            defer r.deinit();
            const near = try arena.alloc(Rgba, px.len);
            for (near, 0..) |*p, i| for (p, wide(&got, i)) |*o, v| {
                o.* = @intCast((@as(u32, v) * 255 + 32767) / 65535);
            };
            try std.testing.expect(try r.score(gpa, near) >= target - 1e-6);
        };
    };
}

test "a limit on colours is kept" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]struct { png.ColorType, u8 }{ .{ .gray, 8 }, .{ .gray, 16 }, .{ .gray_alpha, 8 }, .{ .rgb, 8 }, .{ .rgb, 16 }, .{ .rgba, 8 }, .{ .rgba, 16 }, .{ .indexed, 8 } }) |f| {
        for ([_][2]u32{ .{ 61, 47 }, .{ 3, 5 }, .{ 1, 1 }, .{ 200, 130 } }) |size| for ([_]u16{ 2, 3, 16, 200, 256 }) |most| {
            defer _ = arena_state.reset(.retain_capacity);
            const s = try source(arena, f[0], f[1], size[0], size[1], false, false);
            const out = try encode.optimize(gpa, s.file, .{ .level = 1, .colors = most });
            defer gpa.free(out);
            const got = try decode(arena, out);
            var seen: std.AutoHashMapUnmanaged([4]u16, void) = .empty;
            for (0..@as(usize, size[0]) * size[1]) |i| {
                const a = wide(&s.im, i);
                const b = wide(&got, i);
                try std.testing.expect(a[3] != 0 or b[3] == 0);
                try std.testing.expect(a[3] != 65535 or b[3] == 65535);
                try seen.put(arena, if (b[3] == 0) @splat(0) else b, {});
            }
            // Files that would only grow stay as they are.
            if (!std.mem.eql(u8, out, s.file) and seen.count() > most) {
                std.debug.print("{t}{d} {d}x{d}: {d} colours instead of {d}\n", .{ f[0], f[1], size[0], size[1], seen.count(), most });
                return error.TooManyColours;
            }
        };
    }
}

test "the number of threads changes nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const s = try source(arena, .rgba, 8, 160, 1200, false, false);
    defer par.setThreads(12);
    for ([_]struct { ?f64, ?u16 }{ .{ null, null }, .{ 75, null }, .{ null, 256 } }) |goal| for ([_]u8{ 0, 1, 3 }) |level| {
        var first: ?[]u8 = null;
        defer if (first) |f| gpa.free(f);
        for ([_]usize{ 1, 3, 12 }) |threads| {
            par.setThreads(threads);
            const out = try encode.optimize(gpa, s.file, .{ .level = level, .lossy = goal[0], .colors = goal[1] });
            if (first) |f| {
                defer gpa.free(out);
                try std.testing.expectEqualSlices(u8, f, out);
            } else first = out;
        }
    };
}

/// Wrap pixels in a file whose rows use every filter type in turn.
fn wrap(arena: Allocator, im: *const Image) ![]u8 {
    const rb = im.fmt.rowBytes();
    const raw = try arena.alloc(u8, (rb + 1) * im.fmt.h);
    const zero = try arena.alloc(u8, rb);
    @memset(zero, 0);
    for (0..im.fmt.h) |y| {
        raw[y * (rb + 1)] = @intCast(y % 5);
        filter.row(@intCast(y % 5), im.data[y * rb ..][0..rb], if (y > 0) im.data[(y - 1) * rb ..][0..rb] else zero, im.fmt.bpp(), raw[y * (rb + 1) + 1 ..][0..rb]);
    }
    var blocks = try df.optimize(gpa, raw, .{ .chain = true, .depth = 4, .iters = 1, .rounds = 1, .first = 1 }, &.{});
    defer blocks.deinit(gpa);
    const z = try df.emit(gpa, raw, blocks.items);
    defer gpa.free(z);
    var out: png.Writer = .{ .gpa = arena };
    try out.header(im.fmt);
    try out.palette(im);
    try out.chunk("IDAT", &.{z});
    try out.chunk("IEND", &.{});
    return out.out.items;
}

test "large images, which are worked on while they are decoded" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    defer par.setThreads(12);
    var random: std.Random.DefaultPrng = .init(2);
    const r = random.random();
    const Kind = enum { colors, solid, solid_at_first, few, few_at_first, gray, noise, palette, rgb };
    for (std.enums.values(Kind)) |kind| {
        defer _ = arena_state.reset(.retain_capacity);
        const color: png.ColorType = switch (kind) {
            .palette => .indexed,
            .rgb => .rgb,
            else => .rgba,
        };
        const n = color.channels();
        const fmt: png.Format = .{ .w = 331, .h = if (n == 1) 2000 else 700, .color = color, .depth = 8 };
        const palette = try arena.alloc(Rgba, 256);
        for (palette, 0..) |*p, i| p.* = .{ @truncate(i * 7), @truncate(i), @truncate(i / 2), if (i % 9 == 1) 77 else 255 };
        const im: Image = .{ .fmt = fmt, .data = try arena.alloc(u8, fmt.rowBytes() * fmt.h), .palette = if (n == 1) palette else &.{} };
        const total = @as(usize, fmt.w) * fmt.h;
        for (0..total) |i| {
            const x: u32 = @intCast(i % fmt.w);
            const y: u32 = @intCast(i / fmt.w);
            const late = i + 5 > total;
            var c: Rgba = undefined;
            for (&c, 0..) |*v, k| v.* = @intCast(sample(x, y, k, false, 8));
            switch (kind) {
                .colors, .rgb, .palette => {},
                .solid => c[3] = 255,
                .solid_at_first => c[3] = if (late) 9 else 255,
                .few => c = .{ c[0] & 0xe0, 7, c[2] & 0xc0, 255 },
                .few_at_first => c = if (late) c else .{ c[0] & 0xe0, 7, 9, 255 },
                .gray => c = .{ c[0], c[0], c[0], 255 },
                .noise => r.bytes(&c),
            }
            @memcpy(im.data[i * n ..][0..n], c[0..n]);
        }
        const file = try wrap(arena, &im);
        for (0..3) |level| {
            var first: ?[]u8 = null;
            defer if (first) |f| gpa.free(f);
            for ([_]usize{ 1, 2, 12 }) |threads| {
                par.setThreads(threads);
                const out = try encode.optimize(gpa, file, .{ .level = @intCast(level) });
                if (first) |f| {
                    defer gpa.free(out);
                    try std.testing.expectEqualSlices(u8, f, out);
                } else {
                    first = out;
                    const got = try decode(arena, out);
                    try expectEqualPixels(&im, &got);
                }
            }
        }
        // Damage of every kind must end in an error or in a valid file, never in a hang.
        for (0..24) |i| {
            par.setThreads(if (i % 4 == 0) 1 else 12);
            const bad = try gpa.dupe(u8, if (i % 3 == 0) file[0..r.uintLessThan(usize, file.len)] else file);
            defer gpa.free(bad);
            if (i % 3 != 0) bad[r.uintLessThan(usize, bad.len)] ^= @as(u8, 1) << r.int(u3);
            fixChecksums(bad);
            const out = encode.optimize(gpa, bad, .{ .level = @intCast(i / 3 % 2) }) catch |e| {
                if (e == error.VerifyFailed) return e;
                continue;
            };
            gpa.free(out);
        }
    }
}

test "images in a row have nothing to do with each other" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Work starts early for some kinds only. The others must not pick up what those left on the stack.
    for ([_]png.ColorType{ .rgba, .indexed, .rgb, .gray, .rgba, .gray_alpha, .rgb, .indexed }) |color| {
        const s = try source(arena, color, 8, 640, 640, false, false);
        for (0..2) |level| {
            const out = try encode.optimize(gpa, s.file, .{ .level = @intCast(level) });
            defer gpa.free(out);
            try expectEqualPixels(&try decode(arena, s.file), &try decode(arena, out));
        }
    }
}

test "extreme shapes, and noise between smooth parts" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var random: std.Random.DefaultPrng = .init(5);
    const r = random.random();
    // Rows longer than a band of the fastest level, rows of one pixel, and a common shape.
    for ([_]struct { u32, u32, png.ColorType }{ .{ 131072, 4, .rgb }, .{ 30000, 9, .rgba }, .{ 1, 70000, .rgb }, .{ 500, 900, .rgba } }) |shape| {
        defer _ = arena_state.reset(.retain_capacity);
        const fmt: png.Format = .{ .w = shape[0], .h = shape[1], .color = shape[2], .depth = 8 };
        const im: Image = .{ .fmt = fmt, .data = try arena.alloc(u8, fmt.rowBytes() * fmt.h) };
        const n = fmt.color.channels();
        for (im.data, 0..) |*x, i| x.* = @intCast(sample(@intCast(i / n % fmt.w), @intCast(i / n / fmt.w), i % n, false, 8));
        // Noise cannot be compressed and is stored as it is, next to parts that are compressed.
        var at: usize = 0;
        while (at < im.data.len) : (at += 90_000 + r.uintLessThan(usize, 200_000)) r.bytes(im.data[at..][0..@min(im.data.len - at, 70_000 + r.uintLessThan(usize, 150_000))]);
        const file = try wrap(arena, &im);
        for (0..3) |level| {
            const out = try encode.optimize(gpa, file, .{ .level = @intCast(level) });
            defer gpa.free(out);
            try expectEqualPixels(&im, &try decode(arena, out));
        }
    }
}

test "few colours in every depth, with rubbish after the rows" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var random: std.Random.DefaultPrng = .init(7);
    const r = random.random();
    for (0..120) |round| {
        defer _ = arena_state.reset(.retain_capacity);
        const depth: u8 = ([_]u8{ 1, 2, 4, 8 })[round % 4];
        const color: png.ColorType = if (round & 4 == 0) .gray else .indexed;
        const fmt: png.Format = .{ .w = r.intRangeAtMost(u32, 1, 90), .h = r.intRangeAtMost(u32, 1, 60), .color = color, .depth = depth };
        const top: u16 = (@as(u16, 1) << @intCast(depth)) - 1;
        var used: [6]u8 = undefined;
        for (&used) |*u| u.* = @intCast(r.uintAtMost(u16, top));
        const some = r.intRangeAtMost(usize, 1, used.len);
        const palette = try arena.alloc(Rgba, @as(usize, top) + 1);
        for (palette) |*c| {
            const g: u8 = r.uintAtMost(u8, 15) * 17;
            c.* = if (round & 8 == 0) .{ g, g, g, 255 } else r.array(u8, 4);
            if (round & 16 != 0) c[3] = if (r.boolean()) 0 else 255;
        }
        var im: Image = .{ .fmt = fmt, .data = try arena.alloc(u8, fmt.rowBytes() * fmt.h), .palette = if (color == .indexed) palette else &.{} };
        if (color == .gray and round & 16 != 0) im.key = .{ used[0], 0, 0 };
        r.bytes(im.data); // what stays of this are the unused bits
        const per = 8 / depth;
        for (0..fmt.h) |y| for (0..fmt.w) |x| {
            const o = &im.data[y * fmt.rowBytes() + x / per];
            const sh: u3 = @intCast(8 - depth - x % per * depth);
            o.* = o.* & ~(@as(u8, @intCast(top)) << sh) | used[r.uintLessThan(usize, some)] << sh;
        };
        const file = try wrap(arena, &im);
        for ([_]encode.Options{ .{ .level = 0 }, .{ .level = 1 }, .{ .level = 2 }, .{ .level = 3 }, .{ .level = 0, .alpha = true }, .{ .level = 2, .alpha = true }, .{ .level = 2, .colors = 256 }, .{ .level = 1, .lossy = 75 } }) |o| {
            const out = try encode.optimize(gpa, file, o);
            defer gpa.free(out);
            const new = try decode(arena, out);
            if (o.lossy != null) continue;
            for (0..@as(usize, fmt.w) * fmt.h) |i| {
                const a = wide(&im, i);
                const b = wide(&new, i);
                if ((o.alpha or o.colors != null) and a[3] == 0 and b[3] == 0) continue;
                try std.testing.expectEqual(a, b);
            }
        }
    }
}

/// Make the chunk checksums agree with the damage.
fn fixChecksums(file: []u8) void {
    var at: usize = 8;
    while (at + 12 <= file.len) {
        const n = std.mem.readInt(u32, file[at..][0..4], .big);
        if (n > file.len - at - 12) break;
        std.mem.writeInt(u32, file[at + 8 + n ..][0..4], @import("checksum.zig").crc32(0, file[at + 4 ..][0 .. n + 4]), .big);
        at += n + 12;
    }
}

test "checking a file in pieces is as strict as decoding it" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var random: std.Random.DefaultPrng = .init(3);
    const r = random.random();
    for ([_]bool{ false, true }) |fastest| for ([_]png.ColorType{ .rgb, .indexed }) |color| {
        const s = try source(arena, color, 8, 230, if (color == .rgb) 900 else 2600, false, false);
        const im = s.im;
        const stride = im.fmt.rowBytes() + 1;
        var marks: df.Marks = .{};
        defer marks.deinit(gpa);
        const z = if (fastest) try turbo.encode(gpa, &im, &marks) else z: {
            const raw = try arena.alloc(u8, stride * im.fmt.h);
            const zero = try arena.alloc(u8, stride - 1);
            @memset(zero, 0);
            for (0..im.fmt.h) |y| {
                raw[y * stride] = @intCast(y % 5);
                filter.row(@intCast(y % 5), im.data[y * (stride - 1) ..][0 .. stride - 1], if (y > 0) im.data[(y - 1) * (stride - 1) ..][0 .. stride - 1] else zero, im.fmt.bpp(), raw[y * stride + 1 ..][0 .. stride - 1]);
            }
            var blocks = try df.optimize(gpa, raw, .{ .chain = true, .depth = 4, .iters = 1, .rounds = 1, .first = 1 }, &.{});
            defer blocks.deinit(gpa);
            break :z try df.emitMarked(gpa, raw, blocks.items, &marks);
        };
        defer gpa.free(z);
        try std.testing.expect(marks.list.items.len > 2);
        var out: png.Writer = .{ .gpa = arena };
        try out.header(im.fmt);
        try out.palette(&im);
        const at = out.out.items.len + 8;
        try out.chunk("IDAT", &.{z});
        try out.chunk("IEND", &.{});
        const file = out.out.items;
        const claims: verify.Claims = .{ .im = &im, .marks = marks.list.items };
        try std.testing.expect(try verify.shows(gpa, &im, file, false, claims));

        // Damage to the file, with checksums that agree as far as they can.
        const raw = try arena.alloc(u8, stride * im.fmt.h + inflate.slack);
        for (0..60) |i| {
            const bad = try arena.dupe(u8, file);
            for (0..1 + i % 2) |_| bad[at + 2 + r.uintLessThan(usize, z.len - 6)] ^= @as(u8, 1) << r.int(u3);
            inflate.zlib(bad[at..][0..z.len], raw, stride * im.fmt.h) catch |e| if (e == error.Checksum) {
                std.mem.writeInt(u32, bad[at + z.len - 4 ..][0..4], @import("checksum.zig").adler32(raw[0 .. stride * im.fmt.h]), .big);
            };
            fixChecksums(bad);
            const right = if (decode(arena, bad)) |got| std.mem.eql(u8, got.data, im.data) else |_| false;
            const said = verify.shows(gpa, &im, bad, false, claims) catch false;
            try std.testing.expectEqual(right, said);
        }
        // Wrong claims about a good file, and a wrong picture.
        for (marks.list.items[1..]) |*m| if (m.history.len > 0) {
            m.history[r.uintLessThan(usize, m.history.len)] ^= 1;
            try std.testing.expect(!(verify.shows(gpa, &im, file, false, claims) catch false));
            try inflate.zlib(z, raw, stride * im.fmt.h);
            @memcpy(m.history, raw[m.at - m.history.len .. m.at]);
            break;
        };
        for (0..12) |_| {
            const x = &im.data[r.uintLessThan(usize, im.data.len)];
            const old = x.*;
            const other: Image = .{ .fmt = im.fmt, .data = try arena.dupe(u8, im.data), .palette = im.palette };
            x.* ^= 1;
            defer x.* = old;
            // The claims may follow the wrong picture or not.
            try std.testing.expect(!(verify.shows(gpa, &im, file, false, claims) catch false));
            try std.testing.expect(!(verify.shows(gpa, &im, file, false, .{ .im = &other, .marks = marks.list.items }) catch false));
        }
    };
}

test "damaged files are refused, not misread" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var random: std.Random.DefaultPrng = .init(1);
    const r = random.random();
    for (formats) |f| {
        const s = try source(arena, f[0], f[1], 37, 21, f[1] == 4, false);
        for (0..60) |i| {
            const bad = try gpa.dupe(u8, if (i % 3 == 0) s.file[0..r.uintLessThan(usize, s.file.len)] else s.file);
            defer gpa.free(bad);
            if (i % 3 != 0) bad[r.uintLessThan(usize, bad.len)] ^= @as(u8, 1) << r.int(u3);
            // Half of the time the checksums agree with the damage.
            if (i % 2 == 0) fixChecksums(bad);
            const out = encode.optimize(gpa, bad, .{ .level = 1 }) catch |e| {
                if (e == error.VerifyFailed) return e;
                continue;
            };
            gpa.free(out);
        }
    }
}

test "lossy levels rise and have limits" {
    var last: f64 = 0;
    for (1..6) |n| {
        const score = encode.lossyLevel(n).?;
        try std.testing.expect(score > last);
        last = score;
    }
    try std.testing.expectEqual(null, encode.lossyLevel(0));
    try std.testing.expectEqual(null, encode.lossyLevel(6));
}
