const std = @import("std");
const Io = std.Io;
const bpng = @import("bpng");

const usage =
    "bpng " ++ bpng.version ++
    \\ - PNG optimizer
    \\
    \\Usage: bpng [options] <file.png>...
    \\
    \\Files are replaced in place unless --out or --dir is given; a file that cannot
    \\be made smaller is left alone. Every result is decoded and compared first.
    \\
    \\  -0 .. -4        effort: 0 fastest, 2 balanced (default), 4 smallest
    \\  -l1 .. -l5      lossy: 1 smallest, with visible traces; 3 hard to notice in normal
    \\                  use; 5 almost indistinguishable. Animations stay lossless.
    \\  --lossy[=N]     the same as -lN, default 3
    \\  --colors[=N]    at most N colors (2 to 256, default 256), as close to the original
    \\                  as possible
    \\  --in-place      let --lossy and --colors replace the originals
    \\  --out FILE      write to FILE (single input)
    \\  --dir DIR       write into DIR
    \\  --strip         drop metadata that does not affect rendering
    \\  --alpha         allow changing the color of fully transparent pixels
    \\  --no-verify     skip the final decode-and-compare
    \\  -j N            use at most N threads
    \\  -q              print errors only
    \\  -h, --help      show this help
    \\  -V, --version   show the version
    \\
    ;
/// `zig build lab` makes a second program for tuning and measuring, which also takes a score instead of
/// a level (--lossy=83.5) and prints scores (--score A B).
const lab = @import("config").lab;

const Args = struct {
    o: bpng.encode.Options = .{},
    out: ?[]const u8 = null,
    dir: ?[]const u8 = null,
    quiet: bool = false,
    score: bool = false,
    in_place: bool = false,
    files: std.ArrayList([]const u8) = .empty,
};

fn lossyLevel(s: []const u8) f64 {
    return bpng.encode.lossyLevel(std.fmt.parseInt(usize, s, 10) catch 0) orelse fail("no lossy level '{s}'; the levels are 1 to 5", .{s});
}

