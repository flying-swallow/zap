//! Native HTTP/1 server core for the `native` (zio) backend.
//!
//! This is the code that fills the stubbed reactor in `engine.zig`: a zio
//! accept loop that spawns one coroutine per connection, parses requests with
//! the pure-Zig `http1.zig` parser, dispatches to a handler, and writes the
//! response — all on zio's `std.Io`-backed event loop.
//!
//! `engine.zig`'s `workerStartup` owns a per-worker `zio.Runtime` and calls
//! `acceptLoop` here; the accept loop runs inline on the worker's main executor
//! until canceled (see `Engine.stop`). Nothing in this file is process-shared,
//! so it lives entirely off the `mmap` `Engine` region — only cross-process
//! bookkeeping stays there.
//!
//! First cut deliberately covers HTTP/1 plaintext with in-buffer bodies only.
//! TLS, WebSocket upgrade, and streamed bodies larger than the read buffer are
//! later stages (they remain on the facil.io backend for now).
const std = @import("std");
const zio = @import("zio");
const http1 = @import("http1");

const log = std.log.scoped(.zap_native);

/// Max bytes buffered per connection for request line + headers + (in-buffer)
/// body. Requests exceeding this are rejected with a closed connection.
pub const max_request_size = 64 * 1024;

pub const Header = struct { name: []const u8, value: []const u8 };

/// A parsed request. All slices are owned by the per-connection arena passed to
/// `handleConn`, so they are valid for the duration of the handler call only.
pub const Request = struct {
    arena: std.mem.Allocator,
    method: []const u8 = "",
    path: []const u8 = "",
    query: []const u8 = "",
    version: []const u8 = "",
    headers: std.ArrayListUnmanaged(Header) = .empty,
    body: std.ArrayListUnmanaged(u8) = .empty,

    pub fn getHeader(self: *const Request, name: []const u8) ?[]const u8 {
        for (self.headers.items) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        }
        return null;
    }

    /// HTTP/1.1 keeps the connection alive unless `Connection: close`; HTTP/1.0
    /// closes unless `Connection: keep-alive`.
    fn wantsKeepAlive(self: *const Request) bool {
        const conn = self.getHeader("connection");
        if (std.mem.eql(u8, self.version, "HTTP/1.0")) {
            return conn != null and std.ascii.eqlIgnoreCase(conn.?, "keep-alive");
        }
        return conn == null or !std.ascii.eqlIgnoreCase(conn.?, "close");
    }
};

/// The response a handler fills in. Body is accumulated into the arena.
pub const Response = struct {
    arena: std.mem.Allocator,
    status: u16 = 200,
    content_type: []const u8 = "text/plain",
    extra_headers: std.ArrayListUnmanaged(Header) = .empty,
    body: std.ArrayListUnmanaged(u8) = .empty,

    pub fn setStatus(self: *Response, status: u16) void {
        self.status = status;
    }

    pub fn setHeader(self: *Response, name: []const u8, value: []const u8) !void {
        try self.extra_headers.append(self.arena, .{ .name = name, .value = value });
    }

    pub fn sendBody(self: *Response, data: []const u8) !void {
        try self.body.appendSlice(self.arena, data);
    }
};

/// User request handler. `ctx` carries the listener's opaque context (in zap
/// this becomes the `App`/`HttpListener` dispatch entry, i.e. `App.onRequest`).
pub const Handler = *const fn (ctx: ?*anyopaque, req: *const Request, res: *Response) anyerror!void;

// ===========================================================================
// http1.zig handler adaptor — copies parser slices (which point into the read
// buffer and are lowercased in place) into the per-connection arena.
// ===========================================================================

const Builder = struct {
    req: *Request,
    completed: bool = false,
    failed: bool = false,

    fn dup(self: *Builder, s: []const u8) []const u8 {
        return self.req.arena.dupe(u8, s) catch {
            self.failed = true;
            return "";
        };
    }

    pub fn onMethod(self: *Builder, name: []const u8) bool {
        self.req.method = self.dup(name);
        return !self.failed;
    }
    pub fn onPath(self: *Builder, path: []const u8) bool {
        self.req.path = self.dup(path);
        return !self.failed;
    }
    pub fn onQuery(self: *Builder, query: []const u8) bool {
        self.req.query = self.dup(query);
        return !self.failed;
    }
    pub fn onVersion(self: *Builder, version: []const u8) bool {
        self.req.version = self.dup(version);
        return !self.failed;
    }
    pub fn onHeader(self: *Builder, name: []const u8, value: []const u8) bool {
        self.req.headers.append(self.req.arena, .{
            .name = self.dup(name),
            .value = self.dup(value),
        }) catch {
            self.failed = true;
        };
        return !self.failed;
    }
    pub fn onBodyChunk(self: *Builder, data: []const u8) bool {
        self.req.body.appendSlice(self.req.arena, data) catch {
            self.failed = true;
        };
        return !self.failed;
    }
    pub fn onRequest(self: *Builder) bool {
        self.completed = true;
        return true;
    }
    // Server side never parses responses, but the parser requires the method.
    pub fn onStatus(_: *Builder, _: i64, _: []const u8) bool {
        return false;
    }
    pub fn onResponse(_: *Builder) bool {
        return false;
    }
    pub fn onError(self: *Builder) bool {
        self.failed = true;
        return false;
    }
};

