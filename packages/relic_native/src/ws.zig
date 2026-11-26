//! WebSocket frames (RFC 6455) and permessage-deflate (RFC 7692).

const std = @import("std");
const z = @import("zlib");

/// The largest payload of a WebSocket control frame (RFC 6455 5.5).
pub const ws_control_max = 125;

pub const WsOpcode = enum(u4) {
    continuation = 0,
    text = 1,
    binary = 2,
    close = 8,
    ping = 9,
    pong = 10,
    _,

    pub fn isControl(self: WsOpcode) bool {
        return @backingInt(self) >= 8;
    }
};

/// What a chunk Dart takes with relic_ws_read is. Mirrored by `_WsKind`
/// in lib/src/native_web_socket.dart.
pub const WsKind = enum(u8) {
    text = 1,
    binary = 2,
    /// The peer's close frame, echoed already. Two bytes of code and the
    /// reason, or nothing when it carried no code.
    close = 3,
    /// The peer broke the protocol and got a close frame. Its code and
    /// reason.
    failed = 4,
    /// The connection ended without a close frame.
    dropped = 5,
};

pub const FrameHead = struct {
    fin: bool,
    /// The first frame of a compressed message (RFC 7692 6).
    rsv1: bool,
    opcode: WsOpcode,
    len: u64,
    mask: [4]u8,
};

/// The permessage-deflate terms of a WebSocket (RFC 7692), as Dart
/// negotiated them.
pub const WsDeflate = struct {
    enabled: bool = false,
    /// Every message from this side starts from an empty window.
    server_no_context_takeover: bool = false,
    /// Every message from the peer starts from an empty window.
    client_no_context_takeover: bool = false,
    /// The window this side compresses with, 9 to 15.
    server_window_bits: u8 = 15,
    /// The window the peer compresses with at most, 8 to 15.
    client_window_bits: u8 = 15,
    /// The deflate level, 1 to 9.
    level: u8 = 6,
    /// A message under this many bytes goes out as is.
    threshold: u32 = 0,
};

/// The four bytes a sync flush ends with, which the sender strips and the
/// receiver appends again (RFC 7692 7.2).
pub const deflate_tail = [_]u8{ 0x00, 0x00, 0xff, 0xff };

/// A raw deflate stream for the messages this side sends. The window
/// carries over between messages unless the terms say otherwise. zlib
/// keeps the stream's address, so one is initialised where it lives.
pub const Deflater = struct {
    strm: z.z_stream,

    pub fn init(self: *Deflater, terms: WsDeflate) error{ZlibFailed}!void {
        self.strm = std.mem.zeroes(z.z_stream);
        const rc = z.deflateInit2_(&self.strm, terms.level, z.Z_DEFLATED, -@as(c_int, terms.server_window_bits), 8, z.Z_DEFAULT_STRATEGY, z.ZLIB_VERSION, @sizeOf(z.z_stream));
        if (rc != z.Z_OK) return error.ZlibFailed;
    }

    pub fn deinit(self: *Deflater) void {
        _ = z.deflateEnd(&self.strm);
    }

    pub fn reset(self: *Deflater) void {
        _ = z.deflateReset(&self.strm);
    }

    /// Compresses `input` into `out`, flushed, with the sync-flush tail
    /// stripped. `out` is cleared first.
    pub fn compress(self: *Deflater, gpa: std.mem.Allocator, input: []const u8, out: *std.ArrayListUnmanaged(u8)) error{ OutOfMemory, ZlibFailed }!void {
        out.clearRetainingCapacity();
        self.strm.next_in = @constCast(input.ptr);
        self.strm.avail_in = @intCast(input.len);
        try out.ensureUnusedCapacity(gpa, z.deflateBound(&self.strm, @intCast(input.len)) + 16);
        while (true) {
            if (out.unusedCapacitySlice().len == 0) try out.ensureUnusedCapacity(gpa, out.capacity);
            const slot = out.unusedCapacitySlice();
            self.strm.next_out = slot.ptr;
            self.strm.avail_out = @intCast(slot.len);
            const rc = z.deflate(&self.strm, z.Z_SYNC_FLUSH);
            if (rc != z.Z_OK and rc != z.Z_BUF_ERROR) return error.ZlibFailed;
            out.items.len += slot.len - self.strm.avail_out;
            if (self.strm.avail_in == 0 and self.strm.avail_out != 0) break;
        }
        const n = out.items.len;
        if (n < 4 or !std.mem.eql(u8, out.items[n - 4 ..], &deflate_tail)) return error.ZlibFailed;
        out.items.len = n - 4;
    }
};

