//! One connection of the fiber core, served by its own task: the exchange
//! it shares with Dart, its socket and TLS stream, and the loops for
//! requests, bodies, WebSockets and raw bytes.

const std = @import("std");
const zio = @import("zio");
const tls = @import("ztls");
const abi = @import("../abi.zig");
const http = @import("../http.zig");
const ws = @import("../ws.zig");
const ExchangeView = abi.ExchangeView;
const Response = @import("../exports.zig").Response;
const peerBytes = abi.peerBytes;
const max_headers = http.max_headers;
const off = http.off;
const parseHead = http.parseHead;
const dartMethod = http.dartMethod;
const Line = http.Line;
const HeadScan = http.HeadScan;
const receiveHead = http.receiveHead;
const BodyReader = http.BodyReader;
const in_chunk_size = http.in_chunk_size;
const in_credit = http.in_credit;
const max_discard = http.max_discard;
const body_store_keep = http.body_store_keep;
const ws_control_max = ws.ws_control_max;
const WsOpcode = ws.WsOpcode;
const WsKind = ws.WsKind;
const deflate_tail = ws.deflate_tail;
const Deflater = ws.Deflater;
const Inflater = ws.Inflater;
const readFrameHead = ws.readFrameHead;
const unmask = ws.unmask;
const writeFrame = ws.writeFrame;
const isValidCloseCode = ws.isValidCloseCode;

const Buffers = @import("reactor.zig").Buffers;
const Fifo = @import("reactor.zig").Fifo;
const Node = @import("../mpsc.zig").Node;
const Reactor = @import("reactor.zig").Reactor;
const Task = @import("reactor.zig").Task;
const adjust = @import("../server.zig").adjust;
const dart_bytes = @import("../server.zig").dart_bytes;
const isBound = @import("reactor.zig").isBound;
const millis = @import("reactor.zig").millis;
const msOf = @import("../reactor.zig").msOf;
const stampDate = @import("reactor.zig").stampDate;
const swept_write_max = @import("reactor.zig").swept_write_max;

/// How long a close frame this side sent waits for the peer's answer
/// before the connection ends anyway.
const ws_close_wait_ms = 2000;
/// How long a WebSocket frame about to die waits for Dart to take the
/// messages still queued for it, the peer's close among them.
const ws_drain_wait_ms = 1000;
/// How long the end of a WebSocket or raw connection waits for a writer
/// to get Dart's last output out.
const last_write_wait_ms = 1000;

/// One piece of a streamed body, in either direction. The data buffer is
/// `len` of `dart_bytes`. Dart allocates an outbound one with relic_alloc
/// and hands it over, except a WebSocket frame, whose payload wsSend
/// copies. The task allocates an inbound one, and Dart frees it with
/// relic_free.
pub const Chunk = struct {
    node: Node = .{},
    ptr: ?[*]u8,
    len: usize,
    /// The last chunk. `ok` false means the producer failed, so the
    /// consumer drops the connection instead of finishing the message.
    last: bool = false,
    ok: bool = true,
    /// On a WebSocket: a `WsKind` inbound, a `WsOpcode` outbound. 0 for
    /// a body chunk.
    kind: u8 = 0,
};

/// Lives on the connection task's stack for one request.
pub const Exchange = struct {
    view: ExchangeView,
    node: Node = .{},
    reactor: *Reactor,
    // The relic_respond functions, relic_abort, relic_hijack and
    // relic_ws_upgrade set the answer before `done`.
    resp: Response = .{},
    /// The body follows through relic_write_chunk.
    resp_streamed: bool = false,
    /// The watcher's read failed, so the peer reset the connection and a
    /// streamed response fails.
    peer_reset: bool = false,
    aborted: bool = false,
    /// Dart took the connection as a raw byte channel.
    hijacked: bool = false,
    /// Dart made the connection a WebSocket.
    upgraded: bool = false,
    /// The exchange's events, which its tasks wait on. See Signals.
    signals: Signals = .{},
    /// Outbound chunks. A streamed body sets `out_ready` after every push.
    /// On a WebSocket or a raw connection, a push from Dart lists the
    /// exchange for a writer, which the next tick starts. A frame the
    /// connection task queues starts one at once.
    out: Fifo = .{},
    /// Inbound chunks for Dart, which sets `credit` after it takes one.
    in: Fifo = .{},
    in_pending: u32 = 0,
    /// Dart closed the sink of a hijacked connection. From then on the
    /// only event Dart gets is the last one, once the connection is gone.
    sink_closed: bool = false,
    /// A close frame is queued or written on a WebSocket. After it the
    /// task hands Dart no message and answers no ping.
    ws_close_sent: bool = false,
    /// The connection task reads a WebSocket's frames or a raw
    /// connection's bytes. endTakenOver shuts the socket's read side to end
    /// that read, since no event reaches a read.
    reading: bool = false,
    /// Where a WebSocket's frames or a raw connection's bytes go, once the
    /// connection is the task's. No writer starts without it.
    writer: ?*std.Io.Writer = null,
    /// The link `writer` is of, whose buffers a writer task keeps.
    link: ?*Link = null,
    /// The WebSocket message being assembled from its frames, and its
    /// opcode while it is not whole. The bytes are of `dart_bytes`, so
    /// Dart frees a message with relic_free.
    ws_message: std.ArrayListUnmanaged(u8) = .empty,
    ws_message_opcode: ?WsOpcode = null,
    /// The message being assembled is compressed, as its first frame
    /// said.
    ws_message_compressed: bool = false,
    /// Inflates the peer's compressed messages, and the last one
    /// inflated. zlib points back into the inflater, so it must not move.
    ws_inflater: ?Inflater = null,
    ws_inflated: std.ArrayListUnmanaged(u8) = .empty,
    /// A writer task is writing Dart's output. It ends once none is left.
    writing: bool = false,
    /// Holds the writer task, so the end of the connection can end it.
    writers: std.Io.Group = .init,
    /// Listed in the reactor's `writers_wanted`.
    writer_wanted: bool = false,
    writer_wanted_node: std.DoublyLinkedList.Node = .{},

    fn init(self: *Exchange, reactor: *Reactor, view: ExchangeView) void {
        self.* = .{ .view = view, .reactor = reactor };
    }
};

/// An exchange's events as bits of one word, which its tasks wait on
/// with std.Io's futex, so a wait needs nothing of zio. Several tasks can
/// wait on one exchange, so a set wakes them all and each looks for its
/// own bits.
pub const Signals = struct {
    bits: std.atomic.Value(u32) = .init(0),

    /// Dart answered, aborted or hijacked. Never cleared.
    pub const done: u32 = 1 << 0;
    /// A handler asks for `cancelled`. A watcher then reads the socket
    /// while the task waits for Dart, see peerWatcher.
    pub const watch: u32 = 1 << 1;
    /// Dart pushed an outbound chunk.
    pub const out_ready: u32 = 1 << 2;
    /// Dart took an inbound chunk, so the task may read one more ahead.
    pub const credit: u32 = 1 << 3;
    /// The hijacked or WebSocket connection is over. Dart closed its sink
    /// or aborted, or the close handshake finished.
    const closed: u32 = 1 << 4;
    /// The peer has nothing more to say on a WebSocket. Its close frame
    /// arrived, the connection ended, or it broke the protocol.
    const peer_close: u32 = 1 << 5;
    /// A writer ended, whether it wrote everything or a write failed, or
    /// wsWriter's close frame is out. The end of the connection waits on
    /// it.
    const out_written: u32 = 1 << 6;

    /// Sets `bits` and wakes every waiter. The wake reads only the
    /// address, so a task that already resumed and left its frame is no
    /// hazard.
    pub fn set(self: *Signals, io: std.Io, bits: u32) void {
        _ = self.bits.fetchOr(bits, .release);
        io.futexWake(u32, &self.bits.raw, std.math.maxInt(u32));
    }

    fn clear(self: *Signals, bits: u32) void {
        _ = self.bits.fetchAnd(~bits, .release);
    }

    fn isSet(self: *const Signals, bit: u32) bool {
        return self.bits.load(.acquire) & bit != 0;
    }

    /// Waits until one of the bits in `mask` is set and returns the word.
    fn waitFor(self: *Signals, io: std.Io, mask: u32) std.Io.Cancelable!u32 {
        while (true) {
            const bits = self.bits.load(.acquire);
            if (bits & mask != 0) return bits;
            try io.futexWait(u32, &self.bits.raw, bits);
        }
    }

    /// waitFor, but gives up with error.Timeout once `timeout` passes.
    fn waitForTimeout(self: *Signals, io: std.Io, mask: u32, timeout: std.Io.Timeout) (std.Io.Cancelable || error{Timeout})!u32 {
        const until = timeout.toDeadline(io);
        while (true) {
            const bits = self.bits.load(.acquire);
            if (bits & mask != 0) return bits;
            if (until.toDurationFromNow(io)) |left| {
                if (left.raw.nanoseconds <= 0) return error.Timeout;
            }
            try io.futexWaitTimeout(u32, &self.bits.raw, bits, until);
        }
    }
};

/// The std.Io of the exchange's reactor, for its signals.
pub fn ioOf(ex: *const Exchange) std.Io {
    return ex.reactor.rt.io();
}

/// Tells Dart something happened to a parked exchange. Dart drains the
/// list after every tick with relic_reactor_events. The address is all
/// Dart gets.
fn postExchangeEvent(ex: *Exchange) void {
    ex.reactor.events.post(ex.reactor.gpa, &ex.view);
}

