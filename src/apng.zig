//! Animated PNG: frames are re-cut to the pixels that change and share one representation.
//! Playback (every composed canvas, its delay and the loop count) stays exactly the same.
const std = @import("std");
const Allocator = std.mem.Allocator;
const png = @import("png.zig");
const reduce = @import("reduce.zig");
const search = @import("search.zig");
const fast = @import("fast.zig");
const encode = @import("encode.zig");
const par = @import("par.zig");
const Image = png.Image;
const Rgba = reduce.Rgba;

pub const Error = error{BadAnimation};

/// Refuse animations whose frames add up to more pixels than this.
const max_pixels = 1 << 28;

const none = 0;
const background = 1;
const previous = 2;
const source = 0;
const over = 1;
const clear: Rgba = @splat(0);

const Frame = struct {
    x: u32 = 0,
    y: u32 = 0,
    w: u32,
    h: u32,
    /// Numerator and denominator as stored in the file.
    delay: [4]u8,
    dispose: u8,
    blend: u8,
    px: []Rgba,
};

const Anim = struct {
    w: u32,
    h: u32,
    plays: u32,
    frames: []Frame,
    /// A default image that is not part of the animation.
    still: ?[]Rgba,
};

fn be32(d: []const u8) u32 {
    return std.mem.readInt(u32, d[0..4], .big);
}

fn read(arena: Allocator, f: *const png.File) !Anim {
    var r: Anim = .{ .w = f.fmt.w, .h = f.fmt.h, .plays = 0, .frames = &.{}, .still = null };
    var frames: std.ArrayList(Frame) = .empty;
    var data: std.ArrayList(std.ArrayList(u8)) = .empty; // fdAT payload per frame
    var seq: u32 = 0;
    var count: ?u32 = null;
    var idat = false;
    var first_is_default = false;
    var total: u64 = 0;
    for (f.chunks) |*c| {
        if (c.is("acTL")) {
            if (count != null or idat or c.data.len != 8) return error.BadAnimation;
            count = be32(c.data);
            r.plays = be32(c.data[4..]);
        } else if (c.is("fcTL")) {
            const d = c.data;
            if (d.len != 26 or be32(d) != seq) return error.BadAnimation;
            seq += 1;
            const fr: Frame = .{ .w = be32(d[4..]), .h = be32(d[8..]), .x = be32(d[12..]), .y = be32(d[16..]), .delay = d[20..24].*, .dispose = d[24], .blend = d[25], .px = &.{} };
            if (fr.w == 0 or fr.h == 0 or @as(u64, fr.x) + fr.w > r.w or @as(u64, fr.y) + fr.h > r.h or fr.dispose > 2 or fr.blend > 1) return error.BadAnimation;
            if (!idat) {
                if (frames.items.len > 0 or fr.w != r.w or fr.h != r.h) return error.BadAnimation;
                first_is_default = true;
            }
            total += @as(u64, fr.w) * fr.h;
            if (total > max_pixels) return error.TooLarge;
            try frames.append(arena, fr);
            try data.append(arena, .empty);
        } else if (c.is("fdAT")) {
            if (c.data.len < 4 or be32(c.data) != seq or !idat or frames.items.len == 0) return error.BadAnimation;
            if (first_is_default and frames.items.len == 1) return error.BadAnimation;
            seq += 1;
            try data.items[data.items.len - 1].appendSlice(arena, c.data[4..]);
        } else if (c.is("IDAT")) idat = true;
    }
    if (frames.items.len == 0 or count != @as(u32, @intCast(frames.items.len))) return error.BadAnimation;
    r.frames = frames.items;
    var colors: Image = .{ .fmt = f.fmt, .data = &.{} };
    try png.readColors(arena, f, &colors);
    for (r.frames, data.items, 0..) |*fr, d, i| {
        fr.px = try pixels(arena, f, &colors, fr.w, fr.h, if (first_is_default and i == 0) f.idat else d.items);
        if (i == 0 and fr.dispose == previous) fr.dispose = background;
    }
    if (!first_is_default) r.still = try pixels(arena, f, &colors, r.w, r.h, f.idat);
    return r;
}

fn pixels(arena: Allocator, f: *const png.File, colors: *const Image, w: u32, h: u32, z: []const u8) ![]Rgba {
    var im = colors.*;
    im.fmt.w = w;
    im.fmt.h = h;
    im.data = try png.decodePixels(arena, im.fmt, f.interlaced, z, null);
    return reduce.toRgba(arena, im);
}

