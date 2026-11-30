//! A fiber core reactor: the zio runtime of one isolate, which Dart ticks,
//! the waiter that parks on its loop between ticks, the queues the
//! acceptor and Dart feed it, and the buffers its connections borrow.

const std = @import("std");
const zio = @import("zio");
const abi = @import("../abi.zig");
const http = @import("../http.zig");
const Options = abi.Options;
const HeaderSlot = abi.HeaderSlot;
const http_date_len = abi.http_date_len;
const max_head = http.max_head;
const max_headers = http.max_headers;
const Events = @import("../reactor.zig").Events;
const Date = @import("../reactor.zig").Date;
const SparePool = @import("../reactor.zig").SparePool;
const kept_spare_buffers = @import("../reactor.zig").kept_spare_buffers;
const trim_spare_ms = @import("../reactor.zig").trim_spare_ms;
const nowMs = @import("../reactor.zig").nowMs;
const Node = @import("../mpsc.zig").Node;
const Mpsc = @import("../mpsc.zig").Mpsc;

const Conn = @import("conn.zig").Conn;
const Connection = @import("conn.zig").Connection;
const Exchange = @import("conn.zig").Exchange;
const Server = @import("server.zig").Server;
const Incoming = @import("../server.zig").Incoming;
const Shared = @import("../server.zig").Shared;
const handleConn = @import("conn.zig").handleConn;
const resumeConn = @import("conn.zig").resumeConn;
const startWriter = @import("conn.zig").startWriter;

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

/// A timeout of `ms` milliseconds on the monotonic clock.
pub fn millis(ms: i64) std.Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
}

/// One per isolate, on that isolate's thread.
pub const Reactor = struct {
    gpa: std.mem.Allocator,
    server: *Server,
    shared: Shared = .{},
    rt: *zio.Runtime,
    /// The connection tasks. Cancelled on destroy.
    group: std.Io.Group = .init,
    /// Exchanges a handler has not seen yet.
    ready: Fifo = .{},
    events: Events = .{},
    /// The last tick left ready tasks behind, so the next one must come
    /// without a wait.
    pending: bool = false,
    /// The microseconds the last tick took when it was asked to wait, 0
    /// when it was not.
    tick_us: u32 = 0,
    stop: bool = false,
    /// Destroy is cancelling the connections on the isolate's thread.
    destroying: bool = false,
    /// The open connections, for the sweeper to walk.
    conns: std.DoublyLinkedList = .{},
    sweeping: bool = false,
    /// Connections Dart queued output on that have no writer. Dart's calls
    /// run outside any task, so the next tick starts one for each.
    writers_wanted: std.DoublyLinkedList = .{},
    date: Date = .{},
    /// Connections that wait for input with no task, on a poll of their
    /// socket.
    parked: u32 = 0,
    /// Connections whose poll ended, for a tick to spawn a task for. On
    /// Windows the loops of a group share a completion port, and the
    /// callback of a poll runs on the thread of whichever loop dequeues
    /// it, the acceptor's among them.
    resumes: Mpsc = undefined,
    /// A tick is running the loop. Read and written on the thread that
    /// is bound to the executor.
    in_tick: bool = false,
    /// `resumes` holds a connection that no poke of the waiter announced.
    /// A pass of the running tick listed it, or a drain could spawn no
    /// task for it. The tick starts its task or returns pending.
    resume_listed: bool = false,
    /// Where Buffers come from, the server's `buffers_gpa`.
    buffers_gpa: std.mem.Allocator,
    spare: SparePool(Buffers) = .{},

    /// Buffers for a connection, from the spare ones when there are any.
    pub fn takeBuffers(self: *Reactor) !*Buffers {
        return self.spare.take() orelse self.buffers_gpa.create(Buffers);
    }

    pub fn giveBuffers(self: *Reactor, buffers: *Buffers) void {
        self.spare.give(buffers);
    }

    pub fn trimSpareBuffers(self: *Reactor, keep: u32) void {
        self.spare.trim(keep, self, destroyBuffers);
    }

    pub fn freeSpareBuffersBut(self: *Reactor, keep: u32) void {
        self.spare.shrink(keep, self, destroyBuffers);
    }

    fn destroyBuffers(self: *Reactor, buffers: *Buffers) void {
        self.buffers_gpa.destroy(buffers);
    }

    /// Whether the tick has an exchange, an event or a ready task that
    /// Dart must come back for, so a pass must not wait.
    pub fn hasWorkForDart(self: *const Reactor) bool {
        return self.pending or !self.ready.isEmpty() or !self.events.isEmpty();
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
        while (self.shared.incoming.pop()) |node| {
            const inc: *Incoming = @fieldParentPtr("node", node);
            const stream = inc.stream;
            self.gpa.destroy(inc);
            resetSpawnStreak(&self.rt.main_executor);
            self.group.concurrent(self.rt.io(), handleConn, .{ self, stream }) catch {
                _ = self.shared.connections.fetchSub(1, .monotonic);
                stream.close();
                continue;
            };
        }
    }

    /// Spawns the task of every connection in `resumes`. One that no
    /// task could be spawned for stays listed with `resume_listed` set,
    /// for the next tick.
    /// Assumes relic_reactor_tick has bound the executor to this thread.
    pub fn drainResumes(self: *Reactor) void {
        self.resume_listed = false;
        while (self.resumes.pop()) |node| {
            const c: *Connection = @fieldParentPtr("resume_node", node);
            resetSpawnStreak(&self.rt.main_executor);
            self.group.concurrent(self.rt.io(), resumeConn, .{c}) catch {
                self.resumes.push(node);
                self.resume_listed = true;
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

/// Whether the calling thread is bound to `executor`, as it is inside a
/// tick of the executor's reactor.
pub fn isBound(executor: *const Executor) bool {
    return Executor.current_DO_NOT_ACCESS_DIRECTLY == executor;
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
    /// In the reactor's `spare` pool while no connection holds them.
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
/// head, in the write buffer for an inline response or in `resp.head`.
pub fn stampDate(r: *Reactor, ex: *Exchange, w: *std.Io.Writer) void {
    const at = ex.view.date_off;
    if (at == 0) return;
    const end = at + http_date_len;
    if (ex.resp.inline_len != 0) {
        if (end <= ex.resp.inline_len) @memcpy(w.buffer[at..end], &r.date.text);
    } else if (ex.resp.head) |head| {
        if (end <= ex.resp.head_len) @memcpy(head[at..end], &r.date.text);
    }
}
