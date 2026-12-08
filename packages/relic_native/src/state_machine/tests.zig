//! The state machine core driven through its C ABI over loopback TCP, with
//! no Dart VM: a test ticks the reactor itself and stands in for Dart.

const std = @import("std");
const tls = @import("tls");
const ztls = @import("ztls");
const zio = @import("zio");
const abi = @import("../abi.zig");
const m = @import("../state_machine.zig");

const ExchangeView = abi.ExchangeView;
const Conn = @import("conn.zig").Conn;
const Reactor = @import("reactor.zig").Reactor;
const nowMs = @import("reactor.zig").nowMs;
const Server = @import("server.zig").Server;
const test_options = @import("../test_support.zig").test_options;
const FollowUpClient = @import("../test_support.zig").FollowUpClient;
const TestClient = @import("../test_support.zig").TestClient;
const sleepMs = @import("../test_support.zig").sleepMs;
const testPem = @import("../test_support.zig").testPem;
const testPemClientAuthorities = @import("../test_support.zig").testPemClientAuthorities;
const testPemPassword = @import("../test_support.zig").testPemPassword;

fn testBind(options: abi.Options) !*Server {
    var failure: abi.BindFailure = undefined;
    return m.api.relic_server_bind(null, "127.0.0.1", 0, &options, null, &failure) orelse error.BindFailed;
}

/// A `std.Io.Reader` and `std.Io.Writer` over a blocking `TestClient`
/// socket. On Windows `std.Io.net` sets socket options through AFD
/// requests, which Wine refuses, and a `TestClient` uses Winsock.
const ClientStream = struct {
    /// How long a read waits for the server, past every wait of a test.
    /// A test that failed ticks no more, and its client's thread ends by
    /// this for the join.
    const read_wait_ms = 10_000;

    client: TestClient,
    reader: std.Io.Reader,
    writer: std.Io.Writer,

    fn init(client: TestClient, in: []u8, out: []u8) ClientStream {
        return .{
            .client = client,
            .reader = .{ .vtable = &.{ .stream = stream }, .buffer = in, .seek = 0, .end = 0 },
            .writer = .{ .vtable = &.{ .drain = drain }, .buffer = out },
        };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const self: *ClientStream = @alignCast(@fieldParentPtr("reader", r));
        const dest = limit.slice(try w.writableSliceGreedy(1));
        const readable = self.client.waitReadable(read_wait_ms) catch return error.ReadFailed;
        if (!readable) return error.ReadFailed;
        const n = self.client.recv(dest) catch return error.ReadFailed;
        if (n == 0) return error.EndOfStream;
        w.advance(n);
        return n;
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *ClientStream = @alignCast(@fieldParentPtr("writer", w));
        self.client.writeAll(w.buffered()) catch return error.WriteFailed;
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            self.client.writeAll(bytes) catch return error.WriteFailed;
            written += bytes.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            self.client.writeAll(last) catch return error.WriteFailed;
            written += last.len;
        }
        return w.consume(w.end + written);
    }
};

/// Wall-clock milliseconds past which a wait in a test gives up. A tick
/// with nothing in flight on the loop returns at once, so a count of
/// ticks is no time limit.
fn deadlineIn(ms: i64) i64 {
    return nowMs() + ms;
}

/// Ticks until the reactor hands out an exchange, for up to two seconds.
fn tickForExchange(r: *Reactor) !*ExchangeView {
    var out: [4]*ExchangeView = undefined;
    const until = deadlineIn(2000);
    while (nowMs() < until) {
        if (m.api.relic_reactor_tick(r, 10_000, &out, out.len).count == 1) return out[0];
        sleepMs(1);
    }
    return error.NoExchange;
}

/// Ticks until the client has read `expected`, for up to two seconds.
fn tickForResponse(r: *Reactor, client: TestClient, expected: []const u8) !void {
    var out: [4]*ExchangeView = undefined;
    var got: [2048]u8 = undefined;
    var total: usize = 0;
    const until = deadlineIn(2000);
    while (total < expected.len and nowMs() < until) {
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        total += try client.readSome(got[total..]);
        sleepMs(1);
    }
    try std.testing.expectEqualStrings(expected, got[0..total]);
}

/// Ticks until the client has read as many bytes as `expected` has, for
/// up to three seconds, and compares them.
fn tickForBytes(r: *Reactor, client: TestClient, expected: []const u8) !void {
    var out: [4]*ExchangeView = undefined;
    const got = try std.testing.allocator.alloc(u8, expected.len);
    defer std.testing.allocator.free(got);
    var total: usize = 0;
    const until = deadlineIn(3000);
    while (total < expected.len and nowMs() < until) {
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        total += try client.readSome(got[total..]);
    }
    try std.testing.expectEqualSlices(u8, expected, got[0..total]);
}

/// Ticks until the reactor has no connection left, for up to three
/// seconds.
fn tickUntilNoConnections(r: *Reactor) !void {
    var out: [4]*ExchangeView = undefined;
    const until = deadlineIn(3000);
    while (r.shared.connections.load(.monotonic) != 0 and nowMs() < until) {
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        sleepMs(1);
    }
    try std.testing.expectEqual(0, r.shared.connections.load(.monotonic));
    try std.testing.expectEqual(0, r.shared.idle.load(.monotonic));
    try std.testing.expectEqual(0, r.shared.active.load(.monotonic));
}

const no_content = "HTTP/1.1 204 No Content\r\ncontent-length: 0\r\n\r\n";

fn respondInline(v: *ExchangeView, bytes: []const u8) void {
    @memcpy(v.scratch.?[0..bytes.len], bytes);
    m.api.relic_respond_inline(v, @intCast(bytes.len), false);
}

test "state_machine: a request reaches Dart and its inline response goes out" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    try client.writeAll("GET /x HTTP/1.1\r\nHost: t\r\n\r\n");
    const v = try tickForExchange(r);
    try std.testing.expectEqualStrings("/x", v.head[v.target_off .. v.target_off + v.target_len]);
    try std.testing.expectEqual(1, r.shared.active.load(.monotonic));
    respondInline(v, no_content);
    try tickForResponse(r, client, no_content);

    client.close();
    try tickUntilNoConnections(r);
}

test "state_machine: a tick that waits sends Dart's response first and returns with the request that follows" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    try client.writeAll("GET /a HTTP/1.1\r\nHost: t\r\n\r\n");
    respondInline(try tickForExchange(r), no_content);

    // The peer asks for /b once it has read the response to /a. A tick
    // that held the response back would wait its two seconds out, and one
    // that came back when the send was done would hand out nothing.
    var peer: FollowUpClient = .{
        .client = client,
        .reply_len = no_content.len,
        .request = "GET /b HTTP/1.1\r\nHost: t\r\n\r\n",
    };
    const thread = try peer.start();
    var out: [4]*ExchangeView = undefined;
    const result = m.api.relic_reactor_tick(r, 2_000_000, &out, out.len);
    if (result.count == 0) client.hangUp();
    thread.join();
    try std.testing.expectEqual(1, result.count);
    try std.testing.expectEqual(null, peer.err);
    try std.testing.expectEqualStrings("/b", targetOf(out[0]));
    respondInline(out[0], no_content);
    try tickForResponse(r, client, no_content);

    client.close();
    try tickUntilNoConnections(r);
}

/// Whether a receive the core wants to poll first carries the flag in this
/// build. See Conn.recvFlags.
const polls_first = switch (zio.ev.backend) {
    .epoll, .kqueue => true,
    else => false,
};

test "state_machine: the receive after a response polls first on epoll and kqueue alone, the first one after accept never does" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    try tickUntil(r, 3000, r, hasConnection);
    const c = r.conns.items[0] orelse return error.NoConnection;
    try std.testing.expect(c.recv_busy);
    try std.testing.expect(!c.recv.flags.poll_first);

    try client.writeAll("GET /a HTTP/1.1\r\nHost: t\r\n\r\n");
    respondInline(try tickForExchange(r), no_content);
    try tickForResponse(r, client, no_content);
    try std.testing.expect(c.recv_busy);
    try std.testing.expectEqual(polls_first, c.recv.flags.poll_first);
}

test "state_machine: the receive that watches the peer while Dart holds the exchange polls first on epoll and kqueue alone" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    try client.writeAll("GET /a HTTP/1.1\r\nHost: t\r\n\r\n");
    const v = try tickForExchange(r);
    const c: *Conn = @fieldParentPtr("view", v);
    m.api.relic_watch(v);
    try tickUntil(r, 2000, c, isWatched);
    try std.testing.expectEqual(polls_first, c.recv.flags.poll_first);

    respondInline(v, no_content);
    try tickForResponse(r, client, no_content);
}

/// A peer on a thread of its own that connects to `port` once `after_ms`
/// have passed, and sends `request`.
const LateClient = struct {
    port: u16,
    after_ms: u32,
    request: []const u8,
    client: ?TestClient = null,
    err: ?anyerror = null,

    fn start(self: *LateClient) !std.Thread {
        return std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *LateClient) void {
        sleepMs(self.after_ms);
        self.arrive() catch |err| {
            self.err = err;
        };
    }

    fn arrive(self: *LateClient) !void {
        const client = try TestClient.connect(self.port);
        self.client = client;
        try client.writeAll(self.request);
    }
};

test "state_machine: a tick that waits returns with the request of a connection handed over meanwhile" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    // A connection whose receive is in flight, so the tick's poll waits.
    const first = try TestClient.connect(m.api.relic_server_port(srv));
    defer first.close();
    try tickUntil(r, 3000, r, hasConnection);

    // A tick that left the socket with the acceptor's hand-over would
    // wait its two seconds out and hand out nothing.
    var late: LateClient = .{
        .port = m.api.relic_server_port(srv),
        .after_ms = 50,
        .request = "GET /late HTTP/1.1\r\nHost: t\r\n\r\n",
    };
    const thread = try late.start();
    var out: [4]*ExchangeView = undefined;
    const result = m.api.relic_reactor_tick(r, 2_000_000, &out, out.len);
    thread.join();
    defer if (late.client) |client| client.close();
    try std.testing.expectEqual(null, late.err);
    try std.testing.expectEqual(1, result.count);
    try std.testing.expectEqualStrings("/late", targetOf(out[0]));
    respondInline(out[0], no_content);
    try tickForResponse(r, late.client.?, no_content);
}

/// Ticks until `done(arg)` holds, for up to `ms` milliseconds. Hands out
/// no exchange the test waits for.
fn tickUntil(r: *Reactor, ms: i64, arg: anytype, comptime done: fn (@TypeOf(arg)) bool) !void {
    var out: [4]*ExchangeView = undefined;
    const until = deadlineIn(ms);
    while (!done(arg) and nowMs() < until) {
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        sleepMs(1);
    }
    if (!done(arg)) return error.Timeout;
}

fn hasConnection(r: *Reactor) bool {
    return r.live == 1;
}

fn targetOf(v: *ExchangeView) []const u8 {
    return v.head[v.target_off .. v.target_off + v.target_len];
}

/// Whether the loop's host handle is readable within `ms` milliseconds.
fn hostHandleReadable(fd: TestClient.net.fd_t, ms: i32) !bool {
    var fds = [_]TestClient.net.pollfd{.{ .fd = fd, .events = TestClient.net.POLL.IN, .revents = 0 }};
    return try TestClient.net.poll(&fds, ms) == 1;
}

test "state_machine: a peer that hangs up while Dart holds the only exchange leaves the host handle quiet after a tick" {
    // epoll and kqueue queue the readiness of a socket no operation waits
    // on, which is what the waiter wakes for.
    switch (zio.ev.backend) {
        .epoll, .kqueue => {},
        else => return error.SkipZigTest,
    }
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);
    const fd = r.shared.waiter.host_handle orelse return error.SkipZigTest;

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    try client.writeAll("GET /a HTTP/1.1\r\nHost: t\r\n\r\n");
    respondInline(try tickForExchange(r), no_content);
    try tickForResponse(r, client, no_content);
    // The receive for the next request waits for readiness, and the
    // backend takes the socket in on the tick's poll.
    var out: [4]*ExchangeView = undefined;
    _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
    try client.writeAll("GET /b HTTP/1.1\r\nHost: t\r\n\r\n");
    const v = try tickForExchange(r);
    // The wait the waiter announces once Dart has nothing to do.
    try std.testing.expect(r.loop.prepareHostWait());
    try TestClient.net.shutdown(client.fd, .send);
    try std.testing.expect(try hostHandleReadable(fd, 2000));
    _ = m.api.relic_reactor_tick(r, 0, &out, out.len);

    try std.testing.expect(r.loop.prepareHostWait());
    try std.testing.expect(!try hostHandleReadable(fd, 0));
    respondInline(v, no_content);
    try tickForResponse(r, client, no_content);
    try tickUntilNoConnections(r);
}