/// A raw inflate stream for the messages the peer sends.
pub const Inflater = struct {
    strm: z.z_stream,

    pub fn init(self: *Inflater, terms: WsDeflate) error{ZlibFailed}!void {
        self.strm = std.mem.zeroes(z.z_stream);
        const rc = z.inflateInit2_(&self.strm, -@as(c_int, terms.client_window_bits), z.ZLIB_VERSION, @sizeOf(z.z_stream));
        if (rc != z.Z_OK) return error.ZlibFailed;
    }

    pub fn deinit(self: *Inflater) void {
        _ = z.inflateEnd(&self.strm);
    }

    pub fn reset(self: *Inflater) void {
        _ = z.inflateReset(&self.strm);
    }

    /// Decompresses `input`, which ends with the sync-flush tail already,
    /// into `out`. `out` is cleared first. `TooBig` once it passes `max`.
    pub fn decompress(self: *Inflater, gpa: std.mem.Allocator, input: []const u8, out: *std.ArrayListUnmanaged(u8), max: u64) error{ OutOfMemory, Corrupt, TooBig }!void {
        out.clearRetainingCapacity();
        self.strm.next_in = @constCast(input.ptr);
        self.strm.avail_in = @intCast(input.len);
        try out.ensureUnusedCapacity(gpa, @max(input.len * 4, 1024));
        while (true) {
            if (out.unusedCapacitySlice().len == 0) try out.ensureUnusedCapacity(gpa, out.capacity);
            const slot = out.unusedCapacitySlice();
            self.strm.next_out = slot.ptr;
            self.strm.avail_out = @intCast(slot.len);
            const rc = z.inflate(&self.strm, z.Z_SYNC_FLUSH);
            out.items.len += slot.len - self.strm.avail_out;
            if (out.items.len > max) return error.TooBig;
            switch (rc) {
                z.Z_OK, z.Z_BUF_ERROR => {},
                // A final block ends the stream, which a peer should not
                // send but some do. The next message starts a fresh one.
                z.Z_STREAM_END => return self.reset(),
                else => return error.Corrupt,
            }
            if (self.strm.avail_in == 0 and self.strm.avail_out != 0) return;
            if (rc == z.Z_BUF_ERROR and self.strm.avail_out != 0) return error.Corrupt;
        }
    }
};

/// A frame the peer should not have sent, and the close code that answers
/// it. 1002 for a protocol error, 1009 for one too big.
pub const WsViolation = struct { code: u16, reason: []const u8 };

pub const FrameHeadResult = union(enum) { head: FrameHead, violation: WsViolation };

pub fn violation(code: u16, reason: []const u8) FrameHeadResult {
    return .{ .violation = .{ .code = code, .reason = reason } };
}

