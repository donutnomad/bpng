//! The optimiser: levels, candidate selection and file assembly.
const std = @import("std");
const Allocator = std.mem.Allocator;
const png = @import("png.zig");
const reduce = @import("reduce.zig");
const search = @import("search.zig");
const df = @import("deflate.zig");
const fast = @import("fast.zig");
const par = @import("par.zig");
const turbo = @import("turbo.zig");
const apng = @import("apng.zig");
const lossy = @import("lossy.zig");
const ssim2 = @import("ssim2.zig");
const verify = @import("verify.zig");
const Image = png.Image;
const Filtered = search.Filtered;

pub const Options = struct {
    level: u8 = 2,
    /// Allow changing the colour of fully transparent pixels.
    alpha: bool = false,
    /// Drop metadata that does not affect rendering.
    strip: bool = false,
    /// Decode the result and compare it with the input before returning it.
    verify: bool = true,
    debug: bool = false,
    /// Allow visible change down to this SSIMULACRA2 score; see `lossyLevel`.
    lossy: ?f64 = null,
    /// Allow changes of pixels to get along with this many colours (2 to 256). Excludes `lossy`.
    colors: ?u16 = null,
};

/// The quality behind the lossy levels 1 (smallest) to 5 (finest), which users choose from.
pub fn lossyLevel(n: usize) ?f64 {
    const scores = [_]f64{ 72, 77, 83, 88, 90 };
    return if (n >= 1 and n <= scores.len) scores[n - 1] else null;
}
pub const default_lossy_level = 3;

const Level = struct {
    strategies: []const search.Strategy,
    /// Switching penalties (bits) of the strategy mixtures to try.
    penalties: []const f32 = &.{ 40, 400, 4000 },
    /// Measure the mixtures too, rather than trust the sum of their rows.
    measure: bool = true,
    /// Candidates that get a real DEFLATE pass.
    keep: usize,
    /// How many of those have their filters refined, chosen by a quick `trial`, and how the `first` round
    /// goes. Only the best of them gets further rounds: by then the order hardly changes any more.
    race: ?struct { n: usize, trial: df.Options, first: search.Refine } = null,
    /// Price-guided filter rounds; without any, the best estimate goes straight to the final pass.
    rounds: u32,
    refine: search.Refine = .{},
    /// DEFLATE effort while searching, and for the final pass.
    probe: df.Options = .{},
    final: df.Options,
};

/// Settings for level `n` and `raw` bytes of pixels. Small images get more effort: it costs next to nothing.
fn level(n: u8, raw: usize) Level {
    const S = search.Strategy;
    const some = &[_]S{ .none, .sub, .up, .paeth, .sad, .entropy };
    const all = &[_]S{ .none, .sub, .up, .avg, .paeth, .sad, .entropy, .bigrams };
    const size = raw >> 10;
    if (n < 3 and size < 48) return .{
        .strategies = some,
        .penalties = &.{ 40, 400 },
        .keep = 1,
        .rounds = if (n < 2) 1 else 2,
        .refine = .{ .depth = 4, .nice = 96, .ahead = 1 },
        .probe = .{ .nice = 32, .depth = 12, .iters = 1, .rounds = 1 },
        .final = .{ .depth = if (n < 2) 48 else 100, .iters = if (n < 2) 2 else 4, .rounds = 1 },
    };
    const small = size < 1200;
    const quick: df.Options = .{ .chain = true, .depth = 16, .iters = 1, .rounds = 1, .first = 1 };
    return switch (n) {
        0, 1 => .{
            .strategies = &.{ .none, .up, .sad },
            .penalties = &.{400},
            .measure = false,
            .keep = 1,
            .rounds = 0,
            .final = .{ .chain = true, .depth = 16, .iters = 2, .rounds = 1, .first = 1 },
        },
        2 => .{
            .strategies = some,
            .keep = 1,
            .rounds = 0,
            .final = .{ .depth = 24, .iters = 4, .rounds = 1, .first = 1 },
        },
        3 => .{
            .strategies = all,
            .keep = if (small) 2 else 1,
            .rounds = 2,
            .refine = .{ .depth = 4, .nice = 96, .ahead = 1 },
            .probe = .{ .nice = 64, .depth = 24, .iters = 2, .rounds = 1 },
            .final = .{ .depth = 300, .iters = 4, .rounds = 1, .slots = true },
        },
        else => .{
            .strategies = all,
            .keep = 5,
            .race = .{ .n = 2, .trial = quick, .first = .{ .depth = 8, .nice = 258, .ahead = 1 } },
            .rounds = 8,
            .refine = .{ .depth = 32, .nice = 258, .ahead = 2 },
            .probe = .{ .nice = 128, .depth = 48, .iters = 3, .rounds = 2 },
            .final = .{ .depth = 2000, .iters = 24, .rounds = 6, .slots = true, .short = 48 },
        },
    };
}

