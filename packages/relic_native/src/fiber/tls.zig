//! What the fiber core loads from a TLS PEM for ztls: the certificate
//! chain and key, the client authorities, and the digest that tells two
//! binds of one group apart.

const std = @import("std");
const tls = @import("ztls");
const pem_key = @import("../pem_key.zig");
const tls_load = @import("../tls_load.zig");
const abi = @import("../abi.zig");
const TlsPem = abi.TlsPem;

/// Reads a server's certificate chain and private key, once per server.
pub fn loadCertKeyPair(gpa: std.mem.Allocator, pem: *const TlsPem) !*tls.CertKeyPair {
    const chain = pem.certificate_chain[0..pem.certificate_chain_len];
    const given = pem.private_key[0..pem.private_key_len];
    const password: ?[]const u8 = if (pem.password) |p| p[0..pem.password_len] else null;
    const normalized = pem_key.normalize(gpa, given, password) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Password => error.Password,
        error.Unsupported => error.PrivateKey,
    };
    defer {
        if (normalized) |plain| {
            std.crypto.secureZero(u8, plain);
            gpa.free(plain);
        }
    }
    const key = normalized orelse given;
    // ztls sends the chain as given. A certificate that is unreadable,
    // expired or shares a subject with another is refused here, as
    // before ztls.
    var bundle = tls_load.certificateBundle(gpa, chain) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.CertificateChain,
    };
    defer bundle.deinit(gpa);
    const pair = try gpa.create(tls.CertKeyPair);
    errdefer gpa.destroy(pair);
    pair.* = tls.CertKeyPair.fromSlice(gpa, chain, key) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidKey, error.UnsupportedKey, error.KeyMismatch => return error.PrivateKey,
        else => return error.CertificateChain,
    };
    return pair;
}

pub fn freeCertKeyPair(gpa: std.mem.Allocator, pair: *tls.CertKeyPair) void {
    pair.deinit(gpa);
    gpa.destroy(pair);
}

/// Reads the CA certificates a client certificate must chain to, when the
/// handshake asks for one.
pub fn loadClientAuth(gpa: std.mem.Allocator, pem: *const TlsPem) !?*tls.TrustStore {
    const ptr = pem.client_authorities orelse return null;
    const authorities = ptr[0..pem.client_authorities_len];
    var bundle = tls_load.certificateBundle(gpa, authorities) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ClientAuthorities,
    };
    defer bundle.deinit(gpa);
    if (!tls_load.allCertificateAuthorities(&bundle)) return error.ClientAuthorities;
    const store = try gpa.create(tls.TrustStore);
    errdefer gpa.destroy(store);
    store.* = tls.TrustStore.init() catch return error.OutOfMemory;
    errdefer store.deinit();
    store.addPem(gpa, authorities) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ClientAuthorities,
    };
    return store;
}

pub fn freeClientAuth(gpa: std.mem.Allocator, store: *tls.TrustStore) void {
    store.deinit();
    gpa.destroy(store);
}

/// SHA-256 over `pem`, its fields length-prefixed, or null without one.
pub fn tlsDigest(pem: ?*const TlsPem) ?[std.crypto.hash.sha2.Sha256.digest_length]u8 {
    const p = pem orelse return null;
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    const parts = [_][]const u8{
        p.certificate_chain[0..p.certificate_chain_len],
        p.private_key[0..p.private_key_len],
        if (p.password) |w| w[0..p.password_len] else "",
        if (p.client_authorities) |a| a[0..p.client_authorities_len] else "",
    };
    for (parts) |part| {
        const len: u64 = part.len;
        h.update(std.mem.asBytes(&len));
        h.update(part);
    }
    h.update(&.{ @intFromBool(p.password != null), @intFromBool(p.client_authorities != null) });
    return h.finalResult();
}