// ===========================================================================
// Accept loop + per-connection coroutine.
// ===========================================================================

/// Accept connections on `listener`, spawning one coroutine per connection.
/// Blocks the calling coroutine until the accept is canceled (worker shutdown).
/// This is what `engine.zig`'s `workerStartup` runs on the worker's executor.
pub fn acceptLoop(gpa: std.mem.Allocator, listener: zio.net.Server, handler: Handler, ctx: ?*anyopaque) !void {
    var group: zio.Group = .init;
    defer group.cancel();

    while (true) {
        const stream = listener.accept(.{}) catch |err| switch (err) {
            error.Canceled => break,
            else => return err,
        };
        errdefer stream.close();
        try group.spawn(handleConn, .{ gpa, stream, handler, ctx });
    }
}

fn handleConn(gpa: std.mem.Allocator, stream: zio.net.Stream, handler: Handler, ctx: ?*anyopaque) void {
    defer stream.close();

    // Per-connection (per-coroutine) arena — NOT per-OS-thread. Many connections
    // share one executor thread, so a thread-keyed arena would be a data race.
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var buf: [max_request_size]u8 = undefined;
    var filled: usize = 0;
    var parser: http1.Parser = .{}; // resets itself after each completed request

    while (true) {
        var req = Request{ .arena = arena };
        var builder = Builder{ .req = &req };

        // Read + parse until one request completes (resumable across reads).
        while (!builder.completed) {
            const consumed = parser.parse(&builder, buf[0..filled]);
            if (builder.failed) return;
            // Drop the bytes the parser consumed, keep the tail.
            if (consumed >= filled) {
                filled = 0;
            } else if (consumed > 0) {
                std.mem.copyForwards(u8, buf[0..], buf[consumed..filled]);
                filled -= consumed;
            }
            if (builder.completed) break;

            if (filled == buf.len) return; // headers/body too large
            const n = stream.read(buf[filled..], .none) catch return;
            if (n == 0) return; // client closed
            filled += n;
        }

        // Dispatch.
        var res = Response{ .arena = arena };
        handler(ctx, &req, &res) catch |err| {
            log.err("handler error: {}", .{err});
            res = Response{ .arena = arena, .status = 500 };
            res.sendBody("500 - internal server error\r\n") catch return;
        };

        writeResponse(stream, &res) catch return;

        if (!req.wantsKeepAlive()) return;
        _ = arena_state.reset(.retain_capacity); // reuse arena for the next request
    }
}

fn writeResponse(stream: zio.net.Stream, res: *const Response) !void {
    var head_buf: [512]u8 = undefined;
    const head = try std.fmt.bufPrint(
        &head_buf,
        "HTTP/1.1 {d} {s}\r\nContent-Length: {d}\r\nContent-Type: {s}\r\n",
        .{ res.status, reasonPhrase(res.status), res.body.items.len, res.content_type },
    );
    try stream.writeAll(head, .none);

    for (res.extra_headers.items) |h| {
        var hb: [512]u8 = undefined;
        const line = try std.fmt.bufPrint(&hb, "{s}: {s}\r\n", .{ h.name, h.value });
        try stream.writeAll(line, .none);
    }
    try stream.writeAll("\r\n", .none);
    if (res.body.items.len > 0) try stream.writeAll(res.body.items, .none);
}

fn reasonPhrase(status: u16) []const u8 {
    return switch (status) {
        200 => "OK",
        201 => "Created",
        204 => "No Content",
        400 => "Bad Request",
        404 => "Not Found",
        405 => "Method Not Allowed",
        500 => "Internal Server Error",
        else => "OK",
    };
}

