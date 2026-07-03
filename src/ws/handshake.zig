//! RFC 6455 opening-handshake helpers for the native backend.
//!
//! Uses std crypto (not fio_sha1/fio_base64): the Sec-WebSocket-Accept is
//! base64(sha1(key ++ GUID)). The 101 response mirrors facil.io's
//! `websocket_upgrade` reply (Upgrade/Connection/Accept, no extensions).
const std = @import("std");

/// RFC 6455 §1.3 magic GUID appended to the client key before hashing.
pub const guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/// base64(sha1(key ++ GUID)) — always 28 bytes.
pub fn accept(key: []const u8) [28]u8 {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key);
    sha.update(guid);
    var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
    sha.final(&digest);
    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &digest);
    return out;
}

/// Writes the 101 Switching Protocols response for `key` into `out`
/// (needs >= 130 bytes) and returns the used slice.
pub fn response(out: []u8, key: []const u8) []u8 {
    const acc = accept(key);
    const head =
        "HTTP/1.1 101 Switching Protocols\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Connection: Upgrade\r\n" ++
        "Sec-WebSocket-Accept: ";
    var i: usize = 0;
    @memcpy(out[i..][0..head.len], head);
    i += head.len;
    @memcpy(out[i..][0..acc.len], &acc);
    i += acc.len;
    @memcpy(out[i..][0..4], "\r\n\r\n");
    i += 4;
    return out[0..i];
}

/// Max size of the 101 response (fixed headers + 28-byte accept).
pub const response_max = 130;

const testing = std.testing;

test "accept matches the RFC 6455 example" {
    // RFC 6455 §1.3 worked example
    const acc = accept("dGhlIHNhbXBsZSBub25jZQ==");
    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &acc);
}

test "response is a well-formed 101" {
    var buf: [response_max]u8 = undefined;
    const r = response(&buf, "dGhlIHNhbXBsZSBub25jZQ==");
    try testing.expect(std.mem.startsWith(u8, r, "HTTP/1.1 101 Switching Protocols\r\n"));
    try testing.expect(std.mem.endsWith(u8, r, "\r\n\r\n"));
    try testing.expect(std.mem.indexOf(u8, r, "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n") != null);
    try testing.expect(r.len <= response_max);
}