/// Phase timer for `--debug`.
const Lap = struct {
    on: bool,
    t: u64 = 0,
    fn mark(l: *Lap, name: []const u8) void {
        if (!l.on or @import("builtin").os.tag != .macos) return;
        const now = std.c.mach_absolute_time() * 125 / 3 / 1000;
        if (l.t != 0 and name.len > 0) std.debug.print("  [{s}: {d:.1} ms]\n", .{ name, @as(f64, @floatFromInt(now - l.t)) / 1000 });
        l.t = now;
    }
};

fn exactBits(im: *const Image, b: *const df.Blocks) f64 {
    return @as(f64, @floatFromInt(b.bits())) + search.overhead(im);
}

/// One way to filter one candidate image.
const Try = struct {
    f: Filtered,
    how: union(enum) { pure: search.Strategy, mix: f32 },
    /// Estimated bits of each row.
    costs: []f32 = &.{},
};

/// Bytes of filtered data per parallel estimation task.
const band_bytes = 256 << 10;

fn bandCount(f: *const Filtered) usize {
    return std.math.clamp(f.buf.len / band_bytes, 1, f.filters.len);
}

/// Estimate every attempt in parallel bands of rows.
fn rank(gpa: Allocator, all: []Try) !void {
    const Job = struct { t: *Try, k: usize, n: usize, bits: f64 = 0 };
    var n: usize = 0;
    for (all) |*t| n += bandCount(&t.f);
    const jobs = try gpa.alloc(Job, n);
    defer gpa.free(jobs);
    n = 0;
    for (all) |*t| {
        const bands = bandCount(&t.f);
        for (0..bands) |k| {
            jobs[n] = .{ .t = t, .k = k, .n = bands };
            n += 1;
        }
    }
    const Ctx = struct { gpa: Allocator, jobs: []Job };
    try par.each(n, Ctx{ .gpa = gpa, .jobs = jobs }, struct {
        fn f(c: Ctx, i: usize) anyerror!void {
            const j = &c.jobs[i];
            const t = &j.t.f;
            const h = t.filters.len;
            const y0 = h * j.k / j.n;
            const y1 = h * (j.k + 1) / j.n;
            const stride = t.buf.len / h;
            j.bits = try fast.estimate(c.gpa, t.buf[y0 * stride .. y1 * stride], false, j.t.costs[y0..y1]);
        }
    }.f);
    for (all) |*t| t.f.bits = search.overhead(t.f.im);
    for (jobs) |*j| j.t.f.bits += j.bits;
}

