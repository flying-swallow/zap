//! Benchmark server used to A/B the http backends (facil.io C vs native Zig).
//! Serves a plaintext hello on `/` and static files from tools/bench/public.
//! Run with: zig build bench-server && ./zig-out/bin/bench_server

const std = @import("std");
const zap = @import("zap");

fn on_request(r: zap.Request) !void {
    try r.sendBody("<html><body><h1>Hello from ZAP!!!</h1></body></html>");
}

pub fn main() !void {
    var listener = zap.HttpListener.init(.{
        .port = 3097,
        .on_request = on_request,
        .log = false,
        .max_clients = 100000,
        .public_folder = "tools/bench/public",
    });
    try listener.listen();

    std.debug.print("bench server listening on 0.0.0.0:3097\n", .{});

    zap.start(.{
        .threads = 4,
        // single process: comparable with the native backend's threading model
        .workers = 1,
    });
}
