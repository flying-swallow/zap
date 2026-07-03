//! Native in-process pub/sub core for the zap native backend.
//!
//! Loop-agnostic port of facil.io's postoffice (fio.c): exact-name channels
//! and pattern channels holding refcounted subscriptions, refcounted
//! messages with owned channel/data copies, and channel lifecycle callbacks
//! on first-subscribe / last-unsubscribe. Delivery is handed to an injected
//! `Scheduler` (bound to the event loops later) — the core guarantees:
//!
//! - per-subscription serialization: `on_message` never runs concurrently
//!   for the same subscription (fio serializes via trylock + re-defer)
//! - per-subscription ORDER: messages are delivered in publish order
//!   (stronger than fio, whose trylock retry can reorder)
//! - `unsubscribe` blocks until an in-flight `on_message` returns, then the
//!   callback never fires again (fio locks `s->lock` the same way)
//! - a delivery may return `.retry` to have the message redelivered later
//!   without losing order (fio's `fio_message_defer`)
//!
//! The WS broadcast optimization (fio's `websocket_optimize4broadcasts` /
//! message metadata) is ported as a lazy per-message cache: the first
//! websocket delivery pre-frames the payload once via
//! `Message.framedPayload` and every other socket reuses it.
const std = @import("std");
const Allocator = std.mem.Allocator;
pub const glob = @import("glob.zig");
pub const sync = @import("sync.zig");

const PubSub = @This();

const shard_count = 16;

/// Injected delivery executor. `schedule` is called whenever `sub` has
/// messages queued and no drain is in flight; the executor must eventually
/// call `PubSub.drain(sub)` exactly once per schedule call, on any thread.
/// The subscription stays referenced until its drain runs.
///
/// CONSTRAINTS: `schedule` may be called while internal PubSub locks are
/// held — it must be non-blocking (e.g. push to a task queue + wake) and
/// must NOT call `drain` or any other PubSub API synchronously.
pub const Scheduler = struct {
    ctx: ?*anyopaque = null,
    schedule: *const fn (ctx: ?*anyopaque, sub: *Subscription) void,
};

pub const DeliveryResult = enum {
    /// message consumed
    ok,
    /// redeliver this message later (e.g. socket buffer full); order is
    /// preserved — the message stays at the head of the queue
    retry,
};

pub const OnMessage = *const fn (sub: *Subscription, msg: *Message) DeliveryResult;
pub const OnUnsubscribe = *const fn (udata: ?*anyopaque) void;

pub const SubscribeArgs = struct {
    channel: []const u8,
    /// non-null makes this a pattern subscription; the fn is called as
    /// match(pattern, channel_name) — same shape as facil.io's fio_match_fn
    match: glob.MatchFn = null,
    on_message: OnMessage,
    on_unsubscribe: ?OnUnsubscribe = null,
    udata: ?*anyopaque = null,
    /// opaque delivery-affinity hint passed to the Scheduler unchanged. The
    /// engine interprets it as the target event loop so a subscription's
    /// deliveries run on the connection's owning loop (websocket writes must
    /// happen there). null = the scheduler's default routing.
    affinity: ?*anyopaque = null,
};

// ---------------------------------------------------------------------------
// Message
// ---------------------------------------------------------------------------

pub const Message = struct {
    refs: std.atomic.Value(u32),
    allocator: Allocator,
    channel: []const u8,
    data: []const u8,
    is_json: bool,
    /// lazy per-message payload cache (pre-framed websocket text/binary);
    /// computed at most once, shared by every delivery of this message
    framed: [2]?[]const u8 = .{ null, null },
    framed_mutex: sync.Lock = .{},

    pub const FramedSlot = enum(u1) { text = 0, binary = 1 };

    fn create(a: Allocator, channel: []const u8, data: []const u8, is_json: bool) !*Message {
        const m = try a.create(Message);
        errdefer a.destroy(m);
        const ch = try a.dupe(u8, channel);
        errdefer a.free(ch);
        const d = try a.dupe(u8, data);
        m.* = .{
            .refs = .init(1),
            .allocator = a,
            .channel = ch,
            .data = d,
            .is_json = is_json,
        };
        return m;
    }

    pub fn dup(m: *Message) *Message {
        _ = m.refs.fetchAdd(1, .monotonic);
        return m;
    }

    pub fn release(m: *Message) void {
        if (m.refs.fetchSub(1, .acq_rel) != 1) return;
        for (m.framed) |f| {
            if (f) |slice| m.allocator.free(slice);
        }
        m.allocator.free(m.channel);
        m.allocator.free(m.data);
        m.allocator.destroy(m);
    }

    /// Returns the cached framed payload for `slot`, computing it via
    /// `frame(allocator, data)` on first use (thread-safe).
    pub fn framedPayload(
        m: *Message,
        slot: FramedSlot,
        frame: *const fn (Allocator, []const u8) Allocator.Error![]const u8,
    ) ![]const u8 {
        const i = @intFromEnum(slot);
        m.framed_mutex.lock();
        defer m.framed_mutex.unlock();
        if (m.framed[i]) |f| return f;
        const f = try frame(m.allocator, m.data);
        m.framed[i] = f;
        return f;
    }
};

