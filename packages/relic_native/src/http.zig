//! HTTP/1.1 request heads and bodies, parsed and framed, and the
//! IMF-fixdate.

const std = @import("std");
const abi = @import("abi.zig");
const header_names = @import("header_names.zig");
const name_lookup = @import("name_lookup.zig");

const HeaderSlot = abi.HeaderSlot;
const http_date_len = abi.http_date_len;

pub const max_head = 16 * 1024;
pub const max_headers = 128;

/// Bytes per inbound chunk of a streamed request body.
pub const in_chunk_size = 64 * 1024;
/// Chunks of a streamed request body read ahead of Dart.
pub const in_credit = 4;
/// A body Dart left unread is drained up to this many bytes to keep the
/// connection, and the connection closes beyond that.
pub const max_discard = 4 << 20;
/// The largest inline body buffer a connection keeps for its next
/// request. A larger one is freed when its request is done.
pub const body_store_keep = 64 * 1024;

pub fn off(base: []const u8, s: []const u8) u32 {
    return @intCast(@intFromPtr(s.ptr) - @intFromPtr(base.ptr));
}

pub const ParseHeadError = error{ TooManyHeaders, MalformedHead };

pub const Head = std.http.Server.Request.Head;

/// What the head says. The request line, the fields that frame the
/// message, and where every header field sits.
pub const ParsedHead = struct { head: Head, count: u32, host_slot: i32 };

/// Parses the head that HeadScan split into `lines`, copies it into
/// `head_copy` when one is given, and fills `slots` with where each header
/// field sits in it.
///
/// A head that lives in a reader buffer the body read reuses goes to Dart
/// as the copy. Offsets computed against the original hold for the copy.
///
/// Every line must end in CRLF, the head in an empty line, and every
/// field line must hold a colon and start with neither space nor tab
/// (RFC 9112 5.1 and 5.2). The std.http head parser accepts a bare LF
/// as a terminator and can end a head one line early.
///
/// A field name must be a token, which rules out whitespace before the
/// colon, and a field value must hold no control character but a tab
/// (RFC 9110 5.1 and 5.5). A NUL or a bare CR that reached a handler
/// could be echoed into a response or passed upstream as a line break.
///
/// The request line and the framing fields read as
/// `std.http.Server.Request.Head.parse` reads them, which a test holds
/// this to, but for the spelling of transfer codings. That parser is not
/// used. It splits the head with a two-byte sequence search and compares
/// every field name against six names, which sampled at four percent of
/// the isolate.
pub fn parseHead(bytes: []const u8, lines: []const Line, head_copy: ?[]u8, slots: []HeaderSlot) ParseHeadError!ParsedHead {
    if (!std.mem.endsWith(u8, bytes, "\r\n\r\n")) return error.MalformedHead;
    if (lines.len == 0) return error.MalformedHead;
    var head = try parseRequestLine(bytes[lines[0].start..lines[0].end]);
    var n: u32 = 0;
    var host_slot: i32 = -1;
    var framing: Framing = .{};
    for (lines[1..]) |ln| {
        const line_start: usize = ln.start;
        const line = bytes[ln.start..ln.end];
        if (line.len == 0) continue;
        if (line[0] == ' ' or line[0] == '\t') return error.MalformedHead;
        if (ln.colon == Line.no_colon) return error.MalformedHead;
        const colon: usize = ln.colon - ln.start;
        if (n == slots.len) return error.TooManyHeaders;
        const id = lookupName(bytes, line_start, colon) orelse return error.MalformedHead;
        // OWS around the value is SP / HTAB (RFC 9112 5).
        var value_start = colon + 1;
        while (value_start < line.len and (line[value_start] == ' ' or line[value_start] == '\t')) value_start += 1;
        var value_end = line.len;
        while (value_end > value_start and (line[value_end - 1] == ' ' or line[value_end - 1] == '\t')) value_end -= 1;
        const value = line[value_start..value_end];
        slots[n] = .{
            .name_off = @intCast(line_start),
            .name_id = id,
            .value_off = @intCast(line_start + value_start),
            .value_len = @intCast(value.len),
        };
        switch (id) {
            header_names.host => {
                // A second Host gets a 400 (RFC 9112 3.2). A proxy in
                // front and this server could otherwise route on
                // different ones.
                if (host_slot >= 0) return error.MalformedHead;
                host_slot = @intCast(n);
            },
            header_names.expect,
            header_names.connection,
            header_names.content_type,
            header_names.content_length,
            header_names.transfer_encoding,
            => try readFraming(&head, &framing, id, value),
            else => {},
        }
        n += 1;
    }
    // HTTP/1.1 requires Host (RFC 9112 3.2). An HTTP/1.0 request without
    // one resolves to the listener address on the Dart side.
    if (head.version == .@"HTTP/1.1" and host_slot < 0) return error.MalformedHead;
    // Transfer-Encoding beside Content-Length gets a 400 (RFC 9112 6.3).
    // A proxy in front and this server could otherwise frame the body
    // differently, which is request smuggling.
    if (framing.transfer_encoded and head.content_length != null) return error.MalformedHead;
    // Without chunked as the last coding nothing says where the body ends,
    // and its bytes would read as the next request (RFC 9112 6.3).
    if (framing.transfer_encoded and head.transfer_encoding != .chunked) return error.MalformedHead;
    // Every Connection line counts, and close wins (RFC 9112 9.3).
    head.keep_alive = !framing.close_option and switch (head.version) {
        .@"HTTP/1.1" => true,
        // Framing of an HTTP/1.0 message with Transfer-Encoding counts as
        // faulty, so the connection closes after it (RFC 9112 6.1).
        .@"HTTP/1.0" => framing.keep_alive_option and !framing.transfer_encoded,
    };
    if (head_copy) |copy| @memcpy(copy[0..bytes.len], bytes);
    return .{ .head = head, .count = n, .host_slot = host_slot };
}

/// What parseHead gathers from the header lines that frame the message.
const Framing = struct {
    transfer_encoded: bool = false,
    close_option: bool = false,
    keep_alive_option: bool = false,
};

/// Reads one of the header lines that frame the message into `head` and
/// `framing`. Out of parseHead's loop, whose every line pays for the
/// registers these take.
noinline fn readFraming(head: *Head, framing: *Framing, id: i32, value: []const u8) ParseHeadError!void {
    switch (id) {
        header_names.expect => head.expect = value,
        header_names.connection => {
            framing.close_option = framing.close_option or connectionHas(value, "close");
            framing.keep_alive_option = framing.keep_alive_option or connectionHas(value, "keep-alive");
        },
        header_names.content_type => {
            // A second Content-Type gets a 400. A filter in front and
            // this server could otherwise read the body as different
            // types, as in CVE-2023-38199.
            if (head.content_type != null) return error.MalformedHead;
            head.content_type = value;
        },
        header_names.content_length => {
            if (head.content_length != null) return error.MalformedHead;
            head.content_length = parseContentLength(value) orelse return error.MalformedHead;
        },
        header_names.transfer_encoding => {
            framing.transfer_encoded = true;
            try parseTransferEncoding(head, value);
        },
        else => unreachable,
    }
}

/// The index of `method` in `_methods` of lib/src/native_adapter.dart, or
/// null for a method relic has no Method for.
pub fn dartMethod(method: std.http.Method) ?u8 {
    return switch (method) {
        .GET => 0,
        .HEAD => 1,
        .POST => 2,
        .PUT => 3,
        .DELETE => 4,
        .CONNECT => 5,
        .OPTIONS => 6,
        .TRACE => 7,
        .PATCH => 8,
        .QUERY => null,
    };
}

