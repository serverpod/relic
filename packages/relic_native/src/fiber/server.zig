//! The fiber core's server: the shared one of src/server.zig, with
//! ztls's TLS and the accept of the acceptor's runtime.

const builtin = @import("builtin");
const zio = @import("zio");

pub const Server = @import("../server.zig").Server(Core);

const Core = struct {
    pub const Tls = @import("tls.zig").Tls;

    pub const Extra = struct {
        /// Shared by the acceptor's runtime and every reactor's on Windows
        /// only. On IOCP a socket is bound to one completion port for life,
        /// so the reactor sees a stream the acceptor took only when both poll
        /// the same port. Elsewhere sharing just puts one in-flight counter
        /// on every reactor's hot path.
        loop_group: zio.ev.LoopGroup = .{},
    };

    pub const runtimeOptions = @import("server.zig").runtimeOptions;

    pub fn accept(listener: zio.net.Server, timeout_ms: i32) !?zio.net.Stream {
        return listener.accept(.{ .timeout = .fromMilliseconds(@intCast(timeout_ms)) }) catch |err| switch (err) {
            error.Timeout => null,
            else => err,
        };
    }
};

/// The options of every runtime the server runs, the acceptor's and
/// each reactor's.
pub fn runtimeOptions(srv: *Server) zio.RuntimeOptions {
    return .{
        .executors = .exact(1),
        .loop_group = if (builtin.os.tag == .windows) &srv.extra.loop_group else null,
        // The committed size covers the deepest path on x86_64 and
        // aarch64, 131 KiB for a handshake that checks a client
        // certificate signed with RSA. A deeper task grows its stack,
        // since `tickWithSignalStack` gives its thread an alternate signal
        // stack. The 8 MiB reservation stays, because without stack
        // probes a big frame can jump the single guard page.
        .stack_pool = .{
            .maximum_size = 8 * 1024 * 1024,
            .committed_size = 144 * 1024,
        },
    };
}
