//! The fiber core's Zig tests, most of them through its C ABI over
//! loopback TCP with no Dart VM: a test ticks the reactor itself and
//! stands in for Dart.

const std = @import("std");
const builtin = @import("builtin");
const tls = @import("ztls");
const abi = @import("../abi.zig");
const http = @import("../http.zig");
const ws = @import("../ws.zig");
const TlsPem = abi.TlsPem;
const BindFailure = abi.BindFailure;
const ExchangeView = abi.ExchangeView;
const max_head = http.max_head;
const max_discard = http.max_discard;
const WsKind = ws.WsKind;

/// What the POSIX-only tests need from libc.
const libc = struct {
    extern "c" fn socket(domain: c_int, sock_type: c_int, protocol: c_int) c_int;
    extern "c" fn connect(fd: c_int, addr: *const anyopaque, len: u32) c_int;
    extern "c" fn write(fd: c_int, buf: [*]const u8, len: usize) isize;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
};

const Buffers = @import("reactor.zig").Buffers;
const Conn = @import("conn.zig").Conn;
const DartCall = @import("../fiber.zig").DartCall;
const Exchange = @import("conn.zig").Exchange;
const Reactor = @import("reactor.zig").Reactor;
const Server = @import("server.zig").Server;
const accept_shortages = &@import("../server.zig").accept_shortages;
const kept_spare_buffers = @import("../reactor.zig").kept_spare_buffers;
const relic_abort = @import("../fiber.zig").api.relic_abort;
const relic_alloc = @import("../fiber.zig").api.relic_alloc;
const relic_finish_stream = @import("../fiber.zig").api.relic_finish_stream;
const relic_free = @import("../fiber.zig").api.relic_free;
const relic_hijack = @import("../fiber.zig").api.relic_hijack;
const relic_reactor_clock_us = @import("../fiber.zig").api.relic_reactor_clock_us;
const relic_reactor_create = @import("../fiber.zig").api.relic_reactor_create;
const relic_reactor_destroy = @import("../fiber.zig").api.relic_reactor_destroy;
const relic_reactor_events = @import("../fiber.zig").api.relic_reactor_events;
const relic_reactor_stop = @import("../fiber.zig").api.relic_reactor_stop;
const relic_reactor_tick = @import("../fiber.zig").api.relic_reactor_tick;
const relic_reactor_tick_us = @import("../fiber.zig").api.relic_reactor_tick_us;
const relic_reactor_wait = @import("../fiber.zig").api.relic_reactor_wait;
const relic_respond = @import("../fiber.zig").api.relic_respond;
const relic_respond_stream = @import("../fiber.zig").api.relic_respond_stream;
const relic_server_bind = @import("../fiber.zig").api.relic_server_bind;
const relic_server_port = @import("../fiber.zig").api.relic_server_port;
const relic_watch = @import("../fiber.zig").api.relic_watch;
const relic_write_chunk = @import("../fiber.zig").api.relic_write_chunk;
const relic_ws_read = @import("../fiber.zig").api.relic_ws_read;
const relic_ws_send = @import("../fiber.zig").api.relic_ws_send;
const relic_ws_upgrade = @import("../fiber.zig").api.relic_ws_upgrade;
const threadIo = @import("../reactor.zig").threadIo;
const test_options = @import("../test_support.zig").test_options;
const FollowUpClient = @import("../test_support.zig").FollowUpClient;
const TestClient = @import("../test_support.zig").TestClient;
const sleepMs = @import("../test_support.zig").sleepMs;
const testPem = @import("../test_support.zig").testPem;
const testPemClientAuthorities = @import("../test_support.zig").testPemClientAuthorities;
const testPemPassword = @import("../test_support.zig").testPemPassword;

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
    try std.testing.expect(ra.shared.slot != rb.shared.slot);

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
    while (r.shared.idle.load(.monotonic) == 0 and rounds < 200) : (rounds += 1) {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }
    try std.testing.expectEqual(1, r.shared.connections.load(.monotonic));

    relic_reactor_stop(r);

    rounds = 0;
    while (r.shared.connections.load(.monotonic) != 0 and rounds < 200) : (rounds += 1) {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }
    try std.testing.expectEqual(0, r.shared.connections.load(.monotonic));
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

