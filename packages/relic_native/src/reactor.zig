//! What a reactor of either core is made of besides its connections:
//! the waiter thread that wakes an idle isolate, the events it has for
//! Dart, the Date it stamps on responses, the buffers its connections
//! borrow, and the clock and the std.Io for code that runs outside any
//! runtime.

const std = @import("std");
const builtin = @import("builtin");
const zio = @import("zio");
const dart = @import("dart_dl");
const abi = @import("abi.zig");
const http = @import("http.zig");

/// What the waiter's pipe needs from libc. The pipe is polled next to the
/// loop's handle, which std.Io cannot do. Not used on Windows, where a
/// socket is not a C runtime descriptor and `close` aborts the process.
const libc = struct {
    extern "c" fn pipe(fds: *[2]c_int) c_int;
    extern "c" fn write(fd: c_int, buf: [*]const u8, len: usize) isize;
    extern "c" fn read(fd: c_int, buf: [*]u8, len: usize) isize;
    extern "c" fn close(fd: c_int) c_int;
};

/// The std.Io for what runs outside any runtime: the acceptor's start, the
/// waiter thread, Dart's threads and the tests. It concurrently runs
/// nothing, and its futexes are the OS's, so its locks and events work
/// between threads.
var threads_io: std.Io.Threaded = .init_single_threaded;

pub fn threadIo() std.Io {
    return threads_io.io();
}

/// Monotonic milliseconds, the clock every deadline is on.
pub fn nowMs() i64 {
    return msOf(zio.now());
}

/// `at`, a reading of `zio.now`, in nowMs's milliseconds.
pub fn msOf(at: zio.Timestamp) i64 {
    return @divFloor(@as(i64, @intCast(at.toNanoseconds())), std.time.ns_per_ms);
}

/// How many spare buffers a reactor keeps through a quiet time.
pub const kept_spare_buffers = 16;

/// How often a reactor frees the spare buffers no connection needed, in
/// milliseconds.
pub const trim_spare_ms = 1000;

/// The buffers of a reactor that no connection holds, for the next one
/// that needs them. A `T` is listed through its field `spare`.
pub fn SparePool(comptime T: type) type {
    return struct {
        list: std.SinglyLinkedList = .{},
        count: u32 = 0,
        /// The fewest spare ones since the last trim, which no connection
        /// needed in that time.
        low: u32 = 0,

        const Self = @This();

        pub fn take(self: *Self) ?*T {
            const node = self.list.popFirst() orelse return null;
            self.count -= 1;
            self.low = @min(self.low, self.count);
            return @fieldParentPtr("spare", node);
        }

        /// Takes back what `take` gave, or what the reactor made when the
        /// pool had none. The last one back is the next one out, since its
        /// pages are the ones in the cache.
        pub fn give(self: *Self, buffers: *T) void {
            self.list.prepend(&buffers.spare);
            self.count += 1;
        }

        /// Frees, through `free`, the spare ones no connection needed since
        /// the last trim, but for `keep` of them.
        pub fn trim(self: *Self, keep: u32, context: anytype, comptime free: fn (@TypeOf(context), *T) void) void {
            var excess = self.low -| keep;
            while (excess > 0) : (excess -= 1) {
                const buffers: *T = @fieldParentPtr("spare", self.list.popFirst().?);
                self.count -= 1;
                free(context, buffers);
            }
            self.low = self.count;
        }

        /// Frees all but `keep` of the spare ones, through `free`.
        pub fn shrink(self: *Self, keep: u32, context: anytype, comptime free: fn (@TypeOf(context), *T) void) void {
            self.low = self.count;
            self.trim(keep, context, free);
        }
    };
}

