//! Unit + threaded stress tests for the native pub/sub core
//! (src/core/PubSub.zig). No network, no zap module — the delivery
//! executor is a test-local task queue / thread pool.
const std = @import("std");
const Allocator = std.mem.Allocator;
const PubSub = @import("native").PubSub;
const glob = PubSub.glob;
const sync = PubSub.sync;

// ---------------------------------------------------------------------------
// test executors
// ---------------------------------------------------------------------------

/// queues scheduled drains; the test pumps them manually (single thread)
const ManualExecutor = struct {
    q: std.ArrayList(*PubSub.Subscription) = .empty,
    a: Allocator,

    fn scheduler(self: *ManualExecutor) PubSub.Scheduler {
        return .{ .ctx = self, .schedule = scheduleCb };
    }
    fn scheduleCb(ctx: ?*anyopaque, sub: *PubSub.Subscription) void {
        const self: *ManualExecutor = @ptrCast(@alignCast(ctx));
        self.q.append(self.a, sub) catch unreachable;
    }
    /// runs pending drains until quiescent
    fn pump(self: *ManualExecutor, ps: *PubSub) void {
        while (self.q.items.len > 0) {
            const sub = self.q.orderedRemove(0);
            ps.drain(sub);
        }
    }
    fn deinit(self: *ManualExecutor) void {
        self.q.deinit(self.a);
    }
};

/// N worker threads pulling scheduled drains from a locked queue (polling —
/// the engine core deliberately has no Io-based condvars; see core/sync.zig)
const ThreadedExecutor = struct {
    a: Allocator,
    ps: *PubSub = undefined,
    mutex: sync.Lock = .{},
    q: std.ArrayList(*PubSub.Subscription) = .empty,
    stop: std.atomic.Value(bool) = .init(false),
    busy: std.atomic.Value(usize) = .init(0),
    threads: []std.Thread = &.{},

    fn scheduler(self: *ThreadedExecutor) PubSub.Scheduler {
        return .{ .ctx = self, .schedule = scheduleCb };
    }
    fn scheduleCb(ctx: ?*anyopaque, sub: *PubSub.Subscription) void {
        const self: *ThreadedExecutor = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        self.q.append(self.a, sub) catch unreachable;
        self.mutex.unlock();
    }
    fn start(self: *ThreadedExecutor, n: usize) !void {
        self.threads = try self.a.alloc(std.Thread, n);
        for (self.threads) |*t| t.* = try std.Thread.spawn(.{}, worker, .{self});
    }
    fn worker(self: *ThreadedExecutor) void {
        while (true) {
            self.mutex.lock();
            const sub: ?*PubSub.Subscription = if (self.q.items.len > 0) self.q.orderedRemove(0) else null;
            if (sub != null) _ = self.busy.fetchAdd(1, .acq_rel);
            self.mutex.unlock();
            if (sub) |s| {
                self.ps.drain(s);
                _ = self.busy.fetchSub(1, .acq_rel);
            } else if (self.stop.load(.acquire)) {
                return;
            } else {
                sync.sleepNs(100 * std.time.ns_per_us);
            }
        }
    }
    /// waits until the queue is empty and workers are idle, then stops them
    fn join(self: *ThreadedExecutor) void {
        while (true) {
            self.mutex.lock();
            const empty = self.q.items.len == 0;
            self.mutex.unlock();
            if (empty and self.busy.load(.acquire) == 0) break;
            sync.sleepNs(1 * std.time.ns_per_ms);
        }
        self.stop.store(true, .release);
        for (self.threads) |t| t.join();
        self.a.free(self.threads);
        self.q.deinit(self.a);
    }
};

// ---------------------------------------------------------------------------
// counting subscriber helper
// ---------------------------------------------------------------------------