test "tick: a tick that is given a wait reports how long it took, and one that is given none reports 0" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const idle = try TestClient.connect(relic_server_port(srv));
    defer idle.close();
    var out: [4]*ExchangeView = undefined;
    var rounds: usize = 0;
    while (r.shared.idle.load(.monotonic) == 0 and rounds < 200) : (rounds += 1) {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }
    try std.testing.expectEqual(1, r.shared.connections.load(.monotonic));

    const before = relic_reactor_clock_us(r);
    _ = relic_reactor_tick(r, 20_000, &out, out.len);
    const took = relic_reactor_tick_us(r);
    try std.testing.expect(took > 0);
    try std.testing.expect(relic_reactor_clock_us(r) - before >= took);
    _ = relic_reactor_tick(r, 0, &out, out.len);
    try std.testing.expectEqual(0, relic_reactor_tick_us(r));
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

test "wait: a tick while the waiter is armed does not lose the next wake" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);
    var out: [4]*ExchangeView = undefined;
    // A new io_uring loop arms its waker in its first poll. Until then the
    // waiter hands the turn back to Dart instead of waiting.
    _ = relic_reactor_tick(r, 0, &out, out.len);

    // The waiter announces its wait and parks with no deadline.
    relic_reactor_wait(r);
    sleepMs(50);
    try std.testing.expect(r.shared.waiter.armed.load(.acquire));
    // A tick's poll clears the announcement. The wait that ends the
    // drain turn finds the waiter armed and must restore it.
    _ = relic_reactor_tick(r, 0, &out, out.len);
    relic_reactor_wait(r);
    // A completion finished on another loop reaches this one as a wake.
    r.rt.main_executor.loop.wake();
    var rounds: usize = 0;
    while (r.shared.waiter.armed.load(.acquire) and rounds < 100) : (rounds += 1) sleepMs(10);
    try std.testing.expect(!r.shared.waiter.armed.load(.acquire));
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
    while (r.shared.connections.load(.monotonic) != 0 and rounds < 600) : (rounds += 1) {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }
    try std.testing.expectEqual(0, r.shared.idle.load(.monotonic));
    try std.testing.expectEqual(0, r.shared.connections.load(.monotonic));
}

test "tick: a tick that waits sends Dart's response first, and the request that follows ends the wait" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    try client.writeAll("GET /a HTTP/1.1\r\nHost: t\r\n\r\n");
    var out: [4]*ExchangeView = undefined;
    var n: u32 = 0;
    var rounds: usize = 0;
    while (n == 0 and rounds < 200) : (rounds += 1) {
        n = relic_reactor_tick(r, 10_000, &out, out.len).count;
    }
    try std.testing.expectEqual(1, n);
    const head = "HTTP/1.1 204 No Content\r\ncontent-length: 0\r\n\r\n";
    const buf = relic_alloc(head.len).?;
    @memcpy(buf[0..head.len], head);
    relic_respond(out[0], buf, head.len, head.len, null, 0, false);

    // The peer asks for /b once it has read the response to /a, so a tick
    // that held the response back would wait its two seconds out. A tick
    // that reports work left has not waited.
    var peer: FollowUpClient = .{
        .client = client,
        .reply_len = head.len,
        .request = "GET /b HTTP/1.1\r\nHost: t\r\n\r\n",
    };
    const thread = try peer.start();
    var result = relic_reactor_tick(r, 2_000_000, &out, out.len);
    while (result.count == 0 and result.pending) {
        result = relic_reactor_tick(r, 2_000_000, &out, out.len);
    }
    if (result.count == 0) client.hangUp();
    thread.join();
    try std.testing.expectEqual(1, result.count);
    try std.testing.expectEqual(null, peer.err);
    const v = out[0];
    try std.testing.expectEqualStrings("/b", v.head[v.target_off .. v.target_off + v.target_len]);
    client.close();
}