/// The last event of a hijacked connection, posted by a frame about to
/// die. The low bit of the address tells Dart not to look at the view.
fn postLastEvent(ex: *Exchange) void {
    ex.reactor.events.postLast(ex.reactor.gpa, &ex.view);
}

pub fn handleConn(r: *Reactor, stream: zio.net.Stream) void {
    const c = r.gpa.create(Connection) catch {
        _ = r.shared.connections.fetchSub(1, .monotonic);
        return stream.close();
    };
    c.* = .{ .reactor = r, .stream = stream, .conn = .{ .task = r.rt.main_executor.current_task.? } };
    adjust(&r.shared.idle, 1);
    r.addConn(&c.conn);
    openConn(c) catch |err| {
        switch (err) {
            error.HttpConnectionClosing, error.ReadFailed, error.WriteFailed, error.Canceled => {},
            else => std.log.debug("relic_native: connection ended with {t}", .{err}),
        }
        c.end = true;
    };
    runConn(c);
}

/// What a connection keeps from one wait to the next. It lives apart
/// from the task's stack, so Dart's pointer to `ex.view` and the
/// sweeper's to `conn` do not depend on a frame.
pub const Connection = struct {
    reactor: *Reactor,
    stream: zio.net.Stream,
    conn: Conn,
    /// `link` is set up, so the end of the connection takes it down.
    linked: bool = false,
    /// What the connection's task runs when it starts again.
    phase: enum { request, web_socket, raw } = .request,
    /// The connection is over. Its task only takes it down.
    end: bool = false,
    /// The connection waits for input with no task. `poll` is in the
    /// loop, and its callback lists the connection in the reactor's
    /// `resumes`.
    parked: bool = false,
    poll: zio.ev.NetPoll = undefined,
    resume_node: Node = .{},
    link: Link = undefined,
    /// The body of the request being served, which body readers point at.
    body: BodyReader = .none,
    /// Holds an inline request body, and is kept across requests while
    /// it stays small.
    body_store: std.ArrayListUnmanaged(u8) = .empty,
    /// The request a handler has, or the connection Dart took over.
    ex: Exchange = undefined,
};

/// Ends the task and leaves the connection to a poll of its socket. A
/// connection with nothing to read then holds no stack. Everything it
/// keeps is in the Connection.
fn parkConn(c: *Connection) void {
    const r = c.reactor;
    c.conn.task = null;
    c.parked = true;
    c.link.parked = true;
    r.parked += 1;
    c.poll = .init(c.stream.socket.handle, .recv);
    c.poll.c.userdata = c;
    c.poll.c.callback = onParkedWake;
    r.rt.main_executor.loop.add(&c.poll.c);
}

/// Ends the poll of a parked connection, whose callback then lists it
/// for its task. For a wake that is not input: a deadline, a stop, the end of a
/// connection Dart took over. Nothing for a connection that has a task.
fn unparkConn(c: *Connection) void {
    if (c.parked) c.reactor.rt.main_executor.loop.cancel(&c.poll.c);
}

/// The socket has input, or unparkConn ended the poll. This may run on
/// another thread than the reactor's, so it only hands the connection
/// over, as the acceptor hands over a socket.
///
/// Inside a tick of the reactor itself there is nobody to wake: the tick
/// starts the task once its pass is done. A wake through the waiter cost
/// a write to its pipe and a tick that only started the task, 0.96
/// writes and 4.4 ticks a response for connections that had parked.
fn onParkedWake(_: *zio.ev.Loop, completion: *zio.ev.Completion) void {
    const c: *Connection = @ptrCast(@alignCast(completion.userdata.?));
    const r = c.reactor;
    r.resumes.push(&c.resume_node);
    if (isBound(&r.rt.main_executor) and r.in_tick) {
        r.resume_listed = true;
        return;
    }
    r.shared.waiter.poke();
}

/// The task of a connection that was parked.
pub fn resumeConn(c: *Connection) void {
    c.conn.task = c.reactor.rt.main_executor.current_task.?;
    c.link.woken = true;
    runConn(c);
}

/// Runs the connection from where it stands until it is over or parks.
fn runConn(c: *Connection) void {
    const run: anyerror!void = if (c.end) {} else switch (c.phase) {
        .request => serveRequests(c),
        .web_socket, .raw => takenOver(c),
    };
    run catch |err| switch (err) {
        error.Parked => return parkConn(c),
        error.HttpConnectionClosing, error.ReadFailed, error.WriteFailed, error.Canceled => {},
        else => std.log.debug("relic_native: connection ended with {t}", .{err}),
    };
    endConn(c);
}

/// Takes the connection down and frees it.
fn endConn(c: *Connection) void {
    const r = c.reactor;
    if (c.phase != .request) {
        // What Dart did not take.
        freeChunks(r.gpa, &c.ex.in);
        c.ex.ws_message.deinit(dart_bytes);
        if (c.ex.ws_inflater) |*inflater| inflater.deinit();
        c.ex.ws_inflated.deinit(dart_bytes);
        adjust(&r.shared.active, -1);
        adjust(&r.shared.idle, 1);
    }
    if (c.linked) {
        c.link.deinit(r.gpa, !r.destroying);
        c.link.detach();
    }
    r.conns.remove(&c.conn.node);
    c.body_store.deinit(r.gpa);
    c.stream.close();
    adjust(&r.shared.idle, -1);
    _ = r.shared.connections.fetchSub(1, .monotonic);
    r.gpa.destroy(c);
}

/// What the sweeper needs of a connection: when its task must have made
/// progress by, and the task to cancel when it has not.
///
/// The waits on the hot path carry no timeout of their own: the wait for
/// the next request, the read of its head, and the write of a small
/// response held in memory. A zio timeout puts a timer and a race group
/// around every receive and send. One deadline per connection and one
/// sweep per interval costs a store per phase instead. Body reads,
/// streamed responses and the lingering close keep their zio timeouts.
pub const Conn = struct {
    node: std.DoublyLinkedList.Node = .{},
    /// Null while the connection is parked.
    task: ?Task,
    /// Clock time in milliseconds by which the phase must end, 0 for no
    /// limit.
    deadline: i64 = 0,
    /// zio's count of the task's delivered cancels when the sweeper's
    /// cancel took. `settle` hands it to retractAutoCancel to take that
    /// cancel back. Null when there is none to take back.
    swept_delivered: ?u7 = null,
    /// Waiting for the first byte of a request.
    idle: bool = false,
    /// The connection's streams, once it has them.
    link: ?*Link = null,
    /// In Link.awaitInput, a read that may wait for as long as the peer
    /// has nothing to say.
    quiet: bool = false,
    /// The sweeps that read has waited through.
    quiet_sweeps: u16 = 0,
    /// The sweeper cancelled that read to have the buffers back.
    rest_asked: bool = false,

    /// Starts a phase that must end within `ms`, or without a limit for 0.
    ///
    /// The time is the executor loop's last reading of the clock. A task
    /// runs inside Executor.run, which has the loop read the clock as it
    /// starts and after every wait, so the reading is as old as the tasks
    /// that ran since, and a request costs no clock read here.
    fn arm(self: *Conn, ms: u32) void {
        self.settle();
        if (ms == 0) {
            self.deadline = 0;
            return;
        }
        const c: *Connection = @fieldParentPtr("conn", self);
        self.deadline = msOf(c.reactor.rt.main_executor.loop.now()) + ms;
    }

    /// Ends the phase.
    fn disarm(self: *Conn) void {
        self.deadline = 0;
        self.settle();
    }

    /// The deadline passed. Cancels the task the way a zio timeout does,
    /// so `settle` can take the cancel back in full. A user cancel would
    /// stay on the task, and zio would read every later timeout of the
    /// connection as that cancel.
    pub fn expire(self: *Conn) void {
        self.deadline = 0;
        const task = self.task orelse return self.endParked();
        self.swept_delivered = task.setCanceled(.auto);
        task.wake();
    }

    /// Starts the task of a parked connection for its end. One that
    /// waited for a request is only taken down. One Dart took over runs
    /// its end as after a read that was stopped, which writes what Dart
    /// queued.
    pub fn endParked(self: *Conn) void {
        const c: *Connection = @fieldParentPtr("conn", self);
        if (c.phase == .request) c.end = true;
        unparkConn(c);
    }

    /// Whether the sweeper ended the wait that just failed.
    fn expired(self: *Conn) bool {
        if (self.swept_delivered == null) return false;
        self.swept_delivered = null;
        return self.task.?.checkAutoCancel();
    }

    /// Whether the connection waits for input with buffers it could
    /// give back.
    pub fn couldRest(self: *const Conn) bool {
        if (!self.quiet) return false;
        const link = self.link orelse return false;
        return link.buffers != null and link.writers == 0;
    }

    /// Cancels the quiet read, as `expire` cancels a wait. The task
    /// gives its buffers back and ends, and the connection parks.
    pub fn askRest(self: *Conn) void {
        self.quiet_sweeps = 0;
        self.rest_asked = true;
        self.swept_delivered = self.task.?.setCanceled(.auto);
        self.task.?.wake();
    }

    /// Whether the sweeper ended the read that just failed to have the
    /// buffers back.
    fn restAsked(self: *Conn) bool {
        if (!self.rest_asked) return false;
        self.rest_asked = false;
        return self.expired();
    }

    /// Takes back a cancel the sweeper sent for a wait that completed
    /// anyway. zio hands such a cancel to the task's next wait, which
    /// must not be the park. Dart holds the frame until it answers.
    pub fn settle(self: *Conn) void {
        self.rest_asked = false;
        const delivered = self.swept_delivered orelse return;
        self.swept_delivered = null;
        _ = self.task.?.retractAutoCancel(delivered);
    }
};

