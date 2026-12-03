//! relic_native's fiber core: every connection a coroutine on zio's std.Io
//! runtime, driven from the Dart isolate's own thread. One reactor per
//! isolate, ticked by Dart, and one acceptor thread per server group,
//! handing connections to the least-loaded reactor.
//!
//! Flow per request, all of it on the isolate thread except the accept:
//!   acceptor thread: accept -> push the socket to a reactor -> poke its
//!                    waiter
//!   Dart:            relic_reactor_tick() runs the reactor's tasks and
//!                    polls its loop in passes, the first with no wait,
//!                    and returns the exchanges that became ready for a
//!                    handler
//!   task:            receiveHead -> parseHead -> read inline body ->
//!                    push the Exchange on the ready list -> park on
//!                    exchange.done
//!   Dart:            handles it and sets exchange.done, and the next tick
//!                    writes the response. relic_respond_inline() leaves
//!                    the encoded head and body in the connection's write
//!                    buffer when they fit. relic_respond() hands them
//!                    back otherwise, from relic_alloc, with
//!                    ownership transferred
//!   task:            writes, frees what relic_respond() handed back,
//!                    loops for keep-alive.
//! Sockets are only ever touched by tasks. Dart only touches Exchanges, and
//! only between ticks, so nothing here needs a lock except what the
//! acceptor thread shares.
//!
//! A body over the inline limit, or chunked, streams to Dart through the
//! exchange's inbound chunk queue while the handler runs, with credit
//! from Dart bounding how far the task reads ahead. A response without a
//! buffer streams back through the outbound chunk queue, chunked on the
//! wire when its length is unknown.
//!
//! A connection Dart upgrades to a WebSocket stays with its task, which
//! frames, unmasks and checks on this thread. Dart sends and receives
//! whole messages through the same two queues.
//!
//! While Dart has nothing to do it parks a waiter thread on the loop's
//! host handle, which wakes it with one port message when the loop has
//! events or a timer is due. Under load the isolate never gets there.

const std = @import("std");
const zio = @import("zio");
const dart = @import("dart_dl");
const abi = @import("abi.zig");
const http = @import("http.zig");
const ws = @import("ws.zig");
pub const ExchangeView = abi.ExchangeView;
pub const TickResult = abi.TickResult;
const WsOpcode = ws.WsOpcode;

const Chunk = @import("fiber/conn.zig").Chunk;
const Conn = @import("fiber/conn.zig").Conn;
const Exchange = @import("fiber/conn.zig").Exchange;
const Response = @import("exports.zig").Response;
const Executor = @import("fiber/reactor.zig").Executor;
const Signals = @import("fiber/conn.zig").Signals;
const bindThread = @import("fiber/reactor.zig").bindThread;
const dart_bytes = @import("server.zig").dart_bytes;
const Incoming = @import("server.zig").Incoming;
const runtimeOptions = @import("fiber/server.zig").runtimeOptions;
const endTakenOver = @import("fiber/conn.zig").endTakenOver;
const ioOf = @import("fiber/conn.zig").ioOf;
const nowMs = @import("reactor.zig").nowMs;
const msOf = @import("reactor.zig").msOf;
const tickWithSignalStack = @import("fiber/reactor.zig").tickWithSignalStack;
const unbindThread = @import("fiber/reactor.zig").unbindThread;
const wantWriter = @import("fiber/conn.zig").wantWriter;

pub const id = 0;
pub const Server = @import("fiber/server.zig").Server;
pub const Reactor = @import("fiber/reactor.zig").Reactor;

/// The calls this core exports, as exports.zig declares them.
pub const api = @import("exports.zig").Abi(@This());

comptime {
    @import("exports.zig").exportAll(api);
}

test {
    _ = abi;
    _ = http;
    _ = ws;
    _ = @import("mpsc.zig");
    _ = @import("fiber/tests.zig");
}