test "state_machine: a tick while the waiter is armed does not lose the next wake" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);
    var out: [4]*ExchangeView = undefined;
    // A new io_uring loop arms its waker in its first poll. Until then the
    // waiter hands the turn back to Dart instead of waiting.
    _ = m.api.relic_reactor_tick(r, 0, &out, out.len);

    // The wait is announced, and the waiter parks with no deadline.
    m.api.relic_reactor_wait(r);
    sleepMs(50);
    try std.testing.expect(r.shared.waiter.armed.load(.acquire));
    // A tick's poll clears the announcement. The wait that ends the
    // drain turn finds the waiter armed and must restore it.
    _ = m.api.relic_reactor_tick(r, 0, &out, out.len);
    m.api.relic_reactor_wait(r);
    // A completion finished on another loop reaches this one as a wake.
    r.loop.wake();
    const until = deadlineIn(1000);
    while (r.shared.waiter.armed.load(.acquire) and nowMs() < until) sleepMs(10);
    try std.testing.expect(!r.shared.waiter.armed.load(.acquire));
}

test "state_machine: a full response goes out and frees what Dart handed over" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    try client.writeAll("GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    const v = try tickForExchange(r);
    const head = "HTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\n";
    const head_buf = m.api.relic_alloc(head.len).?;
    @memcpy(head_buf[0..head.len], head);
    const body_buf = m.api.relic_alloc(5).?;
    @memcpy(body_buf[0..5], "hello");
    m.api.relic_respond(v, head_buf, head.len, head.len, body_buf, 5, false);
    try tickForResponse(r, client, head ++ "hello");

    client.close();
    try tickUntilNoConnections(r);
}

test "state_machine: pipelined requests are answered in order on one connection" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    try client.writeAll("GET /a HTTP/1.1\r\nHost: t\r\n\r\nGET /b HTTP/1.1\r\nHost: t\r\n\r\n");
    const a = try tickForExchange(r);
    try std.testing.expectEqualStrings("/a", a.head[a.target_off .. a.target_off + a.target_len]);
    respondInline(a, no_content);
    const b = try tickForExchange(r);
    try std.testing.expectEqualStrings("/b", b.head[b.target_off .. b.target_off + b.target_len]);
    respondInline(b, no_content);
    try tickForResponse(r, client, no_content ++ no_content);

    client.close();
    try tickUntilNoConnections(r);
}

test "state_machine: pipelined requests past the read buffer are all answered" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    // The receive after accept waits on the socket. Then 24 requests of
    // about 1 KiB are all queued before the next tick: a read fills the
    // buffer and leaves the rest, with no readiness edge to come for it.
    const count = 24;
    const pad: [990]u8 = @splat('p');
    const request = "GET /p HTTP/1.1\r\nHost: t\r\nX-Pad: " ++ pad ++ "\r\n\r\n";
    comptime std.debug.assert(count * request.len > @import("../http.zig").max_head);
    const client = try TestClient.connect(m.api.relic_server_port(srv));
    try tickUntil(r, 3000, r, hasConnection);
    var out: [4]*ExchangeView = undefined;
    for (0..3) |_| _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
    for (0..count) |_| try client.writeAll(request);
    // Loopback can deliver a write after it returns.
    sleepMs(50);
    for (0..count) |_| {
        const v = try tickForExchange(r);
        try std.testing.expectEqualStrings("/p", v.head[v.target_off .. v.target_off + v.target_len]);
        respondInline(v, no_content);
    }
    const answers: [count * no_content.len]u8 = comptime answers: {
        var bytes: [count * no_content.len]u8 = undefined;
        for (0..count) |i| @memcpy(bytes[i * no_content.len ..][0..no_content.len], no_content);
        break :answers bytes;
    };
    try tickForResponse(r, client, &answers);

    client.close();
    try tickUntilNoConnections(r);
}

test "state_machine: an inline body arrives with its request" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    try client.writeAll("POST / HTTP/1.1\r\nHost: t\r\nContent-Length: 11\r\n\r\nhello");
    sleepMs(20);
    try client.writeAll(" world");
    const v = try tickForExchange(r);
    try std.testing.expectEqualStrings("hello world", v.body.?[0..@intCast(v.body_len)]);
    respondInline(v, no_content);
    try tickForResponse(r, client, no_content);

    client.close();
    try tickUntilNoConnections(r);
}

test "state_machine: a malformed head gets a 400 and the connection closes" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    try client.writeAll("GET / HTTP/1.1\nHost: t\r\n\r\n");
    try tickForResponse(r, client, "HTTP/1.1 400 Bad Request\r\nconnection: close\r\ncontent-length: 0\r\n\r\n");
    try tickUntilNoConnections(r);
}

test "state_machine: an abort drops the connection without a response" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    try client.writeAll("GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    const v = try tickForExchange(r);
    m.api.relic_abort(v);
    try tickUntilNoConnections(r);
}

fn isWatched(c: *Conn) bool {
    return c.watched and c.recv_busy;
}

test "state_machine: Dart's answer to a connection whose socket closed after the reset reached a watch goes nowhere" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    try client.writeAll("GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    const v = try tickForExchange(r);
    const c: *Conn = @fieldParentPtr("view", v);
    m.api.relic_watch(v);
    try tickUntil(r, 2000, c, isWatched);
    client.reset();
    // A tick that waits nothing ends with the close the reset brought
    // still queued in the loop: the socket is closed, and the connection
    // is not told until the next tick.
    var out: [4]*ExchangeView = undefined;
    const until = deadlineIn(2000);
    while (c.stage != .closed and nowMs() < until) {
        _ = m.api.relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(1);
    }
    try std.testing.expectEqual(Conn.Stage.closed, c.stage);
    try std.testing.expect(!c.socket_gone);

    respondInline(v, no_content);
    // What the next tick applies first, ahead of the close.
    r.loop.adoptThread();
    c.applyDart(r.loopNow());
    r.loop.releaseThread();
    try std.testing.expect(!c.send_busy);
    try std.testing.expectEqual(null, c.out_head);
    try tickUntilNoConnections(r);
}

test "state_machine: the start of a pipelined head that came with a watched request is read on by the watch's receive" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    try client.writeAll("GET /a HTTP/1.1\r\nHost: t\r\n\r\nG");
    const a = try tickForExchange(r);
    const c: *Conn = @fieldParentPtr("view", a);
    try std.testing.expectEqual(c.next_pos + 1, c.rend);
    m.api.relic_watch(a);
    try tickUntil(r, 2000, c, isWatched);
    // The head that starts with the G is not all in once /a is answered,
    // and the watch's receive is still in flight.
    respondInline(a, no_content);
    try tickForResponse(r, client, no_content);
    try client.writeAll("ET /b HTTP/1.1\r\nHost: t\r\n\r\n");
    const b = try tickForExchange(r);
    try std.testing.expectEqualStrings("/b", targetOf(b));
    respondInline(b, no_content);
    try tickForResponse(r, client, no_content);
}

test "state_machine: the inline body of a request pipelined behind a watched one arrives through the watch's receive" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    try client.writeAll("GET /a HTTP/1.1\r\nHost: t\r\n\r\nPOST /b HTTP/1.1\r\nHost: t\r\nContent-Length: 11\r\n\r\nhello");
    const a = try tickForExchange(r);
    const c: *Conn = @fieldParentPtr("view", a);
    m.api.relic_watch(a);
    try tickUntil(r, 2000, c, isWatched);
    // The rest of /b's body is not in once /a is answered, and the
    // watch's receive is still in flight.
    respondInline(a, no_content);
    try tickForResponse(r, client, no_content);
    try client.writeAll(" world");
    const b = try tickForExchange(r);
    try std.testing.expectEqualStrings("hello world", b.body.?[0..@intCast(b.body_len)]);
    respondInline(b, no_content);
    try tickForResponse(r, client, no_content);
}

test "state_machine: a request that comes in one write with the end of an inline body read by a watch's receive is answered" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    try client.writeAll("GET /a HTTP/1.1\r\nHost: t\r\n\r\nPOST /b HTTP/1.1\r\nHost: t\r\nContent-Length: 11\r\n\r\nhello");
    const a = try tickForExchange(r);
    const c: *Conn = @fieldParentPtr("view", a);
    m.api.relic_watch(a);
    try tickUntil(r, 2000, c, isWatched);
    respondInline(a, no_content);
    try tickForResponse(r, client, no_content);
    try client.writeAll(" worldGET /c HTTP/1.1\r\nHost: t\r\n\r\n");
    const b = try tickForExchange(r);
    try std.testing.expectEqualStrings("hello world", b.body.?[0..@intCast(b.body_len)]);
    respondInline(b, no_content);
    const after = try tickForExchange(r);
    try std.testing.expectEqualStrings("/c", targetOf(after));
    respondInline(after, no_content);
    try tickForResponse(r, client, no_content ++ no_content);
}

test "state_machine: the body timeout ends a streamed body that never comes, pipelined behind a watched request" {
    var options = test_options;
    options.max_inline_body = 16;
    options.body_timeout_ms = 50;
    const srv = try testBind(options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    try client.writeAll("GET /a HTTP/1.1\r\nHost: t\r\n\r\nPOST /b HTTP/1.1\r\nHost: t\r\nContent-Length: 64\r\n\r\n");
    const a = try tickForExchange(r);
    const c: *Conn = @fieldParentPtr("view", a);
    m.api.relic_watch(a);
    try tickUntil(r, 2000, c, isWatched);
    respondInline(a, no_content);
    const b = try tickForExchange(r);
    try std.testing.expect(b.bits.body_streamed);
    var into: [64]u8 = undefined;
    const body = try readStreamedBody(r, b, &into);
    try std.testing.expectEqual(2, body.status);
    try std.testing.expectEqual(0, body.len);
    m.api.relic_abort(b);
    try tickUntilNoConnections(r);
}

fn isReceivingInlineBody(r: *Reactor) bool {
    const c = (r.conns.items.len == 1 and r.conns.items[0] != null) and r.conns.items[0].?.stage == .body;
    return c and r.conns.items[0].?.recv_busy;
}

test "state_machine: a connection that closes while an inline body is received keeps the body's store until the receive is back" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    // A body over body_store_keep, of which only the first bytes come.
    try client.writeAll("POST / HTTP/1.1\r\nHost: t\r\nContent-Length: 200000\r\n\r\nhello");
    try tickUntil(r, 2000, r, isReceivingInlineBody);
    const c = r.conns.items[0].?;
    try std.testing.expect(c.body_store.capacity > @import("../http.zig").body_store_keep);

    // On io_uring and IOCP the kernel may write into the store until the
    // cancelled receive is back.
    r.loop.adoptThread();
    c.close();
    r.loop.releaseThread();
    try std.testing.expect(c.recv_busy);
    try std.testing.expect(c.body_store.capacity > 0);
    try tickUntilNoConnections(r);
}

const ChunkCount = struct { v: *ExchangeView, n: u32 };

fn isChunkWritten(count: ChunkCount) bool {
    return count.v.chunks_written >= count.n;
}

/// Writes chunks to the streamed response of `v`, one at a time, until
/// the send of one stays in flight, for a client that reads nothing.
/// Windows takes a send whole, of any size, while its socket holds
/// fewer than two unsent ones.
fn writeUntilStalled(r: *Reactor, v: *ExchangeView) !void {
    const len = 4 << 20;
    for (1..9) |n| {
        const chunk = m.api.relic_alloc(len).?;
        @memset(chunk[0..len], 'b');
        try std.testing.expect(m.api.relic_write_chunk(v, chunk, len));
        tickUntil(r, 200, ChunkCount{ .v = v, .n = @intCast(n) }, isChunkWritten) catch return;
    }
    return error.Timeout;
}