/// Filters an image with every strategy and estimates the results: one job per band and strategy,
/// from top to bottom.
const Ranking = struct {
    gpa: Allocator,
    tries: []Try,
    jobs: []Job,

    const Job = struct { filtered: par.Gate = .{}, ranked: par.Gate = .{}, bits: f64 = 0 };

    fn init(gpa: Allocator, arena: Allocator, im: *const Image, lv: *const Level) !Ranking {
        const n = lv.strategies.len;
        const tries = try arena.alloc(Try, n + @intFromBool(im.filters != null));
        var made: usize = 0;
        errdefer for (tries[0..made]) |*t| t.f.deinit(gpa);
        for (tries, 0..) |*t, i| {
            // The source's own filters come last: they often equal one of the strategies.
            t.* = .{ .f = try .init(gpa, im), .how = .{ .pure = if (i < n) lv.strategies[i] else .source } };
            made += 1;
            t.costs = try arena.alloc(f32, t.f.filters.len);
        }
        const jobs = try arena.alloc(Job, tries.len * bandCount(&tries[0].f));
        @memset(jobs, .{});
        return .{ .gpa = gpa, .tries = tries, .jobs = jobs };
    }

    fn band(r: *const Ranking, i: usize) struct { usize, usize } {
        const h = r.tries[0].f.filters.len;
        const k = i / r.tries.len;
        const n = r.jobs.len / r.tries.len;
        return .{ h * k / n, h * (k + 1) / n };
    }

    fn run(r: *Ranking, i: usize) anyerror!void {
        const n = r.tries.len;
        const s = i % n;
        const y0, const y1 = r.band(i);
        const j = &r.jobs[i];
        const t = &r.tries[s];
        defer j.ranked.open();
        const stride = t.f.buf.len / t.f.filters.len;
        {
            defer j.filtered.open();
            try search.apply(r.gpa, t.how.pure, &t.f, y0, y1);
        }
        if (t.how.pure == .source) for (r.tries[0..s], r.jobs[i - s .. i]) |*q, *o| {
            o.filtered.wait();
            if (!std.mem.eql(u8, q.f.filters[y0..y1], t.f.filters[y0..y1])) continue;
            o.ranked.wait();
            @memcpy(t.costs[y0..y1], q.costs[y0..y1]);
            j.bits = o.bits;
            return;
        };
        j.bits = try fast.estimate(r.gpa, t.f.buf[y0 * stride .. y1 * stride], false, t.costs[y0..y1]);
    }

    /// Instead of [`run`], when the results no longer matter: just let those go on who wait for them.
    fn skip(r: *Ranking, i: usize) void {
        r.jobs[i].filtered.open();
        r.jobs[i].ranked.open();
    }

    /// Total the bands once every job is done.
    fn finish(r: *Ranking) void {
        for (r.tries, 0..) |*t, s| {
            t.f.bits = search.overhead(t.f.im);
            var i = s;
            while (i < r.jobs.len) : (i += r.tries.len) t.f.bits += r.jobs[i].bits;
        }
    }
    fn deinit(r: *Ranking) void {
        for (r.tries) |*t| t.f.deinit(r.gpa);
    }
};

