//! Collects the native WebSocket module inline tests (frame codec, opening
//! handshake, connection protocol) into a dedicated `test-ws` target.
const native = @import("native");

test {
    _ = native.ws.frame;
    _ = native.ws.handshake;
    _ = native.ws.connection;
}