const Counter = struct {
    count: std.atomic.Value(usize) = .init(0),
    bytes: std.atomic.Value(usize) = .init(0),
    unsubscribed: std.atomic.Value(usize) = .init(0),
    last: [64]u8 = undefined,
    last_len: std.atomic.Value(usize) = .init(0),

    fn onMessage(sub: *PubSub.Subscription, msg: *PubSub.Message) PubSub.DeliveryResult {
        const self: *Counter = @ptrCast(@alignCast(sub.getUdata()));
        _ = self.count.fetchAdd(1, .monotonic);
        _ = self.bytes.fetchAdd(msg.data.len, .monotonic);
        if (msg.data.len <= self.last.len) {
            @memcpy(self.last[0..msg.data.len], msg.data);
            self.last_len.store(msg.data.len, .release);
        }
        return .ok;
    }
    fn onUnsubscribe(udata: ?*anyopaque) void {
        const self: *Counter = @ptrCast(@alignCast(udata));
        _ = self.unsubscribed.fetchAdd(1, .monotonic);
    }
};

// ---------------------------------------------------------------------------
// unit tests (manual executor)
// ---------------------------------------------------------------------------

test "exact channel: subscribe, publish, unsubscribe, channel lifecycle" {
    const a = std.testing.allocator;
    var exec = ManualExecutor{ .a = a };
    defer exec.deinit();
    var ps = PubSub.init(a, exec.scheduler());
    defer ps.deinit();

    var c1 = Counter{};
    var c2 = Counter{};
    const s1 = try ps.subscribe(.{ .channel = "room", .on_message = Counter.onMessage, .on_unsubscribe = Counter.onUnsubscribe, .udata = &c1 });
    const s2 = try ps.subscribe(.{ .channel = "room", .on_message = Counter.onMessage, .on_unsubscribe = Counter.onUnsubscribe, .udata = &c2 });
    try std.testing.expectEqual(@as(usize, 1), ps.exactChannelCount());

    try ps.publish("room", "hello", false);
    try ps.publish("other", "nope", false); // no subscribers -> dropped
    exec.pump(&ps);

    try std.testing.expectEqual(@as(usize, 1), c1.count.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), c2.count.load(.acquire));
    try std.testing.expectEqualStrings("hello", c1.last[0..c1.last_len.load(.acquire)]);

    ps.unsubscribe(s1);
    try ps.publish("room", "again", false);
    exec.pump(&ps);
    try std.testing.expectEqual(@as(usize, 1), c1.count.load(.acquire));
    try std.testing.expectEqual(@as(usize, 2), c2.count.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), c1.unsubscribed.load(.acquire));

    ps.unsubscribe(s2);
    try std.testing.expectEqual(@as(usize, 0), ps.exactChannelCount());
}

test "pattern channel: glob matching delivery" {
    const a = std.testing.allocator;
    var exec = ManualExecutor{ .a = a };
    defer exec.deinit();
    var ps = PubSub.init(a, exec.scheduler());
    defer ps.deinit();

    var c = Counter{};
    const s = try ps.subscribe(.{
        .channel = "chat/*",
        .match = glob.match_fn,
        .on_message = Counter.onMessage,
        .udata = &c,
    });
    try std.testing.expectEqual(@as(usize, 1), ps.patternChannelCount());

    try ps.publish("chat/room1", "a", false);
    try ps.publish("chat/room2", "bb", false);
    try ps.publish("chatx", "nope", false);
    try ps.publish("other", "nope", false);
    exec.pump(&ps);

    try std.testing.expectEqual(@as(usize, 2), c.count.load(.acquire));
    try std.testing.expectEqual(@as(usize, 3), c.bytes.load(.acquire));

    ps.unsubscribe(s);
    try std.testing.expectEqual(@as(usize, 0), ps.patternChannelCount());
}

test "delivery order is publish order" {
    const a = std.testing.allocator;
    var exec = ManualExecutor{ .a = a };
    defer exec.deinit();
    var ps = PubSub.init(a, exec.scheduler());
    defer ps.deinit();

    const Ordered = struct {
        seen: std.ArrayList(u8) = .empty,
        alloc: Allocator,
        fn onMessage(sub: *PubSub.Subscription, msg: *PubSub.Message) PubSub.DeliveryResult {
            const self: *@This() = @ptrCast(@alignCast(sub.getUdata()));
            self.seen.appendSlice(self.alloc, msg.data) catch unreachable;
            return .ok;
        }
    };
    var o = Ordered{ .alloc = a };
    defer o.seen.deinit(a);
    const s = try ps.subscribe(.{ .channel = "seq", .on_message = Ordered.onMessage, .udata = &o });
    var i: u8 = 0;
    while (i < 10) : (i += 1) {
        try ps.publish("seq", &[1]u8{'0' + i}, false);
    }
    exec.pump(&ps);
    try std.testing.expectEqualStrings("0123456789", o.seen.items);
    ps.unsubscribe(s);
}

