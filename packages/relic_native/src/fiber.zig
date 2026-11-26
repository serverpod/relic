//! relic_native's fiber core: every connection a coroutine on zio's std.Io
//! runtime, driven from the Dart isolate's own thread. One reactor per
//! isolate, ticked by Dart, and one acceptor thread per server group,
//! handing connections to the least-loaded reactor.
//!
//! Flow per request, all of it on the isolate thread except the accept:
//!   acceptor thread: accept -> push the socket to a reactor -> poke its
//!                    waiter
//!   Dart:            relic_reactor_tick() runs the reactor's tasks and
//!                    polls its loop once, and returns the exchanges that
//!                    became ready for a handler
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
pub const Options = abi.Options;
pub const TlsPem = abi.TlsPem;
pub const BindFailure = abi.BindFailure;
pub const ExchangeView = abi.ExchangeView;
pub const Stats = abi.Stats;
pub const no_slot = abi.no_slot;
pub const TickResult = abi.TickResult;
const WsOpcode = ws.WsOpcode;

const Chunk = @import("fiber/conn.zig").Chunk;
const Conn = @import("fiber/conn.zig").Conn;
const Exchange = @import("fiber/conn.zig").Exchange;
const Executor = @import("fiber/reactor.zig").Executor;
const Incoming = @import("fiber/reactor.zig").Incoming;
const Reactor = @import("fiber/reactor.zig").Reactor;
const Server = @import("fiber/server.zig").Server;
const Signals = @import("fiber/conn.zig").Signals;
const bindThread = @import("fiber/reactor.zig").bindThread;
const createServer = @import("fiber/server.zig").createServer;
const dart_bytes = @import("fiber/server.zig").dart_bytes;
const default_buffers_gpa = @import("fiber/server.zig").default_buffers_gpa;
const default_gpa = @import("fiber/server.zig").default_gpa;
const destroyServer = @import("fiber/server.zig").destroyServer;
const endTakenOver = @import("fiber/conn.zig").endTakenOver;
const ioOf = @import("fiber/conn.zig").ioOf;
const nowMs = @import("fiber/reactor.zig").nowMs;
const registry = &@import("fiber/server.zig").registry;
const registry_lock = &@import("fiber/server.zig").registry_lock;
const stopAcceptor = @import("fiber/server.zig").stopAcceptor;
const threadIo = @import("fiber/reactor.zig").threadIo;
const tickWithSignalStack = @import("fiber/reactor.zig").tickWithSignalStack;
const tlsDigest = @import("tls_load.zig").tlsDigest;
const unbindThread = @import("fiber/reactor.zig").unbindThread;
const waiterThread = @import("fiber/reactor.zig").waiterThread;
const wantWriter = @import("fiber/conn.zig").wantWriter;

test {
    _ = abi;
    _ = http;
    _ = ws;
    _ = @import("mpsc.zig");
    _ = @import("fiber/tests.zig");
}

export fn relic_init_dart_api(data: ?*anyopaque) isize {
    // Every isolate that binds calls this. Dart_InitializeApiDL fills the
    // same function pointers each time, so repeats are harmless.
    return dart.Dart_InitializeApiDL(data);
}

/// Creates the server for `group`, or returns the one that exists, when
/// `pem` matches what it was bound with. With a null group the server is not
/// registered and belongs to the caller alone. Blocks until the listener
/// is bound. Null with the reason in `failure` when binding failed. A
/// null `pem` serves plain HTTP.
pub export fn relic_server_bind(
    group: ?[*:0]const u8,
    ip: [*:0]const u8,
    port: u16,
    options: *const Options,
    pem: ?*const TlsPem,
    failure: *BindFailure,
) ?*Server {
    failure.* = .none;
    const key: ?[]const u8 = if (group) |g| std.mem.span(g) else null;
    registry_lock.lockUncancelable(threadIo());
    defer registry_lock.unlock(threadIo());
    if (key) |k| {
        if (registry.get(k)) |existing| {
            if (!std.meta.eql(existing.tls_digest, tlsDigest(pem))) {
                failure.* = .tls_mismatch;
                return null;
            }
            return existing;
        }
    }
    const srv = createServer(default_gpa, default_buffers_gpa, key, std.mem.span(ip), port, options.*, pem) catch |err| {
        failure.* = switch (err) {
            error.CertificateChain => .certificate_chain,
            error.PrivateKey => .private_key,
            error.ClientAuthorities => .client_authorities,
            error.Password => .password,
            else => .bind,
        };
        return null;
    };
    if (srv.group) |g| {
        registry.put(default_gpa, g, srv) catch {
            destroyServer(srv);
            failure.* = .bind;
            return null;
        };
    }
    return srv;
}