/// Work that can start while the image is still being decoded. Once the first rows show which
/// representation will be chosen, the image is ranked (or, at the fastest level, encoded) band by
/// band as the rows come in. The result is the same as without the head start; a guess that the rest
/// of the image does not bear out is dropped.
const Early = struct {
    gpa: Allocator,
    arena: Allocator,
    o: Options,
    src: Image = undefined,
    /// What gets compressed: the source, or its RGB part when it seems to be opaque.
    im: Image = undefined,
    /// Null for images that need the thorough analysis; then nothing starts early.
    colors: ?reduce.Proof = null,
    work: union(enum) { none, rank: Ranking, turbo: turbo.Encoder } = .none,
    /// Opens once `work` is settled.
    settled: par.Gate = .{},
    bands: []Band = &.{},
    ready: usize = 0,
    failed: std.atomic.Value(bool) = .init(false),

    const Band = struct { y1: usize = 0, decoded: par.Gate = .{}, converted: par.Gate = .{} };

    pub fn begin(e: *Early, im: *const Image) !usize {
        if (!reduce.Proof.possible(im, e.o.alpha)) return 0;
        e.src = im.*;
        e.colors = try .init(e.arena, im);
        // An upper bound; jobs without work return at once.
        const n = im.data.len / @min(band_bytes, turbo.min_band) + 2;
        e.bands = try e.arena.alloc(Band, n);
        @memset(e.bands, .{});
        return if (e.o.level == 0) n else n * (level(e.o.level, im.data.len).strategies.len + 1);
    }

    /// Jobs per band.
    fn per(e: *const Early) usize {
        return if (e.work == .rank) e.work.rank.tries.len else 1;
    }

    fn settle(e: *Early, kind: reduce.Proof.Kind) !void {
        e.im = e.src;
        if (kind == .solid) {
            e.im.fmt.color = .rgb;
            e.im.filters = null;
        }
        if (e.o.level == 0) {
            const t: turbo.Encoder = try .init(e.gpa, &e.src, kind == .solid);
            e.bands = e.bands[0..t.bands.len];
            for (e.bands, t.bands) |*b, *x| b.y1 = x.y1;
            e.work = .{ .turbo = t };
        } else {
            if (kind == .solid) e.im.data = try e.arena.alloc(u8, e.src.data.len / 4 * 3);
            const lv = level(e.o.level, e.im.data.len);
            const r: Ranking = try .init(e.gpa, e.arena, &e.im, &lv);
            e.bands = e.bands[0 .. r.jobs.len / r.tries.len];
            for (e.bands, 0..) |*b, k| b.y1 = r.band(k * r.tries.len)[1];
            e.work = .{ .rank = r };
        }
    }

    pub fn rows(e: *Early, n: usize) void {
        if (e.work == .none) {
            const colors = if (e.colors) |*c| c else return;
            // No sign after half the image: leave it to the thorough analysis.
            if (n > e.src.fmt.h / 2) return e.settled.open();
            const kind = colors.kind(n) orelse return;
            e.settle(kind) catch return e.failed.store(true, .monotonic);
            e.settled.open();
        }
        while (e.ready < e.bands.len and e.bands[e.ready].y1 <= n) : (e.ready += 1) e.bands[e.ready].decoded.open();
    }
    pub fn end(e: *Early, ok: bool) void {
        if (!ok) e.failed.store(true, .monotonic);
        for (e.bands[e.ready..]) |*b| b.decoded.open();
        e.settled.open();
    }
    pub fn run(e: *Early, i: usize) anyerror!void {
        e.settled.wait();
        if (e.work == .none) return;
        const k = i / e.per();
        if (k >= e.bands.len) return;
        const b = &e.bands[k];
        if (e.work == .rank and e.src.fmt.color != e.im.fmt.color) {
            if (i % e.per() == 0) {
                defer b.converted.open();
                b.decoded.wait();
                const w: usize = e.im.fmt.w;
                const y0 = if (k == 0) 0 else e.bands[k - 1].y1;
                if (!e.failed.load(.monotonic) and !reduce.dropAlpha(e.src.data[y0 * w * 4 .. b.y1 * w * 4], e.im.data[y0 * w * 3 .. b.y1 * w * 3])) e.failed.store(true, .monotonic);
            }
            b.converted.wait();
            // Filters look at the row above.
            if (k > 0) e.bands[k - 1].converted.wait();
        } else b.decoded.wait();
        const failed = e.failed.load(.monotonic);
        switch (e.work) {
            .none => {},
            // Another job of the band may have seen no failure yet, and wait for this one.
            .rank => |*r| if (failed) r.skip(i) else try r.run(i),
            .turbo => |*t| if (failed) t.skip(i) else if (!try t.run(i)) e.failed.store(true, .monotonic),
        }
    }
    /// Whether the results count.
    fn valid(e: *const Early) bool {
        return e.work != .none and !e.failed.load(.monotonic);
    }
    fn deinit(e: *Early) void {
        switch (e.work) {
            .none => {},
            inline else => |*x| x.deinit(),
        }
    }
};

fn blockRegions(arena: Allocator, blocks: []const df.Block) ![]df.Region {
    const r = try arena.alloc(df.Region, blocks.len);
    for (r, blocks) |*x, *b| x.* = .{ .end = b.end, .freq = b.freq };
    return r;
}

const Solution = struct {
    im: *const Image,
    zlib: []u8,
    marks: df.Marks = .{},
    /// `im` is RGB, but its data still has the alpha channel.
    alpha_left: bool = false,

    fn deinit(s: *Solution, gpa: Allocator) void {
        gpa.free(s.zlib);
        s.marks.deinit(gpa);
    }
    fn size(s: Solution) f64 {
        return @as(f64, @floatFromInt(s.zlib.len * 8)) + search.overhead(s.im);
    }
};

