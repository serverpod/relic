//! relic_native: zio + std.http.Server driven from the Dart isolate's own
//! thread. One reactor per isolate, ticked by Dart, and one acceptor
//! thread per server group, handing connections to the least-loaded
//! reactor.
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
const builtin = @import("builtin");
const zio = @import("zio");
const tls = @import("ztls");
const z = @import("zlib");
const dart = @import("dart_dl");
const pem_key = @import("pem_key.zig");
const header_names = @import("header_names.zig");
const name_lookup = @import("name_lookup.zig");

const max_head = 16 * 1024;
const max_headers = 128;
/// How long an accept waits before the loop looks at the stop flag again.
/// A stop pokes the acceptor awake (pokeAcceptor), so this only matters
/// when the poke's SYN was dropped.
const accept_timeout_ms = 1000;
/// How long the acceptor waits after an accept failed for want of a
/// descriptor or a buffer, before it tries again. nginx waits 500 ms.
const accept_backoff_ms = 100;
/// Accepts that failed for want of a descriptor or a buffer and were
/// retried.
var accept_shortages = std.atomic.Value(u32).init(0);
/// Bytes per inbound chunk of a streamed request body.
const in_chunk_size = 64 * 1024;
/// Chunks the task reads ahead of Dart on a streamed request body.
const in_credit = 4;
/// The task drains an unread body up to this many bytes to keep the
/// connection, and closes it beyond that.
const max_discard = 4 << 20;
/// The largest payload of a WebSocket control frame (RFC 6455 5.5).
const ws_control_max = 125;
/// How long a close frame this side sent waits for the peer's answer
/// before the connection ends anyway.
const ws_close_wait_ms = 2000;
/// How long a WebSocket frame about to die waits for Dart to take the
/// messages still queued for it, the peer's close among them.
const ws_drain_wait_ms = 1000;
/// How long the end of a WebSocket or raw connection waits for a writer
/// to get Dart's last output out.
const last_write_wait_ms = 1000;

/// What the waiter's pipe and the POSIX-only tests need from libc. The
/// pipe is polled next to the loop's handle, which std.Io cannot do. Not
/// used on Windows, where a socket is not a C runtime descriptor and
/// `close` aborts the process.
const libc = struct {
    extern "c" fn pipe(fds: *[2]c_int) c_int;
    extern "c" fn socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
    extern "c" fn connect(fd: c_int, addr: *const anyopaque, len: u32) c_int;
    extern "c" fn write(fd: c_int, buf: [*]const u8, len: usize) isize;
    extern "c" fn read(fd: c_int, buf: [*]u8, len: usize) isize;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
};

// FFI-visible layout, mirrored by Dart structs in lib/src/bindings.dart.
// test/bindings_layout_test.dart holds the Dart structs to their sizes.

pub const Options = extern struct {
    /// Reactors a server accepts. More than this many fail to attach.
    reactor_capacity: u32,
    backlog: u32,
    /// Connections accepted at once. 0 means no limit. Above it the accept
    /// loop waits, and the kernel backlog holds the rest.
    max_connections: u32,
    max_inline_body: u64,
    /// Waiting for the first byte of a request on a connection. 0 = none.
    idle_timeout_ms: u32,
    /// From the first byte of a request to the end of its head. 0 = none.
    header_timeout_ms: u32,
    /// Inactivity while reading a request body. 0 = none.
    body_timeout_ms: u32,
    /// Inactivity while writing a response. 0 = none.
    write_timeout_ms: u32,
    /// IPV6_V6ONLY on an IPv6 listener, which then refuses IPv4 clients.
    v6_only: bool,
};

/// PEM text for an HTTPS server, read during relic_server_bind and not
/// kept.
pub const TlsPem = extern struct {
    certificate_chain: [*]const u8,
    certificate_chain_len: usize,
    private_key: [*]const u8,
    private_key_len: usize,
    /// The password of an encrypted private key, UTF-8. Null for a key in
    /// the clear.
    password: ?[*]const u8,
    password_len: usize,
    /// The CA certificates a client certificate must chain to. Set, the
    /// handshake requires a client certificate. Null asks for none.
    client_authorities: ?[*]const u8,
    client_authorities_len: usize,
};

/// Why relic_server_bind returned null. Mirrored by `_BindFailure` in
/// lib/src/native_adapter.dart.
pub const BindFailure = enum(u8) {
    none = 0,
    /// The address could not be bound, or the server could not start.
    bind = 1,
    /// The chain has no certificate, or one that is expired, unreadable or
    /// shares a subject with another.
    certificate_chain = 2,
    /// Not a PKCS#8, SEC 1 or PKCS#1 key of a kind ztls signs with, or
    /// one encrypted in a form pem_key.zig does not read.
    private_key = 3,
    /// The client authorities hold no certificate, or one that is expired,
    /// unreadable, not a CA or shares a subject with another.
    client_authorities = 4,
    /// A join with other TLS settings than the group was bound with.
    tls_mismatch = 5,
    /// The private key is encrypted and the password is missing or wrong,
    /// or a password came with a key in the clear.
    password = 6,
};

pub const HeaderSlot = extern struct {
    name_off: u32,
    /// The id of the name in header_names.zig, or -1 for a name outside
    /// the table. The name runs from `name_off` to the colon.
    name_id: i32,
    value_off: u32,
    value_len: u32,
};

/// What Dart sees. Offsets are into `head`.
pub const ExchangeView = extern struct {
    method: u8, // see dartMethod
    version: u8, // 0 = HTTP/1.0, 1 = HTTP/1.1
    keep_alive: u8,
    remote_family: u8, // 4 or 6
    remote_port: u16,
    local_port: u16,
    remote_addr: [16]u8, // 4 or 16 bytes, network order
    head: [*]const u8,
    head_len: u32,
    target_off: u32,
    target_len: u32,
    header_count: u32,
    headers: [*]const HeaderSlot,
    body: ?[*]const u8,
    /// Inline body length, or the declared length of a streamed body, or
    /// 0 for a chunked one.
    body_len: u64,
    /// The peer watcher or pumpRequestBody sets this when the connection
    /// reached EOF or a body read failed while the exchange was parked.
    /// Dart completes `cancelled` on it.
    peer_gone: u8 = 0,
    /// The body was not read inline. Dart pulls it with relic_read_chunk.
    body_streamed: u8 = 0,
    /// A write of the streamed response failed. Dart stops feeding it.
    write_failed: u8 = 0,
    /// Outbound chunks written so far, for Dart's flow control.
    chunks_written: u32 = 0,
    /// The connection's write buffer while it is empty. Dart encodes a
    /// response that fits straight into it and answers with
    /// relic_respond_inline. Null when the buffer holds bytes.
    scratch: ?[*]u8 = null,
    scratch_cap: u32 = 0,
    /// Pong frames received, for Dart's ping timer.
    ws_pongs: u32 = 0,
    /// Offset in the response head of the 29-byte Date value Dart left
    /// for this side to stamp at send time, 0 when the response carries
    /// its own Date.
    date_off: u32 = 0,
};

/// The bytes of an IMF-fixdate (RFC 9110 5.6.7).
const http_date_len = 29;

// test/bindings_layout_test.dart records the same size for the Dart
// struct, so a field added on one side alone fails there or here.
test "ExchangeView: the size the Dart binding records" {
    try std.testing.expectEqual(104, @sizeOf(ExchangeView));
}

pub const Stats = extern struct {
    /// Connections with a request in flight.
    active: u32,
    /// Keep-alive connections waiting for their next request.
    idle: u32,
    /// The lowest attached reactor slot. That isolate reports the shared
    /// counts and the others report zero, so a sum over isolates is one
    /// snapshot.
    first_attached: u32,
};

/// Returned in `Stats.first_attached` when no reactor is attached.
pub const no_slot: u32 = std.math.maxInt(u32);

const Node = struct {
    next: std.atomic.Value(?*Node) = .init(null),
};

