//! What the Zig tests of both cores share: the options of a test
//! server, the PEMs it binds with, the client that talks to it, and a
//! sleep.

const std = @import("std");
const builtin = @import("builtin");
const zio = @import("zio");
const abi = @import("abi.zig");
const threadIo = @import("reactor.zig").threadIo;
const test_certs = @import("test_certs");

/// Options for a test server: up to four reactors, no timeouts and no
/// limit on connections.
pub const test_options: abi.Options = .{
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

/// A PEM of `chain` and `key`, with no password and no client
/// authorities.
pub fn testPem(chain: []const u8, key: []const u8) abi.TlsPem {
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

/// The test certificate and key, with `authorities` to check client
/// certificates against.
pub fn testPemClientAuthorities(authorities: []const u8) abi.TlsPem {
    var pem = testPem(test_certs.chain, test_certs.key);
    pem.client_authorities = authorities.ptr;
    pem.client_authorities_len = authorities.len;
    return pem;
}

/// A PEM of `chain` and `key`, with `password` when it is not null.
pub fn testPemPassword(chain: []const u8, key: []const u8, password: ?[]const u8) abi.TlsPem {
    var pem = testPem(chain, key);
    if (password) |p| {
        pem.password = p.ptr;
        pem.password_len = p.len;
    }
    return pem;
}

/// SO_LINGER, which zio names on POSIX only. Winsock's is 0x0080.
const so_linger: u32 = if (builtin.os.tag == .windows) 0x0080 else zio.os.net.SO.LINGER;

/// A blocking loopback client on zio's plain sockets, outside any loop.
pub const TestClient = struct {
    pub const net = zio.os.net;

    fd: net.fd_t,

    pub fn connect(port: u16) !TestClient {
        const fd = try net.socket(.ipv4, .stream, .tcp, .{ .nonblocking = false });
        errdefer net.close(fd);
        const address = zio.net.IpAddress.initIp4(.{ 127, 0, 0, 1 }, port);
        try net.connect(fd, &address.any, @sizeOf(net.sockaddr.in));
        return .{ .fd = fd };
    }

    pub fn close(self: TestClient) void {
        net.close(self.fd);
    }

    /// Ends the connection as a peer that hangs up, and leaves the
    /// descriptor to `close`.
    pub fn hangUp(self: TestClient) void {
        net.shutdown(self.fd, .both) catch {};
    }

    /// Closes the connection with a reset: SO_LINGER on with a zero
    /// timeout, then the close. Its struct is two ints, or two u_shorts
    /// on Windows.
    pub fn reset(self: TestClient) void {
        const linger = if (builtin.os.tag == .windows) [2]u16{ 1, 0 } else [2]c_int{ 1, 0 };
        net.setsockopt(self.fd, net.SOL.SOCKET, so_linger, std.mem.asBytes(&linger)) catch {};
        net.close(self.fd);
    }

    pub fn writeAll(self: TestClient, bytes: []const u8) !void {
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

    /// Whether bytes, or the end of the stream, came within `ms`.
    pub fn waitReadable(self: TestClient, ms: i32) !bool {
        var fds = [_]net.pollfd{.{ .fd = self.fd, .events = net.POLL.IN, .revents = 0 }};
        return try net.poll(&fds, ms) != 0;
    }

    /// Reads what has arrived, without waiting for more.
    pub fn readSome(self: TestClient, buffer: []u8) !usize {
        if (!try self.waitReadable(0)) return 0;
        return self.recv(buffer);
    }

    /// Waits for bytes and reads what has arrived, or 0 at the end of the
    /// stream.
    pub fn recv(self: TestClient, buffer: []u8) !usize {
        var buffers = [_]net.iovec{
            if (builtin.os.tag == .windows)
                .{ .len = @intCast(buffer.len), .buf = buffer.ptr }
            else
                .{ .base = buffer.ptr, .len = buffer.len },
        };
        return try net.recv(self.fd, &buffers, .{});
    }
};

/// A peer on a thread of its own that sends `request` once it has read
/// `reply_len` bytes from `client`.
pub const FollowUpClient = struct {
    client: TestClient,
    reply_len: usize,
    request: []const u8,
    err: ?anyerror = null,

    pub fn start(self: *FollowUpClient) !std.Thread {
        return std.Thread.spawn(.{}, run, .{self});
    }

    fn run(self: *FollowUpClient) void {
        self.followUp() catch |err| {
            self.err = err;
        };
    }

    fn followUp(self: *FollowUpClient) !void {
        var reply: [256]u8 = undefined;
        var total: usize = 0;
        while (total < self.reply_len) {
            const n = try self.client.recv(reply[0..@min(reply.len, self.reply_len - total)]);
            if (n == 0) return error.EndOfStream;
            total += n;
        }
        try self.client.writeAll(self.request);
    }
};

pub fn sleepMs(ms: u32) void {
    threadIo().sleep(.fromMilliseconds(ms), .awake) catch {};
}