/// A per-operation timeout of `ms`, or none for 0.
fn inactivity(ms: u32) std.Io.Timeout {
    return if (ms == 0) .none else millis(ms);
}

/// A deadline `ms` from now, or none for 0.
fn deadline(io: std.Io, ms: u32) std.Io.Timeout {
    return if (ms == 0) .none else millis(ms).toDeadline(io);
}

/// One connection's byte streams. HTTP is read from `reader` and written
/// to `writer`. The socket's own reader and writer under them hold the
/// timeouts and record why a read or write failed. On an HTTPS server a
/// TLS layer sits between the two.
///
/// `reader` and `writer` point into the link, so it must not move after
/// `init` or `initTls`.
const Link = struct {
    io: std.Io,
    socket: std.Io.net.Socket.Handle,
    socket_reader: SocketReader,
    socket_writer: SocketWriter,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    secure: ?*Secure = null,
    /// Where `buffers` come from and go back to. Set by `attach`.
    reactor: *Reactor = undefined,
    conn: *Conn = undefined,
    /// What `reader` and `writer` work in. Null while the connection has
    /// nothing to read and no writer is at work.
    buffers: ?*Buffers = null,
    /// The writer tasks at work, which keep the buffers.
    writers: u32 = 0,
    /// The connection is parked, so no task is there to give back the
    /// buffers a writer took.
    parked: bool = false,
    /// The task started again after a park, so there is input, or
    /// something to end the wait for it.
    woken: bool = false,

    /// ztls supports one reader and one writer at a time, which is what
    /// a body pump, a WebSocket and a hijacked connection run.
    const Secure = struct {
        /// Null until the handshake is done.
        conn: ?tls.Connection = null,
        reader: tls.Connection.Reader = undefined,
        writer: tls.Connection.Writer = undefined,
        /// The socket's buffers. A TLS record has to fit whole.
        ciphertext_in: [tls.input_buffer_len]u8 = undefined,
        ciphertext_out: [tls.output_buffer_len]u8 = undefined,
    };

    fn init(self: *Link, io: std.Io, stream: zio.net.Stream, read_buffer: []u8, write_buffer: []u8) void {
        const socket = stdSocket(stream);
        self.* = .{
            .io = io,
            .socket = socket,
            .socket_reader = .init(io, socket, read_buffer),
            .socket_writer = .init(io, socket, write_buffer),
            .reader = undefined,
            .writer = undefined,
        };
        self.reader = &self.socket_reader.interface;
        self.writer = &self.socket_writer.interface;
    }

    /// A link whose socket buffers fit TLS records, before the handshake.
    /// Until `handshake`, `reader` and `writer` are the socket's.
    fn initTls(self: *Link, io: std.Io, gpa: std.mem.Allocator, stream: zio.net.Stream) !void {
        const secure = try gpa.create(Secure);
        // Not `secure.* = .{}`, which writes the whole block, the two
        // ciphertext buffers among it, and so takes all its pages.
        secure.conn = null;
        self.init(io, stream, &secure.ciphertext_in, &secure.ciphertext_out);
        self.secure = secure;
    }

    /// Makes `buffers` the link's, which `reader` and `writer` work in
    /// already or will after the handshake, and lists the link with the
    /// sweeper.
    fn attach(self: *Link, reactor: *Reactor, conn: *Conn, buffers: *Buffers) void {
        self.reactor = reactor;
        self.conn = conn;
        self.buffers = buffers;
        conn.link = self;
    }

    /// Gives the buffers back at the end of the connection.
    fn detach(self: *Link) void {
        self.conn.link = null;
        if (self.buffers) |buffers| self.reactor.giveBuffers(buffers);
        self.buffers = null;
    }

    fn bindRead(self: *Link, buffer: []u8) void {
        const rd = self.reader;
        std.debug.assert(rd.seek == rd.end);
        rd.buffer = buffer;
        rd.seek = 0;
        rd.end = 0;
    }

    fn bindWrite(self: *Link, buffer: []u8) void {
        std.debug.assert(self.writer.end == 0);
        self.writer.buffer = buffer;
    }

    /// Takes buffers from the reactor when the link has none.
    fn takeBuffers(self: *Link) !void {
        if (self.buffers != null) return;
        const buffers = try self.reactor.takeBuffers();
        self.buffers = buffers;
        self.bindWrite(&buffers.write);
        self.bindRead(&buffers.read);
    }

    /// Gives the buffers back to the reactor, unless a writer is at work
    /// or something is in them.
    fn giveBuffers(self: *Link) void {
        const buffers = self.buffers orelse return;
        if (self.writers != 0 or self.writer.end != 0 or self.reader.seek != self.reader.end) return;
        self.bindRead(&.{});
        self.bindWrite(&.{});
        self.buffers = null;
        self.reactor.giveBuffers(buffers);
    }

    /// A writer task starts. It keeps the buffers until endWrite, and
    /// writes unbuffered when there are none to take.
    fn beginWrite(self: *Link) void {
        self.writers += 1;
        self.takeBuffers() catch {};
    }

    fn endWrite(self: *Link) void {
        self.writers -= 1;
        if (self.parked) self.giveBuffers();
    }

    /// Waits until `reader` has input, for as long as the peer has
    /// nothing to say. It reads into the buffers, as any read does. Once
    /// the sweeper asks, it gives them back and returns error.Parked,
    /// for the task to end and the connection to park. A connection with
    /// nothing to do then holds no buffers and no stack. The task that
    /// starts when there is input calls this again.
    fn awaitInput(self: *Link) (std.Io.Reader.Error || error{Parked})!void {
        if (self.reader.seek != self.reader.end) return;
        const conn = self.conn;
        if (self.buffers == null) {
            // Nothing was asked for yet, and nothing is there.
            if (!self.woken) return error.Parked;
            self.takeBuffers() catch return error.ReadFailed;
        }
        self.woken = false;
        conn.quiet_sweeps = 0;
        conn.quiet = true;
        defer conn.quiet = false;
        while (true) {
            if (self.reader.fillMore()) |_| {
                // A cancel that came with the input is not for the next
                // wait.
                conn.settle();
                return;
            } else |err| {
                if (err != error.ReadFailed or !conn.restAsked()) return err;
                self.clearReadError();
                self.giveBuffers();
                // A writer at work keeps them, and the read goes on.
                if (self.buffers == null) return error.Parked;
            }
        }
    }

    /// What the handshake selects through ALPN: the one protocol the
    /// server speaks. A client that offers only others is refused.
    const alpn_protocols = [_][]const u8{"http/1.1"};

    /// Runs the server side of the TLS handshake. HTTP then reads and
    /// writes cleartext through `read_buffer` and `write_buffer`.
    fn handshake(self: *Link, gpa: std.mem.Allocator, auth: *const tls.CertKeyPair, client_authorities: ?*const tls.TrustStore, read_buffer: []u8, write_buffer: []u8) !void {
        const secure = self.secure.?;
        const io = std.Io.Threaded.global_single_threaded.io();
        secure.conn = try tls.server(&self.socket_reader.interface, &self.socket_writer.interface, .{
            .io = io,
            .gpa = gpa,
            .auth = auth,
            .client_auth = if (client_authorities) |root_ca| .{ .root_ca = root_ca } else null,
            // Read to check the validity dates of a client certificate.
            .now = std.Io.Clock.real.now(io),
            .alpn_protocols = &alpn_protocols,
        });
        const conn = &secure.conn.?;
        secure.reader = conn.reader(read_buffer);
        secure.writer = conn.writer(write_buffer);
        self.reader = &secure.reader.interface;
        self.writer = &secure.writer.interface;
    }

    /// Frees the TLS layer, after close_notify, or the alert a failed read
    /// queued, when `notify` is set. Nothing for a plain link. The send runs
    /// under the lingering close's deadline. The task's cancel is spent by
    /// now, and a peer that stopped reading must not hold the task past it.
    /// Destroy sends nothing. It unwinds the tasks on the isolate's thread.
    fn deinit(self: *Link, gpa: std.mem.Allocator, notify: bool) void {
        const secure = self.secure orelse return;
        if (notify) {
            if (secure.conn) |*conn| {
                self.setWriteTimeout(deadline(self.io, lingering_close_ms));
                conn.close() catch {};
            }
        }
        if (secure.conn) |*conn| conn.deinit();
        gpa.destroy(secure);
        self.secure = null;
    }

    /// Ends this side of the connection, with close_notify first under TLS.
    fn shutdownSend(self: *Link) !void {
        if (self.secure) |secure| {
            if (secure.conn) |*conn| conn.close() catch {};
        }
        try self.shutdown(.send);
    }

    /// Why the last read failed, or null when it ended at EOF. The TLS
    /// layer records ReadFailed when the socket under it failed.
    fn readError(self: *const Link) ?anyerror {
        if (self.secure) |secure| {
            if (secure.conn != null) {
                if (secure.reader.err) |e| if (e != error.ReadFailed) return e;
            }
        }
        return self.socket_reader.err;
    }

    fn timedOut(self: *const Link) bool {
        return if (self.readError()) |e| e == error.Timeout else false;
    }

    fn readCanceled(self: *const Link) bool {
        return if (self.readError()) |e| e == error.Canceled else false;
    }

    /// Forgets why the last read failed. A cancelled watcher or body pump
    /// leaves its Canceled in the shared readers, where the next phase
    /// would read it as a cancel of its own EOF or TLS failure.
    fn clearReadError(self: *Link) void {
        self.socket_reader.err = null;
        if (self.secure) |secure| {
            if (secure.conn != null) secure.reader.err = null;
        }
    }

    fn setReadTimeout(self: *Link, timeout: std.Io.Timeout) void {
        self.socket_reader.timeout = .of(timeout);
    }

    fn setWriteTimeout(self: *Link, timeout: std.Io.Timeout) void {
        self.socket_writer.timeout = .of(timeout);
    }

    fn shutdown(self: *Link, how: std.Io.net.ShutdownHow) std.Io.net.ShutdownError!void {
        return self.io.vtable.netShutdown(self.io.userdata, self.socket, how);
    }
};