/// Reads a frame head as a server reads a client's (RFC 6455 5.2): no
/// reserved bit but RSV1 on the first frame of a message when `deflate`
/// was agreed (RFC 7692 6), a known opcode, a mask, a control frame in
/// one piece of at most 125 bytes, a continuation only inside a message
/// and a new message only outside one, and a payload within `max`.
pub fn readFrameHead(rd: *std.Io.Reader, in_message: bool, max: u64, deflate: bool) std.Io.Reader.Error!FrameHeadResult {
    const first = try rd.takeArray(2);
    const b0 = first[0];
    const b1 = first[1];
    if (b0 & 0x30 != 0) return violation(1002, "Reserved bits set");
    const rsv1 = b0 & 0x40 != 0;
    const fin = b0 & 0x80 != 0;
    const opcode: WsOpcode = @fromBackingInt(@intCast(@as(u4, @truncate(b0))));
    switch (opcode) {
        .continuation => if (!in_message) return violation(1002, "A continuation frame with no message to continue"),
        .text, .binary => if (in_message) return violation(1002, "A new message while one is still being fragmented"),
        .close, .ping, .pong => if (!fin) return violation(1002, "A control frame cannot be fragmented"),
        _ => return violation(1002, "Unknown opcode"),
    }
    if (rsv1 and (!deflate or opcode == .continuation or opcode.isControl())) return violation(1002, "Reserved bits set");
    if (b1 & 0x80 == 0) return violation(1002, "A client frame must be masked");
    var len: u64 = b1 & 0x7f;
    if (len >= 126) {
        if (opcode.isControl()) return violation(1002, "A control frame payload is at most 125 bytes");
        if (len == 126) {
            len = std.mem.readInt(u16, try rd.takeArray(2), .big);
        } else {
            const bytes = try rd.takeArray(8);
            if (bytes[0] & 0x80 != 0) return violation(1002, "The most significant bit of a 64-bit length must be 0");
            len = std.mem.readInt(u64, bytes, .big);
        }
    }
    if (len > max) return violation(1009, "Frame too big");
    return .{ .head = .{ .fin = fin, .rsv1 = rsv1, .opcode = opcode, .len = len, .mask = (try rd.takeArray(4)).* } };
}

/// XORs `data` with `mask`, repeated, sixteen bytes at a time.
pub fn unmask(data: []u8, mask: [4]u8) void {
    const Bytes16 = @Vector(16, u8);
    var pattern: [16]u8 = undefined;
    inline for (0..4) |k| pattern[k * 4 ..][0..4].* = mask;
    const repeated: Bytes16 = pattern;
    var i: usize = 0;
    while (i + 16 <= data.len) : (i += 16) {
        const block: Bytes16 = data[i..][0..16].*;
        data[i..][0..16].* = block ^ repeated;
    }
    for (data[i..], i..) |*b, k| b.* ^= mask[k & 3];
}

/// The head of a server frame with a payload of `len` bytes, at the front
/// of `out`. Never masked (RFC 6455 5.1), with the length in the fewest
/// bytes that hold it, and RSV1 set for a compressed payload.
pub fn frameHead(out: *[10]u8, opcode: WsOpcode, len: usize, rsv1: bool) []const u8 {
    out[0] = 0x80 | @as(u8, if (rsv1) 0x40 else 0) | @as(u8, @backingInt(opcode));
    if (len < 126) {
        out[1] = @intCast(len);
        return out[0..2];
    }
    if (len <= 0xffff) {
        out[1] = 126;
        std.mem.writeInt(u16, out[2..4], @intCast(len), .big);
        return out[0..4];
    }
    out[1] = 127;
    std.mem.writeInt(u64, out[2..10], len, .big);
    return out[0..10];
}

/// Writes a server frame, its frameHead and then its payload.
pub fn writeFrame(w: *std.Io.Writer, opcode: WsOpcode, payload: []const u8, rsv1: bool) !void {
    var head: [10]u8 = undefined;
    try w.writeAll(frameHead(&head, opcode, payload.len, rsv1));
    try w.writeAll(payload);
}

/// Close codes a peer may send (RFC 6455 7.4 and the IANA registry).
/// 1004 is not defined, and 1005, 1006 and 1015 are for local use.
pub fn isValidCloseCode(code: u16) bool {
    return (code >= 1000 and code <= 1003) or (code >= 1007 and code <= 1014) or (code >= 3000 and code <= 4999);
}

