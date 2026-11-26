//! What either core reads from a server's TLS material on std alone, so
//! it holds whatever TLS library the core speaks through: the chain and
//! key as a library takes them, the checks the certificates pass, and the
//! digest that tells two binds apart.

const std = @import("std");
const abi = @import("abi.zig");
const pem_key = @import("pem_key.zig");

const Certificate = std.crypto.Certificate;

/// A server's certificate chain and private key as a TLS library takes
/// them: the chain as given, and the key unencrypted, in a form the
/// library reads.
pub const Identity = struct {
    chain: []const u8,
    key: []const u8,
    /// The key pem_key rewrapped, which `key` is, owned. Null when the key
    /// was given in a form the library reads.
    normalized: ?[]u8,

    /// Reads `pem`. The error names the half of it that cannot be used:
    /// error.CertificateChain, error.PrivateKey or error.Password.
    pub fn read(gpa: std.mem.Allocator, pem: *const abi.TlsPem) !Identity {
        const chain = pem.certificate_chain[0..pem.certificate_chain_len];
        const given = pem.private_key[0..pem.private_key_len];
        const password: ?[]const u8 = if (pem.password) |p| p[0..pem.password_len] else null;
        const normalized = pem_key.normalize(gpa, given, password) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Password => error.Password,
            error.Unsupported => error.PrivateKey,
        };
        var identity: Identity = .{ .chain = chain, .key = normalized orelse given, .normalized = normalized };
        errdefer identity.deinit(gpa);
        // A TLS library sends the chain as given. A certificate that is
        // unreadable, expired or shares a subject with another is refused
        // here.
        var bundle = certificateBundle(gpa, chain) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.CertificateChain,
        };
        bundle.deinit(gpa);
        return identity;
    }

    /// Wipes and frees the rewrapped key.
    pub fn deinit(self: *Identity, gpa: std.mem.Allocator) void {
        if (self.normalized) |plain| {
            std.crypto.secureZero(u8, plain);
            gpa.free(plain);
        }
        self.normalized = null;
    }
};

/// The CA certificates in `pem` a client certificate must chain to, or
/// null when it names none. error.ClientAuthorities when one is not a CA
/// certificate or cannot be read.
pub fn clientAuthorities(gpa: std.mem.Allocator, pem: *const abi.TlsPem) !?Certificate.Bundle {
    const ptr = pem.client_authorities orelse return null;
    const authorities = ptr[0..pem.client_authorities_len];
    var bundle = certificateBundle(gpa, authorities) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ClientAuthorities,
    };
    errdefer bundle.deinit(gpa);
    if (!allCertificateAuthorities(&bundle)) return error.ClientAuthorities;
    return bundle;
}

/// `pem`'s certificates in a std bundle, which drops one that is
/// unreadable, expired or whose subject another one has. error.Rejected
/// when it dropped any, or there were none.
pub fn certificateBundle(gpa: std.mem.Allocator, pem: []const u8) !Certificate.Bundle {
    const base64 = std.base64.standard.decoderWithIgnore(" \t\r\n");
    const io = std.Io.Threaded.global_single_threaded.io();
    const now = std.Io.Clock.real.now(io).toSeconds();
    var bundle: Certificate.Bundle = .empty;
    errdefer bundle.deinit(gpa);
    const begin_marker = "-----BEGIN CERTIFICATE-----";
    const end_marker = "-----END CERTIFICATE-----";
    var count: usize = 0;
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, pem, start, begin_marker)) |begin| {
        const cert_start = begin + begin_marker.len;
        const cert_end = std.mem.indexOfPos(u8, pem, cert_start, end_marker) orelse return error.Rejected;
        start = cert_end + end_marker.len;
        const encoded = std.mem.trim(u8, pem[cert_start..cert_end], " \t\r\n");
        const size = base64.calcSizeUpperBound(encoded.len);
        try bundle.bytes.ensureUnusedCapacity(gpa, size);
        const decoded_start: u32 = @intCast(bundle.bytes.items.len);
        const decoded = base64.decode(bundle.bytes.unusedCapacitySlice(), encoded) catch return error.Rejected;
        bundle.bytes.items.len += decoded;
        bundle.parseCert(gpa, decoded_start, now) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Rejected,
        };
        count += 1;
    }
    if (count == 0 or bundle.map.count() != count) return error.Rejected;
    return bundle;
}

/// Whether every certificate in `bundle` is a CA, as
/// isCertificateAuthority tells.
pub fn allCertificateAuthorities(bundle: *const Certificate.Bundle) bool {
    var certs = bundle.map.valueIterator();
    while (certs.next()) |index| {
        if (!isCertificateAuthority(.{ .buffer = bundle.bytes.items, .index = index.* })) return false;
    }
    return true;
}

/// Whether `cert` has basicConstraints with cA set. std verifies a chain
/// by issuer name, dates and signature alone, so this is the only check
/// that a client authority is one.
pub fn isCertificateAuthority(cert: Certificate) bool {
    const der = Certificate.der;
    const bytes = cert.buffer;
    const certificate = der.Element.parse(bytes, cert.index) catch return false;
    const tbs = der.Element.parse(bytes, certificate.slice.start) catch return false;
    // The version is an explicit [0]. Without it the certificate is v1,
    // which has no extensions.
    var elem = der.Element.parse(bytes, tbs.slice.start) catch return false;
    if (@as(u8, @bitCast(elem.identifier)) != 0xa0) return false;
    // serialNumber, signature, issuer, validity, subject,
    // subjectPublicKeyInfo, then the extensions as an explicit [3].
    for (0..7) |_| elem = der.Element.parse(bytes, elem.slice.end) catch return false;
    if (@as(u8, @bitCast(elem.identifier)) != 0xa3) return false;
    const extensions = der.Element.parse(bytes, elem.slice.start) catch return false;
    var ext_i = extensions.slice.start;
    while (ext_i < extensions.slice.end) {
        const extension = der.Element.parse(bytes, ext_i) catch return false;
        ext_i = extension.slice.end;
        const oid = der.Element.parse(bytes, extension.slice.start) catch return false;
        const id = Certificate.parseExtensionId(bytes, oid) catch continue;
        if (id != .basic_constraints) continue;
        // An optional critical flag comes before the value.
        var value = der.Element.parse(bytes, oid.slice.end) catch return false;
        if (value.identifier.tag == .boolean) {
            value = der.Element.parse(bytes, value.slice.end) catch return false;
        }
        // BasicConstraints is SEQUENCE { cA BOOLEAN DEFAULT FALSE, ... }.
        const constraints = der.Element.parse(bytes, value.slice.start) catch return false;
        if (constraints.slice.start == constraints.slice.end) return false;
        const ca = der.Element.parse(bytes, constraints.slice.start) catch return false;
        return ca.identifier.tag == .boolean and ca.slice.end > ca.slice.start and bytes[ca.slice.start] != 0;
    }
    return false;
}

/// SHA-256 over `pem`, its fields length-prefixed, or null without one.
pub fn tlsDigest(pem: ?*const abi.TlsPem) ?[std.crypto.hash.sha2.Sha256.digest_length]u8 {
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
