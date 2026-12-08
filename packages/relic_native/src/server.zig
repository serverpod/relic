//! The server both cores share: the listener of a server group and its
//! acceptor thread, which hands every accepted socket to the
//! least-loaded reactor of the group, and the registry that lets the
//! isolates of one group share a server. A core gives it the TLS its
//! connections speak, the options of the acceptor's runtime and the
//! accept itself.

const std = @import("std");
const builtin = @import("builtin");
const zio = @import("zio");
const abi = @import("abi.zig");
const tls_load = @import("tls_load.zig");
const Mpsc = @import("mpsc.zig").Mpsc;
const Node = @import("mpsc.zig").Node;
const Waiter = @import("reactor.zig").Waiter;
const threadIo = @import("reactor.zig").threadIo;

const Options = abi.Options;
const TlsPem = abi.TlsPem;
const BindFailure = abi.BindFailure;
const Stats = abi.Stats;

/// How long an accept waits before the loop looks at the stop flag again.
/// A stop pokes the acceptor awake (pokeAcceptor), so this only matters
/// when the poke's SYN was dropped.
pub const accept_timeout_ms = 1000;
/// How long the acceptor waits after an accept failed for want of a
/// descriptor or a buffer, before it tries again. nginx waits 500 ms.
const accept_backoff_ms = 100;
/// Accepts that failed for want of a descriptor or a buffer and were
/// retried.
pub var accept_shortages = std.atomic.Value(u32).init(0);

/// Where a server made through the C API allocates. The tests take the
/// testing allocator for both, which fails a test that leaves an
/// allocation behind.
pub const default_gpa = if (builtin.is_test) std.testing.allocator else std.heap.c_allocator;
pub const default_buffers_gpa = if (builtin.is_test) std.testing.allocator else std.heap.page_allocator;

/// Where the bytes come from that pass between Dart and native, which
/// either side allocates and the other frees: relic_alloc and relic_free
/// on Dart's side. They name no server, so every server shares it.
pub const dart_bytes = default_gpa;

/// An accepted socket on its way from the acceptor thread to a reactor.
pub const Incoming = struct {
    node: Node = .{},
    stream: zio.net.Stream,
};

/// What a reactor shares with its server. The acceptor thread hands it
/// sockets, balances on its counts and pokes its waiter, and the calls
/// Dart makes from any isolate of the group read its counts. A core's
/// Reactor holds one as `shared`.
pub const Shared = struct {
    /// The reactor's slot in its server, which `Stats.first_attached`
    /// refers to.
    slot: u32 = abi.no_slot,
    /// Sockets from the acceptor thread, taken in at the next tick.
    incoming: Mpsc = undefined,
    waiter: Waiter = .{},
    /// The open connections, which the acceptor balances on.
    connections: std.atomic.Value(u32) = .init(0),
    /// Cleared when the reactor stops, so the acceptor passes it over.
    accepting: std.atomic.Value(bool) = .init(true),
    /// The connections with a response not yet written, and those that
    /// wait for a request.
    active: std.atomic.Value(u32) = .init(0),
    idle: std.atomic.Value(u32) = .init(0),
};

/// Adds `delta` to a count of `Shared` that only its reactor's thread
/// writes: a plain load and store, as the acceptor and Dart's stats calls
/// only read it.
pub fn adjust(count: *std.atomic.Value(u32), delta: i32) void {
    count.store(count.load(.monotonic) +% @as(u32, @bitCast(delta)), .monotonic);
}