/// Intrusive MPSC queue (Vyukov), for what crosses from the acceptor
/// thread to a reactor. Producers on any thread, one consumer.
const Mpsc = struct {
    head: std.atomic.Value(*Node), // producers swap here
    tail: *Node, // consumer only
    stub: Node = .{},

    fn init(self: *Mpsc) void {
        self.* = .{ .head = .init(&self.stub), .tail = &self.stub };
    }

    fn push(self: *Mpsc, n: *Node) void {
        n.next.store(null, .monotonic);
        const prev = self.head.swap(n, .acq_rel);
        prev.next.store(n, .release);
    }

    fn pop(self: *Mpsc) ?*Node {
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
const Fifo = struct {
    head: ?*Node = null,
    tail: ?*Node = null,

    fn push(self: *Fifo, n: *Node) void {
        n.next.store(null, .monotonic);
        if (self.tail) |t| t.next.store(n, .monotonic) else self.head = n;
        self.tail = n;
    }

    fn pop(self: *Fifo) ?*Node {
        const n = self.head orelse return null;
        self.head = n.next.load(.monotonic);
        if (self.head == null) self.tail = null;
        return n;
    }

    fn isEmpty(self: *const Fifo) bool {
        return self.head == null;
    }
};

/// One piece of a streamed body, in either direction. The data buffer is
/// `len` of `dart_bytes`. Dart allocates an outbound one with relic_alloc
/// and hands it over. The task allocates an inbound one, and Dart frees
/// it with relic_free.
const Chunk = struct {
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

/// An accepted socket on its way from the acceptor thread to a reactor.
const Incoming = struct {
    node: Node = .{},
    stream: zio.net.Stream,
};

/// Lives on the connection task's stack for one request.
const Exchange = struct {
    view: ExchangeView,
    node: Node = .{},
    reactor: *Reactor,
    // The relic_respond functions, relic_abort, relic_hijack and
    // relic_ws_upgrade set the answer before `done`.
    /// Status line, headers and CRLF, encoded by Dart into the first
    /// `resp_head_len` of `resp_head_cap` bytes. Owned here.
    resp_head: ?[*]u8 = null,
    resp_head_cap: u32 = 0,
    resp_head_len: u32 = 0,
    /// The body, owned here, or null for a streamed or inline one.
    resp_body: ?[*]u8 = null,
    resp_body_len: u64 = 0,
    /// The bytes of a response Dart wrote into the view's `scratch`, or 0.
    resp_inline_len: u32 = 0,
    /// The body follows through relic_write_chunk.
    resp_streamed: bool = false,
    /// Chunked transfer coding on the wire, for a length Dart did not know.
    resp_chunked: bool = false,
    close_after: bool = false,
    aborted: bool = false,
    /// Dart took the connection as a raw byte channel.
    hijacked: bool = false,
    /// Dart made the connection a WebSocket.
    upgraded: bool = false,
    /// A WebSocket message over this many bytes closes the connection
    /// with 1009.
    ws_max_message: u32 = 0,
    /// The permessage-deflate terms of a WebSocket, or off.
    ws_deflate: WsDeflate = .{},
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
const Signals = struct {
    bits: std.atomic.Value(u32) = .init(0),

    /// Dart answered, aborted or hijacked. Never cleared.
    const done: u32 = 1 << 0;
    /// A handler asks for `cancelled`. The parked task then watches the
    /// socket for EOF.
    const watch: u32 = 1 << 1;
    /// Dart pushed an outbound chunk.
    const out_ready: u32 = 1 << 2;
    /// Dart took an inbound chunk, so the task may read one more ahead.
    const credit: u32 = 1 << 3;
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
    fn set(self: *Signals, io: std.Io, bits: u32) void {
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

/// A timeout of `ms` milliseconds on the monotonic clock.
fn millis(ms: i64) std.Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
}

/// The std.Io for what runs outside any runtime: the acceptor's start, the
/// waiter thread, Dart's threads and the tests. It concurrently runs
/// nothing, and its futexes are the OS's, so its locks and events work
/// between threads.
var threads_io: std.Io.Threaded = .init_single_threaded;

fn threadIo() std.Io {
    return threads_io.io();
}

/// The std.Io of the exchange's reactor, for its signals.
fn ioOf(ex: *const Exchange) std.Io {
    return ex.reactor.rt.io();
}

/// Tells Dart something happened to a parked exchange. Dart drains the
/// list after every tick with relic_reactor_events. The address is all
/// Dart gets.
fn postExchangeEvent(ex: *Exchange) void {
    ex.reactor.events.append(ex.reactor.gpa, @intFromPtr(&ex.view)) catch {};
}

/// The last event of a hijacked connection, posted by a frame about to
/// die. The low bit of the address tells Dart not to look at the view.
fn postLastEvent(ex: *Exchange) void {
    ex.reactor.events.append(ex.reactor.gpa, @intFromPtr(&ex.view) | 1) catch {};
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
    fn takeBuffers(self: *Reactor) !*Buffers {
        if (self.spare_buffers.popFirst()) |node| {
            self.spare_buffers_count -= 1;
            self.spare_buffers_low = @min(self.spare_buffers_low, self.spare_buffers_count);
            return @fieldParentPtr("spare", node);
        }
        return self.buffers_gpa.create(Buffers);
    }

    /// Takes back what takeBuffers gave. The last one back is the next
    /// one out, since its pages are the ones in the cache.
    fn giveBuffers(self: *Reactor, buffers: *Buffers) void {
        self.spare_buffers.prepend(&buffers.spare);
        self.spare_buffers_count += 1;
    }

    /// Frees the spare buffers no connection needed since the last trim,
    /// but for `keep` of them.
    fn trimSpareBuffers(self: *Reactor, keep: u32) void {
        var excess = self.spare_buffers_low -| keep;
        while (excess > 0) : (excess -= 1) {
            const buffers: *Buffers = @fieldParentPtr("spare", self.spare_buffers.popFirst().?);
            self.spare_buffers_count -= 1;
            self.buffers_gpa.destroy(buffers);
        }
        self.spare_buffers_low = self.spare_buffers_count;
    }

    /// Frees the spare buffers, but for `keep` of them.
    fn freeSpareBuffersBut(self: *Reactor, keep: u32) void {
        self.spare_buffers_low = self.spare_buffers_count;
        self.trimSpareBuffers(keep);
    }

    fn refreshDate(self: *Reactor) void {
        const now = nowMs();
        if (now < self.date_until_ms) return;
        const wall = @divFloor(@as(i64, @intCast(std.Io.Clock.real.now(threadIo()).nanoseconds)), std.time.ns_per_ms);
        formatHttpDate(@divFloor(wall, 1000), &self.date);
        self.date_until_ms = now + 1000 - @mod(wall, 1000);
    }

    fn pokeWaiter(self: *Reactor) void {
        self.poke.poke();
    }

    /// Lists the connection and starts the sweeper when it is not
    /// running.
    fn addConn(self: *Reactor, conn: *Conn) void {
        self.conns.append(&conn.node);
        if (self.sweeping) return;
        self.sweeping = true;
        self.group.concurrent(self.rt.io(), sweep, .{self}) catch {
            self.sweeping = false;
        };
    }

    /// Spawns a connection task for every socket the acceptor handed over.
    /// Assumes relic_reactor_tick has bound the executor to this thread.
    fn drainIncoming(self: *Reactor) void {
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
    fn drainResumes(self: *Reactor) void {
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
    fn drainWritersWanted(self: *Reactor) void {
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

/// Blocks on the loop's host handle until it has events or the next
/// timer is due, then posts one message to the isolate. Armed by Dart
/// through relic_reactor_wait each time it has nothing to do.
fn waiterThread(r: *Reactor) void {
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

/// The acceptor, one per group, shared by the isolates of the group. The
/// last reactor to detach stops it.
pub const Server = struct {
    /// Where the server, its reactors and everything they own come from,
    /// but for the Buffers and the bytes Dart frees. Safe to call from
    /// any thread, since Dart's threads allocate chunk records too.
    gpa: std.mem.Allocator,
    /// Where the Buffers of the reactors come from. One that hands whole
    /// pages back when a block is freed, since the pages of a burst of
    /// connections would stay with a malloc for good.
    buffers_gpa: std.mem.Allocator,
    reactors: []?*Reactor,
    address: zio.net.IpAddress,
    options: Options,
    /// The certificate chain and key of an HTTPS server, owned. Every
    /// connection starts with a TLS handshake when it is set.
    tls_auth: ?*tls.CertKeyPair = null,
    /// The CA bundle a client certificate is checked against, owned, when
    /// the handshake asks for one.
    tls_client_auth: ?*tls.TrustStore = null,
    /// SHA-256 over the PEM the server was bound with, which a join must
    /// match. Null for plain HTTP.
    tls_digest: ?[std.crypto.hash.sha2.Sha256.digest_length]u8 = null,
    /// Registry key, owned. Null for a server outside the registry.
    group: ?[]u8,
    thread: std.Thread = undefined,
    stop: std.atomic.Value(bool) = .init(false),
    /// Shared by the acceptor's runtime and every reactor's on Windows
    /// only. On IOCP a socket is bound to one completion port for life, so
    /// the reactor sees a stream the acceptor took only when both poll the
    /// same port. Elsewhere sharing just puts one in-flight counter on
    /// every reactor's hot path.
    loop_group: zio.ev.LoopGroup = .{},
    /// Set once the listener is bound or binding failed.
    bound: std.Io.Event = .unset,
    bound_port: std.atomic.Value(u16) = .init(0),
    bind_failed: std.atomic.Value(bool) = .init(false),
    /// Held by attach, detach and dispatch, so a reactor never disappears
    /// under the acceptor. Uncontended on the request path.
    attach_lock: std.Io.Mutex = .init,
    attached_count: u32 = 0,
    /// Rotates the start of the least-loaded scan, so ties spread out.
    next_start: u32 = 0,

    fn sharedLoopGroup(self: *Server) ?*zio.ev.LoopGroup {
        return if (builtin.os.tag == .windows) &self.loop_group else null;
    }

    /// The options of every runtime the server runs, the acceptor's and
    /// each reactor's.
    fn runtimeOptions(self: *Server) zio.RuntimeOptions {
        return .{
            .executors = .exact(1),
            .loop_group = self.sharedLoopGroup(),
            // The committed size covers the deepest path on x86_64 and
            // aarch64, 131 KiB for a handshake that checks a client
            // certificate signed with RSA. A deeper task grows its stack,
            // since `tickWithSignalStack` gives its thread an alternate signal
            // stack. The 8 MiB reservation stays, because without stack
            // probes a big frame can jump the single guard page.
            .stack_pool = .{
                .maximum_size = 8 * 1024 * 1024,
                .committed_size = 144 * 1024,
            },
        };
    }

    fn connectionsTotal(self: *Server) u32 {
        self.attach_lock.lockUncancelable(threadIo());
        defer self.attach_lock.unlock(threadIo());
        var total: u32 = 0;
        for (self.reactors) |maybe| {
            if (maybe) |r| total += r.connections.load(.monotonic);
        }
        return total;
    }

    /// Hands the socket to the reactor with the fewest connections and
    /// pokes its waiter. Returns false when no reactor is attached.
    fn dispatch(self: *Server, stream: zio.net.Stream) bool {
        self.attach_lock.lockUncancelable(threadIo());
        defer self.attach_lock.unlock(threadIo());

        const n: u32 = @intCast(self.reactors.len);
        self.next_start +%= 1;
        const start = self.next_start % n;
        var best: ?*Reactor = null;
        var best_load: u32 = std.math.maxInt(u32);
        for (0..n) |k| {
            const r = self.reactors[(start + k) % n] orelse continue;
            if (!r.accepting.load(.acquire)) continue;
            const load = r.connections.load(.monotonic);
            if (best == null or load < best_load) {
                best = r;
                best_load = load;
            }
        }
        const r = best orelse return false;
        const inc = self.gpa.create(Incoming) catch return false;
        inc.* = .{ .stream = stream };
        _ = r.connections.fetchAdd(1, .monotonic);
        r.incoming.push(&inc.node);
        // The isolate learns of it through the waiter's pipe, not a wake
        // of the loop. Loop.wake coalesces on a flag that only a real poll
        // clears, and a loop with nothing in flight returns from poll
        // before that, so a wake posted to an idle loop can be the last
        // one that reaches the kernel.
        r.pokeWaiter();
        return true;
    }

    fn run(self: *Server) void {
        self.runInner() catch |err| {
            std.log.err("relic_native: {t}", .{err});
            self.bind_failed.store(true, .release);
            self.bound.set(threadIo());
        };
    }

    fn runInner(self: *Server) !void {
        const rt = try zio.Runtime.init(self.gpa, self.runtimeOptions());
        defer rt.deinit();

        const listener = try self.address.listen(.{
            // On Windows SO_REUSEADDR lets a second socket bind the port
            // while this one listens, and a rebind past TIME_WAIT works
            // without it.
            .reuse_address = builtin.os.tag != .windows,
            .kernel_backlog = @intCast(@min(self.options.backlog, std.math.maxInt(u31))),
            // Set explicitly, as dart:io does. Windows defaults to IPv6 only,
            // the other platforms to dual-stack.
            .ip6_only = if (self.address.getFamily() == .ipv6) self.options.v6_only else null,
        });
        defer listener.close();
        self.bound_port.store(listener.socket.address.ip.getPort(), .release);
        self.bound.set(threadIo());

        const max_connections = self.options.max_connections;
        while (!self.stop.load(.acquire)) {
            if (max_connections != 0 and self.connectionsTotal() >= max_connections) {
                // Full. Leave new connections in the kernel backlog until one
                // of ours ends.
                try rt.io().sleep(.fromMilliseconds(1), .awake);
                continue;
            }
            const stream = listener.accept(.{
                .timeout = .fromMilliseconds(accept_timeout_ms),
            }) catch |err| switch (err) {
                error.Timeout => continue,
                error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded, error.SystemResources => {
                    // A connection ending frees what accept needs, and
                    // the listener is fine, so the server stays up. Linux
                    // keeps the connection the failed accept was for,
                    // XNU drops it.
                    std.log.warn("relic_native: accept failed with {t}", .{err});
                    _ = accept_shortages.fetchAdd(1, .monotonic);
                    try rt.io().sleep(.fromMilliseconds(accept_backoff_ms), .awake);
                    continue;
                },
                else => return err,
            };
            if (self.stop.load(.acquire)) {
                stream.close();
                break;
            }
            // What uSockets and Deno set on every accepted socket. A
            // response is one send, so Nagle has nothing to coalesce and
            // only costs the check.
            stream.socket.setNoDelay(true) catch {};
            if (!self.dispatch(stream)) stream.close();
        }
    }
};

fn handleConn(r: *Reactor, stream: zio.net.Stream) void {
    const c = r.gpa.create(Connection) catch {
        _ = r.connections.fetchSub(1, .monotonic);
        return stream.close();
    };
    c.* = .{ .reactor = r, .stream = stream, .conn = .{ .task = r.rt.main_executor.current_task.? } };
    _ = r.idle.fetchAdd(1, .monotonic);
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
const Connection = struct {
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
fn onParkedWake(_: *zio.ev.Loop, completion: *zio.ev.Completion) void {
    const c: *Connection = @alignCast(@ptrCast(completion.userdata.?));
    const r = c.reactor;
    r.resumes.push(&c.resume_node);
    r.pokeWaiter();
}

/// The task of a connection that was parked.
fn resumeConn(c: *Connection) void {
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
        _ = r.active.fetchSub(1, .monotonic);
        _ = r.idle.fetchAdd(1, .monotonic);
    }
    if (c.linked) {
        c.link.deinit(r.gpa, !r.destroying);
        c.link.detach();
    }
    r.conns.remove(&c.conn.node);
    c.body_store.deinit(r.gpa);
    c.stream.close();
    _ = r.idle.fetchSub(1, .monotonic);
    _ = r.connections.fetchSub(1, .monotonic);
    r.gpa.destroy(c);
}

/// The executor of a reactor's runtime.
const Executor = @FieldType(zio.Runtime, "main_executor");

/// A task of this reactor, as the executor names the one that is running.
const Task = @typeInfo(@FieldType(Executor, "current_task")).optional.child;

/// Makes the calling thread the one `executor` runs on, until
/// `unbindThread`. zio calls on the thread then act for the executor's
/// main task. zio binds only the thread that initialized the runtime, and
/// the Dart VM moves an isolate between the threads of its pool.
fn bindThread(executor: *Executor) void {
    Executor.current_DO_NOT_ACCESS_DIRECTLY = executor;
    executor.loop.adoptThread();
    resetSpawnStreak(executor);
}

fn unbindThread(executor: *Executor) void {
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
fn tickWithSignalStack(executor: *Executor, wait_cap: zio.Duration) !bool {
    try zio.coro.installAltStack();
    return executor.tick(wait_cap);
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
const Conn = struct {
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
    fn arm(self: *Conn, ms: u32) void {
        self.settle();
        self.deadline = if (ms == 0) 0 else nowMs() + ms;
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
    fn expire(self: *Conn) void {
        self.deadline = 0;
        const task = self.task orelse return self.endParked();
        self.swept_delivered = task.setCanceled(.auto);
        task.wake();
    }

    /// Starts the task of a parked connection for its end. One that
    /// waited for a request is only taken down. One Dart took over runs
    /// its end as after a read that was stopped, which writes what Dart
    /// queued.
    fn endParked(self: *Conn) void {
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
    fn couldRest(self: *const Conn) bool {
        if (!self.quiet) return false;
        const link = self.link orelse return false;
        return link.buffers != null and link.writers == 0;
    }

    /// Cancels the quiet read, as `expire` cancels a wait. The task
    /// gives its buffers back and ends, and the connection parks.
    fn askRest(self: *Conn) void {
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
    fn settle(self: *Conn) void {
        self.rest_asked = false;
        const delivered = self.swept_delivered orelse return;
        self.swept_delivered = null;
        _ = self.task.?.retractAutoCancel(delivered);
    }
};

/// What a connection reads, parses and writes in. Kept off the task's
/// stack, where every buffer would hold a page of its own for as long as
/// the connection lives.
const Buffers = struct {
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
const kept_spare_buffers = 16;

/// The largest inline body buffer a connection keeps for its next
/// request. A larger one is freed when its request is done.
const body_store_keep = 64 * 1024;

/// The largest response body written under the sweeper's deadline. The
/// write timeout is an inactivity limit. One deadline for the whole
/// response stands in for it only while a live peer takes the response
/// in one go. A larger one keeps the timeout on each send.
const swept_write_max = 64 * 1024;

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

/// A per-operation timeout of `ms`, or none for 0.
fn inactivity(ms: u32) std.Io.Timeout {
    return if (ms == 0) .none else millis(ms);
}

/// A deadline `ms` from now, or none for 0.
fn deadline(io: std.Io, ms: u32) std.Io.Timeout {
    return if (ms == 0) .none else millis(ms).toDeadline(io);
}

/// A sleep for the tests.
fn sleepMs(ms: u32) void {
    threadIo().sleep(.fromMilliseconds(ms), .awake) catch {};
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
        if (r.server.tls_auth != null) {
            try link.initTls(r.rt.io(), r.gpa, stream);
        } else {
            link.init(r.rt.io(), stream, &buffers.read, &buffers.write);
        }
        link.attach(r, conn, buffers);
    }
    c.linked = true;
    link.setWriteTimeout(inactivity(options.write_timeout_ms));
    if (r.server.tls_auth) |auth| {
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
        _ = r.idle.fetchSub(1, .monotonic);
        _ = r.active.fetchAdd(1, .monotonic);
        defer {
            _ = r.active.fetchSub(1, .monotonic);
            _ = r.idle.fetchAdd(1, .monotonic);
        }
        // A TLS record opens with its content type, a byte under 32.
        // Anything else is plain HTTP, or nothing a handshake would
        // answer, which gets a plain 400, as Go's server answers it.
        if (first >= 32) {
            try writeStatusAndClose(link, "400 Bad Request");
            return error.HttpConnectionClosing;
        }
        link.handshake(r.gpa, auth, r.server.tls_client_auth, &link.buffers.?.read, &link.buffers.?.write) catch |err| {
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
        _ = r.idle.fetchSub(1, .monotonic);
        _ = r.active.fetchAdd(1, .monotonic);
        // A connection Dart took over counts as active until its end.
        defer if (c.phase == .request) {
            _ = r.active.fetchSub(1, .monotonic);
            _ = r.idle.fetchAdd(1, .monotonic);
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
            .method = dartMethod(method).?,
            .version = version,
            .keep_alive = @intFromBool(keep_alive),
            .remote_family = if (peer.getFamily() == .ipv4) 4 else 6,
            .remote_port = peer.getPort(),
            .local_port = local_port,
            .remote_addr = peerBytes(peer),
            .head = &buffers.head_copy,
            .head_len = @intCast(head.len),
            .target_off = target_off,
            .target_len = target_len,
            .header_count = index.count,
            .headers = &buffers.slots,
            .body = if (body) |b| b.ptr else null,
            .body_len = if (body) |b| b.len else (content_length orelse 0),
            .body_streamed = @intFromBool(stream_body),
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
            if (ex.resp_head) |p| dart_bytes.free(p[0..ex.resp_head_cap]);
            if (ex.resp_body) |p| dart_bytes.free(p[0..@intCast(ex.resp_body_len)]);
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
                if (ex.resp_head) |p| try w.writeAll(p[0..ex.resp_head_len]);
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
            {
                // Dart streams the body until it hears of the failure, and
                // the frame waits for its last chunk.
                errdefer {
                    ex.view.write_failed = 1;
                    postExchangeEvent(ex);
                    drainOutbound(ex);
                }
                if (ex.resp_head) |p| try w.writeAll(p[0..ex.resp_head_len]);
            }
            const finished = pumpResponseBody(ex, w);
            if (!finished) return;
        } else if (ex.resp_inline_len != 0) {
            // Dart wrote the whole response into the write buffer, so it
            // goes out as it lies there, under the sweeper's deadline.
            link.setWriteTimeout(.none);
            conn.arm(options.write_timeout_ms);
            w.end = ex.resp_inline_len;
            try w.flush();
            conn.disarm();
            link.setWriteTimeout(inactivity(options.write_timeout_ms));
        } else if (ex.resp_body_len > swept_write_max) {
            if (ex.resp_head) |p| try w.writeAll(p[0..ex.resp_head_len]);
            if (ex.resp_body) |p| try w.writeAll(p[0..@intCast(ex.resp_body_len)]);
            try w.flush();
        } else {
            // A small response goes out under one deadline the sweeper
            // holds, in place of a timeout on every send.
            link.setWriteTimeout(.none);
            conn.arm(options.write_timeout_ms);
            if (ex.resp_head) |p| try w.writeAll(p[0..ex.resp_head_len]);
            if (ex.resp_body) |p| try w.writeAll(p[0..@intCast(ex.resp_body_len)]);
            try w.flush();
            conn.disarm();
            link.setWriteTimeout(inactivity(options.write_timeout_ms));
        }
        // The response is out. A pump still waiting on credit has a body
        // Dart did not finish reading.
        const body_unread = stopPump(ioOf(ex), &pump);

        if (!keep_alive or ex.close_after) {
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
fn pumpResponseBody(ex: *Exchange, w: *std.Io.Writer) bool {
    while (true) {
        while (ex.out.pop()) |node| {
            const chunk: *Chunk = @fieldParentPtr("node", node);
            defer ex.reactor.gpa.destroy(chunk);
            defer if (chunk.ptr) |p| dart_bytes.free(p[0..chunk.len]);
            if (chunk.last) {
                if (!chunk.ok or ex.view.write_failed != 0) return false;
                if (ex.resp_chunked) w.writeAll("0\r\n\r\n") catch return false;
                w.flush() catch return false;
                return true;
            }
            if (writeOutbound(ex, w, chunk, ex.resp_chunked)) postExchangeEvent(ex);
        }
        _ = ex.signals.waitFor(ioOf(ex), Signals.out_ready) catch return false;
        ex.signals.clear(Signals.out_ready);
    }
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

const WsOpcode = enum(u4) {
    continuation = 0,
    text = 1,
    binary = 2,
    close = 8,
    ping = 9,
    pong = 10,
    _,

    fn isControl(self: WsOpcode) bool {
        return @backingInt(self) >= 8;
    }
};

/// What a chunk Dart takes with relic_ws_read is. Mirrored by `_WsKind`
/// in lib/src/native_web_socket.dart.
const WsKind = enum(u8) {
    text = 1,
    binary = 2,
    /// The peer's close frame, echoed already. Two bytes of code and the
    /// reason, or nothing when it carried no code.
    close = 3,
    /// The peer broke the protocol and got a close frame. Its code and
    /// reason.
    failed = 4,
    /// The connection ended without a close frame.
    dropped = 5,
};

const FrameHead = struct {
    fin: bool,
    /// The first frame of a compressed message (RFC 7692 6).
    rsv1: bool,
    opcode: WsOpcode,
    len: u64,
    mask: [4]u8,
};

/// The permessage-deflate terms of a WebSocket (RFC 7692), as Dart
/// negotiated them.
const WsDeflate = struct {
    enabled: bool = false,
    /// Every message from this side starts from an empty window.
    server_no_context_takeover: bool = false,
    /// Every message from the peer starts from an empty window.
    client_no_context_takeover: bool = false,
    /// The window this side compresses with, 9 to 15.
    server_window_bits: u8 = 15,
    /// The window the peer compresses with at most, 8 to 15.
    client_window_bits: u8 = 15,
    /// The deflate level, 1 to 9.
    level: u8 = 6,
    /// A message under this many bytes goes out as is.
    threshold: u32 = 0,
};

/// The four bytes a sync flush ends with, which the sender strips and the
/// receiver appends again (RFC 7692 7.2).
const deflate_tail = [_]u8{ 0x00, 0x00, 0xff, 0xff };

/// A raw deflate stream for the messages this side sends. The window
/// carries over between messages unless the terms say otherwise. zlib
/// keeps the stream's address, so one is initialised where it lives.
const Deflater = struct {
    strm: z.z_stream,

    fn init(self: *Deflater, terms: WsDeflate) error{ZlibFailed}!void {
        self.strm = std.mem.zeroes(z.z_stream);
        const rc = z.deflateInit2_(&self.strm, terms.level, z.Z_DEFLATED, -@as(c_int, terms.server_window_bits), 8, z.Z_DEFAULT_STRATEGY, z.ZLIB_VERSION, @sizeOf(z.z_stream));
        if (rc != z.Z_OK) return error.ZlibFailed;
    }

    fn deinit(self: *Deflater) void {
        _ = z.deflateEnd(&self.strm);
    }

    fn reset(self: *Deflater) void {
        _ = z.deflateReset(&self.strm);
    }

    /// Compresses `input` into `out`, flushed, with the sync-flush tail
    /// stripped. `out` is cleared first.
    fn compress(self: *Deflater, gpa: std.mem.Allocator, input: []const u8, out: *std.ArrayListUnmanaged(u8)) error{ OutOfMemory, ZlibFailed }!void {
        out.clearRetainingCapacity();
        self.strm.next_in = @constCast(input.ptr);
        self.strm.avail_in = @intCast(input.len);
        try out.ensureUnusedCapacity(gpa, z.deflateBound(&self.strm, @intCast(input.len)) + 16);
        while (true) {
            if (out.unusedCapacitySlice().len == 0) try out.ensureUnusedCapacity(gpa, out.capacity);
            const slot = out.unusedCapacitySlice();
            self.strm.next_out = slot.ptr;
            self.strm.avail_out = @intCast(slot.len);
            const rc = z.deflate(&self.strm, z.Z_SYNC_FLUSH);
            if (rc != z.Z_OK and rc != z.Z_BUF_ERROR) return error.ZlibFailed;
            out.items.len += slot.len - self.strm.avail_out;
            if (self.strm.avail_in == 0 and self.strm.avail_out != 0) break;
        }
        const n = out.items.len;
        if (n < 4 or !std.mem.eql(u8, out.items[n - 4 ..], &deflate_tail)) return error.ZlibFailed;
        out.items.len = n - 4;
    }
};

/// A raw inflate stream for the messages the peer sends.
const Inflater = struct {
    strm: z.z_stream,

    fn init(self: *Inflater, terms: WsDeflate) error{ZlibFailed}!void {
        self.strm = std.mem.zeroes(z.z_stream);
        const rc = z.inflateInit2_(&self.strm, -@as(c_int, terms.client_window_bits), z.ZLIB_VERSION, @sizeOf(z.z_stream));
        if (rc != z.Z_OK) return error.ZlibFailed;
    }

    fn deinit(self: *Inflater) void {
        _ = z.inflateEnd(&self.strm);
    }

    fn reset(self: *Inflater) void {
        _ = z.inflateReset(&self.strm);
    }

    /// Decompresses `input`, which ends with the sync-flush tail already,
    /// into `out`. `out` is cleared first. `TooBig` once it passes `max`.
    fn decompress(self: *Inflater, gpa: std.mem.Allocator, input: []const u8, out: *std.ArrayListUnmanaged(u8), max: u64) error{ OutOfMemory, Corrupt, TooBig }!void {
        out.clearRetainingCapacity();
        self.strm.next_in = @constCast(input.ptr);
        self.strm.avail_in = @intCast(input.len);
        try out.ensureUnusedCapacity(gpa, @max(input.len * 4, 1024));
        while (true) {
            if (out.unusedCapacitySlice().len == 0) try out.ensureUnusedCapacity(gpa, out.capacity);
            const slot = out.unusedCapacitySlice();
            self.strm.next_out = slot.ptr;
            self.strm.avail_out = @intCast(slot.len);
            const rc = z.inflate(&self.strm, z.Z_SYNC_FLUSH);
            out.items.len += slot.len - self.strm.avail_out;
            if (out.items.len > max) return error.TooBig;
            switch (rc) {
                z.Z_OK, z.Z_BUF_ERROR => {},
                // A final block ends the stream, which a peer should not
                // send but some do. The next message starts a fresh one.
                z.Z_STREAM_END => return self.reset(),
                else => return error.Corrupt,
            }
            if (self.strm.avail_in == 0 and self.strm.avail_out != 0) return;
            if (rc == z.Z_BUF_ERROR and self.strm.avail_out != 0) return error.Corrupt;
        }
    }
};

/// A frame the peer should not have sent, and the close code that answers
/// it. 1002 for a protocol error, 1009 for one too big.
const WsViolation = struct { code: u16, reason: []const u8 };

const FrameHeadResult = union(enum) { head: FrameHead, violation: WsViolation };

fn violation(code: u16, reason: []const u8) FrameHeadResult {
    return .{ .violation = .{ .code = code, .reason = reason } };
}

/// Reads a frame head as a server reads a client's (RFC 6455 5.2): no
/// reserved bit but RSV1 on the first frame of a message when `deflate`
/// was agreed (RFC 7692 6), a known opcode, a mask, a control frame in
/// one piece of at most 125 bytes, a continuation only inside a message
/// and a new message only outside one, and a payload within `max`.
fn readFrameHead(rd: *std.Io.Reader, in_message: bool, max: u64, deflate: bool) std.Io.Reader.Error!FrameHeadResult {
    const first = try rd.takeArray(2);
    const b0 = first[0];
    const b1 = first[1];
    if (b0 & 0x30 != 0) return violation(1002, "Reserved bits set");
    const rsv1 = b0 & 0x40 != 0;
    const fin = b0 & 0x80 != 0;
    const opcode: WsOpcode = @fromBackingInt(@intCast(@as(u4, @truncate(b0))));
    switch (opcode) {
        .continuation => if (!in_message) return violation(1002, "A continuation frame with no message to continue"),
        .text, .binary => if (in_message) return violation(1002, "A new message while one is still being fragmented"),
        .close, .ping, .pong => if (!fin) return violation(1002, "A control frame cannot be fragmented"),
        _ => return violation(1002, "Unknown opcode"),
    }
    if (rsv1 and (!deflate or opcode == .continuation or opcode.isControl())) return violation(1002, "Reserved bits set");
    if (b1 & 0x80 == 0) return violation(1002, "A client frame must be masked");
    var len: u64 = b1 & 0x7f;
    if (len >= 126) {
        if (opcode.isControl()) return violation(1002, "A control frame payload is at most 125 bytes");
        if (len == 126) {
            len = std.mem.readInt(u16, try rd.takeArray(2), .big);
        } else {
            const bytes = try rd.takeArray(8);
            if (bytes[0] & 0x80 != 0) return violation(1002, "The most significant bit of a 64-bit length must be 0");
            len = std.mem.readInt(u64, bytes, .big);
        }
    }
    if (len > max) return violation(1009, "Frame too big");
    return .{ .head = .{ .fin = fin, .rsv1 = rsv1, .opcode = opcode, .len = len, .mask = (try rd.takeArray(4)).* } };
}

/// XORs `data` with `mask`, repeated, sixteen bytes at a time.
fn unmask(data: []u8, mask: [4]u8) void {
    const Bytes16 = @Vector(16, u8);
    var pattern: [16]u8 = undefined;
    inline for (0..4) |k| pattern[k * 4 ..][0..4].* = mask;
    const repeated: Bytes16 = pattern;
    var i: usize = 0;
    while (i + 16 <= data.len) : (i += 16) {
        const block: Bytes16 = data[i..][0..16].*;
        data[i..][0..16].* = block ^ repeated;
    }
    for (data[i..], i..) |*b, k| b.* ^= mask[k & 3];
}

/// Writes a server frame. Never masked (RFC 6455 5.1), with the length in
/// the fewest bytes that hold it, and RSV1 set for a compressed payload.
fn writeFrame(w: *std.Io.Writer, opcode: WsOpcode, payload: []const u8, rsv1: bool) !void {
    var head: [10]u8 = undefined;
    head[0] = 0x80 | @as(u8, if (rsv1) 0x40 else 0) | @as(u8, @backingInt(opcode));
    var n: usize = 2;
    if (payload.len < 126) {
        head[1] = @intCast(payload.len);
    } else if (payload.len <= 0xffff) {
        head[1] = 126;
        std.mem.writeInt(u16, head[2..4], @intCast(payload.len), .big);
        n = 4;
    } else {
        head[1] = 127;
        std.mem.writeInt(u64, head[2..10], payload.len, .big);
        n = 10;
    }
    try w.writeAll(head[0..n]);
    try w.writeAll(payload);
}

/// Close codes a peer may send (RFC 6455 7.4 and the IANA registry).
/// 1004 is not defined, and 1005, 1006 and 1015 are for local use.
fn isValidCloseCode(code: u16) bool {
    return (code >= 1000 and code <= 1003) or (code >= 1007 and code <= 1014) or (code >= 3000 and code <= 4999);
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
    const max: u64 = ex.ws_max_message;
    const terms = ex.ws_deflate;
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
    const gpa = std.heap.c_allocator;
    const terms = ex.ws_deflate;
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
fn startWriter(ex: *Exchange) bool {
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
fn wantWriter(ex: *Exchange) void {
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
/// `closed`, and the first call while the read runs cancels it.
fn endTakenOver(ex: *Exchange) void {
    ex.signals.set(ioOf(ex), Signals.closed);
    const link = ex.link orelse return;
    if (!ex.reading) {
        // No read to stop. A parked connection starts its task for the
        // end.
        unparkConn(@fieldParentPtr("conn", link.conn));
        return;
    }
    ex.reading = false;
    // The read ends as if the peer had nothing more to say. The write side
    // stays open for what is still to go out.
    link.shutdown(.recv) catch {};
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
/// on a watcher task reads the socket, so a peer that hangs up is noticed
/// and reported while the handler still runs. Nothing is spent on
/// requests whose handler never asks.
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

/// Reads into the connection's buffer while the task is parked. EOF means
/// the peer hung up. Data means a pipelined request, which stays buffered
/// for the next receiveHead. A cancel from the task ends it either way.
fn peerWatcher(link: *Link, ex: *Exchange) void {
    link.reader.fillMore() catch |err| {
        if (err == error.EndOfStream) {
            ex.view.peer_gone = 1;
            postExchangeEvent(ex);
        }
    };
}

fn peerBytes(peer: zio.net.IpAddress) [16]u8 {
    var out: [16]u8 = @splat(0);
    switch (peer.getFamily()) {
        .ipv4 => @memcpy(out[0..4], std.mem.asBytes(&peer.in.addr)),
        .ipv6 => @memcpy(out[0..16], &peer.in6.addr),
    }
    return out;
}

fn off(base: []const u8, s: []const u8) u32 {
    return @intCast(@intFromPtr(s.ptr) - @intFromPtr(base.ptr));
}

const ParseHeadError = error{ TooManyHeaders, MalformedHead };

const Head = std.http.Server.Request.Head;

/// What the head says. The request line, the fields that frame the
/// message, and where every header field sits.
const ParsedHead = struct { head: Head, count: u32, host_slot: i32 };

/// Parses the head that HeadScan split into `lines`, copies it into
/// `head_copy` and fills `slots` with where each header field sits in it.
///
/// The head lives in the reader buffer, which the body read reuses, so
/// the copy is what Dart gets. Offsets computed against the original
/// hold for the copy.
///
/// Every line must end in CRLF, the head in an empty line, and every
/// field line must hold a colon and start with neither space nor tab
/// (RFC 9112 5.1 and 5.2). The std.http head parser accepts a bare LF
/// as a terminator and can end a head one line early.
///
/// A field name must be a token, which rules out whitespace before the
/// colon, and a field value must hold no control character but a tab
/// (RFC 9110 5.1 and 5.5). A NUL or a bare CR that reached a handler
/// could be echoed into a response or passed upstream as a line break.
///
/// The request line and the framing fields read as
/// `std.http.Server.Request.Head.parse` reads them, which a test holds
/// this to. That parser is not used. It splits the head with a two-byte
/// sequence search and compares every field name against six names,
/// which sampled at four percent of the isolate.
fn parseHead(bytes: []const u8, lines: []const Line, head_copy: []u8, slots: []HeaderSlot) ParseHeadError!ParsedHead {
    if (!std.mem.endsWith(u8, bytes, "\r\n\r\n")) return error.MalformedHead;
    const count = lines.len;
    var head: Head = undefined;
    var n: u32 = 0;
    var host_slot: i32 = -1;
    var transfer_encoded = false;
    var close_option = false;
    var keep_alive_option = false;
    for (lines[0..count], 0..) |ln, li| {
        const line_start: usize = ln.start;
        const line = bytes[ln.start..ln.end];
        if (li == 0) {
            head = try parseRequestLine(line);
            continue;
        }
        if (line.len == 0) continue;
        if (line[0] == ' ' or line[0] == '\t') return error.MalformedHead;
        if (ln.colon == Line.no_colon) return error.MalformedHead;
        const colon: usize = ln.colon - ln.start;
        if (n == slots.len) return error.TooManyHeaders;
        const id = lookupName(bytes, line_start, colon) orelse return error.MalformedHead;
        // OWS around the value is SP / HTAB (RFC 9112 5).
        var value_start = colon + 1;
        while (value_start < line.len and (line[value_start] == ' ' or line[value_start] == '\t')) value_start += 1;
        var value_end = line.len;
        while (value_end > value_start and (line[value_end - 1] == ' ' or line[value_end - 1] == '\t')) value_end -= 1;
        const value = line[value_start..value_end];
        slots[n] = .{
            .name_off = @intCast(line_start),
            .name_id = id,
            .value_off = @intCast(line_start + value_start),
            .value_len = @intCast(value.len),
        };
        switch (id) {
            header_names.host => {
                // A second Host gets a 400 (RFC 9112 3.2). A proxy in
                // front and this server could otherwise route on
                // different ones.
                if (host_slot >= 0) return error.MalformedHead;
                host_slot = @intCast(n);
            },
            header_names.expect => head.expect = value,
            header_names.connection => {
                close_option = close_option or connectionHas(value, "close");
                keep_alive_option = keep_alive_option or connectionHas(value, "keep-alive");
            },
            header_names.content_type => {
                // A second Content-Type gets a 400. A filter in front and
                // this server could otherwise read the body as different
                // types, as in CVE-2023-38199.
                if (head.content_type != null) return error.MalformedHead;
                head.content_type = value;
            },
            header_names.content_length => {
                if (head.content_length != null) return error.MalformedHead;
                head.content_length = parseContentLength(value) orelse return error.MalformedHead;
            },
            header_names.content_encoding => {
                if (head.transfer_compression != .identity) return error.MalformedHead;
                head.transfer_compression = std.http.ContentEncoding.fromString(std.mem.trim(u8, value, " ")) orelse
                    return error.MalformedHead;
            },
            header_names.transfer_encoding => {
                transfer_encoded = true;
                try parseTransferEncoding(&head, value);
            },
            else => {},
        }
        n += 1;
    }
    // HTTP/1.1 requires Host (RFC 9112 3.2). An HTTP/1.0 request without
    // one resolves to the listener address on the Dart side.
    if (head.version == .@"HTTP/1.1" and host_slot < 0) return error.MalformedHead;
    // Transfer-Encoding beside Content-Length gets a 400 (RFC 9112 6.3).
    // A proxy in front and this server could otherwise frame the body
    // differently, which is request smuggling.
    if (transfer_encoded and head.content_length != null) return error.MalformedHead;
    // Every Connection line counts, and close wins (RFC 9112 9.3).
    head.keep_alive = !close_option and switch (head.version) {
        .@"HTTP/1.1" => true,
        // Framing of an HTTP/1.0 message with Transfer-Encoding counts as
        // faulty, so the connection closes after it (RFC 9112 6.1).
        .@"HTTP/1.0" => keep_alive_option and !transfer_encoded,
    };
    @memcpy(head_copy[0..bytes.len], bytes);
    return .{ .head = head, .count = n, .host_slot = host_slot };
}

/// The index of `method` in `_methods` of lib/src/native_adapter.dart, or
/// null for a method relic has no Method for.
fn dartMethod(method: std.http.Method) ?u8 {
    return switch (method) {
        .GET => 0,
        .HEAD => 1,
        .POST => 2,
        .PUT => 3,
        .DELETE => 4,
        .CONNECT => 5,
        .OPTIONS => 6,
        .TRACE => 7,
        .PATCH => 8,
        .QUERY => null,
    };
}

/// `METHOD target HTTP/1.x`, with the target taken as everything between
/// the first space and the last.
/// A line of the head: `bytes[start..end)` without its CR LF, and the
/// offset of its first colon, or `no_colon`.
const Line = struct {
    start: u32,
    colon: u32,
    end: u32,

    const no_colon = std.math.maxInt(u32);
};

/// Splits a head into lines and checks it as its bytes arrive, sixteen
/// at a time: no control character but HTAB and the CR LF pairs, so a
/// bare LF, a stray CR and DEL are MalformedHead, and more lines than
/// `lines` holds is TooManyHeaders. The empty line ends the head, and no
/// byte after it is looked at, since a body or the next request follows.
const HeadScan = struct {
    lines: []Line,
    count: usize = 0,
    /// How far `feed` has looked.
    pos: usize = 0,
    /// The byte before `pos` was a CR, so the one at `pos` must be the LF.
    after_cr: bool = false,
    line_start: u32 = 0,
    colon: u32 = Line.no_colon,
    /// The lines before the empty one that ends the head: 1 for a head,
    /// whose request line comes first, and 0 for a chunked trailer.
    leading: usize = 1,

    /// Looks at `bytes[pos..]`, where `bytes` starts where the head does
    /// and holds every byte an earlier call looked at. Returns the head's
    /// length once its empty line is in, and null while it is not.
    fn feed(scan: *HeadScan, bytes: []const u8) ParseHeadError!?usize {
        // The state lives in locals while the loops run, which keeps it in
        // registers, as the stores into `lines` could alias `scan`.
        var count = scan.count;
        var line_start = scan.line_start;
        var colon = scan.colon;
        var after_cr = scan.after_cr;
        var i = scan.pos;
        defer {
            scan.count = count;
            scan.line_start = line_start;
            scan.colon = colon;
            scan.after_cr = after_cr;
            scan.pos = i;
        }
        const Bytes16 = @Vector(16, u8);
        while (i + 16 <= bytes.len) : (i += 16) {
            const block: Bytes16 = bytes[i..][0..16].*;
            const ctl: u16 = @bitCast(@min(block, @as(Bytes16, @splat(' ' - 1))) == block);
            const del: u16 = @bitCast(block == @as(Bytes16, @splat(0x7f)));
            const col: u16 = @bitCast(block == @as(Bytes16, @splat(':')));
            const wanted_col = if (colon == Line.no_colon) col else 0;
            if (ctl | del | wanted_col == 0) {
                if (after_cr) return error.MalformedHead;
                continue;
            }
            const tab: u16 = @bitCast(block == @as(Bytes16, @splat('\t')));
            const cr: u16 = @bitCast(block == @as(Bytes16, @splat('\r')));
            const lf: u16 = @bitCast(block == @as(Bytes16, @splat('\n')));
            // Bit i of cr wants bit i + 1 of lf, and only those.
            const unpaired = ((cr << 1) | @as(u16, @intFromBool(after_cr))) ^ lf;
            const bad = del | (ctl & ~tab & ~(cr | lf)) | unpaired;
            // Only the bytes up to the first bad one count, and only if
            // the head ends before it.
            const before_bad: u16 = @truncate((@as(u17, 1) << @ctz(bad)) - 1);
            var events = (lf | col) & before_bad;
            while (events != 0) : (events &= events - 1) {
                const bit: u4 = @intCast(@ctz(events));
                const at: u32 = @intCast(i + bit);
                if (lf >> bit & 1 != 0) {
                    if (try scan.endLine(&count, &line_start, &colon, at)) {
                        i = at + 1;
                        return i;
                    }
                } else if (colon == Line.no_colon) {
                    colon = at;
                }
            }
            if (bad != 0) return error.MalformedHead;
            after_cr = cr >> 15 != 0;
        }
        while (i < bytes.len) : (i += 1) {
            const c = bytes[i];
            const is_cr = c == '\r';
            const is_lf = c == '\n';
            if (c == 0x7f or (c < ' ' and c != '\t' and !is_cr and !is_lf)) return error.MalformedHead;
            if (after_cr != is_lf) return error.MalformedHead;
            after_cr = is_cr;
            if (is_lf) {
                if (try scan.endLine(&count, &line_start, &colon, @intCast(i))) {
                    i += 1;
                    return i;
                }
            } else if (c == ':' and colon == Line.no_colon) {
                colon = @intCast(i);
            }
        }
        return null;
    }

    /// Records the line the LF at `at` ends. True when it is the empty
    /// line that ends the head.
    inline fn endLine(scan: *const HeadScan, count: *usize, line_start: *u32, colon: *u32, at: u32) ParseHeadError!bool {
        if (count.* == scan.lines.len) return error.TooManyHeaders;
        const line: Line = .{ .start = line_start.*, .colon = colon.*, .end = at - 1 };
        scan.lines[count.*] = line;
        count.* += 1;
        line_start.* = at + 1;
        colon.* = Line.no_colon;
        return line.start == line.end and count.* > scan.leading;
    }
};

/// Splits `bytes`, the whole of a head or less, into `lines` as
/// HeadScan does, and returns the line count.
fn scanHead(bytes: []const u8, lines: []Line) ParseHeadError!usize {
    var scan: HeadScan = .{ .lines = lines };
    if (try scan.feed(bytes) == null and scan.after_cr) return error.MalformedHead;
    return scan.count;
}

/// Reads until the head of the next request is in `in`'s buffer, as
/// `std.http.Reader.receiveHead` does, splitting it into `scan.lines` on
/// the way, and takes it out of the buffer. A head that does not fit the
/// buffer is HttpHeadersOversize.
fn receiveHead(in: *std.Io.Reader, scan: *HeadScan) ReceiveHeadError![]const u8 {
    while (true) {
        const buffered = in.buffered();
        if (try scan.feed(buffered)) |len| {
            in.toss(len);
            return buffered[0..len];
        }
        if (buffered.len >= in.buffer.len) return error.HttpHeadersOversize;
        in.fillMore() catch |err| switch (err) {
            error.EndOfStream => return if (buffered.len == 0)
                error.HttpConnectionClosing
            else
                error.HttpRequestTruncated,
            error.ReadFailed => |e| return e,
        };
    }
}

const ReceiveHeadError = ParseHeadError || error{
    HttpHeadersOversize,
    HttpConnectionClosing,
    HttpRequestTruncated,
    ReadFailed,
};

/// The id of the header name `bytes[start..][0..len]`, -1 for a token
/// the table does not know, or null when it is not a token. The name is
/// lower-cased sixteen bytes at a time, read straight from the head
/// where sixteen bytes are there, for one hashed lookup. A known name
/// is a token by construction, so only a stranger is checked byte by
/// byte.
fn lookupName(bytes: []const u8, start: usize, len: usize) ?i32 {
    if (len == 0) return null;
    const name = bytes[start..][0..len];
    if (len <= name_lookup.max_len) {
        const Bytes16 = @Vector(16, u8);
        const zero: Bytes16 = @splat(0);
        var lower: [name_lookup.max_len]u8 = undefined;
        var i: usize = 0;
        while (i < len) : (i += 16) {
            var v: Bytes16 = undefined;
            if (start + i + 16 <= bytes.len) {
                v = bytes[start + i ..][0..16].*;
            } else {
                var block: [16]u8 = @splat(0);
                const take = len - i;
                @memcpy(block[0..take], name[i..][0..take]);
                v = block;
            }
            // Zeros past the name, as the table's names are padded.
            const keep = std.simd.iota(u8, 16) < @as(Bytes16, @splat(@intCast(@min(16, len - i))));
            v = @select(u8, keep, v, zero);
            const upper = (v >= @as(Bytes16, @splat('A'))) & (v <= @as(Bytes16, @splat('Z')));
            lower[i..][0..16].* = v | @select(u8, upper, @as(Bytes16, @splat(0x20)), zero);
        }
        const id = name_lookup.lookupPadded(&lower, len);
        if (id >= 0) return id;
    }
    if (!isToken(name)) return null;
    return -1;
}

fn parseRequestLine(line: []const u8) ParseHeadError!Head {
    if (line.len < 10) return error.MalformedHead;
    const method_end = std.mem.findScalar(u8, line, ' ') orelse return error.MalformedHead;
    const method = std.meta.stringToEnum(std.http.Method, line[0..method_end]) orelse return error.MalformedHead;
    if (dartMethod(method) == null) return error.MalformedHead;
    const version_start = std.mem.findScalarLast(u8, line, ' ') orelse return error.MalformedHead;
    if (version_start == method_end) return error.MalformedHead;
    const version_text = line[version_start + 1 ..];
    const version: std.http.Version = if (std.mem.eql(u8, version_text, "HTTP/1.1"))
        .@"HTTP/1.1"
    else if (std.mem.eql(u8, version_text, "HTTP/1.0"))
        .@"HTTP/1.0"
    else
        return error.MalformedHead;
    const target = line[method_end + 1 .. version_start];
    if (!isTarget(target)) return error.MalformedHead;
    return .{
        .method = method,
        .target = target,
        .version = version,
        .expect = null,
        .content_type = null,
        .content_length = null,
        .transfer_encoding = .none,
        .transfer_compression = .identity,
        .keep_alive = version == .@"HTTP/1.1",
    };
}

/// One transfer coding, or a content coding followed by one, as
/// std.http reads the field: `chunked`, `gzip, chunked`.
fn parseTransferEncoding(head: *Head, value: []const u8) ParseHeadError!void {
    var codings = std.mem.splitBackwardsScalar(u8, value, ',');
    const last = codings.first();
    var next: ?[]const u8 = last;
    if (std.meta.stringToEnum(std.http.TransferEncoding, std.mem.trim(u8, last, " "))) |transfer| {
        if (head.transfer_encoding != .none) return error.MalformedHead;
        head.transfer_encoding = transfer;
        next = codings.next();
    }
    if (next) |second| {
        const compression = std.http.ContentEncoding.fromString(std.mem.trim(u8, second, " ")) orelse
            return error.MalformedHead;
        if (head.transfer_compression != .identity) return error.MalformedHead;
        head.transfer_compression = compression;
    }
    if (codings.next() != null) return error.MalformedHead;
}

/// Whether `token` is among the comma-separated tokens of a Connection
/// field (RFC 9110 7.6.1), compared ASCII case-insensitively. std.http
/// reads the field as one token, so `close, TE` keeps its connection
/// alive there and not here.
fn connectionHas(value: []const u8, token: []const u8) bool {
    var tokens = std.mem.splitScalar(u8, value, ',');
    while (tokens.next()) |candidate| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, candidate, " \t"), token)) return true;
    }
    return false;
}

/// The tchar set of RFC 9110 5.6.2.
const token_chars = blk: {
    var table: [256]bool = @splat(false);
    for ("!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ") |c| table[c] = true;
    break :blk table;
};

fn isToken(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (!token_chars[c]) return false;
    }
    return true;
}

/// A Content-Length value, 1*DIGIT (RFC 9110 8.6). std.fmt.parseInt
/// would also take a sign and `_` separators, which a proxy in front
/// reads as another length or not at all.
fn parseContentLength(value: []const u8) ?u64 {
    if (value.len == 0) return null;
    var length: u64 = 0;
    for (value) |c| {
        if (c < '0' or c > '9') return null;
        length = std.math.mul(u64, length, 10) catch return null;
        length = std.math.add(u64, length, c - '0') catch return null;
    }
    return length;
}

/// A request target is at least one byte, all of them visible ASCII
/// (RFC 9112 3 over RFC 3986). parseRequestLine splits the line on its
/// first and last space, so a space in between would otherwise end up in
/// here.
fn isTarget(bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    const Bytes16 = @Vector(16, u8);
    var i: usize = 0;
    while (i + 16 <= bytes.len) : (i += 16) {
        const block: Bytes16 = bytes[i..][0..16].*;
        const low: u16 = @bitCast(block <= @as(Bytes16, @splat(' ')));
        const high: u16 = @bitCast(block >= @as(Bytes16, @splat(0x7f)));
        if (low | high != 0) return false;
    }
    for (bytes[i..]) |c| {
        if (c <= ' ' or c >= 0x7f) return false;
    }
    return true;
}

/// Whether `bytes` holds a control character other than a tab: anything
/// below a space, or DEL.
fn hasControl(bytes: []const u8) bool {
    const Bytes16 = @Vector(16, u8);
    var i: usize = 0;
    while (i + 16 <= bytes.len) : (i += 16) {
        const block: Bytes16 = bytes[i..][0..16].*;
        const low: u16 = @bitCast(block < @as(Bytes16, @splat(' ')));
        const tab: u16 = @bitCast(block == @as(Bytes16, @splat('\t')));
        const del: u16 = @bitCast(block == @as(Bytes16, @splat(0x7f)));
        if ((low & ~tab) | del != 0) return true;
    }
    for (bytes[i..]) |c| {
        if ((c < ' ' and c != '\t') or c == 0x7f) return true;
    }
    return false;
}

/// The body of a request that declares one: Content-Length bytes, or
/// chunks until the last one and its trailer.
const BodyReader = union(enum) {
    none,
    length: std.Io.Reader.Limited,
    chunked: Chunked,

    /// Opens the body `head` declares on `in`, after answering an
    /// `Expect: 100-continue` on `out`, and returns its reader. Any method
    /// may carry a body here, so the declared bytes never stay in the
    /// stream to be read as the next head. An Expect other than
    /// 100-continue is HttpExpectationFailed.
    fn open(body: *BodyReader, head: *Head, in: *std.Io.Reader, out: *std.Io.Writer, buffer: []u8) error{ HttpExpectationFailed, WriteFailed }!*std.Io.Reader {
        if (head.expect) |expect| {
            if (!std.mem.eql(u8, expect, "100-continue")) return error.HttpExpectationFailed;
            try out.writeAll("HTTP/1.1 100 Continue\r\n\r\n");
            try out.flush();
            head.expect = null;
        }
        if (head.transfer_encoding == .chunked) {
            body.* = .{ .chunked = .init(in, buffer) };
            return &body.chunked.interface;
        }
        body.* = .{ .length = in.limited(.limited64(head.content_length orelse 0), buffer) };
        return &body.length.interface;
    }
};

/// A chunked body (RFC 9112 7.1). The chunk-size lines read as
/// std.http.ChunkParser reads them, and the trailer is skipped after
/// HeadScan checks it as it checks a head. A body that ends early or
/// breaks the framing is ReadFailed.
const Chunked = struct {
    interface: std.Io.Reader,
    in: *std.Io.Reader,
    state: union(enum) { size, data: u64, crlf, done } = .size,

    fn init(in: *std.Io.Reader, buffer: []u8) Chunked {
        return .{
            .in = in,
            .interface = .{
                .buffer = buffer,
                .seek = 0,
                .end = 0,
                .vtable = &.{ .stream = stream, .discard = discard },
            },
        };
    }

    fn stream(io_r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const ch: *Chunked = @alignCast(@fieldParentPtr("interface", io_r));
        const left = try ch.chunkLeft();
        if (left == 0) return error.EndOfStream;
        const n = ch.in.stream(w, limit.min(.limited64(left))) catch |err| switch (err) {
            error.EndOfStream => return error.ReadFailed,
            else => |e| return e,
        };
        ch.state = if (n == left) .crlf else .{ .data = left - n };
        return n;
    }

    fn discard(io_r: *std.Io.Reader, limit: std.Io.Limit) std.Io.Reader.Error!usize {
        const ch: *Chunked = @alignCast(@fieldParentPtr("interface", io_r));
        const left = try ch.chunkLeft();
        if (left == 0) return error.EndOfStream;
        const n = ch.in.discard(limit.min(.limited64(left))) catch |err| switch (err) {
            error.EndOfStream => return error.ReadFailed,
            else => |e| return e,
        };
        ch.state = if (n == left) .crlf else .{ .data = left - n };
        return n;
    }

    /// The bytes left in the current chunk, reading past a chunk's CR LF,
    /// the next size line and the trailer as it comes to them. 0 once the
    /// body is over.
    fn chunkLeft(ch: *Chunked) std.Io.Reader.Error!u64 {
        while (true) switch (ch.state) {
            .data => |left| return left,
            .done => return 0,
            .crlf => {
                const rn = ch.in.peekArray(2) catch return error.ReadFailed;
                if (rn[0] != '\r' or rn[1] != '\n') return error.ReadFailed;
                ch.in.toss(2);
                ch.state = .size;
            },
            .size => {
                var cp: std.http.ChunkParser = .init;
                while (true) {
                    const i = cp.feed(ch.in.buffered());
                    ch.in.toss(i);
                    switch (cp.state) {
                        .invalid => return error.ReadFailed,
                        .data => break,
                        else => ch.in.fillMore() catch return error.ReadFailed,
                    }
                }
                if (cp.chunk_len != 0) {
                    ch.state = .{ .data = cp.chunk_len };
                } else {
                    try ch.skipTrailer();
                    ch.state = .done;
                }
            },
        };
    }

    fn skipTrailer(ch: *Chunked) std.Io.Reader.Error!void {
        var lines: [max_headers + 2]Line = undefined;
        var scan: HeadScan = .{ .lines = &lines, .leading = 0 };
        while (true) {
            const buffered = ch.in.buffered();
            if (scan.feed(buffered) catch return error.ReadFailed) |len| return ch.in.toss(len);
            if (buffered.len >= ch.in.buffer.len) return error.ReadFailed;
            ch.in.fillMore() catch return error.ReadFailed;
        }
    }
};

/// Where a server made through the C API allocates. The tests take the
/// testing allocator for both, which fails a test that leaves an
/// allocation behind.
const default_gpa = if (builtin.is_test) std.testing.allocator else std.heap.c_allocator;
const default_buffers_gpa = if (builtin.is_test) std.testing.allocator else std.heap.page_allocator;

/// Where the bytes come from that pass between Dart and native, which
/// either side allocates and the other frees: relic_alloc and relic_free
/// on Dart's side. They name no server, so every server shares it.
const dart_bytes = default_gpa;

var registry_lock: std.Io.Mutex = .init;
/// One Server per group, shared by the isolates that attach.
var registry: std.StringHashMapUnmanaged(*Server) = .empty;

/// Every failure is an error, so the errdefers run. They do not on a
/// `return null`.
fn createServer(
    gpa: std.mem.Allocator,
    buffers_gpa: std.mem.Allocator,
    group: ?[]const u8,
    ip: []const u8,
    port: u16,
    options: Options,
    pem: ?*const TlsPem,
) !*Server {
    const capacity = @max(options.reactor_capacity, 1);
    const address = try zio.net.IpAddress.parseIp(ip, port);
    const tls_auth = if (pem) |p| try loadCertKeyPair(gpa, p) else null;
    errdefer if (tls_auth) |auth| freeCertKeyPair(gpa, auth);
    const tls_client_auth = if (pem) |p| try loadClientAuth(gpa, p) else null;
    errdefer if (tls_client_auth) |store| freeClientAuth(gpa, store);
    const srv = try gpa.create(Server);
    errdefer gpa.destroy(srv);
    const reactors = try gpa.alloc(?*Reactor, capacity);
    errdefer gpa.free(reactors);
    @memset(reactors, null);
    const owned_group: ?[]u8 = if (group) |g| try gpa.dupe(u8, g) else null;
    errdefer if (owned_group) |g| gpa.free(g);
    srv.* = .{
        .gpa = gpa,
        .buffers_gpa = buffers_gpa,
        .reactors = reactors,
        .options = options,
        .tls_auth = tls_auth,
        .tls_client_auth = tls_client_auth,
        .tls_digest = tlsDigest(pem),
        .group = owned_group,
        .address = address,
    };
    srv.thread = try std.Thread.spawn(.{}, Server.run, .{srv});
    srv.bound.waitUncancelable(threadIo());
    if (srv.bind_failed.load(.acquire)) {
        srv.thread.join();
        return error.BindFailed;
    }
    return srv;
}

/// Reads a server's certificate chain and private key, once per server.
fn loadCertKeyPair(gpa: std.mem.Allocator, pem: *const TlsPem) !*tls.CertKeyPair {
    const chain = pem.certificate_chain[0..pem.certificate_chain_len];
    const given = pem.private_key[0..pem.private_key_len];
    const password: ?[]const u8 = if (pem.password) |p| p[0..pem.password_len] else null;
    const normalized = pem_key.normalize(gpa, given, password) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Password => error.Password,
        error.Unsupported => error.PrivateKey,
    };
    defer {
        if (normalized) |plain| {
            std.crypto.secureZero(u8, plain);
            gpa.free(plain);
        }
    }
    const key = normalized orelse given;
    // ztls sends the chain as given. A certificate that is unreadable,
    // expired or shares a subject with another is refused here, as
    // before ztls.
    var bundle = certificateBundle(gpa, chain) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CertificateChain,
    };
    defer bundle.deinit(gpa);
    const pair = try gpa.create(tls.CertKeyPair);
    errdefer gpa.destroy(pair);
    pair.* = tls.CertKeyPair.fromSlice(gpa, chain, key) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidKey, error.UnsupportedKey, error.KeyMismatch => return error.PrivateKey,
        else => return error.CertificateChain,
    };
    return pair;
}

/// `pem`'s certificates in a std bundle, which drops one that is
/// unreadable, expired or whose subject another one has. error.Rejected
/// when it dropped any, or there were none.
fn certificateBundle(gpa: std.mem.Allocator, pem: []const u8) !std.crypto.Certificate.Bundle {
    const Bundle = std.crypto.Certificate.Bundle;
    const base64 = std.base64.standard.decoderWithIgnore(" \t\r\n");
    const io = std.Io.Threaded.global_single_threaded.io();
    const now = std.Io.Clock.real.now(io).toSeconds();
    var bundle: Bundle = .empty;
    errdefer bundle.deinit(gpa);
    const begin_marker = "-----BEGIN CERTIFICATE-----";
    const end_marker = "-----END CERTIFICATE-----";
    var count: usize = 0;
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, pem, start, begin_marker)) |begin| {
        const cert_start = begin + begin_marker.len;
        const cert_end = std.mem.indexOfPos(u8, pem, cert_start, end_marker) orelse return error.Rejected;
        start = cert_end + end_marker.len;
        const encoded = std.mem.trim(u8, pem[cert_start..cert_end], " \t\r\n");
        const size = base64.calcSizeUpperBound(encoded.len);
        try bundle.bytes.ensureUnusedCapacity(gpa, size);
        const decoded_start: u32 = @intCast(bundle.bytes.items.len);
        const decoded = base64.decode(bundle.bytes.unusedCapacitySlice(), encoded) catch return error.Rejected;
        bundle.bytes.items.len += decoded;
        bundle.parseCert(gpa, decoded_start, now) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Rejected,
        };
        count += 1;
    }
    if (count == 0 or bundle.map.count() != count) return error.Rejected;
    return bundle;
}

fn freeCertKeyPair(gpa: std.mem.Allocator, pair: *tls.CertKeyPair) void {
    pair.deinit(gpa);
    gpa.destroy(pair);
}

/// Reads the CA certificates a client certificate must chain to, when the
/// handshake asks for one.
fn loadClientAuth(gpa: std.mem.Allocator, pem: *const TlsPem) !?*tls.TrustStore {
    const ptr = pem.client_authorities orelse return null;
    const authorities = ptr[0..pem.client_authorities_len];
    var bundle = certificateBundle(gpa, authorities) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ClientAuthorities,
    };
    defer bundle.deinit(gpa);
    var certs = bundle.map.valueIterator();
    while (certs.next()) |index| {
        if (!isCertificateAuthority(.{ .buffer = bundle.bytes.items, .index = index.* })) {
            return error.ClientAuthorities;
        }
    }
    const store = try gpa.create(tls.TrustStore);
    errdefer gpa.destroy(store);
    store.* = tls.TrustStore.init() catch return error.OutOfMemory;
    errdefer store.deinit();
    store.addPem(gpa, authorities) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ClientAuthorities,
    };
    return store;
}

fn freeClientAuth(gpa: std.mem.Allocator, store: *tls.TrustStore) void {
    store.deinit();
    gpa.destroy(store);
}

/// Whether `cert` has basicConstraints with cA set. std verifies a chain
/// by issuer name, dates and signature alone, so this is the only check
/// that a client authority is one.
fn isCertificateAuthority(cert: std.crypto.Certificate) bool {
    const Certificate = std.crypto.Certificate;
    const der = Certificate.der;
    const bytes = cert.buffer;
    const certificate = der.Element.parse(bytes, cert.index) catch return false;
    const tbs = der.Element.parse(bytes, certificate.slice.start) catch return false;
    // The version is an explicit [0]. Without it the certificate is v1,
    // which has no extensions.
    var elem = der.Element.parse(bytes, tbs.slice.start) catch return false;
    if (@as(u8, @bitCast(elem.identifier)) != 0xa0) return false;
    // serialNumber, signature, issuer, validity, subject,
    // subjectPublicKeyInfo, then the extensions as an explicit [3].
    for (0..7) |_| elem = der.Element.parse(bytes, elem.slice.end) catch return false;
    if (@as(u8, @bitCast(elem.identifier)) != 0xa3) return false;
    const extensions = der.Element.parse(bytes, elem.slice.start) catch return false;
    var ext_i = extensions.slice.start;
    while (ext_i < extensions.slice.end) {
        const extension = der.Element.parse(bytes, ext_i) catch return false;
        ext_i = extension.slice.end;
        const oid = der.Element.parse(bytes, extension.slice.start) catch return false;
        const id = Certificate.parseExtensionId(bytes, oid) catch continue;
        if (id != .basic_constraints) continue;
        // An optional critical flag comes before the value.
        var value = der.Element.parse(bytes, oid.slice.end) catch return false;
        if (value.identifier.tag == .boolean) {
            value = der.Element.parse(bytes, value.slice.end) catch return false;
        }
        // BasicConstraints is SEQUENCE { cA BOOLEAN DEFAULT FALSE, ... }.
        const constraints = der.Element.parse(bytes, value.slice.start) catch return false;
        if (constraints.slice.start == constraints.slice.end) return false;
        const ca = der.Element.parse(bytes, constraints.slice.start) catch return false;
        return ca.identifier.tag == .boolean and ca.slice.end > ca.slice.start and bytes[ca.slice.start] != 0;
    }
    return false;
}

/// SHA-256 over `pem`, its fields length-prefixed, or null without one.
fn tlsDigest(pem: ?*const TlsPem) ?[std.crypto.hash.sha2.Sha256.digest_length]u8 {
    const p = pem orelse return null;
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    const parts = [_][]const u8{
        p.certificate_chain[0..p.certificate_chain_len],
        p.private_key[0..p.private_key_len],
        if (p.password) |w| w[0..p.password_len] else "",
        if (p.client_authorities) |a| a[0..p.client_authorities_len] else "",
    };
    for (parts) |part| {
        const len: u64 = part.len;
        h.update(std.mem.asBytes(&len));
        h.update(part);
    }
    h.update(&.{ @intFromBool(p.password != null), @intFromBool(p.client_authorities != null) });
    return h.finalResult();
}

const ipv6_loopback = [16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };

/// Connects to the listener and hangs up, so an accept the acceptor is
/// blocked in returns and the loop sees the stop flag. An unspecified
/// listen address is reached through loopback. A SYN the kernel drops on
/// a full backlog leaves the accept to its timeout.
///
/// On zio's socket layer, not std.Io: on Windows a std.Io connect does
/// not complete against the IOCP listener, and the acceptor waits out
/// its timeout on every close.
fn pokeAcceptor(srv: *Server) void {
    const net = zio.os.net;
    var target = srv.address;
    const ipv6 = target.getFamily() == .ipv6;
    if (target.isUnspecified()) {
        target = if (ipv6)
            zio.net.IpAddress.initIp6(ipv6_loopback, 0, 0, 0)
        else
            zio.net.IpAddress.initIp4(.{ 127, 0, 0, 1 }, 0);
    }
    target.setPort(srv.bound_port.load(.acquire));
    const fd = net.socket(
        if (ipv6) .ipv6 else .ipv4,
        .stream,
        .tcp,
        .{ .nonblocking = false },
    ) catch return;
    defer net.close(fd);
    const len: net.socklen_t = if (ipv6) @sizeOf(net.sockaddr.in6) else @sizeOf(net.sockaddr.in);
    net.connect(fd, &target.any, len) catch {};
}

/// Stops accepting, joins the thread and frees the server. Assumes every
/// reactor has detached.
fn destroyServer(srv: *Server) void {
    stopAcceptor(srv);
    srv.thread.join();
    const gpa = srv.gpa;
    if (srv.tls_auth) |auth| freeCertKeyPair(gpa, auth);
    if (srv.tls_client_auth) |store| freeClientAuth(gpa, store);
    if (srv.group) |g| gpa.free(g);
    gpa.free(srv.reactors);
    gpa.destroy(srv);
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
export fn relic_server_bind(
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

export fn relic_server_port(srv: *Server) u16 {
    return srv.bound_port.load(.acquire);
}

/// Whether the server speaks TLS, which a joining isolate learns here.
export fn relic_server_secure(srv: *Server) bool {
    return srv.tls_auth != null;
}

/// Creates the reactor for the calling isolate, on the calling thread,
/// and attaches it to `srv`. `port` receives the wake messages. Null when
/// every slot is taken or the runtime could not start.
export fn relic_reactor_create(srv: *Server, port: dart.Dart_Port_DL) ?*Reactor {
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

export fn relic_reactor_stop(r: *Reactor) void {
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

/// Stops the accept loop once. A second poke after the listener closed
/// is a refused connect, which Windows takes two seconds to report.
fn stopAcceptor(srv: *Server) void {
    if (srv.stop.swap(true, .acq_rel)) return;
    pokeAcceptor(srv);
}

/// Detaches the reactor, cancels its connections and frees it. Assumes
/// Dart has aborted every exchange it still held. The last reactor out
/// stops the server, which blocks until its thread has joined, and frees
/// it. Both pointers are dead afterwards.
export fn relic_reactor_destroy(r: *Reactor) void {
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

/// What relic_reactor_tick returns, a u32 over the C ABI. TickResult in
/// lib/src/bindings.dart reads the same bits.
pub const TickResult = packed struct(u32) {
    /// Exchanges written to `out`, at most `max`.
    count: u31,
    /// The tick left work behind: ready tasks, sockets just spawned, or
    /// exchanges that did not fit in `out`. The next tick should come
    /// without a wait.
    pending: bool,
};

comptime {
    std.debug.assert(@bitOffsetOf(TickResult, "count") == 0);
    std.debug.assert(@bitOffsetOf(TickResult, "pending") == 31);
}

/// One pass of the reactor: takes in the sockets the acceptor handed over,
/// starts the writers Dart's queued output waits for, runs its tasks,
/// polls the loop for at most `wait_us`, and writes up to `max` exchanges
/// that are ready for a handler to `out`.
export fn relic_reactor_tick(r: *Reactor, wait_us: u32, out: [*]*ExchangeView, max: u32) TickResult {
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
export fn relic_reactor_events(r: *Reactor, out: [*]usize, max: u32) u32 {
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
export fn relic_reactor_wait(r: *Reactor) void {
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

/// Writes `secs` since the epoch as an IMF-fixdate, `Sun, 06 Nov 1994
/// 08:49:37 GMT`.
fn formatHttpDate(secs: i64, out: *[http_date_len]u8) void {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(secs) };
    const day = epoch.getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const clock = epoch.getDaySeconds();
    // 1970-01-01 was a Thursday.
    const weekday = @mod(day.day + 4, 7);
    const days = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    _ = std.fmt.bufPrint(out, "{s}, {d:0>2} {s} {d:0>4} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{
        days[weekday],
        month_day.day_index + 1,
        months[month_day.month.numeric() - 1],
        year_day.year,
        clock.getHoursIntoDay(),
        clock.getMinutesIntoHour(),
        clock.getSecondsIntoMinute(),
    }) catch unreachable;
}

/// Copies the reactor's Date over the value Dart left in the response
/// head, in the write buffer for an inline response or in `resp_head`.
fn stampDate(r: *Reactor, ex: *Exchange, w: *std.Io.Writer) void {
    const at = ex.view.date_off;
    if (at == 0) return;
    const end = at + http_date_len;
    if (ex.resp_inline_len != 0) {
        if (end <= ex.resp_inline_len) @memcpy(w.buffer[at..end], &r.date);
    } else if (ex.resp_head) |head| {
        if (end <= ex.resp_head_len) @memcpy(head[at..end], &r.date);
    }
}

test "formatHttpDate: the epoch and a leap day" {
    var out: [http_date_len]u8 = undefined;
    formatHttpDate(0, &out);
    try std.testing.expectEqualStrings("Thu, 01 Jan 1970 00:00:00 GMT", &out);
    // RFC 9110 5.6.7's example.
    formatHttpDate(784111777, &out);
    try std.testing.expectEqualStrings("Sun, 06 Nov 1994 08:49:37 GMT", &out);
    formatHttpDate(1709164800 + 86399, &out);
    try std.testing.expectEqualStrings("Thu, 29 Feb 2024 23:59:59 GMT", &out);
}

/// Loop time in milliseconds, the clock the waiter's deadline is on.
fn nowMs() i64 {
    return @divFloor(@as(i64, @intCast(zio.now().toNanoseconds())), std.time.ns_per_ms);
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
const DartCall = struct {
    executor: *Executor,

    fn begin(r: *Reactor) DartCall {
        const executor = &r.rt.main_executor;
        bindThread(executor);
        return .{ .executor = executor };
    }

    fn end(self: DartCall) void {
        unbindThread(self.executor);
    }
};

/// Ownership of `head`, `head_cap` bytes from relic_alloc of which
/// `head_len` are the head, and of `body`, `body_len` bytes from
/// relic_alloc, passes to native.
export fn relic_respond(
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
export fn relic_write_chunk(v: *ExchangeView, data: [*]u8, len: usize) bool {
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
export fn relic_finish_stream(v: *ExchangeView, ok: bool) void {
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
export fn relic_abort(v: *ExchangeView) void {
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
export fn relic_hijack(v: *ExchangeView) void {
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
export fn relic_ws_upgrade(v: *ExchangeView, head: [*]u8, head_len: u32, max_message: u32, deflate: u8, server_window_bits: u8, client_window_bits: u8, level: u8, threshold: u32) void {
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
export fn relic_ws_send(v: *ExchangeView, data: ?[*]u8, len: usize, opcode: u8) bool {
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
export fn relic_ws_read(v: *ExchangeView, data: *?[*]u8, len: *usize, kind: *u8) u8 {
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
export fn relic_alloc(len: usize) ?[*]u8 {
    const bytes = dart_bytes.alloc(u8, len) catch return null;
    return bytes.ptr;
}

/// Frees `len` bytes that relic_alloc gave, or that native handed to Dart
/// as `len` bytes.
export fn relic_free(p: [*]u8, len: usize) void {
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

test "MPSC queue under contention from several producer threads" {
    var q: Mpsc = undefined;
    q.init();

    const producers = 4;
    const per_producer = 250_000;
    const Ctx = struct {
        fn produce(queue: *Mpsc, nodes: []Node) void {
            for (nodes) |*n| queue.push(n);
        }
    };
    const nodes = try std.testing.allocator.alloc(Node, producers * per_producer);
    defer std.testing.allocator.free(nodes);
    for (nodes) |*n| n.* = .{};

    var threads: [producers]std.Thread = undefined;
    for (&threads, 0..) |*t, i| {
        t.* = try std.Thread.spawn(.{}, Ctx.produce, .{ &q, nodes[i * per_producer .. (i + 1) * per_producer] });
    }
    var popped: usize = 0;
    while (popped < nodes.len) {
        if (q.pop() != null) popped += 1 else std.atomic.spinLoopHint();
    }
    for (&threads) |*t| t.join();
    try std.testing.expect(q.pop() == null);
}

const test_options: Options = .{
    .reactor_capacity = 4,
    .backlog = 16,
    .max_connections = 0,
    .max_inline_body = 1 << 20,
    .idle_timeout_ms = 0,
    .header_timeout_ms = 0,
    .body_timeout_ms = 0,
    .write_timeout_ms = 0,
    .v6_only = false,
};

/// A plain server on a free loopback port, as most tests bind one.
fn testBind(group: ?[*:0]const u8) ?*Server {
    var failure: BindFailure = undefined;
    return relic_server_bind(group, "127.0.0.1", 0, &test_options, null, &failure);
}

test "registry: the last detach returns without waiting out an accept" {
    const srv = testBind("poke-group") orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.CreateFailed;
    const start = std.Io.Clock.awake.now(threadIo());
    relic_reactor_destroy(r);
    // The accept timeout is a second. A poke ends the wait in a few
    // milliseconds, and well under this even on a loaded machine.
    try std.testing.expect(start.durationTo(std.Io.Clock.awake.now(threadIo())).toMilliseconds() < 500);
}

test "registry: a group binds once on port 0 and the last detach stops it" {
    const a = testBind("test-group") orelse return error.BindFailed;
    const b = testBind("test-group") orelse return error.BindFailed;
    try std.testing.expect(a == b);
    try std.testing.expect(relic_server_port(a) != 0);

    const ra = relic_reactor_create(a, 1) orelse return error.AttachFailed;
    const rb = relic_reactor_create(b, 2) orelse return error.AttachFailed;
    try std.testing.expect(ra.slot != rb.slot);

    relic_reactor_destroy(ra);
    // Still registered while one reactor is attached.
    try std.testing.expect(testBind("test-group") == a);
    relic_reactor_destroy(rb);
    // Gone, so a new bind creates a new server.
    const c = testBind("test-group") orelse return error.BindFailed;
    try std.testing.expect(c != a or relic_server_port(c) != 0);
    const rc = relic_reactor_create(c, 3) orelse return error.AttachFailed;
    relic_reactor_destroy(rc);
}

test "registry: different groups and no group are separate servers" {
    const a = testBind("group-a") orelse return error.BindFailed;
    const b = testBind("group-b") orelse return error.BindFailed;
    const c = testBind(null) orelse return error.BindFailed;
    try std.testing.expect(a != b and b != c and a != c);
    try std.testing.expect(relic_server_port(a) != relic_server_port(b));
    for ([_]*Server{ a, b, c }) |srv| {
        const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
        relic_reactor_destroy(r);
    }
}

test "registry: a join with other TLS settings is refused" {
    var failure: BindFailure = undefined;
    const pem = testPem(test_chain, test_key);
    const a = relic_server_bind("tls-group", "127.0.0.1", 0, &test_options, &pem, &failure) orelse return error.BindFailed;
    try std.testing.expect(relic_server_bind("tls-group", "127.0.0.1", 0, &test_options, &pem, &failure) == a);
    try std.testing.expect(relic_server_bind("tls-group", "127.0.0.1", 0, &test_options, null, &failure) == null);
    try std.testing.expectEqual(BindFailure.tls_mismatch, failure);
    const other = testPemClientAuthorities(test_chain);
    try std.testing.expect(relic_server_bind("tls-group", "127.0.0.1", 0, &test_options, &other, &failure) == null);
    try std.testing.expectEqual(BindFailure.tls_mismatch, failure);
    const r = relic_reactor_create(a, 1) orelse return error.AttachFailed;
    relic_reactor_destroy(r);
}

test "attach: a full server refuses" {
    const srv = testBind(null) orelse return error.BindFailed;
    var reactors: [4]*Reactor = undefined;
    for (&reactors, 0..) |*r, i| {
        r.* = relic_reactor_create(srv, @intCast(i + 1)) orelse return error.AttachFailed;
    }
    try std.testing.expect(relic_reactor_create(srv, 9) == null);
    for (reactors) |r| relic_reactor_destroy(r);
}

/// The open file descriptors of the process, as fcntl sees them. What a
/// leaked runtime loop or poke pipe shows up in.
fn openFdCount() u32 {
    var n: u32 = 0;
    var fd: c_int = 0;
    while (fd < 4096) : (fd += 1) {
        if (libc.fcntl(fd, std.c.F.GETFD) != -1) n += 1;
    }
    return n;
}

test "accept: a descriptor shortage stalls the acceptor and does not end it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    // Every free descriptor below a lowered limit is taken by a filler,
    // one filler then makes way for the client socket, and the accepted
    // connection has nowhere to go.
    const shortages_before = accept_shortages.load(.monotonic);
    const limit = try std.posix.getrlimit(.NOFILE);
    defer std.posix.setrlimit(.NOFILE, limit) catch {};
    try std.posix.setrlimit(.NOFILE, .{ .cur = @intCast(openFdCount() + 8), .max = limit.max });
    var fillers: [64]c_int = undefined;
    var filled: usize = 0;
    while (filled < fillers.len) : (filled += 1) {
        const fd = libc.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
        if (fd < 0) break;
        fillers[filled] = fd;
    }
    try std.testing.expect(filled >= 2 and filled < fillers.len);
    defer for (fillers[0..filled]) |fd| {
        _ = libc.close(fd);
    };
    filled -= 1;
    _ = libc.close(fillers[filled]);
    const client = libc.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
    try std.testing.expect(client >= 0);
    defer _ = libc.close(client);
    const address: std.c.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, relic_server_port(srv)),
        .addr = std.mem.nativeToBig(u32, 0x7f000001),
    };
    try std.testing.expectEqual(0, libc.connect(client, @ptrCast(&address), @sizeOf(std.c.sockaddr.in)));
    const request = "GET /x HTTP/1.1\r\nHost: t\r\n\r\n";
    try std.testing.expectEqual(@as(isize, request.len), libc.write(client, request, request.len));

    // The accept fails. How long the shortage lasts is the kernel's
    // business. io_uring allots a descriptor past the limit on the retry.
    var out: [4]*ExchangeView = undefined;
    var rounds: usize = 0;
    while (accept_shortages.load(.monotonic) == shortages_before and rounds < 300) : (rounds += 1) {
        for (out[0..relic_reactor_tick(r, 0, &out, out.len).count]) |v| relic_abort(v);
        sleepMs(10);
    }
    try std.testing.expect(accept_shortages.load(.monotonic) > shortages_before);

    // Two descriptors free up and a second client arrives. The acceptor
    // serves it, and the first client too where the kernel kept it.
    filled -= 2;
    _ = libc.close(fillers[filled]);
    _ = libc.close(fillers[filled + 1]);
    const second = libc.socket(std.c.AF.INET, std.c.SOCK.STREAM, 0);
    try std.testing.expect(second >= 0);
    defer _ = libc.close(second);
    try std.testing.expectEqual(0, libc.connect(second, @ptrCast(&address), @sizeOf(std.c.sockaddr.in)));
    const second_request = "GET /y HTTP/1.1\r\nHost: t\r\n\r\n";
    try std.testing.expectEqual(@as(isize, second_request.len), libc.write(second, second_request, second_request.len));
    var served_second = false;
    rounds = 0;
    while (!served_second and rounds < 300) : (rounds += 1) {
        const n = relic_reactor_tick(r, 0, &out, out.len).count;
        for (out[0..n]) |v| {
            const target = v.head[v.target_off .. v.target_off + v.target_len];
            if (std.mem.eql(u8, target, "/y")) served_second = true else try std.testing.expectEqualStrings("/x", target);
            relic_abort(v);
        }
        sleepMs(10);
    }
    try std.testing.expect(served_second);
}

test "stop: a stopped reactor sheds its idle connections and the last one closes the listener" {
    const srv = testBind(null) orelse return error.BindFailed;
    try checkStopShedsIdle(srv);
}

/// Connects one client that sends nothing, stops the reactor, and claims
/// the connection goes and the listener closes.
fn checkStopShedsIdle(srv: *Server) !void {
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);
    const port = relic_server_port(srv);

    const idle = try TestClient.connect(port);
    defer idle.close();
    var out: [4]*ExchangeView = undefined;
    var rounds: usize = 0;
    while (r.idle.load(.monotonic) == 0 and rounds < 200) : (rounds += 1) {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }
    try std.testing.expectEqual(1, r.connections.load(.monotonic));

    relic_reactor_stop(r);

    rounds = 0;
    while (r.connections.load(.monotonic) != 0 and rounds < 200) : (rounds += 1) {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }
    try std.testing.expectEqual(0, r.connections.load(.monotonic));
    // The acceptor closes the listener on its way out, a moment after the stop.
    var refused = false;
    rounds = 0;
    while (!refused and rounds < 200) : (rounds += 1) {
        if (TestClient.connect(port)) |probe| {
            probe.close();
            sleepMs(5);
        } else |_| {
            refused = true;
        }
    }
    try std.testing.expect(refused);
}

test "attach: a refused attach leaks no file descriptors" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const srv = testBind(null) orelse return error.BindFailed;
    var reactors: [4]*Reactor = undefined;
    for (&reactors, 0..) |*r, i| {
        r.* = relic_reactor_create(srv, @intCast(i + 1)) orelse return error.AttachFailed;
    }
    defer for (reactors) |r| relic_reactor_destroy(r);
    const before = openFdCount();

    try std.testing.expect(relic_reactor_create(srv, 9) == null);

    try std.testing.expectEqual(before, openFdCount());
}

/// A blocking plain-text client on zio's socket calls, which Winsock and
/// Wine serve where Zig's std.Io does not. The test thread drives it
/// between ticks.
const TestClient = struct {
    const net = zio.os.net;

    fd: net.fd_t,

    fn connect(port: u16) !TestClient {
        const fd = try net.socket(.ipv4, .stream, .tcp, .{ .nonblocking = false });
        errdefer net.close(fd);
        const address = zio.net.IpAddress.initIp4(.{ 127, 0, 0, 1 }, port);
        try net.connect(fd, &address.any, @sizeOf(net.sockaddr.in));
        return .{ .fd = fd };
    }

    fn close(self: TestClient) void {
        net.close(self.fd);
    }

    /// Ends the connection as a peer that hangs up, and leaves the
    /// descriptor to `close`.
    fn hangUp(self: TestClient) void {
        net.shutdown(self.fd, .both) catch {};
    }

    fn writeAll(self: TestClient, bytes: []const u8) !void {
        var sent: usize = 0;
        while (sent < bytes.len) {
            const rest = bytes[sent..];
            var buffers = [_]net.iovec_const{
                if (builtin.os.tag == .windows)
                    .{ .len = @intCast(rest.len), .buf = @constCast(rest.ptr) }
                else
                    .{ .base = rest.ptr, .len = rest.len },
            };
            sent += try net.send(self.fd, &buffers, .{});
        }
    }

    /// Reads what has arrived, without waiting for more.
    fn readSome(self: TestClient, buffer: []u8) !usize {
        var fds = [_]net.pollfd{.{ .fd = self.fd, .events = net.POLL.IN, .revents = 0 }};
        if (try net.poll(&fds, 0) == 0) return 0;
        var buffers = [_]net.iovec{
            if (builtin.os.tag == .windows)
                .{ .len = @intCast(buffer.len), .buf = buffer.ptr }
            else
                .{ .base = buffer.ptr, .len = buffer.len },
        };
        return try net.recv(self.fd, &buffers, .{});
    }
};

test "wait: a tick while the waiter is armed does not lose the next wake" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);
    var out: [4]*ExchangeView = undefined;

    // The waiter announces its wait and parks with no deadline.
    relic_reactor_wait(r);
    sleepMs(50);
    try std.testing.expect(r.waiter_armed.load(.acquire));
    // A tick's poll clears the announcement. The wait that ends the
    // drain turn finds the waiter armed and must restore it.
    _ = relic_reactor_tick(r, 0, &out, out.len);
    relic_reactor_wait(r);
    // A completion finished on another loop reaches this one as a wake.
    r.rt.main_executor.loop.wake();
    var rounds: usize = 0;
    while (r.waiter_armed.load(.acquire) and rounds < 100) : (rounds += 1) sleepMs(10);
    try std.testing.expect(!r.waiter_armed.load(.acquire));
}

test "tick: a request reaches the ready list on the caller's thread and the response goes out" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    var out: [4]*ExchangeView = undefined;
    // Ticks until the connection task has issued its read, so the bytes
    // arrive through the loop and not through the optimistic first recv.
    var rounds: usize = 0;
    while (rounds < 20) : (rounds += 1) {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }
    try client.writeAll("GET /x HTTP/1.1\r\nHost: t\r\n\r\n");

    var n: u32 = 0;
    rounds = 0;
    while (n == 0 and rounds < 200) : (rounds += 1) {
        n = relic_reactor_tick(r, 0, &out, out.len).count;
        sleepMs(10);
    }
    try std.testing.expectEqual(1, n);
    const v = out[0];
    try std.testing.expectEqualStrings("/x", v.head[v.target_off .. v.target_off + v.target_len]);

    const head = "HTTP/1.1 204 No Content\r\ncontent-length: 0\r\n\r\n";
    const buf = relic_alloc(head.len).?;
    @memcpy(buf[0..head.len], head);
    relic_respond(v, buf, head.len, head.len, null, 0, false);
    rounds = 0;
    var got: [64]u8 = undefined;
    var total: usize = 0;
    while (total < head.len and rounds < 200) : (rounds += 1) {
        _ = relic_reactor_tick(r, 10_000, &out, out.len);
        total += try client.readSome(got[total..]);
    }
    try std.testing.expectEqualStrings(head, got[0..total]);

    // The peer closes. The connection task reads EOF and ends, which the
    // idle count shows, within a few ticks.
    client.close();
    rounds = 0;
    while (r.connections.load(.monotonic) != 0 and rounds < 600) : (rounds += 1) {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }
    try std.testing.expectEqual(0, r.idle.load(.monotonic));
    try std.testing.expectEqual(0, r.connections.load(.monotonic));
}

/// The stacks the reactor's tasks hold. The executor's own cache of free
/// stacks counts as checked out of the pool too.
fn testLiveStacks(r: *Reactor) usize {
    return r.rt.stack_pool.in_use - r.rt.main_executor.stack_cache.count;
}

/// Ticks until the reactor's tasks hold `stacks` stacks, or gives up.
fn testStacksBackTo(r: *Reactor, stacks: usize) !void {
    var out: [4]*ExchangeView = undefined;
    var rounds: usize = 0;
    while (testLiveStacks(r) != stacks and rounds < 200) : (rounds += 1) {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }
    try std.testing.expectEqual(stacks, testLiveStacks(r));
}

test "ws: an idle WebSocket holds no task, and a send's writer ends" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    const v = try testExchange(r, client, test_upgrade_request);
    // Every task the reactor runs, the connection task parked for the
    // handler among them.
    const parked = testLiveStacks(r);

    testUpgrade(v);
    var head: [test_switching_head.len]u8 = undefined;
    try std.testing.expectEqualStrings(test_switching_head, try testReceive(r, client, &head));
    try testStacksBackTo(r, parked - 1);

    const text = "hi";
    const text_buf = relic_alloc(text.len).?;
    @memcpy(text_buf[0..text.len], text);
    try std.testing.expect(relic_ws_send(v, text_buf, text.len, 1));
    var frame: [4]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 0x02, 'h', 'i' }, try testReceive(r, client, &frame));
    try testStacksBackTo(r, parked - 1);

    // The peer drops. The connection holds on for up to a second for Dart
    // to take the news, which nothing here does, and then ends.
    client.hangUp();
    try testConnectionsEnd(r);
}

test "hijack: an idle hijacked connection holds no task, and a write's writer ends" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    const v = try testExchange(r, client, "GET /raw HTTP/1.1\r\nHost: t\r\n\r\n");
    // Every task the reactor runs, the connection task parked for the
    // handler among them.
    const parked = testLiveStacks(r);

    relic_hijack(v);
    try testStacksBackTo(r, parked - 1);

    const text = "hi";
    const buf = relic_alloc(text.len).?;
    @memcpy(buf[0..text.len], text);
    try std.testing.expect(relic_write_chunk(v, buf, text.len));
    var got: [text.len]u8 = undefined;
    try std.testing.expectEqualStrings(text, try testReceive(r, client, &got));
    try testStacksBackTo(r, parked - 1);

    // Dart closes its sink. The writer writes the end, and the connection
    // closes.
    relic_finish_stream(v, true);
    try testConnectionsEnd(r);
}

test "respond: an answer from Dart wakes its task in the executor's own run queue" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    const v = try testExchange(r, client, "GET /x HTTP/1.1\r\nHost: t\r\n\r\n");
    const run_queue = &r.rt.main_executor.run_queue;
    try std.testing.expect(run_queue.isEmpty() and run_queue.overflow.isEmpty());

    const head = "HTTP/1.1 204 No Content\r\ncontent-length: 0\r\n\r\n";
    const buf = relic_alloc(head.len).?;
    @memcpy(buf[0..head.len], head);
    relic_respond(v, buf, head.len, head.len, null, 0, false);
    // The overflow is the remote queue, whose wakes also wake the waiter.
    try std.testing.expect(!run_queue.isEmpty());
    try std.testing.expect(run_queue.overflow.isEmpty());

    var got: [head.len]u8 = undefined;
    try std.testing.expectEqualStrings(head, try testReceive(r, client, &got));
}

test "ws: a frame Dart sends goes out in the next tick" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    const v = try testExchange(r, client, test_upgrade_request);
    testUpgrade(v);
    var head: [test_switching_head.len]u8 = undefined;
    try std.testing.expectEqualStrings(test_switching_head, try testReceive(r, client, &head));
    var out: [4]*ExchangeView = undefined;
    var rounds: usize = 0;
    while (rounds < 10) : (rounds += 1) _ = relic_reactor_tick(r, 0, &out, out.len);

    const text = "hi";
    const text_buf = relic_alloc(text.len).?;
    @memcpy(text_buf[0..text.len], text);
    try std.testing.expect(relic_ws_send(v, text_buf, text.len, 1));
    _ = relic_reactor_tick(r, 0, &out, out.len);
    sleepMs(20);
    var frame: [4]u8 = undefined;
    try std.testing.expectEqual(frame.len, try client.readSome(&frame));
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 0x02, 'h', 'i' }, &frame);

    client.hangUp();
    try testConnectionsEnd(r);
}

test "ws: a body chunk the pump reads after Dart upgraded does not reach Dart" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    // The pump fills a whole chunk unless the body ends, so it waits.
    const v = try testExchange(r, client, test_upgrade_chunked_head ++ "2\r\nhi\r\n");
    const ex: *Exchange = @fieldParentPtr("view", v);
    var events: [8]usize = undefined;
    _ = relic_reactor_events(r, &events, events.len);
    try std.testing.expectEqual(0, ex.in_pending);

    // Dart has upgraded, and the pump reads the end of the body before the
    // connection task runs again, as when the tick budget holds that task
    // back.
    ex.upgraded = true;
    try client.writeAll("0\r\n\r\n");
    var out: [4]*ExchangeView = undefined;
    var rounds: usize = 0;
    while (rounds < 20) : (rounds += 1) {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }
    try std.testing.expectEqual(0, ex.in_pending);
    try std.testing.expectEqual(0, relic_reactor_events(r, &events, events.len));

    client.hangUp();
    relic_abort(v);
    try testConnectionsEnd(r);
}

test "events: a tick's last events reach Dart before its plain ones" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    // One frame posts a plain event and its last one in the same tick,
    // another connection a plain event in between.
    const a: usize = 0x1000;
    const b: usize = 0x2000;
    try r.events.appendSlice(r.gpa, &.{ a, b, a | 1 });
    var out: [3]usize = undefined;
    try std.testing.expectEqual(1, relic_reactor_events(r, &out, 1));
    try std.testing.expectEqual(a | 1, out[0]);
    try std.testing.expectEqual(2, relic_reactor_events(r, &out, out.len));
    try std.testing.expect(out[0] & 1 == 0 and out[1] & 1 == 0);
    try std.testing.expectEqual(0, relic_reactor_events(r, &out, out.len));
}

test "ws: an upgrade drops the rest of a request body before the peer's frames" {
    var options = test_options;
    options.max_inline_body = 1024;
    var failure: BindFailure = undefined;
    const srv = relic_server_bind(null, "127.0.0.1", 0, &options, null, &failure) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    const body: [32 << 10]u8 = @splat(0);
    const v = try testExchange(r, client, test_upgrade_head_with_length ++ body[0 .. 4 << 10]);
    testUpgrade(v);
    var out: [4]*ExchangeView = undefined;
    var rounds: usize = 0;
    while (rounds < 10) : (rounds += 1) {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }

    // The rest of the body, then a masked ping with no payload.
    try client.writeAll(body[4 << 10 ..]);
    try client.writeAll(&.{ 0x89, 0x80, 1, 2, 3, 4 });
    var got: [test_switching_head.len + 2]u8 = undefined;
    try std.testing.expectEqualSlices(u8, test_switching_head ++ [_]u8{ 0x8A, 0x00 }, try testReceive(r, client, &got));

    client.hangUp();
    try testConnectionsEnd(r);
}

test "ws: an upgrade whose chunked body has not ended closes without the 101" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    const v = try testExchange(r, client, test_upgrade_chunked_head ++ "2\r\nhi\r\n");
    var events: [8]usize = undefined;
    _ = relic_reactor_events(r, &events, events.len);
    testUpgrade(v);
    try testConnectionsEnd(r);

    // Dart lets go of the view.
    try std.testing.expectEqual(1, relic_reactor_events(r, &events, events.len));
    try std.testing.expectEqual(@intFromPtr(v) | 1, events[0]);
    var got: [test_switching_head.len]u8 = undefined;
    try std.testing.expectEqual(0, try client.readSome(&got));
}

/// Sends `request` once the connection task has issued its read, and
/// returns the exchange it reaches Dart as.
fn testExchange(r: *Reactor, client: TestClient, request: []const u8) !*ExchangeView {
    var out: [4]*ExchangeView = undefined;
    var rounds: usize = 0;
    while (rounds < 20) : (rounds += 1) {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }
    try client.writeAll(request);
    var n: u32 = 0;
    rounds = 0;
    while (n == 0 and rounds < 200) : (rounds += 1) {
        n = relic_reactor_tick(r, 0, &out, out.len).count;
        sleepMs(10);
    }
    try std.testing.expectEqual(1, n);
    return out[0];
}

/// A WebSocket handshake, with the sample key of RFC 6455 1.3.
const test_upgrade_request = "GET / HTTP/1.1\r\nHost: t\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
    "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n";

/// A WebSocket handshake with a 32 KiB body, which streams to Dart on a
/// server whose inline limit is below that.
const test_upgrade_head_with_length = "GET / HTTP/1.1\r\nHost: t\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
    "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nContent-Length: 32768\r\n\r\n";

/// A WebSocket handshake with a chunked body, which streams to Dart.
const test_upgrade_chunked_head = "GET / HTTP/1.1\r\nHost: t\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
    "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nTransfer-Encoding: chunked\r\n\r\n";

/// The 101 a test hands over for Dart.
const test_switching_head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n";

/// Makes the exchange a WebSocket, as Dart does, with test_switching_head.
fn testUpgrade(v: *ExchangeView) void {
    const head = relic_alloc(test_switching_head.len).?;
    @memcpy(head[0..test_switching_head.len], test_switching_head);
    // No permessage-deflate.
    relic_ws_upgrade(v, head, test_switching_head.len, 1 << 16, 0, 15, 15, 0, 0);
}

/// Ticks until the client has read `buf.len` bytes, or gives up, and
/// returns what it read.
fn testReceive(r: *Reactor, client: TestClient, buf: []u8) ![]u8 {
    var out: [4]*ExchangeView = undefined;
    var total: usize = 0;
    var rounds: usize = 0;
    while (total < buf.len and rounds < 200) : (rounds += 1) {
        _ = relic_reactor_tick(r, 10_000, &out, out.len);
        total += try client.readSome(buf[total..]);
    }
    return buf[0..total];
}

/// Sends 16 pieces of `max_head` bytes with a tick after each, as a peer
/// still sending does, then checks that the server kept the connection
/// through all of them and ends it when the peer hangs up.
fn testServerTakesMore(r: *Reactor, client: TestClient) !void {
    const piece: [max_head]u8 = @splat('a');
    var out: [4]*ExchangeView = undefined;
    for (0..16) |_| {
        try client.writeAll(&piece);
        _ = relic_reactor_tick(r, 5, &out, out.len);
    }
    try std.testing.expectEqual(1, r.connections.load(.monotonic));
    client.hangUp();
    try testConnectionsEnd(r);
}

test "close: a lingering close takes what the peer sends until it hangs up" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    const fill: [max_head]u8 = @splat('a');
    try client.writeAll("GET / HTTP/1.1\r\nX: " ++ fill);
    const reply = "HTTP/1.1 431 Request Header Fields Too Large\r\nconnection: close\r\ncontent-length: 0\r\n\r\n";
    var got: [reply.len]u8 = undefined;
    try std.testing.expectEqualStrings(reply, try testReceive(r, client, &got));

    try testServerTakesMore(r, client);
}

/// Answers a POST that has sent 1 KiB of the body it declares, with Dart
/// reading none of it, and has the peer send on.
fn testAnswerToUnreadBody(comptime content_length: []const u8, close_after: bool) !void {
    var options = test_options;
    options.max_inline_body = 1024;
    var failure: BindFailure = undefined;
    const srv = relic_server_bind(null, "127.0.0.1", 0, &options, null, &failure) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    const start: [1024]u8 = @splat('a');
    const v = try testExchange(r, client, "POST / HTTP/1.1\r\nHost: t\r\nContent-Length: " ++ content_length ++ "\r\n\r\n" ++ start);
    const head = "HTTP/1.1 413 Content Too Large\r\ncontent-length: 0\r\n\r\n";
    const buf = relic_alloc(head.len).?;
    @memcpy(buf[0..head.len], head);
    relic_respond(v, buf, head.len, head.len, null, 0, close_after);
    var got: [head.len]u8 = undefined;
    try std.testing.expectEqualStrings(head, try testReceive(r, client, &got));

    try testServerTakesMore(r, client);
}

test "close: a response that closes the connection lingers for a body Dart left unread" {
    try testAnswerToUnreadBody("1048576", true);
}

test "close: a response to an unread body over max_discard lingers for it" {
    comptime std.debug.assert(8 << 20 > max_discard);
    try testAnswerToUnreadBody("8388608", false);
}

/// Has the sweeper cancel the connection task and take the cancel back,
/// as when a deadline passes in the tick its wait completes. The task
/// wakes to no cancel and parks again.
fn testSettledSweep(r: *Reactor) void {
    const conn: *Conn = @fieldParentPtr("node", r.conns.first.?);
    conn.expire();
    conn.settle();
}

test "sweep: a cancel taken back leaves the connection task as it was" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    const v = try testExchange(r, client, "GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    const conn: *Conn = @fieldParentPtr("node", r.conns.first.?);
    const before = conn.task.?.canceled_status.load(.acquire);
    testSettledSweep(r);
    try std.testing.expectEqual(before, conn.task.?.canceled_status.load(.acquire));

    relic_abort(v);
    try testConnectionsEnd(r);
}

/// Waits for the connection to wait for input, asks for its buffers as
/// the sweeper does after rest_after_ms, and ticks until they are back
/// and the connection is parked.
fn testRest(r: *Reactor) !void {
    const conn: *Conn = @fieldParentPtr("node", r.conns.first.?);
    var out: [4]*ExchangeView = undefined;
    var rounds: usize = 0;
    while (!conn.couldRest() and rounds < 200) : (rounds += 1) {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }
    try std.testing.expect(conn.couldRest());
    conn.askRest();
    rounds = 0;
    while (conn.link.?.buffers != null and rounds < 200) : (rounds += 1) {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }
    try std.testing.expectEqual(null, conn.link.?.buffers);
    try std.testing.expectEqual(null, conn.task);
    try std.testing.expectEqual(1, r.parked);
}

/// A connection that answered one request and parked in its wait for
/// the next.
fn testParked(r: *Reactor, client: TestClient) !void {
    testRespondNoContent(try testExchange(r, client, "GET / HTTP/1.1\r\nHost: t\r\n\r\n"));
    var reply: [test_no_content.len]u8 = undefined;
    try std.testing.expectEqualStrings(test_no_content, try testReceive(r, client, &reply));
    try testRest(r);
}

test "park: a connection that waits for a request holds no task" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    const v = try testExchange(r, client, "GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    const in_handler = testLiveStacks(r);
    testRespondNoContent(v);
    var reply: [test_no_content.len]u8 = undefined;
    try std.testing.expectEqualStrings(test_no_content, try testReceive(r, client, &reply));
    try testRest(r);
    try testStacksBackTo(r, in_handler - 1);
    try std.testing.expectEqual(1, r.connections.load(.monotonic));
    try std.testing.expectEqual(1, r.idle.load(.monotonic));
}

test "park: a parked connection past its deadline is closed" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    try testParked(r, client);

    // As the sweeper does once the idle timeout passed, from a task of
    // the loop's thread.
    const conn: *Conn = @fieldParentPtr("node", r.conns.first.?);
    {
        const call = DartCall.begin(r);
        defer call.end();
        conn.expire();
    }
    try testConnectionsEnd(r);
    try std.testing.expectEqual(0, r.parked);
    try std.testing.expectEqual(0, r.idle.load(.monotonic));
}

test "park: a stopped reactor sheds a parked connection" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    try testParked(r, client);

    relic_reactor_stop(r);
    try testConnectionsEnd(r);
    try std.testing.expectEqual(0, r.parked);
}

test "park: a destroy takes a parked connection down" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    try testParked(r, client);

    relic_reactor_destroy(r);
    // The peer reads the end of the connection.
    var byte: [1]u8 = undefined;
    var fds = [_]TestClient.net.pollfd{.{ .fd = client.fd, .events = TestClient.net.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(1, try TestClient.net.poll(&fds, 2000));
    try std.testing.expectEqual(0, try client.readSome(&byte));
}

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

test "park: a parked WebSocket ends when Dart aborts it" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    const v = try testExchange(r, client, test_upgrade_request);
    testUpgrade(v);
    var head: [test_switching_head.len]u8 = undefined;
    try std.testing.expectEqualStrings(test_switching_head, try testReceive(r, client, &head));
    var out: [4]*ExchangeView = undefined;
    var rounds: usize = 0;
    while (r.parked == 0 and rounds < 200) : (rounds += 1) _ = relic_reactor_tick(r, 5_000, &out, out.len);
    try std.testing.expectEqual(1, r.parked);

    relic_abort(v);
    try testConnectionsEnd(r);
    try std.testing.expectEqual(0, r.parked);
    try std.testing.expectEqual(0, r.active.load(.monotonic));
}

test "buffers: a trim frees the spare ones no connection needed since the last trim" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    var taken: [kept_spare_buffers + 4]*Buffers = undefined;
    for (&taken) |*buffers| buffers.* = try r.takeBuffers();
    for (taken) |buffers| r.giveBuffers(buffers);
    // All were in use since the last trim.
    r.trimSpareBuffers(kept_spare_buffers);
    try std.testing.expectEqual(taken.len, r.spare_buffers_count);

    // Three are needed, so one more than is kept was not.
    for (taken[0..3]) |*buffers| buffers.* = try r.takeBuffers();
    for (taken[0..3]) |buffers| r.giveBuffers(buffers);
    r.trimSpareBuffers(kept_spare_buffers);
    try std.testing.expectEqual(taken.len - 1, r.spare_buffers_count);

    // None is needed.
    r.trimSpareBuffers(kept_spare_buffers);
    try std.testing.expectEqual(kept_spare_buffers, r.spare_buffers_count);
}

const test_no_content = "HTTP/1.1 204 No Content\r\ncontent-length: 0\r\n\r\n";

/// Answers with test_no_content, as Dart does.
fn testRespondNoContent(v: *ExchangeView) void {
    const buf = relic_alloc(test_no_content.len).?;
    @memcpy(buf[0..test_no_content.len], test_no_content);
    relic_respond(v, buf, test_no_content.len, test_no_content.len, null, 0, false);
}

test "rest: a connection that waits for a request gives its buffers back and takes them for the next" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    testRespondNoContent(try testExchange(r, client, "GET / HTTP/1.1\r\nHost: t\r\n\r\n"));
    var reply: [test_no_content.len]u8 = undefined;
    try std.testing.expectEqualStrings(test_no_content, try testReceive(r, client, &reply));
    try std.testing.expectEqual(0, r.spare_buffers_count);

    try testRest(r);
    try std.testing.expectEqual(1, r.spare_buffers_count);

    const target = "/next";
    const v = try testExchange(r, client, "GET " ++ target ++ " HTTP/1.1\r\nHost: t\r\n\r\n");
    try std.testing.expectEqualStrings(target, v.head[v.target_off .. v.target_off + v.target_len]);
    try std.testing.expectEqual(0, r.spare_buffers_count);
    testRespondNoContent(v);
    try std.testing.expectEqualStrings(test_no_content, try testReceive(r, client, &reply));

    client.hangUp();
    try testConnectionsEnd(r);
    try std.testing.expectEqual(1, r.spare_buffers_count);
}

test "rest: a connection without its buffers ends when the peer hangs up" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    testRespondNoContent(try testExchange(r, client, "GET / HTTP/1.1\r\nHost: t\r\n\r\n"));
    var reply: [test_no_content.len]u8 = undefined;
    try std.testing.expectEqualStrings(test_no_content, try testReceive(r, client, &reply));
    try testRest(r);

    client.hangUp();
    try testConnectionsEnd(r);
    try std.testing.expectEqual(1, r.spare_buffers_count);
}

test "rest: a WebSocket with nothing to read gives its buffers back, and a send and a frame take them" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    const v = try testExchange(r, client, test_upgrade_request);
    testUpgrade(v);
    var head: [test_switching_head.len]u8 = undefined;
    try std.testing.expectEqualStrings(test_switching_head, try testReceive(r, client, &head));
    // It starts without them.
    const conn: *Conn = @fieldParentPtr("node", r.conns.first.?);
    try std.testing.expectEqual(null, conn.link.?.buffers);
    try std.testing.expectEqual(1, r.spare_buffers_count);

    // Dart sends while the connection is parked. The writer takes them,
    // and gives them back once it is done.
    const text = "hi";
    const text_buf = relic_alloc(text.len).?;
    @memcpy(text_buf[0..text.len], text);
    try std.testing.expect(relic_ws_send(v, text_buf, text.len, 1));
    var frame: [4]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 0x02, 'h', 'i' }, try testReceive(r, client, &frame));
    try std.testing.expectEqual(null, conn.link.?.buffers);
    try std.testing.expectEqual(1, r.spare_buffers_count);

    // The peer's masked "yo", which starts the connection's task.
    try client.writeAll(&.{ 0x81, 0x82, 1, 2, 3, 4, 'y' ^ 1, 'o' ^ 2 });
    var data: ?[*]u8 = null;
    var len: usize = 0;
    var kind: u8 = 0;
    var out: [4]*ExchangeView = undefined;
    var rounds: usize = 0;
    while (relic_ws_read(v, &data, &len, &kind) == 0 and rounds < 200) : (rounds += 1) {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }
    try std.testing.expectEqual(@backingInt(WsKind.text), kind);
    try std.testing.expectEqualStrings("yo", data.?[0..len]);
    relic_free(data.?, len);
    try std.testing.expectEqual(0, r.spare_buffers_count);

    client.hangUp();
    try testConnectionsEnd(r);
}

