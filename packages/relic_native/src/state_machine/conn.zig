//! One connection as an explicit state machine on its reactor's loop.
//!
//! The socket has at most one receive, one send and one other operation
//! in flight. Their completions run on the isolate's thread inside a
//! tick, and move the connection on: a head that is in goes on the
//! reactor's ready list for Dart, an answer Dart gives is applied at the
//! next tick and sent, and a sent response starts the wait for the next
//! request. Nothing here blocks or switches stacks.
//!
//! What goes out waits in a queue of segments, each a few byte runs and a
//! mark that fires once they are written: a chunk of a streamed response
//! tells Dart it is out, the last segment of a response ends it. A body
//! that streams in is decoded out of the read buffer into chunks for Dart,
//! at most `in_credit` ahead of what Dart has taken.
//!
//! A connection Dart takes over carries bytes both ways from then on, with
//! the same queues: what the peer sends goes to Dart in chunks, at most
//! `in_credit` ahead, and what Dart writes goes out in order. A WebSocket
//! reads and unmasks the peer's frames out of the read buffer, assembles
//! its messages and answers its pings, and frames what Dart sends. A
//! message that is one whole frame stays in the read buffer for Dart, and
//! one tick's worth of them reaches Dart with one event. Its end
//! stops the read, writes what Dart queued, and posts the last event,
//! after which Dart never looks at the view again.
//!
//! A connection ends by cancelling what it has in flight and closing the
//! socket through the loop once every completion is back. Dart may still
//! hold the view then, until it answers, so the memory goes only when
//! both are done.

const std = @import("std");
const zio = @import("zio");
const abi = @import("../abi.zig");
const http = @import("../http.zig");
const ws = @import("../ws.zig");
const reactor_mod = @import("reactor.zig");
const tls_mod = @import("tls.zig");

const ev = zio.ev;
const ExchangeView = abi.ExchangeView;
const Response = @import("../exports.zig").Response;
const peerBytes = abi.peerBytes;
const http_date_len = abi.http_date_len;
const Reactor = reactor_mod.Reactor;
const Buffers = reactor_mod.Buffers;
const dart_bytes = @import("../server.zig").dart_bytes;
const body_store_keep = http.body_store_keep;
const in_chunk_size = http.in_chunk_size;
const in_credit = http.in_credit;
const max_discard = http.max_discard;

/// How long a connection waits for input with its buffers before it gives
/// them back, in milliseconds. A busy connection never waits that long.
const rest_after_ms = 1000;

/// How long a lingering close reads and drops what the peer still sends.
const lingering_close_ms = 1000;

/// The byte runs one send takes from the queue at most.
const max_iov = 16;

/// The bytes one run of small WebSocket frames holds at most, see
/// Conn.runFrame.
const ws_run_max = 4096;

/// The bytes a run has room for at least, see Conn.runCapacity.
const ws_run_min = 128;

/// The bytes of the record of a message Dart reads in place, see
/// Conn.wsInPlace.
const ws_record_len = 6;

comptime {
    // runCapacity rounds up to a power of two.
    std.debug.assert(std.math.isPowerOfTwo(ws_run_max) and ws_run_min <= ws_run_max);
}

/// How long the end of a connection Dart took over waits for what Dart
/// queued to go out, in milliseconds.
pub const last_write_wait_ms = 1000;

/// How long a close frame this side sent waits for the peer's, in
/// milliseconds, before the connection ends anyway.
const ws_close_wait_ms = 2000;

/// How long the end of a WebSocket waits for Dart to take the messages
/// still queued for it, the peer's close among them, in milliseconds.
const ws_drain_wait_ms = 1000;

/// One piece of a streamed request body or of a raw connection's input,
/// which Dart takes with relic_read_chunk, or a WebSocket message, which
/// it takes with relic_ws_read. Dart frees `ptr` with relic_free.
pub const Chunk = struct {
    next: ?*Chunk = null,
    ptr: ?[*]u8,
    len: usize,
    /// The last chunk. `ok` false means the body did not arrive whole.
    last: bool = false,
    ok: bool = true,
    /// What a WebSocket message is, a `ws.WsKind`, or 0 for a chunk.
    kind: u8 = 0,
};

/// A piece of what goes out: up to three byte runs, sent in order, and what
/// happens once they are all written.
pub const Seg = struct {
    next: ?*Seg = null,
    parts: [3][]const u8 = .{ &.{}, &.{}, &.{} },
    /// The size line of a chunk, or the head of a WebSocket frame, on the
    /// wire.
    small: [20]u8 = undefined,
    /// Bytes from relic_alloc this segment owns, freed once it is written.
    owned: ?[]u8 = null,
    /// Made with the reactor's allocator, and destroyed once written.
    heap: bool = false,
    mark: Mark = .none,
    /// The opcode of a frame Dart handed over, which is framed as it
    /// moves to what goes out.
    ws_opcode: ws.WsOpcode = .continuation,
    /// A run of WebSocket frames Dart handed over, framed back to back at
    /// the front of `owned`, as far as `parts[0]` goes.
    run: bool = false,

    fn isEmpty(s: *const Seg) bool {
        return s.parts[0].len == 0 and s.parts[1].len == 0 and s.parts[2].len == 0;
    }
};

pub const Mark = enum {
    none,
    /// A chunk of a streamed response is out, which Dart's flow control
    /// counts.
    chunk,
    /// The response is out.
    response_done,
    /// A status this side answered with is out, and a lingering close
    /// follows.
    linger,
    /// What Dart wrote to a raw connection is out, and the connection
    /// ends.
    raw_end,
    /// The close frame of a WebSocket is out.
    ws_close,
};

/// What a WebSocket keeps beyond a plain connection, made with the 101.
/// zlib holds the address of the streams in it, so it stays where it is.
const WebSocket = struct {
    terms: ws.WsDeflate,
    /// A message over this many bytes closes the connection with 1009.
    max_message: u64,
    /// The frame being read once its head is in, the bytes of its
    /// payload still to come, and those in so far.
    frame: ?ws.FrameHead = null,
    frame_left: u64 = 0,
    frame_got: u64 = 0,
    /// The payload of a control frame.
    control: [ws.ws_control_max]u8 = undefined,
    /// The message being assembled, and its opcode while it is not whole.
    /// The bytes are of `dart_bytes`, so Dart frees a message with
    /// relic_free.
    message: std.ArrayListUnmanaged(u8) = .empty,
    message_opcode: ?ws.WsOpcode = null,
    /// The message being assembled is compressed, as its first frame said.
    message_compressed: bool = false,
    /// The streams of permessage-deflate once it was agreed, and what they
    /// inflate and deflate a message into.
    inflater: ?ws.Inflater = null,
    deflater: ?ws.Deflater = null,
    inflated: std.ArrayListUnmanaged(u8) = .empty,
    deflated: std.ArrayListUnmanaged(u8) = .empty,
    /// A close frame is queued, and nothing goes out after it.
    close_queued: bool = false,
    /// This side's close frame is out.
    close_written: bool = false,
    /// The segment and buffer of a run that went out, kept for the next
    /// run while the connection holds its buffers, see Conn.keepRun.
    run_spare: ?*Seg = null,
    /// The messages Dart reads in place, see Conn.wsInPlace: where their
    /// records start in `buffers.read`, and the bytes they span. Nothing
    /// more is read or received until Dart took them.
    batch_at: u32 = 0,
    batch_len: u32 = 0,

    /// Whether a frame Dart hands over with `opcode` and `len` bytes of
    /// payload goes out compressed, as a data message at or over the
    /// threshold does. An empty one never does, since deflate makes it
    /// longer.
    fn compresses(s: *const WebSocket, opcode: ws.WsOpcode, len: usize) bool {
        return s.deflater != null and !opcode.isControl() and len > 0 and len >= s.terms.threshold;
    }

    fn deinit(s: *WebSocket) void {
        s.message.deinit(dart_bytes);
        s.inflated.deinit(dart_bytes);
        s.deflated.deinit(dart_bytes);
        if (s.inflater) |*inflater| inflater.deinit();
        if (s.deflater) |*deflater| deflater.deinit();
    }
};

/// `mask` as it applies to the payload from byte `offset` on.
fn maskFrom(mask: [4]u8, offset: u64) [4]u8 {
    const k: usize = @intCast(offset & 3);
    return .{ mask[k], mask[(k + 1) & 3], mask[(k + 2) & 3], mask[(k + 3) & 3] };
}

