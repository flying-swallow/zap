//! Engine tests (src/core/Engine.zig): multi-loop accept + echo,
//! signal-driven shutdown, graceful drain of pending writes, and pub/sub
//! delivery through the engine's loop-bound scheduler.
const std = @import("std");
const native = @import("native");
const os = native.os;
const sync = native.sync;
const Engine = native.Engine;
const Loop = native.Loop;
const Conn = native.Conn;
const PubSub = native.PubSub;

const localhost: u32 = 0x7f000001;

// ---------------------------------------------------------------------------
// echo protocol (engine flavored)
// ---------------------------------------------------------------------------

const Stats = struct {
    opened: std.atomic.Value(usize) = .init(0),
    closed: std.atomic.Value(usize) = .init(0),
    engine: *Engine = undefined,
};

fn echoOnData(conn: *Conn) void {
    var buf: [4096]u8 = undefined;
    while (true) {
        switch (conn.read(&buf)) {
            .data => |n| conn.writeCopy(buf[0..n]) catch {},
            .would_block => return,
            .closed => {
                conn.close();
                return;
            },
        }
    }
}

fn echoOnClose(conn: *Conn) void {
    const stats: *Stats = @ptrCast(@alignCast(conn.udata));
    _ = stats.closed.fetchAdd(1, .monotonic);
}

const echo_protocol = Conn.Protocol{
    .on_data = echoOnData,
    .on_close = echoOnClose,
};

fn echoOnOpen(loop: *Loop, fd: os.fd_t, ctx: ?*anyopaque) void {
    const stats: *Stats = @ptrCast(@alignCast(ctx));
    _ = loop.attach(fd, &echo_protocol, stats, 0) catch {
        os.close(fd);
        return;
    };
    _ = stats.opened.fetchAdd(1, .monotonic);
}

fn sendAll(fd: os.fd_t, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        off += try os.write(fd, data[off..]);
    }
}

// ---------------------------------------------------------------------------

test "engine: multi-loop echo with concurrent clients, stop drains cleanly" {
    const a = std.testing.allocator;
    const engine = try Engine.init(a, 4);
    defer engine.deinit();

    var stats = Stats{ .engine = engine };
    const listener_fd = try engine.listenTcp("127.0.0.1", 0, echoOnOpen, &stats);
    const port = try os.boundPort(listener_fd);

    const runner = try std.Thread.spawn(.{}, Engine.start, .{engine});

    const Client = struct {
        fn run(p: u16, id: usize, failures: *std.atomic.Value(usize)) void {
            const fd = os.tcpConnectBlocking(localhost, p) catch {
                _ = failures.fetchAdd(1, .monotonic);
                return;
            };
            defer os.close(fd);
            var msgbuf: [32]u8 = undefined;
            var buf: [64]u8 = undefined;
            var i: usize = 0;
            while (i < 25) : (i += 1) {
                const msg = std.fmt.bufPrint(&msgbuf, "e{d}m{d}", .{ id, i }) catch unreachable;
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
    var clients: [12]std.Thread = undefined;
    for (&clients, 0..) |*t, id| {
        t.* = try std.Thread.spawn(.{}, Client.run, .{ port, id, &failures });
    }
    for (clients) |t| t.join();
    try std.testing.expectEqual(@as(usize, 0), failures.load(.acquire));
    try std.testing.expectEqual(@as(usize, 12), stats.opened.load(.acquire));

    engine.stop();
    runner.join();
    // the drain phase closed everything
    try std.testing.expectEqual(@as(usize, 12), stats.closed.load(.acquire));
}

test "engine: SIGTERM triggers stop" {
    const a = std.testing.allocator;
    const engine = try Engine.init(a, 2);
    defer engine.deinit();

    var stats = Stats{ .engine = engine };
    _ = try engine.listenTcp(null, 0, echoOnOpen, &stats);

    const runner = try std.Thread.spawn(.{}, Engine.start, .{engine});
    // give the loops a moment to start, then signal ourselves
    sync.sleepNs(50 * std.time.ns_per_ms);
    try std.posix.raise(std.posix.SIG.TERM);
    runner.join(); // returns only if the handler stopped the engine
}

test "engine: pub/sub delivery through loop injectors" {
    const a = std.testing.allocator;
    const engine = try Engine.init(a, 2);
    defer engine.deinit();

    const runner = try std.Thread.spawn(.{}, Engine.start, .{engine});
    defer {
        engine.stop();
        runner.join();
    }

    const Sub = struct {
        var count = std.atomic.Value(usize).init(0);
        var bytes = std.atomic.Value(usize).init(0);
        fn onMessage(sub: *PubSub.Subscription, msg: *PubSub.Message) PubSub.DeliveryResult {
            _ = sub;
            _ = count.fetchAdd(1, .monotonic);
            _ = bytes.fetchAdd(msg.data.len, .monotonic);
            return .ok;
        }
    };
    Sub.count.store(0, .release);
    Sub.bytes.store(0, .release);

    const s1 = try engine.pubsub.subscribe(.{ .channel = "engine-chan", .on_message = Sub.onMessage });
    const s2 = try engine.pubsub.subscribe(.{ .channel = "engine-chan", .on_message = Sub.onMessage });

    var i: usize = 0;
    while (i < 50) : (i += 1) {
        try engine.pubsub.publish("engine-chan", "payload!", false);
    }

    var spins: usize = 0;
    while (Sub.count.load(.acquire) < 100 and spins < 4000) : (spins += 1) {
        sync.sleepNs(1 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@as(usize, 100), Sub.count.load(.acquire));
    try std.testing.expectEqual(@as(usize, 800), Sub.bytes.load(.acquire));

    engine.pubsub.unsubscribe(s1);
    engine.pubsub.unsubscribe(s2);
}

test "engine: graceful drain flushes queued responses" {
    const a = std.testing.allocator;
    const engine = try Engine.init(a, 1);
    defer engine.deinit();

    // protocol that queues a large response then relies on the drain
    const Big = struct {
        var payload: []u8 = &.{};
        fn onData(conn: *Conn) void {
            var buf: [64]u8 = undefined;
            while (true) {
                switch (conn.read(&buf)) {
                    .data => {
                        conn.writeCopy(payload) catch {};
                        conn.close(); // graceful: flush then close
                    },
                    .would_block => return,
                    .closed => {
                        conn.close();
                        return;
                    },
                }
            }
        }
        fn onClose(_: *Conn) void {}
        const protocol = Conn.Protocol{ .on_data = onData, .on_close = onClose };
        fn onOpen(loop: *Loop, fd: os.fd_t, _: ?*anyopaque) void {
            _ = loop.attach(fd, &protocol, null, 0) catch os.close(fd);
        }
    };
    Big.payload = try a.alloc(u8, 1024 * 1024);
    defer a.free(Big.payload);
    @memset(Big.payload, 'Z');

    const listener_fd = try engine.listenTcp(null, 0, Big.onOpen, null);
    const port = try os.boundPort(listener_fd);
    const runner = try std.Thread.spawn(.{}, Engine.start, .{engine});

    const client = try os.tcpConnectBlocking(localhost, port);
    defer os.close(client);
    try sendAll(client, "go");

    // read everything until EOF; the graceful close must deliver all bytes
    var total: usize = 0;
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = try os.read(client, &buf);
        if (n == 0) break;
        total += n;
    }
    try std.testing.expectEqual(Big.payload.len, total);

    engine.stop();
    runner.join();
}