/// The Date a reactor stamps on its responses, formatted once a second.
/// A stamp is a copy of `text`.
pub const Date = struct {
    text: [abi.http_date_len]u8 = undefined,
    /// When `text` is a second old, on nowMs's clock.
    until_ms: i64 = 0,

    pub fn refresh(self: *Date, now_ms: i64) void {
        if (now_ms < self.until_ms) return;
        self.update(now_ms);
    }

    /// Formats `text` anew, once a second. Out of line: its formatting
    /// takes more registers and stack than the tick that checks the time.
    noinline fn update(self: *Date, now_ms: i64) void {
        @branchHint(.cold);
        const wall = @divFloor(@as(i64, @intCast(std.Io.Clock.real.now(threadIo()).nanoseconds)), std.time.ns_per_ms);
        http.formatHttpDate(@divFloor(wall, 1000), &self.text);
        self.until_ms = now_ms + 1000 - @mod(wall, 1000);
    }
};

/// The exchanges a reactor has news of since Dart last asked, which
/// relic_reactor_events hands out.
pub const Events = struct {
    /// Exchange view addresses, the last event of a WebSocket or hijacked
    /// connection tagged in the low bit.
    list: std.ArrayListUnmanaged(usize) = .empty,
    /// How many of `list` Dart has taken.
    taken: usize = 0,

    pub fn post(self: *Events, gpa: std.mem.Allocator, view: *abi.ExchangeView) void {
        self.list.append(gpa, @intFromPtr(view)) catch {};
    }

    /// The last event of a WebSocket or hijacked connection. The low bit
    /// tells Dart not to look at the view.
    pub fn postLast(self: *Events, gpa: std.mem.Allocator, view: *abi.ExchangeView) void {
        self.list.append(gpa, @intFromPtr(view) | 1) catch {};
    }

    /// Writes up to `max` addresses to `out`, the last events first. A
    /// frame can post a plain event and die in the same tick, and Dart
    /// reads the view on a plain event. Dart drops the address when it
    /// sees the last one.
    pub fn take(self: *Events, out: [*]usize, max: u32) u32 {
        if (self.taken == 0) lastFirst(self.list.items);
        var n: u32 = 0;
        while (n < max and self.taken < self.list.items.len) : (n += 1) {
            out[n] = self.list.items[self.taken];
            self.taken += 1;
        }
        if (self.taken == self.list.items.len) {
            self.list.clearRetainingCapacity();
            self.taken = 0;
        }
        return n;
    }

    /// Whether Dart has taken every event.
    pub fn isEmpty(self: *const Events) bool {
        return self.taken == self.list.items.len;
    }

    pub fn deinit(self: *Events, gpa: std.mem.Allocator) void {
        self.list.deinit(gpa);
    }

    /// Moves the tagged addresses to the front. The order among the plain
    /// ones does not matter, since each only tells Dart to look at its
    /// view.
    fn lastFirst(events: []usize) void {
        var front: usize = 0;
        for (events, 0..) |event, i| {
            if (event & 1 == 0) continue;
            events[i] = events[front];
            events[front] = event;
            front += 1;
        }
    }
};