test "rest: a cancel that comes with the input does not end the connection" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    testRespondNoContent(try testExchange(r, client, "GET / HTTP/1.1\r\nHost: t\r\n\r\n"));
    var reply: [test_no_content.len]u8 = undefined;
    try std.testing.expectEqualStrings(test_no_content, try testReceive(r, client, &reply));
    const conn: *Conn = @fieldParentPtr("node", r.conns.first.?);
    var out: [4]*ExchangeView = undefined;
    var rounds: usize = 0;
    while (!conn.couldRest() and rounds < 200) : (rounds += 1) {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }
    try std.testing.expect(conn.couldRest());

    // The request is in the socket before the task hears of the cancel.
    try client.writeAll("GET /second HTTP/1.1\r\nHost: t\r\n\r\n");
    sleepMs(20);
    conn.askRest();
    var n: u32 = 0;
    rounds = 0;
    while (n == 0 and rounds < 200) : (rounds += 1) {
        n = relic_reactor_tick(r, 0, &out, out.len).count;
        sleepMs(5);
    }
    try std.testing.expectEqual(1, n);
    const v = out[0];
    try std.testing.expectEqualStrings("/second", v.head[v.target_off .. v.target_off + v.target_len]);
    // The task parks for Dart with no cancel left to end that wait.
    rounds = 0;
    while (rounds < 10) : (rounds += 1) _ = relic_reactor_tick(r, 0, &out, out.len);
    testRespondNoContent(v);
    try std.testing.expectEqualStrings(test_no_content, try testReceive(r, client, &reply));

    client.hangUp();
    try testConnectionsEnd(r);
}