test "state_machine: a response whose send stalls past the write timeout keeps what it sends until the send is back" {
    var options = test_options;
    // Never, so the test fires the deadline itself.
    options.write_timeout_ms = 60_000;
    const srv = try testBind(options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    try client.writeAll("GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    const v = try tickForExchange(r);
    const c: *Conn = @fieldParentPtr("view", v);
    respondStream(v);
    try writeUntilStalled(r, v);
    try std.testing.expect(c.send_busy);

    // On io_uring and IOCP the kernel may read what goes out until the
    // cancelled send is back.
    r.loop.adoptThread();
    c.expire(c.tx_at);
    r.loop.releaseThread();
    try std.testing.expect(c.send_busy);
    try std.testing.expect(c.out_head != null);
    try std.testing.expectEqual(1, v.write_failed);
    m.api.relic_finish_stream(v, false);
    try tickUntilNoConnections(r);
}

fn isPeerGone(v: *ExchangeView) bool {
    return v.peer_gone != 0;
}

fn isWriteFailed(v: *ExchangeView) bool {
    return v.write_failed != 0;
}

test "state_machine: a watched request whose client resets the connection hears of it through peer_gone" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    try client.writeAll("GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    const v = try tickForExchange(r);
    const c: *Conn = @fieldParentPtr("view", v);
    m.api.relic_watch(v);
    try tickUntil(r, 2000, c, isWatched);
    client.reset();
    try tickUntil(r, 2000, v, isPeerGone);
    respondInline(v, no_content);
    try tickUntilNoConnections(r);
}

const stream_head = "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n";

/// Hands Dart's answer to `v`, `stream_head`, ahead of a body that
/// streams in chunks.
fn respondStream(v: *ExchangeView) void {
    const head_buf = m.api.relic_alloc(stream_head.len).?;
    @memcpy(head_buf[0..stream_head.len], stream_head);
    m.api.relic_respond_stream(v, head_buf, stream_head.len, stream_head.len, false, true);
}

test "state_machine: a streamed response to a watched request fails when the client resets the connection" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    try client.writeAll("GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    const v = try tickForExchange(r);
    const c: *Conn = @fieldParentPtr("view", v);
    m.api.relic_watch(v);
    try tickUntil(r, 2000, c, isWatched);
    respondStream(v);
    try tickForResponse(r, client, stream_head);
    client.reset();
    try tickUntil(r, 2000, v, isWriteFailed);
    try std.testing.expect(v.peer_gone != 0);
    m.api.relic_finish_stream(v, false);
    try tickUntilNoConnections(r);
}

test "state_machine: a streamed response Dart starts after the client reset the connection fails at once" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    try client.writeAll("GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    const v = try tickForExchange(r);
    const c: *Conn = @fieldParentPtr("view", v);
    m.api.relic_watch(v);
    try tickUntil(r, 2000, c, isWatched);
    client.reset();
    try tickUntil(r, 2000, v, isPeerGone);
    respondStream(v);
    try tickUntil(r, 2000, v, isWriteFailed);
    m.api.relic_finish_stream(v, false);
    try tickUntilNoConnections(r);
}

/// Ticks and takes the events, for up to two seconds, until one for `v`
/// comes.
fn tickForEvent(r: *Reactor, v: *ExchangeView) !void {
    var out: [4]*ExchangeView = undefined;
    var events: [16]usize = undefined;
    const until = deadlineIn(2000);
    while (nowMs() < until) {
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        const n = m.api.relic_reactor_events(r, &events, events.len);
        for (events[0..n]) |event| {
            if (event == @intFromPtr(v)) return;
        }
        sleepMs(1);
    }
    return error.NoEvent;
}

test "state_machine: a watch Dart asks for after the connection closed hears of it at once" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    try client.writeAll("GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    const v = try tickForExchange(r);
    const c: *Conn = @fieldParentPtr("view", v);
    r.loop.adoptThread();
    c.close();
    r.loop.releaseThread();
    try tickForEvent(r, v);
    try std.testing.expect(v.peer_gone != 0);
    m.api.relic_watch(v);
    try tickForEvent(r, v);
    respondInline(v, no_content);
    try tickUntilNoConnections(r);
}

fn isCreditSpent(c: *Conn) bool {
    return c.in_pending >= @import("../http.zig").in_credit and !c.recv_busy;
}

/// Writes chunks to the streamed response of `v`, one at a time, until a
/// send fails. On macOS the first send after the client's reset went
/// through in 2 of 60 runs, and the next one failed.
fn writeUntilFailed(r: *Reactor, v: *ExchangeView) !void {
    for (0..5) |_| {
        const chunk = m.api.relic_alloc(5).?;
        @memcpy(chunk[0..5], "hello");
        try std.testing.expect(m.api.relic_write_chunk(v, chunk, 5));
        tickUntil(r, 500, v, isWriteFailed) catch continue;
        return;
    }
    return error.Timeout;
}

test "state_machine: a streamed body Dart has not read ends short when the response it streams fails" {
    // zio logs the send that fails at once on IOCP as an error, and an
    // error in the log fails a test.
    if (zio.ev.backend == .iocp) return error.SkipZigTest;
    var options = test_options;
    options.max_inline_body = 16;
    const srv = try testBind(options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    try client.writeAll("POST / HTTP/1.1\r\nHost: t\r\nContent-Length: 1048576\r\n\r\n");
    // More than Dart's credit, so the read of the body stops.
    const sent = 300 * 1024;
    try writeLarge(client, sent);
    const v = try tickForExchange(r);
    const c: *Conn = @fieldParentPtr("view", v);
    try tickUntil(r, 2000, c, isCreditSpent);
    respondStream(v);
    try tickForResponse(r, client, stream_head);
    client.reset();
    try writeUntilFailed(r, v);
    const into = try std.testing.allocator.alloc(u8, sent);
    defer std.testing.allocator.free(into);
    const body = try readStreamedBody(r, v, into);
    try std.testing.expectEqual(2, body.status);
    m.api.relic_finish_stream(v, false);
    try tickUntilNoConnections(r);
}

test "state_machine: the idle timeout closes a connection that sends nothing" {
    var options = test_options;
    options.idle_timeout_ms = 50;
    const srv = try testBind(options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    try tickUntilNoConnections(r);
}

test "state_machine: a connection that arrives after a quiet time longer than the idle timeout still gets that long to send its request" {
    var options = test_options;
    options.idle_timeout_ms = 300;
    const srv = try testBind(options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    var out: [4]*ExchangeView = undefined;
    _ = m.api.relic_reactor_tick(r, 0, &out, out.len);
    sleepMs(600);
    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    // The reactor takes the connection in and sets its deadline.
    const taken_in = deadlineIn(100);
    while (nowMs() < taken_in) {
        _ = m.api.relic_reactor_tick(r, 1_000, &out, out.len);
        sleepMs(1);
    }
    try client.writeAll("GET /x HTTP/1.1\r\nHost: t\r\n\r\n");
    const v = try tickForExchange(r);
    respondInline(v, no_content);
    try tickForResponse(r, client, no_content);
}

test "state_machine: a tick that waits reports how long it took, and the reactor's clock moves on by at least that" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    // A tick with nothing in flight on the loop returns at once, so a
    // connection that sends nothing gives this one something to wait on.
    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    var out: [4]*ExchangeView = undefined;
    const taken_in = deadlineIn(2000);
    while (r.live == 0 and nowMs() < taken_in) {
        _ = m.api.relic_reactor_tick(r, 1_000, &out, out.len);
        sleepMs(1);
    }
    try std.testing.expectEqual(1, r.live);

    const before = m.api.relic_reactor_clock_us(r);
    _ = m.api.relic_reactor_tick(r, 20_000, &out, out.len);
    const took = m.api.relic_reactor_tick_us(r);
    try std.testing.expect(took >= 10_000);
    try std.testing.expect(m.api.relic_reactor_clock_us(r) - before >= took);
}

test "state_machine: the header timeout answers a slow head with a 408" {
    var options = test_options;
    options.header_timeout_ms = 50;
    const srv = try testBind(options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    try client.writeAll("GET / HTTP/1.1\r\n");
    try tickForResponse(r, client, "HTTP/1.1 408 Request Timeout\r\nconnection: close\r\ncontent-length: 0\r\n\r\n");
}

test "state_machine: a deadline the heap could not take is filed at the connection's next schedule" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    var r: Reactor = .{ .gpa = failing.allocator(), .server = undefined, .buffers_gpa = undefined };
    defer r.deadlines.deinit(r.gpa);
    var c: Conn = .{ .reactor = &r, .stream = undefined };
    c.rx_at = 1000;
    c.schedule();
    try std.testing.expectEqual(0, r.deadlines.count());

    failing.fail_index = std.math.maxInt(usize);
    c.schedule();

    try std.testing.expectEqual(1, r.deadlines.count());
}

test "state_machine: a stopped reactor closes its idle connections" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    var out: [4]*ExchangeView = undefined;
    const until = deadlineIn(2000);
    while (r.shared.idle.load(.monotonic) == 0 and nowMs() < until) {
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        sleepMs(1);
    }
    m.api.relic_reactor_stop(r);
    try tickUntilNoConnections(r);
}

test "state_machine: a destroy frees a connection whose request Dart has not taken" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    var destroyed = false;
    defer if (!destroyed) m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    try client.writeAll("GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    // Ticks that take no exchange leave the request on the ready list.
    var out: [1]*ExchangeView = undefined;
    const until = deadlineIn(2000);
    while (r.ready.isEmpty() and nowMs() < until) {
        _ = m.api.relic_reactor_tick(r, 10_000, &out, 0);
        sleepMs(1);
    }
    try std.testing.expect(!r.ready.isEmpty());

    // The testing allocator fails the test on what the destroy leaves.
    m.api.relic_reactor_destroy(r);
    destroyed = true;
}

/// The reactor's only connection, once the acceptor has handed it over.
/// The ticks take no exchange.
fn onlyConn(r: *Reactor) !*Conn {
    var out: [1]*ExchangeView = undefined;
    const until = deadlineIn(2000);
    while (nowMs() < until) {
        _ = m.api.relic_reactor_tick(r, 10_000, &out, 0);
        if (r.conns.items.len == 1) if (r.conns.items[0]) |c| return c;
        sleepMs(1);
    }
    return error.NoConnection;
}

const AtStage = struct { c: *Conn, stage: Conn.Stage };

fn isAtStage(at: AtStage) bool {
    return at.c.stage == at.stage;
}

fn isOutputWritten(c: *Conn) bool {
    return c.dart_out_head == null and c.out_head == null and !c.send_busy;
}

/// Sends frames from Dart's side of the WebSocket of `v`, one at a time,
/// until the send of one stays in flight, for a client that reads
/// nothing. Windows takes a send whole, of any size, while its socket
/// holds fewer than two unsent ones.
fn sendUntilStalled(r: *Reactor, v: *ExchangeView) !void {
    const c: *Conn = @fieldParentPtr("view", v);
    const frame = try std.testing.allocator.alloc(u8, 4 << 20);
    defer std.testing.allocator.free(frame);
    @memset(frame, 'b');
    for (0..8) |_| {
        try sendFromDart(v, 2, frame);
        tickUntil(r, 200, c, isOutputWritten) catch return;
    }
    return error.Timeout;
}

/// Brings one connection to `stage`, then destroys its reactor as a
/// forced close does: Dart aborts the exchange it holds, and the destroy
/// follows with no tick between. The testing allocator fails the test on
/// what the destroy leaves. The switch has no else, so a stage added to
/// Conn.Stage does not compile until it has a case here.
fn destroyAt(stage: Conn.Stage) !void {
    var options = test_options;
    // A body over 16 bytes is streamed.
    options.max_inline_body = 16;
    // Only a server with a certificate runs a handshake.
    const pem = testPem(test_certs.chain, test_certs.key);
    const srv = if (stage == .handshake) try testBindTls(options, &pem) else try testBind(options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    var destroyed = false;
    defer if (!destroyed) m.api.relic_reactor_destroy(r);
    const client = try TestClient.connect(m.api.relic_server_port(srv));
    var connected = true;
    defer if (connected) client.close();
    const c = try onlyConn(r);

    const get = "GET / HTTP/1.1\r\nHost: t\r\n\r\n";
    // The exchange Dart holds when the destroy comes.
    var held: ?*ExchangeView = null;
    switch (stage) {
        .idle => {},
        // The head of a handshake record, with none of its body.
        .handshake => try client.writeAll(&.{ 0x16, 0x03, 0x01 }),
        .head => try client.writeAll("GET / HTTP/1.1\r\n"),
        .body => try client.writeAll("POST / HTTP/1.1\r\nHost: t\r\nContent-Length: 8\r\n\r\nhi"),
        .pending => {
            try client.writeAll(get);
            held = try tickForExchange(r);
        },
        .writing => {
            try client.writeAll(get);
            held = try tickForExchange(r);
            respondStream(held.?);
        },
        .discarding => {
            // Two bytes of a streamed body, which Dart answers unread.
            try client.writeAll("POST / HTTP/1.1\r\nHost: t\r\nContent-Length: 64\r\n\r\nhi");
            respondInline(try tickForExchange(r), no_content);
        },
        .lingering => {
            // An unread chunked body ends the connection after the
            // response.
            try client.writeAll("POST / HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nhi\r\n");
            respondInline(try tickForExchange(r), no_content);
        },
        .upgrading => {
            try client.writeAll(upgrade_request ++ "Content-Length: 64\r\n\r\nhi");
            held = try tickForExchange(r);
            upgradeTo(held.?, false);
        },
        .taken => {
            try client.writeAll(get);
            held = try tickForExchange(r);
            m.api.relic_hijack(held.?);
        },
        .ending => {
            // Dart aborts a WebSocket over output the client does not
            // read.
            try client.writeAll(upgrade_request ++ "\r\n");
            const v = try tickForExchange(r);
            upgradeTo(v, false);
            try tickForResponse(r, client, switching_head);
            try sendUntilStalled(r, v);
            m.api.relic_abort(v);
            try tickUntil(r, 2000, AtStage{ .c = c, .stage = .ending }, isAtStage);
            // For a client that stays, the destroy waits out
            // last_write_wait_ms.
            client.reset();
            connected = false;
        },
        .draining => {
            // A message in two frames that Dart has not taken, then the
            // peer's close.
            try client.writeAll(upgrade_request ++ "\r\n");
            held = try tickForExchange(r);
            upgradeTo(held.?, false);
            try tickForResponse(r, client, switching_head);
            try sendFrame(client, 1, "left ", false);
            try sendFrame(client, 0, "for Dart", true);
            try sendFrame(client, 8, &.{ 0x03, 0xe8 }, true);
        },
        .closing => {
            // The close waits for what the idle connection has in flight.
            r.loop.adoptThread();
            c.close();
            r.loop.releaseThread();
        },
        .closed => {
            try client.writeAll(get);
            held = try tickForExchange(r);
            m.api.relic_watch(held.?);
            try tickUntil(r, 2000, c, isWatched);
            client.reset();
            connected = false;
        },
    }
    try tickUntil(r, 2000, AtStage{ .c = c, .stage = stage }, isAtStage);

    if (held) |v| m.api.relic_abort(v);
    m.api.relic_reactor_destroy(r);
    destroyed = true;
}

test "state_machine: a destroy frees a connection that waits for a request" {
    try destroyAt(.idle);
}

test "state_machine: a destroy frees a connection that is in its TLS handshake" {
    try destroyAt(.handshake);
}

test "state_machine: a destroy frees a connection that is reading a head" {
    try destroyAt(.head);
}

test "state_machine: a destroy frees a connection that is reading an inline body" {
    try destroyAt(.body);
}

test "state_machine: a destroy frees a connection whose request Dart holds" {
    try destroyAt(.pending);
}

test "state_machine: a destroy frees a connection whose response is going out" {
    try destroyAt(.writing);
}

test "state_machine: a destroy frees a connection that drops the rest of an unread body" {
    try destroyAt(.discarding);
}

test "state_machine: a destroy frees a connection that lingers on its close" {
    try destroyAt(.lingering);
}

test "state_machine: a destroy frees a connection that drops an unread body before its 101" {
    try destroyAt(.upgrading);
}

test "state_machine: a destroy frees a connection Dart took over" {
    try destroyAt(.taken);
}

test "state_machine: a destroy frees a connection Dart took over and ended with output queued" {
    try destroyAt(.ending);
}

test "state_machine: a destroy frees a WebSocket that ended with a message Dart has not taken" {
    try destroyAt(.draining);
}

test "state_machine: a destroy frees a connection that waits for its close" {
    try destroyAt(.closing);
}

test "state_machine: a destroy frees a connection whose socket closed while Dart holds its request" {
    try destroyAt(.closed);
}

test "state_machine: a server whose slots are all taken refuses another reactor" {
    var options = test_options;
    options.reactor_capacity = 1;
    const srv = try testBind(options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    try std.testing.expectEqual(null, m.api.relic_reactor_create(srv, 1));
}

/// Ticks and takes the streamed body's chunks until its last one, for up
/// to three seconds. Returns the bytes and the last chunk's status.
fn readStreamedBody(r: *Reactor, v: *ExchangeView, into: []u8) !struct { len: usize, status: u8 } {
    var out: [4]*ExchangeView = undefined;
    var got: usize = 0;
    const until = deadlineIn(3000);
    while (nowMs() < until) {
        var data: ?[*]u8 = null;
        var len: usize = 0;
        var status: u8 = 0;
        while (m.api.relic_read_chunk(v, &data, &len, &status) == 1) {
            if (data) |p| {
                @memcpy(into[got..][0..len], p[0..len]);
                got += len;
                m.api.relic_free(p, len);
            }
            if (status != 0) return .{ .len = got, .status = status };
        }
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        sleepMs(1);
    }
    return error.NoEnd;
}

fn writeLarge(client: TestClient, total: usize) !void {
    var block: [4096]u8 = undefined;
    for (&block, 0..) |*b, i| b.* = @truncate(i);
    var left = total;
    while (left > 0) {
        const n = @min(left, block.len);
        try client.writeAll(block[0..n]);
        left -= n;
    }
}

test "state_machine: a streamed body of known length reaches Dart in chunks, whole" {
    var options = test_options;
    options.max_inline_body = 16;
    const srv = try testBind(options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    const total = 300 * 1024;
    try client.writeAll("POST / HTTP/1.1\r\nHost: t\r\nContent-Length: 307200\r\n\r\n");
    const writer = try std.Thread.spawn(.{}, writeLarge, .{ client, total });
    defer writer.join();
    const v = try tickForExchange(r);
    try std.testing.expect(v.bits.body_streamed);
    const into = try std.testing.allocator.alloc(u8, total);
    defer std.testing.allocator.free(into);
    const body = try readStreamedBody(r, v, into);
    try std.testing.expectEqual(1, body.status);
    try std.testing.expectEqual(total, body.len);
    for (into, 0..) |b, i| try std.testing.expectEqual(@as(u8, @truncate(i % 4096)), b);
    respondInline(v, no_content);
    try tickForResponse(r, client, no_content);
}

test "state_machine: a chunked body reaches Dart whole and the next request follows" {
    var options = test_options;
    options.max_inline_body = 16;
    const srv = try testBind(options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    try client.writeAll("POST / HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n7\r\n, world\r\n0\r\n\r\nGET /next HTTP/1.1\r\nHost: t\r\n\r\n");
    const v = try tickForExchange(r);
    var into: [64]u8 = undefined;
    const body = try readStreamedBody(r, v, &into);
    try std.testing.expectEqual(1, body.status);
    try std.testing.expectEqualStrings("hello, world", into[0..body.len]);
    respondInline(v, no_content);
    const next = try tickForExchange(r);
    try std.testing.expectEqualStrings("/next", next.head[next.target_off .. next.target_off + next.target_len]);
    respondInline(next, no_content);
    try tickForResponse(r, client, no_content ++ no_content);
}

/// Ticks and takes the chunks of a hijacked connection until `into` is
/// full, for up to three seconds. Returns what it took.
fn readRaw(r: *Reactor, v: *ExchangeView, into: []u8) ![]const u8 {
    var out: [4]*ExchangeView = undefined;
    var got: usize = 0;
    const until = deadlineIn(3000);
    while (got < into.len and nowMs() < until) {
        var data: ?[*]u8 = null;
        var len: usize = 0;
        var status: u8 = 0;
        while (m.api.relic_read_chunk(v, &data, &len, &status) == 1) {
            if (data) |p| {
                defer m.api.relic_free(p, len);
                if (got + len > into.len) return error.TooMuch;
                @memcpy(into[got..][0..len], p[0..len]);
                got += len;
            }
            if (status != 0) return error.Ended;
        }
        if (got == into.len) break;
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        sleepMs(1);
    }
    return into[0..got];
}

/// Ticks until a hijacked connection's stream ends, for up to three
/// seconds. Returns the status of its last chunk.
fn readRawEnd(r: *Reactor, v: *ExchangeView) !u8 {
    var out: [4]*ExchangeView = undefined;
    const until = deadlineIn(3000);
    while (nowMs() < until) {
        var data: ?[*]u8 = null;
        var len: usize = 0;
        var status: u8 = 0;
        while (m.api.relic_read_chunk(v, &data, &len, &status) == 1) {
            if (data) |p| m.api.relic_free(p, len);
            if (status != 0) return status;
        }
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        sleepMs(1);
    }
    return error.NoEnd;
}

/// Ticks until the reactor posts the last event of `v`, for up to three
/// seconds. The view is dead once it has.
fn tickForLastEvent(r: *Reactor, v: *ExchangeView) !void {
    var out: [4]*ExchangeView = undefined;
    var events: [16]usize = undefined;
    const until = deadlineIn(3000);
    while (nowMs() < until) {
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        const n = m.api.relic_reactor_events(r, &events, events.len);
        for (events[0..n]) |event| {
            if (event == @intFromPtr(v) | 1) return;
        }
        sleepMs(1);
    }
    return error.NoLastEvent;
}

/// Hands `bytes` to Dart's side of a hijacked connection.
fn writeRaw(v: *ExchangeView, bytes: []const u8) !void {
    const buf = m.api.relic_alloc(bytes.len).?;
    @memcpy(buf[0..bytes.len], bytes);
    try std.testing.expect(m.api.relic_write_chunk(v, buf, bytes.len));
}

/// Reads until `buf` is full or nothing more arrives for a while, for a
/// reactor that is destroyed. Returns what it read.
fn readAfterDestroy(client: TestClient, buf: []u8) ![]u8 {
    var total: usize = 0;
    const until = deadlineIn(2000);
    while (total < buf.len and nowMs() < until) {
        total += try client.readSome(buf[total..]);
        sleepMs(1);
    }
    return buf[0..total];
}

test "state_machine: a hijacked connection carries bytes both ways and ends once Dart closes its sink" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    // The channel starts right behind the request.
    try client.writeAll("GET /raw HTTP/1.1\r\nHost: t\r\n\r\nping");
    const v = try tickForExchange(r);
    m.api.relic_hijack(v);
    var into: [4]u8 = undefined;
    try std.testing.expectEqualStrings("ping", try readRaw(r, v, &into));
    try client.writeAll("again");
    var more: [5]u8 = undefined;
    try std.testing.expectEqualStrings("again", try readRaw(r, v, &more));

    try writeRaw(v, "pong");
    m.api.relic_finish_stream(v, true);
    try tickForResponse(r, client, "pong");
    try tickForLastEvent(r, v);
    try tickUntilNoConnections(r);
}

test "state_machine: a hijacked connection hands Dart the peer's EOF and ends on Dart's abort" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    try client.writeAll("GET /raw HTTP/1.1\r\nHost: t\r\n\r\n");
    const v = try tickForExchange(r);
    m.api.relic_hijack(v);
    client.close();
    try std.testing.expectEqual(1, try readRawEnd(r, v));

    m.api.relic_abort(v);
    try tickForLastEvent(r, v);
    try tickUntilNoConnections(r);
}

test "state_machine: a destroy right after Dart closed a hijacked sink still writes what it queued" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    var destroyed = false;
    defer if (!destroyed) m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    try client.writeAll("GET /raw HTTP/1.1\r\nHost: t\r\n\r\n");
    const v = try tickForExchange(r);
    m.api.relic_hijack(v);
    var out: [4]*ExchangeView = undefined;
    _ = m.api.relic_reactor_tick(r, 0, &out, out.len);

    // Two writes and the sink's close, and the destroy before a tick.
    try writeRaw(v, "hi");
    try writeRaw(v, "there");
    m.api.relic_finish_stream(v, true);
    m.api.relic_reactor_destroy(r);
    destroyed = true;

    var got: [16]u8 = undefined;
    try std.testing.expectEqualStrings("hithere", try readAfterDestroy(client, got[0.."hithere".len]));
}

/// A WebSocket handshake, with the sample key of RFC 6455 1.3.
const upgrade_request = "GET / HTTP/1.1\r\nHost: t\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
    "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n";

/// The 101 a test hands over for Dart.
const switching_head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n";

/// Makes the exchange a WebSocket, as Dart does, with `switching_head`
/// and permessage-deflate when `deflate`.
fn upgradeTo(v: *ExchangeView, deflate: bool) void {
    const head = m.api.relic_alloc(switching_head.len).?;
    @memcpy(head[0..switching_head.len], switching_head);
    m.api.relic_ws_upgrade(v, head, switching_head.len, 1 << 16, @intFromBool(deflate), 15, 15, 6, 0);
}

/// Connects, upgrades, and ticks until the client has the 101.
fn openWebSocket(r: *Reactor, srv: *Server, deflate: bool) !struct { client: TestClient, v: *ExchangeView } {
    const client = try TestClient.connect(m.api.relic_server_port(srv));
    errdefer client.close();
    try client.writeAll(upgrade_request ++ "\r\n");
    const v = try tickForExchange(r);
    upgradeTo(v, deflate);
    try tickForResponse(r, client, switching_head);
    inbox = .{};
    return .{ .client = client, .v = v };
}

/// A masked client frame with `payload`, written into `buf`.
fn clientFrame(buf: []u8, opcode: u8, payload: []const u8, fin: bool) []const u8 {
    const mask = [4]u8{ 0x37, 0xfa, 0x21, 0x3d };
    buf[0] = @as(u8, if (fin) 0x80 else 0) | opcode;
    var at: usize = 2;
    if (payload.len < 126) {
        buf[1] = 0x80 | @as(u8, @intCast(payload.len));
    } else {
        buf[1] = 0x80 | 126;
        std.mem.writeInt(u16, buf[2..4], @intCast(payload.len), .big);
        at = 4;
    }
    @memcpy(buf[at..][0..4], &mask);
    at += 4;
    for (payload, 0..) |b, i| buf[at + i] = b ^ mask[i & 3];
    return buf[0 .. at + payload.len];
}

/// Appends a masked client frame with `payload` to `frames`.
fn appendFrame(frames: *std.ArrayListUnmanaged(u8), opcode: u8, payload: []const u8, fin: bool) !void {
    const buf = try frames.addManyAsSlice(std.testing.allocator, 8 + payload.len);
    const frame = clientFrame(buf, opcode, payload, fin);
    frames.shrinkRetainingCapacity(frames.items.len - buf.len + frame.len);
}

/// Ticks until relic_ws_read gives a message of `kind` with `bytes`.
fn expectMessage(r: *Reactor, v: *ExchangeView, kind: u8, bytes: []const u8) !void {
    const into = try std.testing.allocator.alloc(u8, 1 << 16);
    defer std.testing.allocator.free(into);
    const message = try tickForMessage(r, v, into);
    try std.testing.expectEqual(kind, message.kind);
    try std.testing.expectEqualSlices(u8, bytes, message.bytes);
}

/// Writes a masked client frame with `payload`.
fn sendFrame(client: TestClient, opcode: u8, payload: []const u8, fin: bool) !void {
    var buf: [6 + 125]u8 = undefined;
    try client.writeAll(clientFrame(&buf, opcode, payload, fin));
}

/// The records relic_ws_read left in place that tickForMessage has yet
/// to give out. A copy, since a tick may reuse the bytes they were in.
const Inbox = struct {
    bytes: [@import("../http.zig").max_head]u8 = undefined,
    at: usize = 0,
    len: usize = 0,
};
var inbox: Inbox = .{};

/// Ticks until relic_ws_read gives a message, for up to three seconds,
/// and copies it into `into`.
fn tickForMessage(r: *Reactor, v: *ExchangeView, into: []u8) !struct { kind: u8, bytes: []u8 } {
    var out: [4]*ExchangeView = undefined;
    const until = deadlineIn(3000);
    while (nowMs() < until) {
        if (inbox.at < inbox.len) {
            const record = inbox.bytes[inbox.at..inbox.len];
            const len = std.mem.readInt(u32, record[2..6], .little);
            @memcpy(into[0..len], record[record[1]..][0..len]);
            inbox.at += record[1] + len;
            return .{ .kind = record[0], .bytes = into[0..len] };
        }
        var data: ?[*]u8 = null;
        var len: usize = 0;
        var kind: u8 = 0;
        switch (m.api.relic_ws_read(v, &data, &len, &kind)) {
            1 => {
                if (data) |p| {
                    defer m.api.relic_free(p, len);
                    @memcpy(into[0..len], p[0..len]);
                }
                return .{ .kind = kind, .bytes = into[0..len] };
            },
            2 => {
                @memcpy(inbox.bytes[0..len], data.?[0..len]);
                inbox.at = 0;
                inbox.len = len;
                continue;
            },
            else => {},
        }
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        sleepMs(1);
    }
    return error.NoMessage;
}

/// Hands Dart's side of a WebSocket a frame with `payload`.
fn sendFromDart(v: *ExchangeView, opcode: u8, payload: []const u8) !void {
    try std.testing.expect(m.api.relic_ws_send(v, payload.ptr, payload.len, opcode));
}

test "state_machine: a WebSocket hands Dart the peer's message and frames what Dart sends" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const ws = try openWebSocket(r, srv, false);
    try sendFrame(ws.client, 1, "tick", true);
    var into: [16]u8 = undefined;
    const message = try tickForMessage(r, ws.v, &into);
    try std.testing.expectEqual(1, message.kind);
    try std.testing.expectEqualStrings("tick", message.bytes);
    try sendFromDart(ws.v, 1, "tock");
    try tickForResponse(r, ws.client, &.{ 0x81, 4, 't', 'o', 'c', 'k' });

    // A drop without a close frame.
    ws.client.close();
    try std.testing.expectEqual(5, (try tickForMessage(r, ws.v, &into)).kind);
    try tickForLastEvent(r, ws.v);
    try tickUntilNoConnections(r);
}

test "state_machine: a WebSocket hands Dart each message of a peer that waits for the answer to the one before" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const ws = try openWebSocket(r, srv, false);
    var into: [16]u8 = undefined;
    for (0..32) |_| {
        try sendFrame(ws.client, 1, "tick", true);
        try std.testing.expectEqualStrings("tick", (try tickForMessage(r, ws.v, &into)).bytes);
        try sendFromDart(ws.v, 1, "tock");
        try tickForResponse(r, ws.client, &.{ 0x81, 4, 't', 'o', 'c', 'k' });
    }

    ws.client.close();
    try std.testing.expectEqual(5, (try tickForMessage(r, ws.v, &into)).kind);
    try tickForLastEvent(r, ws.v);
    try tickUntilNoConnections(r);
}

test "state_machine: a WebSocket keeps the run of a frame it sent for the next frame, until it gives its buffers back" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const ws = try openWebSocket(r, srv, false);
    defer ws.client.close();
    const c: *Conn = @fieldParentPtr("view", ws.v);
    var out: [4]*ExchangeView = undefined;
    var kept: [2]*anyopaque = undefined;
    for (&kept) |*spare| {
        try sendFrame(ws.client, 1, "tick", true);
        try expectMessage(r, ws.v, 1, "tick");
        try sendFromDart(ws.v, 1, "tock");
        try tickForResponse(r, ws.client, &.{ 0x81, 4, 't', 'o', 'c', 'k' });
        const until = deadlineIn(2000);
        while (c.web_socket.?.run_spare == null and nowMs() < until) {
            _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
            sleepMs(1);
        }
        spare.* = c.web_socket.?.run_spare orelse return error.NoSpareRun;
    }
    try std.testing.expectEqual(kept[0], kept[1]);

    const until = deadlineIn(3000);
    while (c.buffers != null and nowMs() < until) {
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        sleepMs(5);
    }
    try std.testing.expect(c.buffers == null);
    try std.testing.expect(c.web_socket.?.run_spare == null);
    m.api.relic_abort(ws.v);
    try tickForLastEvent(r, ws.v);
}

test "state_machine: a WebSocket sends the frames Dart hands over between two ticks whole and in order" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const ws = try openWebSocket(r, srv, false);
    const long: [200]u8 = @splat('x');
    try sendFromDart(ws.v, 1, "one");
    try std.testing.expect(m.api.relic_ws_send(ws.v, null, 0, 2));
    try sendFromDart(ws.v, 1, &long);
    try sendFromDart(ws.v, 2, "two");
    try tickForResponse(r, ws.client, [_]u8{ 0x81, 3 } ++ "one" ++ [_]u8{ 0x82, 0 } ++
        [_]u8{ 0x81, 126, 0, 200 } ++ long ++ [_]u8{ 0x82, 3 } ++ "two");

    var into: [16]u8 = undefined;
    ws.client.close();
    try std.testing.expectEqual(5, (try tickForMessage(r, ws.v, &into)).kind);
    try tickForLastEvent(r, ws.v);
    try tickUntilNoConnections(r);
}