/// Plays an animation frame by frame.
const Player = struct {
    a: *const Anim,
    canvas: []Rgba,
    saved: []Rgba,
    next: usize = 0,
    /// A translucent pixel was blended onto a visible one, where decoders may round differently.
    inexact: bool = false,

    fn init(arena: Allocator, a: *const Anim) !Player {
        const n = @as(usize, a.w) * a.h;
        const r: Player = .{ .a = a, .canvas = try arena.alloc(Rgba, n), .saved = try arena.alloc(Rgba, n) };
        @memset(r.canvas, clear);
        return r;
    }

    fn row(p: *const Player, buf: []Rgba, f: *const Frame, y: usize) []Rgba {
        return buf[(f.y + y) * @as(usize, p.a.w) + f.x ..][0..f.w];
    }

    /// Undo the last frame as it asks for; the canvas is then what the next frame draws on.
    fn dispose(p: *Player) void {
        if (p.next == 0) return;
        const f = &p.a.frames[p.next - 1];
        for (0..f.h) |y| switch (f.dispose) {
            background => @memset(p.row(p.canvas, f, y), clear),
            previous => @memcpy(p.row(p.canvas, f, y), p.row(p.saved, f, y)),
            else => {},
        };
    }

    fn draw(p: *Player) void {
        const f = &p.a.frames[p.next];
        p.next += 1;
        if (f.dispose == previous) @memcpy(p.saved, p.canvas);
        for (0..f.h) |y| {
            const src = f.px[y * f.w ..][0..f.w];
            const dst = p.row(p.canvas, f, y);
            if (f.blend == source) @memcpy(dst, src) else for (dst, src) |*d, s| {
                if (s[3] == 0) continue;
                if (s[3] == 255 or d[3] == 0) {
                    d.* = s;
                    continue;
                }
                p.inexact = true;
                const u = @as(u32, s[3]) * 255;
                const v = (255 - @as(u32, s[3])) * d[3];
                for (0..3) |k| d[k] = @intCast((s[k] * u + d[k] * v) / (u + v));
                d[3] = @intCast((u + v) / 255);
            }
        }
    }
};

fn visible(p: Rgba) u32 {
    return if (p[3] == 0) 0 else @bitCast(p);
}

/// One way to turn canvas `base` into canvas `want`.
const Cut = struct {
    dispose: u8, // of the previous frame, which leads to `base`
    base: []const Rgba,
    want: []const Rgba,
    w: usize, // of the canvas
    blend: u8,
    frame: ?Frame = null,
    bits: f64 = std.math.inf(f64),

    fn make(c: *Cut, gpa: Allocator, arena: Allocator) !void {
        const w = c.w;
        const h = c.want.len / w;
        var x0 = w;
        var x1: usize = 0;
        var y0: usize = h;
        var y1: usize = 0;
        for (0..h) |y| {
            const u = c.base[y * w ..][0..w];
            const v = c.want[y * w ..][0..w];
            const l = for (u, v, 0..) |p, q, x| {
                if (visible(p) != visible(q)) break x;
            } else continue;
            var e = w;
            while (visible(u[e - 1]) == visible(v[e - 1])) e -= 1;
            x0 = @min(x0, l);
            x1 = @max(x1, e);
            y0 = @min(y0, y);
            y1 = y + 1;
        }
        if (y1 == 0) { // nothing changes, but a frame needs at least one pixel
            x0 = 0;
            x1 = 1;
            y0 = 0;
            y1 = 1;
        }
        const fw = x1 - x0;
        const px = try arena.alloc(Rgba, fw * (y1 - y0));
        for (y0..y1) |y| for (c.base[y * w ..][x0..x1], c.want[y * w ..][x0..x1], px[(y - y0) * fw ..][0..fw]) |p, q, *o| {
            const keeps = visible(p) == visible(q);
            // "Over" can only paint opaque pixels, or anything visible onto emptiness.
            if (c.blend == over and !keeps and q[3] != 255 and !(p[3] == 0 and q[3] != 0)) return;
            o.* = if (q[3] == 0 or (c.blend == over and keeps)) clear else q;
        };
        c.frame = .{ .x = @intCast(x0), .y = @intCast(y0), .w = @intCast(fw), .h = @intCast(y1 - y0), .delay = undefined, .dispose = none, .blend = c.blend, .px = px };
        const im: Image = .{ .fmt = .{ .w = @intCast(fw), .h = @intCast(y1 - y0), .color = .rgba, .depth = 8 }, .data = std.mem.sliceAsBytes(px) };
        c.bits = try quickSize(gpa, &im);
    }
};

