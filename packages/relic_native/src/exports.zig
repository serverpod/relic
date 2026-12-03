//! The C ABI of relic_native, which lib/src/bindings.dart binds, declared
//! once for both cores. A call does its work here when both cores do the
//! same, and hands it to the core otherwise. A core's root file is the
//! `Core` of `Abi(Core)`, and exports its calls with `exportAll`.

const std = @import("std");
const zio = @import("zio");
const dart = @import("dart_dl");
const abi = @import("abi.zig");
const ws = @import("ws.zig");
const dart_bytes = @import("server.zig").dart_bytes;

const Options = abi.Options;
const TlsPem = abi.TlsPem;
const BindFailure = abi.BindFailure;
const ExchangeView = abi.ExchangeView;
const Stats = abi.Stats;
const TickResult = abi.TickResult;

/// What Dart answered an exchange with, as the calls on the exchange
/// record it. A core's exchange holds one as `resp`.
pub const Response = struct {
    /// Status line, headers and CRLF, encoded by Dart into the first
    /// `head_len` of `head_cap` bytes, or the 101 head of an upgrade.
    /// Owned by native once set.
    head: ?[*]u8 = null,
    head_cap: u32 = 0,
    head_len: u32 = 0,
    /// The body, owned by native once set, or null for a streamed or
    /// inline one.
    body: ?[*]u8 = null,
    body_len: u64 = 0,
    /// The bytes of a response Dart wrote into the view's `scratch`, or 0.
    inline_len: u32 = 0,
    close_after: bool = false,
    /// Chunked transfer coding on the wire, for a streamed body whose
    /// length Dart did not know.
    chunked: bool = false,
    /// A WebSocket message over this many bytes closes the connection
    /// with 1009.
    ws_max_message: u32 = 0,
    /// The permessage-deflate terms of a WebSocket, or off.
    ws_terms: ws.WsDeflate = .{},
};

/// Exports every call of `Api` under its own name.
pub fn exportAll(comptime Api: type) void {
    for (@typeInfo(Api).@"struct".decl_names) |name| {
        @export(&@field(Api, name), .{ .name = name });
    }
}