/// Repeated improvement of one attempt's row filters.
const Climb = struct {
    arena: std.heap.ArenaAllocator,
    /// The best version so far, its statistics and its size.
    f: *Filtered,
    regions: []df.Region = &.{},
    bits: f64 = std.math.inf(f64),
    gaps: []f32 = &.{},
    known: [5]?[]const f32 = @splat(null),
    /// Further rounds would not help.
    done: bool = false,

    /// One trial compression supplies prices, and a size to compare attempts by; after that every round
    /// measures its own result.
    fn start(c: *Climb, gpa: Allocator, probe: df.Options, all: []const Try, debug: bool) !void {
        const arena = c.arena.allocator();
        const im = c.f.im;
        for (all) |*q| if (q.how == .pure and q.f.im == im and @backingInt(q.how.pure) < 5) {
            c.known[@backingInt(q.how.pure)] = q.costs;
        };
        var blocks = try df.optimize(gpa, c.f.buf, probe, &.{});
        defer blocks.deinit(gpa);
        c.bits = exactBits(im, &blocks);
        if (debug) std.debug.print("  start {t}{d}: est {d:.0} real {d:.0}\n", .{ im.fmt.color, im.fmt.depth, c.f.bits / 8, c.bits / 8 });
        c.regions = try blockRegions(arena, blocks.items);
        c.gaps = try arena.alloc(f32, c.f.filters.len);
        @memset(c.gaps, 0);
    }

    fn round(c: *Climb, gpa: Allocator, o: search.Refine, debug: bool) !void {
        const arena = c.arena.allocator();
        const im = c.f.im;
        const next = try arena.create(Filtered);
        next.* = try .init(arena, im);
        next.copyFrom(c.f);
        const got = try search.refineFilters(gpa, next, c.regions, c.gaps, c.known, o);
        defer gpa.free(got.regions);
        const now = @as(f64, @floatFromInt(got.bits)) + search.overhead(im);
        if (debug) std.debug.print("    round: {d} rows changed, {d:.0}\n", .{ got.changed, now / 8 });
        c.done = true;
        if (now >= c.bits) return;
        const gain = 1 - now / c.bits;
        c.bits = now;
        c.f = next;
        c.regions = try arena.dupe(df.Region, got.regions);
        c.done = gain < 0.0001 or got.changed * 64 < c.f.filters.len;
    }

    fn smaller(_: void, x: Climb, y: Climb) bool {
        return x.bits < y.bits;
    }
};

