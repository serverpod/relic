//! TLS in the state machine core, on ztls's session over AWS-LC's libssl:
//! what a server reads from its PEM once, the buffers its connections
//! work in, and the TLS state of one connection, which turns the records
//! the socket brings into cleartext and cleartext into records to send.
//! libssl runs the protocol and checks client certificates. Nothing here
//! does I/O. Conn moves the bytes.

const std = @import("std");
const ztls = @import("ztls");
const abi = @import("../abi.zig");
const tls_load = @import("../tls_load.zig");
const reactor = @import("reactor.zig");
const threadIo = @import("../reactor.zig").threadIo;

const c = ztls.crypto.c;
const TlsPem = abi.TlsPem;

/// What the connections of an HTTPS server share: the certificate chain
/// and key they authenticate with, and the authorities a client
/// certificate must chain to when the server asks for one.
pub const Context = struct {
    pair: ztls.CertKeyPair,
    authorities: ?ztls.TrustStore,
    /// The records either direction of a connection seals or opens under
    /// one key before the connection moves to the next keys, rekey_records
    /// but in tests.
    rekey_after: u32,
    /// The KeyUpdates the server's connections sent of their own accord.
    rekeys: std.atomic.Value(u32),

    /// Reads `pem`. The error names the half of it that cannot be used:
    /// error.CertificateChain, error.PrivateKey, error.ClientAuthorities
    /// or error.Password.
    pub fn create(gpa: std.mem.Allocator, pem: *const TlsPem) !*Context {
        const context = try gpa.create(Context);
        errdefer gpa.destroy(context);
        context.pair = try loadPair(gpa, pem);
        errdefer context.pair.deinit(gpa);
        context.authorities = try loadAuthorities(gpa, pem);
        context.rekey_after = rekey_records;
        context.rekeys = .init(0);
        return context;
    }

    pub fn destroy(context: *Context, gpa: std.mem.Allocator) void {
        context.pair.deinit(gpa);
        if (context.authorities) |*store| store.deinit();
        gpa.destroy(context);
    }

    /// What a connection's session runs with. TLS 1.3 only, http/1.1 by
    /// ALPN, and with authorities a client certificate required.
    fn options(context: *const Context, gpa: std.mem.Allocator) ztls.config.Server {
        return .{
            .io = threadIo(),
            .gpa = gpa,
            .auth = &context.pair,
            .client_auth = if (context.authorities) |*store| .{ .root_ca = store, .auth_type = .require } else null,
            .alpn_protocols = &alpn_protocols,
            .min_version = .tls_1_3,
            .max_version = .tls_1_3,
        };
    }
};

/// The server's chain and key, as libssl takes them. ztls refuses an RSA
/// key under 2048 bits.
fn loadPair(gpa: std.mem.Allocator, pem: *const TlsPem) !ztls.CertKeyPair {
    var identity = try tls_load.Identity.read(gpa, pem);
    defer identity.deinit(gpa);
    // ztls reads every block of the chain, where tls_load reads its
    // certificates alone. A block cut short is the chain's fault, and an
    // InvalidPem below is then the key's.
    var blocks = ztls.crypto.pem.Iterator.init(identity.chain);
    while (blocks.next() catch return error.CertificateChain) |_| {}
    return ztls.CertKeyPair.fromSlice(gpa, identity.chain, identity.key) catch |err| {
        if (@as(anyerror, err) == error.OutOfMemory) return error.OutOfMemory;
        return switch (err) {
            error.InvalidCertificate, error.ChainTooLong => error.CertificateChain,
            else => error.PrivateKey,
        };
    };
}

/// The authorities a client certificate must chain to, after the checks
/// tls_load holds them to, or null when the server asks for none.
fn loadAuthorities(gpa: std.mem.Allocator, pem: *const TlsPem) !?ztls.TrustStore {
    var bundle = try tls_load.clientAuthorities(gpa, pem) orelse return null;
    bundle.deinit(gpa);
    const text = pem.client_authorities.?[0..pem.client_authorities_len];
    var store = ztls.TrustStore.init() catch return error.OutOfMemory;
    errdefer store.deinit();
    store.addPem(gpa, text) catch |err| {
        if (@as(anyerror, err) == error.OutOfMemory) return error.OutOfMemory;
        return error.ClientAuthorities;
    };
    return store;
}

/// The most cleartext one record carries.
const record_cleartext_max = ztls.Session.max_write_len;

/// The records either direction seals or opens under one key before this
/// side moves to new keys, well within what TLS 1.3's AEADs allow.
const rekey_records: u32 = 1 << 23;

/// The only application protocol offered by ALPN.
const alpn_protocols = [_][]const u8{"http/1.1"};

