//! Reactor core tests (src/core/{Loop,Conn,Poller,ConnTable}.zig): an echo
//! protocol served over real sockets on a native loop thread — accept,
//! read/write, queued writes larger than the socket buffer, sendfile,
//! cross-thread task injection, stale-handle fallbacks, activity timeouts
//! and graceful close. No HTTP involved.
const std = @import("std");
const native = @import("native");
const os = native.os;
const sync = native.sync;
const Loop = native.Loop;
const Conn = native.Conn;

const localhost: u32 = 0x7f000001;

// ---------------------------------------------------------------------------
// echo protocol
// ---------------------------------------------------------------------------

const EchoStats = struct {
    opened: std.atomic.Value(usize) = .init(0),
    closed: std.atomic.Value(usize) = .init(0),
    timeouts: std.atomic.Value(usize) = .init(0),
    /// bytes to blast back when a "BIG" command arrives
    big_payload: []const u8 = "",
    /// file to stream when a "FILE <path>" command arrives
    file_path: ?[]const u8 = null,
};

fn echoOnData(conn: *Conn) void {
    const stats: *EchoStats = @ptrCast(@alignCast(conn.udata));
    var buf: [4096]u8 = undefined;
    while (true) {
        switch (conn.read(&buf)) {
            .data => |n| {
                const msg = buf[0..n];
                if (std.mem.startsWith(u8, msg, "BIG")) {
                    conn.writeCopy(stats.big_payload) catch {};
                } else if (std.mem.startsWith(u8, msg, "FILE")) {
                    const st = os.stat(@ptrCast(stats.file_path.?.ptr)) catch unreachable;
                    const fd = os.open(@ptrCast(stats.file_path.?.ptr), .{}, 0) catch unreachable;
                    conn.writeFile(fd, 0, st.size) catch {};
                } else if (std.mem.startsWith(u8, msg, "QUIT")) {
                    conn.writeCopy("bye") catch {};
                    conn.close(); // graceful: after the queue drains
                } else {
                    conn.writeCopy(msg) catch {};
                }
            },
            .would_block => return,
            .closed => {
                conn.close();
                return;
            },
        }
    }
}

fn echoOnClose(conn: *Conn) void {
    const stats: *EchoStats = @ptrCast(@alignCast(conn.udata));
    _ = stats.closed.fetchAdd(1, .monotonic);
}

fn echoOnTimeout(conn: *Conn) void {
    const stats: *EchoStats = @ptrCast(@alignCast(conn.udata));
    _ = stats.timeouts.fetchAdd(1, .monotonic);
    conn.close();
}

const echo_protocol = Conn.Protocol{
    .on_data = echoOnData,
    .on_close = echoOnClose,
    .on_timeout = echoOnTimeout,
};

const AcceptCtx = struct {
    stats: *EchoStats,
    timeout_sec: u8 = 0,
};

fn echoAccept(loop: *Loop, listener_fd: os.fd_t, ctx: ?*anyopaque) void {
    const actx: *AcceptCtx = @ptrCast(@alignCast(ctx));
    while (os.accept(listener_fd) catch null) |fd| {
        os.tuneAccepted(fd);
        _ = loop.attach(fd, &echo_protocol, actx.stats, actx.timeout_sec) catch {
            os.close(fd);
            return;
        };
        _ = actx.stats.opened.fetchAdd(1, .monotonic);
    }
}

// ---------------------------------------------------------------------------
// blocking client helpers
// ---------------------------------------------------------------------------

fn sendAll(fd: os.fd_t, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        off += try os.write(fd, data[off..]);
    }
}

fn recvExact(fd: os.fd_t, buf: []u8) ![]u8 {
    var off: usize = 0;
    while (off < buf.len) {
        const n = try os.read(fd, buf[off..]);
        if (n == 0) break;
        off += n;
    }
    return buf[0..off];
}

const Server = struct {
    loop: Loop,
    thread: std.Thread = undefined,
    port: u16 = 0,
    listener_fd: os.fd_t = -1,

    fn start(self: *Server, a: std.mem.Allocator, actx: *AcceptCtx) !void {
        self.loop = try Loop.init(a);
        self.listener_fd = try os.tcpListen(localhost, 0, 64, false);
        self.port = try os.boundPort(self.listener_fd);
        try self.loop.addListener(self.listener_fd, echoAccept, actx);
        self.thread = try std.Thread.spawn(.{}, Loop.run, .{&self.loop});
    }

    fn stop(self: *Server) void {
        self.loop.stop();
        self.thread.join();
        os.close(self.listener_fd);
        self.loop.deinit();
    }
};