/// Ticks until the connection Dart took over waits for the peer: its
/// task reads, or it is parked with none.
fn testReading(r: *Reactor, ex: *Exchange) !void {
    var out: [4]*ExchangeView = undefined;
    var rounds: usize = 0;
    while (!ex.reading and r.parked == 0 and rounds < 200) : (rounds += 1) {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }
    try std.testing.expect(ex.reading or r.parked == 1);
}

/// Ticks until the reactor has no connection left.
fn testConnectionsEnd(r: *Reactor) !void {
    var out: [4]*ExchangeView = undefined;
    var rounds: usize = 0;
    while (r.connections.load(.monotonic) != 0 and rounds < 600) : (rounds += 1) {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }
    try std.testing.expectEqual(0, r.connections.load(.monotonic));
}

test "ws: an abort stops the read of a task the sweeper once cancelled" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    const v = try testExchange(r, client, test_upgrade_request);
    testSettledSweep(r);
    testUpgrade(v);
    try testReading(r, @fieldParentPtr("view", v));

    // The peer stays connected and silent, so only the stop ends the read.
    relic_abort(v);
    try testConnectionsEnd(r);
}

test "hijack: a closed sink stops the read of a task the sweeper once cancelled" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    const v = try testExchange(r, client, "GET /raw HTTP/1.1\r\nHost: t\r\n\r\n");
    testSettledSweep(r);
    relic_hijack(v);
    try testReading(r, @fieldParentPtr("view", v));

    // The writer writes the end and stops the read, which the silent peer
    // would never end.
    relic_finish_stream(v, true);
    try testConnectionsEnd(r);
}