/// Every failure is an error, so the errdefers run. They do not on a
/// `return null`.
pub fn createReactor(srv: *Server, port: dart.Dart_Port_DL) !*Reactor {
    const gpa = srv.gpa;
    const r = try gpa.create(Reactor);
    errdefer gpa.destroy(r);
    const rt = try zio.Runtime.init(gpa, runtimeOptions(srv));
    errdefer rt.deinit();
    r.* = .{ .gpa = gpa, .buffers_gpa = srv.buffers_gpa, .server = srv, .rt = rt };
    r.shared.incoming.init();
    r.resumes.init();
    try r.shared.waiter.start(&rt.main_executor.loop, port);
    errdefer r.shared.waiter.stop();

    try srv.attach(&r.shared);
    // The isolate may tick from another thread next, and every call that
    // needs the executor binds it for itself.
    unbindThread(&rt.main_executor);
    return r;
}

/// Starts the tasks of the parked connections whose poll came back in
/// the tick's last pass, and runs them in a pass with no wait, so the
/// request of such a connection goes out with this tick. On a thread
/// without its signal stack they stay listed for the next tick.
fn runListedResumes(r: *Reactor, executor: *Executor, has_signal_stack: bool) void {
    if (!has_signal_stack or !r.resume_listed) return;
    r.drainResumes();
    r.pending = executor.tick(.zero) catch false;
}

pub fn tick(r: *Reactor, wait_us: u32, out: [*]*ExchangeView, max: u32) TickResult {
    const executor = &r.rt.main_executor;
    // The drains spawn tasks, which needs a binding, and the tick keeps
    // it, so what they spawn runs in this tick.
    bindThread(executor);
    defer unbindThread(executor);
    const started = zio.now();
    r.date.refresh(msOf(started));
    r.drainIncoming();
    r.drainResumes();
    r.drainWritersWanted();
    // A pass runs the tasks Dart's answers woke, then polls. With a wait
    // it would poll for that long past an exchange such a task made
    // ready, so those tasks run in a pass with none.
    r.in_tick = true;
    defer r.in_tick = false;
    const first = tickWithSignalStack(executor, .zero);
    r.pending = first catch false;
    const has_signal_stack = if (first) |_| true else |_| false;
    runListedResumes(r, executor, has_signal_stack);
    var left_ns: u64 = @as(u64, wait_us) * std.time.ns_per_us;
    // A pass that waits also comes back for a task the loop wakes, on
    // IOCP for the one that sent a response in this tick. The second
    // pass waits out the rest.
    for (0..2) |_| {
        // The pass that ran the listed ones can list another. A wait
        // would hold its request for as long.
        if (left_ns == 0 or r.resume_listed or r.hasWorkForDart()) break;
        const before = executor.loop.now();
        // The first pass gave the thread its signal stack, and only the
        // reactor's tasks ran since.
        r.pending = if (first) |_| executor.tick(.fromNanoseconds(left_ns)) catch false else |_| false;
        left_ns -|= @intCast(before.durationTo(executor.loop.now()).toNanoseconds());
        runListedResumes(r, executor, has_signal_stack);
    }
    // A connection still listed is for the next tick, at once.
    if (r.resume_listed) r.pending = true;
    // Dart asks how long a tick took only of one it let wait. Whole
    // microseconds, rounded down as clockUs rounds its readings, so a tick
    // reports no more than the clock moved. toMicroseconds rounds up.
    r.tick_us = if (wait_us == 0) 0 else @intCast(@min(started.durationTo(zio.now()).toNanoseconds() / std.time.ns_per_us, std.math.maxInt(u32)));
    var n: u32 = 0;
    while (n < max) : (n += 1) {
        const node = r.ready.pop() orelse break;
        out[n] = &@as(*Exchange, @fieldParentPtr("node", node)).view;
    }
    if (!r.ready.isEmpty()) r.pending = true;
    return .{ .count = @intCast(n), .pending = r.pending };
}

/// The binding of a call from Dart that wakes a task. Dart calls between
/// ticks, on a thread bound to no executor. An unbound wake goes through
/// zio's remote queue and also wakes the waiter, though Dart has already
/// scheduled a drain. A bound wake lands in the executor's own run queue
/// for that drain's tick.
pub const DartCall = struct {
    executor: *Executor,

    pub fn begin(r: *Reactor) DartCall {
        const executor = &r.rt.main_executor;
        bindThread(executor);
        return .{ .executor = executor };
    }

    pub fn end(self: DartCall) void {
        unbindThread(self.executor);
    }
};