/// The calls of the core `Core`, which gives:
///
/// - `id`, what relic_native_core answers,
/// - `Server` and `Reactor`, a Reactor holding its server.Shared as
///   `shared`, its Events as `events` and its Server as `server`,
/// - `createReactor`, `stopReactor`, `destroyReactor`, `tick`,
///   `wakeDeadline`, `clockUs` and `tickUs` for the reactor calls,
/// - `responseOf(view)`, the exchange's Response,
/// - `takeInbound(view)`, the next inbound chunk or message, with `ptr`,
///   `len`, `last`, `ok` and `kind`, and `inboundTaken(view, chunk)`,
///   which frees it once its bytes are Dart's,
/// - a function for each call on an exchange, named after it: `respond`
///   for relic_respond, `wsUpgrade` for relic_ws_upgrade. One that answers
///   runs once its Response is recorded.
pub fn Abi(comptime Core: type) type {
    const Server = Core.Server;
    const Reactor = Core.Reactor;
    return struct {
        pub fn relic_init_dart_api(data: ?*anyopaque) callconv(.c) isize {
            // Every isolate that binds calls this. Dart_InitializeApiDL fills
            // the same function pointers each time, so repeats are harmless.
            return dart.Dart_InitializeApiDL(data);
        }

        /// The connection core this library is built with: 0 for the fiber
        /// core, 1 for the state machine core.
        pub fn relic_native_core() callconv(.c) u8 {
            return Core.id;
        }

        /// The event loop backend this library is built for, by zio's
        /// name for it, such as `epoll`, `io_uring`, `kqueue` or `iocp`.
        pub fn relic_native_backend() callconv(.c) [*:0]const u8 {
            return @tagName(zio.ev.backend);
        }

        /// Creates the server for `group`, or returns the one that exists,
        /// when `pem` matches what it was bound with. With a null group the
        /// server is not registered and belongs to the caller alone. Blocks
        /// until the listener is bound. Null with the reason in `failure`
        /// when binding failed. A null `pem` serves plain HTTP.
        pub fn relic_server_bind(
            group: ?[*:0]const u8,
            ip: [*:0]const u8,
            port: u16,
            options: *const Options,
            pem: ?*const TlsPem,
            failure: *BindFailure,
        ) callconv(.c) ?*Server {
            return Server.bind(group, ip, port, options, pem, failure);
        }

        pub fn relic_server_port(srv: *Server) callconv(.c) u16 {
            return srv.listenPort();
        }

        /// Whether the server speaks TLS, which a joining isolate learns
        /// here.
        pub fn relic_server_secure(srv: *Server) callconv(.c) bool {
            return srv.secure();
        }

        pub fn relic_server_stats(srv: *Server, out: *Stats) callconv(.c) void {
            srv.stats(out);
        }

        /// Creates the reactor for the calling isolate, on the calling
        /// thread, and attaches it to `srv`. `port` receives the wake
        /// messages. Null when every slot is taken or its loop could not
        /// start.
        pub fn relic_reactor_create(srv: *Server, port: dart.Dart_Port_DL) callconv(.c) ?*Reactor {
            return Core.createReactor(srv, port) catch null;
        }

        /// How many of the reactor's connections have a response not yet
        /// written. A connection Dart took over counts until it ends.
        pub fn relic_reactor_active(r: *Reactor) callconv(.c) u32 {
            return r.shared.active.load(.monotonic);
        }

        /// The reactor's slot in its server, which `Stats.first_attached`
        /// refers to.
        pub fn relic_reactor_slot(r: *Reactor) callconv(.c) u32 {
            return r.shared.slot;
        }

        /// Takes the reactor out of service ahead of destroy. The acceptor
        /// passes it over, its idle connections close, and its other
        /// connections close after their current response, with a 503 for a
        /// request that arrives after this. The listener closes with the
        /// last accepting reactor.
        pub fn relic_reactor_stop(r: *Reactor) callconv(.c) void {
            Core.stopReactor(r);
            r.server.stopIfNoneAccepting();
        }

        /// Detaches the reactor, takes its connections down and frees it.
        /// Assumes Dart has aborted every exchange it still held. The last
        /// reactor out stops the server, which blocks until its thread has
        /// joined, and frees it. Both pointers are dead afterwards.
        pub fn relic_reactor_destroy(r: *Reactor) callconv(.c) void {
            const srv = r.server;
            srv.detach(&r.shared);
            Core.destroyReactor(r);
            // Counted out only now: a fiber reactor's runtime polls the
            // server's loop group until its deinit, so the server has to
            // outlive it.
            srv.leave();
        }

        /// One pass of the reactor: takes in the sockets the acceptor handed
        /// over, applies what Dart answered, runs the connections, polls the
        /// loop for at most `wait_us`, and writes up to `max` exchanges that
        /// are ready for a handler to `out`.
        pub fn relic_reactor_tick(r: *Reactor, wait_us: u32, out: [*]*ExchangeView, max: u32) callconv(.c) TickResult {
            return Core.tick(r, wait_us, out, max);
        }

        /// relic_reactor_tick on a thread of its own, which has exited when
        /// this returns. A test ticks this way to stand in for the Dart VM,
        /// which retires the threads its isolates ran on.
        pub fn relic_reactor_tick_on_new_thread(r: *Reactor, wait_us: u32, out: [*]*ExchangeView, max: u32) callconv(.c) TickResult {
            var result: TickResult = .{ .count = 0, .pending = false };
            const thread = std.Thread.spawn(.{}, tickInto, .{ r, wait_us, out, max, &result }) catch
                @panic("relic_native: no thread for relic_reactor_tick_on_new_thread");
            thread.join();
            return result;
        }

        fn tickInto(r: *Reactor, wait_us: u32, out: [*]*ExchangeView, max: u32, result: *TickResult) void {
            result.* = Core.tick(r, wait_us, out, max);
        }

        /// Takes up to `max` addresses of exchanges with an event since the
        /// last call. The same address may appear more than once. The low
        /// bit is set on the last event of a WebSocket or hijacked
        /// connection, whose view Dart must not read. The last events come
        /// first.
        pub fn relic_reactor_events(r: *Reactor, out: [*]usize, max: u32) callconv(.c) u32 {
            return r.events.take(out, max);
        }

        /// The reactor's monotonic clock in microseconds. The state
        /// machine core answers with its loop's last reading, the end of
        /// the last tick's wait, and reads no clock for it.
        pub fn relic_reactor_clock_us(r: *Reactor) callconv(.c) i64 {
            return Core.clockUs(r);
        }

        /// The microseconds the last relic_reactor_tick took from its
        /// start to the end of its last wait. The fiber core measures
        /// only a tick that was given a wait, and answers 0 for another.
        pub fn relic_reactor_tick_us(r: *Reactor) callconv(.c) u32 {
            return Core.tickUs(r);
        }

        /// Arms the waiter, which posts one message to the isolate's port
        /// once the loop has events or the reactor's next deadline is due.
        /// Called when a tick left nothing to do.
        pub fn relic_reactor_wait(r: *Reactor) callconv(.c) void {
            r.shared.waiter.arm(Core.wakeDeadline(r));
        }

        /// Ownership of `head`, `head_cap` bytes from relic_alloc of which
        /// `head_len` are the head, and of `body`, `body_len` bytes from
        /// relic_alloc, passes to native.
        pub fn relic_respond(
            v: *ExchangeView,
            head: [*]u8,
            head_cap: u32,
            head_len: u32,
            body: ?[*]u8,
            body_len: u64,
            close_after: bool,
        ) callconv(.c) void {
            const resp = Core.responseOf(v);
            resp.head = head;
            resp.head_cap = head_cap;
            resp.head_len = head_len;
            resp.body = body;
            resp.body_len = body_len;
            resp.close_after = close_after;
            Core.respond(v);
        }

        /// Answers with the `len` bytes Dart wrote into the view's
        /// `scratch`, head and body back to back.
        pub fn relic_respond_inline(v: *ExchangeView, len: u32, close_after: bool) callconv(.c) void {
            const resp = Core.responseOf(v);
            resp.inline_len = len;
            resp.close_after = close_after;
            Core.respondInline(v);
        }

        /// Like relic_respond, but the body follows through
        /// relic_write_chunk and ends with relic_finish_stream. `chunked`
        /// selects chunked transfer coding on the wire, for a body of
        /// unknown length.
        pub fn relic_respond_stream(
            v: *ExchangeView,
            head: [*]u8,
            head_cap: u32,
            head_len: u32,
            close_after: bool,
            chunked: bool,
        ) callconv(.c) void {
            const resp = Core.responseOf(v);
            resp.head = head;
            resp.head_cap = head_cap;
            resp.head_len = head_len;
            resp.close_after = close_after;
            resp.chunked = chunked;
            Core.respondStream(v);
        }

        /// Hands over one chunk of a streamed response or of what a hijacked
        /// connection writes. Ownership of `data`, `len` bytes from
        /// relic_alloc, passes to native. Returns false when it could not be
        /// taken, in which case `data` still belongs to Dart.
        pub fn relic_write_chunk(v: *ExchangeView, data: [*]u8, len: usize) callconv(.c) bool {
            return Core.writeChunk(v, data, len);
        }

        /// Ends a streamed response. `ok` false drops the connection instead
        /// of finishing the message, for a body stream that failed.
        pub fn relic_finish_stream(v: *ExchangeView, ok: bool) callconv(.c) void {
            Core.finishStream(v, ok);
        }

        /// Takes the next inbound chunk of a streamed request body. Returns 0
        /// when none is queued. `data` and `len` describe the chunk, which
        /// Dart frees with relic_free. A last chunk has `len` 0 and a null
        /// `data`, and `status` is then 1 for a clean end or 2 for a body
        /// that did not arrive whole.
        pub fn relic_read_chunk(v: *ExchangeView, data: *?[*]u8, len: *usize, status: *u8) callconv(.c) u8 {
            const chunk = Core.takeInbound(v) orelse return 0;
            data.* = chunk.ptr;
            len.* = chunk.len;
            status.* = if (!chunk.last) 0 else if (chunk.ok) 1 else 2;
            Core.inboundTaken(v, chunk);
            return 1;
        }

        /// Asks to hear of the peer hanging up while the exchange is with
        /// Dart. An event follows, with `peer_gone` set.
        pub fn relic_watch(v: *ExchangeView) callconv(.c) void {
            Core.watch(v);
        }

        /// Drops the connection without a response, or the connection Dart
        /// took over. A WebSocket still writes the frames Dart queued. Frees
        /// nothing Dart owns.
        pub fn relic_abort(v: *ExchangeView) callconv(.c) void {
            Core.abort(v);
        }

        /// Takes the connection as a raw byte channel. Bytes from the peer
        /// come through relic_read_chunk, bytes to the peer go through
        /// relic_write_chunk, and relic_finish_stream ends the connection
        /// once they are written. Nothing is written by the server itself,
        /// not even a response head.
        pub fn relic_hijack(v: *ExchangeView) callconv(.c) void {
            Core.hijack(v);
        }

        /// Answers with the 101 head Dart encoded, `head_len` bytes from
        /// relic_alloc, ownership of which passes to native, and makes the
        /// connection a WebSocket. The peer's messages come through
        /// relic_ws_read and frames go out through relic_ws_send. A message
        /// over `max_message` bytes closes the connection with 1009.
        ///
        /// `deflate` carries the permessage-deflate terms: bit 0 on, bit 1
        /// server_no_context_takeover, bit 2 client_no_context_takeover. The
        /// window bits, level and threshold follow.
        pub fn relic_ws_upgrade(v: *ExchangeView, head: [*]u8, head_len: u32, max_message: u32, deflate: u8, server_window_bits: u8, client_window_bits: u8, level: u8, threshold: u32) callconv(.c) void {
            const resp = Core.responseOf(v);
            resp.head = head;
            resp.head_cap = head_len;
            resp.head_len = head_len;
            resp.ws_max_message = max_message;
            resp.ws_terms = .{
                .enabled = deflate & 1 != 0,
                .server_no_context_takeover = deflate & 2 != 0,
                .client_no_context_takeover = deflate & 4 != 0,
                .server_window_bits = server_window_bits,
                .client_window_bits = client_window_bits,
                .level = level,
                .threshold = threshold,
            };
            Core.wsUpgrade(v);
        }

        /// Queues a frame for the peer: `opcode` 1 for text, 2 for binary, 9
        /// for a ping, 8 for a close with the code and reason as its payload,
        /// after which nothing else goes out. The payload is a copy of the
        /// `len` bytes at `data`, which stay Dart's. Returns false when
        /// there is no memory for the frame.
        pub fn relic_ws_send(v: *ExchangeView, data: ?[*]const u8, len: usize, opcode: u8) callconv(.c) bool {
            return Core.wsSend(v, data, len, opcode);
        }

        /// Takes what the peer sent. Returns 1 for the next message:
        /// `kind` is a `WsKind`, and `data` is freed with relic_free, or
        /// null for an empty payload. Returns 2 for the messages a read
        /// left in place, which come after every message of the other
        /// kind: `data` and `len` are their records back to back, each
        /// the `WsKind`, the bytes from the record to the payload, and the
        /// payload's length as four little-endian bytes. They are valid
        /// until the next tick and are not freed. Returns 0 when nothing
        /// is queued.
        pub fn relic_ws_read(v: *ExchangeView, data: *?[*]u8, len: *usize, kind: *u8) callconv(.c) u8 {
            if (Core.takeInbound(v)) |chunk| {
                data.* = chunk.ptr;
                len.* = chunk.len;
                kind.* = chunk.kind;
                Core.inboundTaken(v, chunk);
                return 1;
            }
            const batch = Core.takeBatch(v) orelse return 0;
            data.* = batch.ptr;
            len.* = batch.len;
            return 2;
        }

        /// `len` bytes for Dart to fill and hand over, or to free with
        /// relic_free.
        pub fn relic_alloc(len: usize) callconv(.c) ?[*]u8 {
            const bytes = dart_bytes.alloc(u8, len) catch return null;
            return bytes.ptr;
        }

        /// Frees `len` bytes that relic_alloc gave, or that native handed to
        /// Dart as `len` bytes.
        pub fn relic_free(p: [*]u8, len: usize) callconv(.c) void {
            dart_bytes.free(p[0..len]);
        }
    };
}