pub export fn relic_server_port(srv: *Server) u16 {
    return srv.bound_port.load(.acquire);
}

/// Whether the server speaks TLS, which a joining isolate learns here.
export fn relic_server_secure(srv: *Server) bool {
    return srv.tls_auth != null;
}

/// Creates the reactor for the calling isolate, on the calling thread,
/// and attaches it to `srv`. `port` receives the wake messages. Null when
/// every slot is taken or the runtime could not start.
pub export fn relic_reactor_create(srv: *Server, port: dart.Dart_Port_DL) ?*Reactor {
    return createReactor(srv, port) catch null;
}

/// Every failure is an error, so the errdefers run. They do not on a
/// `return null`.
fn createReactor(srv: *Server, port: dart.Dart_Port_DL) !*Reactor {
    const gpa = srv.gpa;
    const r = try gpa.create(Reactor);
    errdefer gpa.destroy(r);
    const rt = try zio.Runtime.init(gpa, srv.runtimeOptions());
    errdefer rt.deinit();
    r.* = .{ .gpa = gpa, .buffers_gpa = srv.buffers_gpa, .server = srv, .slot = no_slot, .port = port, .rt = rt };
    r.incoming.init();
    r.resumes.init();
    if (!r.poke.init()) return error.PokeFailed;
    errdefer r.poke.deinit();
    r.host_handle = rt.main_executor.loop.hostHandle();
    r.waiter = try std.Thread.spawn(.{}, waiterThread, .{r});
    errdefer {
        r.waiter_stop.store(true, .release);
        r.waiter_arm.set(threadIo());
        r.waiter.join();
    }
    // A wake before the waiter adopted the loop would go to this thread.
    r.waiter_adopted.waitUncancelable(threadIo());

    srv.attach_lock.lockUncancelable(threadIo());
    defer srv.attach_lock.unlock(threadIo());
    for (srv.reactors, 0..) |*slot, i| {
        if (slot.* != null) continue;
        r.slot = @intCast(i);
        slot.* = r;
        srv.attached_count += 1;
        // The isolate may tick from another thread next, and every call
        // that needs the executor binds it for itself.
        unbindThread(&rt.main_executor);
        return r;
    }
    return error.ServerFull;
}

/// Takes the reactor out of service ahead of destroy. The acceptor passes
/// it over, its idle connections close, and its other connections close
/// after their current response, with a 503 for a request that arrives
/// after this. The listener closes with the last accepting reactor.
/// How many of the reactor's connections have a response not yet written.
/// A connection Dart took over counts until it ends.
export fn relic_reactor_active(r: *Reactor) u32 {
    return r.active.load(.monotonic);
}

pub export fn relic_reactor_stop(r: *Reactor) void {
    r.stop = true;
    r.accepting.store(false, .release);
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
    const srv = r.server;
    srv.attach_lock.lockUncancelable(threadIo());
    defer srv.attach_lock.unlock(threadIo());
    for (srv.reactors) |maybe| {
        const other = maybe orelse continue;
        if (other.accepting.load(.acquire)) return;
    }
    stopAcceptor(srv);
}