/// Compress the best of several equivalent images. The result's zlib stream is owned by `gpa`.
/// `early` is the finished ranking of a single image, if there is one.
fn solve(gpa: Allocator, ims: []const Image, o: Options, early: ?*Ranking) !Solution {
    var lv = level(o.level, ims[0].data.len);
    // An image in few colours has a third of the bytes, and filters do little for it.
    if (o.colors != null and o.level == 2) lv.final = .{ .depth = 100, .iters = 4, .rounds = 1 };
    var lap: Lap = .{ .on = o.debug };
    lap.mark("");
    // Attempts: every image with every strategy, then the source's own filters, then mixtures.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var list: std.ArrayList(Try) = .empty;
    defer for (list.items) |*t| t.f.deinit(gpa);
    if (early) |r| {
        try list.appendSlice(arena, r.tries);
        r.tries = &.{};
    } else {
        const rs = try arena.alloc(Ranking, ims.len);
        var jobs: usize = 0;
        for (rs, ims) |*r, *im| {
            r.* = try .init(gpa, arena, im, &lv);
            errdefer r.deinit();
            try list.appendSlice(arena, r.tries);
            jobs += r.jobs.len;
        }
        try par.each(jobs, rs, struct {
            fn f(all: []Ranking, nth: usize) anyerror!void {
                var i = nth;
                var k: usize = 0;
                while (i >= all[k].jobs.len) : (k += 1) i -= all[k].jobs.len;
                try all[k].run(i);
            }
        }.f);
        var n: usize = 0;
        for (rs) |*r| {
            r.finish();
            for (r.tries) |*t| {
                list.items[n].f.bits = t.f.bits;
                n += 1;
            }
        }
    }
    const n_pure = list.items.len;
    for (ims) |*im| for (lv.penalties) |p| {
        try list.append(arena, .{ .f = try .init(gpa, im), .how = .{ .mix = p } });
        const t = &list.items[list.items.len - 1];
        t.costs = try arena.alloc(f32, t.f.filters.len);
    };
    const all = list.items;
    const Mix = struct {
        gpa: Allocator,
        all: []Try,
        n_pure: usize,
        fn f(c: @This(), i: usize) anyerror!void {
            const t = &c.all[c.n_pure + i];
            var src: [16]Filtered = undefined;
            var costs: [16][]const f32 = undefined;
            var n: usize = 0;
            for (c.all[0..c.n_pure]) |*q| if (q.f.im == t.f.im) {
                src[n] = q.f;
                costs[n] = q.costs;
                n += 1;
            };
            t.f.bits = search.overhead(t.f.im) + try search.mix(c.gpa, src[0..n], costs[0..n], t.how.mix, &t.f);
        }
    };
    try par.each(all.len - n_pure, Mix{ .gpa = gpa, .all = all, .n_pure = n_pure }, Mix.f);
    if (lv.measure) try rank(gpa, all[n_pure..]);
    if (o.debug) for (all) |*t| switch (t.how) {
        .pure => |s| std.debug.print("  {t}{d} {t}: est {d:.0}\n", .{ t.f.im.fmt.color, t.f.im.fmt.depth, s, t.f.bits / 8 }),
        .mix => |p| std.debug.print("  {t}{d} mix {d}: est {d:.0}\n", .{ t.f.im.fmt.color, t.f.im.fmt.depth, p, t.f.bits / 8 }),
    };
    std.sort.block(Try, all, {}, struct {
        fn less(_: void, x: Try, y: Try) bool {
            return x.f.bits < y.f.bits;
        }
    }.less);

    lap.mark("rank strategies");
    // Different strategies often agree; keep one of each.
    var distinct: usize = 1;
    for (1..all.len) |i| {
        const dup = for (all[0..distinct]) |*t| {
            if (t.f.im == all[i].f.im and std.mem.eql(u8, t.f.filters, all[i].f.filters)) break true;
        } else false;
        if (dup) continue;
        std.mem.swap(Try, &all[distinct], &all[i]);
        distinct += 1;
    }

    var best = &all[0].f;
    // Block statistics of `best`, when known.
    var hint: []const df.Region = &.{};
    const climbs = try arena.alloc(Climb, if (lv.rounds > 0) @min(lv.keep, distinct) else 0);
    for (climbs, all[0..climbs.len]) |*c, *t| c.* = .{ .arena = .init(gpa), .f = &t.f };
    defer for (climbs) |*c| c.arena.deinit();
    const Climbing = struct {
        gpa: Allocator,
        lv: *const Level,
        all: []const Try,
        climbs: []Climb,
        debug: bool,
        fn trial(c: @This(), i: usize) anyerror!void {
            try c.climbs[i].start(c.gpa, c.lv.race.?.trial, c.all, c.debug);
        }
        fn start(c: @This(), i: usize) anyerror!void {
            try c.climbs[i].start(c.gpa, c.lv.probe, c.all, c.debug);
        }
        fn first(c: @This(), i: usize) anyerror!void {
            // Sizes from here on are measured in bands, and not to be compared with the trial's.
            c.climbs[i].bits = std.math.inf(f64);
            try c.climbs[i].round(c.gpa, if (c.lv.race) |r| r.first else c.lv.refine, c.debug);
        }
        fn rest(c: @This(), i: usize) anyerror!void {
            const x = &c.climbs[i];
            if (c.lv.race != null) x.done = false;
            for (1..c.lv.rounds) |_| {
                if (x.done) break;
                try x.round(c.gpa, c.lv.refine, c.debug);
            }
        }
    };
    var run: Climbing = .{ .gpa = gpa, .lv = &lv, .all = all, .climbs = climbs, .debug = o.debug };
    if (lv.race) |x| if (climbs.len > x.n) {
        try par.each(climbs.len, run, Climbing.trial);
        std.sort.block(Climb, climbs, {}, Climb.smaller);
        run.climbs = climbs[0..x.n];
    };
    try par.each(run.climbs.len, run, Climbing.start);
    try par.each(run.climbs.len, run, Climbing.first);
    if (lv.race != null) {
        std.sort.block(Climb, run.climbs, {}, Climb.smaller);
        run.climbs = run.climbs[0..1];
    }
    try par.each(run.climbs.len, run, Climbing.rest);
    var low = std.math.inf(f64);
    for (run.climbs) |*c| if (c.bits < low) {
        low = c.bits;
        best = c.f;
        hint = c.regions;
    };
    if (climbs.len > 0) lap.mark("refine rows");
    var fin = try df.optimize(gpa, best.buf, lv.final, hint);
    defer fin.deinit(gpa);
    lap.mark("final parse");
    if (o.debug) std.debug.print("  final {t}{d}: {d:.0} in {d} blocks\n", .{ best.im.fmt.color, best.im.fmt.depth, exactBits(best.im, &fin) / 8, fin.items.len });
    var r: Solution = .{ .im = best.im, .zlib = undefined };
    errdefer r.marks.deinit(gpa);
    r.zlib = try df.emitMarked(gpa, best.buf, fin.items, &r.marks);
    return r;
}