test "state_machine: a WebSocket sends a burst of 402 small frames from Dart, a 5000 byte one among them, whole and in order" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const ws = try openWebSocket(r, srv, false);
    const gpa = std.testing.allocator;
    var expected: std.ArrayListUnmanaged(u8) = .empty;
    defer expected.deinit(gpa);
    const big: [5000]u8 = @splat('b');
    for (0..402) |i| {
        if (i == 400) {
            try sendFromDart(ws.v, 2, &big);
            try expected.appendSlice(gpa, &.{ 0x82, 126, 5000 >> 8, 5000 & 0xff });
            try expected.appendSlice(gpa, &big);
        }
        var text: [9]u8 = undefined;
        _ = try std.fmt.bufPrint(&text, "frame {d:0>3}", .{i});
        try sendFromDart(ws.v, 1, &text);
        try expected.appendSlice(gpa, &.{ 0x81, text.len });
        try expected.appendSlice(gpa, &text);
    }
    try tickForBytes(r, ws.client, expected.items);

    var into: [16]u8 = undefined;
    ws.client.close();
    try std.testing.expectEqual(5, (try tickForMessage(r, ws.v, &into)).kind);
    try tickForLastEvent(r, ws.v);
    try tickUntilNoConnections(r);
}

test "state_machine: a WebSocket hands Dart the messages of one write in order, with a ping, a fragmented one and one of 20000 bytes among them" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const ws = try openWebSocket(r, srv, false);
    defer ws.client.close();
    var frames: std.ArrayListUnmanaged(u8) = .empty;
    defer frames.deinit(std.testing.allocator);
    const big: [20000]u8 = @splat('b');
    try appendFrame(&frames, 1, "one", true);
    try appendFrame(&frames, 2, "", true);
    try appendFrame(&frames, 9, "p", true);
    try appendFrame(&frames, 1, "two", true);
    try appendFrame(&frames, 1, "he", false);
    try appendFrame(&frames, 0, "llo", true);
    try appendFrame(&frames, 2, "three", true);
    try appendFrame(&frames, 2, &big, true);
    try appendFrame(&frames, 1, "four", true);
    try ws.client.writeAll(frames.items);

    try expectMessage(r, ws.v, 1, "one");
    try expectMessage(r, ws.v, 2, "");
    try expectMessage(r, ws.v, 1, "two");
    try expectMessage(r, ws.v, 1, "hello");
    try expectMessage(r, ws.v, 2, "three");
    try expectMessage(r, ws.v, 2, &big);
    try expectMessage(r, ws.v, 1, "four");
    try tickForResponse(r, ws.client, &.{ 0x8a, 1, 'p' });
    m.api.relic_abort(ws.v);
    try tickForLastEvent(r, ws.v);
}