/// A writer that fails every write and counts the tries.
const TestFailingWriter = struct {
    writer: std.Io.Writer = .{
        .vtable = &.{ .drain = drain, .rebase = std.Io.Writer.failingRebase },
        .buffer = &.{},
    },
    tries: usize = 0,

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        _ = data;
        _ = splat;
        const self: *TestFailingWriter = @fieldParentPtr("writer", w);
        self.tries += 1;
        return error.WriteFailed;
    }
};

test "ws: no frame goes out after a write failed" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    const v = try testExchange(r, client, test_upgrade_request);
    testUpgrade(v);
    const ex: *Exchange = @fieldParentPtr("view", v);
    try testReading(r, ex);

    var failing: TestFailingWriter = .{};
    ex.writer = &failing.writer;
    try std.testing.expect(relic_ws_send(v, null, 0, 2));
    try std.testing.expect(relic_ws_send(v, null, 0, 2));
    try testConnectionsEnd(r);
    try std.testing.expectEqual(1, failing.tries);
}

test "hijack: a destroy right after the sink closed still writes what was queued" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    var destroyed = false;
    defer if (!destroyed) relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    const v = try testExchange(r, client, "GET /raw HTTP/1.1\r\nHost: t\r\n\r\n");
    relic_hijack(v);
    try testReading(r, @fieldParentPtr("view", v));

    // Dart writes twice and closes its sink, and a forced server close
    // follows before a tick could start a writer. Each write is a send of
    // its own.
    for ([_][]const u8{ "hi", "there" }) |text| {
        const buf = relic_alloc(text.len).?;
        @memcpy(buf[0..text.len], text);
        try std.testing.expect(relic_write_chunk(v, buf, text.len));
    }
    relic_finish_stream(v, true);
    relic_reactor_destroy(r);
    destroyed = true;

    var got: [16]u8 = undefined;
    try std.testing.expectEqualStrings("hithere", try testReceiveAfterDestroy(client, got[0.."hithere".len]));
}

