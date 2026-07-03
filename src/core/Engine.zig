//! The native engine: N event-loop threads (connections pinned per loop),
//! shared TCP listeners (EPOLLEXCLUSIVE on linux; loop-0 accept +
//! round-robin handoff on kqueue), SIGINT/SIGTERM -> stop, graceful drain
//! with an 8s grace period (fio parity), and the in-process pub/sub bound
//! to the loop injectors.
//!
//! Replaces fio_start/fio_stop's process model: single process only — fio's
//! fork()-based `workers` clustering is deliberately dropped (see
//! doc/native-backend.md); `workers > 1` logs a one-time warning upstream.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const os = @import("os.zig");
const sync = @import("sync.zig");
const Loop = @import("Loop.zig");
const Conn = @import("Conn.zig");
const PubSub = @import("PubSub.zig");

const Engine = @This();

pub const OnOpenFn = *const fn (*Loop, os.fd_t, ?*anyopaque) void;

const ListenerSpec = struct {
    fd: os.fd_t,
    on_open: OnOpenFn,
    ctx: ?*anyopaque,
};

const AcceptCtx = struct {
    engine: *Engine,
    spec: ListenerSpec,
};

allocator: Allocator,
loops: []Loop,
threads: []std.Thread = &.{},
listeners: std.ArrayList(ListenerSpec) = .empty,
accept_ctxs: std.ArrayList(*AcceptCtx) = .empty,
pubsub: PubSub,
running: std.atomic.Value(bool) = .init(false),
next_loop: std.atomic.Value(usize) = .init(0),
grace_seconds: u64 = 8,

/// the signal handler needs a global target (fio has the same)
var signal_target: ?*Engine = null;
/// which loop the current thread is running (for kqueue handoffs)
threadlocal var current_loop_tls: ?*Loop = null;

pub fn init(allocator: Allocator, thread_count: usize) !*Engine {
    const n = @max(thread_count, 1);
    const self = try allocator.create(Engine);
    errdefer allocator.destroy(self);
    const loops = try allocator.alloc(Loop, n);
    errdefer allocator.free(loops);
    var initialized: usize = 0;
    errdefer for (loops[0..initialized]) |*l| l.deinit();
    for (loops, 0..) |*l, i| {
        l.* = try Loop.init(allocator);
        l.index = i;
        initialized += 1;
    }
    self.* = .{
        .allocator = allocator,
        .loops = loops,
        .pubsub = undefined,
    };
    self.pubsub = PubSub.init(allocator, .{ .ctx = self, .schedule = pubsubSchedule });
    return self;
}

pub fn deinit(self: *Engine) void {
    for (self.listeners.items) |l| os.close(l.fd);
    self.listeners.deinit(self.allocator);
    for (self.loops) |*l| l.deinit();
    self.allocator.free(self.loops);
    for (self.accept_ctxs.items) |c| self.allocator.destroy(c);
    self.accept_ctxs.deinit(self.allocator);
    self.pubsub.deinit();
    if (self.threads.len > 0) self.allocator.free(self.threads);
    if (signal_target == self) signal_target = null;
    const allocator = self.allocator;
    allocator.destroy(self);
}

// ---------------------------------------------------------------------------
// listeners
// ---------------------------------------------------------------------------

pub const ListenError = error{ ListenError, OutOfMemory };

/// binds a nonblocking listener socket without adopting it (for callers
/// that need bind errors before the engine exists — http_listen parity)
pub fn bindTcp(interface: ?[]const u8, port: u16) ListenError!os.fd_t {
    var addr4: u32 = 0;
    if (interface) |ifc| {
        if (ifc.len != 0 and !std.mem.eql(u8, ifc, "0.0.0.0")) {
            addr4 = os.parseIp4(ifc) orelse return error.ListenError;
        }
    }
    return os.tcpListen(addr4, port, 1024, false) catch error.ListenError;
}

/// binds a TCP listener; `interface` null/empty or "0.0.0.0" binds ANY.
/// on_open(loop, fd, ctx) runs on the loop that owns the new connection.
/// Must be called before start().
pub fn listenTcp(self: *Engine, interface: ?[]const u8, port: u16, on_open: OnOpenFn, ctx: ?*anyopaque) ListenError!os.fd_t {
    const fd = try bindTcp(interface, port);
    errdefer os.close(fd);
    try self.adoptListener(fd, on_open, ctx);
    return fd;
}

/// registers an already-bound listener fd (takes ownership)
pub fn adoptListener(self: *Engine, fd: os.fd_t, on_open: OnOpenFn, ctx: ?*anyopaque) ListenError!void {
    const spec = ListenerSpec{ .fd = fd, .on_open = on_open, .ctx = ctx };
    try self.listeners.append(self.allocator, spec);

    const actx = try self.allocator.create(AcceptCtx);
    errdefer self.allocator.destroy(actx);
    actx.* = .{ .engine = self, .spec = spec };
    try self.accept_ctxs.append(self.allocator, actx);

    if (builtin.os.tag == .linux) {
        // every loop polls the same fd; EPOLLEXCLUSIVE picks one waiter
        for (self.loops) |*l| {
            l.addListener(fd, engineAccept, actx) catch return error.ListenError;
        }
    } else {
        // kqueue: loop 0 accepts, connections round-robin via the injector
        self.loops[0].addListener(fd, engineAccept, actx) catch return error.ListenError;
    }
}

