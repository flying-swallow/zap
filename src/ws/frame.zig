//! RFC 6455 WebSocket frame codec (native backend).
//!
//! Parsing handles the 7/16/64-bit length forms, unmasks client payloads in
//! place, and reports control-frame/RSV violations. Serialization writes
//! unmasked server frames (RFC 6455 §5.1: a server MUST NOT mask). There is
//! no permessage-deflate — facil.io 0.7 has no extensions, so RSV bits must
//! be zero.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xa,
    _,

    pub fn isControl(op: Opcode) bool {
        return (@intFromEnum(op) & 0x8) != 0;
    }
};

pub const Frame = struct {
    fin: bool,
    opcode: Opcode,
    /// unmasked payload — a mutable slice into the parse buffer
    payload: []u8,
    /// total bytes this frame occupied in the buffer
    consumed: usize,
};

pub const ParseError = error{
    /// RSV bits set (no extensions), control frame too long / fragmented,
    /// or a reserved opcode
    Protocol,
};

pub const ParseResult = union(enum) {
    /// a complete frame was decoded (payload unmasked in place)
    frame: Frame,
    /// the buffer holds only part of a frame; read more and retry
    incomplete,
};

/// Parses one frame from the front of `buf`. Client frames are masked, so
/// the payload is unmasked in place (mutating `buf`). Returns `.incomplete`
/// when the buffer does not yet hold the whole frame.
pub fn parse(buf: []u8) ParseError!ParseResult {
    if (buf.len < 2) return .incomplete;
    const b0 = buf[0];
    const b1 = buf[1];

    const fin = (b0 & 0x80) != 0;
    if ((b0 & 0x70) != 0) return error.Protocol; // RSV1-3 must be zero
    const opcode: Opcode = @enumFromInt(@as(u4, @truncate(b0)));
    const masked = (b1 & 0x80) != 0;

    var offset: usize = 2;
    var len: u64 = b1 & 0x7f;
    if (len == 126) {
        if (buf.len < 4) return .incomplete;
        len = std.mem.readInt(u16, buf[2..4], .big);
        offset = 4;
    } else if (len == 127) {
        if (buf.len < 10) return .incomplete;
        len = std.mem.readInt(u64, buf[2..10], .big);
        offset = 10;
    }

    // control frames: FIN=1 and payload <= 125 (RFC 6455 §5.5)
    if (opcode.isControl() and (!fin or len > 125)) return error.Protocol;

    var mask: [4]u8 = undefined;
    if (masked) {
        if (buf.len < offset + 4) return .incomplete;
        @memcpy(&mask, buf[offset..][0..4]);
        offset += 4;
    }

    if (buf.len < offset + len) return .incomplete;
    const payload = buf[offset..][0..@intCast(len)];
    if (masked) {
        for (payload, 0..) |*p, i| p.* ^= mask[i & 3];
    }
    return .{ .frame = .{
        .fin = fin,
        .opcode = opcode,
        .payload = payload,
        .consumed = offset + @as(usize, @intCast(len)),
    } };
}

/// Returns the declared payload length of the frame at the front of `buf`
/// once enough header bytes are present to know it, else null. Lets callers
/// reject an oversized frame before buffering its body (fio checks the
/// declared size against ws_max_msg_size before reading the payload).
pub fn peekPayloadLen(buf: []const u8) ?u64 {
    if (buf.len < 2) return null;
    const ind = buf[1] & 0x7f;
    if (ind < 126) return ind;
    if (ind == 126) {
        if (buf.len < 4) return null;
        return std.mem.readInt(u16, buf[2..4], .big);
    }
    if (buf.len < 10) return null;
    return std.mem.readInt(u64, buf[2..10], .big);
}

/// Maximum server-frame header size (no mask): 2 + 8.
pub const max_header = 10;