/// The buffers of a connection on an HTTPS server, which its reactor
/// pools in place of plain Buffers: the plain ones HTTP works in, and the
/// socket's side of the TLS layer.
pub const Buffers = struct {
    plain: reactor.Buffers,
    /// Ciphertext from the socket, the session's input.
    input: [ztls.input_buffer_len]u8,
    /// Ciphertext to the socket, the session's output.
    output: [ztls.output_buffer_len]u8,
    /// The cleartext of the next record, gathered from what goes out.
    staged: [record_cleartext_max]u8,

    pub fn of(plain: *reactor.Buffers) *Buffers {
        return @alignCast(@fieldParentPtr("plain", plain));
    }

    /// Where the cleartext of the next record is gathered.
    pub fn stage(b: *Buffers) []u8 {
        return &b.staged;
    }
};

/// Why the handshake failed.
pub const Error = ztls.Error;

/// Why a read or a seal failed.
pub const RecordError = ztls.Session.Error;

/// The TLS state of one connection on an HTTPS server, which lives as
/// long as the connection. Its records are in the connection's Buffers,
/// which an idle connection gives back once nothing of a record is in
/// them.
pub const Session = struct {
    phase: Phase = .first,
    /// libssl's state, once the handshake begins.
    session: ztls.Session = undefined,
    live: bool = false,
    context: *Context = undefined,
    /// The bytes `Buffers.input` holds before the handshake begins.
    first_len: u32 = 0,
    /// The peer sent close_notify, which a read reports once the
    /// cleartext ahead of it is taken.
    peer_closed: bool = false,
    /// A read failed after it had cleartext to give, and the next one
    /// reports the failure.
    read_error: ?RecordError = null,
    /// A read failed, and the alert for it waits in the output.
    read_failed: bool = false,
    /// Where the receive in flight delivers cleartext.
    into: []u8 = &.{},
    /// The receive waits in the reactor's `tls_ready` for a tick to
    /// deliver what is buffered.
    deferred: bool = false,
    /// The cleartext bytes of the out queue that the records in flight
    /// carry.
    out_clear: usize = 0,
    /// Every record this side sent went out whole, so a close_notify
    /// after them reads as one.
    wire_clean: bool = true,
    /// The records sealed and read since the last KeyUpdate this side
    /// sent, which rekeyDue weighs.
    records_sealed: u32 = 0,
    records_opened: u32 = 0,

    pub const Phase = enum {
        /// No byte has come yet.
        first,
        /// The handshake runs.
        handshake,
        open,
        /// TLS is over. What goes out is raw, close_notify or an alert,
        /// and what comes in is dropped.
        done,
    };

    pub fn deinit(s: *Session) void {
        if (s.live) s.session.deinit();
        s.live = false;
    }

    /// Whether a TLS record may open with `byte`, its content type,
    /// which is under 32. Anything else is plain HTTP, or nothing a
    /// handshake would answer.
    pub fn opensRecord(byte: u8) bool {
        return byte < 32;
    }

    /// The first byte that came, before the handshake begins.
    pub fn firstByte(s: *const Session, b: *const Buffers) u8 {
        std.debug.assert(s.phase == .first and s.first_len > 0);
        return b.input[0];
    }

    /// Starts the handshake over `b`, on what came already, with the
    /// server's chain and key.
    pub fn beginHandshake(s: *Session, b: *Buffers, context: *Context, gpa: std.mem.Allocator) Error!void {
        std.debug.assert(s.phase == .first);
        s.context = context;
        try s.session.initServer(&b.input, &b.output, context.options(gpa));
        s.live = true;
        s.session.received(s.first_len);
        s.first_len = 0;
        s.phase = .handshake;
    }

    /// The connection took `b` back after it rested.
    pub fn takeBuffers(s: *Session, b: *Buffers) void {
        if (s.live) s.session.swapBuffers(&b.input, &b.output);
    }

    /// The connection gives its buffers back, which hold nothing of a
    /// record unless the connection ends.
    pub fn giveBuffers(s: *Session) void {
        if (!s.live) return;
        const z = &s.session;
        z.input.buffer = &.{};
        z.input.seek = 0;
        z.input.end = 0;
        z.output.buffer = &.{};
        z.output.end = 0;
    }

    /// Where the handshake is after the input that came.
    pub const Step = union(enum) {
        /// The client's flight is not all in, or a send in flight takes
        /// the server's flight with it.
        more,
        /// The server's flight waits to go out, after which the client's
        /// next flight is read.
        send,
        /// The handshake is done. What came after the client's Finished
        /// waits in the input.
        done,
    };

    /// Runs the handshake on the input. The flight it wrote goes out
    /// behind the send in flight when `busy`.
    pub fn handshake(s: *Session, busy: bool) Error!Step {
        if (try s.session.handshake()) {
            s.phase = .open;
            return .done;
        }
        if (busy) return .more;
        if (s.session.pendingOutput().len == 0) return .more;
        return .send;
    }

    /// Ends TLS after a handshake that failed. Whether its alert waits to
    /// go out, behind what a send in flight carries. Nothing waits when
    /// the peer failed, or the socket did.
    pub fn failHandshake(s: *Session) bool {
        s.phase = .done;
        return s.session.pendingOutput().len > 0;
    }

    /// Whether a read has something to give without the socket: a whole
    /// record, cleartext libssl holds, or the end of the stream.
    pub fn hasInput(s: *const Session) bool {
        if (s.peer_closed or s.read_error != null) return true;
        return switch (s.phase) {
            .first => s.first_len > 0,
            .handshake => s.session.input.end > s.session.input.seek,
            .open => c.SSL_pending(s.session.conn.ssl) > 0 or wholeRecord(s.session.input.buffer[s.session.input.seek..s.session.input.end]),
            .done => false,
        };
    }

    /// Whether the buffers hold nothing of the connection's input, and the
    /// connection may give them back.
    pub fn inputEmpty(s: *const Session) bool {
        if (!s.live) return s.first_len == 0;
        return s.session.input.end == s.session.input.seek and c.SSL_pending(s.session.conn.ssl) == 0;
    }

    /// Whether the buffers hold nothing of the connection's TLS: no part
    /// of a record that came, and none that waits to go out.
    pub fn buffersEmpty(s: *const Session) bool {
        if (!s.live) return s.first_len == 0;
        return s.inputEmpty() and s.session.output.end == 0;
    }

    /// Where the socket's next bytes go.
    pub fn inputRoom(s: *Session, b: *Buffers) []u8 {
        if (!s.live) return b.input[s.first_len..];
        return s.session.inputSpace();
    }

    /// `n` bytes came into `inputRoom`.
    pub fn received(s: *Session, n: usize) void {
        if (!s.live) {
            s.first_len += @intCast(n);
            return;
        }
        s.session.received(n);
    }

    /// Drops what came, for a connection whose TLS is over.
    pub fn dropInput(s: *Session) void {
        if (!s.live) {
            s.first_len = 0;
            return;
        }
        s.session.input.seek = s.session.input.end;
    }

    /// The socket's input ended. Whether that ends the stream cleanly:
    /// between records, or before anything came.
    pub fn endsCleanly(s: *Session) bool {
        return switch (s.phase) {
            .first => s.first_len == 0,
            .handshake => s.session.input.end == s.session.input.seek,
            .open => if (s.session.inputEnded()) |_| true else |_| false,
            .done => true,
        };
    }

    /// Decrypts what the input holds into `into`, as far as it has room.
    /// 0 when no whole record is in, or with `peer_closed` at the end of
    /// the stream.
    pub fn read(s: *Session, into: []u8) RecordError!usize {
        if (s.read_error) |err| {
            s.read_error = null;
            s.read_failed = true;
            return err;
        }
        var n: usize = 0;
        while (n < into.len and !s.peer_closed) {
            const got = s.session.read(into[n..]) catch |err| switch (err) {
                error.EndOfStream => {
                    s.peer_closed = true;
                    break;
                },
                else => |e| {
                    if (n > 0) {
                        s.read_error = e;
                        break;
                    }
                    s.read_failed = true;
                    return e;
                },
            } orelse break;
            n += got;
            s.records_opened += 1;
        }
        return n;
    }

    /// Encrypts `cleartext`, gathered in `b.stage()`, into a record behind
    /// what waits to go out. Returns how much of it the record holds,
    /// which may be less than all of it. A KeyUpdate that is due goes
    /// ahead of the record.
    pub fn seal(s: *Session, cleartext: []const u8) RecordError!usize {
        std.debug.assert(cleartext.len > 0);
        if (s.rekeyDue()) try s.sealRekey();
        const len = @min(cleartext.len, record_cleartext_max);
        try s.session.write(cleartext[0..len]);
        s.records_sealed += 1;
        return len;
    }

    /// Whether either direction sealed or opened the context's
    /// rekey_after records under its keys, and the next records go under
    /// new ones.
    pub fn rekeyDue(s: *const Session) bool {
        const most = s.context.rekey_after;
        return s.records_sealed >= most or s.records_opened >= most;
    }

    /// A KeyUpdate of this side's own, which asks the peer to move to new
    /// keys too, behind what waits to go out.
    pub fn sealRekey(s: *Session) RecordError!void {
        try s.session.requestKeyUpdate();
        s.records_sealed = 0;
        s.records_opened = 0;
        _ = s.context.rekeys.fetchAdd(1, .monotonic);
    }

    /// What waits to go out, from the start of the output buffer.
    pub fn pendingOutput(s: *Session) []const u8 {
        return s.session.pendingOutput();
    }

    /// The first `n` bytes of `pendingOutput` went out.
    pub fn sent(s: *Session, n: usize) void {
        s.session.sent(n);
    }

    /// close_notify, or the fatal alert a failed read earned, behind what
    /// waits to go out. Null when TLS is not open, a record this side sent
    /// was cut short, or nothing is left to say. TLS is over after it.
    pub fn closeNotify(s: *Session) ?[]const u8 {
        if (s.phase != .open) return null;
        defer s.phase = .done;
        if (!s.wire_clean) return null;
        if (!s.read_failed) s.session.close() catch return null;
        const out = s.session.pendingOutput();
        return if (out.len == 0) null else out;
    }
};

/// Whether `input` starts with a whole record.
fn wholeRecord(input: []const u8) bool {
    if (input.len < 5) return false;
    const len = std.mem.readInt(u16, input[3..5], .big);
    return input.len >= 5 + @as(usize, len);
}