/// Rough compressed size of an image in bits.
pub fn quickSize(gpa: Allocator, im: *const Image) !f64 {
    var t: search.Filtered = try .init(gpa, im);
    defer t.deinit(gpa);
    var low = std.math.inf(f64);
    for ([_]search.Strategy{ .none, .up, .sad }) |s| {
        try search.apply(gpa, s, &t, 0, t.filters.len);
        low = @min(low, try fast.estimate(gpa, t.buf, true, null));
    }
    return low;
}

/// The same playback with every frame cut to what changes, choosing how the frame before it is
/// disposed of and whether unchanged pixels are repeated or left transparent. Null when the result
/// would depend on how a decoder rounds.
fn recut(gpa: Allocator, arena: Allocator, a: *const Anim) !?Anim {
    var p: Player = try .init(arena, a);
    const n = p.canvas.len;
    const under = try arena.alloc(Rgba, n); // the canvas the last output frame was drawn on
    const shown = try arena.alloc(Rgba, n); // ... and what it looks like with that frame
    const wiped = try arena.alloc(Rgba, n); // ... with the frame's area cleared
    @memset(under, clear);
    var out = a.*;
    out.frames = try arena.alloc(Frame, a.frames.len);
    for (a.frames, out.frames, 0..) |*f, *g, i| {
        p.dispose();
        p.draw();
        if (p.inexact) return null;
        if (i == 0) {
            // The canvas starts out empty, and the default image always covers all of it.
            const px = try arena.dupe(Rgba, p.canvas);
            for (px) |*q| if (q[3] == 0) {
                q.* = clear;
            };
            g.* = .{ .w = a.w, .h = a.h, .delay = f.delay, .dispose = none, .blend = source, .px = px };
        } else {
            const last = &out.frames[i - 1];
            @memcpy(wiped, shown);
            for (0..last.h) |y| @memset(wiped[(last.y + y) * @as(usize, a.w) + last.x ..][0..last.w], clear);
            var cuts: [6]Cut = undefined;
            for (&cuts, 0..) |*c, k| c.* = .{
                .dispose = @intCast(k / 2),
                .base = ([_][]const Rgba{ shown, wiped, under })[k / 2],
                .want = p.canvas,
                .w = a.w,
                .blend = @intCast(k % 2),
            };
            // "Previous" means "background" for the first frame.
            const Ctx = struct { gpa: Allocator, arenas: []std.heap.ArenaAllocator, cuts: []Cut };
            var arenas: [6]std.heap.ArenaAllocator = @splat(.init(gpa));
            defer for (&arenas) |*x| x.deinit();
            try par.each(if (i == 1) 4 else 6, Ctx{ .gpa = gpa, .arenas = &arenas, .cuts = &cuts }, struct {
                fn go(c: Ctx, k: usize) anyerror!void {
                    try c.cuts[k].make(c.gpa, c.arenas[k].allocator());
                }
            }.go);
            var best = &cuts[0];
            for (cuts[1..]) |*c| if (c.bits < best.bits) {
                best = c;
            };
            last.dispose = best.dispose;
            if (best.dispose != previous) @memcpy(under, best.base);
            g.* = best.frame.?;
            g.delay = f.delay;
            g.px = try arena.dupe(Rgba, g.px);
        }
        @memcpy(shown, p.canvas);
    }
    if (out.still) |s| {
        const t = try arena.dupe(Rgba, s);
        for (t) |*q| if (q[3] == 0) {
            q.* = clear;
        };
        out.still = t;
    }
    return out;
}

/// The still image (if any) followed by all frames, in one representation.
fn images(arena: Allocator, a: *const Anim, like: *const Image) ![]Image {
    const extra = @intFromBool(a.still != null);
    const r = try arena.alloc(Image, a.frames.len + extra);
    if (a.still) |s| r[0] = try reduce.express(arena, s, a.w, a.h, like);
    for (r[extra..], a.frames) |*im, *f| im.* = try reduce.express(arena, f.px, f.w, f.h, like);
    return r;
}

const Plan = struct { a: Anim, ims: []Image, bits: f64 };