/// `METHOD target HTTP/1.x`, with the target taken as everything between
/// the first space and the last.
/// A line of the head: `bytes[start..end)` without its CR LF, and the
/// offset of its first colon, or `no_colon`.
pub const Line = struct {
    start: u32,
    colon: u32,
    end: u32,

    pub const no_colon = std.math.maxInt(u32);
};

/// Splits a head into lines and checks it as its bytes arrive, sixteen
/// at a time: no control character but HTAB and the CR LF pairs, so a
/// bare LF, a stray CR and DEL are MalformedHead, and more lines than
/// `lines` holds is TooManyHeaders. The empty line ends the head, and no
/// byte after it is looked at, since a body or the next request follows.
pub const HeadScan = struct {
    lines: []Line,
    count: usize = 0,
    /// How far `feed` has looked.
    pos: usize = 0,
    /// The byte before `pos` was a CR, so the one at `pos` must be the LF.
    after_cr: bool = false,
    line_start: u32 = 0,
    colon: u32 = Line.no_colon,
    /// The lines before the empty one that ends the head: 1 for a head,
    /// whose request line comes first, and 0 for a chunked trailer.
    leading: usize = 1,

    /// Looks at `bytes[pos..]`, where `bytes` starts where the head does
    /// and holds every byte an earlier call looked at. Returns the head's
    /// length once its empty line is in, and null while it is not.
    pub fn feed(scan: *HeadScan, bytes: []const u8) ParseHeadError!?usize {
        // The state lives in locals while the loops run, which keeps it in
        // registers, as the stores into `lines` could alias `scan`.
        var count = scan.count;
        var line_start = scan.line_start;
        var colon = scan.colon;
        var after_cr = scan.after_cr;
        var i = scan.pos;
        defer {
            scan.count = count;
            scan.line_start = line_start;
            scan.colon = colon;
            scan.after_cr = after_cr;
            scan.pos = i;
        }
        const Bytes16 = @Vector(16, u8);
        while (i + 16 <= bytes.len) : (i += 16) {
            const block: Bytes16 = bytes[i..][0..16].*;
            const ctl: u16 = @bitCast(@min(block, @as(Bytes16, @splat(' ' - 1))) == block);
            const del: u16 = @bitCast(block == @as(Bytes16, @splat(0x7f)));
            const col: u16 = @bitCast(block == @as(Bytes16, @splat(':')));
            const wanted_col = if (colon == Line.no_colon) col else 0;
            if (ctl | del | wanted_col == 0) {
                if (after_cr) return error.MalformedHead;
                continue;
            }
            const tab: u16 = @bitCast(block == @as(Bytes16, @splat('\t')));
            const cr: u16 = @bitCast(block == @as(Bytes16, @splat('\r')));
            const lf: u16 = @bitCast(block == @as(Bytes16, @splat('\n')));
            // Bit i of cr wants bit i + 1 of lf, and only those.
            const unpaired = ((cr << 1) | @as(u16, @intFromBool(after_cr))) ^ lf;
            const bad = del | (ctl & ~tab & ~(cr | lf)) | unpaired;
            // Only the bytes up to the first bad one count, and only if
            // the head ends before it.
            const before_bad: u16 = @truncate((@as(u17, 1) << @ctz(bad)) - 1);
            var events = (lf | col) & before_bad;
            while (events != 0) : (events &= events - 1) {
                const bit: u4 = @intCast(@ctz(events));
                const at: u32 = @intCast(i + bit);
                if (lf >> bit & 1 != 0) {
                    if (try scan.endLine(&count, &line_start, &colon, at)) {
                        i = at + 1;
                        return i;
                    }
                } else if (colon == Line.no_colon) {
                    colon = at;
                }
            }
            if (bad != 0) return error.MalformedHead;
            after_cr = cr >> 15 != 0;
        }
        while (i < bytes.len) : (i += 1) {
            const c = bytes[i];
            const is_cr = c == '\r';
            const is_lf = c == '\n';
            if (c == 0x7f or (c < ' ' and c != '\t' and !is_cr and !is_lf)) return error.MalformedHead;
            if (after_cr != is_lf) return error.MalformedHead;
            after_cr = is_cr;
            if (is_lf) {
                if (try scan.endLine(&count, &line_start, &colon, @intCast(i))) {
                    i += 1;
                    return i;
                }
            } else if (c == ':' and colon == Line.no_colon) {
                colon = @intCast(i);
            }
        }
        return null;
    }

    /// Records the line the LF at `at` ends. True when it is the empty
    /// line that ends the head.
    pub inline fn endLine(scan: *const HeadScan, count: *usize, line_start: *u32, colon: *u32, at: u32) ParseHeadError!bool {
        if (count.* == scan.lines.len) return error.TooManyHeaders;
        const line: Line = .{ .start = line_start.*, .colon = colon.*, .end = at - 1 };
        scan.lines[count.*] = line;
        count.* += 1;
        line_start.* = at + 1;
        colon.* = Line.no_colon;
        return line.start == line.end and count.* > scan.leading;
    }
};

/// Splits `bytes`, the whole of a head or less, into `lines` as
/// HeadScan does, and returns the line count.
pub fn scanHead(bytes: []const u8, lines: []Line) ParseHeadError!usize {
    var scan: HeadScan = .{ .lines = lines };
    if (try scan.feed(bytes) == null and scan.after_cr) return error.MalformedHead;
    return scan.count;
}

/// Reads until the head of the next request is in `in`'s buffer, as
/// `std.http.Reader.receiveHead` does, splitting it into `scan.lines` on
/// the way, and takes it out of the buffer. A head that does not fit the
/// buffer is HttpHeadersOversize.
pub fn receiveHead(in: *std.Io.Reader, scan: *HeadScan) ReceiveHeadError![]const u8 {
    while (true) {
        const buffered = in.buffered();
        if (try scan.feed(buffered)) |len| {
            in.toss(len);
            return buffered[0..len];
        }
        if (buffered.len >= in.buffer.len) return error.HttpHeadersOversize;
        in.fillMore() catch |err| switch (err) {
            error.EndOfStream => return if (buffered.len == 0)
                error.HttpConnectionClosing
            else
                error.HttpRequestTruncated,
            error.ReadFailed => |e| return e,
        };
    }
}

pub const ReceiveHeadError = ParseHeadError || error{
    HttpHeadersOversize,
    HttpConnectionClosing,
    HttpRequestTruncated,
    ReadFailed,
};

/// The id of the header name `bytes[start..][0..len]`, -1 for a token
/// the table does not know, or null when it is not a token. The name is
/// lower-cased sixteen bytes at a time, read straight from the head
/// where sixteen bytes are there, for one hashed lookup. A known name
/// is a token by construction, so only a stranger is checked byte by
/// byte.
pub fn lookupName(bytes: []const u8, start: usize, len: usize) ?i32 {
    if (len == 0) return null;
    const name = bytes[start..][0..len];
    if (len <= name_lookup.max_len) {
        const Bytes16 = @Vector(16, u8);
        const zero: Bytes16 = @splat(0);
        var lower: [name_lookup.max_len]u8 = undefined;
        var i: usize = 0;
        while (i < len) : (i += 16) {
            var v: Bytes16 = undefined;
            if (start + i + 16 <= bytes.len) {
                v = bytes[start + i ..][0..16].*;
            } else {
                var block: [16]u8 = @splat(0);
                const take = len - i;
                @memcpy(block[0..take], name[i..][0..take]);
                v = block;
            }
            // Zeros past the name, as the table's names are padded.
            const keep = std.simd.iota(u8, 16) < @as(Bytes16, @splat(@intCast(@min(16, len - i))));
            v = @select(u8, keep, v, zero);
            const upper = (v >= @as(Bytes16, @splat('A'))) & (v <= @as(Bytes16, @splat('Z')));
            lower[i..][0..16].* = v | @select(u8, upper, @as(Bytes16, @splat(0x20)), zero);
        }
        const id = name_lookup.lookupPadded(&lower, len);
        if (id >= 0) return id;
    }
    if (!isToken(name)) return null;
    return -1;
}