// ---------------------------------------------------------------------------
// Subscription
// ---------------------------------------------------------------------------

pub const Subscription = struct {
    pubsub: *PubSub,
    channel: *Channel,
    on_message: ?OnMessage,
    on_unsubscribe: ?OnUnsubscribe,
    udata: ?*anyopaque,
    /// opaque delivery-affinity hint (see SubscribeArgs.affinity)
    affinity: ?*anyopaque = null,
    refs: std.atomic.Value(u32),
    unsubscribed: std.atomic.Value(bool) = .init(false),

    /// guards queue + scheduled
    queue_mutex: sync.Lock = .{},
    queue: Fifo = .{},
    /// true while a drain is scheduled or running
    scheduled: bool = false,

    /// held for the duration of every on_message call; unsubscribe takes it
    /// to guarantee the callback is not in flight when it returns
    cb_mutex: sync.Lock = .{},
    /// thread currently running on_message (0 = none); lets a callback
    /// unsubscribe itself without deadlocking on cb_mutex
    delivering_thread: std.atomic.Value(u64) = .init(0),

    /// membership in channel.subscriptions (guarded by channel.lock)
    node: List.Node = .{},

    const Fifo = std.DoublyLinkedList;
    const List = std.DoublyLinkedList;

    const QueueItem = struct {
        msg: *Message,
        node: Fifo.Node = .{},
    };

    fn dupRef(s: *Subscription) *Subscription {
        _ = s.refs.fetchAdd(1, .monotonic);
        return s;
    }

    fn releaseRef(s: *Subscription) void {
        if (s.refs.fetchSub(1, .acq_rel) != 1) return;
        const a = s.pubsub.allocator;
        // drop any undelivered messages
        while (s.queue.popFirst()) |n| {
            const item: *QueueItem = @fieldParentPtr("node", n);
            item.msg.release();
            a.destroy(item);
        }
        if (s.on_unsubscribe) |cb| cb(s.udata);
        s.pubsub.channelRelease(s.channel);
        a.destroy(s);
    }

    pub fn getUdata(s: *Subscription) ?*anyopaque {
        return s.udata;
    }

    pub fn getAffinity(s: *Subscription) ?*anyopaque {
        return s.affinity;
    }

    pub fn channelName(s: *Subscription) []const u8 {
        return s.channel.name;
    }
};

// ---------------------------------------------------------------------------
// Channel
// ---------------------------------------------------------------------------

const Channel = struct {
    name: []const u8, // owned
    match: glob.MatchFn, // non-null for pattern channels
    refs: std.atomic.Value(u32),
    lock: sync.Lock = .{},
    subscriptions: Subscription.List = .{},

    fn subFromNode(n: *Subscription.List.Node) *Subscription {
        return @fieldParentPtr("node", n);
    }
};

// ---------------------------------------------------------------------------
// PubSub state
// ---------------------------------------------------------------------------

const Shard = struct {
    lock: sync.Lock = .{},
    channels: std.StringHashMapUnmanaged(*Channel) = .empty,
};

allocator: Allocator,
scheduler: Scheduler,
shards: [shard_count]Shard = @splat(.{}),
patterns_lock: sync.Lock = .{},
patterns: std.ArrayList(*Channel) = .empty,

pub fn init(allocator: Allocator, scheduler: Scheduler) PubSub {
    return .{ .allocator = allocator, .scheduler = scheduler };
}

/// Frees all channel bookkeeping. All subscriptions must be unsubscribed
/// and all scheduled drains completed before calling this.
pub fn deinit(self: *PubSub) void {
    for (&self.shards) |*shard| {
        var it = shard.channels.valueIterator();
        while (it.next()) |ch| self.channelRelease(ch.*);
        shard.channels.deinit(self.allocator);
    }
    for (self.patterns.items) |ch| self.channelRelease(ch);
    self.patterns.deinit(self.allocator);
    self.* = undefined;
}

fn shardOf(self: *PubSub, name: []const u8) *Shard {
    const h = std.hash.Wyhash.hash(0, name);
    return &self.shards[h % shard_count];
}