/// Detaches the reactor, cancels its connections and frees it. Assumes
/// Dart has aborted every exchange it still held. The last reactor out
/// stops the server, which blocks until its thread has joined, and frees
/// it. Both pointers are dead afterwards.
pub export fn relic_reactor_destroy(r: *Reactor) void {
    const srv = r.server;
    {
        srv.attach_lock.lockUncancelable(threadIo());
        defer srv.attach_lock.unlock(threadIo());
        srv.reactors[r.slot] = null;
    }
    r.stop = true;
    r.destroying = true;
    r.waiter_stop.store(true, .release);
    r.waiter_arm.set(threadIo());
    r.pokeWaiter();
    r.waiter.join();
    r.poke.deinit();
    // The loop runs on this thread from here. A wake from another loop
    // of the group reaches the thread it was given, which has just ended.
    r.rt.main_executor.loop.adoptWakeThread();
    // Sockets that arrived after the last tick never got a task.
    while (r.incoming.pop()) |node| {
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

    // Counted out only now: the runtime polled the server's loop group
    // until its deinit, so the server has to outlive it.
    var last = false;
    {
        srv.attach_lock.lockUncancelable(threadIo());
        defer srv.attach_lock.unlock(threadIo());
        srv.attached_count -= 1;
        last = srv.attached_count == 0;
    }
    if (!last) return;
    if (srv.group) |g| {
        registry_lock.lockUncancelable(threadIo());
        defer registry_lock.unlock(threadIo());
        _ = registry.remove(g);
        // An empty registry holds no table.
        if (registry.count() == 0) registry.clearAndFree(default_gpa);
    }
    destroyServer(srv);
}

/// One pass of the reactor: takes in the sockets the acceptor handed over,
/// starts the writers Dart's queued output waits for, runs its tasks,
/// polls the loop for at most `wait_us`, and writes up to `max` exchanges
/// that are ready for a handler to `out`.
pub export fn relic_reactor_tick(r: *Reactor, wait_us: u32, out: [*]*ExchangeView, max: u32) TickResult {
    const executor = &r.rt.main_executor;
    // The drains spawn tasks, which needs a binding, and the tick keeps
    // it, so what they spawn runs in this tick.
    bindThread(executor);
    defer unbindThread(executor);
    r.refreshDate();
    r.drainIncoming();
    r.drainResumes();
    r.drainWritersWanted();
    r.pending = tickWithSignalStack(executor, .fromMicroseconds(wait_us)) catch false;
    var n: u32 = 0;
    while (n < max) : (n += 1) {
        const node = r.ready.pop() orelse break;
        out[n] = &@as(*Exchange, @fieldParentPtr("node", node)).view;
    }
    if (!r.ready.isEmpty()) r.pending = true;
    return .{ .count = @intCast(n), .pending = r.pending };
}

/// relic_reactor_tick on a thread of its own, which has exited when this
/// returns. A test ticks this way to stand in for the Dart VM, which
/// retires the threads its isolates ran on.
export fn relic_reactor_tick_on_new_thread(r: *Reactor, wait_us: u32, out: [*]*ExchangeView, max: u32) TickResult {
    var result: TickResult = .{ .count = 0, .pending = false };
    const thread = std.Thread.spawn(.{}, tickInto, .{ r, wait_us, out, max, &result }) catch
        @panic("relic_native: no thread for relic_reactor_tick_on_new_thread");
    thread.join();
    return result;
}

fn tickInto(r: *Reactor, wait_us: u32, out: [*]*ExchangeView, max: u32, result: *TickResult) void {
    result.* = relic_reactor_tick(r, wait_us, out, max);
}

/// Takes up to `max` addresses of exchanges with an event since the last
/// call. The same address may appear more than once. The low bit is set
/// on the last event of a WebSocket or hijacked connection, whose view
/// Dart must not read.
///
/// The last events come first. A frame can post a plain event and die in
/// the same tick, and Dart reads the view on a plain event. Once Dart has
/// seen the last one, it no longer knows the address.
pub export fn relic_reactor_events(r: *Reactor, out: [*]usize, max: u32) u32 {
    if (r.events_taken == 0) lastEventsFirst(r.events.items);
    var n: u32 = 0;
    while (n < max and r.events_taken < r.events.items.len) : (n += 1) {
        out[n] = r.events.items[r.events_taken];
        r.events_taken += 1;
    }
    if (r.events_taken == r.events.items.len) {
        r.events.clearRetainingCapacity();
        r.events_taken = 0;
    }
    return n;
}

/// Moves the tagged addresses to the front. The order among the plain
/// ones does not matter, since each only tells Dart to look at its view.
fn lastEventsFirst(events: []usize) void {
    var front: usize = 0;
    for (events, 0..) |event, i| {
        if (event & 1 == 0) continue;
        events[i] = events[front];
        events[front] = event;
        front += 1;
    }
}

/// Arms the waiter, which posts one message to the isolate's port once
/// the loop has events or its next timer is due. Called when a tick left
/// nothing to do.
pub export fn relic_reactor_wait(r: *Reactor) void {
    const loop = &r.rt.main_executor.loop;
    var until: i64 = std.math.maxInt(i64);
    if (loop.nextTimerDeadline()) |d| {
        until = nowMs() + @as(i64, @intCast(d.toMilliseconds())) + 1;
    }
    if (r.waiter_armed.load(.acquire)) {
        // Already waiting. The tick that led here cleared the announced
        // wait, so a wake since would skip the waiter. Announce it again,
        // or poke the waiter when such a wake is pending.
        if (!loop.prepareHostWait()) r.pokeWaiter();
        // A deadline earlier than the one it waits with reaches it through
        // the pipe. The spurious message that follows costs one tick.
        if (until < r.waiter_until.load(.acquire)) r.pokeWaiter();
        return;
    }
    r.waiter_until.store(until, .release);
    r.waiter_armed.store(true, .release);
    r.waiter_arm.set(threadIo());
}

/// The reactor's slot in its server, which `Stats.first_attached` refers to.
export fn relic_reactor_slot(r: *Reactor) u32 {
    return r.slot;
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

/// Ownership of `head`, `head_cap` bytes from relic_alloc of which
/// `head_len` are the head, and of `body`, `body_len` bytes from
/// relic_alloc, passes to native.
pub export fn relic_respond(
    v: *ExchangeView,
    head: [*]u8,
    head_cap: u32,
    head_len: u32,
    body: ?[*]u8,
    body_len: u64,
    close_after: bool,
) void {
    const ex: *Exchange = @fieldParentPtr("view", v);
    ex.resp_head = head;
    ex.resp_head_cap = head_cap;
    ex.resp_head_len = head_len;
    ex.resp_body = body;
    ex.resp_body_len = body_len;
    ex.close_after = close_after;
    const call = DartCall.begin(ex.reactor);
    defer call.end();
    ex.signals.set(ioOf(ex), Signals.done);
}

/// Answers with the `len` bytes Dart wrote into the view's `scratch`,
/// head and body back to back.
export fn relic_respond_inline(v: *ExchangeView, len: u32, close_after: bool) void {
    const ex: *Exchange = @fieldParentPtr("view", v);
    ex.resp_inline_len = len;
    ex.close_after = close_after;
    const call = DartCall.begin(ex.reactor);
    defer call.end();
    ex.signals.set(ioOf(ex), Signals.done);
}

/// Like relic_respond, but the body follows through relic_write_chunk and
/// ends with relic_finish_stream. `chunked` selects chunked transfer
/// coding on the wire, for a body of unknown length.
export fn relic_respond_stream(
    v: *ExchangeView,
    head: [*]u8,
    head_cap: u32,
    head_len: u32,
    close_after: bool,
    chunked: bool,
) void {
    const ex: *Exchange = @fieldParentPtr("view", v);
    ex.resp_head = head;
    ex.resp_head_cap = head_cap;
    ex.resp_head_len = head_len;
    ex.resp_streamed = true;
    ex.resp_chunked = chunked;
    ex.close_after = close_after;
    const call = DartCall.begin(ex.reactor);
    defer call.end();
    ex.signals.set(ioOf(ex), Signals.done);
}

/// Hands over one chunk of a streamed response. Ownership of `data`,
/// `len` bytes from relic_alloc, passes to native. Returns false when the node could
/// not be allocated, in which case `data` still belongs to Dart.
pub export fn relic_write_chunk(v: *ExchangeView, data: [*]u8, len: usize) bool {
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

/// Ends a streamed response. `ok` false drops the connection instead of
/// finishing the message, for a body stream that failed.
pub export fn relic_finish_stream(v: *ExchangeView, ok: bool) void {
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

/// Takes the next inbound chunk of a streamed request body. Returns 0 when
/// none is queued. `data` and `len` describe the chunk, which Dart frees
/// with relic_free. A last chunk has `len` 0 and a null `data`, and
/// `status` is then 1 for a clean end or 2 for a read failure.
export fn relic_read_chunk(v: *ExchangeView, data: *?[*]u8, len: *usize, status: *u8) u8 {
    const ex: *Exchange = @fieldParentPtr("view", v);
    const node = ex.in.pop() orelse return 0;
    const chunk: *Chunk = @fieldParentPtr("node", node);
    defer ex.reactor.gpa.destroy(chunk);
    data.* = chunk.ptr;
    len.* = chunk.len;
    status.* = if (!chunk.last) 0 else if (chunk.ok) 1 else 2;
    // Dart consumed one, so the task may read one more ahead.
    ex.in_pending -= 1;
    const call = DartCall.begin(ex.reactor);
    defer call.end();
    ex.signals.set(ioOf(ex), Signals.credit);
    return 1;
}

/// Asks the task to watch the connection for EOF while the exchange is
/// parked. An event follows, with `peer_gone` set.
export fn relic_watch(v: *ExchangeView) void {
    const ex: *Exchange = @fieldParentPtr("view", v);
    const call = DartCall.begin(ex.reactor);
    defer call.end();
    ex.signals.set(ioOf(ex), Signals.watch);
}

/// Drops the connection without a response. Frees nothing Dart owns.
pub export fn relic_abort(v: *ExchangeView) void {
    const ex: *Exchange = @fieldParentPtr("view", v);
    ex.aborted = true;
    const call = DartCall.begin(ex.reactor);
    defer call.end();
    ex.signals.set(ioOf(ex), Signals.done);
    endTakenOver(ex);
}

/// Takes the connection as a raw byte channel. Bytes from the peer come
/// through relic_read_chunk, bytes to the peer go through relic_write_chunk,
/// and relic_finish_stream closes the connection once they are written.
/// Nothing is written by the server itself, not even a response head.
pub export fn relic_hijack(v: *ExchangeView) void {
    const ex: *Exchange = @fieldParentPtr("view", v);
    ex.hijacked = true;
    const call = DartCall.begin(ex.reactor);
    defer call.end();
    ex.signals.set(ioOf(ex), Signals.done);
}

/// Answers with the 101 head Dart encoded, `head_len` bytes from
/// relic_alloc, ownership of which passes to native, and makes the connection a WebSocket. The peer's messages come
/// through relic_ws_read and frames go out through relic_ws_send. A
/// message over `max_message` bytes closes the connection with 1009.
///
/// `deflate` carries the permessage-deflate terms: bit 0 on, bit 1
/// server_no_context_takeover, bit 2 client_no_context_takeover. The
/// window bits, level and threshold follow.
pub export fn relic_ws_upgrade(v: *ExchangeView, head: [*]u8, head_len: u32, max_message: u32, deflate: u8, server_window_bits: u8, client_window_bits: u8, level: u8, threshold: u32) void {
    const ex: *Exchange = @fieldParentPtr("view", v);
    ex.resp_head = head;
    ex.resp_head_cap = head_len;
    ex.resp_head_len = head_len;
    ex.upgraded = true;
    ex.ws_max_message = max_message;
    ex.ws_deflate = .{
        .enabled = deflate & 1 != 0,
        .server_no_context_takeover = deflate & 2 != 0,
        .client_no_context_takeover = deflate & 4 != 0,
        .server_window_bits = server_window_bits,
        .client_window_bits = client_window_bits,
        .level = level,
        .threshold = threshold,
    };
    const call = DartCall.begin(ex.reactor);
    defer call.end();
    ex.signals.set(ioOf(ex), Signals.done);
}

/// Queues a frame for the peer: `opcode` 1 for text, 2 for binary, 9 for
/// a ping, 8 for a close with the code and reason as its payload, after
/// which nothing else goes out. Ownership of `data`, `len` bytes from
/// relic_alloc, passes to native. Returns false when the node could not be allocated,
/// in which case `data` still belongs to Dart.
pub export fn relic_ws_send(v: *ExchangeView, data: ?[*]u8, len: usize, opcode: u8) bool {
    const ex: *Exchange = @fieldParentPtr("view", v);
    const chunk = ex.reactor.gpa.create(Chunk) catch return false;
    chunk.* = .{ .ptr = data, .len = len, .kind = opcode };
    if (opcode == @backingInt(WsOpcode.close)) ex.ws_close_sent = true;
    ex.out.push(&chunk.node);
    wantWriter(ex);
    return true;
}

/// Takes the next message from the peer. Returns 0 when none is queued.
/// `kind` is a `WsKind`, and `data` is freed with relic_free, or null for
/// an empty payload.
pub export fn relic_ws_read(v: *ExchangeView, data: *?[*]u8, len: *usize, kind: *u8) u8 {
    const ex: *Exchange = @fieldParentPtr("view", v);
    const node = ex.in.pop() orelse return 0;
    const chunk: *Chunk = @fieldParentPtr("node", node);
    defer ex.reactor.gpa.destroy(chunk);
    data.* = chunk.ptr;
    len.* = chunk.len;
    kind.* = chunk.kind;
    ex.in_pending -= 1;
    const call = DartCall.begin(ex.reactor);
    defer call.end();
    ex.signals.set(ioOf(ex), Signals.credit);
    return 1;
}

/// `len` bytes for Dart to fill and hand over, or to free with relic_free.
pub export fn relic_alloc(len: usize) ?[*]u8 {
    const bytes = dart_bytes.alloc(u8, len) catch return null;
    return bytes.ptr;
}

/// Frees `len` bytes that relic_alloc gave, or that native handed to Dart
/// as `len` bytes.
pub export fn relic_free(p: [*]u8, len: usize) void {
    dart_bytes.free(p[0..len]);
}

export fn relic_server_stats(srv: *Server, out: *Stats) void {
    srv.attach_lock.lockUncancelable(threadIo());
    defer srv.attach_lock.unlock(threadIo());
    var first: u32 = no_slot;
    var active: u32 = 0;
    var idle: u32 = 0;
    for (srv.reactors, 0..) |maybe, i| {
        const r = maybe orelse continue;
        if (first == no_slot) first = @intCast(i);
        active += r.active.load(.monotonic);
        idle += r.idle.load(.monotonic);
    }
    out.* = .{
        .active = active,
        .idle = idle,
        .first_attached = first,
    };
}