pub fn parseRequestLine(line: []const u8) ParseHeadError!Head {
    if (line.len < 10) return error.MalformedHead;
    const method_end = std.mem.findScalar(u8, line, ' ') orelse return error.MalformedHead;
    const method = std.meta.stringToEnum(std.http.Method, line[0..method_end]) orelse return error.MalformedHead;
    if (dartMethod(method) == null) return error.MalformedHead;
    const version_start = std.mem.findScalarLast(u8, line, ' ') orelse return error.MalformedHead;
    if (version_start == method_end) return error.MalformedHead;
    const version_text = line[version_start + 1 ..];
    const version: std.http.Version = if (std.mem.eql(u8, version_text, "HTTP/1.1"))
        .@"HTTP/1.1"
    else if (std.mem.eql(u8, version_text, "HTTP/1.0"))
        .@"HTTP/1.0"
    else
        return error.MalformedHead;
    const target = line[method_end + 1 .. version_start];
    if (!isTarget(target)) return error.MalformedHead;
    return .{
        .method = method,
        .target = target,
        .version = version,
        .expect = null,
        .content_type = null,
        .content_length = null,
        .transfer_encoding = .none,
        .transfer_compression = .identity,
        .keep_alive = version == .@"HTTP/1.1",
    };
}

/// The codings `std.http.ContentEncoding.fromString` knows, which it
/// matches in lower case alone.
const content_codings = std.StaticStringMapWithEql(
    std.http.ContentEncoding,
    std.static_string_map.eqlAsciiIgnoreCase,
).initComptime(.{
    .{ "zstd", .zstd },
    .{ "gzip", .gzip },
    .{ "x-gzip", .gzip },
    .{ "deflate", .deflate },
    .{ "compress", .compress },
    .{ "x-compress", .compress },
    .{ "identity", .identity },
});

/// One transfer coding, or a content coding followed by one, as
/// std.http reads the field: `chunked`, `gzip, chunked`. Unlike there,
/// the names match in any case (RFC 9112 7) and a tab is whitespace.
pub fn parseTransferEncoding(head: *Head, value: []const u8) ParseHeadError!void {
    // No coding follows chunked, on a later line either.
    if (head.transfer_encoding == .chunked) return error.MalformedHead;
    var codings = std.mem.splitBackwardsScalar(u8, value, ',');
    const last = codings.first();
    var next: ?[]const u8 = last;
    if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, last, " \t"), "chunked")) {
        head.transfer_encoding = .chunked;
        next = codings.next();
    }
    if (next) |second| {
        const compression = content_codings.get(std.mem.trim(u8, second, " \t")) orelse
            return error.MalformedHead;
        if (head.transfer_compression != .identity) return error.MalformedHead;
        head.transfer_compression = compression;
    }
    if (codings.next() != null) return error.MalformedHead;
}

/// Whether `token` is among the comma-separated tokens of a Connection
/// field (RFC 9110 7.6.1), compared ASCII case-insensitively. std.http
/// reads the field as one token, so `close, TE` keeps its connection
/// alive there and not here.
pub fn connectionHas(value: []const u8, token: []const u8) bool {
    var tokens = std.mem.splitScalar(u8, value, ',');
    while (tokens.next()) |candidate| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, candidate, " \t"), token)) return true;
    }
    return false;
}

/// The tchar set of RFC 9110 5.6.2.
pub const token_chars = blk: {
    var table: [256]bool = @splat(false);
    for ("!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ") |c| table[c] = true;
    break :blk table;
};

pub fn isToken(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        if (!token_chars[c]) return false;
    }
    return true;
}

/// A Content-Length value, 1*DIGIT (RFC 9110 8.6). std.fmt.parseInt
/// would also take a sign and `_` separators, which a proxy in front
/// reads as another length or not at all. No length above the largest
/// signed 64-bit number passes. Dart reads the length as a signed int,
/// where such a value comes out negative.
pub fn parseContentLength(value: []const u8) ?u64 {
    if (value.len == 0) return null;
    var length: u64 = 0;
    for (value) |c| {
        if (c < '0' or c > '9') return null;
        length = std.math.mul(u64, length, 10) catch return null;
        length = std.math.add(u64, length, c - '0') catch return null;
    }
    if (length > std.math.maxInt(i64)) return null;
    return length;
}

/// A request target is at least one byte, all of them visible ASCII
/// (RFC 9112 3 over RFC 3986). parseRequestLine splits the line on its
/// first and last space, so a space in between would otherwise end up in
/// here.
pub fn isTarget(bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    const Bytes16 = @Vector(16, u8);
    var i: usize = 0;
    while (i + 16 <= bytes.len) : (i += 16) {
        const block: Bytes16 = bytes[i..][0..16].*;
        const low: u16 = @bitCast(block <= @as(Bytes16, @splat(' ')));
        const high: u16 = @bitCast(block >= @as(Bytes16, @splat(0x7f)));
        if (low | high != 0) return false;
    }
    for (bytes[i..]) |c| {
        if (c <= ' ' or c >= 0x7f) return false;
    }
    return true;
}

/// Whether `bytes` holds a control character other than a tab: anything
/// below a space, or DEL.
pub fn hasControl(bytes: []const u8) bool {
    const Bytes16 = @Vector(16, u8);
    var i: usize = 0;
    while (i + 16 <= bytes.len) : (i += 16) {
        const block: Bytes16 = bytes[i..][0..16].*;
        const low: u16 = @bitCast(block < @as(Bytes16, @splat(' ')));
        const tab: u16 = @bitCast(block == @as(Bytes16, @splat('\t')));
        const del: u16 = @bitCast(block == @as(Bytes16, @splat(0x7f)));
        if ((low & ~tab) | del != 0) return true;
    }
    for (bytes[i..]) |c| {
        if ((c < ' ' and c != '\t') or c == 0x7f) return true;
    }
    return false;
}

/// The body of a request that declares one: Content-Length bytes, or
/// chunks until the last one and its trailer.
pub const BodyReader = union(enum) {
    none,
    length: std.Io.Reader.Limited,
    chunked: Chunked,

    /// Opens the body `head` declares on `in`, after answering an
    /// `Expect: 100-continue` on `out`, and returns its reader. Any method
    /// may carry a body here, so the declared bytes never stay in the
    /// stream to be read as the next head. An Expect other than
    /// 100-continue is HttpExpectationFailed.
    pub fn open(body: *BodyReader, head: *Head, in: *std.Io.Reader, out: *std.Io.Writer, buffer: []u8) error{ HttpExpectationFailed, WriteFailed }!*std.Io.Reader {
        if (head.expect) |expect| {
            if (!std.ascii.eqlIgnoreCase(expect, "100-continue")) return error.HttpExpectationFailed;
            try out.writeAll("HTTP/1.1 100 Continue\r\n\r\n");
            try out.flush();
            head.expect = null;
        }
        if (head.transfer_encoding == .chunked) {
            body.* = .{ .chunked = .init(in, buffer) };
            return &body.chunked.interface;
        }
        body.* = .{ .length = in.limited(.limited64(head.content_length orelse 0), buffer) };
        return &body.length.interface;
    }
};

