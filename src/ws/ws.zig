//! Native WebSocket modules (umbrella import): RFC 6455 frame codec, opening
//! handshake, and the connection protocol layered on core.Conn.
pub const frame = @import("frame.zig");
pub const handshake = @import("handshake.zig");
pub const connection = @import("connection.zig");

pub const WsConn = connection.WsConn;

test {
    _ = frame;
    _ = handshake;
    _ = connection;
}