fn channelRelease(self: *PubSub, ch: *Channel) void {
    if (ch.refs.fetchSub(1, .acq_rel) != 1) return;
    self.allocator.free(ch.name);
    self.allocator.destroy(ch);
}

// ---------------------------------------------------------------------------
// subscribe / unsubscribe
// ---------------------------------------------------------------------------

pub fn subscribe(self: *PubSub, args: SubscribeArgs) !*Subscription {
    const a = self.allocator;
    const s = try a.create(Subscription);
    errdefer a.destroy(s);
    s.* = .{
        .pubsub = self,
        .channel = undefined,
        .on_message = args.on_message,
        .on_unsubscribe = args.on_unsubscribe,
        .udata = args.udata,
        .affinity = args.affinity,
        .refs = .init(1),
    };

    const ch = if (args.match == null)
        try self.exactChannelDup(args.channel)
    else
        try self.patternChannelDup(args.channel, args.match);
    s.channel = ch;

    ch.lock.lock();
    ch.subscriptions.append(&s.node);
    ch.lock.unlock();
    return s;
}

/// Consumes the caller's reference — `s` is invalid after this returns
/// (same contract as fio_unsubscribe). Blocks until an in-flight on_message
/// (if any) returns; the callback never fires afterwards. on_unsubscribe
/// fires once the last reference (including in-flight drains) is dropped.
pub fn unsubscribe(self: *PubSub, s: *Subscription) void {
    if (s.unsubscribed.swap(true, .acq_rel)) return;

    // wait for an in-flight callback, then disable it (fio: s->lock);
    // when called from within this sub's own on_message, cb_mutex is
    // already held by us — skip it to avoid self-deadlock
    const self_call = s.delivering_thread.load(.acquire) == currentThreadId();
    if (!self_call) s.cb_mutex.lock();
    s.on_message = null;
    if (!self_call) s.cb_mutex.unlock();

    const ch = s.channel;
    ch.lock.lock();
    ch.subscriptions.remove(&s.node);
    const now_empty = ch.subscriptions.first == null;
    ch.lock.unlock();

    if (now_empty) {
        if (ch.match == null) self.removeExactIfEmpty(ch) else self.removePatternIfEmpty(ch);
    }
    s.releaseRef();
}

fn exactChannelDup(self: *PubSub, name: []const u8) !*Channel {
    const shard = self.shardOf(name);
    shard.lock.lock();
    defer shard.lock.unlock();
    const gop = try shard.channels.getOrPut(self.allocator, name);
    if (gop.found_existing) {
        const ch = gop.value_ptr.*;
        _ = ch.refs.fetchAdd(1, .monotonic);
        return ch;
    }
    errdefer shard.channels.removeByPtr(gop.key_ptr);
    const ch = try self.createChannel(name, null);
    gop.key_ptr.* = ch.name; // key aliases the channel-owned copy
    gop.value_ptr.* = ch;
    _ = ch.refs.fetchAdd(1, .monotonic); // +1 for the map, +1 for the sub
    return ch;
}

fn patternChannelDup(self: *PubSub, name: []const u8, match: glob.MatchFn) !*Channel {
    self.patterns_lock.lock();
    defer self.patterns_lock.unlock();
    for (self.patterns.items) |ch| {
        if (ch.match == match and std.mem.eql(u8, ch.name, name)) {
            _ = ch.refs.fetchAdd(1, .monotonic);
            return ch;
        }
    }
    const ch = try self.createChannel(name, match);
    errdefer self.channelRelease(ch);
    try self.patterns.append(self.allocator, ch);
    _ = ch.refs.fetchAdd(1, .monotonic);
    return ch;
}

fn createChannel(self: *PubSub, name: []const u8, match: glob.MatchFn) !*Channel {
    const ch = try self.allocator.create(Channel);
    errdefer self.allocator.destroy(ch);
    const owned = try self.allocator.dupe(u8, name);
    ch.* = .{ .name = owned, .match = match, .refs = .init(1) };
    return ch;
}

fn removeExactIfEmpty(self: *PubSub, ch: *Channel) void {
    const shard = self.shardOf(ch.name);
    shard.lock.lock();
    // re-test under both locks (a concurrent subscribe may have joined)
    ch.lock.lock();
    const still_empty = ch.subscriptions.first == null;
    ch.lock.unlock();
    if (still_empty) {
        if (shard.channels.fetchRemove(ch.name)) |kv| {
            shard.lock.unlock();
            self.channelRelease(kv.value);
            return;
        }
    }
    shard.lock.unlock();
}