// ===========================================================================
// Engine reactor entry — the body `engine.zig`'s `reactor_run` hook drives.
//
// `zap.zig` (native backend) publishes the listen config + handler here and
// binds `engine.reactor_run = &reactorEntry`. Each forked worker then calls
// `reactorEntry(threads, &engine.active)` from `workerStartup`, which creates
// this worker's own `zio.Runtime`, binds the listener with SO_REUSEPORT (so
// every worker shares the port; the kernel load-balances accepts — no shared
// connection table needed), and runs the accept loop until `active` clears.
// ===========================================================================

pub const WorkerConfig = struct {
    ip: []const u8 = "0.0.0.0",
    port: u16 = 3000,
    handler: Handler,
    ctx: ?*anyopaque = null,
    gpa: std.mem.Allocator,
};

var worker_config: ?WorkerConfig = null;

/// Publish the config the reactor will serve (called by zap.zig before start).
pub fn configure(cfg: WorkerConfig) void {
    worker_config = cfg;
}

/// Matches `engine.ReactorFn`. Bind with `engine.reactor_run = &reactorEntry`.
pub fn reactorEntry(threads: u16, active: *const u8) void {
    const cfg = worker_config orelse {
        log.err("native reactor started without a config", .{});
        return;
    };
    runWorker(cfg, threads, active) catch |err| {
        log.err("native reactor exited: {}", .{err});
    };
}

fn runWorker(cfg: WorkerConfig, threads: u16, active: *const u8) !void {
    // Process-local runtime: created AFTER fork, one per worker (io_uring/kqueue
    // rings and executor threads do not survive fork()).
    const rt = try zio.Runtime.init(cfg.gpa, .{
        .executors = .exact(@intCast(@max(1, threads))),
    });
    defer rt.deinit();

    // TODO: publish rt.io() to App (App.setWorkerIo) so handler-side std.Io
    //       locks/sleep route through this worker's event loop.

    const addr = try zio.net.IpAddress.parseIp4(cfg.ip, cfg.port);
    const listener = try addr.listen(.{ .reuse_address = true });
    defer listener.close();

    log.info("native worker listening on {s}:{d} ({d} executors)", .{ cfg.ip, cfg.port, threads });

    // TODO: observe `active` to break the accept loop on stop() — needs a zio
    //       cancellation/timer wrapping accept (see plan: timeouts/shutdown).
    _ = active;
    try acceptLoop(cfg.gpa, listener, cfg.handler, cfg.ctx);
}

// ===========================================================================
// Functional loopback test: real zio accept loop + client over a Unix socket,
// driven through the http1.zig parser. Proves the whole native path builds and
// serves on zio. Run: `zig build test-zap-native-server`.
// ===========================================================================

fn testHandler(_: ?*anyopaque, req: *const Request, res: *Response) !void {
    if (std.mem.eql(u8, req.path, "/hello")) {
        try res.sendBody("hello native\n");
    } else {
        res.setStatus(404);
        try res.sendBody("not found\n");
    }
}

const TestPeers = struct {
    sock_path: []const u8,
    got: [1024]u8 = undefined,
    got_len: usize = 0,
    ready: zio.ResetEvent = .init,
};

fn testServerTask(gpa: std.mem.Allocator, peers: *TestPeers) !void {
    const addr = try zio.net.UnixAddress.init(peers.sock_path);
    const listener = try addr.listen(.{});
    defer listener.close();
    peers.ready.set();
    try acceptLoop(gpa, listener, testHandler, null);
}

fn testClientTask(peers: *TestPeers) !void {
    try peers.ready.wait();
    const addr = try zio.net.UnixAddress.init(peers.sock_path);
    const stream = try addr.connect(.{});
    defer stream.close();

    const request = "GET /hello HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
    try stream.writeAll(request, .none);

    while (true) {
        const n = try stream.read(peers.got[peers.got_len..], .none);
        if (n == 0) break;
        peers.got_len += n;
        if (peers.got_len == peers.got.len) break;
    }
}

test "native server serves a request over zio" {
    const gpa = std.testing.allocator;
    const rt = try zio.Runtime.init(gpa, .{});
    defer rt.deinit();

    // Unique-ish path in the system temp dir (no port allocation to race on).
    var path_buf: [128]u8 = undefined;
    const sock_path = try std.fmt.bufPrintZ(&path_buf, "/tmp/zap_native_{d}.sock", .{std.c.getpid()});
    _ = std.c.unlink(sock_path.ptr);
    defer _ = std.c.unlink(sock_path.ptr);

    var peers = TestPeers{ .sock_path = sock_path };

    var server_handle = try rt.spawn(testServerTask, .{ gpa, &peers });
    defer server_handle.cancel();

    var client_handle = try rt.spawn(testClientTask, .{&peers});
    try client_handle.join();

    const response = peers.got[0..peers.got_len];
    try std.testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, response, "hello native\n") != null);
}
