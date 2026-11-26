//! A fiber core reactor: the zio runtime of one isolate, which Dart ticks,
//! the waiter that parks on its loop between ticks, the queues the
//! acceptor and Dart feed it, and the buffers its connections borrow.

const std = @import("std");
const builtin = @import("builtin");
const zio = @import("zio");
const dart = @import("dart_dl");
const abi = @import("../abi.zig");
const http = @import("../http.zig");
const Options = abi.Options;
const HeaderSlot = abi.HeaderSlot;
const http_date_len = abi.http_date_len;
const max_head = http.max_head;
const max_headers = http.max_headers;
const formatHttpDate = http.formatHttpDate;

const Conn = @import("conn.zig").Conn;
const Connection = @import("conn.zig").Connection;
const Exchange = @import("conn.zig").Exchange;
const Server = @import("server.zig").Server;
const handleConn = @import("conn.zig").handleConn;
const resumeConn = @import("conn.zig").resumeConn;
const startWriter = @import("conn.zig").startWriter;

/// What the waiter's pipe and the POSIX-only tests need from libc. The
/// pipe is polled next to the loop's handle, which std.Io cannot do. Not
/// used on Windows, where a socket is not a C runtime descriptor and
/// `close` aborts the process.
pub const libc = struct {
    pub extern "c" fn pipe(fds: *[2]c_int) c_int;
    pub extern "c" fn socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
    pub extern "c" fn connect(fd: c_int, addr: *const anyopaque, len: u32) c_int;
    pub extern "c" fn write(fd: c_int, buf: [*]const u8, len: usize) isize;
    extern "c" fn read(fd: c_int, buf: [*]u8, len: usize) isize;
    pub extern "c" fn close(fd: c_int) c_int;
    pub extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
};

pub const Node = struct {
    next: std.atomic.Value(?*Node) = .init(null),
};

/// Intrusive MPSC queue (Vyukov), for what crosses from the acceptor
/// thread to a reactor. Producers on any thread, one consumer.
pub const Mpsc = struct {
    head: std.atomic.Value(*Node), // producers swap here
    tail: *Node, // consumer only
    stub: Node = .{},

    pub fn init(self: *Mpsc) void {
        self.* = .{ .head = .init(&self.stub), .tail = &self.stub };
    }

    pub fn push(self: *Mpsc, n: *Node) void {
        n.next.store(null, .monotonic);
        const prev = self.head.swap(n, .acq_rel);
        prev.next.store(n, .release);
    }

    pub fn pop(self: *Mpsc) ?*Node {
        var tail = self.tail;
        var next = tail.next.load(.acquire);
        if (tail == &self.stub) {
            const n = next orelse return null;
            self.tail = n;
            tail = n;
            next = n.next.load(.acquire);
        }
        if (next) |n| {
            self.tail = n;
            return tail;
        }
        // A producer is between its swap and its link. Report empty.
        if (tail != self.head.load(.acquire)) return null;
        self.push(&self.stub);
        if (tail.next.load(.acquire)) |n| {
            self.tail = n;
            return tail;
        }
        return null;
    }
};

/// A plain FIFO for what stays on the reactor thread.
pub const Fifo = struct {
    head: ?*Node = null,
    tail: ?*Node = null,

    pub fn push(self: *Fifo, n: *Node) void {
        n.next.store(null, .monotonic);
        if (self.tail) |t| t.next.store(n, .monotonic) else self.head = n;
        self.tail = n;
    }

    pub fn pop(self: *Fifo) ?*Node {
        const n = self.head orelse return null;
        self.head = n.next.load(.monotonic);
        if (self.head == null) self.tail = null;
        return n;
    }

    pub fn isEmpty(self: *const Fifo) bool {
        return self.head == null;
    }
};

/// An accepted socket on its way from the acceptor thread to a reactor.
pub const Incoming = struct {
    node: Node = .{},
    stream: zio.net.Stream,
};

/// A timeout of `ms` milliseconds on the monotonic clock.
pub fn millis(ms: i64) std.Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
}

/// The std.Io for what runs outside any runtime: the acceptor's start, the
/// waiter thread, Dart's threads and the tests. It concurrently runs
/// nothing, and its futexes are the OS's, so its locks and events work
/// between threads.
var threads_io: std.Io.Threaded = .init_single_threaded;