test "retry redelivers the same message first" {
    const a = std.testing.allocator;
    var exec = ManualExecutor{ .a = a };
    defer exec.deinit();
    var ps = PubSub.init(a, exec.scheduler());
    defer ps.deinit();

    const Flaky = struct {
        attempts: usize = 0,
        seen: std.ArrayList(u8) = .empty,
        alloc: Allocator,
        fn onMessage(sub: *PubSub.Subscription, msg: *PubSub.Message) PubSub.DeliveryResult {
            const self: *@This() = @ptrCast(@alignCast(sub.getUdata()));
            self.attempts += 1;
            if (self.attempts == 1) return .retry; // first delivery: "buffer full"
            self.seen.appendSlice(self.alloc, msg.data) catch unreachable;
            return .ok;
        }
    };
    var f = Flaky{ .alloc = a };
    defer f.seen.deinit(a);
    const s = try ps.subscribe(.{ .channel = "r", .on_message = Flaky.onMessage, .udata = &f });
    try ps.publish("r", "A", false);
    try ps.publish("r", "B", false);
    exec.pump(&ps);
    try std.testing.expectEqual(@as(usize, 3), f.attempts); // A(retry), A, B
    try std.testing.expectEqualStrings("AB", f.seen.items);
    ps.unsubscribe(s);
}

test "unsubscribe from within the callback does not deadlock" {
    const a = std.testing.allocator;
    var exec = ManualExecutor{ .a = a };
    defer exec.deinit();
    var ps = PubSub.init(a, exec.scheduler());
    defer ps.deinit();

    const SelfUnsub = struct {
        ps: *PubSub,
        count: usize = 0,
        fn onMessage(sub: *PubSub.Subscription, msg: *PubSub.Message) PubSub.DeliveryResult {
            _ = msg;
            const self: *@This() = @ptrCast(@alignCast(sub.getUdata()));
            self.count += 1;
            self.ps.unsubscribe(sub);
            return .ok;
        }
    };
    var ctx = SelfUnsub{ .ps = &ps };
    _ = try ps.subscribe(.{ .channel = "x", .on_message = SelfUnsub.onMessage, .udata = &ctx });
    try ps.publish("x", "1", false);
    try ps.publish("x", "2", false);
    exec.pump(&ps);
    try std.testing.expectEqual(@as(usize, 1), ctx.count);
    try std.testing.expectEqual(@as(usize, 0), ps.exactChannelCount());
}

test "message framed payload cache computes once" {
    const a = std.testing.allocator;
    var exec = ManualExecutor{ .a = a };
    defer exec.deinit();
    var ps = PubSub.init(a, exec.scheduler());
    defer ps.deinit();

    const Framing = struct {
        var compute_calls: usize = 0;
        fn frame(alloc: Allocator, data: []const u8) Allocator.Error![]const u8 {
            compute_calls += 1;
            return std.mem.concat(alloc, u8, &.{ "<", data, ">" });
        }
        fn onMessage(sub: *PubSub.Subscription, msg: *PubSub.Message) PubSub.DeliveryResult {
            _ = sub;
            const framed = msg.framedPayload(.text, frame) catch unreachable;
            std.testing.expectEqualStrings("<yo>", framed) catch unreachable;
            return .ok;
        }
    };
    Framing.compute_calls = 0;
    const s1 = try ps.subscribe(.{ .channel = "f", .on_message = Framing.onMessage });
    const s2 = try ps.subscribe(.{ .channel = "f", .on_message = Framing.onMessage });
    const s3 = try ps.subscribe(.{ .channel = "f", .on_message = Framing.onMessage });
    try ps.publish("f", "yo", false);
    exec.pump(&ps);
    try std.testing.expectEqual(@as(usize, 1), Framing.compute_calls);
    ps.unsubscribe(s1);
    ps.unsubscribe(s2);
    ps.unsubscribe(s3);
}