pub const Conn = struct {
    /// What Dart sees. Dart's pointer to it names the connection.
    view: ExchangeView = undefined,
    reactor: *Reactor,
    stream: zio.net.Stream,
    /// The connection's place in the reactor's `conns`, which its
    /// deadlines name.
    slot: u32 = 0,
    gen: u32 = 0,
    stage: Stage = .idle,
    buffers: ?*Buffers = null,
    /// What `buffers.read` holds, from `rpos` to `rend`. A head is
    /// scanned from `rpos`.
    rpos: u32 = 0,
    rend: u32 = 0,
    scan: http.HeadScan = .{ .lines = &.{} },
    /// Where the next request starts in `buffers.read` once this one is
    /// answered: past its head and the body bytes that came with it.
    next_pos: u32 = 0,
    /// The view's head is in `buffers.read` until the tick that hands it
    /// to Dart, which copies it, so nothing moves the bytes until then.
    pinned: bool = false,
    /// A receive waits for the pin to go.
    recv_wanted: bool = false,
    /// An inline request body, and how much of it is in.
    body_store: std.ArrayListUnmanaged(u8) = .empty,
    body_got: usize = 0,
    /// The receive in flight is a watch's, which brings the body's next
    /// bytes to `buffers.read` at `rend`, not to the store.
    body_at_rend: bool = false,
    keep_alive: bool = false,

    /// A streamed request body: how it is framed, where its undecoded
    /// bytes start in `buffers.read`, and the chunks for Dart.
    body: Body = .none,
    body_pos: u32 = 0,
    pumping: bool = false,
    /// The response is out, and the unread body is read and dropped so the
    /// connection can carry the next request.
    discarding: bool = false,
    pump_failed: bool = false,
    in_head: ?*Chunk = null,
    in_tail: ?*Chunk = null,
    in_pending: u32 = 0,
    chunk_buf: ?[]u8 = null,
    chunk_fill: usize = 0,

    recv: ev.NetRecv = undefined,
    recv_iov: [1]zio.os.iovec = undefined,
    send: ev.NetSend = undefined,
    send_iov: [max_iov]zio.os.iovec_const = undefined,
    poll: ev.NetPoll = undefined,
    shut: ev.NetShutdown = undefined,
    close_op: ev.NetClose = undefined,
    recv_busy: bool = false,
    /// The receive about to be posted waits on a peer that has likely
    /// sent nothing yet. See postRecvQuiet and recvFlags.
    recv_poll_first: bool = false,
    /// The last read from the socket came back short, so it left nothing
    /// queued. See recvFlags.
    recv_drained: bool = false,
    send_busy: bool = false,
    poll_busy: bool = false,
    shut_busy: bool = false,
    /// What the receive in flight was cancelled for.
    cancel: Cancel = .none,

    /// What goes out, in order.
    out_head: ?*Seg = null,
    out_tail: ?*Seg = null,
    /// The segments of a plain response and of the 100 Continue.
    seg_head: Seg = .{},
    seg_body: Seg = .{},
    seg_end: Seg = .{},
    seg_continue: Seg = .{},

    /// Dart has the view, from the hand-out until its answer is final.
    dart_holds: bool = false,
    /// Counted in the reactor's `active`, from a head to its response.
    counted_active: bool = false,
    answer: Answer = .none,
    resp: Response = .{},
    /// The response streams through relic_write_chunk, with chunked
    /// transfer coding when `resp.chunked`.
    streaming: bool = false,
    /// Chunks Dart handed over since the last tick, and its end of them.
    dart_out_head: ?*Seg = null,
    dart_out_tail: ?*Seg = null,
    dart_finished: bool = false,
    dart_finish_ok: bool = false,
    /// A write of the streamed response failed.
    out_failed: bool = false,
    /// Dart asked to hear of the peer hanging up while it holds the view.
    watch: bool = false,
    watched: bool = false,
    /// What the connection does once its response is out.
    after_send: AfterSend = .next_request,
    /// What Dart took the connection over as, for the rest of its life.
    takeover: Takeover = .none,
    /// Dart dropped the exchange, or the connection it took over.
    aborted: bool = false,
    /// Nothing more is read from the peer of a connection Dart took over.
    peer_done: bool = false,
    /// The end of a raw connection is queued behind what Dart wrote to it.
    raw_end_queued: bool = false,
    /// Dart sent a close frame, or this side queued one. No message
    /// reaches Dart after it, and no ping gets an answer.
    ws_close_sent: bool = false,
    /// What the WebSocket keeps, once its 101 is queued.
    web_socket: ?*WebSocket = null,

    /// The TLS layer of a connection to an HTTPS server, between the
    /// socket and the buffers HTTP reads and writes.
    tls: ?*tls_mod.Session = null,
    /// Listed in the reactor's `tls_ready`.
    tls_next: ?*Conn = null,

    /// Listed in the reactor's `ready` or `dirty`.
    in_ready: bool = false,
    ready_next: ?*Conn = null,
    dirty: bool = false,
    dirty_next: ?*Conn = null,

    /// The receive side's deadline in milliseconds, 0 for none, and what
    /// it bounds.
    rx_at: i64 = 0,
    rx: Rx = .idle,
    /// Inactivity of the send in flight.
    tx_at: i64 = 0,
    /// When an idle connection gives its buffers back.
    aux_at: i64 = 0,
    /// The deadline the reactor's heap holds for the connection, 0 for
    /// none. An earlier one is filed anew, a later one waits for this to
    /// come up.
    scheduled: i64 = 0,
    /// The socket is closed and the connection out of the reactor's live
    /// count.
    socket_gone: bool = false,

    pub const Stage = enum {
        /// Waiting for the first byte of a request, with a receive in
        /// flight, or resting on a poll of the socket without buffers.
        idle,
        /// Running the TLS handshake, from its first byte.
        handshake,
        /// Reading a head.
        head,
        /// Reading an inline body into `body_store`.
        body,
        /// Dart has the request.
        pending,
        /// The response is going out.
        writing,
        /// Reading and dropping the rest of a body Dart did not read.
        discarding,
        /// Reading and dropping what the peer still sends after this side
        /// shut its send side.
        lingering,
        /// Reading and dropping the rest of a body Dart did not read,
        /// before the 101 of its WebSocket goes out.
        upgrading,
        /// Dart took the connection over, and bytes go both ways.
        taken,
        /// A connection Dart took over is ending. Nothing is read, and
        /// what Dart queued goes out, for last_write_wait_ms at most.
        ending,
        /// A WebSocket that ended waits for Dart to take the messages
        /// queued for it, for ws_drain_wait_ms at most.
        draining,
        /// Waiting for what is in flight to come back, then for the close.
        closing,
        /// The socket is closed. The memory waits for Dart to let go.
        closed,
    };

    const Rx = enum { idle, header, body, linger, ws_close, last_write, drain };

    const Cancel = enum {
        none,
        rest,
        deadline,
        close,
        /// The read of a connection Dart took over stopped for its end.
        stop,
    };

    pub const Answer = enum { none, inline_response, full, stream, hijack, upgrade };

    pub const Takeover = enum {
        none,
        /// A raw byte channel, after relic_hijack.
        raw,
        /// A WebSocket, after relic_ws_upgrade.
        web_socket,
    };

    const AfterSend = enum { next_request, close };

    const Body = union(enum) {
        none,
        /// Bytes left of a Content-Length body.
        length: u64,
        chunked: http.ChunkedDecoder,
    };

    /// Takes the new socket into service and waits for its first request,
    /// or the first byte of its handshake.
    pub fn start(c: *Conn, now: i64) void {
        if (!c.takeBuffers()) return c.close();
        if (c.reactor.server.tls != null) {
            const s = c.reactor.gpa.create(tls_mod.Session) catch return c.close();
            s.* = .{};
            c.tls = s;
        }
        c.waitForRequest(now);
    }

    fn takeBuffers(c: *Conn) bool {
        if (c.buffers != null) return true;
        const buffers = c.reactor.takeBuffers() orelse return false;
        c.buffers = buffers;
        c.scan = .{ .lines = &buffers.lines };
        if (c.tls) |s| s.takeBuffers(tls_mod.Buffers.of(buffers));
        return true;
    }

    /// Gives the buffers back. Assumes nothing of a request is in them and
    /// no operation reads into them.
    fn giveBuffers(c: *Conn) void {
        const buffers = c.buffers orelse return;
        c.buffers = null;
        if (c.tls) |s| s.giveBuffers();
        c.reactor.giveBuffers(buffers);
        if (c.web_socket) |s| c.dropSpareRun(s);
    }

    /// Whether the connection waits for a request and has none of one.
    pub fn isIdle(c: *const Conn) bool {
        return c.stage == .idle and c.rpos == c.rend;
    }

    fn waitForRequest(c: *Conn, now: i64) void {
        const options = c.reactor.server.options;
        c.stage = .idle;
        c.scan = .{ .lines = if (c.buffers) |b| &b.lines else &.{} };
        c.setRx(.idle, options.idle_timeout_ms, now);
        c.aux_at = now + rest_after_ms;
        c.schedule();
        if (c.rpos < c.rend) {
            // A pipelined request is in already.
            c.beginHead(now);
            return c.feedHead(now);
        }
        c.readOn();
    }

    /// Receives more of a head at `rend`, unless a receive from a watch
    /// is in flight already, which reads there.
    fn readOn(c: *Conn) void {
        if (c.recv_busy) return;
        c.postRecv();
    }

    fn setRx(c: *Conn, rx: Rx, ms: u32, now: i64) void {
        c.rx = rx;
        c.rx_at = if (ms == 0) 0 else now + ms;
    }

    /// Files the connection's next deadline with the reactor when it is
    /// earlier than the one the heap has. One the heap cannot take is
    /// left for the next call.
    pub fn schedule(c: *Conn) void {
        var next: i64 = 0;
        for ([_]i64{ c.rx_at, c.tx_at, c.aux_at }) |at| {
            if (at != 0 and (next == 0 or at < next)) next = at;
        }
        if (next == 0) return;
        if (c.scheduled != 0 and c.scheduled <= next) return;
        c.reactor.fileDeadline(c, next) catch return;
        c.scheduled = next;
    }

    /// Acts on the deadlines that passed by `now`.
    pub fn expire(c: *Conn, now: i64) void {
        if (c.tx_at != 0 and c.tx_at <= now) {
            c.tx_at = 0;
            // The close_notify of a closing connection took too long.
            if (c.stage == .closing) {
                if (c.send_busy) c.reactor.loop.cancel(&c.send.c);
                return;
            }
            // A peer that takes nothing for the write timeout.
            return c.sendFailed();
        }
        if (c.rx_at != 0 and c.rx_at <= now) {
            c.rx_at = 0;
            if (c.takeover != .none) return c.takenDeadline(now);
            c.aux_at = 0;
            if (c.recv_busy) {
                c.cancel = .deadline;
                c.cancelRecv();
            } else if (c.poll_busy) {
                c.cancel = .deadline;
                c.reactor.loop.cancel(&c.poll.c);
            } else {
                c.close();
            }
            return;
        }
        if (c.aux_at != 0 and c.aux_at <= now) {
            c.aux_at = 0;
            // Quiet for a while: the buffers go back and a poll of the
            // socket waits in place of the receive.
            const waiting = c.stage == .idle or c.stage == .taken;
            if (waiting and c.recv_busy and c.rpos == c.rend and c.cancel == .none) {
                // Part of a record is in, or records go out: again later.
                if (!c.buffersFree()) {
                    c.aux_at = now + rest_after_ms;
                    return;
                }
                c.cancel = .rest;
                c.cancelRecv();
            }
        }
    }

    /// Whether the buffers hold nothing the TLS layer still needs: no
    /// part of a record that came, and none that goes out. Always for
    /// plain HTTP.
    fn buffersFree(c: *const Conn) bool {
        const s = c.tls orelse return true;
        return !c.send_busy and s.buffersEmpty();
    }

    /// Cancels the receive in flight. A deferred one ends at the tick's
    /// run of the deferred receives, which reads `cancel`.
    fn cancelRecv(c: *Conn) void {
        if (c.tls) |s| {
            if (s.deferred) return;
        }
        c.reactor.loop.cancel(&c.recv.c);
    }

    /// Receives into the free end of `buffers.read`, after moving what is
    /// in to the front when there is no room at the end.
    fn postRecv(c: *Conn) void {
        const buffers = c.buffers.?;
        const live = if (c.pumping) c.body_pos else c.rpos;
        if (live == c.rend and !c.pinned) {
            c.rpos = 0;
            c.rend = 0;
            c.body_pos = 0;
            c.next_pos = 0;
        } else if (c.rend == buffers.read.len and live > 0 and !c.pinned) {
            const len = c.rend - live;
            std.mem.copyForwards(u8, buffers.read[0..len], buffers.read[live..c.rend]);
            c.rpos -|= live;
            c.body_pos -|= live;
            c.next_pos -|= live;
            c.rend = len;
        }
        if (c.rend == buffers.read.len) {
            // No room while Dart has yet to copy the head. The tick that
            // hands it over asks for the receive again.
            c.recv_wanted = true;
            return;
        }
        c.postRecvInto(buffers.read[c.rend..]);
    }

    /// postRecv while the peer has likely sent nothing yet, since Dart took
    /// the connection over and has all the peer sent. The receive then
    /// waits for readiness before it tries the socket, see recvFlags.
    fn postRecvQuiet(c: *Conn) void {
        c.recv_poll_first = true;
        defer c.recv_poll_first = false;
        c.postRecv();
    }

    fn postRecvInto(c: *Conn, into: []u8) void {
        std.debug.assert(!c.recv_busy);
        if (c.tls) |s| {
            if (s.phase != .done) return c.tlsRecv(s, into);
        }
        c.recv = .init(c.stream.socket.handle, .fromSlice(into, &c.recv_iov), c.recvFlags());
        c.recv.c.userdata = c;
        c.recv.c.callback = onRecv;
        c.recv_busy = true;
        c.reactor.loop.add(&c.recv.c);
    }

    /// The flags of the receive about to be posted. poll_first skips a
    /// receive bound to fail, and epoll and kqueue allow it only after a
    /// read that left the socket empty (RecvFlags.poll_first). Only a
    /// build for one of the two sets it. io_uring takes the hint as it
    /// stands, in the kernel, where the receive of a full loop finds its
    /// bytes waiting and pays for a poll on top. A GCP c4 guest served
    /// about 4% fewer requests with it. zio's linux backend picks
    /// io_uring at run time, so it sets none either.
    fn recvFlags(c: *const Conn) zio.os.net.RecvFlags {
        switch (zio.ev.backend) {
            .epoll, .kqueue => {},
            else => return .{},
        }
        return .{ .poll_first = c.recv_poll_first and c.recv_drained };
    }

    fn onRecv(_: *ev.Loop, completion: *ev.Completion) void {
        const c: *Conn = @ptrCast(@alignCast(completion.userdata.?));
        const result = c.recv.getResult();
        c.recv_drained = if (result) |n| n < c.recv_iov[0].len else |_| false;
        c.recvDone(result);
        c.settle();
    }

    /// Ends the receive in flight with `result`.
    fn recvDone(c: *Conn, result: ev.NetRecv.Error!usize) void {
        c.received(result, c.endRecv());
    }

    /// Takes the receive out of flight, and what it was cancelled for.
    fn endRecv(c: *Conn) Cancel {
        c.recv_busy = false;
        const cancel = c.cancel;
        c.cancel = .none;
        return cancel;
    }

    /// The receive of a TLS connection: from the records buffered
    /// already, at the reactor's next run of the deferred receives, or
    /// from the socket.
    fn tlsRecv(c: *Conn, s: *tls_mod.Session, into: []u8) void {
        c.recv_busy = true;
        s.into = into;
        if (s.hasInput()) {
            s.deferred = true;
            return c.reactor.deferRecv(c);
        }
        c.postCipherRecv(s);
    }

    /// Receives the socket's next bytes into the TLS layer's input.
    fn postCipherRecv(c: *Conn, s: *tls_mod.Session) void {
        const room = s.inputRoom(tls_mod.Buffers.of(c.buffers.?));
        // A receive into no room reads as the end of the stream.
        std.debug.assert(room.len > 0);
        c.recv = .init(c.stream.socket.handle, .fromSlice(room, &c.recv_iov), c.recvFlags());
        c.recv.c.userdata = c;
        c.recv.c.callback = onTlsRecv;
        c.reactor.loop.add(&c.recv.c);
    }

    fn onTlsRecv(_: *ev.Loop, completion: *ev.Completion) void {
        const c: *Conn = @ptrCast(@alignCast(completion.userdata.?));
        const result = c.recv.getResult();
        c.recv_drained = if (result) |n| n < c.recv_iov[0].len else |_| false;
        c.tlsReceived(result);
        c.settle();
    }

    fn tlsReceived(c: *Conn, result: ev.NetRecv.Error!usize) void {
        const s = c.tls.?;
        if (c.stage == .closing or c.stage == .closed) return c.recvDone(result);
        const n = result catch |err| return c.recvDone(err);
        if (n == 0) {
            // An end inside a record cuts the stream short.
            return c.recvDone(if (s.endsCleanly()) 0 else error.ConnectionResetByPeer);
        }
        s.received(n);
        c.tlsInput(s, n);
    }

    /// Ends a receive the reactor deferred, from what the TLS layer has
    /// buffered. Called by the tick, outside any other callback.
    pub fn runDeferredRecv(c: *Conn) void {
        const s = c.tls.?;
        s.deferred = false;
        if (c.stage == .closing or c.stage == .closed) {
            c.recvDone(error.Canceled);
        } else if (s.phase == .done) {
            // TLS ended while the receive waited, which reads raw now. A
            // deadline that passed meanwhile was the TLS receive's, and
            // the lingering close sets its own.
            _ = c.endRecv();
            c.postRecvInto(s.into);
        } else {
            c.tlsInput(s, 0);
        }
        c.settle();
    }

    /// Moves the TLS layer on with what its input holds, `n` bytes of
    /// which just came.
    fn tlsInput(c: *Conn, s: *tls_mod.Session, n: usize) void {
        switch (s.phase) {
            .first => c.tlsFirstByte(s, c.reactor.loopNow()),
            .handshake => c.tlsHandshake(s, c.reactor.loopNow()),
            .open => c.tlsDeliver(s),
            .done => {
                // A read of a lingering close, which drops what it reads.
                s.dropInput();
                c.recvDone(@min(n, s.into.len));
            },
        }
    }

    /// The first byte is in. The wait for it was idle, and the handshake
    /// is work under the header deadline, as the head that follows it is.
    fn tlsFirstByte(c: *Conn, s: *tls_mod.Session, now: i64) void {
        // A rest that lost to the input has nothing to do.
        if (c.cancel != .none and c.cancel != .rest) return c.recvDone(error.Canceled);
        c.cancel = .none;
        const b = tls_mod.Buffers.of(c.buffers.?);
        c.beginHead(now);
        if (!tls_mod.Session.opensRecord(s.firstByte(b))) {
            // Plain HTTP, or nothing a handshake would answer, gets a
            // plain 400, as Go's server answers it.
            _ = c.endRecv();
            s.phase = .done;
            s.dropInput();
            return c.statusAndClose("400 Bad Request");
        }
        c.stage = .handshake;
        s.beginHandshake(b, c.reactor.server.tls.?, c.reactor.gpa) catch {
            _ = c.endRecv();
            s.phase = .done;
            return c.close();
        };
        c.tlsHandshake(s, now);
    }

    /// Runs the handshake on what came, sends the server's flight, and
    /// receives the client's next one.
    fn tlsHandshake(c: *Conn, s: *tls_mod.Session, now: i64) void {
        if (c.cancel != .none) return c.recvDone(error.Canceled);
        const step = s.handshake(c.send_busy) catch return c.tlsHandshakeFailed(s, now);
        switch (step) {
            .more => c.postCipherRecv(s),
            .send => {
                c.postCipherSend(s, 0, now);
                c.postCipherRecv(s);
            },
            .done => {
                _ = c.endRecv();
                // The handshake was work. The wait for the first request
                // is idle, and the request may be in already.
                c.endRequest();
                if (c.reactor.stop) return c.close();
                c.waitForRequest(now);
            },
        }
    }

    /// The handshake failed. Its alert goes out, then a lingering close,
    /// through which a peer that already sent more still reads the alert.
    /// Without an alert the connection closes.
    fn tlsHandshakeFailed(c: *Conn, s: *tls_mod.Session, now: i64) void {
        _ = c.endRecv();
        if (!s.failHandshake()) return c.close();
        c.rx_at = 0;
        c.aux_at = 0;
        c.stage = .writing;
        // The segment carries its mark alone. The alert is in the TLS
        // layer's output, which a send in flight takes with it.
        c.seg_head = .{ .parts = .{ &.{}, &.{}, &.{} }, .mark = .linger };
        c.pushSeg(&c.seg_head);
        if (!c.send_busy) c.postCipherSend(s, 0, now);
    }

    /// Ends the receive with the cleartext the buffered records hold, or
    /// receives more of a record that is not all in.
    fn tlsDeliver(c: *Conn, s: *tls_mod.Session) void {
        const n = s.read(s.into) catch return c.recvDone(error.ConnectionResetByPeer);
        if (s.rekeyDue()) c.rekey(s);
        if (n > 0 or s.peer_closed) return c.recvDone(n);
        if (c.cancel != .none) return c.recvDone(error.Canceled);
        c.postCipherRecv(s);
    }

    fn received(c: *Conn, result: ev.NetRecv.Error!usize, cancel: Cancel) void {
        if (c.stage == .closing or c.stage == .closed) return;
        const now = c.reactor.loopNow();
        if (c.pumping) {
            const n = result catch |err| {
                if (err == error.Canceled and cancel == .close) return;
                // A read that failed or timed out: the peer is gone as far
                // as the body goes.
                return c.pumpFailed(true);
            };
            if (n == 0) {
                // EOF before the declared length is a truncated body. A
                // chunked one that ends early breaks its framing.
                return c.pumpFailed(c.body == .length);
            }
            c.rend += @intCast(n);
            return c.pumpBody(now);
        }
        if (c.takeover != .none) return c.takenReceived(result, cancel, now);
        const n = result catch |err| {
            if (err != error.Canceled) return c.close();
            return switch (cancel) {
                .rest => c.rest(),
                .deadline => c.timedOut(),
                .none, .close, .stop => c.close(),
            };
        };
        // The deadline passed before the input came, which a receive that
        // completes ahead of its cancel still brings.
        if (cancel == .deadline) return c.timedOut();
        switch (c.stage) {
            // The handshake ends its receives itself, but for the end of
            // the stream.
            .handshake => {
                std.debug.assert(n == 0);
                c.close();
            },
            .idle, .head => {
                if (n == 0) return c.close();
                c.rend += @intCast(n);
                if (c.stage == .idle) c.beginHead(now);
                c.feedHead(now);
            },
            .body => {
                if (n == 0) return c.close();
                if (c.body_at_rend) {
                    c.body_at_rend = false;
                    c.rend += @intCast(n);
                    c.takeBuffered();
                } else {
                    c.body_got += n;
                }
                c.setRx(.body, c.reactor.server.options.body_timeout_ms, now);
                c.schedule();
                c.readBody();
            },
            .pending, .writing => {
                // The watch for the peer hanging up, or a request
                // pipelined behind this one, which waits in the buffer.
                if (n == 0) {
                    if (c.dart_holds) {
                        c.view.peer_gone = 1;
                        c.reactor.postEvent(c);
                    }
                    return;
                }
                c.rend += @intCast(n);
            },
            .lingering => {
                if (n == 0) return c.close();
                c.rpos = 0;
                c.rend = 0;
                c.postRecv();
            },
            .discarding, .upgrading, .taken, .ending, .draining, .closing, .closed => {},
        }
    }

    /// The deadline of the receive side passed.
    fn timedOut(c: *Conn) void {
        switch (c.stage) {
            .head, .body => c.statusAndClose("408 Request Timeout"),
            else => c.close(),
        }
    }

    /// Gives the buffers back and waits on a poll of the socket for the
    /// next request, or the next input of a connection Dart took over.
    fn rest(c: *Conn) void {
        const quiet = (c.stage == .idle or c.stage == .taken) and c.rpos == c.rend;
        if (!quiet) return c.postRecv();
        if (!c.buffersFree()) {
            c.aux_at = c.reactor.loopNow() + rest_after_ms;
            c.schedule();
            return c.postRecv();
        }
        c.giveBuffers();
        c.poll = .init(c.stream.socket.handle, .recv);
        c.poll.c.userdata = c;
        c.poll.c.callback = onPoll;
        c.poll_busy = true;
        c.reactor.loop.add(&c.poll.c);
    }

    fn onPoll(_: *ev.Loop, completion: *ev.Completion) void {
        const c: *Conn = @ptrCast(@alignCast(completion.userdata.?));
        c.poll_busy = false;
        const cancel = c.cancel;
        c.cancel = .none;
        const result = c.poll.getResult();
        c.woken(result, cancel);
        c.settle();
    }

    fn woken(c: *Conn, result: ev.NetPoll.Error!void, cancel: Cancel) void {
        if (c.stage == .closing or c.stage == .closed) return;
        if (c.takeover != .none) return c.takenWoken(result);
        result catch return c.close();
        if (cancel != .none) return c.close();
        if (!c.takeBuffers()) return c.close();
        c.aux_at = c.reactor.loopNow() + rest_after_ms;
        c.schedule();
        c.postRecv();
    }

    fn beginHead(c: *Conn, now: i64) void {
        c.stage = .head;
        c.aux_at = 0;
        c.setRx(.header, c.reactor.server.options.header_timeout_ms, now);
        c.schedule();
        // The request is work from its first byte, which the stats count
        // as active.
        reactor_mod.adjust(&c.reactor.shared.idle, -1);
        reactor_mod.adjust(&c.reactor.shared.active, 1);
        c.counted_active = true;
    }

    fn feedHead(c: *Conn, now: i64) void {
        const buffers = c.buffers.?;
        const bytes = buffers.read[c.rpos..c.rend];
        const found = c.scan.feed(bytes) catch |err| return switch (err) {
            error.TooManyHeaders => c.statusAndClose("431 Request Header Fields Too Large"),
            error.MalformedHead => c.statusAndClose("400 Bad Request"),
        };
        const len = found orelse {
            if (bytes.len == buffers.read.len) return c.statusAndClose("431 Request Header Fields Too Large");
            return c.readOn();
        };
        c.onHead(bytes[0..len], now);
    }

    fn onHead(c: *Conn, head: []const u8, now: i64) void {
        const r = c.reactor;
        const buffers = c.buffers.?;
        const options = r.server.options;
        // A call of its own keeps the header loop's registers and spills
        // out of this frame.
        const parsed = @call(.never_inline, http.parseHead, .{ head, c.scan.lines[0..c.scan.count], null, &buffers.slots }) catch |err| return switch (err) {
            error.TooManyHeaders => c.statusAndClose("431 Request Header Fields Too Large"),
            error.MalformedHead => c.statusAndClose("400 Bad Request"),
        };
        const req = parsed.head;
        const chunked = req.transfer_encoding == .chunked;
        const content_length = req.content_length;
        const declared = chunked or content_length != null;
        // Any method may carry a body, so the declared bytes never stay in
        // the stream to be read as the next head.
        if (declared) {
            if (req.expect) |expect| {
                if (!c.answerExpect(expect, now)) return;
            }
        }
        const stream_body = chunked or (content_length != null and content_length.? > options.max_inline_body);
        c.keep_alive = req.keep_alive;
        const peer = c.stream.socket.address.ip;
        c.view = .{
            .bits = .{
                .method = http.dartMethod(req.method).?,
                .version = if (req.version == .@"HTTP/1.0") 0 else 1,
                .remote_port = peer.getPort(),
                .local_port = r.server.bound_port.load(.acquire),
                .keep_alive = req.keep_alive,
                .body_streamed = stream_body,
                .remote_v6 = peer.getFamily() == .ipv6,
            },
            .remote_addr = peerBytes(peer),
            .head = head.ptr,
            .head_len = @intCast(head.len),
            .target_off = http.off(head, req.target),
            .target_len = @intCast(req.target.len),
            .header_count = parsed.count,
            .headers = &buffers.slots,
            .body = null,
            .body_len = if (stream_body) content_length orelse 0 else 0,
            .scratch = &buffers.write,
            .scratch_cap = buffers.write.len,
        };
        const body_start = c.rpos + @as(u32, @intCast(head.len));
        c.next_pos = body_start;
        if (stream_body) return c.startStreamedBody(chunked, content_length, body_start, now);
        const length = content_length orelse 0;
        if (length == 0) return c.handOut();
        c.startInlineBody(length, body_start, now);
    }

    /// Answers a request's Expect header: 100 Continue for 100-continue,
    /// 417 and a close for anything else, which this returns false for.
    noinline fn answerExpect(c: *Conn, expect: []const u8, now: i64) bool {
        if (!std.ascii.eqlIgnoreCase(expect, "100-continue")) {
            c.statusAndClose("417 Expectation Failed");
            return false;
        }
        c.seg_continue = .{ .parts = .{ "HTTP/1.1 100 Continue\r\n\r\n", &.{}, &.{} } };
        c.pushSeg(&c.seg_continue);
        c.flush(now);
        return true;
    }

    /// Hands out a request whose body streams to Dart as it arrives.
    noinline fn startStreamedBody(c: *Conn, chunked: bool, content_length: ?u64, body_start: u32, now: i64) void {
        if (c.reactor.stop) return c.statusAndClose("503 Service Unavailable");
        c.body = if (chunked) .{ .chunked = .{} } else .{ .length = content_length.? };
        c.body_pos = body_start;
        c.pumping = true;
        c.pump_failed = false;
        c.handOut();
        c.pumpBody(now);
    }

    /// Reads a body of `length` bytes whole before Dart gets the request:
    /// the bytes that came with the head, then the rest straight into the
    /// store.
    noinline fn startInlineBody(c: *Conn, length: u64, body_start: u32, now: i64) void {
        const r = c.reactor;
        const options = r.server.options;
        c.body_store.clearRetainingCapacity();
        _ = c.body_store.addManyAsSlice(r.gpa, @intCast(length)) catch return c.close();
        c.next_pos = body_start;
        c.body_got = 0;
        c.takeBuffered();
        c.stage = .body;
        c.setRx(.body, options.body_timeout_ms, now);
        c.schedule();
        c.readBody();
    }

    /// Copies the bytes `buffers.read` holds from `next_pos` on into the
    /// body store, as far as the body goes, and moves `next_pos` past
    /// them.
    fn takeBuffered(c: *Conn) void {
        const into = c.body_store.items[c.body_got..];
        const have: usize = @min(c.rend - c.next_pos, into.len);
        @memcpy(into[0..have], c.buffers.?.read[c.next_pos..][0..have]);
        c.next_pos += @intCast(have);
        c.body_got += have;
    }

    fn readBody(c: *Conn) void {
        const items = c.body_store.items;
        if (c.body_got < items.len) {
            // The receive of a watch on the request before this one reads
            // on, as it does for a head. See readOn.
            c.body_at_rend = c.recv_busy;
            if (c.recv_busy) return;
            return c.postRecvInto(items[c.body_got..]);
        }
        c.view.body = items.ptr;
        c.view.body_len = items.len;
        c.handOut();
    }

    /// Hands the request to Dart through the reactor's ready list.
    fn handOut(c: *Conn) void {
        const r = c.reactor;
        c.rx_at = 0;
        c.aux_at = 0;
        if (r.stop) return c.statusAndClose("503 Service Unavailable");
        c.stage = .pending;
        c.dart_holds = true;
        c.pinned = true;
        c.watch = false;
        c.watched = false;
        c.answer = .none;
        c.aborted = false;
        c.streaming = false;
        c.resp.chunked = false;
        c.dart_finished = false;
        c.out_failed = false;
        c.in_ready = true;
        r.ready.push(c);
    }

    /// Decodes what is buffered of a streamed body into chunks for Dart,
    /// as far as Dart's credit goes, and receives more when it runs out.
    fn pumpBody(c: *Conn, now: i64) void {
        const buffers = c.buffers.?;
        while (true) {
            if (!c.discarding and c.in_pending >= in_credit) {
                // The body timeout bounds reading, not Dart.
                c.rx_at = 0;
                return;
            }
            if (c.bodyDone()) return c.bodyFinished(now);
            if (c.body_pos == c.rend) return c.postBodyRecv(now);
            var input = buffers.read[c.body_pos..c.rend];
            if (!c.discarding) {
                if (c.chunk_buf == null) {
                    c.chunk_buf = dart_bytes.alloc(u8, in_chunk_size) catch return c.pumpFailed(false);
                    c.chunk_fill = 0;
                }
                // Data goes to the chunk only as far as it has room.
                if (c.inData()) input = input[0..@min(input.len, in_chunk_size - c.chunk_fill)];
            }
            const step: http.ChunkedDecoder.Step = switch (c.body) {
                .none => unreachable,
                .length => |*left| blk: {
                    const n: usize = @intCast(@min(left.*, input.len));
                    left.* -= n;
                    break :blk .{ .consumed = n, .data = n };
                },
                .chunked => |*d| d.step(input, &buffers.lines) catch return c.pumpFailed(false),
            };
            if (step.data != 0 and !c.discarding) {
                @memcpy(c.chunk_buf.?[c.chunk_fill..][0..step.data], input[0..step.data]);
                c.chunk_fill += step.data;
            }
            c.body_pos += @intCast(step.consumed);
            if (!c.discarding and c.chunk_fill == in_chunk_size) c.pushChunk();
            if (step.consumed == 0 and !c.bodyDone()) {
                // The framing needs more than is buffered.
                if (c.body_pos == 0 and c.rend == buffers.read.len) return c.pumpFailed(false);
                return c.postBodyRecv(now);
            }
        }
    }

    fn inData(c: *const Conn) bool {
        return switch (c.body) {
            .none => false,
            .length => true,
            .chunked => |d| d.state == .data,
        };
    }

    fn bodyDone(c: *const Conn) bool {
        return switch (c.body) {
            .none => true,
            .length => |left| left == 0,
            .chunked => |d| d.state == .done,
        };
    }

    /// Receives more of a streamed body under the body timeout, unless
    /// a receive from a watch is in flight already, which reads there.
    fn postBodyRecv(c: *Conn, now: i64) void {
        c.setRx(.body, c.reactor.server.options.body_timeout_ms, now);
        c.schedule();
        if (c.recv_busy) return;
        c.postRecv();
    }

    /// Hands the chunk being filled to Dart.
    fn pushChunk(c: *Conn) void {
        const buf = c.chunk_buf orelse return;
        c.chunk_buf = null;
        const fill = c.chunk_fill;
        c.chunk_fill = 0;
        if (fill == 0) return dart_bytes.free(buf);
        // A chunk's buffer is as long as its data.
        const data = dart_bytes.realloc(buf, fill) catch {
            dart_bytes.free(buf);
            return c.pumpFailed(false);
        };
        c.pushInbound(.{ .ptr = data.ptr, .len = fill });
    }

    fn pushInbound(c: *Conn, chunk: Chunk) void {
        const record = c.reactor.gpa.create(Chunk) catch {
            if (chunk.ptr) |p| dart_bytes.free(p[0..chunk.len]);
            return;
        };
        record.* = chunk;
        record.next = null;
        if (c.in_tail) |t| t.next = record else c.in_head = record;
        c.in_tail = record;
        c.in_pending += 1;
        c.reactor.postEvent(c);
    }

    /// Takes the next inbound chunk for Dart.
    pub fn popInbound(c: *Conn) ?*Chunk {
        const chunk = c.in_head orelse return null;
        c.in_head = chunk.next;
        if (c.in_head == null) c.in_tail = null;
        c.in_pending -= 1;
        return chunk;
    }

    /// Takes the messages a WebSocket left in place for Dart, see
    /// wsInPlace: the bytes of their records, which nothing touches before
    /// the next tick.
    pub fn takeBatch(c: *Conn) ?[]u8 {
        const s = c.web_socket orelse return null;
        if (s.batch_len == 0) return null;
        const batch = c.buffers.?.read[s.batch_at..][0..s.batch_len];
        s.batch_len = 0;
        // The read goes on behind them.
        c.reactor.markDirty(c);
        return batch;
    }

    /// Whether Dart has yet to take something queued for it.
    pub fn inboundQueued(c: *const Conn) bool {
        if (c.in_head != null) return true;
        const s = c.web_socket orelse return false;
        return s.batch_len != 0;
    }

    fn freeInbound(c: *Conn) void {
        while (c.popInbound()) |chunk| {
            if (chunk.ptr) |p| dart_bytes.free(p[0..chunk.len]);
            c.reactor.gpa.destroy(chunk);
        }
        c.in_pending = 0;
        if (c.web_socket) |s| s.batch_len = 0;
        if (c.chunk_buf) |buf| dart_bytes.free(buf);
        c.chunk_buf = null;
        c.chunk_fill = 0;
    }

    /// The body is in. Dart gets what is left and the end, and a response
    /// that is out already lets the connection go on.
    fn bodyFinished(c: *Conn, now: i64) void {
        c.pumping = false;
        c.body = .none;
        c.rx_at = 0;
        c.next_pos = c.body_pos;
        if (c.discarding) {
            c.discarding = false;
            if (c.takeover == .web_socket) {
                c.openWebSocket();
                return c.applyTaken(now);
            }
            return c.afterResponse(now);
        }
        c.pushChunk();
        c.pushInbound(.{ .ptr = null, .len = 0, .last = true, .ok = true });
    }

    /// The body did not arrive whole. Dart hears of it through a failed
    /// last chunk, and of the peer gone when `peer_gone`.
    fn pumpFailed(c: *Conn, peer_gone: bool) void {
        c.pumping = false;
        c.pump_failed = true;
        c.body = .none;
        c.rx_at = 0;
        if (c.discarding) return c.close();
        if (peer_gone) c.view.peer_gone = 1;
        c.endBodyShort();
    }

    /// Drops the chunk being filled and hands Dart a failed last chunk,
    /// which posts the event.
    fn endBodyShort(c: *Conn) void {
        if (c.chunk_buf) |buf| dart_bytes.free(buf);
        c.chunk_buf = null;
        c.chunk_fill = 0;
        c.pushInbound(.{ .ptr = null, .len = 0, .last = true, .ok = false });
    }

    /// Applies what Dart did to the connection since the last tick.
    pub fn applyDart(c: *Conn, now: i64) void {
        const answer = c.answer;
        c.answer = .none;
        // A closed socket waits in the loop for its close to come back,
        // and its descriptor may already be another connection's.
        if (c.socket_gone or c.stage == .closing or c.stage == .closed) return c.applyDartGone(answer);
        switch (answer) {
            .none => {},
            .inline_response => {
                c.dart_holds = false;
                const buffers = c.buffers.?;
                const len = c.resp.inline_len;
                c.stampDate(buffers.write[0..len]);
                c.seg_head = .{ .parts = .{ buffers.write[0..len], &.{}, &.{} }, .mark = .response_done };
                c.startResponse(now);
                c.pushSeg(&c.seg_head);
            },
            .full => {
                c.dart_holds = false;
                c.startResponse(now);
                c.pushResponseHead(.none);
                const body = c.resp.body;
                c.resp.body = null;
                if (body) |p| {
                    const bytes = p[0..@intCast(c.resp.body_len)];
                    c.seg_body = .{ .parts = .{ bytes, &.{}, &.{} }, .owned = bytes, .mark = .response_done };
                    c.pushSeg(&c.seg_body);
                } else {
                    c.seg_head.mark = .response_done;
                }
            },
            .stream => {
                c.startResponse(now);
                c.streaming = true;
                c.pushResponseHead(.none);
            },
            .hijack => c.openRaw(),
            .upgrade => c.upgrade(now),
        }
        if (c.takeover != .none) return c.applyTaken(now);
        if (c.aborted) {
            c.dart_holds = false;
            c.freeResponse();
            c.dropDartOutput();
            return c.close();
        }
        if (c.streaming) c.moveDartOutput();
        if (c.stage == .closing or c.stage == .closed) return;
        c.flush(now);
        if (c.recv_wanted and !c.pinned) {
            c.recv_wanted = false;
            if (!c.pumping and !c.recv_busy) c.postRecv();
        }
        if (c.pumping and !c.recv_busy) c.pumpBody(now);
        if (c.watch and !c.watched) c.startWatch();
    }

    /// Dart answered or wrote to a connection that is gone. What it handed
    /// over is freed, and so is the connection once Dart lets go.
    fn applyDartGone(c: *Conn, answer: Answer) void {
        switch (answer) {
            .none => {},
            // The stream fails at once, as one whose write failed.
            .stream => c.failDartOutput(),
            // Dart holds the view of a connection it takes over until the
            // last event.
            .hijack, .upgrade => c.letGo(),
            else => c.dart_holds = false,
        }
        // A watch Dart asked for after the close hears of it at once.
        if (c.watch and !c.watched and c.takeover == .none) {
            c.watched = true;
            c.reactor.postEvent(c);
        }
        c.freeResponse();
        c.dropDartOutput();
        if (c.takeover == .none and (c.aborted or c.dart_finished)) c.dart_holds = false;
        if (c.socket_gone and !c.dart_holds and !c.in_ready) c.free();
    }

    /// Tells Dart that the response it streams cannot go out, once.
    fn failDartOutput(c: *Conn) void {
        if (c.view.write_failed != 0) return;
        c.view.write_failed = 1;
        c.reactor.postEvent(c);
    }

    /// Posts the last event of a connection Dart took over, after which
    /// Dart never looks at the view again.
    fn letGo(c: *Conn) void {
        if (!c.dart_holds) return;
        c.dart_holds = false;
        c.reactor.postLastEvent(c);
    }

    /// Makes the connection a raw byte channel between the peer and Dart.
    /// What the peer sent after the request is the first of it.
    fn openRaw(c: *Conn) void {
        c.takeover = .raw;
        c.freeResponse();
        if (c.pumping) {
            // Dart hijacks once it read the body, so this stops nothing
            // that Dart still waits for.
            c.pumping = false;
            c.body = .none;
            c.next_pos = c.body_pos;
            if (c.chunk_buf) |buf| dart_bytes.free(buf);
            c.chunk_buf = null;
            c.chunk_fill = 0;
        }
        c.rpos = c.next_pos;
        c.stage = .taken;
    }

    /// Makes the connection the WebSocket Dart upgraded it to. A request
    /// body is no message. One Dart did not read is dropped before the
    /// 101, and the connection closes without the 101 when it cannot be.
    fn upgrade(c: *Conn, now: i64) void {
        c.takeover = .web_socket;
        c.freeInbound();
        if (c.pump_failed) return c.close();
        if (c.pumping) {
            if (c.body == .length and c.body.length <= max_discard) {
                c.discarding = true;
                c.stage = .upgrading;
                if (!c.recv_busy) c.pumpBody(now);
                return;
            }
            c.pumping = false;
            c.body = .none;
            return c.close();
        }
        c.openWebSocket();
    }

    /// Queues the 101 Dart handed over, and makes the frames that follow
    /// the request the next input.
    fn openWebSocket(c: *Conn) void {
        const s = c.reactor.gpa.create(WebSocket) catch return c.close();
        s.* = .{ .terms = c.resp.ws_terms, .max_message = c.resp.ws_max_message };
        c.web_socket = s;
        c.rpos = c.next_pos;
        c.stage = .taken;
        if (c.resp.head) |p| {
            c.resp.head = null;
            c.seg_head = .{ .parts = .{ p[0..c.resp.head_len], &.{}, &.{} }, .owned = p[0..c.resp.head_cap] };
            c.pushSeg(&c.seg_head);
        }
        if (!s.terms.enabled) return;
        s.inflater = .{ .strm = undefined };
        s.inflater.?.init(s.terms) catch {
            s.inflater = null;
            return c.wsFail(c.reactor.loopNow(), 1011, "Out of memory");
        };
        s.deflater = .{ .strm = undefined };
        s.deflater.?.init(s.terms) catch {
            s.deflater = null;
            return c.wsFail(c.reactor.loopNow(), 1011, "Out of memory");
        };
    }

    /// Applies what Dart did to a connection it took over: what it wrote
    /// goes out, an abort ends the connection, and the credit Dart gave
    /// back lets the read go on.
    fn applyTaken(c: *Conn, now: i64) void {
        switch (c.stage) {
            // Dart's frames wait for the 101, which waits for the body.
            .upgrading => if (c.aborted) c.close(),
            .taken => {
                if (c.aborted) return c.endTaken(now);
                c.moveTakenOutput(now);
                if (c.stage != .taken) return;
                c.flush(now);
                if (c.stage == .taken and !c.recv_busy and !c.poll_busy) c.takenFeed(now);
            },
            .ending => {
                if (c.aborted and c.takeover == .raw) {
                    c.dropDartOutput();
                    return c.close();
                }
                if (c.view.write_failed == 0) c.moveTakenOutput(now) else c.dropDartOutput();
                c.flush(now);
                c.endIfWritten(now);
            },
            .draining => {
                c.dropDartOutput();
                if (c.aborted or !c.inboundQueued()) c.close();
            },
            else => c.dropDartOutput(),
        }
    }

    /// Moves what Dart wrote since the last tick to what goes out.
    fn moveTakenOutput(c: *Conn, now: i64) void {
        switch (c.takeover) {
            .none => {},
            .raw => c.moveRawOutput(now),
            .web_socket => c.moveWsOutput(now),
        }
    }

    /// Moves the bytes Dart wrote to a raw connection to what goes out,
    /// and once Dart closed its sink, the end of the connection behind
    /// them.
    fn moveRawOutput(c: *Conn, now: i64) void {
        while (c.popDartSeg()) |s| {
            if (c.view.write_failed != 0 or c.raw_end_queued) {
                c.releaseSeg(s);
            } else {
                c.pushSeg(s);
            }
        }
        if (!c.dart_finished or c.raw_end_queued) return;
        // Nothing goes out after a failed write.
        if (c.view.write_failed != 0) return c.endTaken(now);
        c.raw_end_queued = true;
        c.seg_end = .{ .mark = .raw_end };
        c.pushSeg(&c.seg_end);
    }

    /// Hands Dart what the peer sent, as far as its credit goes, and
    /// receives more once it has all of it.
    fn takenFeed(c: *Conn, now: i64) void {
        switch (c.takeover) {
            .none => {},
            .raw => c.rawFeed(now),
            .web_socket => c.wsFeed(now),
        }
    }

    /// Hands what `buffers.read` holds of a raw connection to Dart, a
    /// chunk at a time while it has credit.
    fn rawFeed(c: *Conn, now: i64) void {
        if (c.peer_done) return;
        const buffers = c.buffers orelse return;
        while (c.rpos < c.rend) {
            if (c.in_pending >= in_credit) return;
            const n = @min(c.rend - c.rpos, in_chunk_size);
            const data = dart_bytes.dupe(u8, buffers.read[c.rpos..][0..n]) catch return c.takenReadEnded(now, false);
            c.rpos += n;
            c.pushInbound(.{ .ptr = data.ptr, .len = n });
        }
        c.takenRecv(now);
    }

    /// Reads the frames `buffers.read` holds, while Dart has credit at the
    /// start of each, and receives more once they are read. A message
    /// that is one whole frame stays in place for Dart, see wsInPlace.
    /// What comes behind such messages waits until Dart took them.
    fn wsFeed(c: *Conn, now: i64) void {
        const s = c.web_socket.?;
        if (s.batch_len != 0) return;
        while (c.stage == .taken and !c.peer_done) {
            const buffers = c.buffers orelse return;
            if (s.frame == null) {
                if (c.in_pending >= in_credit) return;
                var rd: std.Io.Reader = .fixed(buffers.read[c.rpos..c.rend]);
                const result = ws.readFrameHead(&rd, s.message_opcode != null, s.max_message, s.terms.enabled) catch {
                    // The head is not all in.
                    if (s.batch_len == 0) c.takenRecv(now);
                    return;
                };
                const head = switch (result) {
                    .violation => |v| {
                        if (s.batch_len == 0) c.wsFail(now, v.code, v.reason);
                        return;
                    },
                    .head => |head| head,
                };
                if (c.wsInPlace(s, buffers, head, rd.seek)) continue;
                if (s.batch_len != 0) return;
                c.rpos += @intCast(rd.seek);
                if (!c.wsFrameStart(now, s, head)) return;
            }
            const head = s.frame.?;
            if (s.frame_left > 0) {
                if (c.rpos == c.rend) return c.takenRecv(now);
                const n: u32 = @intCast(@min(s.frame_left, c.rend - c.rpos));
                const into = if (head.opcode.isControl())
                    s.control[@intCast(s.frame_got)..][0..n]
                else
                    s.message.unusedCapacitySlice()[0..n];
                @memcpy(into, buffers.read[c.rpos..][0..n]);
                ws.unmask(into, maskFrom(head.mask, s.frame_got));
                if (!head.opcode.isControl()) s.message.items.len += n;
                c.rpos += n;
                s.frame_got += n;
                s.frame_left -= n;
                if (s.frame_left > 0) continue;
            }
            s.frame = null;
            c.wsFrameEnd(now, s, head);
        }
    }

    /// Leaves the message at `rpos` in `buffers.read` for Dart to read
    /// where it is, when it is one uncompressed frame that is in whole,
    /// `head_len` bytes of head and the payload. The payload is unmasked
    /// in place, and a record goes over the head: the `ws.WsKind`, the
    /// bytes from the record to the payload, and the payload's length as
    /// four little-endian bytes. The records of one read lie back to
    /// back, the first posts the event, and Dart takes them all with one
    /// relic_ws_read. False for any other frame, which is left as it
    /// came.
    fn wsInPlace(c: *Conn, s: *WebSocket, buffers: *Buffers, head: ws.FrameHead, head_len: usize) bool {
        if (head.opcode != .text and head.opcode != .binary) return false;
        // Dart gets nothing after this side's close.
        if (!head.fin or head.rsv1 or c.ws_close_sent) return false;
        const frame = buffers.read[c.rpos..c.rend];
        if (head.len > frame.len - head_len) return false;
        const payload = frame[head_len..][0..@intCast(head.len)];
        ws.unmask(payload, head.mask);
        if (head.opcode == .text and !std.unicode.utf8ValidateSlice(payload)) {
            // Masked again for wsMessage, which fails it once Dart took
            // the messages before it.
            ws.unmask(payload, head.mask);
            return false;
        }
        // A client's frame carries a mask, so its head has room.
        std.debug.assert(head_len >= ws_record_len);
        const kind: ws.WsKind = if (head.opcode == .text) .text else .binary;
        frame[0] = @backingInt(kind);
        frame[1] = @intCast(head_len);
        std.mem.writeInt(u32, frame[2..ws_record_len], @intCast(payload.len), .little);
        if (s.batch_len == 0) {
            s.batch_at = c.rpos;
            c.reactor.postEvent(c);
        }
        const size: u32 = @intCast(head_len + payload.len);
        s.batch_len += size;
        c.rpos += size;
        return true;
    }

    /// Takes in the head of a frame, with room in the message for its
    /// payload. False when the frame ended the read.
    fn wsFrameStart(c: *Conn, now: i64, s: *WebSocket, head: ws.FrameHead) bool {
        if (!head.opcode.isControl()) {
            if (s.message.items.len + head.len > s.max_message) {
                c.wsFail(now, 1009, "Message too big");
                return false;
            }
            s.message.ensureUnusedCapacity(dart_bytes, @intCast(head.len)) catch {
                c.wsFail(now, 1011, "Out of memory");
                return false;
            };
            if (s.message_opcode == null) {
                s.message_opcode = head.opcode;
                s.message_compressed = head.rsv1;
            }
        }
        s.frame = head;
        s.frame_left = head.len;
        s.frame_got = 0;
        return true;
    }

    /// Acts on a frame that is in whole: a ping gets its pong, a pong is
    /// counted, a close ends the read, and the last frame of a message
    /// hands the message to Dart.
    fn wsFrameEnd(c: *Conn, now: i64, s: *WebSocket, head: ws.FrameHead) void {
        const len: usize = @intCast(head.len);
        switch (head.opcode) {
            .ping => if (!c.ws_close_sent) c.queueControl(now, .pong, s.control[0..len]),
            .pong => c.view.ws_pongs +%= 1,
            .close => c.wsPeerClose(now, s.control[0..len]),
            else => if (head.fin) c.wsMessage(now, s),
        }
    }

    /// The last frame of a message is in. Dart gets the message, inflated
    /// when it came compressed and checked when it is text, unless this
    /// side's close went first.
    fn wsMessage(c: *Conn, now: i64, s: *WebSocket) void {
        const opcode = s.message_opcode.?;
        s.message_opcode = null;
        var whole = &s.message;
        if (s.message_compressed) {
            s.message.appendSlice(dart_bytes, &ws.deflate_tail) catch return c.wsFail(now, 1011, "Out of memory");
            s.inflater.?.decompress(dart_bytes, s.message.items, &s.inflated, s.max_message) catch |err| return switch (err) {
                error.TooBig => c.wsFail(now, 1009, "Message too big"),
                error.Corrupt => c.wsFail(now, 1007, "Invalid compressed data"),
                error.OutOfMemory => c.wsFail(now, 1011, "Out of memory"),
            };
            if (s.terms.client_no_context_takeover) s.inflater.?.reset();
            s.message.clearRetainingCapacity();
            whole = &s.inflated;
        }
        if (opcode == .text and !std.unicode.utf8ValidateSlice(whole.items)) return c.wsFail(now, 1007, "Text is not valid UTF-8");
        if (c.ws_close_sent) return whole.clearRetainingCapacity();
        const kind: ws.WsKind = if (opcode == .text) .text else .binary;
        if (whole.items.len == 0) return c.pushMessage(kind, null, 0);
        const owned = whole.toOwnedSlice(dart_bytes) catch return c.wsFail(now, 1011, "Out of memory");
        c.pushMessage(kind, owned.ptr, owned.len);
    }

    /// The peer's close frame. A code is two bytes and one the peer may
    /// send, and a reason is UTF-8. The peer gets its code back and Dart
    /// gets the code and the reason, unless this side's close went first.
    fn wsPeerClose(c: *Conn, now: i64, payload: []const u8) void {
        if (payload.len == 1) return c.wsFail(now, 1002, "A close code is two bytes");
        if (payload.len >= 2) {
            const code = std.mem.readInt(u16, payload[0..2], .big);
            if (!ws.isValidCloseCode(code)) {
                var buf: [32]u8 = undefined;
                const reason: []const u8 = std.fmt.bufPrint(&buf, "Close code {d}", .{code}) catch "Close code";
                return c.wsFail(now, 1002, reason);
            }
            if (!std.unicode.utf8ValidateSlice(payload[2..])) return c.wsFail(now, 1007, "Close reason is not valid UTF-8");
        }
        if (!c.ws_close_sent) {
            c.ws_close_sent = true;
            c.queueControl(now, .close, payload[0..@min(payload.len, 2)]);
            c.pushMessageCopy(.close, payload);
        }
        c.wsPeerDone(now);
    }

    /// Answers a frame the peer should not have sent with a close frame
    /// carrying `code`, tells Dart, and stops reading. It does not wait
    /// for the peer's answer.
    fn wsFail(c: *Conn, now: i64, code: u16, reason: []const u8) void {
        if (!c.ws_close_sent) {
            c.ws_close_sent = true;
            var payload: [ws.ws_control_max]u8 = undefined;
            std.mem.writeInt(u16, payload[0..2], code, .big);
            const n = @min(reason.len, ws.ws_control_max - 2);
            @memcpy(payload[2 .. 2 + n], reason[0..n]);
            c.queueControl(now, .close, payload[0 .. 2 + n]);
            c.pushMessageCopy(.failed, payload[0 .. 2 + n]);
        }
        c.wsPeerDone(now);
    }

    /// The peer has nothing more to say, and nothing more is read. The
    /// connection ends once this side's close is out.
    fn wsPeerDone(c: *Conn, now: i64) void {
        c.peer_done = true;
        c.aux_at = 0;
        if (c.web_socket.?.close_written) c.endTaken(now);
    }

    /// This side's close frame is out. The connection ends once the peer
    /// has nothing more to say, or ws_close_wait_ms from now.
    fn wsCloseWritten(c: *Conn, now: i64) void {
        const s = c.web_socket orelse return;
        s.close_written = true;
        if (c.stage != .taken) return;
        if (c.peer_done) return c.endTaken(now);
        c.rx = .ws_close;
        c.rx_at = now + ws_close_wait_ms;
        c.schedule();
    }

    /// Hands Dart a message it frees with relic_free, or an empty one.
    fn pushMessage(c: *Conn, kind: ws.WsKind, ptr: ?[*]u8, len: usize) void {
        c.pushInbound(.{ .ptr = ptr, .len = len, .kind = @backingInt(kind) });
    }

    fn pushMessageCopy(c: *Conn, kind: ws.WsKind, payload: []const u8) void {
        if (payload.len == 0) return c.pushMessage(kind, null, 0);
        const data = dart_bytes.dupe(u8, payload) catch return;
        c.pushMessage(kind, data.ptr, data.len);
    }

    /// Moves what Dart handed over to what goes out, a run as it is and
    /// any other frame framed. Nothing goes after a close frame.
    fn moveWsOutput(c: *Conn, now: i64) void {
        const s = c.web_socket orelse return;
        while (c.popDartSeg()) |seg| {
            if (s.close_queued or c.view.write_failed != 0) {
                c.releaseSeg(seg);
                continue;
            }
            if (!seg.run) frameDartSeg(s, seg) catch {
                c.releaseSeg(seg);
                return c.takenWriteFailed(now);
            };
            c.pushSeg(seg);
        }
    }

    /// Frames a message Dart handed over in place. The head goes in
    /// `small`, and the payload is compressed first when the message
    /// `compresses`.
    fn frameDartSeg(s: *WebSocket, seg: *Seg) error{ OutOfMemory, ZlibFailed }!void {
        const opcode = seg.ws_opcode;
        var payload: []const u8 = seg.owned orelse &.{};
        var rsv1 = false;
        if (s.compresses(opcode, payload.len)) {
            const deflater = &s.deflater.?;
            try deflater.compress(dart_bytes, payload, &s.deflated);
            if (s.terms.server_no_context_takeover) deflater.reset();
            const compressed = try s.deflated.toOwnedSlice(dart_bytes);
            dart_bytes.free(seg.owned.?);
            seg.owned = compressed;
            payload = compressed;
            rsv1 = true;
        }
        seg.parts = .{ ws.frameHead(seg.small[0..10], opcode, payload.len, rsv1), payload, &.{} };
        if (opcode == .close) {
            seg.mark = .ws_close;
            s.close_queued = true;
        }
    }

    /// Queues a control frame this side makes, behind the frames Dart
    /// handed over so far. Nothing goes after a close frame.
    fn queueControl(c: *Conn, now: i64, opcode: ws.WsOpcode, payload: []const u8) void {
        const s = c.web_socket.?;
        c.moveWsOutput(now);
        if (c.stage != .taken or s.close_queued or c.view.write_failed != 0) return;
        const seg = c.reactor.gpa.create(Seg) catch return;
        const bytes = dart_bytes.dupe(u8, payload) catch {
            c.reactor.gpa.destroy(seg);
            return;
        };
        seg.* = .{ .owned = bytes, .heap = true };
        seg.parts = .{ ws.frameHead(seg.small[0..10], opcode, payload.len, false), bytes, &.{} };
        if (opcode == .close) {
            seg.mark = .ws_close;
            s.close_queued = true;
        }
        c.pushSeg(seg);
        c.flush(now);
    }

    /// Receives more of what the peer of a connection Dart took over
    /// sends. One with nothing buffered waits for readiness before it
    /// tries the socket, see postRecvQuiet, and gives its buffers back
    /// after rest_after_ms.
    fn takenRecv(c: *Conn, now: i64) void {
        if (c.recv_busy or c.poll_busy) return;
        // The rest of what is buffered is on its way.
        if (c.rpos != c.rend) return c.postRecv();
        c.aux_at = now + rest_after_ms;
        c.schedule();
        c.postRecvQuiet();
    }

    /// A receive of a connection Dart took over came back.
    fn takenReceived(c: *Conn, result: ev.NetRecv.Error!usize, cancel: Cancel, now: i64) void {
        // Reading stopped for the end.
        if (c.stage != .taken) return;
        const n = result catch |err| {
            if (err == error.Canceled and cancel == .rest) return c.rest();
            return c.takenReadEnded(now, false);
        };
        if (n == 0) return c.takenReadEnded(now, true);
        c.rend += @intCast(n);
        c.takenFeed(now);
    }

    /// The poll of a connection Dart took over came back: input is there,
    /// and the buffers come back for it.
    fn takenWoken(c: *Conn, result: ev.NetPoll.Error!void) void {
        // Reading stopped for the end.
        if (c.stage != .taken) return;
        const now = c.reactor.loopNow();
        result catch return c.takenReadEnded(now, false);
        if (!c.takeBuffers()) return c.close();
        c.takenFeed(now);
    }

    /// The peer hung up, `eof`, or a read failed. Nothing more is read.
    /// A WebSocket ends. Dart gets the end of a raw connection's stream,
    /// and the connection stays for what Dart still writes.
    fn takenReadEnded(c: *Conn, now: i64, eof: bool) void {
        c.peer_done = true;
        c.aux_at = 0;
        if (c.takeover == .web_socket) {
            // No close frame came. Dart hears 1006, unless this side's
            // close was on its way.
            if (!c.ws_close_sent) c.pushMessage(.dropped, null, 0);
            return c.endTaken(now);
        }
        c.pushInbound(.{ .ptr = null, .len = 0, .last = true, .ok = eof });
        if (!c.recv_busy and c.rpos == c.rend and c.buffersFree()) c.giveBuffers();
    }

    /// A deadline of a connection Dart took over passed.
    fn takenDeadline(c: *Conn, now: i64) void {
        switch (c.rx) {
            // The peer never answered this side's close.
            .ws_close => c.endTaken(now),
            .last_write => c.endWritten(now),
            else => c.close(),
        }
    }

    /// A write to a connection Dart took over failed, or stalled past the
    /// write timeout, and nothing more goes out. A WebSocket ends, and
    /// Dart hears of it at the last event. A raw connection tells Dart,
    /// and ends once Dart closes its sink or aborts.
    fn takenWriteFailed(c: *Conn, now: i64) void {
        c.tx_at = 0;
        if (c.view.write_failed == 0) {
            c.view.write_failed = 1;
            if (c.takeover == .raw) c.reactor.postEvent(c);
        }
        // The queue goes once the send in flight is back.
        if (c.send_busy) return c.reactor.loop.cancel(&c.send.c);
        c.dropQueue();
        c.dropDartOutput();
        switch (c.stage) {
            .taken => if (c.takeover == .web_socket or c.dart_finished) c.endTaken(now),
            .ending => c.endWritten(now),
            .upgrading => c.close(),
            else => {},
        }
    }

    /// Ends a connection Dart took over. Reading stops, and what Dart
    /// queued goes out, unless a write failed or Dart dropped a raw
    /// connection, for last_write_wait_ms at most. Then it closes.
    fn endTaken(c: *Conn, now: i64) void {
        if (c.stage != .taken) return;
        c.stage = .ending;
        c.aux_at = 0;
        c.stopReading();
        if (c.takeover == .raw and c.aborted) {
            c.dropDartOutput();
            return c.close();
        }
        if (c.view.write_failed == 0) c.moveTakenOutput(now) else c.dropDartOutput();
        c.rx = .last_write;
        c.rx_at = now + last_write_wait_ms;
        c.schedule();
        c.flush(now);
        c.endIfWritten(now);
    }

    /// Moves an ending connection on once what Dart queued is out.
    fn endIfWritten(c: *Conn, now: i64) void {
        if (c.stage != .ending or c.send_busy or c.out_head != null) return;
        c.endWritten(now);
    }

    /// What Dart queued is out, or the wait for it is over. Dart takes
    /// what a WebSocket queued for it at its next tick, the peer's close
    /// among it, unless it let go already or no tick comes.
    fn endWritten(c: *Conn, now: i64) void {
        c.rx_at = 0;
        if (c.takeover == .web_socket and !c.aborted and !c.reactor.destroying and c.inboundQueued()) {
            c.stage = .draining;
            c.rx = .drain;
            c.rx_at = now + ws_drain_wait_ms;
            return c.schedule();
        }
        c.close();
    }

    /// Stops reading the peer. What is in flight is cancelled, and its
    /// completion does nothing.
    fn stopReading(c: *Conn) void {
        if (c.recv_busy) {
            c.cancel = .stop;
            c.cancelRecv();
        }
        if (c.poll_busy) {
            c.cancel = .stop;
            c.reactor.loop.cancel(&c.poll.c);
        }
    }

    /// Ends the connection as the reactor is destroyed. One Dart took
    /// over writes what it queued first, and the others close at once.
    pub fn takeDown(c: *Conn, now: i64) void {
        switch (c.stage) {
            .taken => c.endTaken(now),
            .ending => {},
            else => c.close(),
        }
    }

    fn startResponse(c: *Conn, now: i64) void {
        _ = now;
        c.stage = .writing;
        c.after_send = if (!c.keep_alive or c.resp.close_after or c.reactor.stop) .close else .next_request;
    }

    /// Queues the head Dart handed over, its Date stamped, as the first
    /// segment of the response.
    fn pushResponseHead(c: *Conn, mark: Mark) void {
        const p = c.resp.head orelse return;
        c.resp.head = null;
        const owned = p[0..c.resp.head_cap];
        const head = p[0..c.resp.head_len];
        c.stampDate(head);
        c.seg_head = .{ .parts = .{ head, &.{}, &.{} }, .owned = owned, .mark = mark };
        c.pushSeg(&c.seg_head);
    }

    /// Moves the chunks Dart handed over to what goes out, and the end of
    /// the response once Dart finished it.
    fn moveDartOutput(c: *Conn) void {
        while (c.popDartSeg()) |s| {
            if (c.out_failed) {
                c.releaseSeg(s);
            } else {
                c.pushSeg(s);
            }
        }
        if (!c.dart_finished) return;
        c.dart_finished = false;
        c.dart_holds = false;
        c.streaming = false;
        if (!c.dart_finish_ok or c.out_failed) return c.close();
        c.seg_end = .{
            .parts = .{ if (c.resp.chunked) "0\r\n\r\n" else &.{}, &.{}, &.{} },
            .mark = .response_done,
        };
        c.pushSeg(&c.seg_end);
    }

    /// A chunk Dart hands over for its streamed response. False when it
    /// could not be taken, and `data` stays Dart's.
    pub fn dartChunk(c: *Conn, data: [*]u8, len: usize) bool {
        const s = c.reactor.gpa.create(Seg) catch return false;
        const bytes = data[0..len];
        s.* = .{ .owned = bytes, .heap = true, .mark = .chunk };
        if (c.resp.chunked) {
            const line = std.fmt.bufPrint(&s.small, "{x}\r\n", .{len}) catch unreachable;
            s.parts = .{ line, bytes, "\r\n" };
        } else {
            s.parts = .{ bytes, &.{}, &.{} };
        }
        c.pushDartSeg(s);
        c.reactor.markDirty(c);
        return true;
    }

    /// A frame Dart hands over for its WebSocket, `opcode` a
    /// `ws.WsOpcode`, with a copy of the `len` bytes at `data` as its
    /// payload. A small one is framed into a run, see runFrame. False
    /// when there is no memory for it.
    pub fn dartFrame(c: *Conn, data: ?[*]const u8, len: usize, opcode: u8) bool {
        const payload: []const u8 = if (data) |p| p[0..len] else &.{};
        const op: ws.WsOpcode = @fromBackingInt(@as(u4, @truncate(opcode)));
        if (!c.runFrame(op, payload)) {
            const s = c.reactor.gpa.create(Seg) catch return false;
            const owned: ?[]u8 = if (payload.len == 0) null else dart_bytes.dupe(u8, payload) catch {
                c.reactor.gpa.destroy(s);
                return false;
            };
            s.* = .{ .owned = owned, .heap = true, .ws_opcode = op };
            c.pushDartSeg(s);
        }
        if (op == .close) c.ws_close_sent = true;
        c.reactor.markDirty(c);
        return true;
    }

    /// Frames a small frame Dart hands over behind the frames of the run
    /// at the tail of what it handed over since the last tick, see
    /// runRoom. False when the frame goes on its own: its WebSocket is
    /// not made yet, it is a close frame or a message that goes out
    /// compressed, it is over ws_run_max bytes framed, or there is no
    /// memory for the run.
    fn runFrame(c: *Conn, opcode: ws.WsOpcode, payload: []const u8) bool {
        const s = c.web_socket orelse return false;
        if (opcode == .close or s.compresses(opcode, payload.len)) return false;
        var small: [10]u8 = undefined;
        const head = ws.frameHead(&small, opcode, payload.len, false);
        if (payload.len > ws_run_max - head.len) return false;
        const room = c.runRoom(s, head.len + payload.len) orelse return false;
        @memcpy(room[0..head.len], head);
        @memcpy(room[head.len..], payload);
        return true;
    }

    /// Room for `n` more bytes in the run openRun gives, which grows for
    /// them. Null when there is no memory.
    fn runRoom(c: *Conn, s: *WebSocket, n: usize) ?[]u8 {
        std.debug.assert(n <= ws_run_max);
        const seg = c.openRun(s, n) orelse return null;
        const filled = seg.parts[0].len;
        var buf = seg.owned.?;
        if (filled + n > buf.len) {
            buf = dart_bytes.realloc(buf, runCapacity(filled + n)) catch return null;
            seg.owned = buf;
        }
        seg.parts[0] = buf[0 .. filled + n];
        return buf[filled..][0..n];
    }

    /// The run at the tail of what Dart handed over since the last tick,
    /// while `n` more bytes keep it within ws_run_max. Else a new, empty
    /// run there: the WebSocket's spare, see keepRun, or one made for the
    /// `n` bytes. Null when there is no memory.
    fn openRun(c: *Conn, s: *WebSocket, n: usize) ?*Seg {
        if (c.dart_out_tail) |seg| {
            if (seg.run and n <= ws_run_max - seg.parts[0].len) return seg;
        }
        const seg = s.run_spare orelse made: {
            const seg = c.reactor.gpa.create(Seg) catch return null;
            const buf = dart_bytes.alloc(u8, runCapacity(n)) catch {
                c.reactor.gpa.destroy(seg);
                return null;
            };
            seg.* = .{ .owned = buf, .heap = true, .run = true };
            break :made seg;
        };
        s.run_spare = null;
        seg.parts = .{ seg.owned.?[0..0], &.{}, &.{} };
        c.pushDartSeg(seg);
        return seg;
    }

    /// Keeps the segment of a run that went out, and its buffer, for the
    /// WebSocket's next run. One is kept, and only while the connection
    /// holds its buffers: giveBuffers frees it. False when `seg` is not
    /// kept.
    fn keepRun(c: *Conn, seg: *Seg) bool {
        if (!seg.run or c.stage != .taken or c.buffers == null) return false;
        const s = c.web_socket.?;
        if (s.run_spare != null) return false;
        s.run_spare = seg;
        return true;
    }

    fn dropSpareRun(c: *Conn, s: *WebSocket) void {
        const seg = s.run_spare orelse return;
        s.run_spare = null;
        dart_bytes.free(seg.owned.?);
        c.reactor.gpa.destroy(seg);
    }

    /// The bytes a run that holds `need` is made with, or grows to.
    fn runCapacity(need: usize) usize {
        return @max(ws_run_min, std.math.ceilPowerOfTwoAssert(usize, need));
    }

    /// Queues `s` behind what Dart handed over since the last tick.
    fn pushDartSeg(c: *Conn, s: *Seg) void {
        s.next = null;
        if (c.dart_out_tail) |t| t.next = s else c.dart_out_head = s;
        c.dart_out_tail = s;
    }

    /// Takes the first of what Dart handed over since the last tick.
    fn popDartSeg(c: *Conn) ?*Seg {
        const s = c.dart_out_head orelse return null;
        c.dart_out_head = s.next;
        if (c.dart_out_head == null) c.dart_out_tail = null;
        return s;
    }

    fn dropDartOutput(c: *Conn) void {
        while (c.popDartSeg()) |s| c.releaseSeg(s);
    }

    /// Reads the socket while Dart holds the view. EOF tells Dart the
    /// peer hung up. Data is a pipelined request, which stays buffered.
    /// The peer waits for the response, so it has sent nothing yet unless
    /// it pipelines. The receive then waits for readiness before it tries
    /// the socket, see recvFlags.
    fn startWatch(c: *Conn) void {
        c.watched = true;
        if (c.stage != .pending or c.recv_busy or c.pumping) return;
        const buffers = c.buffers orelse return;
        if (c.rend == buffers.read.len) return;
        c.recv_poll_first = true;
        defer c.recv_poll_first = false;
        c.postRecvInto(buffers.read[c.rend..]);
    }

    /// Copies the reactor's Date over the value Dart left in `head`.
    fn stampDate(c: *Conn, head: []u8) void {
        const at = c.view.date_off;
        if (at == 0) return;
        const end = at + http_date_len;
        if (end <= head.len) @memcpy(head[at..end], &c.reactor.date.text);
    }

    fn pushSeg(c: *Conn, s: *Seg) void {
        s.next = null;
        if (c.out_tail) |t| t.next = s else c.out_head = s;
        c.out_tail = s;
    }

    fn popSeg(c: *Conn) ?*Seg {
        const s = c.out_head orelse return null;
        c.out_head = s.next;
        if (c.out_head == null) c.out_tail = null;
        return s;
    }

    fn releaseSeg(c: *Conn, s: *Seg) void {
        if (c.keepRun(s)) return;
        if (s.owned) |bytes| dart_bytes.free(bytes);
        s.owned = null;
        if (s.heap) c.reactor.gpa.destroy(s);
    }

    fn dropQueue(c: *Conn) void {
        while (c.popSeg()) |s| c.releaseSeg(s);
    }

    /// Sends what is queued, unless a send is in flight.
    fn flush(c: *Conn, now: i64) void {
        if (c.send_busy) return;
        // Segments with nothing to write only carry their mark.
        while (c.out_head) |s| {
            if (!s.isEmpty()) break;
            _ = c.popSeg();
            const mark = s.mark;
            c.releaseSeg(s);
            c.fireMark(mark, now);
            // A mark may have flushed already.
            if (c.stage == .closing or c.stage == .closed or c.send_busy) return;
        }
        if (c.out_head == null) return;
        if (c.tls) |s| {
            if (s.phase == .open) return c.flushTls(s, now);
        }
        var n: usize = 0;
        var next = c.out_head;
        gather: while (next) |s| : (next = s.next) {
            for (s.parts) |part| {
                if (part.len == 0) continue;
                if (n == max_iov) break :gather;
                c.send_iov[n] = zio.os.iovecConstFromSlice(part);
                n += 1;
            }
        }
        const ms = c.reactor.server.options.write_timeout_ms;
        c.tx_at = if (ms == 0) 0 else now + ms;
        c.schedule();
        c.send = .init(c.stream.socket.handle, .{ .iovecs = c.send_iov[0..n] }, .{});
        c.send.c.userdata = c;
        c.send.c.callback = onSend;
        c.send_busy = true;
        c.reactor.loop.add(&c.send.c);
    }

    fn onSend(_: *ev.Loop, completion: *ev.Completion) void {
        const c: *Conn = @ptrCast(@alignCast(completion.userdata.?));
        c.send_busy = false;
        const result = c.send.getResult();
        c.sent(result);
        c.settle();
    }

    /// Encrypts what is queued, as much as one record holds, and sends
    /// the records. The marks of what they carry fire once they are
    /// written. Records that cannot be made fail the connection as a
    /// write timeout does, at once.
    fn flushTls(c: *Conn, s: *tls_mod.Session, now: i64) void {
        if (!c.takeBuffers()) return c.failNow(now);
        const b = tls_mod.Buffers.of(c.buffers.?);
        const stage = b.stage();
        var n: usize = 0;
        var next = c.out_head;
        gather: while (next) |seg| : (next = seg.next) {
            for (seg.parts) |part| {
                const k = @min(part.len, stage.len - n);
                @memcpy(stage[n..][0..k], part[0..k]);
                n += k;
                if (n == stage.len) break :gather;
            }
        }
        const clear = s.seal(stage[0..n]) catch return c.failNow(now);
        c.postCipherSend(s, clear, now);
    }

    /// Sends the KeyUpdate the records read made due, unless a send is in
    /// flight, whose next record carries it, as one queued now does.
    fn rekey(c: *Conn, s: *tls_mod.Session) void {
        if (c.send_busy) return;
        const now = c.reactor.loopNow();
        if (c.out_head != null) return c.flush(now);
        s.sealRekey() catch return c.failNow(now);
        c.postCipherSend(s, 0, now);
    }

    /// Fails the connection at the next look at its deadlines, outside
    /// whatever flushed.
    fn failNow(c: *Conn, now: i64) void {
        c.tx_at = now;
        c.schedule();
    }

    /// Sends what the TLS layer has to send, which carries `clear` bytes
    /// of the out queue.
    fn postCipherSend(c: *Conn, s: *tls_mod.Session, clear: usize, now: i64) void {
        s.out_clear = clear;
        c.postCipherSendRest(s, now);
    }

    fn postCipherSendRest(c: *Conn, s: *tls_mod.Session, now: i64) void {
        std.debug.assert(!c.send_busy);
        const ms = c.reactor.server.options.write_timeout_ms;
        c.tx_at = if (ms == 0) 0 else now + ms;
        c.schedule();
        const bytes = s.pendingOutput();
        std.debug.assert(bytes.len > 0);
        c.send = .init(c.stream.socket.handle, .fromSlice(bytes, &c.send_iov), .{});
        c.send.c.userdata = c;
        c.send.c.callback = onTlsSend;
        c.send_busy = true;
        c.reactor.loop.add(&c.send.c);
    }

    fn onTlsSend(_: *ev.Loop, completion: *ev.Completion) void {
        const c: *Conn = @ptrCast(@alignCast(completion.userdata.?));
        c.send_busy = false;
        c.tlsSent(c.send.getResult());
        c.settle();
    }

    /// Sends the rest of the records, and once they are all written,
    /// moves the out queue on by the cleartext they carried.
    fn tlsSent(c: *Conn, result: ev.NetSend.Error!usize) void {
        const s = c.tls.?;
        const n = result catch |err| {
            s.wire_clean = false;
            return c.sent(err);
        };
        s.sent(n);
        if (s.pendingOutput().len > 0) {
            if (c.stage == .closing or c.stage == .closed) {
                s.wire_clean = false;
                return;
            }
            return c.postCipherSendRest(s, c.reactor.loopNow());
        }
        const clear = s.out_clear;
        s.out_clear = 0;
        c.sent(clear);
        // A connection that rests, or a raw one whose peer is done, gives
        // back the buffers the records went out from.
        const resting = c.poll_busy or (c.takeover == .raw and c.peer_done);
        if (resting and !c.recv_busy and c.buffers != null and c.rpos == c.rend and c.buffersFree()) c.giveBuffers();
    }

    fn sent(c: *Conn, result: ev.NetSend.Error!usize) void {
        if (c.stage == .closing or c.stage == .closed) return;
        const now = c.reactor.loopNow();
        if (c.takeover != .none and c.view.write_failed != 0) return c.takenWriteFailed(now);
        const n = result catch return c.sendFailed();
        c.tx_at = 0;
        var left = n;
        while (c.out_head) |s| {
            for (&s.parts) |*part| {
                const k = @min(left, part.len);
                part.* = part.*[k..];
                left -= k;
            }
            if (!s.isEmpty()) break;
            _ = c.popSeg();
            const mark = s.mark;
            c.releaseSeg(s);
            c.fireMark(mark, now);
            if (c.stage == .closing or c.stage == .closed) return;
        }
        c.flush(now);
        c.endIfWritten(now);
    }

    fn fireMark(c: *Conn, mark: Mark, now: i64) void {
        switch (mark) {
            .none => {},
            .chunk => {
                c.view.chunks_written += 1;
                // Once Dart closed the sink of a raw connection, the last
                // event is the only one it gets.
                if (c.takeover != .raw or !c.dart_finished) c.reactor.postEvent(c);
            },
            .response_done => c.responseSent(now),
            .linger => c.linger(),
            .raw_end => c.endTaken(now),
            .ws_close => c.wsCloseWritten(now),
        }
    }

    /// A send failed or stalled past the write timeout. Dart hears of it
    /// on a streamed response, and the connection ends.
    fn sendFailed(c: *Conn) void {
        if (c.takeover != .none) return c.takenWriteFailed(c.reactor.loopNow());
        if (c.streaming and c.dart_holds and !c.out_failed) {
            c.out_failed = true;
            c.view.write_failed = 1;
            c.reactor.postEvent(c);
        }
        // The queue goes once the send in flight is back, in settle.
        c.close();
    }

    /// The response is out. A body Dart did not finish reading is drained
    /// to keep the connection, or the connection ends with a lingering
    /// close.
    fn responseSent(c: *Conn, now: i64) void {
        c.freeInbound();
        if (c.pumping) {
            if (c.after_send == .next_request and c.body == .length and c.body.length <= max_discard) {
                c.discarding = true;
                c.stage = .discarding;
                if (!c.recv_busy) c.pumpBody(now);
                return;
            }
            c.pumping = false;
            c.body = .none;
            return c.linger();
        }
        if (c.pump_failed) {
            c.pump_failed = false;
            return c.close();
        }
        c.afterResponse(now);
    }

    fn afterResponse(c: *Conn, now: i64) void {
        c.endRequest();
        switch (c.after_send) {
            .close => c.close(),
            .next_request => {
                if (c.reactor.stop) return c.close();
                c.rpos = c.next_pos;
                c.recv_poll_first = true;
                defer c.recv_poll_first = false;
                c.waitForRequest(now);
            },
        }
    }

    /// The stats count the connection as waiting again, and a body store
    /// grown past body_store_keep goes back.
    fn endRequest(c: *Conn) void {
        if (c.body_store.capacity > body_store_keep) c.body_store.clearAndFree(c.reactor.gpa);
        c.countWaiting();
    }

    /// The stats count the connection as waiting again.
    fn countWaiting(c: *Conn) void {
        if (!c.counted_active) return;
        c.counted_active = false;
        reactor_mod.adjust(&c.reactor.shared.active, -1);
        reactor_mod.adjust(&c.reactor.shared.idle, 1);
    }

    fn freeResponse(c: *Conn) void {
        if (c.resp.head) |p| dart_bytes.free(p[0..c.resp.head_cap]);
        if (c.resp.body) |p| dart_bytes.free(p[0..@intCast(c.resp.body_len)]);
        c.resp.head = null;
        c.resp.body = null;
        c.resp.head_len = 0;
        c.resp.head_cap = 0;
        c.resp.body_len = 0;
        c.resp.inline_len = 0;
        c.resp.close_after = false;
    }

    /// Answers with a status to a peer that may still be sending, then
    /// closes the way a lingering close does.
    fn statusAndClose(c: *Conn, comptime status: []const u8) void {
        @branchHint(.cold);
        const text = "HTTP/1.1 " ++ status ++ "\r\nconnection: close\r\ncontent-length: 0\r\n\r\n";
        c.rx_at = 0;
        c.aux_at = 0;
        c.pumping = false;
        c.body = .none;
        c.stage = .writing;
        c.seg_head = .{ .parts = .{ text, &.{}, &.{} }, .mark = .linger };
        c.pushSeg(&c.seg_head);
        c.flush(c.reactor.loopNow());
    }

    /// Shuts the send side, then reads and drops what the peer still
    /// sends until it hangs up or a second passes. A plain close with
    /// unread input resets the connection, and the peer can then lose what
    /// was just written to it.
    fn linger(c: *Conn) void {
        c.endRequest();
        if (c.buffers == null) return c.close();
        if (c.tls) |s| {
            if (s.phase == .open) return c.lingerTls(s);
        }
        c.shut = .init(c.stream.socket.handle, .send);
        c.shut.c.userdata = c;
        c.shut.c.callback = onShutdown;
        c.shut_busy = true;
        c.stage = .lingering;
        c.reactor.loop.add(&c.shut.c);
    }

    /// Sends close_notify ahead of the shutdown of a lingering close, as
    /// a raw segment once TLS is over.
    fn lingerTls(c: *Conn, s: *tls_mod.Session) void {
        // close_notify is sealed in the output buffer.
        if (!c.takeBuffers()) return c.linger();
        const record = s.closeNotify() orelse return c.linger();
        const seg = c.reactor.gpa.create(Seg) catch return c.linger();
        seg.* = .{ .parts = .{ record, &.{}, &.{} }, .heap = true, .mark = .linger };
        c.pushSeg(seg);
        c.flush(c.reactor.loopNow());
    }

    fn onShutdown(_: *ev.Loop, completion: *ev.Completion) void {
        const c: *Conn = @ptrCast(@alignCast(completion.userdata.?));
        c.shut_busy = false;
        const result = c.shut.getResult();
        c.shutDown(result);
        c.settle();
    }

    fn shutDown(c: *Conn, result: ev.NetShutdown.Error!void) void {
        if (c.stage == .closing or c.stage == .closed) return;
        result catch return c.close();
        const now = c.reactor.loopNow();
        c.rx = .linger;
        c.rx_at = now + lingering_close_ms;
        c.schedule();
        if (c.recv_busy) return;
        c.rpos = 0;
        c.rend = 0;
        c.postRecv();
    }

    /// Ends the connection: cancels what is in flight, and closes the
    /// socket once every completion is back.
    pub fn close(c: *Conn) void {
        if (c.stage == .closing or c.stage == .closed) return;
        c.stage = .closing;
        c.rx_at = 0;
        c.tx_at = 0;
        c.aux_at = 0;
        if (c.dart_holds and c.takeover == .none) c.tellDartGone();
        c.pumping = false;
        // The body store stays until free, since a receive may still be
        // writing into it.
        c.countWaiting();
        const loop = &c.reactor.loop;
        if (c.recv_busy) {
            c.cancel = .close;
            c.cancelRecv();
        }
        if (c.send_busy) {
            // A record may go out cut short, and close_notify with it.
            if (c.tls) |s| s.wire_clean = false;
            loop.cancel(&c.send.c);
        }
        if (c.poll_busy) loop.cancel(&c.poll.c);
        if (c.shut_busy) loop.cancel(&c.shut.c);
        c.settle();
    }

    /// Tells Dart, which holds the request, that the connection ended:
    /// `cancelled` completes, the body it reads ends short, and the
    /// response it streams fails. Dart still answers, which frees the
    /// connection.
    fn tellDartGone(c: *Conn) void {
        c.view.peer_gone = 1;
        if (c.streaming and !c.out_failed) {
            c.out_failed = true;
            c.view.write_failed = 1;
        }
        if (c.pumping and !c.discarding) return c.endBodyShort();
        c.reactor.postEvent(c);
    }

    /// Closes the socket once a closing connection has nothing in flight,
    /// after close_notify under TLS. Destroy sends none.
    fn settle(c: *Conn) void {
        if (c.stage != .closing) return;
        if (c.recv_busy or c.send_busy or c.poll_busy or c.shut_busy) return;
        if (c.tls) |s| {
            // close_notify is sealed in the output buffer.
            if (!c.reactor.destroying and s.phase == .open and c.takeBuffers()) {
                if (s.closeNotify()) |record| return c.sendNotify(record);
            }
        }
        c.stage = .closed;
        c.dropQueue();
        c.close_op = .init(c.stream.socket.handle);
        c.close_op.c.userdata = c;
        c.close_op.c.callback = onClose;
        c.reactor.loop.add(&c.close_op.c);
    }

    /// Sends close_notify, or the alert a failed read queued, for
    /// lingering_close_ms at most.
    fn sendNotify(c: *Conn, record: []const u8) void {
        c.tx_at = c.reactor.loopNow() + lingering_close_ms;
        c.schedule();
        c.send = .init(c.stream.socket.handle, .fromSlice(record, &c.send_iov), .{});
        c.send.c.userdata = c;
        c.send.c.callback = onNotifySent;
        c.send_busy = true;
        c.reactor.loop.add(&c.send.c);
    }

    fn onNotifySent(_: *ev.Loop, completion: *ev.Completion) void {
        const c: *Conn = @ptrCast(@alignCast(completion.userdata.?));
        c.send_busy = false;
        c.tx_at = 0;
        c.settle();
    }

    fn onClose(_: *ev.Loop, completion: *ev.Completion) void {
        const c: *Conn = @ptrCast(@alignCast(completion.userdata.?));
        c.closed();
    }

    /// The socket is closed. The connection goes once Dart has let go.
    fn closed(c: *Conn) void {
        const r = c.reactor;
        if (c.takeover != .none) c.letGo();
        // Dart may still read the view and take chunks until it lets go.
        if (!c.dart_holds) {
            c.freeInbound();
            c.giveBuffers();
        }
        reactor_mod.adjust(&r.shared.idle, -1);
        _ = r.shared.connections.fetchSub(1, .monotonic);
        c.socket_gone = true;
        r.detach(c);
        if (!c.dart_holds and !c.dirty and !c.in_ready) c.free();
    }

    /// Frees what is left of a connection whose socket is gone. The
    /// reactor's last word on one the loop never gave back.
    pub fn release(c: *Conn) void {
        // Destroy: the loop did not give the close back in time.
        if (!c.socket_gone) c.reactor.detach(c);
        c.free();
    }

    fn free(c: *Conn) void {
        const r = c.reactor;
        c.freeResponse();
        c.dropQueue();
        c.dropDartOutput();
        c.freeInbound();
        c.giveBuffers();
        c.body_store.deinit(r.gpa);
        if (c.web_socket) |s| {
            s.deinit();
            r.gpa.destroy(s);
        }
        if (c.tls) |s| {
            s.deinit();
            r.gpa.destroy(s);
        }
        r.gpa.destroy(c);
    }
};