pub fn responseOf(v: *ExchangeView) *Response {
    const ex: *Exchange = @fieldParentPtr("view", v);
    return &ex.resp;
}

// The calls on an exchange, which exports.zig documents. Each hands
// Dart's answer to the connection's task, which a later tick runs.

pub fn respond(v: *ExchangeView) void {
    const ex: *Exchange = @fieldParentPtr("view", v);
    const call = DartCall.begin(ex.reactor);
    defer call.end();
    ex.signals.set(ioOf(ex), Signals.done);
}

pub fn respondInline(v: *ExchangeView) void {
    const ex: *Exchange = @fieldParentPtr("view", v);
    const call = DartCall.begin(ex.reactor);
    defer call.end();
    ex.signals.set(ioOf(ex), Signals.done);
}

pub fn respondStream(v: *ExchangeView) void {
    const ex: *Exchange = @fieldParentPtr("view", v);
    ex.resp_streamed = true;
    const call = DartCall.begin(ex.reactor);
    defer call.end();
    ex.signals.set(ioOf(ex), Signals.done);
}

pub fn writeChunk(v: *ExchangeView, data: [*]u8, len: usize) bool {
    const ex: *Exchange = @fieldParentPtr("view", v);
    const chunk = ex.reactor.gpa.create(Chunk) catch return false;
    chunk.* = .{ .ptr = data, .len = len };
    ex.out.push(&chunk.node);
    outputQueued(ex);
    return true;
}

/// Tells whoever writes `ex.out` that a chunk came: the connection task of
/// a streamed body, or the writer the next tick starts for a raw
/// connection.
fn outputQueued(ex: *Exchange) void {
    if (ex.hijacked) return wantWriter(ex);
    const call = DartCall.begin(ex.reactor);
    defer call.end();
    ex.signals.set(ioOf(ex), Signals.out_ready);
}

pub fn finishStream(v: *ExchangeView, ok: bool) void {
    const ex: *Exchange = @fieldParentPtr("view", v);
    if (ex.hijacked) ex.sink_closed = true;
    const chunk = ex.reactor.gpa.create(Chunk) catch {
        // Out of memory. Failing the connection is the best that is left.
        v.write_failed = 1;
        return;
    };
    chunk.* = .{ .ptr = null, .len = 0, .last = true, .ok = ok };
    ex.out.push(&chunk.node);
    outputQueued(ex);
}

pub fn takeInbound(v: *ExchangeView) ?*Chunk {
    const ex: *Exchange = @fieldParentPtr("view", v);
    const node = ex.in.pop() orelse return null;
    return @fieldParentPtr("node", node);
}

/// Null: the fiber core hands Dart every message as a chunk of its own
/// and leaves none in place.
pub fn takeBatch(v: *ExchangeView) ?[]u8 {
    _ = v;
    return null;
}

pub fn inboundTaken(v: *ExchangeView, chunk: *Chunk) void {
    const ex: *Exchange = @fieldParentPtr("view", v);
    ex.reactor.gpa.destroy(chunk);
    // Dart took one, so the task may read one more ahead.
    ex.in_pending -= 1;
    const call = DartCall.begin(ex.reactor);
    defer call.end();
    ex.signals.set(ioOf(ex), Signals.credit);
}

pub fn watch(v: *ExchangeView) void {
    const ex: *Exchange = @fieldParentPtr("view", v);
    const call = DartCall.begin(ex.reactor);
    defer call.end();
    ex.signals.set(ioOf(ex), Signals.watch);
}

pub fn abort(v: *ExchangeView) void {
    const ex: *Exchange = @fieldParentPtr("view", v);
    ex.aborted = true;
    const call = DartCall.begin(ex.reactor);
    defer call.end();
    ex.signals.set(ioOf(ex), Signals.done);
    endTakenOver(ex);
}

pub fn hijack(v: *ExchangeView) void {
    const ex: *Exchange = @fieldParentPtr("view", v);
    ex.hijacked = true;
    const call = DartCall.begin(ex.reactor);
    defer call.end();
    ex.signals.set(ioOf(ex), Signals.done);
}

