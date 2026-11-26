//! What the fiber core loads from a TLS PEM for ztls: the certificate
//! chain and key, and the client authorities.

const std = @import("std");
const tls = @import("ztls");
const tls_load = @import("../tls_load.zig");
const abi = @import("../abi.zig");
const TlsPem = abi.TlsPem;

/// What the connections of an HTTPS server authenticate with, owned by
/// the server.
pub const Tls = struct {
    /// The certificate chain and key every handshake presents.
    auth: *tls.CertKeyPair,
    /// The CA bundle a client certificate is checked against, when the
    /// handshake asks for one.
    client_auth: ?*tls.TrustStore,

    pub fn create(gpa: std.mem.Allocator, pem: *const TlsPem) !*Tls {
        const auth = try loadCertKeyPair(gpa, pem);
        errdefer freeCertKeyPair(gpa, auth);
        const client_auth = try loadClientAuth(gpa, pem);
        errdefer if (client_auth) |store| freeClientAuth(gpa, store);
        const self = try gpa.create(Tls);
        self.* = .{ .auth = auth, .client_auth = client_auth };
        return self;
    }

    pub fn destroy(self: *Tls, gpa: std.mem.Allocator) void {
        if (self.client_auth) |store| freeClientAuth(gpa, store);
        freeCertKeyPair(gpa, self.auth);
        gpa.destroy(self);
    }
};

/// Reads a server's certificate chain and private key, once per server.
fn loadCertKeyPair(gpa: std.mem.Allocator, pem: *const TlsPem) !*tls.CertKeyPair {
    var identity = try tls_load.Identity.read(gpa, pem);
    defer identity.deinit(gpa);
    const pair = try gpa.create(tls.CertKeyPair);
    errdefer gpa.destroy(pair);
    pair.* = tls.CertKeyPair.fromSlice(gpa, identity.chain, identity.key) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidKey, error.UnsupportedKey, error.KeyMismatch => return error.PrivateKey,
        else => return error.CertificateChain,
    };
    return pair;
}

fn freeCertKeyPair(gpa: std.mem.Allocator, pair: *tls.CertKeyPair) void {
    pair.deinit(gpa);
    gpa.destroy(pair);
}

/// Reads the CA certificates a client certificate must chain to, when the
/// handshake asks for one.
fn loadClientAuth(gpa: std.mem.Allocator, pem: *const TlsPem) !?*tls.TrustStore {
    var bundle = (try tls_load.clientAuthorities(gpa, pem)) orelse return null;
    bundle.deinit(gpa);
    const authorities = pem.client_authorities.?[0..pem.client_authorities_len];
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

fn freeClientAuth(gpa: std.mem.Allocator, store: *tls.TrustStore) void {
    store.deinit();
    gpa.destroy(store);
}