// ---------------------------------------------------------------------------

test "echo roundtrip over a real socket" {
    const a = std.testing.allocator;
    var stats = EchoStats{};
    var actx = AcceptCtx{ .stats = &stats };
    var srv: Server = undefined;
    try srv.start(a, &actx);
    defer srv.stop();

    const client = try os.tcpConnectBlocking(localhost, srv.port);
    defer os.close(client);

    try sendAll(client, "hello reactor");
    var buf: [64]u8 = undefined;
    const n = try os.read(client, &buf);
    try std.testing.expectEqualStrings("hello reactor", buf[0..n]);

    // several round trips on the same connection
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        var msgbuf: [32]u8 = undefined;
        const msg = try std.fmt.bufPrint(&msgbuf, "ping {d}", .{i});
        try sendAll(client, msg);
        const rn = try os.read(client, &buf);
        try std.testing.expectEqualStrings(msg, buf[0..rn]);
    }
}

test "large queued write exceeding socket buffers" {
    const a = std.testing.allocator;
    const big = try a.alloc(u8, 2 * 1024 * 1024);
    defer a.free(big);
    for (big, 0..) |*b, i| b.* = @intCast((i * 31) & 0xff);

    var stats = EchoStats{ .big_payload = big };
    var actx = AcceptCtx{ .stats = &stats };
    var srv: Server = undefined;
    try srv.start(a, &actx);
    defer srv.stop();

    const client = try os.tcpConnectBlocking(localhost, srv.port);
    defer os.close(client);

    try sendAll(client, "BIG");
    const got = try a.alloc(u8, big.len);
    defer a.free(got);
    const received = try recvExact(client, got);
    try std.testing.expectEqual(big.len, received.len);
    try std.testing.expect(std.mem.eql(u8, big, received));
}

test "writeFile streams a file over the socket" {
    const a = std.testing.allocator;
    // fixture file
    const path = "/tmp/zap_core_sendfile_test\x00";
    const zpath: [*:0]const u8 = @ptrCast(path.ptr);
    _ = os.unlink(zpath) catch {};
    {
        const fd = try os.open(zpath, .{ .write = true, .create = true, .exclusive = true }, 0o600);
        defer os.close(fd);
        var chunk: [1024]u8 = undefined;
        var i: usize = 0;
        var off: u64 = 0;
        while (i < 100) : (i += 1) {
            @memset(&chunk, 'A' + @as(u8, @intCast(i % 26)));
            var rest: []const u8 = &chunk;
            while (rest.len > 0) {
                const n = try os.pwrite(fd, rest, off);
                off += n;
                rest = rest[n..];
            }
        }
    }
    defer os.unlink(zpath) catch {};

    var stats = EchoStats{ .file_path = path[0 .. path.len - 1] };
    var actx = AcceptCtx{ .stats = &stats };
    var srv: Server = undefined;
    try srv.start(a, &actx);
    defer srv.stop();

    const client = try os.tcpConnectBlocking(localhost, srv.port);
    defer os.close(client);
    try sendAll(client, "FILE");

    const got = try a.alloc(u8, 100 * 1024);
    defer a.free(got);
    const received = try recvExact(client, got);
    try std.testing.expectEqual(@as(usize, 100 * 1024), received.len);
    try std.testing.expectEqual(@as(u8, 'A'), received[0]);
    try std.testing.expectEqual(@as(u8, 'A' + 99 % 26), received[received.len - 1]);
}

test "graceful close flushes pending writes" {
    const a = std.testing.allocator;
    var stats = EchoStats{};
    var actx = AcceptCtx{ .stats = &stats };
    var srv: Server = undefined;
    try srv.start(a, &actx);
    defer srv.stop();

    const client = try os.tcpConnectBlocking(localhost, srv.port);
    defer os.close(client);
    try sendAll(client, "QUIT");
    var buf: [16]u8 = undefined;
    const got = try recvExact(client, &buf);
    try std.testing.expectEqualStrings("bye", got); // then EOF
}