/// The thread that wakes an idle isolate. Armed through
/// relic_reactor_wait each time Dart has nothing to do, it blocks on the
/// loop's host handle until the loop has events or the deadline it was
/// armed with is due, then posts one message to the isolate's port.
pub const Waiter = struct {
    loop: *zio.ev.Loop = undefined,
    port: dart.Dart_Port_DL = 0,
    thread: std.Thread = undefined,
    /// Set by `arm` and `stop`. The thread waits on it between waits.
    arm_event: std.Io.Event = .unset,
    stopping: std.atomic.Value(bool) = .init(false),
    /// Set once the thread is the one a wake of the loop reaches.
    adopted: std.Io.Event = .unset,
    /// What the thread waits on, the loop's host handle. Read once on the
    /// reactor's thread: the loop's own read of it takes in backend state
    /// that a tick writes.
    host_handle: ?zio.os.net.fd_t = null,
    poker: Poke = .{},
    /// The thread is in its wait, with `until` as its deadline in
    /// milliseconds, or max when it has none.
    armed: std.atomic.Value(bool) = .init(false),
    until: std.atomic.Value(i64) = .init(std.math.maxInt(i64)),
    /// Whether the loop took the wait `arm` announced. It takes none
    /// while it has a wake or changes for a poll, and the thread then
    /// posts without waiting.
    announced: std.atomic.Value(bool) = .init(false),

    /// Starts the thread on `loop`, posting to `port`. Returns once a wake
    /// of the loop reaches the thread, not the caller.
    pub fn start(self: *Waiter, loop: *zio.ev.Loop, port: dart.Dart_Port_DL) !void {
        self.loop = loop;
        self.port = port;
        if (!self.poker.init()) return error.PokeFailed;
        errdefer self.poker.deinit();
        self.host_handle = loop.hostHandle();
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        self.adopted.waitUncancelable(threadIo());
    }

    /// Ends the thread and joins it. A poke after this reaches nothing.
    pub fn stop(self: *Waiter) void {
        self.stopping.store(true, .release);
        self.arm_event.set(threadIo());
        self.poker.poke();
        self.thread.join();
        self.poker.deinit();
    }

    /// Ends the thread's wait before its deadline.
    pub fn poke(self: *Waiter) void {
        self.poker.poke();
    }

    /// Arms the thread to wait until the loop has events or `until` is
    /// due, in milliseconds on nowMs's clock, max for no deadline. Called
    /// on the reactor's thread, which announces the wait, since the loop
    /// reads backend state for it that a tick writes.
    pub fn arm(self: *Waiter, until: i64) void {
        // A wake from here on reaches the handle. A wake since the last
        // tick means work already.
        const announced = self.loop.prepareHostWait();
        if (self.armed.load(.acquire)) {
            // Already waiting. The tick that led here cleared the wait
            // announced for it, which the call above restores. A wake that
            // came in between pokes the waiter.
            if (!announced) self.poke();
            // A deadline earlier than the one it waits with reaches it through
            // the pipe. The spurious message that follows costs one tick.
            if (until < self.until.load(.acquire)) self.poke();
            return;
        }
        self.until.store(until, .release);
        self.announced.store(announced, .release);
        self.armed.store(true, .release);
        self.arm_event.set(threadIo());
    }

    fn run(self: *Waiter) void {
        self.poker.adopt();
        self.loop.adoptWakeThread();
        self.adopted.set(threadIo());
        while (true) {
            self.arm_event.waitUncancelable(threadIo());
            self.arm_event.reset();
            if (self.stopping.load(.acquire)) return;
            const until = self.until.load(.acquire);
            const timeout: i32 = if (until == std.math.maxInt(i64))
                -1
            else
                @intCast(@max(0, @min(until - nowMs(), std.math.maxInt(i32))));
            if (self.announced.load(.acquire)) self.poker.wait(self.host_handle, timeout);
            self.armed.store(false, .release);
            if (self.stopping.load(.acquire)) return;
            if (dart.Dart_PostInteger_DL) |post| _ = post(self.port, 0);
        }
    }
};