test "state_machine: a WebSocket posts one event for the 16 messages of one write, and one relic_ws_read gives them all" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const ws = try openWebSocket(r, srv, false);
    defer ws.client.close();
    var frames: std.ArrayListUnmanaged(u8) = .empty;
    defer frames.deinit(std.testing.allocator);
    for (0..16) |i| try appendFrame(&frames, 1, &.{ 'a' + @as(u8, @intCast(i)), '!' }, true);
    try ws.client.writeAll(frames.items);

    var out: [4]*ExchangeView = undefined;
    var events: [16]usize = undefined;
    var posted: u32 = 0;
    const until = deadlineIn(2000);
    while (posted == 0 and nowMs() < until) {
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        posted = m.api.relic_reactor_events(r, &events, events.len);
        sleepMs(1);
    }
    try std.testing.expectEqualSlices(usize, &.{@intFromPtr(ws.v)}, events[0..posted]);

    var data: ?[*]u8 = null;
    var len: usize = 0;
    var kind: u8 = 0;
    try std.testing.expectEqual(2, m.api.relic_ws_read(ws.v, &data, &len, &kind));
    var expected: [16 * 8]u8 = undefined;
    for (0..16) |i| expected[i * 8 ..][0..8].* = .{ 1, 6, 2, 0, 0, 0, 'a' + @as(u8, @intCast(i)), '!' };
    try std.testing.expectEqualSlices(u8, &expected, data.?[0..len]);
    try std.testing.expectEqual(0, m.api.relic_ws_read(ws.v, &data, &len, &kind));
    m.api.relic_abort(ws.v);
    try tickForLastEvent(r, ws.v);
}

test "state_machine: a WebSocket hands Dart the messages before a text that is not UTF-8, then the 1007 it failed with" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const ws = try openWebSocket(r, srv, false);
    defer ws.client.close();
    var frames: std.ArrayListUnmanaged(u8) = .empty;
    defer frames.deinit(std.testing.allocator);
    try appendFrame(&frames, 1, "fine", true);
    try appendFrame(&frames, 2, &.{ 0xff, 0xfe }, true);
    // Unmasked a second time, these bytes read as the text "Vz".
    try appendFrame(&frames, 1, &.{ 'a', 0x80 }, true);
    try appendFrame(&frames, 1, "never", true);
    try ws.client.writeAll(frames.items);

    try expectMessage(r, ws.v, 1, "fine");
    try expectMessage(r, ws.v, 2, &.{ 0xff, 0xfe });
    try expectMessage(r, ws.v, 4, [_]u8{ 0x03, 0xef } ++ "Text is not valid UTF-8");
    try tickForResponse(r, ws.client, [_]u8{ 0x88, 25, 0x03, 0xef } ++ "Text is not valid UTF-8");
    try tickForLastEvent(r, ws.v);
    try tickUntilNoConnections(r);
}

test "state_machine: a WebSocket fails a text that is not UTF-8 with 1007 and hands Dart nothing of it" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const ws = try openWebSocket(r, srv, false);
    defer ws.client.close();
    // Unmasked a second time, these bytes read as the text "Vz".
    try sendFrame(ws.client, 1, &.{ 'a', 0x80 }, true);

    try expectMessage(r, ws.v, 4, [_]u8{ 0x03, 0xef } ++ "Text is not valid UTF-8");
    try tickForResponse(r, ws.client, [_]u8{ 0x88, 25, 0x03, 0xef } ++ "Text is not valid UTF-8");
    try tickForLastEvent(r, ws.v);
    try tickUntilNoConnections(r);
}

