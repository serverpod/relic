//! A fiber core server: the listener and its acceptor thread, which hands
//! each connection to the least-loaded reactor, and the registry that
//! lets the isolates of one group share a server.

const std = @import("std");
const builtin = @import("builtin");
const zio = @import("zio");
const tls = @import("ztls");
const abi = @import("../abi.zig");
const Options = abi.Options;
const TlsPem = abi.TlsPem;

const Incoming = @import("reactor.zig").Incoming;
const Reactor = @import("reactor.zig").Reactor;
const freeCertKeyPair = @import("tls.zig").freeCertKeyPair;
const freeClientAuth = @import("tls.zig").freeClientAuth;
const loadCertKeyPair = @import("tls.zig").loadCertKeyPair;
const loadClientAuth = @import("tls.zig").loadClientAuth;
const threadIo = @import("../reactor.zig").threadIo;
const tlsDigest = @import("../tls_load.zig").tlsDigest;

/// How long an accept waits before the loop looks at the stop flag again.
/// A stop pokes the acceptor awake (pokeAcceptor), so this only matters
/// when the poke's SYN was dropped.
const accept_timeout_ms = 1000;
/// How long the acceptor waits after an accept failed for want of a
/// descriptor or a buffer, before it tries again. nginx waits 500 ms.
const accept_backoff_ms = 100;
/// Accepts that failed for want of a descriptor or a buffer and were
/// retried.
pub var accept_shortages = std.atomic.Value(u32).init(0);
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
    pub fn runtimeOptions(self: *Server) zio.RuntimeOptions {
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
        r.waiter.poke();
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

/// Where a server made through the C API allocates. The tests take the
/// testing allocator for both, which fails a test that leaves an
/// allocation behind.
pub const default_gpa = if (builtin.is_test) std.testing.allocator else std.heap.c_allocator;
pub const default_buffers_gpa = if (builtin.is_test) std.testing.allocator else std.heap.page_allocator;

/// Where the bytes come from that pass between Dart and native, which
/// either side allocates and the other frees: relic_alloc and relic_free
/// on Dart's side. They name no server, so every server shares it.
pub const dart_bytes = default_gpa;

pub var registry_lock: std.Io.Mutex = .init;
/// One Server per group, shared by the isolates that attach.
pub var registry: std.StringHashMapUnmanaged(*Server) = .empty;

/// Every failure is an error, so the errdefers run. They do not on a
/// `return null`.
pub fn createServer(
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
pub fn destroyServer(srv: *Server) void {
    stopAcceptor(srv);
    srv.thread.join();
    const gpa = srv.gpa;
    if (srv.tls_auth) |auth| freeCertKeyPair(gpa, auth);
    if (srv.tls_client_auth) |store| freeClientAuth(gpa, store);
    if (srv.group) |g| gpa.free(g);
    gpa.free(srv.reactors);
    gpa.destroy(srv);
}

/// Stops the accept loop once. A second poke after the listener closed
/// is a refused connect, which Windows takes two seconds to report.
pub fn stopAcceptor(srv: *Server) void {
    if (srv.stop.swap(true, .acq_rel)) return;
    pokeAcceptor(srv);
}