fn fail(comptime fmt: []const u8, a: anytype) noreturn {
    std.debug.print("bpng: " ++ fmt ++ "\n", a);
    std.process.exit(2);
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);
    var a: Args = .{};
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const s: []const u8 = argv[i];
        const eql = struct {
            fn f(x: []const u8, y: []const u8) bool {
                return std.mem.eql(u8, x, y);
            }
        }.f;
        if (s.len == 2 and s[0] == '-' and s[1] >= '0' and s[1] <= '4') {
            a.o.level = s[1] - '0';
        } else if (eql(s, "--out") or eql(s, "--dir") or eql(s, "-j")) {
            i += 1;
            if (i == argv.len) fail("{s} needs a value", .{s});
            if (eql(s, "--out")) a.out = argv[i] else if (eql(s, "--dir")) a.dir = argv[i] else {
                bpng.par.setThreads(std.fmt.parseInt(usize, argv[i], 10) catch fail("bad thread count '{s}'", .{argv[i]}));
            }
        } else if (eql(s, "--strip")) {
            a.o.strip = true;
        } else if (eql(s, "--alpha")) {
            a.o.alpha = true;
        } else if (eql(s, "--no-verify")) {
            a.o.verify = false;
        } else if (eql(s, "--debug")) {
            a.o.debug = true;
        } else if (eql(s, "--colors")) {
            a.o.colors = 256;
        } else if (std.mem.startsWith(u8, s, "--colors=")) {
            const v = s["--colors=".len..];
            a.o.colors = std.fmt.parseInt(u16, v, 10) catch 0;
            if (a.o.colors.? < 2 or a.o.colors.? > 256) fail("--colors needs a number from 2 to 256, not '{s}'", .{v});
        } else if (eql(s, "--lossy")) {
            a.o.lossy = bpng.encode.lossyLevel(bpng.encode.default_lossy_level);
        } else if (s.len > 2 and std.mem.startsWith(u8, s, "-l")) {
            a.o.lossy = lossyLevel(s[2..]);
        } else if (std.mem.startsWith(u8, s, "--lossy=")) {
            const v = s["--lossy=".len..];
            a.o.lossy = if (lab) std.fmt.parseFloat(f64, v) catch fail("bad score '{s}'", .{v}) else lossyLevel(v);
        } else if (eql(s, "--in-place")) {
            a.in_place = true;
        } else if (lab and eql(s, "--score")) {
            a.score = true;
        } else if (eql(s, "-q")) {
            a.quiet = true;
        } else if (eql(s, "-h") or eql(s, "--help")) {
            try Io.File.stdout().writeStreamingAll(io, usage);
            return 0;
        } else if (eql(s, "-V") or eql(s, "--version")) {
            try Io.File.stdout().writeStreamingAll(io, "bpng " ++ bpng.version ++ "\n");
            return 0;
        } else if (s.len > 1 and s[0] == '-') {
            fail("unknown option '{s}' (see --help)", .{s});
        } else try a.files.append(arena, s);
    }
    if (a.files.items.len == 0) {
        std.debug.print("{s}", .{usage});
        return 2;
    }
    if (a.score) {
        const n = a.files.items.len;
        if (n % 2 != 0) fail("--score compares pairs of files", .{});
        for (0..n / 2) |k| {
            const v = compareFiles(arena, io, a.files.items[2 * k], a.files.items[2 * k + 1]) catch |e| fail("cannot compare: {s}", .{explain(e)});
            var buf: [64]u8 = undefined;
            try Io.File.stdout().writeStreamingAll(io, try std.fmt.bufPrint(&buf, "{d:.3}\n", .{v}));
        }
        return 0;
    }
    if (a.out != null and a.files.items.len > 1) fail("--out works with a single input; use --dir", .{});
    if (a.o.lossy != null and a.o.colors != null) fail("--lossy and --colors are two different goals; choose one", .{});
    const alters = a.o.lossy != null or a.o.colors != null;
    if (alters and a.out == null and a.dir == null and !a.in_place) fail("{s} would overwrite the originals for good; add --out, --dir or --in-place", .{if (a.o.lossy != null) "--lossy" else "--colors"});
    if (a.dir) |d| try Io.Dir.cwd().createDirPath(io, d);

    if (a.dir != null) {
        // Two inputs with the same name would overwrite each other's result.
        var seen: std.StringHashMapUnmanaged([]const u8) = .empty;
        for (a.files.items) |f| {
            const e = try seen.getOrPut(arena, std.fs.path.basename(f));
            if (e.found_existing) fail("'{s}' and '{s}' would both be written to the same file in '{s}'", .{ e.value_ptr.*, f, a.dir.? });
            e.value_ptr.* = f;
        }
    }

    // Biggest first, several at a time as long as their working memory stays moderate.
    const jobs = try arena.alloc(Job, a.files.items.len);
    for (jobs, a.files.items) |*j, f| j.* = .{ .path = f, .memory = workingMemory(io, f, alters) };
    std.sort.block(Job, jobs, {}, struct {
        fn less(_: void, x: Job, y: Job) bool {
            return x.memory > y.memory;
        }
    }.less);
    var ctx: Ctx = .{ .io = io, .a = &a, .jobs = jobs };
    var from: usize = 0;
    while (from < jobs.len) {
        var to = from;
        var sum: u64 = 0;
        while (to < jobs.len and (to == from or sum + jobs[to].memory <= batch_memory)) : (to += 1) sum += jobs[to].memory;
        ctx.jobs = jobs[from..to];
        try bpng.par.each(to - from, &ctx, Ctx.run);
        from = to;
    }
    return @intFromBool(ctx.bad.load(.monotonic));
}

const batch_memory = 3 << 30;
const Job = struct { path: []const u8, memory: u64 };