pub fn wsUpgrade(v: *ExchangeView) void {
    const ex: *Exchange = @fieldParentPtr("view", v);
    ex.upgraded = true;
    const call = DartCall.begin(ex.reactor);
    defer call.end();
    ex.signals.set(ioOf(ex), Signals.done);
}

pub fn wsSend(v: *ExchangeView, data: ?[*]const u8, len: usize, opcode: u8) bool {
    const ex: *Exchange = @fieldParentPtr("view", v);
    const chunk = ex.reactor.gpa.create(Chunk) catch return false;
    var copy: ?[*]u8 = null;
    if (len > 0) {
        const bytes = dart_bytes.dupe(u8, data.?[0..len]) catch {
            ex.reactor.gpa.destroy(chunk);
            return false;
        };
        copy = bytes.ptr;
    }
    chunk.* = .{ .ptr = copy, .len = len, .kind = opcode };
    if (opcode == @backingInt(WsOpcode.close)) ex.ws_close_sent = true;
    ex.out.push(&chunk.node);
    wantWriter(ex);
    return true;
}

pub fn stopReactor(r: *Reactor) void {
    r.stop = true;
    r.shared.accepting.store(false, .release);
    var next = r.conns.first;
    while (next) |node| : (next = node.next) {
        const conn: *Conn = @fieldParentPtr("node", node);
        if (!conn.idle) continue;
        if (conn.task) |task| {
            task.cancel();
        } else {
            const call = DartCall.begin(r);
            defer call.end();
            conn.endParked();
        }
    }
}

pub fn destroyReactor(r: *Reactor) void {
    r.stop = true;
    r.destroying = true;
    r.shared.waiter.stop();
    // The loop runs on this thread from here. A wake from another loop
    // of the group reaches the thread it was given, which has just ended.
    r.rt.main_executor.loop.adoptWakeThread();
    // Sockets that arrived after the last tick never got a task.
    while (r.shared.incoming.pop()) |node| {
        const inc: *Incoming = @fieldParentPtr("node", node);
        inc.stream.close();
        r.gpa.destroy(inc);
    }
    // Bound to this thread, the main task blocks in the cancel, which runs
    // the loop until every connection task has unwound. A tick first
    // writes the responses Dart gave since the last one.
    bindThread(&r.rt.main_executor);
    _ = tickWithSignalStack(&r.rt.main_executor, .zero) catch {};
    // A parked connection has no task to cancel. The end of its poll
    // starts one.
    {
        var next = r.conns.first;
        while (next) |node| : (next = node.next) {
            const conn: *Conn = @fieldParentPtr("node", node);
            if (conn.task == null) conn.endParked();
        }
        var rounds: u32 = 0;
        while (r.parked != 0 and rounds < 1000) : (rounds += 1) {
            _ = tickWithSignalStack(&r.rt.main_executor, .fromMilliseconds(1)) catch {};
            r.drainResumes();
        }
    }
    r.group.cancel(r.rt.io());
    r.freeSpareBuffersBut(0);
    r.rt.deinit();
    r.events.deinit(r.gpa);
    const gpa = r.gpa;
    gpa.destroy(r);
}

/// A reading of the monotonic clock in microseconds, the time Dart's
/// linger budget runs on.
pub fn clockUs(_: *Reactor) i64 {
    return @divFloor(@as(i64, @intCast(zio.now().toNanoseconds())), std.time.ns_per_us);
}

/// The microseconds the last tick took when it was asked to wait, which
/// is what it held the isolate's event loop for.
pub fn tickUs(r: *Reactor) u32 {
    return r.tick_us;
}

/// When the waiter must wake the isolate at the latest: the loop's next
/// timer, on nowMs's clock, or max for never.
pub fn wakeDeadline(r: *Reactor) i64 {
    const loop = &r.rt.main_executor.loop;
    var until: i64 = std.math.maxInt(i64);
    if (loop.nextTimerDeadline()) |d| {
        until = nowMs() + @as(i64, @intCast(d.toMilliseconds())) + 1;
    }
    return until;
}