test "tick: a tick that waits returns at once while an event waits for Dart" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    // With a connection open the loop has work in flight, so a pass
    // that waits does wait.
    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    _ = try testExchange(r, client, "GET /a HTTP/1.1\r\nHost: t\r\n\r\n");

    try r.events.list.append(r.gpa, 0x1000);
    var out: [4]*ExchangeView = undefined;
    const start = std.Io.Clock.awake.now(threadIo());
    const result = relic_reactor_tick(r, 2_000_000, &out, out.len);
    // A tick that waited comes back two seconds late, and one that did
    // not well under this even on a loaded machine.
    try std.testing.expect(start.durationTo(std.Io.Clock.awake.now(threadIo())).toMilliseconds() < 500);
    try std.testing.expectEqual(0, result.count);
    var events: [1]usize = undefined;
    try std.testing.expectEqual(1, relic_reactor_events(r, &events, events.len));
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
    try std.testing.expect(relic_ws_send(v, text, text.len, 1));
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
    try std.testing.expect(relic_ws_send(v, text, text.len, 1));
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
    try r.events.list.appendSlice(r.gpa, &.{ a, b, a | 1 });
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
    try std.testing.expectEqual(1, r.shared.connections.load(.monotonic));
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
    try std.testing.expectEqual(1, r.shared.connections.load(.monotonic));
    try std.testing.expectEqual(1, r.shared.idle.load(.monotonic));
}

test "park: the tick that sees a parked connection's request hands it out" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    try testParked(r, client);

    try client.writeAll("GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    // The request is in the socket before the one tick that follows.
    sleepMs(20);
    var out: [4]*ExchangeView = undefined;
    try std.testing.expectEqual(1, relic_reactor_tick(r, 200_000, &out, out.len).count);
    try std.testing.expectEqual(0, r.parked);
    testRespondNoContent(out[0]);
    var reply: [test_no_content.len]u8 = undefined;
    try std.testing.expectEqualStrings(test_no_content, try testReceive(r, client, &reply));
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
    try std.testing.expectEqual(0, r.shared.idle.load(.monotonic));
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
    try std.testing.expectEqual(0, r.shared.active.load(.monotonic));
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
    try std.testing.expectEqual(taken.len, r.spare.count);

    // Three are needed, so one more than is kept was not.
    for (taken[0..3]) |*buffers| buffers.* = try r.takeBuffers();
    for (taken[0..3]) |buffers| r.giveBuffers(buffers);
    r.trimSpareBuffers(kept_spare_buffers);
    try std.testing.expectEqual(taken.len - 1, r.spare.count);

    // None is needed.
    r.trimSpareBuffers(kept_spare_buffers);
    try std.testing.expectEqual(kept_spare_buffers, r.spare.count);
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
    try std.testing.expectEqual(0, r.spare.count);

    try testRest(r);
    try std.testing.expectEqual(1, r.spare.count);

    const target = "/next";
    const v = try testExchange(r, client, "GET " ++ target ++ " HTTP/1.1\r\nHost: t\r\n\r\n");
    try std.testing.expectEqualStrings(target, v.head[v.target_off .. v.target_off + v.target_len]);
    try std.testing.expectEqual(0, r.spare.count);
    testRespondNoContent(v);
    try std.testing.expectEqualStrings(test_no_content, try testReceive(r, client, &reply));

    client.hangUp();
    try testConnectionsEnd(r);
    try std.testing.expectEqual(1, r.spare.count);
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
    try std.testing.expectEqual(1, r.spare.count);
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
    try std.testing.expectEqual(1, r.spare.count);

    // Dart sends while the connection is parked. The writer takes them,
    // and gives them back once it is done.
    const text = "hi";
    try std.testing.expect(relic_ws_send(v, text, text.len, 1));
    var frame: [4]u8 = undefined;
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 0x02, 'h', 'i' }, try testReceive(r, client, &frame));
    try std.testing.expectEqual(null, conn.link.?.buffers);
    try std.testing.expectEqual(1, r.spare.count);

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
    try std.testing.expectEqual(0, r.spare.count);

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
    while (r.shared.connections.load(.monotonic) != 0 and rounds < 600) : (rounds += 1) {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }
    try std.testing.expectEqual(0, r.shared.connections.load(.monotonic));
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