test "state_machine: a WebSocket hands Dart the messages before the peer's close in one write, then the close" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const ws = try openWebSocket(r, srv, false);
    defer ws.client.close();
    var frames: std.ArrayListUnmanaged(u8) = .empty;
    defer frames.deinit(std.testing.allocator);
    try appendFrame(&frames, 1, "last", true);
    try appendFrame(&frames, 2, "words", true);
    try appendFrame(&frames, 8, &.{ 0x03, 0xe8 }, true);
    try ws.client.writeAll(frames.items);

    try expectMessage(r, ws.v, 1, "last");
    try expectMessage(r, ws.v, 2, "words");
    try expectMessage(r, ws.v, 3, &.{ 0x03, 0xe8 });
    try tickForResponse(r, ws.client, &.{ 0x88, 2, 0x03, 0xe8 });
    try tickForLastEvent(r, ws.v);
    try tickUntilNoConnections(r);
}

test "state_machine: a WebSocket hands Dart a message whose frame comes in two writes, between the ones around it" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const ws = try openWebSocket(r, srv, false);
    defer ws.client.close();
    var frames: std.ArrayListUnmanaged(u8) = .empty;
    defer frames.deinit(std.testing.allocator);
    try appendFrame(&frames, 1, "whole", true);
    const cut = frames.items.len + 9;
    try appendFrame(&frames, 1, "in two writes", true);
    try appendFrame(&frames, 2, "after", true);

    try ws.client.writeAll(frames.items[0..cut]);
    try expectMessage(r, ws.v, 1, "whole");
    try ws.client.writeAll(frames.items[cut..]);
    try expectMessage(r, ws.v, 1, "in two writes");
    try expectMessage(r, ws.v, 2, "after");
    m.api.relic_abort(ws.v);
    try tickForLastEvent(r, ws.v);
}

test "state_machine: a WebSocket hands Dart the 3000 messages of one burst in order" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const ws = try openWebSocket(r, srv, false);
    defer ws.client.close();
    var frames: std.ArrayListUnmanaged(u8) = .empty;
    defer frames.deinit(std.testing.allocator);
    var text: [12]u8 = undefined;
    for (0..3000) |i| {
        _ = try std.fmt.bufPrint(&text, "message {d:0>4}", .{i});
        try appendFrame(&frames, if (i % 3 == 0) 2 else 1, &text, true);
    }
    try ws.client.writeAll(frames.items);

    for (0..3000) |i| {
        _ = try std.fmt.bufPrint(&text, "message {d:0>4}", .{i});
        try expectMessage(r, ws.v, if (i % 3 == 0) 2 else 1, &text);
    }
    m.api.relic_abort(ws.v);
    try tickForLastEvent(r, ws.v);
}

test "state_machine: a WebSocket answers a ping between the fragments of a message, then hands Dart the message whole" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const ws = try openWebSocket(r, srv, false);
    defer ws.client.close();
    try sendFrame(ws.client, 1, "hello ", false);
    try sendFrame(ws.client, 9, "p", true);
    try sendFrame(ws.client, 0, "world", true);
    try tickForResponse(r, ws.client, &.{ 0x8a, 1, 'p' });
    var into: [16]u8 = undefined;
    const message = try tickForMessage(r, ws.v, &into);
    try std.testing.expectEqual(1, message.kind);
    try std.testing.expectEqualStrings("hello world", message.bytes);
    m.api.relic_abort(ws.v);
    try tickForLastEvent(r, ws.v);
}

test "state_machine: a WebSocket echoes the code of the peer's close, hands Dart the close, and ends" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const ws = try openWebSocket(r, srv, false);
    defer ws.client.close();
    try sendFrame(ws.client, 8, &.{ 0x0f, 0xa0, 'b', 'y', 'e' }, true);
    var into: [16]u8 = undefined;
    const message = try tickForMessage(r, ws.v, &into);
    try std.testing.expectEqual(3, message.kind);
    try std.testing.expectEqualSlices(u8, &.{ 0x0f, 0xa0, 'b', 'y', 'e' }, message.bytes);
    try tickForResponse(r, ws.client, &.{ 0x88, 2, 0x0f, 0xa0 });
    try tickForLastEvent(r, ws.v);
    try tickUntilNoConnections(r);
}

test "state_machine: an upgrade drops the rest of a body Dart did not read before the 101" {
    var options = test_options;
    options.max_inline_body = 1024;
    const srv = try testBind(options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    const body: [32 << 10]u8 = @splat(0);
    try client.writeAll(upgrade_request ++ "Content-Length: 32768\r\n\r\n");
    try client.writeAll(body[0 .. 4 << 10]);
    const v = try tickForExchange(r);
    upgradeTo(v, false);
    var out: [4]*ExchangeView = undefined;
    _ = m.api.relic_reactor_tick(r, 0, &out, out.len);

    // The rest of the body, then a ping with no payload.
    try client.writeAll(body[4 << 10 ..]);
    try sendFrame(client, 9, "", true);
    try tickForResponse(r, client, switching_head ++ [_]u8{ 0x8a, 0 });
    m.api.relic_abort(v);
    try tickForLastEvent(r, v);
}

test "state_machine: an upgrade whose chunked body has not ended closes without the 101" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    try client.writeAll(upgrade_request ++ "Transfer-Encoding: chunked\r\n\r\n2\r\nhi\r\n");
    const v = try tickForExchange(r);
    upgradeTo(v, false);
    try tickForLastEvent(r, v);
    try tickUntilNoConnections(r);
    var got: [switching_head.len]u8 = undefined;
    try std.testing.expectEqual(0, try client.readSome(&got));
}

test "state_machine: a WebSocket with nothing to read gives its buffers back and takes them for the next frame" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const ws = try openWebSocket(r, srv, false);
    defer ws.client.close();
    const c: *Conn = @fieldParentPtr("view", ws.v);
    var out: [4]*ExchangeView = undefined;
    const until = deadlineIn(3000);
    while (c.buffers != null and nowMs() < until) {
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        sleepMs(5);
    }
    try std.testing.expect(c.buffers == null);

    try sendFrame(ws.client, 2, "back", true);
    var into: [16]u8 = undefined;
    const message = try tickForMessage(r, ws.v, &into);
    try std.testing.expectEqual(2, message.kind);
    try std.testing.expectEqualStrings("back", message.bytes);
    try std.testing.expect(c.buffers != null);
    m.api.relic_abort(ws.v);
    try tickForLastEvent(r, ws.v);
}

test "state_machine: a destroy takes down a deflating WebSocket with a message Dart has not taken" {
    const srv = try testBind(test_options);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    var destroyed = false;
    defer if (!destroyed) m.api.relic_reactor_destroy(r);

    const ws = try openWebSocket(r, srv, true);
    defer ws.client.close();
    const c: *Conn = @fieldParentPtr("view", ws.v);
    try sendFrame(ws.client, 1, "left for Dart", true);
    var out: [4]*ExchangeView = undefined;
    const until = deadlineIn(3000);
    while (!c.inboundQueued() and nowMs() < until) {
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        sleepMs(1);
    }
    try std.testing.expect(c.inboundQueued());

    // A message that goes out compressed, with RSV1.
    try sendFromDart(ws.v, 1, "tock tock tock tock tock tock tock tock");
    var got: [64]u8 = undefined;
    var total: usize = 0;
    const read_until = deadlineIn(2000);
    while (total < 2 and nowMs() < read_until) {
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        total += try ws.client.readSome(got[total..]);
    }
    try std.testing.expect(total >= 2);
    try std.testing.expectEqual(0xc1, got[0]);

    m.api.relic_reactor_destroy(r);
    destroyed = true;
}

const test_certs = @import("test_certs");

test "state_machine: a TLS bind names the half of the PEM it cannot use" {
    var failure: abi.BindFailure = undefined;
    const chain = test_certs.chain;
    const key = test_certs.key;
    const cases = [_]struct { pem: abi.TlsPem, failure: abi.BindFailure }{
        .{ .pem = testPem(chain, chain), .failure = .private_key },
        .{ .pem = testPem(key, key), .failure = .certificate_chain },
        .{ .pem = testPem(chain, ""), .failure = .private_key },
        // Keys other than the leaf's: of another EC leaf, RSA for an EC
        // leaf and the other way round, and RSA 2048 for an RSA 2560 leaf.
        .{ .pem = testPem(chain, test_certs.client_key), .failure = .private_key },
        .{ .pem = testPem(chain, test_certs.rsa_pkcs1_key), .failure = .private_key },
        .{ .pem = testPem(test_certs.rsa_chain, key), .failure = .private_key },
        .{ .pem = testPem(test_certs.rsa2560_chain, test_certs.rsa_pkcs1_key), .failure = .private_key },
        // The bundle keeps one certificate per subject.
        .{ .pem = testPem(chain ++ chain, key), .failure = .certificate_chain },
        // A block of another label cut short, ahead of the leaf, behind
        // it, and ahead of the key.
        .{ .pem = testPem("-----BEGIN X509 CRL-----\nAAAA\n" ++ chain, key), .failure = .certificate_chain },
        .{ .pem = testPem(chain ++ "-----BEGIN X509 CRL-----\nAAAA\n", key), .failure = .certificate_chain },
        .{ .pem = testPem(chain, "-----BEGIN EC PARAMETERS-----\nAAAA\n" ++ key), .failure = .private_key },
        .{ .pem = testPemClientAuthorities(""), .failure = .client_authorities },
        .{ .pem = testPemClientAuthorities(key), .failure = .client_authorities },
        .{ .pem = testPemClientAuthorities(test_certs.ca ++ test_certs.ca), .failure = .client_authorities },
        // A leaf, CA:FALSE.
        .{ .pem = testPemClientAuthorities(chain), .failure = .client_authorities },
        .{ .pem = testPemPassword(chain, test_certs.encrypted_key, null), .failure = .password },
        .{ .pem = testPemPassword(chain, test_certs.encrypted_key, "wrong"), .failure = .password },
        .{ .pem = testPemPassword(chain, test_certs.legacy_key, "wrong"), .failure = .password },
        .{ .pem = testPemPassword(chain, key, "relic"), .failure = .password },
        // 3DES, which std lacks, is refused as a form before the password.
        .{ .pem = testPemPassword(chain, test_certs.encrypted_des3_key, null), .failure = .private_key },
        .{ .pem = testPemPassword(chain, test_certs.encrypted_des3_key, "relic"), .failure = .private_key },
    };
    for (cases) |case| {
        try std.testing.expect(m.api.relic_server_bind(null, "127.0.0.1", 0, &test_options, &case.pem, &failure) == null);
        try std.testing.expectEqual(case.failure, failure);
    }
}

fn testBindTls(options: abi.Options, pem: *const abi.TlsPem) !*Server {
    var failure: abi.BindFailure = undefined;
    return m.api.relic_server_bind(null, "127.0.0.1", 0, &options, pem, &failure) orelse error.BindFailed;
}

test "state_machine: an encrypted or PKCS#1 key binds with its password" {
    const pems = [_]abi.TlsPem{
        testPemPassword(test_certs.chain, test_certs.encrypted_key, "relic"),
        testPemPassword(test_certs.chain, test_certs.encrypted_aes128_key, "relic"),
        testPemPassword(test_certs.chain, test_certs.legacy_key, "relic"),
        testPemPassword(test_certs.chain, test_certs.legacy_aes128_key, "relic"),
        testPemPassword(test_certs.rsa_chain, test_certs.rsa_legacy_key, "relic"),
        testPem(test_certs.rsa_chain, test_certs.rsa_pkcs1_key),
        testPemClientAuthorities(test_certs.ca),
    };
    for (&pems) |*pem| {
        const srv = try testBindTls(test_options, pem);
        try std.testing.expect(m.api.relic_server_secure(srv));
        const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
        m.api.relic_reactor_destroy(r);
    }
}

test "state_machine: an RSA 2560 key, a width std's RSA cannot verify, binds with its leaf" {
    const pem = testPem(test_certs.rsa2560_chain, test_certs.rsa2560_key);
    const srv = try testBindTls(test_options, &pem);
    try std.testing.expect(m.api.relic_server_secure(srv));
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    m.api.relic_reactor_destroy(r);
}