test "ws: a frame head is read as a server reads a client's" {
    var in: std.Io.Reader = .fixed(&.{ 0x81, 0x83, 1, 2, 3, 4, 'a', 'b', 'c' });
    const head = (try readFrameHead(&in, false, 1 << 20, false)).head;
    try std.testing.expect(head.fin);
    try std.testing.expectEqual(WsOpcode.text, head.opcode);
    try std.testing.expectEqual(@as(u64, 3), head.len);
    try std.testing.expectEqual([4]u8{ 1, 2, 3, 4 }, head.mask);
    // The payload is left for the caller.
    try std.testing.expectEqual(@as(usize, 3), in.bufferedLen());

    var two: std.Io.Reader = .fixed(&.{ 0x82, 0xfe, 0x01, 0x00, 0, 0, 0, 0 });
    try std.testing.expectEqual(@as(u64, 256), (try readFrameHead(&two, false, 1 << 20, false)).head.len);
    var eight: std.Io.Reader = .fixed(&.{ 0x82, 0xff, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0 });
    try std.testing.expectEqual(@as(u64, 1 << 16), (try readFrameHead(&eight, false, 1 << 20, false)).head.len);

    // What may continue a message, and what may interrupt one.
    var cont: std.Io.Reader = .fixed(&.{ 0x80, 0x80, 0, 0, 0, 0 });
    try std.testing.expectEqual(WsOpcode.continuation, (try readFrameHead(&cont, true, 1 << 20, false)).head.opcode);
    var ping: std.Io.Reader = .fixed(&.{ 0x89, 0x80, 0, 0, 0, 0 });
    try std.testing.expectEqual(WsOpcode.ping, (try readFrameHead(&ping, true, 1 << 20, false)).head.opcode);
}