pub fn threadIo() std.Io {
    return threads_io.io();
}

/// One per isolate, on that isolate's thread.
pub const Reactor = struct {
    gpa: std.mem.Allocator,
    server: *Server,
    slot: u32,
    port: dart.Dart_Port_DL,
    rt: *zio.Runtime,
    /// The connection tasks. Cancelled on destroy.
    group: std.Io.Group = .init,
    /// Sockets from the acceptor thread, spawned at the next tick.
    incoming: Mpsc = undefined,
    /// Exchanges a handler has not seen yet.
    ready: Fifo = .{},
    /// Addresses of exchanges with something to tell Dart, the last
    /// event of a hijacked connection tagged in the low bit.
    events: std.ArrayListUnmanaged(usize) = .empty,
    events_taken: usize = 0,
    /// The last tick left ready tasks behind, so the next one must come
    /// without a wait.
    pending: bool = false,
    waiter: std.Thread = undefined,
    waiter_arm: std.Io.Event = .unset,
    waiter_stop: std.atomic.Value(bool) = .init(false),
    /// Set once the waiter is the thread a wake of the loop reaches.
    waiter_adopted: std.Io.Event = .unset,
    /// What the waiter waits on, the loop's host handle. Read once on the
    /// reactor's thread: the loop's own read of it takes in backend
    /// state that a tick writes.
    host_handle: ?zio.os.net.fd_t = null,
    poke: Poke = .{},
    /// The waiter is in its poll, with `waiter_until` as its deadline in
    /// milliseconds of loop time, or max when it has none.
    waiter_armed: std.atomic.Value(bool) = .init(false),
    waiter_until: std.atomic.Value(i64) = .init(std.math.maxInt(i64)),
    /// Shared with the acceptor thread, which balances on it.
    connections: std.atomic.Value(u32) = .init(0),
    /// Shared with the acceptor thread, which passes over a reactor that
    /// stopped.
    accepting: std.atomic.Value(bool) = .init(true),
    active: std.atomic.Value(u32) = .init(0),
    idle: std.atomic.Value(u32) = .init(0),
    stop: bool = false,
    /// Destroy is cancelling the connections on the isolate's thread.
    destroying: bool = false,
    /// The open connections, for the sweeper to walk.
    conns: std.DoublyLinkedList = .{},
    sweeping: bool = false,
    /// Connections Dart queued output on that have no writer. Dart's calls
    /// run outside any task, so the next tick starts one for each.
    writers_wanted: std.DoublyLinkedList = .{},
    /// The Date stamped on responses, and the loop time at which it is a
    /// second old. A tick refreshes it, so a stamp is a copy.
    date: [http_date_len]u8 = undefined,
    date_until_ms: i64 = 0,
    /// Connections that wait for input with no task, on a poll of their
    /// socket.
    parked: u32 = 0,
    /// Connections whose poll ended, for the next tick to spawn a task
    /// for. On Windows the loops of a group share a completion port, and
    /// the callback of a poll runs on the thread of whichever loop
    /// dequeues it, the acceptor's among them.
    resumes: Mpsc = undefined,
    /// Where Buffers come from, the server's `buffers_gpa`.
    buffers_gpa: std.mem.Allocator,
    /// Buffers no connection holds, for the next one that needs them.
    spare_buffers: std.SinglyLinkedList = .{},
    spare_buffers_count: u32 = 0,
    /// The fewest spare ones since the last trim, which no connection
    /// needed in that time.
    spare_buffers_low: u32 = 0,

    /// Buffers for a connection, from the spare ones when there are any.
    pub fn takeBuffers(self: *Reactor) !*Buffers {
        if (self.spare_buffers.popFirst()) |node| {
            self.spare_buffers_count -= 1;
            self.spare_buffers_low = @min(self.spare_buffers_low, self.spare_buffers_count);
            return @fieldParentPtr("spare", node);
        }
        return self.buffers_gpa.create(Buffers);
    }

    /// Takes back what takeBuffers gave. The last one back is the next
    /// one out, since its pages are the ones in the cache.
    pub fn giveBuffers(self: *Reactor, buffers: *Buffers) void {
        self.spare_buffers.prepend(&buffers.spare);
        self.spare_buffers_count += 1;
    }

    /// Frees the spare buffers no connection needed since the last trim,
    /// but for `keep` of them.
    pub fn trimSpareBuffers(self: *Reactor, keep: u32) void {
        var excess = self.spare_buffers_low -| keep;
        while (excess > 0) : (excess -= 1) {
            const buffers: *Buffers = @fieldParentPtr("spare", self.spare_buffers.popFirst().?);
            self.spare_buffers_count -= 1;
            self.buffers_gpa.destroy(buffers);
        }
        self.spare_buffers_low = self.spare_buffers_count;
    }

    /// Frees the spare buffers, but for `keep` of them.
    pub fn freeSpareBuffersBut(self: *Reactor, keep: u32) void {
        self.spare_buffers_low = self.spare_buffers_count;
        self.trimSpareBuffers(keep);
    }

    pub fn refreshDate(self: *Reactor) void {
        const now = nowMs();
        if (now < self.date_until_ms) return;
        const wall = @divFloor(@as(i64, @intCast(std.Io.Clock.real.now(threadIo()).nanoseconds)), std.time.ns_per_ms);
        formatHttpDate(@divFloor(wall, 1000), &self.date);
        self.date_until_ms = now + 1000 - @mod(wall, 1000);
    }

    pub fn pokeWaiter(self: *Reactor) void {
        self.poke.poke();
    }

    /// Lists the connection and starts the sweeper when it is not
    /// running.
    pub fn addConn(self: *Reactor, conn: *Conn) void {
        self.conns.append(&conn.node);
        if (self.sweeping) return;
        self.sweeping = true;
        self.group.concurrent(self.rt.io(), sweep, .{self}) catch {
            self.sweeping = false;
        };
    }

    /// Spawns a connection task for every socket the acceptor handed over.
    /// Assumes relic_reactor_tick has bound the executor to this thread.
    pub fn drainIncoming(self: *Reactor) void {
        while (self.incoming.pop()) |node| {
            const inc: *Incoming = @fieldParentPtr("node", node);
            const stream = inc.stream;
            self.gpa.destroy(inc);
            resetSpawnStreak(&self.rt.main_executor);
            self.group.concurrent(self.rt.io(), handleConn, .{ self, stream }) catch {
                _ = self.connections.fetchSub(1, .monotonic);
                stream.close();
                continue;
            };
        }
    }

    /// Spawns the task of every connection in `resumes`. One that no
    /// task could be spawned for waits for the next tick.
    /// Assumes relic_reactor_tick has bound the executor to this thread.
    pub fn drainResumes(self: *Reactor) void {
        while (self.resumes.pop()) |node| {
            const c: *Connection = @fieldParentPtr("resume_node", node);
            resetSpawnStreak(&self.rt.main_executor);
            self.group.concurrent(self.rt.io(), resumeConn, .{c}) catch {
                self.resumes.push(node);
                self.pending = true;
                return;
            };
            c.parked = false;
            c.link.parked = false;
            self.parked -= 1;
        }
    }

    /// Starts a writer for every connection in `writers_wanted`.
    /// Assumes relic_reactor_tick has bound the executor to this thread.
    pub fn drainWritersWanted(self: *Reactor) void {
        while (self.writers_wanted.popFirst()) |node| {
            const ex: *Exchange = @fieldParentPtr("writer_wanted_node", node);
            ex.writer_wanted = false;
            resetSpawnStreak(&self.rt.main_executor);
            _ = startWriter(ex);
        }
    }
};