/// A chunked body (RFC 9112 7.1). The chunk-size lines read as
/// std.http.ChunkParser reads them, and the trailer is skipped after
/// HeadScan checks it as it checks a head. A body that ends early or
/// breaks the framing is ReadFailed.
pub const Chunked = struct {
    interface: std.Io.Reader,
    in: *std.Io.Reader,
    state: union(enum) { size, data: u64, crlf, done } = .size,

    pub fn init(in: *std.Io.Reader, buffer: []u8) Chunked {
        return .{
            .in = in,
            .interface = .{
                .buffer = buffer,
                .seek = 0,
                .end = 0,
                .vtable = &.{ .stream = stream, .discard = discard },
            },
        };
    }

    pub fn stream(io_r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const ch: *Chunked = @alignCast(@fieldParentPtr("interface", io_r));
        const left = try ch.chunkLeft();
        if (left == 0) return error.EndOfStream;
        const n = ch.in.stream(w, limit.min(.limited64(left))) catch |err| switch (err) {
            error.EndOfStream => return error.ReadFailed,
            else => |e| return e,
        };
        ch.state = if (n == left) .crlf else .{ .data = left - n };
        return n;
    }

    pub fn discard(io_r: *std.Io.Reader, limit: std.Io.Limit) std.Io.Reader.Error!usize {
        const ch: *Chunked = @alignCast(@fieldParentPtr("interface", io_r));
        const left = try ch.chunkLeft();
        if (left == 0) return error.EndOfStream;
        const n = ch.in.discard(limit.min(.limited64(left))) catch |err| switch (err) {
            error.EndOfStream => return error.ReadFailed,
            else => |e| return e,
        };
        ch.state = if (n == left) .crlf else .{ .data = left - n };
        return n;
    }

    /// The bytes left in the current chunk, reading past a chunk's CR LF,
    /// the next size line and the trailer as it comes to them. 0 once the
    /// body is over.
    pub fn chunkLeft(ch: *Chunked) std.Io.Reader.Error!u64 {
        while (true) switch (ch.state) {
            .data => |left| return left,
            .done => return 0,
            .crlf => {
                const rn = ch.in.peekArray(2) catch return error.ReadFailed;
                if (rn[0] != '\r' or rn[1] != '\n') return error.ReadFailed;
                ch.in.toss(2);
                ch.state = .size;
            },
            .size => {
                var cp: std.http.ChunkParser = .init;
                while (true) {
                    const i = cp.feed(ch.in.buffered());
                    ch.in.toss(i);
                    switch (cp.state) {
                        .invalid => return error.ReadFailed,
                        .data => break,
                        else => ch.in.fillMore() catch return error.ReadFailed,
                    }
                }
                if (cp.chunk_len != 0) {
                    ch.state = .{ .data = cp.chunk_len };
                } else {
                    try ch.skipTrailer();
                    ch.state = .done;
                }
            },
        };
    }

    pub fn skipTrailer(ch: *Chunked) std.Io.Reader.Error!void {
        var lines: [max_headers + 2]Line = undefined;
        var scan: HeadScan = .{ .lines = &lines, .leading = 0 };
        while (true) {
            const buffered = ch.in.buffered();
            if (scan.feed(buffered) catch return error.ReadFailed) |len| return ch.in.toss(len);
            if (buffered.len >= ch.in.buffer.len) return error.ReadFailed;
            ch.in.fillMore() catch return error.ReadFailed;
        }
    }
};

/// A chunked body (RFC 9112 7.1) decoded as its bytes arrive, for a
/// reader that holds them in a buffer of its own. The chunk-size lines read
/// as std.http.ChunkParser reads them, a chunk's data ends in CR LF, and the
/// trailer is checked as HeadScan checks a head.
pub const ChunkedDecoder = struct {
    state: State = .size,
    size: std.http.ChunkParser = .init,
    /// Data bytes left in the current chunk.
    left: u64 = 0,
    trailer: HeadScan = .{ .lines = &.{}, .leading = 0 },

    pub const State = enum { size, data, crlf, trailer, done };

    pub const Step = struct {
        /// Bytes from the start of the input the step took.
        consumed: usize,
        /// How many of those, from the start, are body data.
        data: usize = 0,
    };

    /// Takes what it can from the start of `input`, which starts where the
    /// last step stopped. A step that takes nothing needs more input, and
    /// the next one gets the same bytes and more. `lines` holds the
    /// trailer's lines while it is scanned. Invalid for a body that breaks
    /// the framing.
    pub fn step(d: *ChunkedDecoder, input: []const u8, lines: []Line) error{Invalid}!Step {
        switch (d.state) {
            .done => return .{ .consumed = 0 },
            .data => {
                const n: usize = @intCast(@min(d.left, input.len));
                d.left -= n;
                if (d.left == 0) d.state = .crlf;
                return .{ .consumed = n, .data = n };
            },
            .crlf => {
                if (input.len == 0) return .{ .consumed = 0 };
                if (input[0] != '\r') return error.Invalid;
                if (input.len == 1) return .{ .consumed = 0 };
                if (input[1] != '\n') return error.Invalid;
                d.state = .size;
                d.size = .init;
                return .{ .consumed = 2 };
            },
            .size => {
                const n = d.size.feed(input);
                switch (d.size.state) {
                    .invalid => return error.Invalid,
                    .data => {
                        if (d.size.chunk_len == 0) {
                            d.state = .trailer;
                            d.trailer = .{ .lines = lines, .leading = 0 };
                        } else {
                            d.state = .data;
                            d.left = d.size.chunk_len;
                        }
                    },
                    else => {},
                }
                return .{ .consumed = n };
            },
            .trailer => {
                const len = (d.trailer.feed(input) catch return error.Invalid) orelse return .{ .consumed = 0 };
                d.state = .done;
                return .{ .consumed = len };
            },
        }
    }
};

test "body: the chunked decoder fed a byte at a time reads as it does fed at once" {
    const body = "5;a=b\r\nhello\r\n7\r\n, world\r\n0\r\nX-T: 1\r\n\r\nGET /";
    var lines: [8]Line = undefined;
    for ([_]usize{ 1, 3, body.len }) |piece| {
        var d: ChunkedDecoder = .{};
        var data: [32]u8 = undefined;
        var got: usize = 0;
        var pos: usize = 0;
        var end: usize = 0;
        while (d.state != .done) {
            end = @min(body.len, end + piece);
            while (true) {
                const s = try d.step(body[pos..end], &lines);
                @memcpy(data[got..][0..s.data], body[pos..][0..s.data]);
                got += s.data;
                pos += s.consumed;
                if (s.consumed == 0 or d.state == .done) break;
            }
        }
        try std.testing.expectEqualStrings("hello, world", data[0..got]);
        try std.testing.expectEqualStrings("GET /", body[pos..]);
    }
}

test "body: the chunked decoder refuses data that does not end in CR LF, and a bad trailer" {
    var lines: [8]Line = undefined;
    var d: ChunkedDecoder = .{};
    _ = try d.step("2\r\n", &lines);
    _ = try d.step("ab", &lines);
    try std.testing.expectError(error.Invalid, d.step("x\r\n", &lines));
    var t: ChunkedDecoder = .{};
    _ = try t.step("0\r\n", &lines);
    try std.testing.expectError(error.Invalid, t.step("X: a\nb\r\n\r\n", &lines));
}