fn removePatternIfEmpty(self: *PubSub, ch: *Channel) void {
    self.patterns_lock.lock();
    ch.lock.lock();
    const still_empty = ch.subscriptions.first == null;
    ch.lock.unlock();
    if (still_empty) {
        for (self.patterns.items, 0..) |p, i| {
            if (p == ch) {
                _ = self.patterns.swapRemove(i);
                self.patterns_lock.unlock();
                self.channelRelease(ch);
                return;
            }
        }
    }
    self.patterns_lock.unlock();
}

// ---------------------------------------------------------------------------
// publish / delivery
// ---------------------------------------------------------------------------

pub fn publish(self: *PubSub, channel: []const u8, data: []const u8, is_json: bool) !void {
    const msg = try Message.create(self.allocator, channel, data, is_json);
    defer msg.release();

    // exact-name channel
    {
        const shard = self.shardOf(channel);
        shard.lock.lock();
        const ch = shard.channels.get(channel);
        if (ch) |c| _ = c.refs.fetchAdd(1, .monotonic);
        shard.lock.unlock();
        if (ch) |c| {
            defer self.channelRelease(c);
            try self.publishToChannel(c, msg);
        }
    }

    // pattern channels
    self.patterns_lock.lock();
    defer self.patterns_lock.unlock();
    for (self.patterns.items) |ch| {
        const matched = ch.match.?(
            .{ .len = ch.name.len, .data = @constCast(ch.name.ptr) },
            .{ .len = channel.len, .data = @constCast(channel.ptr) },
        ) != 0;
        if (matched) try self.publishToChannel(ch, msg);
    }
}

fn publishToChannel(self: *PubSub, ch: *Channel, msg: *Message) !void {
    ch.lock.lock();
    defer ch.lock.unlock();
    var node = ch.subscriptions.first;
    while (node) |n| : (node = n.next) {
        const s = Channel.subFromNode(n);
        if (s.unsubscribed.load(.acquire)) continue;
        const item = try self.allocator.create(Subscription.QueueItem);
        item.* = .{ .msg = msg.dup() };
        s.queue_mutex.lock();
        s.queue.append(&item.node);
        const need_schedule = !s.scheduled;
        if (need_schedule) s.scheduled = true;
        s.queue_mutex.unlock();
        // schedule is non-blocking by contract; see Scheduler docs
        if (need_schedule) self.scheduler.schedule(self.scheduler.ctx, s.dupRef());
    }
}

/// Runs queued deliveries for `sub`. Called by the scheduler's executor,
/// exactly once per `schedule` callback. Consumes the reference that
/// `schedule` was given.
pub fn drain(self: *PubSub, sub: *Subscription) void {
    const a = self.allocator;
    while (true) {
        sub.queue_mutex.lock();
        const first = sub.queue.first;
        if (first == null) {
            sub.scheduled = false;
            sub.queue_mutex.unlock();
            break;
        }
        const item: *Subscription.QueueItem = @fieldParentPtr("node", first.?);
        sub.queue_mutex.unlock();

        // deliver outside the queue lock; cb_mutex serializes vs unsubscribe
        sub.cb_mutex.lock();
        sub.delivering_thread.store(currentThreadId(), .release);
        const cb = sub.on_message;
        const result: DeliveryResult = if (cb) |f| f(sub, item.msg) else .ok;
        sub.delivering_thread.store(0, .release);
        sub.cb_mutex.unlock();

        if (result == .retry and !sub.unsubscribed.load(.acquire)) {
            // leave the message at the head; hand the drain back to the
            // executor so it can retry later without spinning
            self.scheduler.schedule(self.scheduler.ctx, sub);
            return;
        }

        sub.queue_mutex.lock();
        sub.queue.remove(&item.node);
        sub.queue_mutex.unlock();
        item.msg.release();
        a.destroy(item);
    }
    sub.releaseRef();
}

fn currentThreadId() u64 {
    return @intCast(std.Thread.getCurrentId());
}

test {
    // collect inline tests of the submodules (glob, sync)
    _ = glob;
    _ = sync;
}

/// Number of exact-name channels currently alive (for tests/stats).
pub fn exactChannelCount(self: *PubSub) usize {
    var n: usize = 0;
    for (&self.shards) |*shard| {
        shard.lock.lock();
        n += shard.channels.count();
        shard.lock.unlock();
    }
    return n;
}

/// Number of pattern channels currently alive (for tests/stats).
pub fn patternChannelCount(self: *PubSub) usize {
    self.patterns_lock.lock();
    defer self.patterns_lock.unlock();
    return self.patterns.items.len;
}