/// The std.Io handle of a socket zio accepted.
fn stdSocket(stream: zio.net.Stream) std.Io.net.Socket.Handle {
    const handle = stream.socket.handle;
    return if (@typeInfo(std.Io.net.Socket.Handle) == .pointer) @ptrCast(handle) else handle;
}

/// A std.Io.Timeout on the monotonic clock, kept in 64-bit fields. Its own
/// timestamps are i96, whose alignment every struct holding a link would
/// take on.
const SocketTimeout = union(enum) {
    none,
    duration_ns: i64,
    deadline_ns: i64,

    fn of(timeout: std.Io.Timeout) SocketTimeout {
        return switch (timeout) {
            .none => .none,
            .duration => |d| blk: {
                std.debug.assert(d.clock == .awake);
                break :blk .{ .duration_ns = @intCast(d.raw.nanoseconds) };
            },
            .deadline => |d| blk: {
                std.debug.assert(d.clock == .awake);
                break :blk .{ .deadline_ns = @intCast(d.raw.nanoseconds) };
            },
        };
    }

    fn get(self: SocketTimeout) std.Io.Timeout {
        return switch (self) {
            .none => .none,
            .duration_ns => |ns| .{ .duration = .{ .raw = .{ .nanoseconds = ns }, .clock = .awake } },
            .deadline_ns => |ns| .{ .deadline = .{ .raw = .{ .nanoseconds = ns }, .clock = .awake } },
        };
    }
};