/// Writes `secs` since the epoch as an IMF-fixdate, `Sun, 06 Nov 1994
/// 08:49:37 GMT`.
pub fn formatHttpDate(secs: i64, out: *[http_date_len]u8) void {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(secs) };
    const day = epoch.getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const clock = epoch.getDaySeconds();
    // 1970-01-01 was a Thursday.
    const weekday = @mod(day.day + 4, 7);
    const days = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
    const months = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };
    _ = std.fmt.bufPrint(out, "{s}, {d:0>2} {s} {d:0>4} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{
        days[weekday],
        month_day.day_index + 1,
        months[month_day.month.numeric() - 1],
        year_day.year,
        clock.getHoursIntoDay(),
        clock.getMinutesIntoHour(),
        clock.getSecondsIntoMinute(),
    }) catch unreachable;
}

test "formatHttpDate: the epoch and a leap day" {
    var out: [http_date_len]u8 = undefined;
    formatHttpDate(0, &out);
    try std.testing.expectEqualStrings("Thu, 01 Jan 1970 00:00:00 GMT", &out);
    // RFC 9110 5.6.7's example.
    formatHttpDate(784111777, &out);
    try std.testing.expectEqualStrings("Sun, 06 Nov 1994 08:49:37 GMT", &out);
    formatHttpDate(1709164800 + 86399, &out);
    try std.testing.expectEqualStrings("Thu, 29 Feb 2024 23:59:59 GMT", &out);
}

/// A corpus entry for std.testing.Smith.slice, a little-endian length
/// then the bytes.
pub fn corpus(comptime request: []const u8) []const u8 {
    return std.mem.toBytes(std.mem.nativeToLittle(u32, request.len)) ++ request;
}

/// The id of `name` by a plain scan of the table, matched ASCII
/// case-insensitively, or -1. The fuzz oracle for name_lookup.
pub fn referenceNameId(name: []const u8) i32 {
    for (header_names.names, 0..) |known, id| {
        if (std.ascii.eqlIgnoreCase(name, known)) return @intCast(id);
    }
    return -1;
}

/// Splits the whole head `bytes` and parses it, as serveRequests does
/// for a head it received.
pub fn parseWholeHead(bytes: []const u8, head_copy: []u8, slots: []HeaderSlot) ParseHeadError!ParsedHead {
    var lines: [max_headers + 2]Line = undefined;
    const count = try scanHead(bytes, &lines);
    return parseHead(bytes, lines[0..count], head_copy, slots);
}

/// One connection's worth of bytes through parseHead, as handleConnInner
/// runs it, with no socket and no Dart. It claims no panic, and that
/// every offset handed to Dart stays inside the head copy.
pub fn checkRequestBytes(bytes: []const u8) !void {
    var in: std.Io.Reader = .fixed(bytes);
    var sink: std.Io.Writer.Discarding = .init(&.{});
    var body: BodyReader = .none;
    var head_copy: [max_head]u8 = undefined;
    var slots: [max_headers]HeaderSlot = undefined;
    var tbuf: [1024]u8 = undefined;
    var lines: [max_headers + 2]Line = undefined;
    while (true) {
        var scan: HeadScan = .{ .lines = &lines };
        const head = receiveHead(&in, &scan) catch return;
        const index = parseHead(head, lines[0..scan.count], &head_copy, &slots) catch return;
        // std.http gets the codings in the one spelling it reads.
        var std_head: [2 * max_head]u8 = undefined;
        @memcpy(std_head[0..head.len], head);
        for (slots[0..index.count]) |slot| switch (slot.name_id) {
            header_names.transfer_encoding => for (std_head[slot.value_off..][0..slot.value_len]) |*c| {
                c.* = if (c.* == '\t') ' ' else std.ascii.toLower(c.*);
            },
            // std.http refuses an unknown coding here, and skips an unknown field.
            header_names.content_encoding => std_head[slot.name_off] = 'X',
            else => {},
        };
        // Stricter than std.http's parser on that head and never looser,
        // and the same reading of whatever both accept, except Connection.
        // std reads each line's value as one token, the last line winning,
        // and keeps an HTTP/1.0 connection alive on any token but close.
        var expected = try Head.parse(std_head[0..head.len]);
        var close_option = false;
        var keep_alive_option = false;
        var transfer_encoded = false;
        for (slots[0..index.count]) |slot| {
            const colon = std.mem.findScalarPos(u8, head, slot.name_off, ':').?;
            try std.testing.expect(colon < slot.value_off);
            try std.testing.expect(slot.value_off + slot.value_len <= head.len);
            try std.testing.expectEqual(referenceNameId(head[slot.name_off..colon]), slot.name_id);
            const value = head[slot.value_off..][0..slot.value_len];
            if (slot.name_id == header_names.connection) {
                close_option = close_option or connectionHas(value, "close");
                keep_alive_option = keep_alive_option or connectionHas(value, "keep-alive");
            }
            transfer_encoded = transfer_encoded or slot.name_id == header_names.transfer_encoding;
        }
        expected.keep_alive = !close_option and
            (expected.version == .@"HTTP/1.1" or (keep_alive_option and !transfer_encoded));
        try std.testing.expectEqualDeep(expected, index.head);
        var req_head = index.head;
        try std.testing.expect(index.host_slot < @as(i32, @intCast(index.count)));
        try std.testing.expect(off(head, req_head.target) + req_head.target.len <= head.len);
        if (req_head.transfer_encoding == .chunked or req_head.content_length != null) {
            const br = body.open(&req_head, &in, &sink.writer, &tbuf) catch return;
            _ = br.discardRemaining() catch return;
        }
    }
}

pub fn fuzzRequestPath(_: void, smith: *std.testing.Smith) !void {
    var input: [2 * max_head]u8 = undefined;
    try checkRequestBytes(input[0..smith.slice(&input)]);
}

pub const request_corpus = [_][]const u8{
    corpus("GET / HTTP/1.1\r\nHost: x\r\n\r\n"),
    corpus("GET /a?b=c HTTP/1.0\r\nHost: x\r\nConnection: keep-alive\r\n\r\nGET / HTTP/1.0\r\n\r\n"),
    corpus("GET / HTTP/1.0\r\nConnection: keep-alive, close\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\nConnection: TE\r\n\r\n"),
    corpus("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\n\r\nhelloGET / HTTP/1.1\r\n\r\n"),
    corpus("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"),
    corpus("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: GZIP,\tChunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"),
    corpus("POST / HTTP/1.0\r\nConnection: keep-alive\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\nGET / HTTP/1.0\r\n\r\n"),
    corpus("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\nX-Trailer: 1\r\n\r\n"),
    corpus("PUT / HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 2\r\n\r\nok"),
    corpus("DELETE / HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\n\r\nabc"),
    corpus("POST / HTTP/1.1\r\nHost: x\r\nContent-Encoding: gzip, br\r\nContent-Length: 2\r\n\r\nhi"),
    corpus("GET / HTTP/1.1\r\nA:1\r\nB: 2\r\nC:  3  \r\nD\r\n\r\n"),
    corpus("GET / HTTP/1.1\r\nContent-Length: -1\r\n\r\n"),
    corpus("GET / HTTP/1.1\r\nContent-Length: 99999999999999999999\r\n\r\n"),
    corpus("GET / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n"),
    corpus("\r\n\r\nGET / HTTP/1.1\r\n\r\n"),
    corpus("GET / HTTP/1.1\n\n"),
    corpus("GET / HTTP/1.1\r\nA : 1\r\nB: a\x00b\r\nC: a\rb\r\nD: a\tb\r\n\r\n"),
};

test "head: a field name is a token and nothing else" {
    try std.testing.expect(isToken("Content-Type"));
    try std.testing.expect(isToken("x_y.z~1"));
    try std.testing.expect(!isToken(""));
    try std.testing.expect(!isToken("X-T "));
    try std.testing.expect(!isToken("X\tT"));
    try std.testing.expect(!isToken("X(T)"));
    try std.testing.expect(!isToken("X\x80"));
}