test "hijack: an abort after the peer hung up leaves the end of its input to a tick" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    defer client.close();
    const v = try testExchange(r, client, "GET /raw HTTP/1.1\r\nHost: t\r\n\r\n");
    relic_hijack(v);
    const ex: *Exchange = @fieldParentPtr("view", v);
    // A task that took input reads on for more, where an idle one parks.
    try client.writeAll("x");
    var out: [4]*ExchangeView = undefined;
    var rounds: usize = 0;
    while (ex.in_pending == 0 and rounds < 200) : (rounds += 1) {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }
    try std.testing.expect(ex.reading);
    var events: [4]usize = undefined;
    _ = relic_reactor_events(r, &events, events.len);

    // The end of the peer's input waits in the socket, which no tick has
    // seen.
    client.hangUp();
    sleepMs(20);
    relic_abort(v);
    // The connection's task, which closes the socket, runs in no call of
    // Dart's, so the stop of its read finds the socket open.
    try std.testing.expectEqual(0, relic_reactor_events(r, &events, events.len));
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
    const big: [size]u8 = @splat('x');
    for (0..2) |_| try std.testing.expect(relic_ws_send(v, &big, size, 2));
    try std.testing.expect(relic_ws_send(v, &[_]u8{ 0x03, 0xE9 }, 2, 8));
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

/// Asks to hear of the peer going away, as Dart does for `cancelled`, and
/// ticks until the watcher has issued its read.
fn testWatch(r: *Reactor, v: *ExchangeView) void {
    relic_watch(v);
    var out: [4]*ExchangeView = undefined;
    for (0..5) |_| {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }
}

/// Ticks until `flag`, a field of an exchange's view, is set.
fn testSet(r: *Reactor, flag: *const u8) !void {
    var out: [4]*ExchangeView = undefined;
    var rounds: usize = 0;
    while (flag.* == 0 and rounds < 400) : (rounds += 1) {
        _ = relic_reactor_tick(r, 0, &out, out.len);
        sleepMs(5);
    }
    try std.testing.expect(flag.* != 0);
}

const test_stream_head = "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n";

/// Answers with test_stream_head ahead of a body that streams in chunks,
/// as Dart does.
fn testRespondStream(v: *ExchangeView) void {
    const buf = relic_alloc(test_stream_head.len).?;
    @memcpy(buf[0..test_stream_head.len], test_stream_head);
    relic_respond_stream(v, buf, test_stream_head.len, test_stream_head.len, false, true);
}

test "watch: a watched request whose client resets the connection hears of it through peer_gone" {
    // zio logs the send to a reset connection as an error on Windows, and
    // an error in the log fails a test.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    const v = try testExchange(r, client, "GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    testWatch(r, v);
    client.reset();
    try testSet(r, &v.peer_gone);
    testRespondNoContent(v);
    try testConnectionsEnd(r);
}

test "watch: a streamed response to a watched request fails when the client resets the connection" {
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    const v = try testExchange(r, client, "GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    testWatch(r, v);
    testRespondStream(v);
    const text = "hi";
    const buf = relic_alloc(text.len).?;
    @memcpy(buf[0..text.len], text);
    try std.testing.expect(relic_write_chunk(v, buf, text.len));
    var started: [test_stream_head.len + "2\r\nhi\r\n".len]u8 = undefined;
    try std.testing.expectEqualStrings(test_stream_head ++ "2\r\nhi\r\n", try testReceive(r, client, &started));

    client.reset();
    try testSet(r, &v.write_failed);
    try std.testing.expect(v.peer_gone != 0);
    relic_finish_stream(v, false);
    try testConnectionsEnd(r);
}

test "watch: a streamed response Dart starts after the client reset the connection fails at once" {
    // zio logs the read on a reset connection as an error on Windows, and
    // an error in the log fails a test.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const srv = testBind(null) orelse return error.BindFailed;
    const r = relic_reactor_create(srv, 1) orelse return error.AttachFailed;
    defer relic_reactor_destroy(r);

    const client = try TestClient.connect(relic_server_port(srv));
    const v = try testExchange(r, client, "GET / HTTP/1.1\r\nHost: t\r\n\r\n");
    testWatch(r, v);
    client.reset();
    try testSet(r, &v.peer_gone);
    testRespondStream(v);
    try testSet(r, &v.write_failed);
    relic_finish_stream(v, false);
    try testConnectionsEnd(r);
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
    try std.testing.expectEqual(1, r.spare.count);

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