test "cross-thread injection: plain tasks and stale-handle fallbacks" {
    const a = std.testing.allocator;
    var stats = EchoStats{};
    var actx = AcceptCtx{ .stats = &stats };
    var srv: Server = undefined;
    try srv.start(a, &actx);
    defer srv.stop();

    const Flags = struct {
        var plain_ran = std.atomic.Value(bool).init(false);
        var fallback_ran = std.atomic.Value(bool).init(false);
        fn plainTask(_: ?*anyopaque, _: ?*anyopaque) void {
            plain_ran.store(true, .release);
        }
        fn connTask(_: *Conn, _: ?*anyopaque) void {}
        fn fallbackTask(_: ?*anyopaque) void {
            fallback_ran.store(true, .release);
        }
    };
    try srv.loop.inject(.{ .plain = .{ .run = Flags.plainTask } });
    // a handle that never existed -> fallback must fire
    try srv.loop.injectConnTask(.{ .fd = 12345, .gen = 42 }, Flags.connTask, Flags.fallbackTask, null);

    var spins: usize = 0;
    while ((!Flags.plain_ran.load(.acquire) or !Flags.fallback_ran.load(.acquire)) and spins < 3000) : (spins += 1) {
        sync.sleepNs(1 * std.time.ns_per_ms);
    }
    try std.testing.expect(Flags.plain_ran.load(.acquire));
    try std.testing.expect(Flags.fallback_ran.load(.acquire));
}

test "activity timeout fires and closes idle connections" {
    const a = std.testing.allocator;
    var stats = EchoStats{};
    var actx = AcceptCtx{ .stats = &stats, .timeout_sec = 1 };
    var srv: Server = undefined;
    try srv.start(a, &actx);
    defer srv.stop();

    const client = try os.tcpConnectBlocking(localhost, srv.port);
    defer os.close(client);
    // confirm it's alive, then go idle
    try sendAll(client, "hi");
    var buf: [8]u8 = undefined;
    _ = try os.read(client, &buf);

    var spins: usize = 0;
    while (stats.timeouts.load(.acquire) == 0 and spins < 4000) : (spins += 1) {
        sync.sleepNs(1 * std.time.ns_per_ms);
    }
    try std.testing.expect(stats.timeouts.load(.acquire) >= 1);
    // the timeout handler closes; the client should see EOF
    const n = try os.read(client, &buf);
    try std.testing.expectEqual(@as(usize, 0), n);

    spins = 0;
    while (stats.closed.load(.acquire) == 0 and spins < 2000) : (spins += 1) {
        sync.sleepNs(1 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@as(usize, 1), stats.closed.load(.acquire));
}

test "many concurrent clients" {
    const a = std.testing.allocator;
    var stats = EchoStats{};
    var actx = AcceptCtx{ .stats = &stats };
    var srv: Server = undefined;
    try srv.start(a, &actx);
    defer srv.stop();

    const Client = struct {
        fn run(port: u16, id: usize, failures: *std.atomic.Value(usize)) void {
            const fd = os.tcpConnectBlocking(localhost, port) catch {
                _ = failures.fetchAdd(1, .monotonic);
                return;
            };
            defer os.close(fd);
            var msgbuf: [32]u8 = undefined;
            var buf: [64]u8 = undefined;
            var i: usize = 0;
            while (i < 20) : (i += 1) {
                const msg = std.fmt.bufPrint(&msgbuf, "c{d}m{d}", .{ id, i }) catch unreachable;
                sendAll(fd, msg) catch {
                    _ = failures.fetchAdd(1, .monotonic);
                    return;
                };
                const n = os.read(fd, &buf) catch {
                    _ = failures.fetchAdd(1, .monotonic);
                    return;
                };
                if (!std.mem.eql(u8, msg, buf[0..n])) {
                    _ = failures.fetchAdd(1, .monotonic);
                    return;
                }
            }
        }
    };
    var failures = std.atomic.Value(usize).init(0);
    var threads: [16]std.Thread = undefined;
    for (&threads, 0..) |*t, id| {
        t.* = try std.Thread.spawn(.{}, Client.run, .{ srv.port, id, &failures });
    }
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(usize, 0), failures.load(.acquire));
    try std.testing.expectEqual(@as(usize, 16), stats.opened.load(.acquire));
}