test "head: a field value refuses control characters but a tab" {
    try std.testing.expect(!hasControl(""));
    try std.testing.expect(!hasControl(" a\tb caf\xe9 "));
    try std.testing.expect(hasControl("a\x00b"));
    try std.testing.expect(hasControl("a\rb"));
    try std.testing.expect(hasControl("a\x7fb"));
    // Past the first vector chunk, in the chunk and in the tail.
    try std.testing.expect(!hasControl("0123456789abcdef0123456789abcdef\tend"));
    try std.testing.expect(hasControl("0123456789abcdef01234567\x0189abcdef"));
    try std.testing.expect(hasControl("0123456789abcdef0123456789abcdef\x1f"));
}

test "head: Content-Length is decimal digits and nothing else" {
    try std.testing.expectEqual(@as(?u64, 0), parseContentLength("0"));
    try std.testing.expectEqual(@as(?u64, 1234567890), parseContentLength("1234567890"));
    try std.testing.expectEqual(@as(?u64, null), parseContentLength(""));
    try std.testing.expectEqual(@as(?u64, null), parseContentLength("+10"));
    try std.testing.expectEqual(@as(?u64, null), parseContentLength("-1"));
    try std.testing.expectEqual(@as(?u64, null), parseContentLength("1_0"));
    try std.testing.expectEqual(@as(?u64, null), parseContentLength("10 "));
    try std.testing.expectEqual(@as(?u64, null), parseContentLength("0x10"));
    try std.testing.expectEqual(@as(?u64, null), parseContentLength("18446744073709551616"));
}

test "head: Content-Length above the largest signed 64-bit number is refused" {
    try std.testing.expectEqual(@as(?u64, std.math.maxInt(i64)), parseContentLength("9223372036854775807"));
    try std.testing.expectEqual(@as(?u64, null), parseContentLength("9223372036854775808"));
    try std.testing.expectEqual(@as(?u64, null), parseContentLength("18446744073709551615"));
}

test "head: a request target is visible ASCII and nothing else" {
    try std.testing.expect(isTarget("/"));
    try std.testing.expect(isTarget("/a/b?c=d%20e#"));
    try std.testing.expect(isTarget("http://h:80/p"));
    try std.testing.expect(isTarget("*"));
    try std.testing.expect(!isTarget(""));
    try std.testing.expect(!isTarget("/a b"));
    try std.testing.expect(!isTarget("/a\tb"));
    try std.testing.expect(!isTarget("/a\x00b"));
    try std.testing.expect(!isTarget("/a\x7f"));
    try std.testing.expect(!isTarget("/caf\xc3\xa9"));
    // Past the first vector chunk, in the chunk and in the tail.
    try std.testing.expect(isTarget("/0123456789abcdef0123456789abcdef/end"));
    try std.testing.expect(!isTarget("/0123456789abcdef0123456 89abcdef"));
    try std.testing.expect(!isTarget("/0123456789abcdef0123456789abcdef\x80"));
}

test {
    _ = name_lookup;
}

test "head: scanHead splits lines at CR LF and takes HTAB, nothing else below space" {
    var lines: [8]Line = undefined;
    try std.testing.expectEqual(@as(usize, 4), try scanHead("GET / HTTP/1.1\r\nHost: a\r\nX: b\tc:d\r\n\r\n", &lines));
    try std.testing.expectEqual(Line{ .start = 0, .colon = Line.no_colon, .end = 14 }, lines[0]);
    try std.testing.expectEqual(Line{ .start = 16, .colon = 20, .end = 23 }, lines[1]);
    try std.testing.expectEqual(Line{ .start = 25, .colon = 26, .end = 33 }, lines[2]);
    try std.testing.expectEqual(Line{ .start = 35, .colon = Line.no_colon, .end = 35 }, lines[3]);
    try std.testing.expectEqual(@as(usize, 0), try scanHead("", &lines));
    try std.testing.expectError(error.MalformedHead, scanHead("GET / HTTP/1.1\nHost: a\r\n\r\n", &lines));
    try std.testing.expectError(error.MalformedHead, scanHead("GET / HTTP/1.1\r\nHost: a\rb\r\n\r\n", &lines));
    try std.testing.expectError(error.MalformedHead, scanHead("GET / HTTP/1.1\r\nHost: a\x7f\r\n\r\n", &lines));
    try std.testing.expectError(error.MalformedHead, scanHead("GET / HTTP/1.1\r\nHost: a\x00\r\n\r\n", &lines));
    try std.testing.expectError(error.MalformedHead, scanHead("0123456789abcde\r\n0123456789abcd\x01\r\n", &lines));
    // A CR LF pair across a sixteen byte boundary.
    try std.testing.expectEqual(@as(usize, 2), try scanHead("0123456789abcde\r\n0123456789abcde\r\n", &lines));
    try std.testing.expectError(error.MalformedHead, scanHead("0123456789abcde\r\r\n", &lines));
    try std.testing.expectError(error.MalformedHead, scanHead("a\r", &lines));
    var two: [2]Line = undefined;
    try std.testing.expectError(error.TooManyHeaders, scanHead("a\r\nb\r\nc\r\n", &two));
}

test "head: scanHead skips blocks without a byte to look at but keeps their colons and a CR before them" {
    var lines: [8]Line = undefined;
    const head = "GET / HTTP/1.1\r\n" ++ "X-Long-Name-Abc:" ++ " v:w:x:y:z:abcde" ++ "\r\n\r\n";
    try std.testing.expectEqual(@as(usize, 3), try scanHead(head, &lines));
    try std.testing.expectEqual(Line{ .start = 16, .colon = 31, .end = 48 }, lines[1]);
    try std.testing.expectError(error.MalformedHead, scanHead("0123456789abcde\r0123456789abcdef\n", &lines));
}

test "head: HeadScan ends the head at its empty line and leaves what follows unread" {
    var lines: [8]Line = undefined;
    // The head ends inside a sixteen byte block, and a body byte no head
    // may hold follows in that block.
    const del: [20]u8 = @splat(0x7f);
    const bytes = "GET / HTTP/1.1\r\nHost: abc\r\n\r\n\x00\x01\n\r" ++ del;
    var scan: HeadScan = .{ .lines = &lines };
    try std.testing.expectEqual(@as(?usize, 29), try scan.feed(bytes));
    try std.testing.expectEqual(@as(usize, 3), scan.count);
}

test "head: HeadScan fed a byte at a time splits as it does fed at once" {
    const bytes = "GET /a/long/enough/path HTTP/1.1\r\nHost: example.com\r\nAccept: */*\r\nX-A: 1\r\n\r\n";
    var whole: [8]Line = undefined;
    var whole_scan: HeadScan = .{ .lines = &whole };
    const len = (try whole_scan.feed(bytes)).?;
    var parts: [8]Line = undefined;
    var part_scan: HeadScan = .{ .lines = &parts };
    var n: usize = 0;
    const end = while (n < bytes.len) {
        n += 1;
        if (try part_scan.feed(bytes[0..n])) |found| break found;
    } else null;
    try std.testing.expectEqual(@as(?usize, len), end);
    try std.testing.expectEqualSlices(Line, whole[0..whole_scan.count], parts[0..part_scan.count]);
}

/// The body `bytes` frames as `head` declares it, read to the end, and
/// what the stream holds after it.
pub fn readTestBody(head: Head, bytes: []const u8, out: *std.Io.Writer) ![]const u8 {
    var in: std.Io.Reader = .fixed(bytes);
    var head_copy = head;
    var body: BodyReader = .none;
    var buffer: [64]u8 = undefined;
    const br = try body.open(&head_copy, &in, out, &buffer);
    var got: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer got.deinit();
    _ = try br.streamRemaining(&got.writer);
    try std.testing.expectEqualStrings("hello, world", got.written());
    return in.buffered();
}

