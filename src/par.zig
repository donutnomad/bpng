//! Scoped data parallelism with one process-wide thread budget, so nested and
//! multi-file parallelism never oversubscribes the machine.
const std = @import("std");
const builtin = @import("builtin");

const threaded = !builtin.single_threaded;
/// Threads the process may use, 0 = one per processor.
var limit: std.atomic.Value(usize) = .init(0);
/// Extra threads running now.
var busy: std.atomic.Value(usize) = .init(0);

/// Set the total number of threads the process may use; 0 = one per processor. Threads that are
/// already running finish their work.
pub fn setThreads(n: usize) void {
    limit.store(n, .monotonic);
}

fn allowed() usize {
    const n = limit.load(.monotonic);
    if (n != 0) return n;
    const cpus = if (threaded) std.Thread.getCpuCount() catch 1 else 1;
    return limit.cmpxchgStrong(0, cpus, .monotonic, .monotonic) orelse cpus;
}

/// Threads that could join a parallel section right now, including the caller.
pub fn width() usize {
    return @max(allowed() -| busy.load(.monotonic), 1);
}

fn grab(want: usize) usize {
    if (!threaded or want == 0) return 0;
    const most = allowed() - 1;
    var cur = busy.load(.monotonic);
    while (true) {
        const k = @min(most -| cur, want);
        if (k == 0) return 0;
        cur = busy.cmpxchgWeak(cur, cur + k, .seq_cst, .monotonic) orelse return k;
    }
}

/// Run `f(ctx, i)` for every `i < n` on the available threads. The first error is returned.
pub fn each(n: usize, ctx: anytype, comptime f: fn (@TypeOf(ctx), usize) anyerror!void) anyerror!void {
    const Job = struct {
        ctx: @TypeOf(ctx),
        n: usize,
        next: std.atomic.Value(usize) = .init(0),
        failed: std.atomic.Value(u16) = .init(0),
        fn work(j: *@This()) void {
            while (true) {
                const i = j.next.fetchAdd(1, .monotonic);
                if (i >= j.n) return;
                f(j.ctx, i) catch |e| {
                    _ = j.failed.cmpxchgStrong(0, @intFromError(e), .seq_cst, .seq_cst);
                    j.next.store(j.n, .monotonic);
                };
            }
        }
        /// Gives its slot back as soon as the queue is empty, so that nested sections of the items
        /// still running can use it.
        fn helper(j: *@This()) void {
            j.work();
            _ = busy.fetchSub(1, .seq_cst);
        }
    };
    var job: Job = .{ .ctx = ctx, .n = n };
    if (threaded) {
        const got = grab(@min(n -| 1, 255));
        var ts: [255]std.Thread = undefined;
        var started: usize = 0;
        while (started < got) : (started += 1) {
            ts[started] = std.Thread.spawn(.{}, Job.helper, .{&job}) catch break;
        }
        if (started < got) _ = busy.fetchSub(got - started, .seq_cst);
        job.work();
        for (ts[0..started]) |t| t.join();
    } else job.work();
    const e = job.failed.load(.seq_cst);
    if (e != 0) return @errorFromInt(e);
}

// Waiting for a number in memory to change, straight from the system: std.Io would bring its files,
// sockets and processes into every program that uses the library. Waits may also end for no reason.
// Without threads everything waited for has already happened.
const os = builtin.os.tag;
fn wake(p: *const u32, n: u32) void {
    if (!threaded) return;
    if (os == .linux) {
        _ = std.os.linux.futex_3arg(p, .{ .cmd = .WAKE, .private = true }, @min(n, std.math.maxInt(i32)));
    } else if (os == .windows) {
        if (n == 1) std.os.windows.ntdll.RtlWakeAddressSingle(p) else std.os.windows.ntdll.RtlWakeAddressAll(p);
    } else if (comptime os.isDarwin()) {
        const interrupted = -@as(c_int, @backingInt(std.c.E.INTR));
        while (std.c.__ulock_wake(.{ .op = .COMPARE_AND_WAIT, .NO_ERRNO = true, .WAKE_ALL = n > 1 }, p, 0) == interrupted) {}
    } else std.Io.Threaded.global_single_threaded.io().futexWake(u32, p, n);
}
fn sleep(p: *const u32, seen: u32) void {
    if (!threaded) unreachable;
    if (os == .linux) {
        _ = std.os.linux.futex_4arg(p, .{ .cmd = .WAIT, .private = true }, seen, null);
    } else if (os == .windows) {
        _ = std.os.windows.ntdll.RtlWaitOnAddress(p, &seen, @sizeOf(u32), null);
    } else if (comptime os.isDarwin()) {
        _ = std.c.__ulock_wait(.{ .op = .COMPARE_AND_WAIT, .NO_ERRNO = true }, p, seen, 0);
    } else std.Io.Threaded.global_single_threaded.io().futexWaitUncancelable(u32, p, seen);
}

/// A one-shot event. Items of one [`each`] may wait for items with smaller indices: those have
/// always been started, so this cannot deadlock, whatever the number of threads.
pub const Gate = struct {
    s: std.atomic.Value(u32) = .init(shut),

    const shut = 0;
    const awaited = 1;
    const passed = 2;

    pub fn open(g: *Gate) void {
        if (g.s.swap(passed, .acq_rel) == awaited) wake(&g.s.raw, std.math.maxInt(u32));
    }
    pub fn wait(g: *Gate) void {
        while (true) {
            const s = g.s.load(.acquire);
            if (s == passed) return;
            if (s == shut and g.s.cmpxchgWeak(shut, awaited, .acquire, .monotonic) != null) continue;
            sleep(&g.s.raw, awaited);
        }
    }
};

/// A growing number that one other thread follows.
pub const Progress = struct {
    v: std.atomic.Value(u32) = .init(0),

    pub fn set(p: *Progress, x: u32) void {
        p.v.store(x, .release);
        wake(&p.v.raw, 1);
    }
    /// Wait for a value other than `seen`.
    pub fn next(p: *Progress, seen: u32) u32 {
        while (true) {
            const x = p.v.load(.acquire);
            if (x != seen) return x;
            sleep(&p.v.raw, seen);
        }
    }
};

test "the thread limit can change while threads are running" {
    const before = limit.load(.monotonic);
    defer setThreads(before);
    setThreads(4);
    try std.testing.expectEqual(@as(usize, 3), grab(9));
    setThreads(2);
    try std.testing.expectEqual(@as(usize, 0), grab(1));
    try std.testing.expectEqual(@as(usize, 1), width());
    setThreads(6);
    try std.testing.expectEqual(@as(usize, 2), grab(9));
    _ = busy.fetchSub(5, .seq_cst);
    try std.testing.expectEqual(@as(usize, 6), width());
}

test "each visits everything once and reports errors" {
    var hits: [1000]std.atomic.Value(u32) = undefined;
    for (&hits) |*h| h.* = .init(0);
    try each(1000, &hits, struct {
        fn f(h: *[1000]std.atomic.Value(u32), i: usize) anyerror!void {
            _ = h[i].fetchAdd(1, .monotonic);
        }
    }.f);
    for (&hits) |*h| try std.testing.expectEqual(@as(u32, 1), h.load(.monotonic));
    try std.testing.expectError(error.Boom, each(10, {}, struct {
        fn f(_: void, i: usize) anyerror!void {
            if (i == 5) return error.Boom;
        }
    }.f));
}