/// Ends the waiter's wait before its deadline, to stop it or to re-arm
/// it with an earlier deadline. A pipe, polled alongside the loop's
/// handle. On Windows the handle is the completion port, which has no
/// readiness, so the waiter dequeues one entry and posts it back, and
/// the poke is an APC that ends that wait.
const Poke = if (builtin.os.tag == .windows) struct {
    const windows = zio.os.windows;

    /// The waiter's thread, set by it before its first wait.
    waiter: std.atomic.Value(?windows.HANDLE) = .init(null),

    fn init(self: *Poke) bool {
        _ = self;
        return true;
    }

    /// A poke after this queues no APC, for the reason the pipe gives
    /// below.
    fn deinit(self: *Poke) void {
        if (self.waiter.swap(null, .acq_rel)) |h| _ = windows.CloseHandle(h);
    }

    /// Makes the calling thread the one a poke reaches.
    fn adopt(self: *Poke) void {
        var h: windows.HANDLE = undefined;
        const ok = windows.DuplicateHandle(
            windows.GetCurrentProcess(),
            windows.GetCurrentThread(),
            windows.GetCurrentProcess(),
            &h,
            0,
            windows.FALSE,
            windows.DUPLICATE_SAME_ACCESS,
        );
        if (ok != windows.FALSE) self.waiter.store(h, .release);
    }

    fn poke(self: *Poke) void {
        const h = self.waiter.load(.acquire) orelse return;
        _ = windows.QueueUserAPC(nop, h, 0);
    }

    fn nop(_: windows.ULONG_PTR) callconv(.winapi) void {}

    /// Waits for an entry on the port, a poke or a wake, or `timeout_ms`.
    /// An entry is the loop's and goes back unchanged.
    fn wait(self: *Poke, host: anytype, timeout_ms: i32) void {
        _ = self;
        const port: windows.HANDLE = @ptrCast(host orelse return);
        var entries: [1]windows.OVERLAPPED_ENTRY = undefined;
        var n: u32 = 0;
        const ms: u32 = if (timeout_ms < 0) windows.INFINITE else @intCast(timeout_ms);
        if (windows.GetQueuedCompletionStatusEx(port, &entries, 1, &n, ms, windows.TRUE) == windows.FALSE) return;
        if (n == 0) return;
        const e = entries[0];
        _ = windows.PostQueuedCompletionStatus(port, e.dwNumberOfBytesTransferred, e.lpCompletionKey, e.lpOverlapped);
    }
} else struct {
    pipe: [2]c_int = .{ -1, -1 },

    fn init(self: *Poke) bool {
        return libc.pipe(&self.pipe) == 0;
    }

    fn adopt(self: *Poke) void {
        _ = self;
    }

    /// A poke after this writes to no descriptor. The loop outlives the
    /// waiter in relic_reactor_destroy, and the end of a parked
    /// connection pokes from it. By then another thread may have opened
    /// a socket under the number the pipe had.
    fn deinit(self: *Poke) void {
        _ = libc.close(self.pipe[0]);
        _ = libc.close(self.pipe[1]);
        self.pipe = .{ -1, -1 };
    }

    fn poke(self: *Poke) void {
        if (self.pipe[1] < 0) return;
        _ = libc.write(self.pipe[1], "x", 1);
    }

    /// Polls the pipe and `host` until one is readable or `timeout_ms`
    /// passes. No handle to wait on means a short wait, so the loop is
    /// still looked at. poll ignores a negative fd.
    fn wait(self: *Poke, host: anytype, timeout_ms: i32) void {
        var fds = [_]std.posix.pollfd{
            .{ .fd = self.pipe[0], .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = host orelse -1, .events = std.posix.POLL.IN, .revents = 0 },
        };
        const bounded: i32 = if (fds[1].fd < 0 and timeout_ms < 0) 10 else timeout_ms;
        _ = std.posix.poll(&fds, bounded) catch {};
        if (fds[0].revents != 0) {
            var drain: [16]u8 = undefined;
            _ = libc.read(self.pipe[0], &drain, drain.len);
        }
    }
};

test "poke: a poke after deinit writes to no descriptor" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var poke: Poke = .{};
    try std.testing.expect(poke.init());
    const closed = poke.pipe;
    poke.deinit();

    // A new pipe takes the lowest free descriptors, the two just closed.
    var reused: [2]c_int = undefined;
    try std.testing.expectEqual(0, libc.pipe(&reused));
    defer for (reused) |fd| {
        _ = libc.close(fd);
    };
    if (!std.mem.eql(c_int, &closed, &reused)) return error.SkipZigTest;

    poke.poke();
    var fds = [_]std.posix.pollfd{.{ .fd = reused[0], .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(0, try std.posix.poll(&fds, 0));
}