/// Ends the waiter's wait before its deadline, to stop it or to re-arm
/// it with an earlier deadline. A pipe, polled alongside the loop's
/// handle. On Windows the handle is the completion port, which has no
/// readiness, so the waiter dequeues one entry and posts it back, and
/// the poke is an APC that ends that wait.
pub const Poke = if (builtin.os.tag == .windows) struct {
    const windows = zio.os.windows;

    /// The waiter's thread, set by it before its first wait.
    waiter: std.atomic.Value(?windows.HANDLE) = .init(null),

    pub fn init(self: *Poke) bool {
        _ = self;
        return true;
    }

    /// A poke after this queues no APC, for the reason the pipe gives
    /// below.
    pub fn deinit(self: *Poke) void {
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

    pub fn init(self: *Poke) bool {
        return libc.pipe(&self.pipe) == 0;
    }

    fn adopt(self: *Poke) void {
        _ = self;
    }

    /// A poke after this writes to no descriptor. The loop outlives the
    /// waiter in relic_reactor_destroy, and the end of a parked
    /// connection pokes from it. By then another thread may have opened
    /// a socket under the number the pipe had.
    pub fn deinit(self: *Poke) void {
        _ = libc.close(self.pipe[0]);
        _ = libc.close(self.pipe[1]);
        self.pipe = .{ -1, -1 };
    }

    pub fn poke(self: *Poke) void {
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

/// Blocks on the loop's host handle until it has events or the next
/// timer is due, then posts one message to the isolate. Armed by Dart
/// through relic_reactor_wait each time it has nothing to do.
pub fn waiterThread(r: *Reactor) void {
    const loop = &r.rt.main_executor.loop;
    r.poke.adopt();
    loop.adoptWakeThread();
    r.waiter_adopted.set(threadIo());
    while (true) {
        r.waiter_arm.waitUncancelable(threadIo());
        r.waiter_arm.reset();
        if (r.waiter_stop.load(.acquire)) return;
        const until = r.waiter_until.load(.acquire);
        const timeout: i32 = if (until == std.math.maxInt(i64))
            -1
        else
            @intCast(@max(0, @min(until - nowMs(), std.math.maxInt(i32))));
        // A wake since the last tick means work already. Otherwise a wake
        // from now on reaches the handle.
        if (loop.prepareHostWait()) r.poke.wait(r.host_handle, timeout);
        r.waiter_armed.store(false, .release);
        if (r.waiter_stop.load(.acquire)) return;
        if (dart.Dart_PostInteger_DL) |post| _ = post(r.port, 0);
    }
}

/// The executor of a reactor's runtime.
pub const Executor = @FieldType(zio.Runtime, "main_executor");

/// A task of this reactor, as the executor names the one that is running.
pub const Task = @typeInfo(@FieldType(Executor, "current_task")).optional.child;

/// Makes the calling thread the one `executor` runs on, until
/// `unbindThread`. zio calls on the thread then act for the executor's
/// main task. zio binds only the thread that initialized the runtime, and
/// the Dart VM moves an isolate between the threads of its pool.
pub fn bindThread(executor: *Executor) void {
    Executor.current_DO_NOT_ACCESS_DIRECTLY = executor;
    executor.loop.adoptThread();
    resetSpawnStreak(executor);
}

pub fn unbindThread(executor: *Executor) void {
    Executor.current_DO_NOT_ACCESS_DIRECTLY = null;
    zio.coro.Coroutine.clearCurrent();
    executor.loop.releaseThread();
    zio.coro.releaseAltStack();
}

/// Makes the next spawn from the bound thread count as its first. With
/// one executor, zio makes a spawner yield after 13 spawns in a row, and
/// on the bound thread that yield runs a pass of the loop inside the
/// spawn. What a drain or a call from Dart spawns is for the next tick.
fn resetSpawnStreak(executor: *Executor) void {
    executor.spawn_streak = 0;
}

/// `Executor.tick` on a bound thread. A task that outgrows its committed
/// stack grows it from a signal handler, which needs an alternate signal
/// stack on the thread, and a thread of the VM's pool has none.
pub fn tickWithSignalStack(executor: *Executor, wait_cap: zio.Duration) !bool {
    try zio.coro.installAltStack();
    return executor.tick(wait_cap);
}

/// What a connection reads, parses and writes in. Kept off the task's
/// stack, where every buffer would hold a page of its own for as long as
/// the connection lives.
pub const Buffers = struct {
    /// In the reactor's `spare_buffers` while no connection holds them.
    spare: std.SinglyLinkedList.Node = .{},
    /// The socket's read buffer, or the cleartext one under TLS.
    read: [max_head]u8 = undefined,
    /// The socket's write buffer, or the cleartext one under TLS. Dart
    /// writes a small response into it directly.
    write: [16 * 1024]u8 = undefined,
    /// The request head and where its fields sit, as Dart reads them.
    head_copy: [max_head]u8 = undefined,
    slots: [max_headers]HeaderSlot = undefined,
    /// The body reader's own buffer, which the chunked decoder parses in.
    body: [16 * 1024]u8 = undefined,
};

/// How many spare buffers a reactor keeps through a quiet time.
pub const kept_spare_buffers = 16;

/// The largest inline body buffer a connection keeps for its next
/// request. A larger one is freed when its request is done.
pub const body_store_keep = 64 * 1024;

/// The largest response body written under the sweeper's deadline. The
/// write timeout is an inactivity limit. One deadline for the whole
/// response stands in for it only while a live peer takes the response
/// in one go. A larger one keeps the timeout on each send.
pub const swept_write_max = 64 * 1024;

/// How often the sweeper looks, in milliseconds. A quarter of the
/// shortest timeout it enforces, within 10 ms and a second, or a second
/// when it enforces none.
fn sweepInterval(options: Options) u32 {
    var shortest: u32 = std.math.maxInt(u32);
    for ([_]u32{ options.idle_timeout_ms, options.header_timeout_ms, options.write_timeout_ms }) |ms| {
        if (ms != 0) shortest = @min(shortest, ms);
    }
    return std.math.clamp(shortest / 4, 10, 1000);
}

/// How long a connection waits for input before the sweeper asks for its
/// buffers, in milliseconds. A busy connection never waits that long, so
/// it keeps its buffers and reads straight into them.
const rest_after_ms = 1000;

/// How often the sweeper frees the spare buffers no connection needed,
/// in milliseconds.
const trim_spare_ms = 1000;

/// Cancels the task of every connection past its deadline, and asks
/// every connection that has waited rest_after_ms for input to give its
/// buffers back. Once per interval for as long as the reactor has
/// connections. Either comes up to one interval late. Frees spare
/// buffers every trim_spare_ms.
fn sweep(r: *Reactor) void {
    defer r.sweeping = false;
    const interval = sweepInterval(r.server.options);
    const trim_sweeps = std.math.divCeil(u32, trim_spare_ms, interval) catch unreachable;
    const rest_sweeps = std.math.divCeil(u32, rest_after_ms, interval) catch unreachable;
    // The buffers the last connections left are spare for good.
    defer r.freeSpareBuffersBut(kept_spare_buffers);
    var sweeps: u32 = 0;
    while (r.conns.first != null) {
        r.rt.io().sleep(.fromMilliseconds(interval), .awake) catch return;
        sweeps += 1;
        if (sweeps % trim_sweeps == 0) r.trimSpareBuffers(kept_spare_buffers);
        const now = nowMs();
        var next = r.conns.first;
        while (next) |node| : (next = node.next) {
            const conn: *Conn = @fieldParentPtr("node", node);
            if (conn.deadline != 0 and conn.deadline <= now) {
                conn.expire();
                continue;
            }
            if (!conn.couldRest()) continue;
            // The first sweep may come right after the read began.
            if (conn.quiet_sweeps < rest_sweeps) {
                conn.quiet_sweeps += 1;
                continue;
            }
            conn.askRest();
        }
    }
}

/// Copies the reactor's Date over the value Dart left in the response
/// head, in the write buffer for an inline response or in `resp_head`.
pub fn stampDate(r: *Reactor, ex: *Exchange, w: *std.Io.Writer) void {
    const at = ex.view.date_off;
    if (at == 0) return;
    const end = at + http_date_len;
    if (ex.resp_inline_len != 0) {
        if (end <= ex.resp_inline_len) @memcpy(w.buffer[at..end], &r.date);
    } else if (ex.resp_head) |head| {
        if (end <= ex.resp_head_len) @memcpy(head[at..end], &r.date);
    }
}

/// Loop time in milliseconds, the clock the waiter's deadline is on.
pub fn nowMs() i64 {
    return @divFloor(@as(i64, @intCast(zio.now().toNanoseconds())), std.time.ns_per_ms);
}
