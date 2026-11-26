//! The fiber core's Zig tests, most of them through its C ABI over
//! loopback TCP with no Dart VM: a test ticks the reactor itself and
//! stands in for Dart.

const std = @import("std");
const builtin = @import("builtin");
const zio = @import("zio");
const tls = @import("ztls");
const abi = @import("../abi.zig");
const http = @import("../http.zig");
const ws = @import("../ws.zig");
const Options = abi.Options;
const TlsPem = abi.TlsPem;
const BindFailure = abi.BindFailure;
const ExchangeView = abi.ExchangeView;
const max_head = http.max_head;
const WsKind = ws.WsKind;

const Buffers = @import("reactor.zig").Buffers;
const Conn = @import("conn.zig").Conn;
const DartCall = @import("../fiber.zig").DartCall;
const Exchange = @import("conn.zig").Exchange;
const Mpsc = @import("reactor.zig").Mpsc;
const Node = @import("reactor.zig").Node;
const Poke = @import("reactor.zig").Poke;
const Reactor = @import("reactor.zig").Reactor;
const Server = @import("server.zig").Server;
const accept_shortages = &@import("server.zig").accept_shortages;
const kept_spare_buffers = @import("reactor.zig").kept_spare_buffers;
const libc = @import("reactor.zig").libc;
const max_discard = @import("conn.zig").max_discard;
const relic_abort = @import("../fiber.zig").relic_abort;
const relic_alloc = @import("../fiber.zig").relic_alloc;
const relic_finish_stream = @import("../fiber.zig").relic_finish_stream;
const relic_free = @import("../fiber.zig").relic_free;
const relic_hijack = @import("../fiber.zig").relic_hijack;
const relic_reactor_create = @import("../fiber.zig").relic_reactor_create;
const relic_reactor_destroy = @import("../fiber.zig").relic_reactor_destroy;
const relic_reactor_events = @import("../fiber.zig").relic_reactor_events;
const relic_reactor_stop = @import("../fiber.zig").relic_reactor_stop;
const relic_reactor_tick = @import("../fiber.zig").relic_reactor_tick;
const relic_reactor_wait = @import("../fiber.zig").relic_reactor_wait;
const relic_respond = @import("../fiber.zig").relic_respond;
const relic_server_bind = @import("../fiber.zig").relic_server_bind;
const relic_server_port = @import("../fiber.zig").relic_server_port;
const relic_write_chunk = @import("../fiber.zig").relic_write_chunk;
const relic_ws_read = @import("../fiber.zig").relic_ws_read;
const relic_ws_send = @import("../fiber.zig").relic_ws_send;
const relic_ws_upgrade = @import("../fiber.zig").relic_ws_upgrade;
const sleepMs = @import("conn.zig").sleepMs;
const threadIo = @import("reactor.zig").threadIo;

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