test "ws: a frame the peer may not send is refused with its close code" {
    const Case = struct { bytes: []const u8, in_message: bool = false, max: u64 = 1 << 20, code: u16 };
    const cases = [_]Case{
        .{ .bytes = &.{ 0x81, 0x01, 'a' }, .code = 1002 }, // unmasked
        .{ .bytes = &.{ 0xc1, 0x80, 0, 0, 0, 0 }, .code = 1002 }, // RSV1
        .{ .bytes = &.{ 0x83, 0x80, 0, 0, 0, 0 }, .code = 1002 }, // opcode 3
        .{ .bytes = &.{ 0x09, 0x80, 0, 0, 0, 0 }, .code = 1002 }, // a fragmented ping
        .{ .bytes = &.{ 0x89, 0xfe, 0, 126, 0, 0, 0, 0 }, .code = 1002 }, // a ping of 126 bytes
        .{ .bytes = &.{ 0x80, 0x80, 0, 0, 0, 0 }, .code = 1002 }, // a continuation outside a message
        .{ .bytes = &.{ 0x81, 0x80, 0, 0, 0, 0 }, .in_message = true, .code = 1002 }, // text inside one
        .{ .bytes = &.{ 0x82, 0xff, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, .code = 1002 }, // a 64-bit length with its top bit
        .{ .bytes = &.{ 0x82, 0xfe, 0x10, 0x00, 0, 0, 0, 0 }, .max = 4095, .code = 1009 }, // 4096 over a limit of 4095
    };
    for (cases) |case| {
        var in: std.Io.Reader = .fixed(case.bytes);
        const result = try readFrameHead(&in, case.in_message, case.max, false);
        try std.testing.expectEqual(case.code, result.violation.code);
    }
}

test "ws: unmask reaches past the vector blocks into the tail" {
    var data: [37]u8 = undefined;
    for (&data, 0..) |*b, i| b.* = @intCast(i);
    const mask = [4]u8{ 0xa5, 0x5a, 0x0f, 0xf0 };
    unmask(&data, mask);
    for (data, 0..) |b, i| try std.testing.expectEqual(@as(u8, @intCast(i)) ^ mask[i & 3], b);
}

test "ws: a server frame reads back through the client parser" {
    const sizes = [_]usize{ 0, 125, 126, 65535, 65536 };
    for (sizes) |size| {
        const payload = try std.testing.allocator.alloc(u8, size);
        defer std.testing.allocator.free(payload);
        @memset(payload, 'x');
        const buf = try std.testing.allocator.alloc(u8, size + 10);
        defer std.testing.allocator.free(buf);
        var out: std.Io.Writer = .fixed(buf);
        try writeFrame(&out, .binary, payload, false);
        const written = out.buffered();
        const head_len = written.len - size;
        try std.testing.expectEqual(@as(usize, if (size < 126) 2 else if (size <= 0xffff) 4 else 10), head_len);

        // A client's copy of it: the mask bit set and a zero mask, which
        // changes no payload byte.
        const masked = try std.testing.allocator.alloc(u8, written.len + 4);
        defer std.testing.allocator.free(masked);
        @memcpy(masked[0..head_len], written[0..head_len]);
        masked[1] |= 0x80;
        @memset(masked[head_len .. head_len + 4], 0);
        @memcpy(masked[head_len + 4 ..], written[head_len..]);
        var in: std.Io.Reader = .fixed(masked);
        const head = (try readFrameHead(&in, false, 1 << 20, false)).head;
        try std.testing.expectEqual(WsOpcode.binary, head.opcode);
        try std.testing.expectEqual(@as(u64, size), head.len);
        try std.testing.expectEqual(size, in.bufferedLen());
    }
}

test "ws: RSV1 is for the first data frame of a compressed message" {
    var first: std.Io.Reader = .fixed(&.{ 0xc1, 0x80, 0, 0, 0, 0 });
    try std.testing.expect((try readFrameHead(&first, false, 1 << 20, true)).head.rsv1);
    var plain: std.Io.Reader = .fixed(&.{ 0x81, 0x80, 0, 0, 0, 0 });
    try std.testing.expect(!(try readFrameHead(&plain, false, 1 << 20, true)).head.rsv1);

    const refused = [_][]const u8{
        &.{ 0xc1, 0x80, 0, 0, 0, 0 }, // not agreed
        &.{ 0x40, 0x80, 0, 0, 0, 0 }, // on a continuation
        &.{ 0xc9, 0x80, 0, 0, 0, 0 }, // on a ping
    };
    for (refused, 0..) |bytes, i| {
        var in: std.Io.Reader = .fixed(bytes);
        const result = try readFrameHead(&in, i == 1, 1 << 20, i != 0);
        try std.testing.expectEqual(@as(u16, 1002), result.violation.code);
    }
}

test "ws: a message deflates, loses its tail, and inflates back" {
    const gpa = std.testing.allocator;
    const terms: WsDeflate = .{ .enabled = true, .server_window_bits = 12, .client_window_bits = 12 };
    var deflater: Deflater = undefined;
    try deflater.init(terms);
    defer deflater.deinit();
    var inflater: Inflater = undefined;
    try inflater.init(terms);
    defer inflater.deinit();
    var packed_: std.ArrayListUnmanaged(u8) = .empty;
    defer packed_.deinit(gpa);
    var back: std.ArrayListUnmanaged(u8) = .empty;
    defer back.deinit(gpa);

    const text = "tick tock tick tock tick tock tick tock tick tock tick tock";
    // Twice over, so the second message leans on the window of the first.
    for (0..2) |_| {
        try deflater.compress(gpa, text, &packed_);
        try std.testing.expect(packed_.items.len < text.len);
        try std.testing.expect(!std.mem.endsWith(u8, packed_.items, &deflate_tail));
        try packed_.appendSlice(gpa, &deflate_tail);
        try inflater.decompress(gpa, packed_.items, &back, 1 << 20);
        try std.testing.expectEqualStrings(text, back.items);
    }

    // The cap is on the inflated size.
    try deflater.compress(gpa, text, &packed_);
    try packed_.appendSlice(gpa, &deflate_tail);
    try std.testing.expectError(error.TooBig, inflater.decompress(gpa, packed_.items, &back, 10));

    // Bytes that are no deflate stream.
    inflater.reset();
    try std.testing.expectError(error.Corrupt, inflater.decompress(gpa, &.{ 0xff, 0xff, 0xff, 0xff, 0, 0, 0xff, 0xff }, &back, 1 << 20));
}

test "ws: the close codes a peer may send" {
    for ([_]u16{ 1000, 1001, 1003, 1007, 1011, 1014, 3000, 4999 }) |code| try std.testing.expect(isValidCloseCode(code));
    for ([_]u16{ 0, 999, 1004, 1005, 1006, 1015, 1016, 2999, 5000 }) |code| try std.testing.expect(!isValidCloseCode(code));
}
