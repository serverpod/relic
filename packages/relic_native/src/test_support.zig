//! What the Zig tests of a core share: the options of a test server
//! and the PEMs it binds with.

const abi = @import("abi.zig");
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
