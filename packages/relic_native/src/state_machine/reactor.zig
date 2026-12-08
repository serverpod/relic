//! One reactor per isolate: a zio.ev loop, the connections on it, and the
//! waiter thread that wakes the isolate. Dart drives it through
//! relic_reactor_tick on whatever thread the isolate runs on. A tick
//! applies what Dart answered since the last one, runs the completions
//! zio has queued, polls the loop, which runs the connections'
//! completions, and hands out the exchanges that became ready. A poll
//! that waits and leaves Dart nothing is followed by one more, for the
//! rest of the wait. On io_uring the answers of a whole batch and the
//! reads they lead to reach the kernel in the first poll.

const std = @import("std");
const builtin = @import("builtin");
const zio = @import("zio");
const dart = @import("dart_dl");
const abi = @import("../abi.zig");
const http = @import("../http.zig");
const server = @import("server.zig");
const conn_mod = @import("conn.zig");
const tls_mod = @import("tls.zig");
const Events = @import("../reactor.zig").Events;
const Date = @import("../reactor.zig").Date;
const SparePool = @import("../reactor.zig").SparePool;
const kept_spare_buffers = @import("../reactor.zig").kept_spare_buffers;
const trim_spare_ms = @import("../reactor.zig").trim_spare_ms;
pub const nowMs = @import("../reactor.zig").nowMs;
const msOf = @import("../reactor.zig").msOf;
const Conn = conn_mod.Conn;

const ExchangeView = abi.ExchangeView;
const HeaderSlot = abi.HeaderSlot;
const TickResult = abi.TickResult;
const Server = server.Server;
const Incoming = @import("../server.zig").Incoming;
const Node = @import("../mpsc.zig").Node;
const Shared = @import("../server.zig").Shared;

/// What a connection reads, parses and writes in while it has a request
/// to read or a response to write. An idle connection gives them back.
/// On an HTTPS server they are the `plain` of a tls.Buffers.
pub const Buffers = struct {
    /// In the reactor's `spare` pool while no connection holds them.
    spare: std.SinglyLinkedList.Node = .{},
    /// The socket's read buffer. A request head stays where it was read,
    /// and Dart copies it when it takes the exchange.
    read: [http.max_head]u8 = undefined,
    /// The socket's write buffer. Dart writes a small response into it
    /// directly.
    write: [16 * 1024]u8 = undefined,
    slots: [http.max_headers]HeaderSlot = undefined,
    lines: [http.max_headers + 2]http.Line = undefined,
};

/// A connection's next deadline, in the reactor's heap. `gen` tells a
/// connection from the one that held the slot before it.
const Deadline = struct {
    at: i64,
    slot: u32,
    gen: u32,

    fn order(_: void, a: Deadline, b: Deadline) std.math.Order {
        return std.math.order(a.at, b.at);
    }
};

/// An intrusive FIFO of connections, through the field `field` of Conn.
fn ConnFifo(comptime field: []const u8) type {
    return struct {
        head: ?*Conn = null,
        tail: ?*Conn = null,

        const Self = @This();

        pub fn push(self: *Self, c: *Conn) void {
            @field(c, field) = null;
            if (self.tail) |t| @field(t, field) = c else self.head = c;
            self.tail = c;
        }

        pub fn pop(self: *Self) ?*Conn {
            const c = self.head orelse return null;
            self.head = @field(c, field);
            if (self.head == null) self.tail = null;
            return c;
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.head == null;
        }
    };
}

pub const adjust = @import("../server.zig").adjust;