test "ws: a destroy right after an abort still writes the frames and the close Dart queued" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    var destroyed = false;
    defer if (!destroyed) relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    const v = try testExchange(r, client, test_upgrade_request);
    testUpgrade(v);
    var head: [test_switching_head.len]u8 = undefined;
    try std.testing.expectEqualStrings(test_switching_head, try testReceive(r, client, &head));
    try testReading(r, @fieldParentPtr("view", v));

    // Two frames that overflow the write buffer, then the close a forced
    // server close queues, and its abort.
    const size = 16 << 10;
    for (0..2) |_| {
        const buf = relic_alloc(size).?;
        @memset(buf[0..size], 'x');
        try std.testing.expect(relic_ws_send(v, buf, size, 2));
    }
    const close = relic_alloc(2).?;
    @memcpy(close[0..2], &[_]u8{ 0x03, 0xE9 });
    try std.testing.expect(relic_ws_send(v, close, 2, 8));
    relic_abort(v);
    relic_reactor_destroy(r);
    destroyed = true;

    const frame_len = 4 + size;
    var got: [2 * frame_len + 4]u8 = undefined;
    const received = try testReceiveAfterDestroy(client, &got);
    try std.testing.expectEqual(got.len, received.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x82, 126, 0x40, 0x00 }, received[frame_len .. frame_len + 4]);
    try std.testing.expectEqualSlices(u8, &.{ 0x88, 0x02, 0x03, 0xE9 }, received[2 * frame_len ..]);
}

/// Reads until `buf` is full or the server has closed and nothing more
/// arrives, and returns what was read. For a reactor already destroyed.
fn testReceiveAfterDestroy(client: TestClient, buf: []u8) ![]u8 {
    var total: usize = 0;
    var rounds: usize = 0;
    while (total < buf.len and rounds < 200) : (rounds += 1) {
        total += try client.readSome(buf[total..]);
        sleepMs(5);
    }
    return buf[0..total];
}

const test_ca = @import("test_certs").ca;
const test_chain = @import("test_certs").chain;
const test_key = @import("test_certs").key;
const test_encrypted_key = @import("test_certs").encrypted_key;
const test_encrypted_aes128_key = @import("test_certs").encrypted_aes128_key;
const test_encrypted_des3_key = @import("test_certs").encrypted_des3_key;
const test_legacy_aes128_key = @import("test_certs").legacy_aes128_key;
const test_legacy_key = @import("test_certs").legacy_key;
const test_rsa_chain = @import("test_certs").rsa_chain;
const test_rsa_pkcs1_key = @import("test_certs").rsa_pkcs1_key;
const test_rsa_legacy_key = @import("test_certs").rsa_legacy_key;