pub fn testHead(transfer_encoding: std.http.TransferEncoding, content_length: ?u64, expect: ?[]const u8) Head {
    var head: Head = undefined;
    head.transfer_encoding = transfer_encoding;
    head.content_length = content_length;
    head.expect = expect;
    return head;
}

test "body: a chunked body reads its chunks, skips extensions and the trailer, and stops there" {
    var sink: std.Io.Writer.Discarding = .init(&.{});
    const rest = try readTestBody(testHead(.chunked, null, null), "5;a=b\r\nhello\r\n7\r\n, world\r\n0\r\nX-T: 1\r\n\r\nGET /", &sink.writer);
    try std.testing.expectEqualStrings("GET /", rest);
}

test "body: a Content-Length body reads that many bytes and leaves the rest" {
    var sink: std.Io.Writer.Discarding = .init(&.{});
    const rest = try readTestBody(testHead(.none, 12, null), "hello, worldGET /", &sink.writer);
    try std.testing.expectEqualStrings("GET /", rest);
}

test "body: a chunked body that breaks its framing or ends early is ReadFailed" {
    const cases = [_][]const u8{
        "5\r\nhelloX\r\n0\r\n\r\n",
        "5\r\nhel",
        "zz\r\nhello\r\n",
        "5\r\nhello\r\n0\r\nX-T: 1\n\r\n",
    };
    for (cases) |bytes| {
        var in: std.Io.Reader = .fixed(bytes);
        var sink: std.Io.Writer.Discarding = .init(&.{});
        var head = testHead(.chunked, null, null);
        var body: BodyReader = .none;
        var buffer: [64]u8 = undefined;
        const br = try body.open(&head, &in, &sink.writer, &buffer);
        try std.testing.expectError(error.ReadFailed, br.discardRemaining());
    }
}

test "body: Expect 100-continue gets the interim answer, any other Expect fails" {
    var out: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&out);
    for ([_][]const u8{ "100-continue", "100-Continue" }) |expect| {
        writer.end = 0;
        _ = try readTestBody(testHead(.none, 12, expect), "hello, world", &writer);
        try std.testing.expectEqualStrings("HTTP/1.1 100 Continue\r\n\r\n", writer.buffered());
    }
    var in: std.Io.Reader = .fixed("hello, world");
    var head = testHead(.none, 12, "something-else");
    var body: BodyReader = .none;
    var buffer: [64]u8 = undefined;
    try std.testing.expectError(error.HttpExpectationFailed, body.open(&head, &in, &writer, &buffer));
}

test "head: receiveHead takes one head and leaves the next request in the buffer" {
    var in: std.Io.Reader = .fixed("GET /a HTTP/1.1\r\nHost: a\r\n\r\nGET /b HTTP/1.1\r\nHost: a\r\n\r\n");
    var lines: [8]Line = undefined;
    var first: HeadScan = .{ .lines = &lines };
    try std.testing.expectEqualStrings("GET /a HTTP/1.1\r\nHost: a\r\n\r\n", try receiveHead(&in, &first));
    var second: HeadScan = .{ .lines = &lines };
    try std.testing.expectEqualStrings("GET /b HTTP/1.1\r\nHost: a\r\n\r\n", try receiveHead(&in, &second));
    var third: HeadScan = .{ .lines = &lines };
    try std.testing.expectError(error.HttpConnectionClosing, receiveHead(&in, &third));
}

test "head: lookupName knows a name in any case and tells a token from a stranger" {
    const name = struct {
        fn of(text: []const u8) ?i32 {
            return lookupName(text, 0, text.len);
        }
    }.of;
    try std.testing.expectEqual(@as(?i32, header_names.host), name("Host"));
    try std.testing.expectEqual(@as(?i32, header_names.host), name("HOST"));
    try std.testing.expectEqual(@as(?i32, header_names.host), lookupName("Host: example.com\r\n", 0, 4));
    try std.testing.expectEqual(@as(?i32, header_names.content_security_policy_report_only), name("Content-Security-Policy-Report-Only"));
    try std.testing.expectEqual(@as(?i32, header_names.cookie), lookupName("x\r\nCookie: a=b\r\n", 3, 6));
    try std.testing.expectEqual(@as(?i32, -1), name("X-Custom_1"));
    try std.testing.expectEqual(@as(?i32, -1), name("Hosts"));
    try std.testing.expectEqual(@as(?i32, null), name(""));
    try std.testing.expectEqual(@as(?i32, null), name("Bad Name"));
    try std.testing.expectEqual(@as(?i32, null), name("Host\x80"));
    var long: [70]u8 = @splat('x');
    try std.testing.expectEqual(@as(?i32, -1), name(&long));
    long[65] = '(';
    try std.testing.expectEqual(@as(?i32, null), name(long[0..66]));
}

test "head: HTTP/1.1 needs one Host and HTTP/1.0 may have none" {
    var head_copy: [max_head]u8 = undefined;
    var slots: [max_headers]HeaderSlot = undefined;
    const one = try parseWholeHead("GET / HTTP/1.1\r\nHost: a\r\n\r\n", &head_copy, &slots);
    try std.testing.expectEqual(@as(i32, 0), one.host_slot);
    const none10 = try parseWholeHead("GET / HTTP/1.0\r\n\r\n", &head_copy, &slots);
    try std.testing.expectEqual(@as(i32, -1), none10.host_slot);
    try std.testing.expectError(error.MalformedHead, parseWholeHead("GET / HTTP/1.1\r\n\r\n", &head_copy, &slots));
    try std.testing.expectError(error.MalformedHead, parseWholeHead("GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n", &head_copy, &slots));
    try std.testing.expectError(error.MalformedHead, parseWholeHead("GET / HTTP/1.0\r\nHost: a\r\nhost: a\r\n\r\n", &head_copy, &slots));
}

test "head: a second Content-Type is malformed" {
    var head_copy: [max_head]u8 = undefined;
    var slots: [max_headers]HeaderSlot = undefined;
    const one = try parseWholeHead("POST / HTTP/1.1\r\nHost: a\r\nContent-Type: text/plain\r\n\r\n", &head_copy, &slots);
    try std.testing.expectEqualStrings("text/plain", one.head.content_type.?);
    try std.testing.expectError(error.MalformedHead, parseWholeHead("POST / HTTP/1.1\r\nHost: a\r\nContent-Type: text/plain\r\nContent-Type: application/json\r\n\r\n", &head_copy, &slots));
    try std.testing.expectError(error.MalformedHead, parseWholeHead("POST / HTTP/1.1\r\nHost: a\r\nContent-Type: text/plain\r\ncontent-type: text/plain\r\n\r\n", &head_copy, &slots));
}