pub const Reactor = struct {
    gpa: std.mem.Allocator,
    server: *Server,
    shared: Shared = .{},
    loop: zio.ev.Loop = undefined,
    /// Exchanges a handler has not seen yet.
    ready: ConnFifo("ready_next") = .{},
    /// Connections Dart answered or asked something of since the last
    /// tick, which applies it.
    dirty: ConnFifo("dirty_next") = .{},
    /// Connections whose receive the TLS layer ends from what it
    /// buffered already, within the tick.
    tls_ready: ConnFifo("tls_next") = .{},
    events: Events = .{},
    stop: bool = false,
    /// Destroy is taking the connections down.
    destroying: bool = false,
    /// Every open connection by slot, which a deadline names.
    conns: std.ArrayListUnmanaged(?*Conn) = .empty,
    free_slots: std.ArrayListUnmanaged(u32) = .empty,
    next_gen: u32 = 0,
    /// The connections in `conns`.
    live: u32 = 0,
    deadlines: std.PriorityQueue(Deadline, void, Deadline.order) = .empty,
    date: Date = .{},
    /// Where Buffers come from, the server's `buffers_gpa`.
    buffers_gpa: std.mem.Allocator,
    spare: SparePool(Buffers) = .{},
    next_trim_ms: i64 = 0,
    /// The microseconds the last tick took from its start to the end of
    /// its last wait, by the loop's readings of the clock.
    tick_us: u32 = 0,

    /// Buffers for a connection, from the spare ones when there are any.
    pub fn takeBuffers(self: *Reactor) ?*Buffers {
        if (self.spare.take()) |buffers| return buffers;
        if (self.server.tls != null) {
            const secure = self.buffers_gpa.create(tls_mod.Buffers) catch return null;
            return &secure.plain;
        }
        return self.buffers_gpa.create(Buffers) catch null;
    }

    fn destroyBuffers(self: *Reactor, buffers: *Buffers) void {
        if (self.server.tls != null) return self.buffers_gpa.destroy(tls_mod.Buffers.of(buffers));
        self.buffers_gpa.destroy(buffers);
    }

    pub fn giveBuffers(self: *Reactor, buffers: *Buffers) void {
        self.spare.give(buffers);
    }

    fn trimSpareBuffers(self: *Reactor, keep: u32) void {
        self.spare.trim(keep, self, destroyBuffers);
    }

    /// Lists `c` for the next tick to apply what Dart did to it.
    pub fn markDirty(self: *Reactor, c: *Conn) void {
        if (c.dirty) return;
        c.dirty = true;
        self.dirty.push(c);
    }

    pub fn postEvent(self: *Reactor, c: *Conn) void {
        self.events.post(self.gpa, &c.view);
    }

    /// The last event of a WebSocket or hijacked connection. The low bit
    /// tells Dart not to look at the view.
    pub fn postLastEvent(self: *Reactor, c: *Conn) void {
        self.events.postLast(self.gpa, &c.view);
    }

    /// Lists `c` for the tick to end its receive from what its TLS layer
    /// buffered.
    pub fn deferRecv(self: *Reactor, c: *Conn) void {
        self.tls_ready.push(c);
    }

    /// Ends the deferred receives, and those they defer in turn.
    fn runDeferredRecvs(self: *Reactor) void {
        while (self.tls_ready.pop()) |c| c.runDeferredRecv();
    }

    /// Files `c`'s deadline at `at`, under its slot and generation.
    pub fn fileDeadline(self: *Reactor, c: *Conn, at: i64) !void {
        try self.deadlines.push(self.gpa, .{ .at = at, .slot = c.slot, .gen = c.gen });
    }

    /// A slot in `conns` for `c`. A new slot comes with its room in
    /// `free_slots`, so detach allocates nothing.
    fn attach(self: *Reactor, c: *Conn) !void {
        self.next_gen +%= 1;
        c.gen = self.next_gen;
        if (self.free_slots.pop()) |slot| {
            c.slot = slot;
            self.conns.items[slot] = c;
        } else {
            try self.free_slots.ensureTotalCapacity(self.gpa, self.conns.items.len + 1);
            c.slot = @intCast(self.conns.items.len);
            try self.conns.append(self.gpa, c);
        }
        self.live += 1;
    }

    /// Frees `c`'s slot. Its deadlines left in the heap name a generation
    /// no connection has.
    pub fn detach(self: *Reactor, c: *Conn) void {
        self.conns.items[c.slot] = null;
        self.free_slots.appendAssumeCapacity(c.slot);
        self.live -= 1;
    }

    /// Starts a connection for every socket the acceptor handed over.
    fn takeIncoming(self: *Reactor, now: i64) void {
        while (self.shared.incoming.pop()) |node| self.admit(node, now);
    }

    /// Starts a connection on one the acceptor handed over. Out of line:
    /// a tick takes new connections far less often than it runs.
    noinline fn admit(self: *Reactor, node: *Node, now: i64) void {
        const inc: *Incoming = @fieldParentPtr("node", node);
        const stream = inc.stream;
        self.gpa.destroy(inc);
        if (builtin.os.tag == .windows and !self.bindToPort(stream)) return self.refuse(stream);
        const c = self.gpa.create(Conn) catch return self.refuse(stream);
        c.* = .{ .reactor = self, .stream = stream };
        self.attach(c) catch {
            self.gpa.destroy(c);
            return self.refuse(stream);
        };
        adjust(&self.shared.idle, 1);
        c.start(now);
    }

    /// Binds an accepted socket to the loop's completion port, on IOCP,
    /// where the acceptor's plain accept left it unbound.
    fn bindToPort(self: *Reactor, stream: zio.net.Stream) bool {
        const windows = zio.os.windows;
        const port: windows.HANDLE = @ptrCast(self.shared.waiter.host_handle orelse return false);
        return windows.CreateIoCompletionPort(@ptrCast(stream.socket.handle), port, 0, 0) == port;
    }

    /// Closes a socket no connection could be made for. It was never on
    /// the loop.
    fn refuse(self: *Reactor, stream: zio.net.Stream) void {
        _ = self.shared.connections.fetchSub(1, .monotonic);
        zio.os.net.close(stream.socket.handle);
    }

    fn applyDirty(self: *Reactor, now: i64) void {
        while (self.dirty.pop()) |c| {
            c.dirty = false;
            c.applyDart(now);
        }
    }

    /// Acts on every deadline that passed by `now`.
    fn expireDeadlines(self: *Reactor, now: i64) void {
        while (self.deadlines.peek()) |d| {
            if (d.at > now) break;
            _ = self.deadlines.pop();
            const c = self.conns.items[d.slot] orelse continue;
            if (c.gen != d.gen or c.scheduled != d.at) continue;
            c.scheduled = 0;
            c.expire(now);
            c.schedule();
        }
    }

    /// The loop's last reading of the clock, in nowMs's milliseconds,
    /// which is what a deadline is set by. `tick`, `stopServing` and
    /// `shutDown` have the loop read the clock as they start, since Dart
    /// had the thread before them. The loop's poll reads it again after
    /// its wait, ahead of the callbacks it runs. So no callback reads the
    /// clock itself, which cost 75 to 100 cycles a read on a GCP guest,
    /// two reads a request.
    pub fn loopNow(self: *const Reactor) i64 {
        return msOf(self.loop.now());
    }

    /// `loopNow` in microseconds, the time Dart's linger budget runs on.
    pub fn clockUs(self: *const Reactor) i64 {
        return @divFloor(@as(i64, @intCast(self.loop.now().toNanoseconds())), std.time.ns_per_us);
    }

    /// The microseconds the last tick took, which is what a tick that
    /// waited held the isolate's event loop for.
    pub fn tickUs(self: *const Reactor) u32 {
        return self.tick_us;
    }

    /// Whether the tick has an exchange, an event or a connection to run
    /// again for Dart, so a poll must not wait.
    fn hasWorkForDart(self: *const Reactor) bool {
        return !self.ready.isEmpty() or !self.dirty.isEmpty() or !self.events.isEmpty();
    }

    /// The earliest deadline in the heap, in milliseconds, or null.
    fn nextDeadline(self: *Reactor) ?i64 {
        const d = self.deadlines.peek() orelse return null;
        return d.at;
    }

    pub fn tick(self: *Reactor, wait_us: u32, out: [*]*ExchangeView, max: u32) TickResult {
        self.loop.adoptThread();
        defer self.loop.releaseThread();
        self.loop.updateNow();
        const started = self.loop.now();
        var polled = started;
        var now = msOf(polled);
        self.date.refresh(now);
        self.takeIncoming(now);
        self.applyDirty(now);
        self.expireDeadlines(now);
        // zio queues the callback of an operation that completes as it is
        // posted, a send on epoll or kqueue, and polls without a wait while
        // one is queued. Run here, they leave the poll its wait. The
        // callback of a response's send also posts the receive for the
        // next request. Run by the poll, it does so behind the poll's look
        // at the backend, and the request waits a tick. A tick on epoll
        // then took 32 of 64 saturating connections, and a GCP c4 guest
        // served a tenth fewer requests.
        self.loop.processCompletions();
        self.runDeferredRecvs();
        var left_ns: u64 = @as(u64, wait_us) * std.time.ns_per_us;
        // A poll that waits also comes back for the loop's own work, on
        // io_uring for the send of a response this tick applied. The
        // second poll waits out the rest.
        for (0..2) |_| {
            var wait_ns = left_ns;
            if (self.hasWorkForDart()) wait_ns = 0;
            if (self.nextDeadline()) |at| {
                const left: u64 = @intCast(@max(0, at - now));
                wait_ns = @min(wait_ns, left * std.time.ns_per_ms);
            }
            self.loop.poll(.fromNanoseconds(@intCast(wait_ns))) catch {};
            const before = polled;
            polled = self.loop.now();
            now = msOf(polled);
            // The acceptor's wake ends a wait for a socket it handed over.
            self.takeIncoming(now);
            self.expireDeadlines(now);
            self.runDeferredRecvs();
            left_ns -|= @intCast(before.durationTo(polled).toNanoseconds());
            if (left_ns == 0 or self.hasWorkForDart()) break;
        }
        self.tick_us = @intCast(@min(started.durationTo(polled).toMicroseconds(), std.math.maxInt(u32)));
        if (now >= self.next_trim_ms) {
            self.trimSpareBuffers(kept_spare_buffers);
            self.next_trim_ms = now + trim_spare_ms;
        }
        var n: u32 = 0;
        while (n < max) : (n += 1) {
            const c = self.ready.pop() orelse break;
            c.in_ready = false;
            // Dart copies the head as it takes the view.
            c.pinned = false;
            if (c.recv_wanted) self.markDirty(c);
            out[n] = &c.view;
        }
        const pending = !self.ready.isEmpty() or !self.dirty.isEmpty() or self.loop.hasPendingWork();
        return .{ .count = @intCast(n), .pending = pending };
    }

    /// When the waiter must wake the isolate at the latest: the next
    /// deadline, loop timer or trim of the spare buffers, on nowMs's clock,
    /// or max for never.
    pub fn wakeDeadline(self: *Reactor) i64 {
        var until: i64 = std.math.maxInt(i64);
        if (self.nextDeadline()) |at| until = at;
        if (self.loop.nextTimerDeadline()) |d| {
            until = @min(until, nowMs() + @as(i64, @intCast(d.toMilliseconds())) + 1);
        }
        if (self.spare.count > kept_spare_buffers) until = @min(until, self.next_trim_ms);
        return until;
    }

    /// Takes the reactor out of service ahead of destroy. Its idle
    /// connections close, and its other connections close after their
    /// current response, with a 503 for a request that arrives after this.
    pub fn stopServing(self: *Reactor) void {
        self.loop.adoptThread();
        defer self.loop.releaseThread();
        self.loop.updateNow();
        self.stop = true;
        self.shared.accepting.store(false, .release);
        for (self.conns.items) |maybe| {
            const c = maybe orelse continue;
            if (c.isIdle()) c.close();
        }
    }

    /// Takes every connection down and waits, a bounded time, for the
    /// loop to give back the operations they had in flight.
    fn shutDown(self: *Reactor) void {
        self.loop.adoptThread();
        defer self.loop.releaseThread();
        self.loop.adoptWakeThread();
        self.loop.updateNow();
        // Sockets that arrived after the last tick never got a connection.
        while (self.shared.incoming.pop()) |node| {
            const inc: *Incoming = @fieldParentPtr("node", node);
            self.refuse(inc.stream);
            self.gpa.destroy(inc);
        }
        // What Dart answered since the last tick goes out first.
        self.applyDirty(self.loopNow());
        self.runDeferredRecvs();
        self.loop.poll(.zero) catch {};
        // A request on the ready list is one Dart never took, so nothing
        // of Dart's lets go of its connection. One whose socket is gone
        // has only its memory left.
        while (self.ready.pop()) |c| {
            c.in_ready = false;
            c.pinned = false;
            c.dart_holds = false;
            if (c.socket_gone) c.release();
        }
        const now = nowMs();
        for (self.conns.items) |maybe| {
            const c = maybe orelse continue;
            c.takeDown(now);
        }
        // A connection Dart took over may write for last_write_wait_ms
        // before it closes.
        const until = now + conn_mod.last_write_wait_ms + 1000;
        while (self.live != 0 and nowMs() < until) {
            self.runDeferredRecvs();
            self.loop.poll(.fromMilliseconds(1)) catch {};
            self.expireDeadlines(nowMs());
            self.runDeferredRecvs();
        }
        // A connection still here had an operation the loop never gave
        // back. Its memory goes with the reactor.
        for (self.conns.items) |maybe| {
            const c = maybe orelse continue;
            c.release();
        }
    }

    pub fn destroy(self: *Reactor) void {
        self.destroying = true;
        self.stop = true;
        self.shared.waiter.stop();
        self.shutDown();
        self.freeSpareBuffers();
        self.loop.adoptThread();
        self.loop.deinit();
        self.events.deinit(self.gpa);
        self.conns.deinit(self.gpa);
        self.free_slots.deinit(self.gpa);
        self.deadlines.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    fn freeSpareBuffers(self: *Reactor) void {
        self.spare.shrink(0, self, destroyBuffers);
    }
};

/// Creates the reactor for the calling isolate and attaches it to `srv`.
pub fn create(srv: *Server, port: dart.Dart_Port_DL) !*Reactor {
    const gpa = srv.gpa;
    const r = try gpa.create(Reactor);
    errdefer gpa.destroy(r);
    r.* = .{ .gpa = gpa, .buffers_gpa = srv.buffers_gpa, .server = srv };
    try r.loop.init(.{});
    errdefer r.loop.deinit();
    r.shared.incoming.init();
    try r.shared.waiter.start(&r.loop, port);
    errdefer r.shared.waiter.stop();

    try srv.attach(&r.shared);
    // The errdefers above need the loop on this thread, so the thread
    // gives it up last.
    r.loop.releaseThread();
    return r;
}
