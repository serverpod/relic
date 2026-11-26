//! The intrusive queue both cores hand values between threads with.

const std = @import("std");

/// The link a queued value embeds.
pub const Node = struct {
    next: std.atomic.Value(?*Node) = .init(null),
};

/// Intrusive MPSC queue (Vyukov), for what crosses from the acceptor
/// thread to a reactor. Producers on any thread, one consumer.
pub const Mpsc = struct {
    head: std.atomic.Value(*Node), // producers swap here
    tail: *Node, // consumer only
    stub: Node = .{},

    pub fn init(self: *Mpsc) void {
        self.* = .{ .head = .init(&self.stub), .tail = &self.stub };
    }

    pub fn push(self: *Mpsc, n: *Node) void {
        n.next.store(null, .monotonic);
        const prev = self.head.swap(n, .acq_rel);
        prev.next.store(n, .release);
    }

    pub fn pop(self: *Mpsc) ?*Node {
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