fn engineAccept(loop: *Loop, listener_fd: os.fd_t, ctx: ?*anyopaque) void {
    const actx: *AcceptCtx = @ptrCast(@alignCast(ctx));
    const engine = actx.engine;
    while (os.accept(listener_fd) catch null) |fd| {
        os.tuneAccepted(fd);
        if (builtin.os.tag == .linux) {
            // the loop that won the accept keeps the connection
            actx.spec.on_open(loop, fd, actx.spec.ctx);
        } else {
            // round-robin handoff
            const idx = engine.next_loop.fetchAdd(1, .monotonic) % engine.loops.len;
            const target = &engine.loops[idx];
            if (target == loop) {
                actx.spec.on_open(loop, fd, actx.spec.ctx);
            } else {
                const Handoff = struct {
                    fn run(ctx1: ?*anyopaque, ctx2: ?*anyopaque) void {
                        const a: *AcceptCtx = @ptrCast(@alignCast(ctx1));
                        const passed_fd: os.fd_t = @intCast(@intFromPtr(ctx2));
                        a.spec.on_open(current_loop_tls.?, passed_fd, a.spec.ctx);
                    }
                };
                target.inject(.{ .plain = .{
                    .run = Handoff.run,
                    .ctx1 = actx,
                    .ctx2 = @ptrFromInt(@as(usize, @intCast(fd))),
                } }) catch {
                    os.close(fd);
                };
            }
        }
    }
}

// ---------------------------------------------------------------------------
// lifecycle
// ---------------------------------------------------------------------------

/// runs the engine: loop 0 on the calling thread (start() blocks until
/// stop(), like fio_start), the rest on spawned threads. Installs
/// SIGINT/SIGTERM handlers that trigger stop().
pub fn start(self: *Engine) void {
    if (self.running.swap(true, .acq_rel)) return;
    self.installSignalHandlers();

    self.threads = self.allocator.alloc(std.Thread, self.loops.len - 1) catch &.{};
    var spawned: usize = 0;
    for (self.loops[1..]) |*l| {
        if (spawned < self.threads.len) {
            self.threads[spawned] = std.Thread.spawn(.{}, loopMain, .{l}) catch break;
            spawned += 1;
        }
    }
    loopMain(&self.loops[0]);

    for (self.threads[0..spawned]) |t| t.join();
    if (self.threads.len > 0) {
        self.allocator.free(self.threads);
        self.threads = &.{};
    }

    // graceful drain: close every connection (flushing pending writes) and
    // pump the loops for up to grace_seconds
    self.drainAll();
    self.running.store(false, .release);
}

fn loopMain(loop: *Loop) void {
    current_loop_tls = loop;
    loop.run();
    current_loop_tls = null;
}

/// signal-safe engine stop (callable from any thread)
pub fn stop(self: *Engine) void {
    for (self.loops) |*l| l.stop();
}

fn drainAll(self: *Engine) void {
    // stop accepting
    for (self.listeners.items) |l| {
        for (self.loops) |*loop| loop.poller.remove(l.fd);
    }
    const deadline = os.nowSeconds() + self.grace_seconds;
    for (self.loops) |*loop| {
        current_loop_tls = loop;
        loop.drainUntil(deadline);
        current_loop_tls = null;
    }
}

fn installSignalHandlers(self: *Engine) void {
    signal_target = self;
    const SigParam = @typeInfo(@typeInfo(std.posix.Sigaction.handler_fn).pointer.child).@"fn".param_types[0].?;
    const Handler = struct {
        fn onSignal(_: SigParam) callconv(.c) void {
            if (signal_target) |e| e.stop();
        }
    };
    var action = std.posix.Sigaction{
        .handler = .{ .handler = Handler.onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &action, null);
    std.posix.sigaction(std.posix.SIG.TERM, &action, null);
}

// ---------------------------------------------------------------------------
// pub/sub binding
// ---------------------------------------------------------------------------

/// PubSub deliveries hop onto engine loops via the injectors: drains are
/// round-robined; per-subscription order/serialization is guaranteed by
/// PubSub itself. (The websocket layer targets the owning loop by keeping
/// the loop pointer in its subscriber context.)
fn pubsubSchedule(ctx: ?*anyopaque, sub: *PubSub.Subscription) void {
    const self: *Engine = @ptrCast(@alignCast(ctx));
    const Drain = struct {
        fn run(ctx1: ?*anyopaque, ctx2: ?*anyopaque) void {
            const engine: *Engine = @ptrCast(@alignCast(ctx1));
            const s: *PubSub.Subscription = @ptrCast(@alignCast(ctx2));
            engine.pubsub.drain(s);
        }
    };
    // websocket subscriptions pin an affinity loop so deliveries write on the
    // connection's owning thread; everything else round-robins across loops
    const target: *Loop = if (sub.getAffinity()) |aff|
        @ptrCast(@alignCast(aff))
    else
        &self.loops[self.next_loop.fetchAdd(1, .monotonic) % self.loops.len];
    target.inject(.{ .plain = .{ .run = Drain.run, .ctx1 = self, .ctx2 = sub } }) catch {
        // loop gone or OOM: drain inline as a last resort
        self.pubsub.drain(sub);
    };
}