/// Without the representations that a quick look shows to be far behind.
fn hopeful(gpa: Allocator, arena: Allocator, ims: []Image) ![]Image {
    const bits = try arena.alloc(f64, ims.len);
    const Ctx = struct { gpa: Allocator, ims: []const Image, bits: []f64 };
    try par.each(ims.len, Ctx{ .gpa = gpa, .ims = ims, .bits = bits }, struct {
        fn f(c: Ctx, i: usize) anyerror!void {
            c.bits[i] = try apng.quickSize(c.gpa, &c.ims[i], false) + search.overhead(&c.ims[i]);
        }
    }.f);
    const low = std.mem.min(f64, bits);
    var n: usize = 0;
    for (ims, bits) |im, b| if (b < 1.25 * low + 4096) {
        ims[n] = im;
        n += 1;
    };
    return ims[0..n];
}

pub const Error = png.Error || error{VerifyFailed} || anyerror;

/// SSIMULACRA2 score of the PNG file `y` against the PNG file `x`.
pub fn compare(gpa: Allocator, x: []const u8, y: []const u8) !f64 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var px: [2][]reduce.Rgba = undefined;
    var fmt: [2]png.Format = undefined;
    for ([_][]const u8{ x, y }, &px, &fmt) |bytes, *o, *f| {
        const file = try png.parse(arena, bytes);
        const im = try png.decode(arena, &file);
        o.* = try reduce.toRgba(arena, im);
        f.* = im.fmt;
    }
    if (fmt[0].w != fmt[1].w or fmt[0].h != fmt[1].h) return error.DifferentSize;
    var r: ssim2.Reference = try .init(gpa, px[0], fmt[0].w, fmt[0].h);
    defer r.deinit();
    return r.score(gpa, px[1]);
}