/// Estimate `a` in each promising representation and update `best`.
fn consider(gpa: Allocator, arena: Allocator, a: Anim, o: encode.Options, best: *?Plan) !void {
    var n: usize = 0;
    if (a.still) |s| n += s.len;
    for (a.frames) |*f| n += f.px.len;
    const all = try arena.alloc(Rgba, n);
    n = 0;
    if (a.still) |s| {
        @memcpy(all[0..s.len], s);
        n = s.len;
    }
    for (a.frames) |*f| {
        @memcpy(all[n..][0..f.px.len], f.px);
        n += f.px.len;
    }
    // Recut frames have no hidden colours left to preserve, so a colour key may be invented.
    const free = o.alpha or for (all) |p| {
        if (p[3] == 0 and @as(u32, @bitCast(p)) != 0) break false;
    } else true;
    for (try reduce.fromRgba(arena, all, null, @intCast(n), 1, .{ .alpha = free }, &.{})) |*like| {
        const ims = try images(arena, &a, like);
        const bits = try arena.alloc(f64, ims.len);
        const Ctx = struct { gpa: Allocator, ims: []Image, bits: []f64 };
        try par.each(ims.len, Ctx{ .gpa = gpa, .ims = ims, .bits = bits }, struct {
            fn f(c: Ctx, i: usize) anyerror!void {
                c.bits[i] = try quickSize(c.gpa, &c.ims[i]);
            }
        }.f);
        var sum = search.overhead(like);
        for (bits) |b| sum += b;
        if (o.debug) std.debug.print("  animation as {t}{d}: est {d:.0}\n", .{ like.fmt.color, like.fmt.depth, sum / 8 });
        if (best.* == null or sum < best.*.?.bits) best.* = .{ .a = a, .ims = ims, .bits = sum };
    }
}

/// Optimise an animated file; see [`encode.optimize`].
pub fn optimize(gpa: Allocator, arena: Allocator, file: *const png.File, o: encode.Options) ![]u8 {
    if (file.fmt.depth == 16) return error.DeepAnimation;
    const a = try read(arena, file);
    var best: ?Plan = null;
    if (o.alpha) {
        for (a.frames) |*f| for (f.px) |*p| if (p[3] == 0) {
            p.* = clear;
        };
        if (a.still) |s| for (s) |*p| if (p[3] == 0) {
            p.* = clear;
        };
    }
    try consider(gpa, arena, a, o, &best);
    if (try recut(gpa, arena, &a)) |b| try consider(gpa, arena, b, o, &best);
    const plan = &best.?;

    const zs = try arena.alloc([]u8, plan.ims.len);
    @memset(zs, &.{});
    defer for (zs) |z| gpa.free(z);
    const Ctx = struct { gpa: Allocator, ims: []Image, zs: [][]u8, o: encode.Options };
    try par.each(zs.len, Ctx{ .gpa = gpa, .ims = plan.ims, .zs = zs, .o = o }, struct {
        fn f(c: Ctx, i: usize) anyerror!void {
            c.zs[i] = try encode.compress(c.gpa, &c.ims[i], c.o);
        }
    }.f);

    var w: png.Writer = .{ .gpa = gpa };
    errdefer w.out.deinit(gpa);
    const im = &plan.ims[0];
    try w.header(.{ .w = a.w, .h = a.h, .color = im.fmt.color, .depth = im.fmt.depth });
    try encode.copyChunks(&w, file, .before_plte, o, im);
    try w.palette(im);
    try encode.copyChunks(&w, file, .before_idat, o, im);
    var ctl: [8]u8 = undefined;
    std.mem.writeInt(u32, ctl[0..4], @intCast(a.frames.len), .big);
    std.mem.writeInt(u32, ctl[4..8], a.plays, .big);
    try w.chunk("acTL", &.{&ctl});
    var seq: u32 = 0;
    var at: usize = 0;
    if (a.still != null) {
        try w.chunk("IDAT", &.{zs[0]});
        at = 1;
    }
    for (plan.a.frames, 0..) |*f, i| {
        var h: [26]u8 = undefined;
        for ([_]u32{ seq, f.w, f.h, f.x, f.y }, 0..) |v, k| std.mem.writeInt(u32, h[4 * k ..][0..4], v, .big);
        h[20..24].* = f.delay;
        h[24] = f.dispose;
        h[25] = f.blend;
        try w.chunk("fcTL", &.{&h});
        seq += 1;
        if (i == 0 and a.still == null) {
            try w.chunk("IDAT", &.{zs[0]});
        } else {
            try w.chunk("fdAT", &.{ &std.mem.toBytes(std.mem.nativeToBig(u32, seq)), zs[at] });
            seq += 1;
        }
        at += 1;
    }
    try encode.copyChunks(&w, file, .after_idat, o, im);
    try w.chunk("IEND", &.{});
    if (o.verify and !(plays(arena, &a, w.out.items) catch |e| if (e == error.OutOfMemory) return e else false)) return error.VerifyFailed;
    return w.out.toOwnedSlice(gpa);
}

