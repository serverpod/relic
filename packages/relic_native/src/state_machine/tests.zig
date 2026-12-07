//! The state machine core driven through its C ABI over loopback TCP, with
//! no Dart VM: a test ticks the reactor itself and stands in for Dart.

const std = @import("std");
const zio = @import("zio");
const abi = @import("../abi.zig");
const m = @import("../state_machine.zig");

const ExchangeView = abi.ExchangeView;
const Conn = @import("conn.zig").Conn;
const Reactor = @import("reactor.zig").Reactor;
const nowMs = @import("reactor.zig").nowMs;
const Server = @import("server.zig").Server;
const test_options = @import("../test_support.zig").test_options;
const TestClient = @import("../test_support.zig").TestClient;
const sleepMs = @import("../test_support.zig").sleepMs;

fn testBind(options: abi.Options) !*Server {
    var failure: abi.BindFailure = undefined;
    return m.api.relic_server_bind(null, "127.0.0.1", 0, &options, null, &failure) orelse error.BindFailed;
}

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
    var got: [256]u8 = undefined;
    var total: usize = 0;
    const until = deadlineIn(2000);
    while (total < expected.len and nowMs() < until) {
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        total += try client.readSome(got[total..]);
        sleepMs(1);
    }
    try std.testing.expectEqualStrings(expected, got[0..total]);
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
    c.applyDart(nowMs());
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
    try std.testing.expectEqual(1, b.body_streamed);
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
    const srv = try testBind(options);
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
    try std.testing.expectEqual(1, v.body_streamed);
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
    return .{ .client = client, .v = v };
}

/// A masked client frame with `payload`, written into `buf`.
fn clientFrame(buf: []u8, opcode: u8, payload: []const u8, fin: bool) []const u8 {
    const mask = [4]u8{ 0x37, 0xfa, 0x21, 0x3d };
    std.debug.assert(payload.len < 126);
    buf[0] = @as(u8, if (fin) 0x80 else 0) | opcode;
    buf[1] = 0x80 | @as(u8, @intCast(payload.len));
    @memcpy(buf[2..6], &mask);
    for (payload, 0..) |b, i| buf[6 + i] = b ^ mask[i & 3];
    return buf[0 .. 6 + payload.len];
}

/// Writes a masked client frame with `payload`.
fn sendFrame(client: TestClient, opcode: u8, payload: []const u8, fin: bool) !void {
    var buf: [6 + 125]u8 = undefined;
    try client.writeAll(clientFrame(&buf, opcode, payload, fin));
}

/// Ticks until relic_ws_read gives a message, for up to three seconds,
/// and copies it into `into`.
fn tickForMessage(r: *Reactor, v: *ExchangeView, into: []u8) !struct { kind: u8, bytes: []u8 } {
    var out: [4]*ExchangeView = undefined;
    const until = deadlineIn(3000);
    while (nowMs() < until) {
        var data: ?[*]u8 = null;
        var len: usize = 0;
        var kind: u8 = 0;
        if (m.api.relic_ws_read(v, &data, &len, &kind) == 1) {
            if (data) |p| {
                defer m.api.relic_free(p, len);
                @memcpy(into[0..len], p[0..len]);
            }
            return .{ .kind = kind, .bytes = into[0..len] };
        }
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        sleepMs(1);
    }
    return error.NoMessage;
}

/// Hands Dart's side of a WebSocket a frame with `payload`.
fn sendFromDart(v: *ExchangeView, opcode: u8, payload: []const u8) !void {
    const buf = m.api.relic_alloc(payload.len).?;
    @memcpy(buf[0..payload.len], payload);
    try std.testing.expect(m.api.relic_ws_send(v, buf, payload.len, opcode));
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
    while (c.in_pending == 0 and nowMs() < until) {
        _ = m.api.relic_reactor_tick(r, 10_000, &out, out.len);
        sleepMs(1);
    }
    try std.testing.expectEqual(1, c.in_pending);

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
