//! Umbrella module for the native (pure Zig) engine internals — reactor
//! core, pub/sub, HTTP/1.1 modules. Imported as the `native` module by the
//! unit-test targets in build.zig; the zap engine backend
//! (src/engine/native_backend.zig) builds on the same files.
pub const PubSub = @import("core/PubSub.zig");
pub const glob = @import("core/glob.zig");
pub const sync = @import("core/sync.zig");
pub const os = @import("core/os.zig");
pub const Poller = @import("core/Poller.zig");
pub const ConnTable = @import("core/ConnTable.zig");
pub const Conn = @import("core/Conn.zig");
pub const Loop = @import("core/Loop.zig");
pub const Engine = @import("core/Engine.zig");
pub const http1 = @import("http1/http1.zig");
pub const ws = @import("ws/ws.zig");

test {
    // collect the inline tests of all submodules
    _ = PubSub;
    _ = glob;
    _ = sync;
    _ = os;
    _ = Poller;
    _ = ConnTable;
    _ = Conn;
    _ = Loop;
    _ = Engine;
    _ = http1.parser;
    _ = http1.request_data;
    _ = http1.response;
    _ = http1.body_parser;
    _ = http1.static;
    _ = http1.mime;
    _ = ws.frame;
    _ = ws.handshake;
    _ = ws.connection;
}