/// A client on its own thread that trusts the test CA, writes `request`
/// over TLS and reads until the server ends the stream with close_notify.
const TestTlsClient = struct {
    port: u16,
    request: []const u8 = "",
    reply: []u8 = &.{},
    reply_len: usize = 0,
    /// The protocols it offers through ALPN.
    alpn: []const []const u8 = &.{"http/1.1"},
    err: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),
    /// Sends `first` and reads `first_reply.len` bytes, `first_count`
    /// times, before it waits for `go`, then sends `request`. With no
    /// `request` it hangs up.
    first: []const u8 = "",
    first_reply: []u8 = &.{},
    first_count: usize = 1,
    /// The writes `request` goes out in, each a record of its own.
    request_writes: usize = 1,
    waiting: std.atomic.Value(bool) = .init(false),
    go: std.atomic.Value(bool) = .init(true),
    /// The certificate and key it answers a certificate request with.
    auth: ?*tls.config.CertKeyPair = null,

    fn start(self: *TestTlsClient) !std.Thread {
        return std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *TestTlsClient) void {
        defer self.done.store(true, .release);
        self.exchange() catch |err| {
            self.err = err;
        };
    }

    fn exchange(self: *TestTlsClient) !void {
        const io = std.testing.io;
        const gpa = std.heap.c_allocator;
        const client: TestClient = try .connect(self.port);
        defer client.close();
        var in: [tls.input_buffer_len]u8 = undefined;
        var out: [tls.output_buffer_len]u8 = undefined;
        var stream: ClientStream = .init(client, &in, &out);
        var root_ca = try tls.config.cert.fromSlice(gpa, io, test_certs.ca);
        defer root_ca.deinit(gpa);
        const rng: std.Random.IoSource = .{ .io = io };
        var conn = try tls.client(&stream.reader, &stream.writer, .{
            .rng = rng.interface(),
            .now = std.Io.Clock.real.now(io),
            .host = "localhost",
            .root_ca = root_ca,
            .alpn_protocols = self.alpn,
            .auth = self.auth,
            // An EOF without close_notify fails the read.
            .strict_close_notify = true,
        });
        if (self.first.len > 0) {
            for (0..self.first_count) |_| {
                try conn.writeAll(self.first);
                if (try conn.readAll(self.first_reply) != self.first_reply.len) return error.EndOfStream;
            }
        }
        self.waiting.store(true, .release);
        while (!self.go.load(.acquire)) sleepMs(5);
        if (self.request.len == 0) return;
        const piece = std.math.divCeil(usize, self.request.len, self.request_writes) catch unreachable;
        var at: usize = 0;
        while (at < self.request.len) : (at += piece) {
            try conn.writeAll(self.request[at..@min(at + piece, self.request.len)]);
        }
        self.reply_len = try conn.readAll(self.reply);
    }
};

/// Ticks until the TLS client is done, for up to three seconds.
fn tickForTlsClient(r: *Reactor, client: anytype) !void {
    var out: [4]*ExchangeView = undefined;
    const until = deadlineIn(3000);
    while (!client.done.load(.acquire) and nowMs() < until) {
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        sleepMs(1);
    }
    try std.testing.expect(client.done.load(.acquire));
}

/// Hands Dart's answer to `v`, `head` with `body`, and the end of the
/// connection after it.
fn respondClosing(v: *ExchangeView, head: []const u8, body: []const u8) void {
    const head_buf = m.api.relic_alloc(head.len).?;
    @memcpy(head_buf[0..head.len], head);
    const body_buf: ?[*]u8 = if (body.len == 0) null else m.api.relic_alloc(body.len).?;
    if (body_buf) |p| @memcpy(p[0..body.len], body);
    m.api.relic_respond(v, head_buf, @intCast(head.len), @intCast(head.len), body_buf, body.len, true);
}

const closing_no_content = "HTTP/1.1 204 No Content\r\nconnection: close\r\ncontent-length: 0\r\n\r\n";

test "state_machine: a request over TLS, with an EC or a PKCS#1 RSA key, gets its response encrypted, then close_notify" {
    const pems = [_]abi.TlsPem{
        testPem(test_certs.chain, test_certs.key),
        testPem(test_certs.rsa_chain, test_certs.rsa_pkcs1_key),
    };
    for (&pems) |*pem| {
        const srv = try testBindTls(test_options, pem);
        const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
        defer m.api.relic_reactor_destroy(r);

        var reply: [256]u8 = undefined;
        var client: TestTlsClient = .{
            .port = m.api.relic_server_port(srv),
            .request = "GET /x HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
            .reply = &reply,
        };
        const thread = try client.start();
        defer thread.join();
        const v = try tickForExchange(r);
        try std.testing.expectEqualStrings("/x", v.head[v.target_off .. v.target_off + v.target_len]);
        respondClosing(v, closing_no_content, "");
        try tickForTlsClient(r, &client);
        if (client.err) |err| return err;
        try std.testing.expectEqualStrings(closing_no_content, reply[0..client.reply_len]);
        try tickUntilNoConnections(r);
    }
}

const keep_alive_no_content = "HTTP/1.1 204 No Content\r\ncontent-length: 0\r\n\r\n";

/// Hands Dart's answer to `v`, `head` alone, keeping the connection.
fn respondKeepAlive(v: *ExchangeView, head: []const u8) void {
    const head_buf = m.api.relic_alloc(head.len).?;
    @memcpy(head_buf[0..head.len], head);
    m.api.relic_respond(v, head_buf, @intCast(head.len), @intCast(head.len), null, 0, false);
}

test "state_machine: a TLS connection whose records reach rekey_after moves to new keys and goes on under them" {
    const pem = testPem(test_certs.chain, test_certs.key);
    const srv = try testBindTls(test_options, &pem);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);
    srv.tls.?.rekey_after = 2;

    var first_reply: [keep_alive_no_content.len]u8 = undefined;
    var reply: [256]u8 = undefined;
    var client: TestTlsClient = .{
        .port = m.api.relic_server_port(srv),
        .first = "GET /a HTTP/1.1\r\nHost: localhost\r\n\r\n",
        .first_reply = &first_reply,
        .first_count = 5,
        .request = "GET /b HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
        .reply = &reply,
    };
    const thread = try client.start();
    defer thread.join();
    var out: [4]*ExchangeView = undefined;
    const until = deadlineIn(3000);
    while (!client.done.load(.acquire) and nowMs() < until) {
        const n = m.api.relic_reactor_tick(r, 10_000, &out, out.len).count;
        for (out[0..n]) |v| {
            if (std.mem.eql(u8, targetOf(v), "/b")) {
                respondClosing(v, closing_no_content, "");
            } else {
                respondKeepAlive(v, keep_alive_no_content);
            }
        }
        sleepMs(1);
    }
    try std.testing.expect(client.done.load(.acquire));
    if (client.err) |err| return err;
    try std.testing.expectEqualStrings(closing_no_content, reply[0..client.reply_len]);
    try std.testing.expect(srv.tls.?.rekeys.load(.monotonic) >= 2);
    try tickUntilNoConnections(r);
}

test "state_machine: a TLS connection that reads rekey_after records with nothing to send sends its KeyUpdate alone" {
    const pem = testPem(test_certs.chain, test_certs.key);
    const srv = try testBindTls(test_options, &pem);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);
    srv.tls.?.rekey_after = 3;

    var reply: [256]u8 = undefined;
    var client: TestTlsClient = .{
        .port = m.api.relic_server_port(srv),
        .request = "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 10\r\nConnection: close\r\n\r\n0123456789",
        .request_writes = 8,
        .reply = &reply,
    };
    const thread = try client.start();
    defer thread.join();
    const v = try tickForExchange(r);
    const rekeys_before_response = srv.tls.?.rekeys.load(.monotonic);
    respondClosing(v, closing_no_content, "");
    try tickForTlsClient(r, &client);
    if (client.err) |err| return err;
    try std.testing.expectEqualStrings(closing_no_content, reply[0..client.reply_len]);
    try std.testing.expect(rekeys_before_response >= 1);
    try tickUntilNoConnections(r);
}

test "state_machine: a TLS connection that only sends moves to new keys after rekey_after records" {
    const pem = testPem(test_certs.chain, test_certs.key);
    const srv = try testBindTls(test_options, &pem);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);
    srv.tls.?.rekey_after = 2;

    const gpa = std.testing.allocator;
    // Seven records, to a client whose one record is its request.
    const body = try gpa.alloc(u8, 100 * 1024);
    defer gpa.free(body);
    for (body, 0..) |*b, i| b.* = @truncate(i % 241);
    const response_head = "HTTP/1.1 200 OK\r\nconnection: close\r\ncontent-length: 102400\r\n\r\n";
    const reply = try gpa.alloc(u8, response_head.len + body.len + 1);
    defer gpa.free(reply);

    var client: TestTlsClient = .{
        .port = m.api.relic_server_port(srv),
        .request = "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n",
        .reply = reply,
    };
    const thread = try client.start();
    defer thread.join();
    const v = try tickForExchange(r);
    respondClosing(v, response_head, body);
    try tickForTlsClient(r, &client);
    if (client.err) |err| return err;
    try std.testing.expectEqual(response_head.len + body.len, client.reply_len);
    try std.testing.expectEqualSlices(u8, body, reply[response_head.len..][0..body.len]);
    try std.testing.expect(srv.tls.?.rekeys.load(.monotonic) >= 1);
    try tickUntilNoConnections(r);
}

test "state_machine: a streamed body and a response over several records cross TLS whole" {
    var options = test_options;
    options.max_inline_body = 16;
    const pem = testPem(test_certs.chain, test_certs.key);
    const srv = try testBindTls(options, &pem);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const gpa = std.testing.allocator;
    const total = 300 * 1024;
    const head = "POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 307200\r\n\r\n";
    const request = try gpa.alloc(u8, head.len + total);
    defer gpa.free(request);
    @memcpy(request[0..head.len], head);
    for (request[head.len..], 0..) |*b, i| b.* = @truncate(i % 251);
    const body = try gpa.alloc(u8, 100 * 1024);
    defer gpa.free(body);
    for (body, 0..) |*b, i| b.* = @truncate(i % 241);
    const response_head = "HTTP/1.1 200 OK\r\nconnection: close\r\ncontent-length: 102400\r\n\r\n";
    const reply = try gpa.alloc(u8, response_head.len + body.len + 1);
    defer gpa.free(reply);

    var client: TestTlsClient = .{ .port = m.api.relic_server_port(srv), .request = request, .reply = reply };
    const thread = try client.start();
    defer thread.join();
    const v = try tickForExchange(r);
    try std.testing.expect(v.bits.body_streamed);
    const into = try gpa.alloc(u8, total);
    defer gpa.free(into);
    const got = try readStreamedBody(r, v, into);
    try std.testing.expectEqual(1, got.status);
    try std.testing.expectEqual(total, got.len);
    try std.testing.expectEqualSlices(u8, request[head.len..], into);
    respondClosing(v, response_head, body);
    try tickForTlsClient(r, &client);
    if (client.err) |err| return err;
    try std.testing.expectEqual(response_head.len + body.len, client.reply_len);
    try std.testing.expectEqualStrings(response_head, reply[0..response_head.len]);
    try std.testing.expectEqualSlices(u8, body, reply[response_head.len..][0..body.len]);
    try tickUntilNoConnections(r);
}

