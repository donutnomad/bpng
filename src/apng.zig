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
    if (r.frames[0].dispose == previous) r.frames[0].dispose = background;
    if (!first_is_default) r.still = &.{};
    const Ctx = struct { arena: Allocator, f: *const png.File, colors: *const Image, r: *Anim, data: []const std.ArrayList(u8) };
    try par.each(r.frames.len + 1, Ctx{ .arena = arena, .f = f, .colors = &colors, .r = &r, .data = data.items }, struct {
        fn go(c: Ctx, i: usize) anyerror!void {
            if (i == c.r.frames.len) {
                if (c.r.still) |*x| x.* = try pixels(c.arena, c.f, c.colors, c.r.w, c.r.h, c.f.idat);
                return;
            }
            const fr = &c.r.frames[i];
            fr.px = try pixels(c.arena, c.f, c.colors, fr.w, fr.h, if (c.r.still == null and i == 0) c.f.idat else c.data[i].items);
        }
    }.go);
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

const Area = struct { x: usize, y: usize, w: usize, h: usize };

/// The area of a canvas that looks different in `b` than in `a`; one pixel if none does.
fn changed(a: []const Rgba, b: []const Rgba, w: usize) Area {
    const h = b.len / w;
    var x0 = w;
    var x1: usize = 0;
    var y0: usize = h;
    var y1: usize = 0;
    for (0..h) |y| {
        const u = a[y * w ..][0..w];
        const v = b[y * w ..][0..w];
        if (std.mem.eql(u8, std.mem.sliceAsBytes(u), std.mem.sliceAsBytes(v))) continue;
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
    return if (y1 == 0) .{ .x = 0, .y = 0, .w = 1, .h = 1 } else .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
}

/// One way to turn canvas `base` into canvas `want`.
const Cut = struct {
    dispose: u8 = none, // of the previous frame, which leads to `base`
    base: []const Rgba = &.{},
    frame: ?Frame = null,
    bits: f64 = std.math.inf(f64),

    /// The smallest frame that does it, if there is one with this `blend`.
    fn make(c: *Cut, arena: Allocator, want: []const Rgba, w: usize, blend: u8) !void {
        const r = changed(c.base, want, w);
        const x0, const y0, const fw = .{ r.x, r.y, r.w };
        const x1, const y1 = .{ x0 + fw, y0 + r.h };
        const px = try arena.alloc(Rgba, fw * (y1 - y0));
        for (y0..y1) |y| for (c.base[y * w ..][x0..x1], want[y * w ..][x0..x1], px[(y - y0) * fw ..][0..fw]) |p, q, *o| {
            const keeps = visible(p) == visible(q);
            // "Over" can only paint opaque pixels, or anything visible onto emptiness.
            if (blend == over and !keeps and q[3] != 255 and !(p[3] == 0 and q[3] != 0)) return;
            o.* = if (q[3] == 0 or (blend == over and keeps)) clear else q;
        };
        c.frame = .{ .x = @intCast(x0), .y = @intCast(y0), .w = @intCast(fw), .h = @intCast(y1 - y0), .delay = undefined, .dispose = none, .blend = blend, .px = px };
    }
};

/// All ways to cut one frame: for each disposal of the frame before, painting everything or only what
/// changes.
const Cuts = struct {
    arena: std.heap.ArenaAllocator,
    c: [6]Cut = @splat(.{}),

    /// Make cuts `from..to`. Before the frame the canvas looked like `shown`; the frame before changed
    /// `last` of it and was drawn on `under`.
    fn make(s: *Cuts, gpa: Allocator, from: usize, to: usize, want: []const Rgba, w: usize, shown: []const Rgba, last: Area, under: []const Rgba, hasty: bool) !void {
        const arena = s.arena.allocator();
        for (s.c[from..to], from..) |*c, k| {
            c.* = .{ .dispose = @intCast(k / 2) };
            c.base = if (k % 2 == 1) s.c[k - 1].base else switch (c.dispose) {
                none => shown,
                background => wiped: {
                    const r = try arena.dupe(Rgba, shown);
                    for (0..last.h) |y| @memset(r[(last.y + y) * w + last.x ..][0..last.w], clear);
                    break :wiped r;
                },
                else => under,
            };
            try c.make(arena, want, w, @intCast(k % 2));
            // Often several come to the same. Then the first is as good as any.
            const f = c.frame orelse continue;
            for (s.c[0..k]) |*o| if (o.frame) |*g| if (f.x == g.x and f.y == g.y and f.w == g.w and f.h == g.h and
                std.mem.eql(u8, std.mem.sliceAsBytes(f.px), std.mem.sliceAsBytes(g.px)))
            {
                c.frame = null;
                break;
            };
        }
        const Ctx = struct { gpa: Allocator, c: []Cut, bits: [6][quick.len]f64 = @splat(@splat(std.math.inf(f64))), hasty: bool };
        var ctx: Ctx = .{ .gpa = gpa, .c = s.c[from..to], .hasty = hasty };
        try par.each((to - from) * quick.len, &ctx, struct {
            fn go(x: *Ctx, i: usize) anyerror!void {
                const k = i / quick.len;
                const f = x.c[k].frame orelse return;
                const im: Image = .{ .fmt = .{ .w = f.w, .h = f.h, .color = .rgba, .depth = 8 }, .data = std.mem.sliceAsBytes(f.px) };
                x.bits[k][i % quick.len] = try sizeWith(x.gpa, &im, quick[i % quick.len], x.hasty);
            }
        }.go);
        for (ctx.c, ctx.bits[0 .. to - from]) |*c, *b| c.bits = std.mem.min(f64, b);
    }
    fn best(s: *const Cuts) *const Cut {
        var r = &s.c[0];
        for (s.c[1..]) |*c| if (c.bits < r.bits) {
            r = c;
        };
        return r;
    }
};

const quick = [_]search.Strategy{ .none, .up, .sad };

/// Rough compressed size of an image in bits.
pub fn quickSize(gpa: Allocator, im: *const Image, hasty: bool) !f64 {
    var low = std.math.inf(f64);
    for (quick) |s| low = @min(low, try sizeWith(gpa, im, s, hasty));
    return low;
}

/// The same for one filter strategy. Being `hasty` means to look at a part of a large image only.
fn sizeWith(gpa: Allocator, im: *const Image, s: search.Strategy, hasty: bool) !f64 {
    var t: search.Filtered = try .init(gpa, im);
    defer t.deinit(gpa);
    const h = t.filters.len;
    const stride = t.buf.len / h;
    const parts = 4;
    const rows = (16 << 10) / stride + 1;
    if (!hasty or rows * parts * 2 > h) {
        try search.apply(gpa, s, &t, 0, h);
        return fast.estimate(gpa, t.buf, true, null);
    }
    var bits: f64 = 0;
    for (0..parts) |i| {
        const y = (h - rows) * (2 * i + 1) / (2 * parts);
        try search.apply(gpa, s, &t, y, y + rows);
        bits += try fast.estimate(gpa, t.buf[y * stride ..][0 .. rows * stride], true, null);
    }
    return bits * @as(f64, @floatFromInt(h)) / @as(f64, @floatFromInt(rows * parts));
}

/// The same playback with every frame cut to what changes, choosing how the frame before it is
/// disposed of and whether unchanged pixels are repeated or left transparent. Null when the result
/// would depend on how a decoder rounds.
fn recut(gpa: Allocator, arena: Allocator, a: *const Anim, hasty: bool) !?Anim {
    var p: Player = try .init(arena, a);
    const n = p.canvas.len;
    const w: usize = a.w;
    const all: Area = .{ .x = 0, .y = 0, .w = a.w, .h = a.h };
    var out = a.*;
    out.frames = try arena.alloc(Frame, a.frames.len);
    // Several frames are cut at a time. What the canvas looks like after each is certain, but not yet
    // what the frame before will be: guess that it was drawn on the canvas as the one before it left it.
    const room = if (par.width() == 1) 1 else std.math.clamp((32 << 20) / (n * @sizeOf(Rgba)), 1, 32);
    const canvas = try arena.alloc([]Rgba, room + 2); // the two before those frames, then theirs
    for (canvas) |*c| c.* = try arena.alloc(Rgba, n);
    @memset(canvas[1], clear);
    const under = try arena.alloc(Rgba, n); // what the last output frame was drawn on
    @memset(under, clear);
    const jobs = try arena.alloc(Cuts, room);
    var guessed = true; // right about the last output frame

    const Ctx = struct { gpa: Allocator, w: usize, all: Area, first: usize, canvas: []const []Rgba, jobs: []Cuts, hasty: bool };
    var first: usize = 0;
    while (first < a.frames.len) : (first += room) {
        const count = @min(room, a.frames.len - first);
        for (canvas[2..][0..count]) |c| {
            p.dispose();
            p.draw();
            if (p.inexact) return null;
            @memcpy(c, p.canvas);
        }
        for (jobs[0..count]) |*j| j.* = .{ .arena = .init(gpa) };
        defer for (jobs[0..count]) |*j| j.arena.deinit();
        // One at a time there is no need to guess.
        if (room > 1) try par.each(count, Ctx{ .gpa = gpa, .w = w, .all = all, .first = first, .canvas = canvas, .jobs = jobs, .hasty = hasty }, struct {
            fn go(c: Ctx, k: usize) anyerror!void {
                const i = c.first + k;
                if (i == 0) return;
                const last = if (i == 1) c.all else changed(c.canvas[k], c.canvas[k + 1], c.w);
                // "Previous" means "background" for the first frame.
                try c.jobs[k].make(c.gpa, 0, if (i == 1) 4 else 6, c.canvas[k + 2], c.w, c.canvas[k + 1], last, c.canvas[k], c.hasty);
            }
        }.go);
        for (jobs[0..count], 0..) |*j, k| {
            const i = first + k;
            const g = &out.frames[i];
            const want = canvas[k + 2];
            if (i == 0) {
                // The canvas starts out empty, and the default image always covers all of it.
                const px = try arena.dupe(Rgba, want);
                for (px) |*q| if (q[3] == 0) {
                    q.* = clear;
                };
                g.* = .{ .w = a.w, .h = a.h, .delay = a.frames[i].delay, .dispose = none, .blend = source, .px = px };
                continue;
            }
            const last = &out.frames[i - 1];
            const from: usize = if (room == 1) 0 else if (guessed) 6 else 2;
            if (from < 6) try j.make(gpa, from, if (i == 1) 4 else 6, want, w, canvas[k + 1], .{ .x = last.x, .y = last.y, .w = last.w, .h = last.h }, under, hasty);
            const best = j.best();
            last.dispose = best.dispose;
            guessed = best.dispose == none;
            if (best.dispose != previous) @memcpy(under, best.base);
            g.* = best.frame.?;
            g.delay = a.frames[i].delay;
            g.px = try arena.dupe(Rgba, g.px);
        }
        // The last two are the ones before the next frames.
        for (0..2) |k| std.mem.swap([]Rgba, &canvas[k], &canvas[count + k]);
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
    const Ctx = struct { arena: Allocator, a: *const Anim, like: *const Image, r: []Image, extra: usize };
    try par.each(r.len, Ctx{ .arena = arena, .a = a, .like = like, .r = r, .extra = extra }, struct {
        fn go(c: Ctx, i: usize) anyerror!void {
            c.r[i] = if (i < c.extra) try reduce.express(c.arena, c.a.still.?, c.a.w, c.a.h, c.like) else frame: {
                const f = &c.a.frames[i - c.extra];
                break :frame try reduce.express(c.arena, f.px, f.w, f.h, c.like);
            };
        }
    }.go);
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
        const Ctx = struct { gpa: Allocator, ims: []Image, bits: []f64, hasty: bool };
        try par.each(ims.len, Ctx{ .gpa = gpa, .ims = ims, .bits = bits, .hasty = o.level < 2 }, struct {
            fn f(c: Ctx, i: usize) anyerror!void {
                c.bits[i] = try quickSize(c.gpa, &c.ims[i], c.hasty);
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
    if (o.alpha) {
        for (a.frames) |*f| for (f.px) |*p| if (p[3] == 0) {
            p.* = clear;
        };
        if (a.still) |s| for (s) |*p| if (p[3] == 0) {
            p.* = clear;
        };
    }
    // The frames as they are, and cut anew.
    const Two = struct { gpa: Allocator, arena: Allocator, a: *const Anim, o: encode.Options, plans: [2]?Plan = @splat(null) };
    var two: Two = .{ .gpa = gpa, .arena = arena, .a = &a, .o = o };
    try par.each(2, &two, struct {
        fn go(t: *Two, i: usize) anyerror!void {
            const x = if (i == 0) t.a.* else try recut(t.gpa, t.arena, t.a, t.o.level < 2) orelse return;
            try consider(t.gpa, t.arena, x, t.o, &t.plans[i]);
        }
    }.go);
    const plan = if (two.plans[1] != null and two.plans[1].?.bits < two.plans[0].?.bits) &two.plans[1].? else &two.plans[0].?;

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
    if (std.mem.eql(u8, std.mem.sliceAsBytes(x), std.mem.sliceAsBytes(y))) return true;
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
        const n = if (round % 8 == 5) 70 else r.intRangeAtMost(u32, 1, 6);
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
            // How many frames are cut at a time makes no difference.
            par.setThreads(1);
            defer par.setThreads(0);
            const y = try encode.optimize(gpa, out.out.items, .{ .level = lv, .alpha = round % 2 == 0 });
            defer gpa.free(y);
            try std.testing.expectEqualSlices(u8, y, z);
        }
    }
}
