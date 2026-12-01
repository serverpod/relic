//! The structs relic_native shares with Dart over the C ABI, mirrored
//! in lib/src/bindings.dart, and what fills them.

const std = @import("std");
const zio = @import("zio");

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
    /// Not a PKCS#8, SEC 1 or PKCS#1 key of a kind the core's TLS library
    /// signs with, or one encrypted in a form pem_key.zig does not read.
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

/// The small values of an exchange in one word, the first of
/// ExchangeView. NativeExchange in lib/src/native_adapter.dart takes it
/// with one load and reads the same bits.
pub const ExchangeBits = packed struct(u64) {
    method: u8, // see dartMethod
    version: u8, // 0 = HTTP/1.0, 1 = HTTP/1.1
    remote_port: u16,
    local_port: u16,
    keep_alive: bool,
    /// The body was not read inline. Dart pulls it with relic_read_chunk.
    body_streamed: bool,
    /// Left clear. Dart keeps two flags of its own here, in its copy of
    /// the word.
    dart: u2 = 0,
    /// `remote_addr` holds the 16 bytes of an IPv6 address, not the 4 of
    /// an IPv4 one.
    remote_v6: bool,
    _: u11 = 0,
};

// The bit constants of NativeExchange are these offsets. A field moved
// here moves there too.
comptime {
    std.debug.assert(@bitOffsetOf(ExchangeBits, "method") == 0);
    std.debug.assert(@bitOffsetOf(ExchangeBits, "version") == 8);
    std.debug.assert(@bitOffsetOf(ExchangeBits, "remote_port") == 16);
    std.debug.assert(@bitOffsetOf(ExchangeBits, "local_port") == 32);
    std.debug.assert(@bitOffsetOf(ExchangeBits, "keep_alive") == 48);
    std.debug.assert(@bitOffsetOf(ExchangeBits, "body_streamed") == 49);
    std.debug.assert(@bitOffsetOf(ExchangeBits, "dart") == 50);
    std.debug.assert(@bitOffsetOf(ExchangeBits, "remote_v6") == 52);
}

/// What Dart sees. Offsets are into `head`.
pub const ExchangeView = extern struct {
    bits: ExchangeBits,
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

/// `peer`'s address as ExchangeView.remote_addr holds it: 4 or 16 bytes
/// in network order, zeros after.
pub fn peerBytes(peer: zio.net.IpAddress) [16]u8 {
    var out: [16]u8 = @splat(0);
    switch (peer.getFamily()) {
        .ipv4 => @memcpy(out[0..4], std.mem.asBytes(&peer.in.addr)),
        .ipv6 => @memcpy(out[0..16], &peer.in6.addr),
    }
    return out;
}

/// The bytes of an IMF-fixdate (RFC 9110 5.6.7).
pub const http_date_len = 29;

// Dart's ExchangeView reads remote_addr as two 64-bit words, which it
// aligns to 8. The bytes here align to 1.
comptime {
    std.debug.assert(@offsetOf(ExchangeView, "remote_addr") % 8 == 0);
}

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