test "exact and pattern both deliver for one publish" {
    const a = std.testing.allocator;
    var exec = ManualExecutor{ .a = a };
    defer exec.deinit();
    var ps = PubSub.init(a, exec.scheduler());
    defer ps.deinit();

    var exact = Counter{};
    var pattern = Counter{};
    const s1 = try ps.subscribe(.{ .channel = "news/tech", .on_message = Counter.onMessage, .udata = &exact });
    const s2 = try ps.subscribe(.{ .channel = "news/*", .match = glob.match_fn, .on_message = Counter.onMessage, .udata = &pattern });
    try ps.publish("news/tech", "zig", false);
    exec.pump(&ps);
    try std.testing.expectEqual(@as(usize, 1), exact.count.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), pattern.count.load(.acquire));
    ps.unsubscribe(s1);
    ps.unsubscribe(s2);
}

// ---------------------------------------------------------------------------
// threaded stress
// ---------------------------------------------------------------------------

const stress_channels = [_][]const u8{ "alpha", "beta", "gamma", "delta" };
const stress_publishes_per_thread = 500;
const stress_publisher_count = 4;

test "stress: concurrent publishers, subscribers and unsubscribers" {
    const a = std.testing.allocator;
    var exec = ThreadedExecutor{ .a = a };
    var ps = PubSub.init(a, exec.scheduler());
    exec.ps = &ps;
    try exec.start(4);

    const channels = stress_channels;
    const publisher_count = stress_publisher_count;

    // long-lived subscribers, one per channel + one glob over everything
    var counters: [channels.len + 1]Counter = @splat(.{});
    var subs: [channels.len + 1]*PubSub.Subscription = undefined;
    for (channels, 0..) |ch, i| {
        subs[i] = try ps.subscribe(.{ .channel = ch, .on_message = Counter.onMessage, .on_unsubscribe = Counter.onUnsubscribe, .udata = &counters[i] });
    }
    subs[channels.len] = try ps.subscribe(.{ .channel = "*", .match = glob.match_fn, .on_message = Counter.onMessage, .on_unsubscribe = Counter.onUnsubscribe, .udata = &counters[channels.len] });

    const Publisher = struct {
        fn run(ps_: *PubSub, seed: u64) void {
            var prng = std.Random.DefaultPrng.init(seed);
            const rnd = prng.random();
            var i: usize = 0;
            while (i < stress_publishes_per_thread) : (i += 1) {
                const ch = stress_channels[rnd.uintLessThan(usize, stress_channels.len)];
                ps_.publish(ch, "payload", false) catch unreachable;
            }
        }
    };
    const Churner = struct {
        // subscribe/unsubscribe churn on a hot channel while publishing runs
        fn run(ps_: *PubSub) void {
            var c = Counter{};
            var i: usize = 0;
            while (i < 200) : (i += 1) {
                const s = ps_.subscribe(.{ .channel = "alpha", .on_message = Counter.onMessage, .udata = &c }) catch unreachable;
                std.Thread.yield() catch {};
                ps_.unsubscribe(s);
            }
        }
    };

    var threads: [publisher_count + 2]std.Thread = undefined;
    for (0..publisher_count) |i| {
        threads[i] = try std.Thread.spawn(.{}, Publisher.run, .{ &ps, @as(u64, i) + 1 });
    }
    threads[publisher_count] = try std.Thread.spawn(.{}, Churner.run, .{&ps});
    threads[publisher_count + 1] = try std.Thread.spawn(.{}, Churner.run, .{&ps});
    for (threads) |t| t.join();

    exec.join();

    // every publish must have reached the exact subscriber of its channel
    // and the glob subscriber exactly once
    var exact_total: usize = 0;
    for (counters[0..channels.len]) |*c| exact_total += c.count.load(.acquire);
    const total = publisher_count * stress_publishes_per_thread;
    try std.testing.expectEqual(@as(usize, total), exact_total);
    try std.testing.expectEqual(@as(usize, total), counters[channels.len].count.load(.acquire));

    for (subs) |s| ps.unsubscribe(s);
    try std.testing.expectEqual(@as(usize, 0), ps.exactChannelCount());
    try std.testing.expectEqual(@as(usize, 0), ps.patternChannelCount());
    ps.deinit();
}
