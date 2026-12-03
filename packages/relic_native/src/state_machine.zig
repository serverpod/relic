//! relic_native's state machine core: every connection an explicit state
//! machine on a zio.ev loop, driven from the Dart isolate's own thread,
//! with no coroutines and no task to switch to per request. It exports the
//! C ABI of the fiber core in src/fiber.zig, so lib/src/bindings.dart and
//! every test run against either.
//!
//! Flow per request, all of it on the isolate thread but the accept:
//!   acceptor thread: accept -> push the socket to a reactor -> poke its
//!                    waiter
//!   Dart:            relic_reactor_tick() applies what Dart answered,
//!                    polls the loop, and returns the exchanges that
//!                    became ready for a handler. With a wait it polls
//!                    again when the first poll left Dart nothing
//!   loop callbacks:  a receive completes -> the head is scanned and
//!                    parsed -> the connection goes on the ready list
//!   Dart:            handles it and answers, which only records the
//!                    answer. The next tick queues the send, and on
//!                    io_uring the sends and receives of a whole batch go
//!                    to the kernel in that tick's first poll.
//!
//! While Dart has nothing to do it parks a waiter thread on the loop's
//! host handle, which wakes it with one port message when the loop has
//! events or a deadline is due. Under load the isolate never gets there.

const abi = @import("abi.zig");
const server = @import("state_machine/server.zig");
const reactor = @import("state_machine/reactor.zig");
const conn = @import("state_machine/conn.zig");

pub const ExchangeView = abi.ExchangeView;
const Conn = conn.Conn;
const Response = @import("exports.zig").Response;

pub const id = 1;
pub const Server = server.Server;
pub const Reactor = reactor.Reactor;
pub const createReactor = reactor.create;
pub const stopReactor = Reactor.stopServing;
pub const destroyReactor = Reactor.destroy;
pub const tick = Reactor.tick;
pub const wakeDeadline = Reactor.wakeDeadline;
pub const clockUs = Reactor.clockUs;
pub const tickUs = Reactor.tickUs;

/// The calls this core exports, as exports.zig declares them.
pub const api = @import("exports.zig").Abi(@This());

comptime {
    @import("exports.zig").exportAll(api);
}

test {
    _ = abi;
    _ = @import("http.zig");
    _ = @import("ws.zig");
    _ = @import("mpsc.zig");
    _ = @import("state_machine/tls.zig");
    _ = @import("state_machine/tests.zig");
}

fn connOf(v: *ExchangeView) *Conn {
    return @fieldParentPtr("view", v);
}

pub fn responseOf(v: *ExchangeView) *Response {
    return &connOf(v).resp;
}

// The calls on an exchange, which exports.zig documents. Each records
// what Dart asked for, for the next tick to apply.

pub fn respond(v: *ExchangeView) void {
    const c = connOf(v);
    c.answer = .full;
    c.reactor.markDirty(c);
}

pub fn respondInline(v: *ExchangeView) void {
    const c = connOf(v);
    c.answer = .inline_response;
    c.reactor.markDirty(c);
}

pub fn respondStream(v: *ExchangeView) void {
    const c = connOf(v);
    c.answer = .stream;
    c.reactor.markDirty(c);
}

pub fn writeChunk(v: *ExchangeView, data: [*]u8, len: usize) bool {
    return connOf(v).dartChunk(data, len);
}

pub fn finishStream(v: *ExchangeView, ok: bool) void {
    const c = connOf(v);
    c.dart_finished = true;
    c.dart_finish_ok = ok;
    c.reactor.markDirty(c);
}

pub fn takeInbound(v: *ExchangeView) ?*conn.Chunk {
    return connOf(v).popInbound();
}

pub fn takeBatch(v: *ExchangeView) ?[]u8 {
    return connOf(v).takeBatch();
}

pub fn inboundTaken(v: *ExchangeView, chunk: *conn.Chunk) void {
    const c = connOf(v);
    c.reactor.gpa.destroy(chunk);
    // Dart took one, so the input may be read one further ahead.
    c.reactor.markDirty(c);
}

pub fn watch(v: *ExchangeView) void {
    const c = connOf(v);
    c.watch = true;
    c.reactor.markDirty(c);
}

pub fn abort(v: *ExchangeView) void {
    const c = connOf(v);
    c.aborted = true;
    c.reactor.markDirty(c);
}

pub fn hijack(v: *ExchangeView) void {
    const c = connOf(v);
    c.answer = .hijack;
    c.reactor.markDirty(c);
}

pub fn wsUpgrade(v: *ExchangeView) void {
    const c = connOf(v);
    c.answer = .upgrade;
    c.reactor.markDirty(c);
}

pub fn wsSend(v: *ExchangeView, data: ?[*]const u8, len: usize, opcode: u8) bool {
    return connOf(v).dartFrame(data, len, opcode);
}