/// Writes an unmasked server frame header for `payload_len` into `out`
/// (must be >= max_header) and returns the header length.
pub fn writeHeader(out: []u8, fin: bool, opcode: Opcode, payload_len: usize) usize {
    out[0] = (@as(u8, if (fin) 0x80 else 0)) | @intFromEnum(opcode);
    if (payload_len < 126) {
        out[1] = @intCast(payload_len);
        return 2;
    } else if (payload_len <= 0xffff) {
        out[1] = 126;
        std.mem.writeInt(u16, out[2..4], @intCast(payload_len), .big);
        return 4;
    } else {
        out[1] = 127;
        std.mem.writeInt(u64, out[2..10], payload_len, .big);
        return 10;
    }
}

/// Allocates a complete unmasked server frame (header ++ payload).
pub fn frameMessage(a: Allocator, opcode: Opcode, payload: []const u8) Allocator.Error![]u8 {
    var hdr: [max_header]u8 = undefined;
    const hlen = writeHeader(&hdr, true, opcode, payload.len);
    const out = try a.alloc(u8, hlen + payload.len);
    @memcpy(out[0..hlen], hdr[0..hlen]);
    @memcpy(out[hlen..], payload);
    return out;
}

// ---------------------------------------------------------------------------
// tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn maskInto(dst: []u8, payload: []const u8, mask: [4]u8) void {
    for (payload, 0..) |b, i| dst[i] = b ^ mask[i & 3];
}

test "parse small masked text frame unmasks in place" {
    const mask = [4]u8{ 0x12, 0x34, 0x56, 0x78 };
    const body = "hello ws";
    var buf: [2 + 4 + 8]u8 = undefined;
    buf[0] = 0x80 | 0x1; // FIN + text
    buf[1] = 0x80 | @as(u8, body.len); // MASK + len
    @memcpy(buf[2..6], &mask);
    maskInto(buf[6..], body, mask);

    const res = try parse(&buf);
    try testing.expect(res == .frame);
    try testing.expect(res.frame.fin);
    try testing.expectEqual(Opcode.text, res.frame.opcode);
    try testing.expectEqualStrings(body, res.frame.payload);
    try testing.expectEqual(buf.len, res.frame.consumed);
}

test "parse reports incomplete for short buffers" {
    var buf = [_]u8{ 0x81, 0x85, 0x00 }; // says 5-byte masked payload, truncated
    try testing.expect((try parse(&buf)) == .incomplete);
}

test "16-bit and 64-bit lengths" {
    // 16-bit
    {
        const mask = [4]u8{ 1, 2, 3, 4 };
        const n = 300;
        var buf: [4 + 4 + n]u8 = undefined;
        buf[0] = 0x82; // FIN + binary
        buf[1] = 0x80 | 126;
        std.mem.writeInt(u16, buf[2..4], n, .big);
        @memcpy(buf[4..8], &mask);
        var payload: [n]u8 = undefined;
        for (&payload, 0..) |*p, i| p.* = @intCast(i % 256);
        maskInto(buf[8..], &payload, mask);
        const res = try parse(&buf);
        try testing.expectEqual(Opcode.binary, res.frame.opcode);
        try testing.expectEqualSlices(u8, &payload, res.frame.payload);
    }
    // 64-bit header shape
    {
        var out: [max_header]u8 = undefined;
        const h = writeHeader(&out, true, .binary, 70 * 1024);
        try testing.expectEqual(@as(usize, 10), h);
        try testing.expectEqual(@as(u8, 0x82), out[0]);
        try testing.expectEqual(@as(u8, 127), out[1]);
        try testing.expectEqual(@as(u64, 70 * 1024), std.mem.readInt(u64, out[2..10], .big));
    }
}

test "control frame constraints" {
    // ping with FIN=0 is a protocol error
    var buf = [_]u8{ 0x09, 0x80, 0, 0, 0, 0 };
    try testing.expectError(error.Protocol, parse(&buf));
    // RSV set is a protocol error
    var buf2 = [_]u8{ 0xC1, 0x80, 0, 0, 0, 0 };
    try testing.expectError(error.Protocol, parse(&buf2));
}

test "frameMessage round-trips through writeHeader" {
    const a = testing.allocator;
    const out = try frameMessage(a, .text, "abc");
    defer a.free(out);
    try testing.expectEqual(@as(u8, 0x81), out[0]);
    try testing.expectEqual(@as(u8, 3), out[1]);
    try testing.expectEqualStrings("abc", out[2..]);
}