test "head: the Connection tokens decide keep-alive by version" {
    var head_copy: [max_head]u8 = undefined;
    var slots: [max_headers]HeaderSlot = undefined;
    const list = try parseWholeHead("GET / HTTP/1.1\r\nHost: x\r\nConnection: TE, close\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(!list.head.keep_alive);
    const first = try parseWholeHead("GET / HTTP/1.1\r\nHost: x\r\nConnection: Close ,TE\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(!first.head.keep_alive);
    const other = try parseWholeHead("GET / HTTP/1.1\r\nHost: x\r\nConnection: TE, closer\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(other.head.keep_alive);
    const alive = try parseWholeHead("GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(alive.head.keep_alive);
    const listed = try parseWholeHead("GET / HTTP/1.0\r\nConnection: TE, Keep-Alive\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(listed.head.keep_alive);
    const te = try parseWholeHead("GET / HTTP/1.0\r\nConnection: TE\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(!te.head.keep_alive);
    const none = try parseWholeHead("GET / HTTP/1.0\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(!none.head.keep_alive);
}

test "head: every Connection line counts, and close wins over keep-alive" {
    var head_copy: [max_head]u8 = undefined;
    var slots: [max_headers]HeaderSlot = undefined;
    const both = try parseWholeHead("GET / HTTP/1.0\r\nConnection: keep-alive, close\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(!both.head.keep_alive);
    const earlier = try parseWholeHead("GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\nConnection: TE\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(!earlier.head.keep_alive);
    const split = try parseWholeHead("GET / HTTP/1.0\r\nConnection: keep-alive\r\nConnection: TE\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(split.head.keep_alive);
}

test "head: an HTTP/1.0 request with Transfer-Encoding does not keep its connection" {
    var head_copy: [max_head]u8 = undefined;
    var slots: [max_headers]HeaderSlot = undefined;
    const old = try parseWholeHead("POST / HTTP/1.0\r\nConnection: keep-alive\r\nTransfer-Encoding: chunked\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(!old.head.keep_alive);
    const new = try parseWholeHead("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n", &head_copy, &slots);
    try std.testing.expect(new.head.keep_alive);
}

test "head: Transfer-Encoding beside Content-Length is refused" {
    var head_copy: [max_head]u8 = undefined;
    var slots: [max_headers]HeaderSlot = undefined;
    const chunked = try parseWholeHead("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n", &head_copy, &slots);
    try std.testing.expectEqual(.chunked, chunked.head.transfer_encoding);
    try std.testing.expectError(error.MalformedHead, parseWholeHead("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n", &head_copy, &slots));
    try std.testing.expectError(error.MalformedHead, parseWholeHead("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n", &head_copy, &slots));
    try std.testing.expectError(error.MalformedHead, parseWholeHead("POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 5\r\nTransfer-Encoding: gzip\r\n\r\n", &head_copy, &slots));
}

test "head: a Transfer-Encoding that does not end in chunked is refused" {
    var head_copy: [max_head]u8 = undefined;
    var slots: [max_headers]HeaderSlot = undefined;
    const refused = [_][]const u8{
        "Transfer-Encoding: gzip\r\n",
        "Transfer-Encoding: GZIP\r\n",
        "Transfer-Encoding: identity\r\n",
        "Transfer-Encoding: none\r\n",
        "Transfer-Encoding: chunked, gzip\r\n",
        "Transfer-Encoding: chunked, chunked\r\n",
        "Transfer-Encoding: chunked\r\nTransfer-Encoding: gzip\r\n",
        "Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n",
    };
    inline for (refused) |field| {
        try std.testing.expectError(error.MalformedHead, parseWholeHead("POST / HTTP/1.1\r\nHost: x\r\n" ++ field ++ "\r\n", &head_copy, &slots));
    }
    const taken = [_][]const u8{
        "Transfer-Encoding: gzip, chunked\r\n",
        "Transfer-Encoding: gzip\r\nTransfer-Encoding: chunked\r\n",
    };
    inline for (taken) |field| {
        const parsed = try parseWholeHead("POST / HTTP/1.1\r\nHost: x\r\n" ++ field ++ "\r\n", &head_copy, &slots);
        try std.testing.expectEqual(.chunked, parsed.head.transfer_encoding);
    }
}

test "head: a transfer coding is known in any case" {
    var head_copy: [max_head]u8 = undefined;
    var slots: [max_headers]HeaderSlot = undefined;
    const chunked = try parseWholeHead("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: Chunked\r\n\r\n", &head_copy, &slots);
    try std.testing.expectEqual(.chunked, chunked.head.transfer_encoding);
    const gzip = try parseWholeHead("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: GZIP,\tCHUNKED\r\n\r\n", &head_copy, &slots);
    try std.testing.expectEqual(.chunked, gzip.head.transfer_encoding);
    try std.testing.expectEqual(.gzip, gzip.head.transfer_compression);
    try std.testing.expectError(error.MalformedHead, parseWholeHead("POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: br, chunked\r\n\r\n", &head_copy, &slots));
}

test "head: the content codings are the ones std.http knows" {
    for (content_codings.keys(), content_codings.values()) |name, coding| {
        try std.testing.expectEqual(std.http.ContentEncoding.fromString(name), coding);
    }
}

test "head: a Content-Encoding has no say in the framing" {
    var head_copy: [max_head]u8 = undefined;
    var slots: [max_headers]HeaderSlot = undefined;
    const br = try parseWholeHead("POST / HTTP/1.1\r\nHost: x\r\nContent-Encoding: GZIP\r\nContent-Encoding: br\r\nContent-Length: 2\r\n\r\n", &head_copy, &slots);
    try std.testing.expectEqual(@as(?u64, 2), br.head.content_length);
    try std.testing.expectEqual(.identity, br.head.transfer_compression);
}

test "fuzz: the request parse path panics on nothing and indexes within the head" {
    try std.testing.fuzz({}, fuzzRequestPath, .{ .corpus = &request_corpus });
}

/// Pieces a mutation splices in, so the sweep reaches past the byte
/// flips into the framing and the field grammar.
pub const request_tokens = [_][]const u8{
    "\r\n",                "\n",      " ",                    "\t",             ":",
    "0",                   "9",       "-",                    "\r\n\r\n",       "Content-Length: ",
    "Transfer-Encoding: ", "chunked", "Expect: 100-continue", "HTTP/1.1",       "HTTP/1.0",
    "GET ",                "POST ",   "0\r\n\r\n",            "5\r\nhello\r\n", "ffffffffffffffff\r\n",
};

// Zig 0.17.1 does not link the tests in fuzz mode on macOS, so the suite
// carries its own sweep, seeded mutations of the corpus with no coverage
// guidance. `zig build test --fuzz` takes over once the toolchain builds.
test "fuzz: a seeded mutation sweep over the request corpus" {
    var prng = std.Random.DefaultPrng.init(0x7e11c);
    const random = prng.random();
    var buf: [2 * max_head]u8 = undefined;
    var round: usize = 0;
    while (round < 20_000) : (round += 1) {
        const seed = request_corpus[random.uintLessThan(usize, request_corpus.len)][4..];
        var len = seed.len;
        @memcpy(buf[0..len], seed);
        const mutations = 1 + random.uintLessThan(usize, 8);
        var m: usize = 0;
        while (m < mutations) : (m += 1) {
            switch (random.uintLessThan(u8, 4)) {
                0 => if (len > 0) {
                    buf[random.uintLessThan(usize, len)] = random.int(u8);
                },
                1 => if (len > 0) {
                    const at = random.uintLessThan(usize, len);
                    std.mem.copyForwards(u8, buf[at .. len - 1], buf[at + 1 .. len]);
                    len -= 1;
                },
                2 => {
                    const token = request_tokens[random.uintLessThan(usize, request_tokens.len)];
                    if (len + token.len > buf.len) continue;
                    const at = random.uintAtMost(usize, len);
                    std.mem.copyBackwards(u8, buf[at + token.len .. len + token.len], buf[at..len]);
                    @memcpy(buf[at .. at + token.len], token);
                    len += token.len;
                },
                else => if (len > 0) {
                    const at = random.uintLessThan(usize, len);
                    const span = @min(random.uintLessThan(usize, 64) + 1, len - at);
                    if (len + span > buf.len) continue;
                    std.mem.copyBackwards(u8, buf[at + span .. len + span], buf[at..len]);
                    len += span;
                },
            }
        }
        try checkRequestBytes(buf[0..len]);
    }
}