fn testPem(chain: []const u8, key: []const u8) TlsPem {
    return .{
        .certificate_chain = chain.ptr,
        .certificate_chain_len = chain.len,
        .private_key = key.ptr,
        .private_key_len = key.len,
        .password = null,
        .password_len = 0,
        .client_authorities = null,
        .client_authorities_len = 0,
    };
}

fn testPemClientAuthorities(authorities: []const u8) TlsPem {
    var pem = testPem(test_chain, test_key);
    pem.client_authorities = authorities.ptr;
    pem.client_authorities_len = authorities.len;
    return pem;
}

fn testPemPassword(chain: []const u8, key: []const u8, password: ?[]const u8) TlsPem {
    var pem = testPem(chain, key);
    if (password) |p| {
        pem.password = p.ptr;
        pem.password_len = p.len;
    }
    return pem;
}

test "tls: an encrypted key binds with its password" {
    var failure: BindFailure = undefined;
    for ([_][]const u8{ test_encrypted_key, test_encrypted_aes128_key, test_legacy_key, test_legacy_aes128_key }) |key| {
        const pem = testPemPassword(test_chain, key, "relic");
        const srv = relic_server_bind(null, "127.0.0.1", 0, &test_options, &pem, &failure) orelse return error.BindFailed;
        const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
        relic_reactor_destroy(r);
    }
}

test "tls: a PKCS#1 RSA key binds, plain and behind DEK-Info headers" {
    var failure: BindFailure = undefined;
    const plain = testPem(test_rsa_chain, test_rsa_pkcs1_key);
    const legacy = testPemPassword(test_rsa_chain, test_rsa_legacy_key, "relic");
    for ([_]TlsPem{ plain, legacy }) |pem| {
        const srv = relic_server_bind(null, "127.0.0.1", 0, &test_options, &pem, &failure) orelse return error.BindFailed;
        const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
        relic_reactor_destroy(r);
    }
}

test "tls: a bind names the half of the PEM it cannot use" {
    var failure: BindFailure = undefined;
    const cases = [_]struct { pem: TlsPem, failure: BindFailure }{
        .{ .pem = testPem(test_chain, test_chain), .failure = .private_key },
        .{ .pem = testPem(test_key, test_key), .failure = .certificate_chain },
        // The bundle keeps one certificate per subject.
        .{ .pem = testPem(test_chain ++ test_chain, test_key), .failure = .certificate_chain },
        .{ .pem = testPemClientAuthorities(""), .failure = .client_authorities },
        .{ .pem = testPemClientAuthorities(test_key), .failure = .client_authorities },
        .{ .pem = testPemClientAuthorities(test_chain ++ test_chain), .failure = .client_authorities },
        // A leaf, CA:FALSE.
        .{ .pem = testPemClientAuthorities(test_chain), .failure = .client_authorities },
        .{ .pem = testPemPassword(test_chain, test_encrypted_key, null), .failure = .password },
        .{ .pem = testPemPassword(test_chain, test_encrypted_key, "wrong"), .failure = .password },
        .{ .pem = testPemPassword(test_chain, test_legacy_key, "wrong"), .failure = .password },
        .{ .pem = testPemPassword(test_chain, test_key, "relic"), .failure = .password },
        // 3DES, which std lacks, is refused as a form before the password.
        .{ .pem = testPemPassword(test_chain, test_encrypted_des3_key, null), .failure = .private_key },
        .{ .pem = testPemPassword(test_chain, test_encrypted_des3_key, "relic"), .failure = .private_key },
    };
    for (cases) |case| {
        try std.testing.expect(relic_server_bind(null, "127.0.0.1", 0, &test_options, &case.pem, &failure) == null);
        try std.testing.expectEqual(case.failure, failure);
    }
}

test "tls: the test CA binds as client authorities" {
    var failure: BindFailure = undefined;
    const pem = testPemClientAuthorities(test_ca);
    const srv = relic_server_bind(null, "127.0.0.1", 0, &test_options, &pem, &failure) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    relic_reactor_destroy(r);
}

/// A client on its own thread that trusts the test CA, sends one request
/// over TLS and reads until the server closes.
const TestTlsClient = struct {
    port: u16,
    reply: [512]u8 = undefined,
    reply_len: usize = 0,
    err: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),
    /// Sends a request that keeps the connection first, reads
    /// test_no_content, and waits for `go` before the closing request.
    two: bool = false,
    waiting: std.atomic.Value(bool) = .init(false),
    go: std.atomic.Value(bool) = .init(false),

    fn run(self: *TestTlsClient) void {
        defer self.done.store(true, .release);
        self.exchange() catch |err| {
            self.err = err;
        };
    }

    fn exchange(self: *TestTlsClient) !void {
        const io = std.testing.io;
        const gpa = std.heap.c_allocator;
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", self.port);
        const stream = try address.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var in: [tls.input_buffer_len]u8 = undefined;
        var out: [tls.output_buffer_len]u8 = undefined;
        var stream_reader = stream.reader(io, &in);
        var stream_writer = stream.writer(io, &out);
        var root_ca = try tls.TrustStore.init();
        defer root_ca.deinit();
        try root_ca.addPem(gpa, test_ca);
        var conn = try tls.client(&stream_reader.interface, &stream_writer.interface, .{
            .io = io,
            .gpa = gpa,
            .host = "localhost",
            .root_ca = &root_ca,
            // An EOF without close_notify fails the read.
            .strict_close_notify = true,
        });
        defer conn.deinit();
        var read_buffer: [tls.input_buffer_len]u8 = undefined;
        var write_buffer: [1024]u8 = undefined;
        var reader = conn.reader(&read_buffer);
        var writer = conn.writer(&write_buffer);
        if (self.two) {
            try writer.interface.writeAll("GET /first HTTP/1.1\r\nHost: localhost\r\n\r\n");
            try writer.interface.flush();
            var first: [test_no_content.len]u8 = undefined;
            try reader.interface.readSliceAll(&first);
            self.waiting.store(true, .release);
            while (!self.go.load(.acquire)) sleepMs(5);
        }
        try writer.interface.writeAll("GET /x HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
        try writer.interface.flush();
        self.reply_len = try reader.interface.readSliceShort(&self.reply);
    }
};

test "tls: a request over TLS reaches the ready list and the response goes back encrypted" {
    const pem = testPem(test_chain, test_key);
    var failure: BindFailure = undefined;
    const srv = relic_server_bind(null, "127.0.0.1", 0, &test_options, &pem, &failure) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    var client: TestTlsClient = .{ .port = relic_server_port(srv) };
    const thread = try std.Thread.spawn(.{}, TestTlsClient.run, .{&client});
    defer thread.join();

    var out: [4]*ExchangeView = undefined;
    var n: u32 = 0;
    var rounds: usize = 0;
    while (n == 0 and !client.done.load(.acquire) and rounds < 500) : (rounds += 1) {
        n = relic_reactor_tick(r, 10_000, &out, out.len).count;
    }
    try std.testing.expectEqual(1, n);
    const v = out[0];
    try std.testing.expectEqualStrings("/x", v.head[v.target_off .. v.target_off + v.target_len]);

    const head = "HTTP/1.1 204 No Content\r\nconnection: close\r\ncontent-length: 0\r\n\r\n";
    const buf = relic_alloc(head.len).?;
    @memcpy(buf[0..head.len], head);
    relic_respond(v, buf, head.len, head.len, null, 0, true);
    rounds = 0;
    while (!client.done.load(.acquire) and rounds < 500) : (rounds += 1) {
        _ = relic_reactor_tick(r, 10_000, &out, out.len);
    }
    if (client.err) |err| return err;
    try std.testing.expectEqualStrings(head, client.reply[0..client.reply_len]);
}

test "rest: a TLS connection gives its buffers back and takes them for the next request" {
    const pem = testPem(test_chain, test_key);
    var failure: BindFailure = undefined;
    const srv = relic_server_bind(null, "127.0.0.1", 0, &test_options, &pem, &failure) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    var client: TestTlsClient = .{ .port = relic_server_port(srv), .two = true };
    const thread = try std.Thread.spawn(.{}, TestTlsClient.run, .{&client});
    defer thread.join();
    // The client leaves its wait on any way out.
    defer client.go.store(true, .release);

    var out: [4]*ExchangeView = undefined;
    var n: u32 = 0;
    var rounds: usize = 0;
    while (n == 0 and !client.done.load(.acquire) and rounds < 500) : (rounds += 1) {
        n = relic_reactor_tick(r, 10_000, &out, out.len).count;
    }
    try std.testing.expectEqual(1, n);
    testRespondNoContent(out[0]);
    rounds = 0;
    while (!client.waiting.load(.acquire) and !client.done.load(.acquire) and rounds < 500) : (rounds += 1) {
        _ = relic_reactor_tick(r, 10_000, &out, out.len);
    }
    try std.testing.expect(client.waiting.load(.acquire));

    try testRest(r);
    try std.testing.expectEqual(1, r.spare_buffers_count);

    client.go.store(true, .release);
    n = 0;
    rounds = 0;
    while (n == 0 and !client.done.load(.acquire) and rounds < 500) : (rounds += 1) {
        n = relic_reactor_tick(r, 10_000, &out, out.len).count;
    }
    try std.testing.expectEqual(1, n);
    const v = out[0];
    try std.testing.expectEqualStrings("/x", v.head[v.target_off .. v.target_off + v.target_len]);

    const head = "HTTP/1.1 204 No Content\r\nconnection: close\r\ncontent-length: 0\r\n\r\n";
    const buf = relic_alloc(head.len).?;
    @memcpy(buf[0..head.len], head);
    relic_respond(v, buf, head.len, head.len, null, 0, true);
    rounds = 0;
    while (!client.done.load(.acquire) and rounds < 500) : (rounds += 1) {
        _ = relic_reactor_tick(r, 10_000, &out, out.len);
    }
    if (client.err) |err| return err;
    try std.testing.expectEqualStrings(head, client.reply[0..client.reply_len]);
}

test "tls: a stopped reactor sheds a connection that has not sent its first byte" {
    const pem = testPem(test_chain, test_key);
    var failure: BindFailure = undefined;
    const srv = relic_server_bind(null, "127.0.0.1", 0, &test_options, &pem, &failure) orelse return error.BindFailed;
    try checkStopShedsIdle(srv);
}

/// A corpus entry for std.testing.Smith.slice, a little-endian length
/// then the bytes.
fn corpus(comptime request: []const u8) []const u8 {
    return std.mem.toBytes(std.mem.nativeToLittle(u32, request.len)) ++ request;
}

/// The id of `name` by a plain scan of the table, matched ASCII
/// case-insensitively, or -1. The fuzz oracle for name_lookup.
fn referenceNameId(name: []const u8) i32 {
    for (header_names.names, 0..) |known, id| {
        if (std.ascii.eqlIgnoreCase(name, known)) return @intCast(id);
    }
    return -1;
}

/// Splits the whole head `bytes` and parses it, as serveRequests does
/// for a head it received.
fn parseWholeHead(bytes: []const u8, head_copy: []u8, slots: []HeaderSlot) ParseHeadError!ParsedHead {
    var lines: [max_headers + 2]Line = undefined;
    const count = try scanHead(bytes, &lines);
    return parseHead(bytes, lines[0..count], head_copy, slots);
}

/// One connection's worth of bytes through parseHead, as handleConnInner
/// runs it, with no socket and no Dart. It claims no panic, and that
/// every offset handed to Dart stays inside the head copy.
fn checkRequestBytes(bytes: []const u8) !void {
    var in: std.Io.Reader = .fixed(bytes);
    var sink: std.Io.Writer.Discarding = .init(&.{});
    var body: BodyReader = .none;
    var head_copy: [max_head]u8 = undefined;
    var slots: [max_headers]HeaderSlot = undefined;
    var tbuf: [1024]u8 = undefined;
    var lines: [max_headers + 2]Line = undefined;
    while (true) {
        var scan: HeadScan = .{ .lines = &lines };
        const head = receiveHead(&in, &scan) catch return;
        const reference = Head.parse(head);
        const index = parseHead(head, lines[0..scan.count], &head_copy, &slots) catch return;
        // Stricter than std.http's parser and never looser, and the same
        // reading of whatever both accept, except Connection. std reads
        // each line's value as one token, the last line winning, and keeps
        // an HTTP/1.0 connection alive on any token but close.
        var expected = try reference;
        var close_option = false;
        var keep_alive_option = false;
        var transfer_encoded = false;
        for (slots[0..index.count]) |slot| {
            const colon = std.mem.findScalarPos(u8, head, slot.name_off, ':').?;
            try std.testing.expect(colon < slot.value_off);
            try std.testing.expect(slot.value_off + slot.value_len <= head.len);
            try std.testing.expectEqual(referenceNameId(head[slot.name_off..colon]), slot.name_id);
            const value = head[slot.value_off..][0..slot.value_len];
            if (slot.name_id == header_names.connection) {
                close_option = close_option or connectionHas(value, "close");
                keep_alive_option = keep_alive_option or connectionHas(value, "keep-alive");
            }
            transfer_encoded = transfer_encoded or slot.name_id == header_names.transfer_encoding;
        }
        expected.keep_alive = !close_option and
            (expected.version == .@"HTTP/1.1" or (keep_alive_option and !transfer_encoded));
        try std.testing.expectEqualDeep(expected, index.head);
        var req_head = index.head;
        try std.testing.expect(index.host_slot < @as(i32, @intCast(index.count)));
        try std.testing.expect(off(head, req_head.target) + req_head.target.len <= head.len);
        if (req_head.transfer_encoding == .chunked or req_head.content_length != null) {
            const br = body.open(&req_head, &in, &sink.writer, &tbuf) catch return;
            _ = br.discardRemaining() catch return;
        }
    }
}

fn fuzzRequestPath(_: void, smith: *std.testing.Smith) !void {
    var input: [2 * max_head]u8 = undefined;
    try checkRequestBytes(input[0..smith.slice(&input)]);
}

const request_corpus = [_][]const u8{
    corpus("GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
    corpus("GET /a?b=c HTTP/1.0\r\nHost: x\r\nConnection: keep-alive\r\n\r\nGET / HTTP/1.0\r\n\r\n"),
    corpus("GET / HTTP/1.0\r\nConnection: keep-alive, close\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\nConnection: TE\r\n\r\n"),
    corpus("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhelloGET / HTTP/1.1\r\n\r\n"),
    corpus("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"),
    corpus("POST / HTTP/1.0\r\nConnection: keep-alive\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\nGET / HTTP/1.0\r\n\r\n"),
    corpus("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\nX-Trailer: 1\r\n\r\n"),
    corpus("PUT / HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 2\r\n\r\nok"),
    corpus("DELETE / HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\n\r\nabc"),
    corpus("GET / HTTP/1.1\r\nA:1\r\nB: 2\r\nC:  3  \r\nD\r\n\r\n"),
    corpus("GET / HTTP/1.1\r\nContent-Length: -1\r\n\r\n"),
    corpus("GET / HTTP/1.1\r\nContent-Length: 99999999999999999999\r\n\r\n"),
    corpus("GET / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n"),
    corpus("\r\n\r\nGET / HTTP/1.1\r\n\r\n"),
    corpus("GET / HTTP/1.1\n\n"),
    corpus("GET / HTTP/1.1\r\nA : 1\r\nB: a\x00b\r\nC: a\rb\r\nD: a\tb\r\n\r\n"),
};

test "head: a field name is a token and nothing else" {
    try std.testing.expect(isToken("Content-Type"));
    try std.testing.expect(isToken("x_y.z~1"));
    try std.testing.expect(!isToken(""));
    try std.testing.expect(!isToken("X-T "));
    try std.testing.expect(!isToken("X\tT"));
    try std.testing.expect(!isToken("X(T)"));
    try std.testing.expect(!isToken("X\x80"));
}

test "head: a field value refuses control characters but a tab" {
    try std.testing.expect(!hasControl(""));
    try std.testing.expect(!hasControl(" a\tb caf\xe9 "));
    try std.testing.expect(hasControl("a\x00b"));
    try std.testing.expect(hasControl("a\rb"));
    try std.testing.expect(hasControl("a\x7fb"));
    // Past the first vector chunk, in the chunk and in the tail.
    try std.testing.expect(!hasControl("0123456789abcdef0123456789abcdef\tend"));
    try std.testing.expect(hasControl("0123456789abcdef01234567\x0189abcdef"));
    try std.testing.expect(hasControl("0123456789abcdef0123456789abcdef\x1f"));
}

test "head: Content-Length is decimal digits and nothing else" {
    try std.testing.expectEqual(@as(?u64, 0), parseContentLength("0"));
    try std.testing.expectEqual(@as(?u64, 1234567890), parseContentLength("1234567890"));
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(u64)), parseContentLength("18446744073709551615"));
    try std.testing.expectEqual(@as(?u64, null), parseContentLength(""));
    try std.testing.expectEqual(@as(?u64, null), parseContentLength("+10"));
    try std.testing.expectEqual(@as(?u64, null), parseContentLength("-1"));
    try std.testing.expectEqual(@as(?u64, null), parseContentLength("1_0"));
    try std.testing.expectEqual(@as(?u64, null), parseContentLength("10 "));
    try std.testing.expectEqual(@as(?u64, null), parseContentLength("0x10"));
    try std.testing.expectEqual(@as(?u64, null), parseContentLength("18446744073709551616"));
}

test "head: a request target is visible ASCII and nothing else" {
    try std.testing.expect(isTarget("/"));
    try std.testing.expect(isTarget("/a/b?c=d%20e#"));
    try std.testing.expect(isTarget("http://h:80/p"));
    try std.testing.expect(isTarget("*"));
    try std.testing.expect(!isTarget(""));
    try std.testing.expect(!isTarget("/a b"));
    try std.testing.expect(!isTarget("/a\tb"));
    try std.testing.expect(!isTarget("/a\x00b"));
    try std.testing.expect(!isTarget("/a\x7f"));
    try std.testing.expect(!isTarget("/caf\xc3\xa9"));
    // Past the first vector chunk, in the chunk and in the tail.
    try std.testing.expect(isTarget("/0123456789abcdef0123456789abcdef/end"));
    try std.testing.expect(!isTarget("/0123456789abcdef0123456 89abcdef"));
    try std.testing.expect(!isTarget("/0123456789abcdef0123456789abcdef\x80"));
}

test {
    _ = name_lookup;
}

test "head: scanHead splits lines at CR LF and takes HTAB, nothing else below space" {
    var lines: [8]Line = undefined;
    try std.testing.expectEqual(@as(usize, 4), try scanHead("GET / HTTP/1.1\r\nHost: a\r\nX: b\tc:d\r\n\r\n", &lines));
    try std.testing.expectEqual(Line{ .start = 0, .colon = Line.no_colon, .end = 14 }, lines[0]);
    try std.testing.expectEqual(Line{ .start = 16, .colon = 20, .end = 23 }, lines[1]);
    try std.testing.expectEqual(Line{ .start = 25, .colon = 26, .end = 33 }, lines[2]);
    try std.testing.expectEqual(Line{ .start = 35, .colon = Line.no_colon, .end = 35 }, lines[3]);
    try std.testing.expectEqual(@as(usize, 0), try scanHead("", &lines));
    try std.testing.expectError(error.MalformedHead, scanHead("GET / HTTP/1.1\nHost: a\r\n\r\n", &lines));
    try std.testing.expectError(error.MalformedHead, scanHead("GET / HTTP/1.1\r\nHost: a\rb\r\n\r\n", &lines));
    try std.testing.expectError(error.MalformedHead, scanHead("GET / HTTP/1.1\r\nHost: a\x7f\r\n\r\n", &lines));
    try std.testing.expectError(error.MalformedHead, scanHead("GET / HTTP/1.1\r\nHost: a\x00\r\n\r\n", &lines));
    try std.testing.expectError(error.MalformedHead, scanHead("0123456789abcde\r\n0123456789abcd\x01\r\n", &lines));
    // A CR LF pair across a sixteen byte boundary.
    try std.testing.expectEqual(@as(usize, 2), try scanHead("0123456789abcde\r\n0123456789abcde\r\n", &lines));
    try std.testing.expectError(error.MalformedHead, scanHead("0123456789abcde\r\r\n", &lines));
    try std.testing.expectError(error.MalformedHead, scanHead("a\r", &lines));
    var two: [2]Line = undefined;
    try std.testing.expectError(error.TooManyHeaders, scanHead("a\r\nb\r\nc\r\n", &two));
}

test "head: scanHead skips blocks without a byte to look at but keeps their colons and a CR before them" {
    var lines: [8]Line = undefined;
    const head = "GET / HTTP/1.1\r\n" ++ "X-Long-Name-Abc:" ++ " v:w:x:y:z:abcde" ++ "\r\n\r\n";
    try std.testing.expectEqual(@as(usize, 3), try scanHead(head, &lines));
    try std.testing.expectEqual(Line{ .start = 16, .colon = 31, .end = 48 }, lines[1]);
    try std.testing.expectError(error.MalformedHead, scanHead("0123456789abcde\r0123456789abcdef\n", &lines));
}

test "head: HeadScan ends the head at its empty line and leaves what follows unread" {
    var lines: [8]Line = undefined;
    // The head ends inside a sixteen byte block, and a body byte no head
    // may hold follows in that block.
    const del: [20]u8 = @splat(0x7f);
    const bytes = "GET / HTTP/1.1\r\nHost: abc\r\n\r\n\x00\x01\n\r" ++ del;
    var scan: HeadScan = .{ .lines = &lines };
    try std.testing.expectEqual(@as(?usize, 29), try scan.feed(bytes));
    try std.testing.expectEqual(@as(usize, 3), scan.count);
}