/// The server of a core, which gives:
///
/// - `Tls`, what the connections of an HTTPS server authenticate with,
///   made by `Tls.create(gpa, pem)` and freed by `tls.destroy(gpa)`,
/// - `Extra`, what the core keeps in a server beyond this,
/// - `runtimeOptions(srv)`, the options of the acceptor's runtime,
/// - `accept(listener, timeout_ms)`, the next connection, or null when
///   none arrived in time.
pub fn Server(comptime Core: type) type {
    return struct {
        /// Where the server, its reactors and everything they own come
        /// from, but for the Buffers and the bytes Dart frees. Safe to call
        /// from any thread, since Dart's threads allocate too.
        gpa: std.mem.Allocator,
        /// Where the Buffers of the reactors come from. One that hands whole
        /// pages back when a block is freed, since the pages of a burst of
        /// connections would stay with a malloc for good.
        buffers_gpa: std.mem.Allocator,
        reactors: []?*Shared,
        address: zio.net.IpAddress,
        options: Options,
        /// What the connections of an HTTPS server authenticate with.
        /// Null for plain HTTP.
        tls: ?*Core.Tls = null,
        /// SHA-256 over the PEM the server was bound with, which a join must
        /// match. Null for plain HTTP.
        tls_digest: ?[std.crypto.hash.sha2.Sha256.digest_length]u8 = null,
        /// Registry key, owned. Null for a server outside the registry.
        group: ?[]u8,
        thread: std.Thread = undefined,
        stop: std.atomic.Value(bool) = .init(false),
        extra: Core.Extra = .{},
        /// Set once the listener is bound or binding failed.
        bound: std.Io.Event = .unset,
        bound_port: std.atomic.Value(u16) = .init(0),
        bind_failed: std.atomic.Value(bool) = .init(false),
        /// Held by attach, detach and dispatch, so a reactor never
        /// disappears under the acceptor. Uncontended on the request path.
        attach_lock: std.Io.Mutex = .init,
        attached_count: u32 = 0,
        /// Rotates the start of the least-loaded scan, so ties spread out.
        next_start: u32 = 0,

        const Self = @This();

        pub var registry_lock: std.Io.Mutex = .init;
        /// One Server per group, shared by the isolates that attach.
        pub var registry: std.StringHashMapUnmanaged(*Self) = .empty;

        /// Creates the server for `group`, or returns the one that exists,
        /// when `pem` matches what it was bound with. With a null group the
        /// server is not registered and belongs to the caller alone. Blocks
        /// until the listener is bound. Null with the reason in `failure`
        /// when binding failed. A null `pem` serves plain HTTP.
        pub fn bind(
            group: ?[*:0]const u8,
            ip: [*:0]const u8,
            port: u16,
            options: *const Options,
            pem: ?*const TlsPem,
            failure: *BindFailure,
        ) ?*Self {
            failure.* = .none;
            const key: ?[]const u8 = if (group) |g| std.mem.span(g) else null;
            registry_lock.lockUncancelable(threadIo());
            defer registry_lock.unlock(threadIo());
            if (key) |k| {
                if (registry.get(k)) |existing| {
                    if (!std.meta.eql(existing.tls_digest, tls_load.tlsDigest(pem))) {
                        failure.* = .tls_mismatch;
                        return null;
                    }
                    return existing;
                }
            }
            const srv = create(default_gpa, default_buffers_gpa, key, std.mem.span(ip), port, options.*, pem) catch |err| {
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
                    srv.destroy();
                    failure.* = .bind;
                    return null;
                };
            }
            return srv;
        }

        /// Every failure is an error, so the errdefers run. They do not on a
        /// `return null`.
        pub fn create(
            gpa: std.mem.Allocator,
            buffers_gpa: std.mem.Allocator,
            group: ?[]const u8,
            ip: []const u8,
            port: u16,
            options: Options,
            pem: ?*const TlsPem,
        ) !*Self {
            const capacity = @max(options.reactor_capacity, 1);
            const address = try zio.net.IpAddress.parseIp(ip, port);
            const tls = if (pem) |p| try Core.Tls.create(gpa, p) else null;
            errdefer if (tls) |t| t.destroy(gpa);
            const srv = try gpa.create(Self);
            errdefer gpa.destroy(srv);
            const reactors = try gpa.alloc(?*Shared, capacity);
            errdefer gpa.free(reactors);
            @memset(reactors, null);
            const owned_group: ?[]u8 = if (group) |g| try gpa.dupe(u8, g) else null;
            errdefer if (owned_group) |g| gpa.free(g);
            srv.* = .{
                .gpa = gpa,
                .buffers_gpa = buffers_gpa,
                .reactors = reactors,
                .options = options,
                .tls = tls,
                .tls_digest = tls_load.tlsDigest(pem),
                .group = owned_group,
                .address = address,
            };
            srv.thread = try std.Thread.spawn(.{}, run, .{srv});
            srv.bound.waitUncancelable(threadIo());
            if (srv.bind_failed.load(.acquire)) {
                srv.thread.join();
                return error.BindFailed;
            }
            return srv;
        }

        /// Stops accepting, joins the thread and frees the server. Assumes
        /// every reactor has detached.
        pub fn destroy(self: *Self) void {
            self.stopAcceptor();
            self.thread.join();
            const gpa = self.gpa;
            if (self.tls) |t| t.destroy(gpa);
            if (self.group) |g| gpa.free(g);
            gpa.free(self.reactors);
            gpa.destroy(self);
        }

        pub fn listenPort(self: *Self) u16 {
            return self.bound_port.load(.acquire);
        }

        /// Whether the server speaks TLS, which a joining isolate learns
        /// here.
        pub fn secure(self: *Self) bool {
            return self.tls_digest != null;
        }

        /// Takes a free slot for `shared`'s reactor. error.ServerFull when
        /// every slot is taken.
        pub fn attach(self: *Self, shared: *Shared) !void {
            self.attach_lock.lockUncancelable(threadIo());
            defer self.attach_lock.unlock(threadIo());
            for (self.reactors, 0..) |*slot, i| {
                if (slot.* != null) continue;
                shared.slot = @intCast(i);
                slot.* = shared;
                self.attached_count += 1;
                return;
            }
            return error.ServerFull;
        }

        /// Gives up `shared`'s slot, which hides its reactor from the
        /// acceptor. The reactor counts until `leave`.
        pub fn detach(self: *Self, shared: *Shared) void {
            self.attach_lock.lockUncancelable(threadIo());
            defer self.attach_lock.unlock(threadIo());
            self.reactors[shared.slot] = null;
        }

        /// Counts a detached reactor out. The last one out unregisters the
        /// server and frees it, which blocks until its thread has joined.
        pub fn leave(self: *Self) void {
            var last = false;
            {
                self.attach_lock.lockUncancelable(threadIo());
                defer self.attach_lock.unlock(threadIo());
                self.attached_count -= 1;
                last = self.attached_count == 0;
            }
            if (!last) return;
            if (self.group) |g| {
                registry_lock.lockUncancelable(threadIo());
                defer registry_lock.unlock(threadIo());
                _ = registry.remove(g);
                // An empty registry holds no table.
                if (registry.count() == 0) registry.clearAndFree(default_gpa);
            }
            self.destroy();
        }

        /// Closes the listener once no reactor accepts.
        pub fn stopIfNoneAccepting(self: *Self) void {
            self.attach_lock.lockUncancelable(threadIo());
            defer self.attach_lock.unlock(threadIo());
            for (self.reactors) |maybe| {
                const other = maybe orelse continue;
                if (other.accepting.load(.acquire)) return;
            }
            self.stopAcceptor();
        }

        pub fn stats(self: *Self, out: *Stats) void {
            self.attach_lock.lockUncancelable(threadIo());
            defer self.attach_lock.unlock(threadIo());
            var first: u32 = abi.no_slot;
            var active: u32 = 0;
            var idle: u32 = 0;
            for (self.reactors, 0..) |maybe, i| {
                const r = maybe orelse continue;
                if (first == abi.no_slot) first = @intCast(i);
                active += r.active.load(.monotonic);
                idle += r.idle.load(.monotonic);
            }
            out.* = .{
                .active = active,
                .idle = idle,
                .first_attached = first,
            };
        }

        fn connectionsTotal(self: *Self) u32 {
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
        fn dispatch(self: *Self, stream: zio.net.Stream) bool {
            self.attach_lock.lockUncancelable(threadIo());
            defer self.attach_lock.unlock(threadIo());

            const n: u32 = @intCast(self.reactors.len);
            self.next_start +%= 1;
            const start = self.next_start % n;
            var best: ?*Shared = null;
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
            // A parked isolate learns of it through the waiter's pipe, not
            // a wake of the loop. Loop.wake coalesces on a flag that only a
            // real poll clears, and a loop with nothing in flight returns
            // from poll before that, so a wake posted to an idle loop can be
            // the last one that reaches the kernel.
            r.waiter.poke();
            // A tick that waits in its poll hears no pipe. The wake ends
            // that wait, and the tick takes the socket. It is a syscall only
            // while the loop sleeps.
            r.waiter.loop.wake();
            return true;
        }

        fn run(self: *Self) void {
            self.runInner() catch |err| {
                std.log.err("relic_native: {t}", .{err});
                self.bind_failed.store(true, .release);
                self.bound.set(threadIo());
            };
        }

        fn runInner(self: *Self) !void {
            const rt = try zio.Runtime.init(self.gpa, Core.runtimeOptions(self));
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
                const accepted = Core.accept(listener, accept_timeout_ms) catch |err| switch (err) {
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
                const stream = accepted orelse continue;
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

        /// Stops the accept loop once. A second poke after the listener
        /// closed is a refused connect, which Windows takes two seconds to
        /// report.
        fn stopAcceptor(self: *Self) void {
            if (self.stop.swap(true, .acq_rel)) return;
            self.pokeAcceptor();
        }

        /// Connects to the listener and hangs up, so an accept the acceptor
        /// is blocked in returns and the loop sees the stop flag. An
        /// unspecified listen address is reached through loopback. A SYN
        /// the kernel drops on a full backlog leaves the accept to its
        /// timeout.
        ///
        /// On zio's socket layer, not std.Io: on Windows a std.Io connect
        /// does not complete against the IOCP listener, and the acceptor
        /// waits out its timeout on every close.
        fn pokeAcceptor(self: *Self) void {
            const net = zio.os.net;
            var target = self.address;
            const ipv6 = target.getFamily() == .ipv6;
            if (target.isUnspecified()) {
                target = if (ipv6)
                    zio.net.IpAddress.initIp6(ipv6_loopback, 0, 0, 0)
                else
                    zio.net.IpAddress.initIp4(.{ 127, 0, 0, 1 }, 0);
            }
            target.setPort(self.bound_port.load(.acquire));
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
    };
}

const ipv6_loopback = [16]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