test "state_machine: an HTTPS server answers plain HTTP with a plain 400" {
    const pem = testPem(test_certs.chain, test_certs.key);
    const srv = try testBindTls(test_options, &pem);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    try client.writeAll("GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    try tickForResponse(r, client, "HTTP/1.1 400 Bad Request\r\nconnection: close\r\ncontent-length: 0\r\n\r\n");
    try tickUntilNoConnections(r);
}

test "state_machine: a handshake with no protocol in common ends with the alert in the clear" {
    const pem = testPem(test_certs.chain, test_certs.key);
    const srv = try testBindTls(test_options, &pem);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    var client: TestTlsClient = .{ .port = m.api.relic_server_port(srv), .alpn = &.{"h2"} };
    const thread = try client.start();
    defer thread.join();
    try tickForTlsClient(r, &client);
    try std.testing.expectEqual(error.TlsAlertNoApplicationProtocol, client.err.?);
    try tickUntilNoConnections(r);
}

test "state_machine: a server that requires a client certificate answers a client without one with an encrypted alert" {
    const pem = testPemClientAuthorities(test_certs.ca);
    const srv = try testBindTls(test_options, &pem);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    var reply: [256]u8 = undefined;
    var client: TestTlsClient = .{
        .port = m.api.relic_server_port(srv),
        .request = "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n",
        .reply = &reply,
    };
    const thread = try client.start();
    defer thread.join();
    try tickForTlsClient(r, &client);
    try std.testing.expectEqual(error.TlsAlertCertificateRequired, client.err.?);
    try tickUntilNoConnections(r);
}

test "state_machine: a server that requires a client certificate refuses one that is not DER, and serves the next client" {
    const pem = testPemClientAuthorities(test_certs.ca);
    const srv = try testBindTls(test_options, &pem);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    // BoGo's GarbageCertificate-Client-TLS13, reduced: a SEQUENCE whose
    // length points std's parse past its seven bytes. tls.zig sends what
    // the bundle holds, one top-level element at a time.
    var garbage = [_]u8{ 0x30, 0x05, 0x02, 0x03, 0x41, 0x41, 0x41 };
    const gpa = std.testing.allocator;
    var auth: tls.config.CertKeyPair = try .fromSlice(gpa, std.testing.io, test_certs.chain, test_certs.key);
    const bundle = auth.bundle;
    defer {
        auth.bundle = bundle;
        auth.deinit(gpa);
    }
    auth.bundle = .{ .map = .empty, .bytes = .empty };
    auth.bundle.bytes.items = &garbage;
    auth.bundle.map.size = 1;
    var reply: [256]u8 = undefined;
    var refused: TestTlsClient = .{
        .port = m.api.relic_server_port(srv),
        .request = "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n",
        .reply = &reply,
        .auth = &auth,
    };
    const thread = try refused.start();
    defer thread.join();
    try tickForTlsClient(r, &refused);
    // libssl answers a certificate it cannot parse with decode_error.
    try std.testing.expectEqual(error.TlsAlertDecodeError, refused.err.?);

    var next: TestTlsClient = .{
        .port = m.api.relic_server_port(srv),
        .request = "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n",
        .reply = &reply,
    };
    const next_thread = try next.start();
    defer next_thread.join();
    try tickForTlsClient(r, &next);
    try std.testing.expectEqual(error.TlsAlertCertificateRequired, next.err.?);
    try tickUntilNoConnections(r);
}

/// `tag`, the DER length of `content`, then `content`.
fn derTlv(comptime tag: u8, comptime content: []const u8) []const u8 {
    const len = content.len;
    const head: []const u8 = if (len < 0x80)
        &[_]u8{ tag, @intCast(len) }
    else if (len < 0x100)
        &[_]u8{ tag, 0x81, @intCast(len) }
    else
        &[_]u8{ tag, 0x82, @intCast(len >> 8), @intCast(len & 0xff) };
    return head ++ content;
}

/// A Name of one common name.
fn derName(comptime cn: []const u8) []const u8 {
    return derTlv(0x30, derTlv(0x31, derTlv(0x30, derTlv(0x06, &.{ 0x55, 0x04, 0x03 }) ++ derTlv(0x0c, cn))));
}

/// A certificate `issuer` signed for `subject` and `spki`, valid from 2020
/// to 2049, with a signature that verifies against nothing.
fn derCertificate(comptime issuer: []const u8, comptime subject: []const u8, comptime spki: []const u8) []const u8 {
    const sha256_rsa = derTlv(0x30, derTlv(0x06, &.{ 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x0b }) ++ &[_]u8{ 0x05, 0x00 });
    const validity = derTlv(0x30, derTlv(0x17, "200101000000Z") ++ derTlv(0x17, "491231235959Z"));
    const version_3 = [_]u8{ 0xa0, 0x03, 0x02, 0x01, 0x02 };
    const tbs = derTlv(0x30, &version_3 ++ derTlv(0x02, &.{0x01}) ++ sha256_rsa ++ derName(issuer) ++ validity ++ derName(subject) ++ spki);
    return derTlv(0x30, tbs ++ sha256_rsa ++ derTlv(0x03, &.{ 0x00, 0x00 }));
}

/// P-256's generator, a valid public key.
const p256_generator = [_]u8{0x04} ++
    [_]u8{ 0x6b, 0x17, 0xd1, 0xf2, 0xe1, 0x2c, 0x42, 0x47, 0xf8, 0xbc, 0xe6, 0xe5, 0x63, 0xa4, 0x40, 0xf2, 0x77, 0x03, 0x7d, 0x81, 0x2d, 0xeb, 0x33, 0xa0, 0xf4, 0xa1, 0x39, 0x45, 0xd8, 0x98, 0xc2, 0x96 } ++
    [_]u8{ 0x4f, 0xe3, 0x42, 0xe2, 0xfe, 0x1a, 0x7f, 0x9b, 0x8e, 0xe7, 0xeb, 0x4a, 0x7c, 0x0f, 0x9e, 0x16, 0x2b, 0xce, 0x33, 0x57, 0x6b, 0x31, 0x5e, 0xce, 0xcb, 0xb6, 0x40, 0x68, 0x37, 0xbf, 0x51, 0xf5 };

test "state_machine: a server that requires a client certificate refuses a chain whose RSA key claims more bytes than it has, and serves the next client" {
    const pem = testPemClientAuthorities(test_certs.ca);
    const srv = try testBindTls(test_options, &pem);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    // A leaf issued by X, which no authority is, and X, whose RSAPublicKey
    // says its modulus runs 0x7fffffff bytes into eight.
    const ec_spki = comptime derTlv(0x30, derTlv(0x30, derTlv(0x06, &.{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01 }) ++
        derTlv(0x06, &.{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07 })) ++ derTlv(0x03, &[_]u8{0x00} ++ p256_generator));
    const rsa_spki = comptime derTlv(0x30, derTlv(0x30, derTlv(0x06, &.{ 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01 }) ++ &[_]u8{ 0x05, 0x00 }) ++
        derTlv(0x03, &.{ 0x00, 0x30, 0x03, 0x02, 0x84, 0x7f, 0xff, 0xff, 0xff }));
    const chain_der = comptime derCertificate("X", "relic_native test leaf", ec_spki) ++ derCertificate("X", "X", rsa_spki);
    var chain = chain_der[0..chain_der.len].*;
    const gpa = std.testing.allocator;
    var auth: tls.config.CertKeyPair = try .fromSlice(gpa, std.testing.io, test_certs.chain, test_certs.key);
    const bundle = auth.bundle;
    defer {
        auth.bundle = bundle;
        auth.deinit(gpa);
    }
    auth.bundle = .{ .map = .empty, .bytes = .empty };
    auth.bundle.bytes.items = &chain;
    auth.bundle.map.size = 2;
    var reply: [256]u8 = undefined;
    var refused: TestTlsClient = .{
        .port = m.api.relic_server_port(srv),
        .request = "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n",
        .reply = &reply,
        .auth = &auth,
    };
    const thread = try refused.start();
    defer thread.join();
    try tickForTlsClient(r, &refused);
    const refusals = [_]anyerror{ error.TlsAlertDecodeError, error.TlsAlertBadCertificate, error.TlsAlertUnknownCa };
    try std.testing.expect(std.mem.indexOfScalar(anyerror, &refusals, refused.err.?) != null);

    var next: TestTlsClient = .{
        .port = m.api.relic_server_port(srv),
        .request = "GET / HTTP/1.1\r\nHost: localhost\r\n\r\n",
        .reply = &reply,
    };
    const next_thread = try next.start();
    defer next_thread.join();
    try tickForTlsClient(r, &next);
    try std.testing.expectEqual(error.TlsAlertCertificateRequired, next.err.?);
    try tickUntilNoConnections(r);
}

/// A ztls client on a thread of its own that offers X25519MLKEM768
/// alone, sends `request` and reads the reply until the server closes.
/// tls.zig's client derives other keys for that group than AWS-LC and
/// OpenSSL do.
const MlKemClient = struct {
    port: u16,
    request: []const u8,
    reply: []u8,
    reply_len: usize = 0,
    /// The group the handshake settled on.
    group: ?ztls.protocol.NamedGroup = null,
    err: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),

    fn start(self: *MlKemClient) !std.Thread {
        return std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *MlKemClient) void {
        defer self.done.store(true, .release);
        self.exchange() catch |err| {
            self.err = err;
        };
    }

    fn exchange(self: *MlKemClient) !void {
        const gpa = std.heap.c_allocator;
        const client: TestClient = try .connect(self.port);
        defer client.close();
        var in: [ztls.input_buffer_len]u8 = undefined;
        var out: [ztls.output_buffer_len]u8 = undefined;
        var stream: ClientStream = .init(client, &in, &out);
        var trust = try ztls.TrustStore.init();
        defer trust.deinit();
        try trust.addPem(gpa, test_certs.ca);
        var conn = try ztls.client(&stream.reader, &stream.writer, .{
            .io = std.testing.io,
            .gpa = gpa,
            .host = "localhost",
            .root_ca = &trust,
            .named_groups = &.{.x25519_ml_kem768},
            .key_shares = &.{.x25519_ml_kem768},
            .alpn_protocols = &.{"http/1.1"},
        });
        defer conn.deinit();
        self.group = conn.group;
        var write_buf: [256]u8 = undefined;
        var writer = conn.writer(&write_buf);
        try writer.interface.writeAll(self.request);
        try writer.interface.flush();
        var read_buf: [256]u8 = undefined;
        var reader = conn.reader(&read_buf);
        self.reply_len = try reader.interface.readSliceShort(self.reply);
    }
};

test "state_machine: a TLS client that offers X25519MLKEM768 alone settles on it and gets its response" {
    const pem = testPem(test_certs.chain, test_certs.key);
    const srv = try testBindTls(test_options, &pem);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    var reply: [256]u8 = undefined;
    var client: MlKemClient = .{
        .port = m.api.relic_server_port(srv),
        .request = "GET /x HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
        .reply = &reply,
    };
    const thread = try client.start();
    defer thread.join();
    respondClosing(try tickForExchange(r), closing_no_content, "");
    try tickForTlsClient(r, &client);
    if (client.err) |err| return err;
    try std.testing.expectEqual(ztls.protocol.NamedGroup.x25519_ml_kem768, client.group.?);
    try std.testing.expectEqualStrings(closing_no_content, reply[0..client.reply_len]);
    try tickUntilNoConnections(r);
}

test "state_machine: a server whose chain holds five certificates serves a client that verifies it" {
    const pem = testPem(test_certs.long_chain, test_certs.key);
    const srv = try testBindTls(test_options, &pem);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    var reply: [256]u8 = undefined;
    var client: TestTlsClient = .{
        .port = m.api.relic_server_port(srv),
        .request = "GET /x HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
        .reply = &reply,
    };
    const thread = try client.start();
    defer thread.join();
    respondClosing(try tickForExchange(r), closing_no_content, "");
    try tickForTlsClient(r, &client);
    if (client.err) |err| return err;
    try std.testing.expectEqualStrings(closing_no_content, reply[0..client.reply_len]);
    try tickUntilNoConnections(r);
}

test "state_machine: an idle TLS connection gives its buffers back and takes them for the next request" {
    const pem = testPem(test_certs.chain, test_certs.key);
    const srv = try testBindTls(test_options, &pem);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    var first_reply: [no_content.len]u8 = undefined;
    var reply: [256]u8 = undefined;
    var client: TestTlsClient = .{
        .port = m.api.relic_server_port(srv),
        .first = "GET /first HTTP/1.1\r\nHost: localhost\r\n\r\n",
        .first_reply = &first_reply,
        .request = "GET /x HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n",
        .reply = &reply,
        .go = .init(false),
    };
    const thread = try client.start();
    defer thread.join();
    // The client leaves its wait on any way out.
    defer client.go.store(true, .release);
    const first = try tickForExchange(r);
    const c: *Conn = @fieldParentPtr("view", first);
    respondInline(first, no_content);
    var out: [4]*ExchangeView = undefined;
    const until = deadlineIn(3000);
    while ((c.buffers != null or !client.waiting.load(.acquire)) and nowMs() < until) {
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        sleepMs(5);
    }
    try std.testing.expect(c.buffers == null);
    try std.testing.expectEqualStrings(no_content, &first_reply);

    client.go.store(true, .release);
    const v = try tickForExchange(r);
    try std.testing.expectEqualStrings("/x", v.head[v.target_off .. v.target_off + v.target_len]);
    respondClosing(v, closing_no_content, "");
    try tickForTlsClient(r, &client);
    if (client.err) |err| return err;
    try std.testing.expectEqualStrings(closing_no_content, reply[0..client.reply_len]);
}

test "state_machine: a destroy takes down a TLS connection in its handshake and an idle one" {
    const pem = testPem(test_certs.chain, test_certs.key);
    const srv = try testBindTls(test_options, &pem);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    var destroyed = false;
    defer if (!destroyed) m.api.relic_reactor_destroy(r);

    // The content type of a handshake record, and nothing after it.
    const stalled = try TestClient.connect(m.api.relic_server_port(srv));
    defer stalled.close();
    try stalled.writeAll(&.{0x16});
    var client: TestTlsClient = .{ .port = m.api.relic_server_port(srv), .go = .init(false) };
    const thread = try client.start();
    defer thread.join();
    defer client.go.store(true, .release);
    var out: [4]*ExchangeView = undefined;
    const until = deadlineIn(3000);
    while ((r.shared.active.load(.monotonic) != 1 or r.shared.idle.load(.monotonic) != 1 or !client.waiting.load(.acquire)) and nowMs() < until) {
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        sleepMs(1);
    }
    try std.testing.expectEqual(1, r.shared.active.load(.monotonic));
    try std.testing.expectEqual(1, r.shared.idle.load(.monotonic));

    m.api.relic_reactor_destroy(r);
    destroyed = true;
}

test "state_machine: a stopped reactor sheds a TLS connection that has not sent its first byte" {
    const pem = testPem(test_certs.chain, test_certs.key);
    const srv = try testBindTls(test_options, &pem);
    const r = m.api.relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer m.api.relic_reactor_destroy(r);

    const client = try TestClient.connect(m.api.relic_server_port(srv));
    defer client.close();
    var out: [4]*ExchangeView = undefined;
    const until = deadlineIn(2000);
    while (r.shared.idle.load(.monotonic) == 0 and nowMs() < until) {
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        sleepMs(1);
    }
    m.api.relic_reactor_stop(r);
    try tickUntilNoConnections(r);
}