test "head: HeadScan fed a byte at a time splits as it does fed at once" {
    const bytes = "GET /a/long/enough/path HTTP/1.1\r\nHost: example.com\r\nAccept: */*\r\nX-A: 1\r\n\r\n";
    var whole: [8]Line = undefined;
    var whole_scan: HeadScan = .{ .lines = &whole };
    const len = (try whole_scan.feed(bytes)).?;
    var parts: [8]Line = undefined;
    var part_scan: HeadScan = .{ .lines = &parts };
    var n: usize = 0;
    const end = while (n < bytes.len) {
        n += 1;
        if (try part_scan.feed(bytes[0..n])) |found| break found;
    } else null;
    try std.testing.expectEqual(@as(?usize, len), end);
    try std.testing.expectEqualSlices(Line, whole[0..whole_scan.count], parts[0..part_scan.count]);
}

/// The body `bytes` frames as `head` declares it, read to the end, and
/// what the stream holds after it.
fn readTestBody(head: Head, bytes: []const u8, out: *std.Io.Writer) ![]const u8 {
    var in: std.Io.Reader = .fixed(bytes);
    var head_copy = head;
    var body: BodyReader = .none;
    var buffer: [64]u8 = undefined;
    const br = try body.open(&head_copy, &in, out, &buffer);
    var got: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer got.deinit();
    _ = try br.streamRemaining(&got.writer);
    try std.testing.expectEqualStrings("hello, world", got.written());
    return in.buffered();
}

fn testHead(transfer_encoding: std.http.TransferEncoding, content_length: ?u64, expect: ?[]const u8) Head {
    var head: Head = undefined;
    head.transfer_encoding = transfer_encoding;
    head.content_length = content_length;
    head.expect = expect;
    return head;
}

test "body: a chunked body reads its chunks, skips extensions and the trailer, and stops there" {
    var sink: std.Io.Writer.Discarding = .init(&.{});
    const rest = try readTestBody(testHead(.chunked, null, null), "5;a=b\r\nhello\r\n7\r\n, world\r\n0\r\nX-T: 1\r\n\r\nGET /", &sink.writer);
    try std.testing.expectEqualStrings("GET /", rest);
}

test "body: a Content-Length body reads that many bytes and leaves the rest" {
    var sink: std.Io.Writer.Discarding = .init(&.{});
    const rest = try readTestBody(testHead(.none, 12, null), "hello, worldGET /", &sink.writer);
    try std.testing.expectEqualStrings("GET /", rest);
}

test "body: a chunked body that breaks its framing or ends early is ReadFailed" {
    const cases = [_][]const u8{
        "5\r\nhelloX\r\n0\r\n\r\n",
        "5\r\nhel",
        "zz\r\nhello\r\n",
        "5\r\nhello\r\n0\r\nX-T: 1\n\r\n",
    };
    for (cases) |bytes| {
        var in: std.Io.Reader = .fixed(bytes);
        var sink: std.Io.Writer.Discarding = .init(&.{});
        var head = testHead(.chunked, null, null);
        var body: BodyReader = .none;
        var buffer: [64]u8 = undefined;
        const br = try body.open(&head, &in, &sink.writer, &buffer);
        try std.testing.expectError(error.ReadFailed, br.discardRemaining());
    }
}

test "body: Expect 100-continue gets the interim answer, any other Expect fails" {
    var out: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&out);
    _ = try readTestBody(testHead(.none, 12, "100-continue"), "hello, world", &writer);
    try std.testing.expectEqualStrings("HTTP/1.1 100 Continue\r\n\r\n", writer.buffered());
    var in: std.Io.Reader = .fixed("hello, world");
    var head = testHead(.none, 12, "something-else");
    var body: BodyReader = .none;
    var buffer: [64]u8 = undefined;
    try std.testing.expectError(error.HttpExpectationFailed, body.open(&head, &in, &writer, &buffer));
}

test "head: receiveHead takes one head and leaves the next request in the buffer" {
    var in: std.Io.Reader = .fixed("GET /a HTTP/1.1\r\nHost: a\r\n\r\nGET /b HTTP/1.1\r\nHost: a\r\n\r\n");
    var lines: [8]Line = undefined;
    var first: HeadScan = .{ .lines = &lines };
    try std.testing.expectEqualStrings("GET /a HTTP/1.1\r\nHost: a\r\n\r\n", try receiveHead(&in, &first));
    var second: HeadScan = .{ .lines = &lines };
    try std.testing.expectEqualStrings("GET /b HTTP/1.1\r\nHost: a\r\n\r\n", try receiveHead(&in, &second));
    var third: HeadScan = .{ .lines = &lines };
    try std.testing.expectError(error.HttpConnectionClosing, receiveHead(&in, &third));
}

test "head: lookupName knows a name in any case and tells a token from a stranger" {
    const name = struct {
        fn of(text: []const u8) ?i32 {
            return lookupName(text, 0, text.len);
        }
    }.of;
    try std.testing.expectEqual(@as(?i32, header_names.host), name("Host"));
    try std.testing.expectEqual(@as(?i32, header_names.host), name("HOST"));
    try std.testing.expectEqual(@as(?i32, header_names.host), lookupName("Host: example.com\r\n", 0, 4));
    try std.testing.expectEqual(@as(?i32, header_names.content_security_policy_report_only), name("Content-Security-Policy-Report-Only"));
    try std.testing.expectEqual(@as(?i32, header_names.cookie), lookupName("x\r\nCookie: a=b\r\n", 3, 6));
    try std.testing.expectEqual(@as(?i32, -1), name("X-Custom_1"));
    try std.testing.expectEqual(@as(?i32, -1), name("Hosts"));
    try std.testing.expectEqual(@as(?i32, null), name(""));
    try std.testing.expectEqual(@as(?i32, null), name("Bad Name"));
    try std.testing.expectEqual(@as(?i32, null), name("Host\x80"));
    var long: [70]u8 = @splat('x');
    try std.testing.expectEqual(@as(?i32, -1), name(&long));
    long[65] = '(';
    try std.testing.expectEqual(@as(?i32, null), name(long[0..66]));
}

test "head: HTTP/1.1 needs one Host and HTTP/1.0 may have none" {
    var head_copy: [max_head]u8 = undefined;
    var slots: [max_headers]HeaderSlot = undefined;
    const one = try parseWholeHead("GET / HTTP/1.1\r\nHost: a\r\n\r\n", &head_copy, &slots);
    try std.testing.expectEqual(@as(i32, 0), one.host_slot);
    const none10 = try parseWholeHead("GET / HTTP/1.0\r\n\r\n", &head_copy, &slots);
    try std.testing.expectEqual(@as(i32, -1), none10.host_slot);
    try std.testing.expectError(error.MalformedHead, parseWholeHead("GET / HTTP/1.1\r\n\r\n", &head_copy, &slots));
    try std.testing.expectError(error.MalformedHead, parseWholeHead("GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n", &head_copy, &slots));
    try std.testing.expectError(error.MalformedHead, parseWholeHead("GET / HTTP/1.0\r\nHost: a\r\nhost: a\r\n\r\n", &head_copy, &slots));
}

test "head: a second Content-Type is malformed" {
    var head_copy: [max_head]u8 = undefined;
    var slots: [max_headers]HeaderSlot = undefined;
    const one = try parseWholeHead("POST / HTTP/1.1\r\nHost: a\r\nContent-Type: text/plain\r\n\r\n", &head_copy, &slots);
    try std.testing.expectEqualStrings("text/plain", one.head.content_type.?);
    try std.testing.expectError(error.MalformedHead, parseWholeHead("POST / HTTP/1.1\r\nHost: a\r\nContent-Type: text/plain\r\nContent-Type: application/json\r\n\r\n", &head_copy, &slots));
    try std.testing.expectError(error.MalformedHead, parseWholeHead("POST / HTTP/1.1\r\nHost: a\r\nContent-Type: text/plain\r\ncontent-type: text/plain\r\n\r\n", &head_copy, &slots));
}

test "head: the Connection tokens decide keep-alive by version" {
    var head_copy: [max_head]u8 = undefined;
    var slots: [max_headers]HeaderSlot = undefined;
    const list = try parseWholeHead("GET / HTTP/1.1\r\nHost: x\r\nConnection: TE, close\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(!list.head.keep_alive);
    const first = try parseWholeHead("GET / HTTP/1.1\r\nHost: x\r\nConnection: Close ,TE\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(!first.head.keep_alive);
    const other = try parseWholeHead("GET / HTTP/1.1\r\nHost: x\r\nConnection: TE, closer\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(other.head.keep_alive);
    const alive = try parseWholeHead("GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(alive.head.keep_alive);
    const listed = try parseWholeHead("GET / HTTP/1.0\r\nConnection: TE, Keep-Alive\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(listed.head.keep_alive);
    const te = try parseWholeHead("GET / HTTP/1.0\r\nConnection: TE\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(!te.head.keep_alive);
    const none = try parseWholeHead("GET / HTTP/1.0\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(!none.head.keep_alive);
}

test "head: every Connection line counts, and close wins over keep-alive" {
    var head_copy: [max_head]u8 = undefined;
    var slots: [max_headers]HeaderSlot = undefined;
    const both = try parseWholeHead("GET / HTTP/1.0\r\nConnection: keep-alive, close\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(!both.head.keep_alive);
    const earlier = try parseWholeHead("GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\nConnection: TE\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(!earlier.head.keep_alive);
    const split = try parseWholeHead("GET / HTTP/1.0\r\nConnection: keep-alive\r\nConnection: TE\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(split.head.keep_alive);
}

test "head: an HTTP/1.0 request with Transfer-Encoding does not keep its connection" {
    var head_copy: [max_head]u8 = undefined;
    var slots: [max_headers]HeaderSlot = undefined;
    const old = try parseWholeHead("POST / HTTP/1.0\r\nConnection: keep-alive\r\nTransfer-Encoding: chunked\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(!old.head.keep_alive);
    const new = try parseWholeHead("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(new.head.keep_alive);
}

test "head: Transfer-Encoding beside Content-Length is refused" {
    var head_copy: [max_head]u8 = undefined;
    var slots: [max_headers]HeaderSlot = undefined;
    const chunked = try parseWholeHead("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n", &head_copy, &slots);
    try std.testing.expectEqual(.chunked, chunked.head.transfer_encoding);
    try std.testing.expectError(error.MalformedHead, parseWholeHead("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n", &head_copy, &slots));
    try std.testing.expectError(error.MalformedHead, parseWholeHead("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n", &head_copy, &slots));
    try std.testing.expectError(error.MalformedHead, parseWholeHead("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nTransfer-Encoding: gzip\r\n\r\n", &head_copy, &slots));
}

test "fuzz: the request parse path panics on nothing and indexes within the head" {
    try std.testing.fuzz({}, fuzzRequestPath, .{ .corpus = &request_corpus });
}

/// Pieces a mutation splices in, so the sweep reaches past the byte
/// flips into the framing and the field grammar.
const request_tokens = [_][]const u8{
    "\r\n",                "\n",      " ",                    "\t",             ":",
    "0",                   "9",       "-",                    "\r\n\r\n",       "Content-Length: ",
    "Transfer-Encoding: ", "chunked", "Expect: 100-continue", "HTTP/1.1",       "HTTP/1.0",
    "GET ",                "POST ",   "0\r\n\r\n",            "5\r\nhello\r\n", "ffffffffffffffff\r\n",
};

// Zig 0.17.1 does not link the tests in fuzz mode on macOS, so the suite
// carries its own sweep, seeded mutations of the corpus with no coverage
// guidance. `zig build test --fuzz` takes over once the toolchain builds.
test "fuzz: a seeded mutation sweep over the request corpus" {
    var prng = std.Random.DefaultPrng.init(0x7e11c);
    const random = prng.random();
    var buf: [2 * max_head]u8 = undefined;
    var round: usize = 0;
    while (round < 20_000) : (round += 1) {
        const seed = request_corpus[random.uintLessThan(usize, request_corpus.len)][4..];
        var len = seed.len;
        @memcpy(buf[0..len], seed);
        const mutations = 1 + random.uintLessThan(usize, 8);
        var m: usize = 0;
        while (m < mutations) : (m += 1) {
            switch (random.uintLessThan(u8, 4)) {
                0 => if (len > 0) {
                    buf[random.uintLessThan(usize, len)] = random.int(u8);
                },
                1 => if (len > 0) {
                    const at = random.uintLessThan(usize, len);
                    std.mem.copyForwards(u8, buf[at .. len - 1], buf[at + 1 .. len]);
                    len -= 1;
                },
                2 => {
                    const token = request_tokens[random.uintLessThan(usize, request_tokens.len)];
                    if (len + token.len > buf.len) continue;
                    const at = random.uintAtMost(usize, len);
                    std.mem.copyBackwards(u8, buf[at + token.len .. len + token.len], buf[at..len]);
                    @memcpy(buf[at .. at + token.len], token);
                    len += token.len;
                },
                else => if (len > 0) {
                    const at = random.uintLessThan(usize, len);
                    const span = @min(random.uintLessThan(usize, 64) + 1, len - at);
                    if (len + span > buf.len) continue;
                    std.mem.copyBackwards(u8, buf[at + span .. len + span], buf[at..len]);
                    len += span;
                },
            }
        }
        try checkRequestBytes(buf[0..len]);
    }
}

test "ws: a frame head is read as a server reads a client's" {
    var in: std.Io.Reader = .fixed(&.{ 0x81, 0x83, 1, 2, 3, 4, 'a', 'b', 'c' });
    const head = (try readFrameHead(&in, false, 1 << 20, false)).head;
    try std.testing.expect(head.fin);
    try std.testing.expectEqual(WsOpcode.text, head.opcode);
    try std.testing.expectEqual(@as(u64, 3), head.len);
    try std.testing.expectEqual([4]u8{ 1, 2, 3, 4 }, head.mask);
    // The payload is left for the caller.
    try std.testing.expectEqual(@as(usize, 3), in.bufferedLen());

    var two: std.Io.Reader = .fixed(&.{ 0x82, 0xfe, 0x01, 0x00, 0, 0, 0, 0 });
    try std.testing.expectEqual(@as(u64, 256), (try readFrameHead(&two, false, 1 << 20, false)).head.len);
    var eight: std.Io.Reader = .fixed(&.{ 0x82, 0xff, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0 });
    try std.testing.expectEqual(@as(u64, 1 << 16), (try readFrameHead(&eight, false, 1 << 20, false)).head.len);

    // What may continue a message, and what may interrupt one.
    var cont: std.Io.Reader = .fixed(&.{ 0x80, 0x80, 0, 0, 0, 0 });
    try std.testing.expectEqual(WsOpcode.continuation, (try readFrameHead(&cont, true, 1 << 20, false)).head.opcode);
    var ping: std.Io.Reader = .fixed(&.{ 0x89, 0x80, 0, 0, 0, 0 });
    try std.testing.expectEqual(WsOpcode.ping, (try readFrameHead(&ping, true, 1 << 20, false)).head.opcode);
}

test "ws: a frame the peer may not send is refused with its close code" {
    const Case = struct { bytes: []const u8, in_message: bool = false, max: u64 = 1 << 20, code: u16 };
    const cases = [_]Case{
        .{ .bytes = &.{ 0x81, 0x01, 'a' }, .code = 1002 }, // unmasked
        .{ .bytes = &.{ 0xc1, 0x80, 0, 0, 0, 0 }, .code = 1002 }, // RSV1
        .{ .bytes = &.{ 0x83, 0x80, 0, 0, 0, 0 }, .code = 1002 }, // opcode 3
        .{ .bytes = &.{ 0x09, 0x80, 0, 0, 0, 0 }, .code = 1002 }, // a fragmented ping
        .{ .bytes = &.{ 0x89, 0xfe, 0, 126, 0, 0, 0, 0 }, .code = 1002 }, // a ping of 126 bytes
        .{ .bytes = &.{ 0x80, 0x80, 0, 0, 0, 0 }, .code = 1002 }, // a continuation outside a message
        .{ .bytes = &.{ 0x81, 0x80, 0, 0, 0, 0 }, .in_message = true, .code = 1002 }, // text inside one
        .{ .bytes = &.{ 0x82, 0xff, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, .code = 1002 }, // a 64-bit length with its top bit
        .{ .bytes = &.{ 0x82, 0xfe, 0x10, 0x00, 0, 0, 0, 0 }, .max = 4095, .code = 1009 }, // 4096 over a limit of 4095
    };
    for (cases) |case| {
        var in: std.Io.Reader = .fixed(case.bytes);
        const result = try readFrameHead(&in, case.in_message, case.max, false);
        try std.testing.expectEqual(case.code, result.violation.code);
    }
}

test "ws: unmask reaches past the vector blocks into the tail" {
    var data: [37]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @intCast(i);
    const mask = [4]u8{ 0xa5, 0x5a, 0x0f, 0xf0 };
    unmask(&data, mask);
    for (data, 0..) |b, i| try std.testing.expectEqual(@as(u8, @intCast(i)) ^ mask[i & 3], b);
}

test "ws: a server frame reads back through the client parser" {
    const sizes = [_]usize{ 0, 125, 126, 65535, 65536 };
    for (sizes) |size| {
        const payload = try std.testing.allocator.alloc(u8, size);
        defer std.testing.allocator.free(payload);
        @memset(payload, 'x');
        const buf = try std.testing.allocator.alloc(u8, size + 10);
        defer std.testing.allocator.free(buf);
        var out: std.Io.Writer = .fixed(buf);
        try writeFrame(&out, .binary, payload, false);
        const written = out.buffered();
        const head_len = written.len - size;
        try std.testing.expectEqual(@as(usize, if (size < 126) 2 else if (size <= 0xffff) 4 else 10), head_len);

        // A client's copy of it: the mask bit set and a zero mask, which
        // changes no payload byte.
        const masked = try std.testing.allocator.alloc(u8, written.len + 4);
        defer std.testing.allocator.free(masked);
        @memcpy(masked[0..head_len], written[0..head_len]);
        masked[1] |= 0x80;
        @memset(masked[head_len .. head_len + 4], 0);
        @memcpy(masked[head_len + 4 ..], written[head_len..]);
        var in: std.Io.Reader = .fixed(masked);
        const head = (try readFrameHead(&in, false, 1 << 20, false)).head;
        try std.testing.expectEqual(WsOpcode.binary, head.opcode);
        try std.testing.expectEqual(@as(u64, size), head.len);
        try std.testing.expectEqual(size, in.bufferedLen());
    }
}

test "ws: RSV1 is for the first data frame of a compressed message" {
    var first: std.Io.Reader = .fixed(&.{ 0xc1, 0x80, 0, 0, 0, 0 });
    try std.testing.expect((try readFrameHead(&first, false, 1 << 20, true)).head.rsv1);
    var plain: std.Io.Reader = .fixed(&.{ 0x81, 0x80, 0, 0, 0, 0 });
    try std.testing.expect(!(try readFrameHead(&plain, false, 1 << 20, true)).head.rsv1);

    const refused = [_][]const u8{
        &.{ 0xc1, 0x80, 0, 0, 0, 0 }, // not agreed
        &.{ 0x40, 0x80, 0, 0, 0, 0 }, // on a continuation
        &.{ 0xc9, 0x80, 0, 0, 0, 0 }, // on a ping
    };
    for (refused, 0..) |bytes, i| {
        var in: std.Io.Reader = .fixed(bytes);
        const result = try readFrameHead(&in, i == 1, 1 << 20, i != 0);
        try std.testing.expectEqual(@as(u16, 1002), result.violation.code);
    }
}

test "ws: a message deflates, loses its tail, and inflates back" {
    const gpa = std.testing.allocator;
    const terms: WsDeflate = .{ .enabled = true, .server_window_bits = 12, .client_window_bits = 12 };
    var deflater: Deflater = undefined;
    try deflater.init(terms);
    defer deflater.deinit();
    var inflater: Inflater = undefined;
    try inflater.init(terms);
    defer inflater.deinit();
    var packed_: std.ArrayListUnmanaged(u8) = .empty;
    defer packed_.deinit(gpa);
    var back: std.ArrayListUnmanaged(u8) = .empty;
    defer back.deinit(gpa);

    const text = "tick tock tick tock tick tock tick tock tick tock tick tock";
    // Twice over, so the second message leans on the window of the first.
    for (0..2) |_| {
        try deflater.compress(gpa, text, &packed_);
        try std.testing.expect(packed_.items.len < text.len);
        try std.testing.expect(!std.mem.endsWith(u8, packed_.items, &deflate_tail));
        try packed_.appendSlice(gpa, &deflate_tail);
        try inflater.decompress(gpa, packed_.items, &back, 1 << 20);
        try std.testing.expectEqualStrings(text, back.items);
    }

    // The cap is on the inflated size.
    try deflater.compress(gpa, text, &packed_);
    try packed_.appendSlice(gpa, &deflate_tail);
    try std.testing.expectError(error.TooBig, inflater.decompress(gpa, packed_.items, &back, 10));

    // Bytes that are no deflate stream.
    inflater.reset();
    try std.testing.expectError(error.Corrupt, inflater.decompress(gpa, &.{ 0xff, 0xff, 0xff, 0xff, 0, 0, 0xff, 0xff }, &back, 1 << 20));
}

test "ws: the close codes a peer may send" {
    for ([_]u16{ 1000, 1001, 1003, 1007, 1011, 1014, 3000, 4999 }) |code| try std.testing.expect(isValidCloseCode(code));
    for ([_]u16{ 0, 999, 1004, 1005, 1006, 1015, 1016, 2999, 5000 }) |code| try std.testing.expect(!isValidCloseCode(code));
}