/// Whether `file` plays exactly like `a`.
fn plays(arena: Allocator, a: *const Anim, file: []const u8) !bool {
    const f = try png.parse(arena, file);
    const b = try read(arena, &f);
    if (a.w != b.w or a.h != b.h or a.plays != b.plays or a.frames.len != b.frames.len) return false;
    if ((a.still == null) != (b.still == null)) return false;
    if (a.still) |s| if (!sameCanvas(s, b.still.?)) return false;
    var p: Player = try .init(arena, a);
    var q: Player = try .init(arena, &b);
    for (a.frames, b.frames) |*x, *y| {
        if (!std.mem.eql(u8, &x.delay, &y.delay)) return false;
        p.dispose();
        q.dispose();
        p.draw();
        q.draw();
        if (!sameCanvas(p.canvas, q.canvas)) return false;
    }
    return true;
}

fn sameCanvas(x: []const Rgba, y: []const Rgba) bool {
    for (x, y) |a, b| if (visible(a) != visible(b)) return false;
    return true;
}

test "animations play the same" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(11);
    const r = prng.random();
    for (0..24) |round| {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const w = r.intRangeAtMost(u32, 1, 40);
        const h = r.intRangeAtMost(u32, 1, 30);
        const translucent = round % 4 == 3;
        const n = r.intRangeAtMost(u32, 1, 6);
        var out: png.Writer = .{ .gpa = arena };
        try out.header(.{ .w = w, .h = h, .color = .rgba, .depth = 8 });
        try out.chunk("acTL", &.{ &std.mem.toBytes(std.mem.nativeToBig(u32, n)), &std.mem.toBytes(std.mem.nativeToBig(u32, 3)) });
        const still = round % 3 == 0;
        var seq: u32 = 0;
        for (0..n + @intFromBool(still)) |i| {
            const is_still = still and i == 0;
            const full = i == 0;
            const fw = if (full) w else r.intRangeAtMost(u32, 1, w);
            const fh = if (full) h else r.intRangeAtMost(u32, 1, h);
            const px = try arena.alloc(Rgba, fw * fh);
            for (px, 0..) |*p, k| {
                const v: u8 = @truncate(k / 7 % 5 * 40);
                p.* = .{ v, @intCast(round), v / 2, if (r.int(u8) < 60) 0 else if (translucent and r.boolean()) 128 else 255 };
            }
            const im: Image = .{ .fmt = .{ .w = fw, .h = fh, .color = .rgba, .depth = 8 }, .data = std.mem.sliceAsBytes(px) };
            const z = try encode.compress(arena, &im, .{ .level = 0 });
            if (!is_still) {
                var c: [26]u8 = undefined;
                for ([_]u32{ seq, fw, fh, r.intRangeAtMost(u32, 0, w - fw), r.intRangeAtMost(u32, 0, h - fh) }, 0..) |v, k| std.mem.writeInt(u32, c[4 * k ..][0..4], v, .big);
                c[20..24].* = .{ 0, @intCast(i), 0, 25 };
                c[24] = r.intRangeAtMost(u8, 0, 2);
                c[25] = r.intRangeAtMost(u8, 0, 1);
                try out.chunk("fcTL", &.{&c});
                seq += 1;
            }
            if (i == 0) try out.chunk("IDAT", &.{z}) else {
                try out.chunk("fdAT", &.{ &std.mem.toBytes(std.mem.nativeToBig(u32, seq)), z });
                seq += 1;
            }
        }
        try out.chunk("IEND", &.{});
        for ([_]u8{ 0, 2 }) |lv| {
            const z = try encode.optimize(gpa, out.out.items, .{ .level = lv, .alpha = round % 2 == 0 });
            defer gpa.free(z);
            const f = try png.parse(arena, z);
            try std.testing.expect(f.animated);
        }
    }
}
