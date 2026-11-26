//! The state machine core's server: the shared one of src/server.zig,
//! with a plain accept and no TLS.

const std = @import("std");
const zio = @import("zio");
const abi = @import("../abi.zig");

pub const Server = @import("../server.zig").Server(Core);

const Core = struct {
    /// No TLS: a bind with a PEM fails. The errors are those Server.bind
    /// tells apart.
    pub const Tls = struct {
        pub fn create(_: std.mem.Allocator, _: *const abi.TlsPem) error{ TlsUnsupported, CertificateChain, PrivateKey, ClientAuthorities, Password }!*Tls {
            return error.TlsUnsupported;
        }

        pub fn destroy(_: *Tls, _: std.mem.Allocator) void {}
    };
    pub const Extra = struct {};

    pub fn runtimeOptions(_: *Server) zio.RuntimeOptions {
        return .{ .executors = .exact(1) };
    }

    /// A plain accept, not one of the runtime's: on IOCP that one binds
    /// the socket to the acceptor's completion port for good, and the
    /// reactor's loop could then not take its completions.
    pub fn accept(listener: zio.net.Server, timeout_ms: i32) !?zio.net.Stream {
        const net = zio.os.net;
        var fds = [_]net.pollfd{.{ .fd = listener.socket.handle, .events = net.POLL.IN, .revents = 0 }};
        if (try net.poll(&fds, timeout_ms) == 0) return null;
        var address: zio.net.Address = undefined;
        var address_len: net.socklen_t = @sizeOf(zio.net.Address);
        const handle = net.accept(listener.socket.handle, &address.any, &address_len, .{ .nonblocking = true }) catch |err| switch (err) {
            error.WouldBlock, error.ConnectionAborted => return null,
            else => return err,
        };
        return .{ .socket = .{ .handle = handle, .address = address } };
    }
};