const Ctx = struct {
    io: Io,
    a: *const Args,
    jobs: []const Job,
    bad: std.atomic.Value(bool) = .init(false),

    fn run(c: *Ctx, i: usize) anyerror!void {
        const f = c.jobs[i].path;
        one(std.heap.smp_allocator, c.io, f, c.a) catch |e| {
            c.bad.store(true, .monotonic);
            std.debug.print("bpng: {s}: {s}\n", .{ f, explain(e) });
        };
    }
};

/// Rough peak memory for optimising a file, from its header; unreadable files count as nothing
/// (their error is reported when their turn comes).
fn workingMemory(io: Io, path: []const u8, lossy: bool) u64 {
    const f = Io.Dir.cwd().openFile(io, path, .{}) catch return 0;
    defer f.close(io);
    var h: [26]u8 = undefined;
    const n = f.readPositionalAll(io, &h, 0) catch return 0;
    if (n < h.len or !std.mem.eql(u8, h[12..16], "IHDR")) return 0;
    const px = @as(u64, std.mem.readInt(u32, h[16..20], .big)) *| std.mem.readInt(u32, h[20..24], .big);
    const channels: u64 = switch (h[25]) {
        2 => 3,
        4 => 2,
        6 => 4,
        else => 1,
    };
    return px *| @max(channels * @max(h[24] / 8, 1) * 24, @as(u64, if (lossy) 200 else 0));
}

fn compareFiles(arena: std.mem.Allocator, io: Io, x: []const u8, y: []const u8) !f64 {
    const cwd = Io.Dir.cwd();
    return bpng.encode.compare(std.heap.smp_allocator, try cwd.readFileAlloc(io, x, arena, .unlimited), try cwd.readFileAlloc(io, y, arena, .unlimited));
}

fn explain(e: anyerror) []const u8 {
    return switch (e) {
        error.FileNotFound => "file not found",
        error.NotPng => "not a PNG file",
        error.BadCrc, error.BadChunk, error.BadHeader, error.BadPalette, error.BadFilter, error.BadZlib, error.Checksum => "damaged PNG file; left unchanged",
        error.Truncated, error.MissingData => "PNG file is cut short; left unchanged",
        error.TooLarge => "image is too large",
        error.DifferentSize => "the images have different sizes",
        error.BadAnimation => "damaged animation; left unchanged",
        error.DeepAnimation => "16-bit animations are not supported; left unchanged",
        error.VerifyFailed => "internal error: the result did not match the original; nothing was written",
        error.OutOfMemory => "not enough memory",
        else => @errorName(e),
    };
}

fn one(gpa: std.mem.Allocator, io: Io, path: []const u8, a: *const Args) !void {
    const cwd = Io.Dir.cwd();
    const in = try cwd.readFileAlloc(io, path, gpa, .unlimited);
    defer gpa.free(in);
    const out = try bpng.encode.optimize(gpa, in, a.o);
    defer gpa.free(out);
    const better = out.len < in.len;
    const data = if (better) out else in;
    var buf: [4096]u8 = undefined;
    const dest = if (a.out) |o| o else if (a.dir) |d| try std.fmt.bufPrint(&buf, "{s}/{s}", .{ d, std.fs.path.basename(path) }) else path;
    if (better or a.out != null or a.dir != null) {
        // Write next to the destination and rename, so an interrupted run never leaves half a file.
        var af = try cwd.createFileAtomic(io, dest, .{ .replace = true });
        defer af.deinit(io);
        try af.file.writeStreamingAll(io, data);
        try af.replace(io);
    }
    if (!a.quiet) {
        const pct = 100 - 100 * @as(f64, @floatFromInt(data.len)) / @as(f64, @floatFromInt(in.len));
        std.debug.print("{s}: {d} -> {d} bytes (-{d:.1}%)\n", .{ path, in.len, data.len, pct });
    }
}