/// A socket's reader, as std.Io.net.Stream.Reader, with a timeout on every
/// read. Records why a read failed.
const SocketReader = struct {
    io: std.Io,
    socket: std.Io.net.Socket.Handle,
    interface: std.Io.Reader,
    timeout: SocketTimeout = .none,
    err: ?(std.Io.Operation.NetRead.Error || std.Io.OperateTimeoutError) = null,

    fn init(io: std.Io, socket: std.Io.net.Socket.Handle, buffer: []u8) SocketReader {
        return .{
            .io = io,
            .socket = socket,
            .interface = .{
                .vtable = &.{ .stream = streamImpl, .readVec = readVec },
                .buffer = buffer,
                .seek = 0,
                .end = 0,
            },
        };
    }

    fn streamImpl(io_r: *std.Io.Reader, io_w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const dest = limit.slice(try io_w.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const n = try readVec(io_r, &data);
        io_w.advance(n);
        return n;
    }

    fn readVec(io_r: *std.Io.Reader, data: [][]u8) std.Io.Reader.Error!usize {
        const r: *SocketReader = @fieldParentPtr("interface", io_r);
        // As many as std.Io.net.Stream.Reader gathers.
        var vectors: [8][]u8 = undefined;
        const dest_n, const data_size = try io_r.writableVector(&vectors, data);
        const result = r.io.operateTimeout(.{ .net_read = .{
            .socket_handle = r.socket,
            .data = vectors[0..dest_n],
        } }, r.timeout.get()) catch |err| {
            r.err = err;
            return error.ReadFailed;
        };
        const got = result.net_read catch |err| {
            r.err = err;
            return error.ReadFailed;
        };
        if (got.data_len == 0) return error.EndOfStream;
        if (got.data_len > data_size) {
            io_r.end += got.data_len - data_size;
            return data_size;
        }
        return got.data_len;
    }
};

/// A socket's writer, as std.Io.net.Stream.Writer, with a timeout on every
/// write. Records why a write failed.
const SocketWriter = struct {
    io: std.Io,
    socket: std.Io.net.Socket.Handle,
    interface: std.Io.Writer,
    timeout: SocketTimeout = .none,
    err: ?(std.Io.Operation.NetWrite.Error || std.Io.OperateTimeoutError) = null,

    fn init(io: std.Io, socket: std.Io.net.Socket.Handle, buffer: []u8) SocketWriter {
        return .{
            .io = io,
            .socket = socket,
            .interface = .{
                .vtable = &.{ .drain = drain },
                .buffer = buffer,
            },
        };
    }

    fn drain(io_w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const w: *SocketWriter = @fieldParentPtr("interface", io_w);
        const result = w.io.operateTimeout(.{ .net_write = .{
            .socket_handle = w.socket,
            .header = io_w.buffered(),
            .data = data,
            .splat = splat,
        } }, w.timeout.get()) catch |err| {
            w.err = err;
            return error.WriteFailed;
        };
        const n = result.net_write catch |err| {
            w.err = err;
            return error.WriteFailed;
        };
        return io_w.consume(n);
    }
};

/// How long a lingering close reads and drops what the peer still sends.
const lingering_close_ms = 1000;

/// Closes the way nginx's lingering close does. The send side goes first.
/// Then it reads and drops the peer's remaining bytes until the peer sees
/// the FIN and hangs up, or the deadline passes. A plain close with unread
/// input resets the connection, and a peer that was still sending can then
/// lose what was just written to it from its receive buffer.
fn lingeringClose(link: *Link) void {
    link.shutdownSend() catch return;
    link.setReadTimeout(deadline(link.io, lingering_close_ms));
    _ = link.socket_reader.interface.discardRemaining() catch {};
}

/// Answers with a status to a peer that may still be sending, then closes.
fn writeStatusAndClose(link: *Link, status: []const u8) !void {
    const w = link.writer;
    try w.writeAll("HTTP/1.1 ");
    try w.writeAll(status);
    try w.writeAll("\r\nconnection: close\r\ncontent-length: 0\r\n\r\n");
    try w.flush();
    lingeringClose(link);
}

/// Sets up the connection's streams, with the TLS handshake on an HTTPS
/// server.
fn openConn(c: *Connection) !void {
    const r = c.reactor;
    const stream = c.stream;
    const options = r.server.options;
    const conn = &c.conn;
    const link = &c.link;
    {
        const buffers = try r.takeBuffers();
        errdefer r.giveBuffers(buffers);
        if (r.server.tls != null) {
            try link.initTls(r.rt.io(), r.gpa, stream);
        } else {
            link.init(r.rt.io(), stream, &buffers.read, &buffers.write);
        }
        link.attach(r, conn, buffers);
    }
    c.linked = true;
    link.setWriteTimeout(inactivity(options.write_timeout_ms));
    if (r.server.tls) |server_tls| {
        // The wait for the first byte is idle, as the wait for a request
        // is, and the handshake runs under the header deadline, as the head
        // that follows it does.
        if (r.stop) return error.HttpConnectionClosing;
        conn.arm(options.idle_timeout_ms);
        conn.idle = true;
        const first = link.reader.peekByte() catch |err| switch (err) {
            error.EndOfStream => return error.HttpConnectionClosing,
            error.ReadFailed => return link.readError() orelse err,
        };
        conn.idle = false;
        conn.arm(options.header_timeout_ms);
        // The handshake is work, which the stats count as active, as they
        // do a head.
        adjust(&r.shared.idle, -1);
        adjust(&r.shared.active, 1);
        defer {
            adjust(&r.shared.active, -1);
            adjust(&r.shared.idle, 1);
        }
        // A TLS record opens with its content type, a byte under 32.
        // Anything else is plain HTTP, or nothing a handshake would
        // answer, which gets a plain 400, as Go's server answers it.
        if (first >= 32) {
            try writeStatusAndClose(link, "400 Bad Request");
            return error.HttpConnectionClosing;
        }
        link.handshake(r.gpa, server_tls.auth, server_tls.client_auth, &link.buffers.?.read, &link.buffers.?.write) catch |err| {
            // The alert ztls wrote reaches a peer that already sent its
            // request only through a lingering close. Nothing was written
            // for a failure the peer reported or the socket caused, and when
            // a cancel failed it, that cancel is spent.
            const alerted = tls.protocol.Alert.forLocalError(err) != null;
            if (alerted and link.readError() == null and link.socket_writer.err == null) lingeringClose(link);
            return err;
        };
        conn.disarm();
    }
}

/// Serves the connection's requests until it is over, or Dart takes it
/// over, which takenOver goes on with. error.Parked when the wait for a
/// request ended the task.
fn serveRequests(c: *Connection) !void {
    const r = c.reactor;
    const peer = c.stream.socket.address.ip;
    const local_port = r.server.bound_port.load(.acquire);
    const options = r.server.options;
    const body_store = &c.body_store;
    const conn = &c.conn;
    const link = &c.link;
    const w = link.writer;

    while (true) {
        if (r.stop) return;
        // The first byte of a request may take the idle timeout to arrive
        // on a keep-alive connection. Once it has, the rest of the head
        // has the header deadline, which is what bounds a slowloris. The
        // sweeper holds the connection to both.
        link.setReadTimeout(.none);
        link.clearReadError();
        conn.arm(options.idle_timeout_ms);
        conn.idle = true;
        link.awaitInput() catch |err| switch (err) {
            error.EndOfStream => return,
            error.ReadFailed => return link.readError() orelse err,
            // Still idle, and under the idle deadline.
            error.Parked => return err,
        };
        conn.idle = false;
        // The ones the wait ended with, which a long one gave back.
        const buffers = link.buffers.?;
        conn.arm(options.header_timeout_ms);
        var lines: [max_headers + 2]Line = undefined;
        var scan: HeadScan = .{ .lines = &lines };
        const head = receiveHead(link.reader, &scan) catch |err| switch (err) {
            error.HttpHeadersOversize, error.TooManyHeaders => return writeStatusAndClose(link, "431 Request Header Fields Too Large"),
            error.MalformedHead => return writeStatusAndClose(link, "400 Bad Request"),
            error.ReadFailed => {
                if (conn.expired()) return writeStatusAndClose(link, "408 Request Timeout");
                return err;
            },
            else => return err,
        };
        conn.disarm();
        adjust(&r.shared.idle, -1);
        adjust(&r.shared.active, 1);
        // A connection Dart took over counts as active until its end.
        defer if (c.phase == .request) {
            adjust(&r.shared.active, -1);
            adjust(&r.shared.idle, 1);
        };

        const index = parseHead(head, lines[0..scan.count], &buffers.head_copy, &buffers.slots) catch |err| switch (err) {
            error.TooManyHeaders => return writeStatusAndClose(link, "431 Request Header Fields Too Large"),
            error.MalformedHead => return writeStatusAndClose(link, "400 Bad Request"),
        };
        var req_head = index.head;
        const target_off = off(head, req_head.target);
        const target_len: u32 = @intCast(req_head.target.len);
        const method = req_head.method;
        const version: u8 = if (req_head.version == .@"HTTP/1.0") 0 else 1;
        const keep_alive = req_head.keep_alive;

        // A small body with a known length is read now and handed over
        // inline. Anything else streams to Dart while the handler runs.
        const chunked = req_head.transfer_encoding == .chunked;
        const content_length = req_head.content_length;
        const stream_body = chunked or (content_length != null and content_length.? > options.max_inline_body);
        var body: ?[]u8 = null;
        defer if (body_store.capacity > body_store_keep) body_store.clearAndFree(r.gpa);
        var body_reader: ?*std.Io.Reader = null;
        if (stream_body or content_length != null) {
            const br = c.body.open(&req_head, link.reader, w, &buffers.body) catch |err| switch (err) {
                error.HttpExpectationFailed => return writeStatusAndClose(link, "417 Expectation Failed"),
                error.WriteFailed => return err,
            };
            link.setReadTimeout(inactivity(options.body_timeout_ms));
            if (stream_body) {
                body_reader = br;
            } else {
                body_store.clearRetainingCapacity();
                const into = try body_store.addManyAsSlice(r.gpa, @intCast(content_length.?));
                br.readSliceAll(into) catch |err| {
                    if (link.timedOut()) return writeStatusAndClose(link, "408 Request Timeout");
                    return err;
                };
                body = into;
            }
        }

        const ex = &c.ex;
        ex.init(r, .{
            .bits = .{
                .method = dartMethod(method).?,
                .version = version,
                .remote_port = peer.getPort(),
                .local_port = local_port,
                .keep_alive = keep_alive,
                .body_streamed = stream_body,
                .remote_v6 = peer.getFamily() == .ipv6,
            },
            .remote_addr = peerBytes(peer),
            .head = &buffers.head_copy,
            .head_len = @intCast(head.len),
            .target_off = target_off,
            .target_len = target_len,
            .header_count = index.count,
            .headers = &buffers.slots,
            .body = if (body) |b| b.ptr else null,
            .body_len = if (body) |b| b.len else (content_length orelse 0),
            .scratch = if (w.end == 0) w.buffer.ptr else null,
            .scratch_cap = @intCast(w.buffer.len),
        });

        if (r.stop) return writeStatusAndClose(link, "503 Service Unavailable");

        // A task of its own pumps a streamed body to Dart, so it keeps
        // flowing while the handler runs and while the response goes out.
        // A handler may pipe the body into its response. The pump holds
        // this frame, so it is stopped before any return.
        var pump: ?std.Io.Future(bool) = null;
        defer if (pump) |*p| {
            _ = p.cancel(ioOf(ex));
        };
        if (body_reader) |br| {
            pump = ioOf(ex).concurrent(pumpRequestBody, .{ br, link, ex, content_length }) catch return;
        }
        r.ready.push(&ex.node);

        try park(link, ex, pump != null);

        defer {
            if (pump) |*p| _ = p.cancel(ioOf(ex));
            if (ex.resp.head) |p| dart_bytes.free(p[0..ex.resp.head_cap]);
            if (ex.resp.body) |p| dart_bytes.free(p[0..@intCast(ex.resp.body_len)]);
            freeChunks(ex.reactor.gpa, &ex.in);
        }
        if (ex.upgraded) {
            const body_unread = stopPump(ioOf(ex), &pump);
            // What the pump queued is the request body, and no message.
            freeChunks(ex.reactor.gpa, &ex.in);
            ex.in_pending = 0;
            {
                // Dart holds on to the view until the last event.
                errdefer {
                    freeChunks(ex.reactor.gpa, &ex.out);
                    postLastEvent(ex);
                }
                // The peer's frames follow the body. A body too big to drop
                // ends the connection without the 101, as a failed read does.
                if (body_unread and !discardBody(link, body_reader, content_length, options.body_timeout_ms)) {
                    return error.ReadFailed;
                }
                if (ex.resp.head) |p| try w.writeAll(p[0..ex.resp.head_len]);
                try w.flush();
            }
            c.phase = .web_socket;
            break;
        }
        if (ex.hijacked) {
            // The raw reader takes the socket over from the pump.
            if (pump) |*p| _ = p.cancel(ioOf(ex));
            pump = null;
            c.phase = .raw;
            break;
        }
        if (ex.aborted) {
            drainOutbound(ex);
            return;
        }
        stampDate(r, ex, w);
        if (ex.resp_streamed) {
            if (ex.peer_reset) failStream(ex);
            {
                // Dart streams the body until it hears of the failure, and
                // the frame waits for its last chunk.
                errdefer {
                    ex.view.write_failed = 1;
                    postExchangeEvent(ex);
                    drainOutbound(ex);
                }
                if (ex.resp.head) |p| try w.writeAll(p[0..ex.resp.head_len]);
            }
            const finished = pumpResponseBody(link, ex, w, pump == null);
            if (!finished) return;
        } else if (ex.resp.inline_len != 0) {
            // Dart wrote the whole response into the write buffer, so it
            // goes out as it lies there, under the sweeper's deadline.
            link.setWriteTimeout(.none);
            conn.arm(options.write_timeout_ms);
            w.end = ex.resp.inline_len;
            try w.flush();
            conn.disarm();
            link.setWriteTimeout(inactivity(options.write_timeout_ms));
        } else if (ex.resp.body_len > swept_write_max) {
            if (ex.resp.head) |p| try w.writeAll(p[0..ex.resp.head_len]);
            if (ex.resp.body) |p| try w.writeAll(p[0..@intCast(ex.resp.body_len)]);
            try w.flush();
        } else {
            // A small response goes out under one deadline the sweeper
            // holds, in place of a timeout on every send.
            link.setWriteTimeout(.none);
            conn.arm(options.write_timeout_ms);
            if (ex.resp.head) |p| try w.writeAll(p[0..ex.resp.head_len]);
            if (ex.resp.body) |p| try w.writeAll(p[0..@intCast(ex.resp.body_len)]);
            try w.flush();
            conn.disarm();
            link.setWriteTimeout(inactivity(options.write_timeout_ms));
        }
        // The response is out. A pump still waiting on credit has a body
        // Dart did not finish reading.
        const body_unread = stopPump(ioOf(ex), &pump);

        if (!keep_alive or ex.resp.close_after) {
            // The client may still be sending the body (RFC 9112 9.6).
            if (body_unread) lingeringClose(link);
            return;
        }
        // A body Dart did not finish reading is still on the wire. It is
        // drained so the connection can carry the next request. One that
        // discardBody leaves there ends the connection.
        if (body_unread and !discardBody(link, body_reader, content_length, options.body_timeout_ms)) {
            lingeringClose(link);
            return;
        }
    }
    return takenOver(c);
}

/// Runs a connection Dart took over to its end. error.Parked when the
/// wait for the peer ended the task.
fn takenOver(c: *Connection) error{Parked}!void {
    switch (c.phase) {
        .request => unreachable,
        .web_socket => try pumpWebSocket(&c.link, &c.ex),
        .raw => try pumpRaw(&c.link, &c.ex),
    }
}

/// Stops the request body pump, if one runs. True when it left part of
/// the body unread.
fn stopPump(io: std.Io, pump: *?std.Io.Future(bool)) bool {
    const p = if (pump.*) |*p| p else return false;
    const unread = !p.cancel(io);
    pump.* = null;
    return unread;
}

/// Reads and drops the rest of a request body Dart did not read. False
/// for a body with no Content-Length or one over `max_discard`, and when
/// the read fails.
fn discardBody(link: *Link, body_reader: ?*std.Io.Reader, content_length: ?u64, timeout_ms: u32) bool {
    const len = content_length orelse return false;
    if (len > max_discard) return false;
    const br = body_reader orelse return false;
    link.setReadTimeout(inactivity(timeout_ms));
    _ = br.discardRemaining() catch return false;
    return true;
}

fn pushInbound(ex: *Exchange, chunk: *Chunk) void {
    ex.in_pending += 1;
    ex.in.push(&chunk.node);
    postExchangeEvent(ex);
}

/// Reads a streamed request body chunk by chunk into Dart's inbound queue,
/// at most `in_credit` chunks ahead of Dart. Returns true when the body
/// was read to its end. Returns false when the read failed, or when a
/// cancel or an abort stopped it with the rest of the body unread.
///
/// It reads the socket while the exchange is parked, so it also reports
/// a peer that hung up, as the peer watcher does for a request without a
/// streamed body.
fn pumpRequestBody(br: *std.Io.Reader, link: *Link, ex: *Exchange, content_length: ?u64) bool {
    const gpa = ex.reactor.gpa;
    var remaining: ?u64 = content_length;
    while (true) {
        if (!waitCredit(ex)) return false;
        const chunk = gpa.create(Chunk) catch return false;
        const buf = dart_bytes.alloc(u8, in_chunk_size) catch {
            gpa.destroy(chunk);
            return false;
        };
        const read = br.readSliceShort(buf);
        if (ex.upgraded) {
            // Dart takes only WebSocket messages from here on. The
            // connection task drops what is queued and the rest of the body.
            dart_bytes.free(buf);
            gpa.destroy(chunk);
            // A short read is the end of the body, or of the connection.
            const got = read catch return false;
            if (remaining) |left| return got == left;
            return got < in_chunk_size;
        }
        const got = read catch {
            dart_bytes.free(buf);
            gpa.destroy(chunk);
            if (link.readCanceled()) return false;
            if (link.readError() != null) ex.view.peer_gone = 1;
            pushLastInbound(ex, false);
            return false;
        };
        if (got == 0) {
            dart_bytes.free(buf);
            gpa.destroy(chunk);
            // EOF before the declared length is a truncated body, not an
            // end. The chunked decoder reports its own truncation as an
            // error above.
            const complete = if (remaining) |left| left == 0 else true;
            if (!complete) ex.view.peer_gone = 1;
            pushLastInbound(ex, complete);
            return complete;
        }
        if (remaining) |left| remaining = left - @min(left, got);
        // A chunk's buffer is as long as its data. Only the last read of
        // a body comes short.
        const data = dart_bytes.realloc(buf, got) catch {
            dart_bytes.free(buf);
            gpa.destroy(chunk);
            return false;
        };
        chunk.* = .{ .ptr = data.ptr, .len = got };
        pushInbound(ex, chunk);
    }
}

/// Waits until Dart has taken enough inbound chunks for another, or the
/// connection is closed. False on the close.
fn waitCredit(ex: *Exchange) bool {
    while (ex.in_pending >= in_credit) {
        const bits = ex.signals.waitFor(ioOf(ex), Signals.credit | Signals.closed) catch return false;
        if (bits & Signals.closed != 0) return false;
        ex.signals.clear(Signals.credit);
    }
    return true;
}

/// Writes one of Dart's outbound chunks. A failed write is reported once,
/// through the view and an event, and every chunk after it is dropped
/// until Dart reacts. True when the chunk went out.
fn writeOutbound(ex: *Exchange, w: *std.Io.Writer, chunk: *const Chunk, chunked: bool) bool {
    if (ex.view.write_failed != 0) return false;
    writeChunk(w, chunk.ptr.?[0..chunk.len], chunked) catch {
        ex.view.write_failed = 1;
        postExchangeEvent(ex);
        return false;
    };
    ex.view.chunks_written += 1;
    return true;
}

/// Writes the outbound chunks Dart hands over until the last one. Returns
/// true when the message finished and the connection can go on, false
/// when it must close.
///
/// With `watch`, a watcher reads the socket meanwhile once the handler
/// asked for `cancelled`, as park's does. Without it a body pump reads
/// the socket.
fn pumpResponseBody(link: *Link, ex: *Exchange, w: *std.Io.Writer, watch: bool) bool {
    const io = ioOf(ex);
    var watcher: ?std.Io.Future(void) = null;
    defer if (watcher) |*wt| wt.cancel(io);
    while (true) {
        while (ex.out.pop()) |node| {
            const chunk: *Chunk = @fieldParentPtr("node", node);
            defer ex.reactor.gpa.destroy(chunk);
            defer if (chunk.ptr) |p| dart_bytes.free(p[0..chunk.len]);
            if (chunk.last) {
                if (!chunk.ok or ex.view.write_failed != 0) return false;
                if (ex.resp.chunked) w.writeAll("0\r\n\r\n") catch return false;
                w.flush() catch return false;
                return true;
            }
            if (writeOutbound(ex, w, chunk, ex.resp.chunked)) postExchangeEvent(ex);
        }
        var wanted = Signals.out_ready;
        if (watch and watcher == null) {
            if (ex.signals.isSet(Signals.watch)) {
                link.setReadTimeout(.none);
                watcher = io.concurrent(peerWatcher, .{ link, ex }) catch null;
            } else {
                wanted |= Signals.watch;
            }
        }
        _ = ex.signals.waitFor(io, wanted) catch return false;
        ex.signals.clear(Signals.out_ready);
    }
}

/// Tells Dart that the response it streams failed, once.
fn failStream(ex: *Exchange) void {
    if (ex.view.write_failed != 0) return;
    ex.view.write_failed = 1;
    postExchangeEvent(ex);
}

/// A hijacked connection, bytes both ways between the socket and Dart's
/// chunk queues with no framing. This task reads, and a writer task runs
/// while chunks wait. It ends once Dart closed its sink and the rest is
/// out, or Dart aborts. The socket closes when this returns.
fn pumpRaw(link: *Link, ex: *Exchange) error{Parked}!void {
    try pumpTakenOver(link, ex, rawReader);
    // An abort drops what is queued. A forced server close does not abort
    // a sink Dart closed, so the sink's bytes and its end still go out.
    if (!ex.aborted) writeLast(ex);
    endWriters(ex);
    freeChunks(ex.reactor.gpa, &ex.out);
    // The last event. Dart drops its reference to the view on it, so the
    // frame is free to die once this returns.
    postLastEvent(ex);
}

/// Pushes what the socket has, as it comes, at most `in_credit` chunks
/// ahead of Dart. A last chunk marks a clean EOF or a read error.
fn rawReader(link: *Link, ex: *Exchange) error{Parked}!void {
    const rd = link.reader;
    while (true) {
        if (!waitCredit(ex)) return;
        link.awaitInput() catch |err| {
            if (err == error.Parked) return error.Parked;
            if (!link.readCanceled()) pushLastInbound(ex, err == error.EndOfStream);
            return;
        };
        const avail = rd.buffered();
        const n = @min(avail.len, in_chunk_size);
        const chunk = ex.reactor.gpa.create(Chunk) catch return;
        const data = dart_bytes.dupe(u8, avail[0..n]) catch {
            ex.reactor.gpa.destroy(chunk);
            return;
        };
        rd.toss(n);
        chunk.* = .{ .ptr = data.ptr, .len = n };
        pushInbound(ex, chunk);
    }
}

fn pushLastInbound(ex: *Exchange, ok: bool) void {
    const chunk = ex.reactor.gpa.create(Chunk) catch return;
    chunk.* = .{ .ptr = null, .len = 0, .last = true, .ok = ok };
    pushInbound(ex, chunk);
}

/// Writes the chunks Dart queued. The last one, Dart's sink close,
/// flushes and ends the connection. A failed write is reported once and
/// the rest is dropped until Dart reacts. Short of the last chunk, the
/// writer ends once the queue is empty, and the next chunk starts another.
fn rawWriter(w: *std.Io.Writer, ex: *Exchange) void {
    // Nothing waits between the look that finds the queue empty and the
    // end, so a later chunk finds no writer and starts another.
    while (ex.out.pop()) |node| {
        const chunk: *Chunk = @fieldParentPtr("node", node);
        defer ex.reactor.gpa.destroy(chunk);
        defer if (chunk.ptr) |p| dart_bytes.free(p[0..chunk.len]);
        if (chunk.last) {
            if (ex.view.write_failed == 0) w.flush() catch {};
            endTakenOver(ex);
            return;
        }
        if (writeOutbound(ex, w, chunk, false) and !ex.sink_closed) postExchangeEvent(ex);
    }
}

/// What a WebSocket and a raw connection share. This task runs `read`
/// until the peer ends or the connection is over. A writer task runs while
/// Dart's output waits, and ends once it is out. Returns once the
/// connection is over. After that only writeLast starts a writer.
fn pumpTakenOver(link: *Link, ex: *Exchange, comptime read: fn (*Link, *Exchange) error{Parked}!void) error{Parked}!void {
    link.setReadTimeout(.none);
    link.clearReadError();
    ex.writer = link.writer;
    ex.link = link;
    // What Dart queued before the connection was this task's.
    _ = startWriter(ex);
    // The peer may have nothing to say for long. The read parks the
    // connection then, and takes the buffers again once there is input.
    link.giveBuffers();
    ex.reading = true;
    // A close before this point found no read to stop.
    if (!ex.signals.isSet(Signals.closed)) read(link, ex) catch |err| {
        ex.reading = false;
        return err;
    };
    ex.reading = false;
    // The writer sets `closed` once the last of the output is out, a
    // WebSocket's close frame or the end of a raw connection's sink. An
    // abort, a dead peer or a failed write sets it at once. The reactor's
    // end cancels the task once, and the read takes that cancel, so then
    // the task does not wait.
    if (!ex.reactor.destroying) _ = ex.signals.waitFor(ioOf(ex), Signals.closed) catch {};
    ex.signals.set(ioOf(ex), Signals.closed);
}

/// Ends a writer that still runs, and takes the connection off the
/// reactor's list.
fn endWriters(ex: *Exchange) void {
    ex.writers.cancel(ioOf(ex));
    if (ex.writer_wanted) {
        ex.reactor.writers_wanted.remove(&ex.writer_wanted_node);
        ex.writer_wanted = false;
    }
}

/// Writes out what Dart queued before the end, through the running
/// writer or a new one, unless a write failed. Waits up to
/// last_write_wait_ms for it. A forced server close queues the last of
/// it right before the end, and no tick comes to start a writer for it.
/// The wait covers a WebSocket's close frame, not the peer's answer.
fn writeLast(ex: *Exchange) void {
    if (ex.view.write_failed != 0) return;
    if (!ex.writing and !spawnWriter(ex)) return;
    const io = ioOf(ex);
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    _ = ex.signals.waitForTimeout(io, Signals.out_written, millis(last_write_wait_ms)) catch {};
}

/// A WebSocket connection. This task reads the peer's frames. A writer
/// task runs while frames wait to go out, and ends once they are out. It
/// all stops when the close handshake is over, the peer is gone, or Dart
/// aborts. The socket closes when this returns.
fn pumpWebSocket(link: *Link, ex: *Exchange) error{Parked}!void {
    try pumpTakenOver(link, ex, wsReader);
    // A forced server close queues its close frame right before the abort.
    writeLast(ex);
    endWriters(ex);
    // Dart takes what is queued for it at its next tick, the close among
    // it. The frame holds on for that, unless Dart let go already or the
    // reactor ends, when no tick comes.
    var rounds: u32 = 0;
    while (!ex.aborted and !ex.reactor.destroying and !ex.in.isEmpty() and rounds < 10) : (rounds += 1) {
        _ = ex.signals.waitForTimeout(ioOf(ex), Signals.credit, millis(ws_drain_wait_ms / 10)) catch |err| {
            if (err == error.Canceled) break;
        };
        ex.signals.clear(Signals.credit);
    }
    // What Dart queued after the end, which no writer takes.
    freeChunks(ex.reactor.gpa, &ex.out);
    postLastEvent(ex);
}

/// Reads the peer's frames. Answers pings, counts pongs, assembles
/// messages, checks text, and hands each message to Dart. Stops at the
/// peer's close frame, which it echoes, at the end of the connection, or
/// at a violation, which it answers with a close frame. The writer learns
/// through `peer_close` that nothing more comes.
fn wsReader(link: *Link, ex: *Exchange) error{Parked}!void {
    try wsRead(link, ex);
    ex.signals.set(ioOf(ex), Signals.peer_close);
}

fn wsRead(link: *Link, ex: *Exchange) error{Parked}!void {
    const rd = link.reader;
    const message = &ex.ws_message;
    const max: u64 = ex.resp.ws_max_message;
    const terms = ex.resp.ws_terms;
    // The inflater carries the peer's context from message to message,
    // so it outlives a task that ends while the connection is parked.
    if (terms.enabled and ex.ws_inflater == null) {
        ex.ws_inflater = .{ .strm = undefined };
        ex.ws_inflater.?.init(terms) catch {
            ex.ws_inflater = null;
            return wsFail(ex, 1011, "Out of memory");
        };
    }
    while (true) {
        link.awaitInput() catch |err| {
            if (err == error.Parked) return error.Parked;
            return wsReadEnded(link, ex);
        };
        const result = readFrameHead(rd, ex.ws_message_opcode != null, max, terms.enabled) catch return wsReadEnded(link, ex);
        const head = switch (result) {
            .head => |h| h,
            .violation => |v| return wsFail(ex, v.code, v.reason),
        };
        if (head.opcode.isControl()) {
            var buf: [ws_control_max]u8 = undefined;
            const payload = buf[0..@intCast(head.len)];
            rd.readSliceAll(payload) catch return wsReadEnded(link, ex);
            unmask(payload, head.mask);
            switch (head.opcode) {
                .ping => if (!ex.ws_close_sent) pushOutbound(ex, .pong, payload),
                .pong => ex.view.ws_pongs +%= 1,
                .close => return wsPeerClose(ex, payload),
                else => unreachable,
            }
            continue;
        }
        if (message.items.len + head.len > max) return wsFail(ex, 1009, "Message too big");
        const opcode = ex.ws_message_opcode orelse head.opcode;
        if (ex.ws_message_opcode == null) ex.ws_message_compressed = head.rsv1;
        ex.ws_message_opcode = opcode;
        const len: usize = @intCast(head.len);
        message.ensureUnusedCapacity(dart_bytes, len) catch return wsFail(ex, 1011, "Out of memory");
        const slot = message.unusedCapacitySlice()[0..len];
        rd.readSliceAll(slot) catch return wsReadEnded(link, ex);
        unmask(slot, head.mask);
        message.items.len += len;
        if (!head.fin) continue;
        ex.ws_message_opcode = null;
        // A compressed message is inflated into `ws_inflated`, and
        // `message` keeps its capacity for the next one.
        const whole: *std.ArrayListUnmanaged(u8) = if (ex.ws_message_compressed) blk: {
            message.appendSlice(dart_bytes, &deflate_tail) catch return wsFail(ex, 1011, "Out of memory");
            ex.ws_inflater.?.decompress(dart_bytes, message.items, &ex.ws_inflated, max) catch |err| return switch (err) {
                error.TooBig => wsFail(ex, 1009, "Message too big"),
                error.Corrupt => wsFail(ex, 1007, "Invalid compressed data"),
                error.OutOfMemory => wsFail(ex, 1011, "Out of memory"),
            };
            if (terms.client_no_context_takeover) ex.ws_inflater.?.reset();
            message.clearRetainingCapacity();
            break :blk &ex.ws_inflated;
        } else message;
        if (opcode == .text and !std.unicode.utf8ValidateSlice(whole.items)) return wsFail(ex, 1007, "Text is not valid UTF-8");
        if (ex.ws_close_sent) {
            whole.clearRetainingCapacity();
            continue;
        }
        if (!waitCredit(ex)) return;
        const kind: WsKind = if (opcode == .text) .text else .binary;
        if (whole.items.len == 0) {
            pushWsInbound(ex, kind, null, 0);
            continue;
        }
        const owned = whole.toOwnedSlice(dart_bytes) catch return wsFail(ex, 1011, "Out of memory");
        pushWsInbound(ex, kind, owned.ptr, owned.len);
    }
}

/// The connection ended, or the read was cancelled, inside a frame.
fn wsReadEnded(link: *Link, ex: *Exchange) void {
    if (link.readCanceled()) return;
    wsDropped(ex);
}

/// The connection ended without a close frame. Dart hears 1006, unless a
/// close of this side's was on its way, and the connection ends.
fn wsDropped(ex: *Exchange) void {
    if (!ex.ws_close_sent) pushWsInbound(ex, .dropped, null, 0);
    ex.signals.set(ioOf(ex), Signals.closed);
}

/// The peer's close frame. A code is two bytes and one the peer may send,
/// and a reason is UTF-8. The code goes back in a close frame, and Dart
/// gets the code and the reason.
fn wsPeerClose(ex: *Exchange, payload: []const u8) void {
    if (payload.len == 1) return wsFail(ex, 1002, "A close code is two bytes");
    if (payload.len >= 2) {
        const code = std.mem.readInt(u16, payload[0..2], .big);
        if (!isValidCloseCode(code)) {
            var buf: [32]u8 = undefined;
            const reason: []const u8 = std.fmt.bufPrint(&buf, "Close code {d}", .{code}) catch "Close code";
            return wsFail(ex, 1002, reason);
        }
        if (!std.unicode.utf8ValidateSlice(payload[2..])) return wsFail(ex, 1007, "Close reason is not valid UTF-8");
    }
    // Either the peer answered this side's close, or it closes first and
    // gets its code back.
    if (ex.ws_close_sent) return;
    ex.ws_close_sent = true;
    pushOutbound(ex, .close, payload[0..@min(payload.len, 2)]);
    pushWsInboundCopy(ex, .close, payload);
}

/// Answers a violation with a close frame carrying `code`, tells Dart,
/// and stops reading. It does not wait for the peer's answer.
fn wsFail(ex: *Exchange, code: u16, reason: []const u8) void {
    if (ex.ws_close_sent) return;
    ex.ws_close_sent = true;
    var payload: [2 + ws_control_max]u8 = undefined;
    std.mem.writeInt(u16, payload[0..2], code, .big);
    const n = @min(reason.len, ws_control_max - 2);
    @memcpy(payload[2 .. 2 + n], reason[0..n]);
    pushOutbound(ex, .close, payload[0 .. 2 + n]);
    pushWsInboundCopy(ex, .failed, payload[0 .. 2 + n]);
}

/// Queues a frame for the writer, with its own copy of `payload`.
fn pushOutbound(ex: *Exchange, opcode: WsOpcode, payload: []const u8) void {
    const chunk = ex.reactor.gpa.create(Chunk) catch return;
    var ptr: ?[*]u8 = null;
    if (payload.len > 0) {
        const data = dart_bytes.dupe(u8, payload) catch {
            ex.reactor.gpa.destroy(chunk);
            return;
        };
        ptr = data.ptr;
    }
    chunk.* = .{ .ptr = ptr, .len = payload.len, .kind = @backingInt(opcode) };
    ex.out.push(&chunk.node);
    _ = startWriter(ex);
}

/// Hands Dart a message it frees with relic_free, or an empty one.
fn pushWsInbound(ex: *Exchange, kind: WsKind, ptr: ?[*]u8, len: usize) void {
    const chunk = ex.reactor.gpa.create(Chunk) catch {
        if (ptr) |p| dart_bytes.free(p[0..len]);
        return;
    };
    chunk.* = .{ .ptr = ptr, .len = len, .kind = @backingInt(kind) };
    pushInbound(ex, chunk);
}

fn pushWsInboundCopy(ex: *Exchange, kind: WsKind, payload: []const u8) void {
    if (payload.len == 0) return pushWsInbound(ex, kind, null, 0);
    const data = dart_bytes.dupe(u8, payload) catch return;
    pushWsInbound(ex, kind, data.ptr, data.len);
}

/// Writes what is queued for the peer: Dart's messages and pings, the
/// pongs, and a close frame, which is the last. After it the writer waits
/// ws_close_wait_ms at most for the peer's own close frame, and the
/// connection ends. Short of that, it ends once the queue is empty, and
/// the next frame starts another.
fn wsWriter(w: *std.Io.Writer, ex: *Exchange) void {
    const gpa = ex.reactor.gpa;
    const terms = ex.resp.ws_terms;
    var deflater: ?Deflater = if (terms.enabled) .{ .strm = undefined } else null;
    if (deflater) |*d| d.init(terms) catch return writeFailed(ex);
    defer if (deflater) |*d| d.deinit();
    var compressed: std.ArrayListUnmanaged(u8) = .empty;
    defer compressed.deinit(gpa);
    while (true) {
        while (ex.out.pop()) |node| {
            const chunk: *Chunk = @fieldParentPtr("node", node);
            defer ex.reactor.gpa.destroy(chunk);
            defer if (chunk.ptr) |p| dart_bytes.free(p[0..chunk.len]);
            const payload: []const u8 = if (chunk.ptr) |p| p[0..chunk.len] else "";
            const opcode: WsOpcode = @fromBackingInt(@intCast(@as(u4, @truncate(chunk.kind))));
            // A data message at or over the threshold goes out compressed.
            // An empty one never does: deflate makes it longer.
            const compress = deflater != null and !opcode.isControl() and payload.len > 0 and payload.len >= terms.threshold;
            if (compress) {
                deflater.?.compress(gpa, payload, &compressed) catch return writeFailed(ex);
                if (terms.server_no_context_takeover) deflater.?.reset();
            }
            writeFrame(w, opcode, if (compress) compressed.items else payload, compress) catch return writeFailed(ex);
            if (opcode != .close) continue;
            w.flush() catch return writeFailed(ex);
            ex.signals.set(ioOf(ex), Signals.out_written);
            _ = ex.signals.waitForTimeout(ioOf(ex), Signals.peer_close, millis(ws_close_wait_ms)) catch {};
            endTakenOver(ex);
            return;
        }
        w.flush() catch return writeFailed(ex);
        // A frame queued while the flush was out goes in this run. Nothing
        // waits between this look and the end, so a later one finds no
        // writer and starts another.
        if (ex.out.isEmpty()) return;
    }
}

/// Starts a writer for what is in `ex.out`. Not while one runs, before the
/// connection is the task's, or once it is over. Returns whether it
/// started one.
pub fn startWriter(ex: *Exchange) bool {
    if (ex.signals.isSet(Signals.closed)) return false;
    return spawnWriter(ex);
}

/// startWriter, but also once the connection is over.
fn spawnWriter(ex: *Exchange) bool {
    if (ex.writing or ex.out.isEmpty()) return false;
    const w = ex.writer orelse return false;
    ex.writing = true;
    ex.signals.clear(Signals.out_written);
    ex.writers.concurrent(ioOf(ex), writeOutput, .{ w, ex }) catch {
        ex.writing = false;
        writeFailed(ex);
        return false;
    };
    return true;
}

/// A writer task. Once the connection's writer is done, the next output
/// starts another.
fn writeOutput(w: *std.Io.Writer, ex: *Exchange) void {
    defer ex.writing = false;
    defer ex.signals.set(ioOf(ex), Signals.out_written);
    if (ex.link) |link| link.beginWrite();
    defer if (ex.link) |link| link.endWrite();
    if (ex.upgraded) wsWriter(w, ex) else rawWriter(w, ex);
}

/// Lists the exchange for a writer, which the reactor's next tick starts.
/// Dart queues output outside any task, where none can be spawned.
pub fn wantWriter(ex: *Exchange) void {
    if (ex.writing or ex.writer_wanted or ex.writer == null or ex.signals.isSet(Signals.closed)) return;
    ex.writer_wanted = true;
    ex.reactor.writers_wanted.append(&ex.writer_wanted_node);
}

/// A WebSocket's write failed, so the peer stopped reading, or no writer
/// could start. The connection ends, and Dart hears of it at the last
/// event: 1006 on a WebSocket, an error at the end of a raw connection's
/// stream.
fn writeFailed(ex: *Exchange) void {
    ex.view.write_failed = 1;
    endTakenOver(ex);
}

/// Ends a WebSocket or a raw connection from outside its read. Sets
/// `closed`, and the first call while the read runs ends it.
pub fn endTakenOver(ex: *Exchange) void {
    ex.signals.set(ioOf(ex), Signals.closed);
    const link = ex.link orelse return;
    const c: *Connection = @fieldParentPtr("conn", link.conn);
    if (!ex.reading) {
        // No read to stop. A parked connection starts its task for the
        // end.
        unparkConn(c);
        return;
    }
    ex.reading = false;
    // The read ends as if the peer had nothing more to say. The write side
    // stays open for what is still to go out. The system call is made
    // here and not through `io`. Dart's calls come here too, and io_uring
    // runs a shutdown on a worker thread while this thread runs the tasks
    // that are ready. The connection's task would close the socket then,
    // before the worker looks the descriptor up, and the number could be
    // another connection's by that time.
    zio.os.net.shutdown(c.stream.socket.handle, .receive) catch {};
}

fn writeChunk(w: *std.Io.Writer, data: []const u8, chunked: bool) !void {
    if (chunked) {
        try w.print("{x}\r\n", .{data.len});
        try w.writeAll(data);
        try w.writeAll("\r\n");
    } else {
        try w.writeAll(data);
    }
    try w.flush();
}

/// Frees whatever Dart still pushes after an abort, until its last chunk.
/// Dart always pushes a last chunk once it started streaming, so this
/// returns.
fn drainOutbound(ex: *Exchange) void {
    if (!ex.resp_streamed) return;
    while (true) {
        while (ex.out.pop()) |node| {
            const chunk: *Chunk = @fieldParentPtr("node", node);
            const last = chunk.last;
            if (chunk.ptr) |p| dart_bytes.free(p[0..chunk.len]);
            ex.reactor.gpa.destroy(chunk);
            if (last) return;
        }
        _ = ex.signals.waitFor(ioOf(ex), Signals.out_ready) catch return;
        ex.signals.clear(Signals.out_ready);
    }
}

fn freeChunks(gpa: std.mem.Allocator, queue: *Fifo) void {
    while (queue.pop()) |node| {
        const chunk: *Chunk = @fieldParentPtr("node", node);
        if (chunk.ptr) |p| dart_bytes.free(p[0..chunk.len]);
        gpa.destroy(chunk);
    }
}

/// Waits for Dart to answer the exchange.
///
/// Dart holds a pointer into the task's stack frame until it responds. A
/// cancel reaches this wait only from relic_reactor_destroy, after Dart
/// aborted every exchange it still held, so the frame can die then.
///
/// A handler that asks for `cancelled` makes Dart set `watch`. From then
/// on a watcher task reads the socket, so a peer that hangs up or resets
/// the connection is noticed and reported while the handler still runs.
/// Nothing is spent on requests whose handler never asks.
fn park(link: *Link, ex: *Exchange, pumping: bool) !void {
    if (ex.signals.isSet(Signals.done)) return;
    const io = ioOf(ex);
    // A body pump reads the socket already, and reports the peer going
    // away itself.
    if (pumping) {
        _ = try ex.signals.waitFor(io, Signals.done);
        return;
    }
    const bits = try ex.signals.waitFor(io, Signals.done | Signals.watch);
    if (bits & Signals.done != 0) return;
    link.setReadTimeout(.none);
    var watcher: ?std.Io.Future(void) = io.concurrent(peerWatcher, .{ link, ex }) catch null;
    defer if (watcher) |*wt| wt.cancel(io);
    _ = try ex.signals.waitFor(io, Signals.done);
}

/// Reads into the connection's buffer while the task waits for Dart. EOF
/// means the peer hung up, and it may still read the response. A failed
/// read means it reset the connection, which fails a streamed response
/// as well. Data means a pipelined request, which stays buffered for the
/// next receiveHead. A cancel from the task ends it either way.
fn peerWatcher(link: *Link, ex: *Exchange) void {
    link.reader.fillMore() catch |err| {
        if (err != error.EndOfStream) {
            if (link.readCanceled()) return;
            ex.peer_reset = true;
            if (ex.resp_streamed) ex.view.write_failed = 1;
        }
        ex.view.peer_gone = 1;
        postExchangeEvent(ex);
    };
}