/// Optimise a PNG file. Returns a new file owned by `gpa`; it may be larger than the input.
pub fn optimize(gpa: Allocator, input: []const u8, o: Options) ![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lap: Lap = .{ .on = o.debug };
    lap.mark("");
    const file = try png.parse(arena, input);
    if (file.animated) return apng.optimize(gpa, arena, &file, o);
    var early: Early = .{ .gpa = gpa, .arena = arena, .o = o };
    defer early.deinit();
    const im = if (o.lossy == null and o.colors == null) try png.decodeWith(arena, &file, &early) else try png.decode(arena, &file);
    lap.mark("decode");
    var sol: ?Solution = null;
    errdefer if (sol) |*r| r.deinit(gpa);
    var shown = im;
    const altered = if (o.colors) |n|
        try lossy.recolor(gpa, arena, im, n, o.level)
    else if (o.lossy) |target|
        try lossy.approximate(gpa, arena, im, target, o.level, o.debug)
    else
        null;
    if (altered) |near| {
        lap.mark("approximate");
        // The search has settled filters and colours; only a small palette can still be packed.
        const settled = near.filters != null and (near.fmt.color != .indexed or near.palette.len > 16);
        const ims = if (settled) try arena.dupe(Image, &.{near}) else try reduce.candidates(arena, near, .{ .thorough = o.level >= 3 });
        var p = o;
        // Next to the search for a score, a thorough finish costs little.
        if (o.level < 3) p.level = @max(o.level + @intFromBool(o.colors == null), 2);
        sol = try solve(gpa, ims, p, null);
        shown = near;
    }
    var ims: []Image = if (early.valid()) @as(*[1]Image, &early.im) else try reduce.candidates(arena, im, .{ .alpha = o.alpha, .thorough = o.level >= 3, .first = o.level == 0 });
    if (ims.len > 1 and (o.level > 1 or o.lossy != null)) ims = try hopeful(gpa, arena, ims);
    lap.mark("reduce");
    // Some images are smallest unchanged.
    const wanted = if (sol != null and o.colors != null) false else if (sol) |r| for (ims) |*c| {
        if (try apng.quickSize(gpa, c, false) < 1.1 * r.size()) break true;
    } else false else true;
    if (wanted) {
        var exact: Solution = if (early.valid() and early.work == .rank) blk: {
            early.work.rank.finish();
            break :blk try solve(gpa, ims, o, &early.work.rank);
        } else if (o.level > 0 or o.lossy != null) exact: {
            var p = o;
            // As thorough as the finish of a lossy result.
            if (o.lossy != null and altered == null and o.level < 3) p.level = @max(o.level + 1, 2);
            break :exact try solve(gpa, ims, p, null);
        } else blk: {
            var r: Solution = .{ .im = &ims[0], .zlib = undefined };
            errdefer r.marks.deinit(gpa);
            if (early.valid()) {
                r.alpha_left = early.work.turbo.drop_alpha;
                r.zlib = try early.work.turbo.finish(&r.marks);
            } else r.zlib = try turbo.encode(gpa, &ims[0], &r.marks);
            break :blk r;
        };
        if (sol == null or exact.size() <= sol.?.size()) {
            if (sol) |*r| r.deinit(gpa);
            sol = exact;
            shown = im;
        } else exact.deinit(gpa);
    }
    var best = sol.?;
    sol = null;
    defer best.deinit(gpa);

    lap.mark("solve + emit");
    var w: png.Writer = .{ .gpa = gpa };
    errdefer w.out.deinit(gpa);
    try w.header(best.im.fmt);
    // Metadata keeps its position relative to PLTE and IDAT.
    try copyChunks(&w, &file, .before_plte, o, best.im);
    try w.palette(best.im);
    try copyChunks(&w, &file, .before_idat, o, best.im);
    try w.chunk("IDAT", &.{best.zlib});
    try copyChunks(&w, &file, .after_idat, o, best.im);
    try w.chunk("IEND", &.{});
    const claims: verify.Claims = .{ .im = best.im, .alpha_left = best.alpha_left, .marks = best.marks.list.items };
    if (o.verify and !(verify.shows(gpa, &shown, w.out.items, o.alpha, claims) catch |e| if (e == error.OutOfMemory) return e else false)) return error.VerifyFailed;
    lap.mark("write + verify");
    return w.out.toOwnedSlice(gpa);
}

/// Compress one image as it is into a zlib stream owned by `gpa`.
pub fn compress(gpa: Allocator, im: *const Image, o: Options) ![]u8 {
    if (o.level == 0) return turbo.encode(gpa, im, null);
    var r = try solve(gpa, im[0..1], o, null);
    r.marks.deinit(gpa);
    return r.zlib;
}

const Where = enum { before_plte, before_idat, after_idat };

/// Copy the metadata that belongs at `where`, minus what the new representation invalidates.
pub fn copyChunks(w: *png.Writer, f: *const png.File, where: Where, o: Options, im: *const Image) !void {
    var plte = false;
    var idat = false;
    const has_plte = for (f.chunks) |*c| {
        if (c.is("PLTE")) break true;
    } else false;
    for (f.chunks) |*c| {
        if (c.is("PLTE")) plte = true;
        if (c.is("IDAT")) idat = true;
        if (c.critical() or c.is("tRNS") or c.is("acTL") or c.is("fcTL") or c.is("fdAT")) continue;
        // Colour-space chunks must precede PLTE; without one in the source, everything else follows it.
        const early = c.is("gAMA") or c.is("cHRM") or c.is("sRGB") or c.is("iCCP") or c.is("cICP") or c.is("mDCV") or c.is("cLLI") or c.is("sBIT");
        const pos: Where = if (idat) .after_idat else if (if (has_plte) !plte else early) .before_plte else .before_idat;
        if (pos != where) continue;
        // These describe samples or palette entries of the old representation.
        const same_layout = im.fmt.color == f.fmt.color and im.fmt.depth == f.fmt.depth;
        if ((c.is("sBIT") or c.is("bKGD")) and (!same_layout or im.fmt.color == .indexed)) continue;
        if (c.is("hIST")) continue;
        if (o.strip) {
            const renders = early and !c.is("sBIT") or c.is("pHYs");
            if (!renders) continue;
        }
        try w.chunk(&c.name, &.{c.data});
    }
}
