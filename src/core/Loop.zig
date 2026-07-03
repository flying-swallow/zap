//! A single event-loop thread for the native engine: poller + connection
//! table + MPSC task injector + 1Hz timeout sweep. Connections are pinned
//! to one loop; cross-thread operations go through `inject`/`injectConnTask`
//! (generation-checked handles, never raw pointers) — matching the design
//! that replaces fio's uuid + deferred-task model.
const std = @import("std");
const Allocator = std.mem.Allocator;
const os = @import("os.zig");
const sync = @import("sync.zig");
const Poller = @import("Poller.zig");
const ConnTable = @import("ConnTable.zig");
const Conn = @import("Conn.zig");

const Loop = @This();

pub const Handle = ConnTable.Handle;
const listener_gen: u32 = std.math.maxInt(u32);

pub const Task = union(enum) {
    plain: struct {
        run: *const fn (?*anyopaque, ?*anyopaque) void,
        ctx1: ?*anyopaque = null,
        ctx2: ?*anyopaque = null,
    },
    conn: struct {
        handle: Handle,
        run: *const fn (*Conn, ?*anyopaque) void,
        /// runs instead when the handle is stale (connection gone)
        fallback: ?*const fn (?*anyopaque) void = null,
        ctx: ?*anyopaque = null,
    },
};

pub const AcceptFn = *const fn (*Loop, os.fd_t, ?*anyopaque) void;

const ListenerEntry = struct {
    fd: os.fd_t,
    on_accept: AcceptFn,
    ctx: ?*anyopaque,
};

allocator: Allocator,
poller: Poller,
table: ConnTable,
listeners: std.ArrayList(ListenerEntry) = .empty,

inject_lock: sync.Lock = .{},
injected: std.ArrayList(Task) = .empty,
inject_swap: std.ArrayList(Task) = .empty,

reap_list: std.DoublyLinkedList = .{},

running: std.atomic.Value(bool) = .init(false),
now_sec: u64 = 0,
last_sweep: u64 = 0,

/// loop index within the engine (0-based); used by listener round-robin
index: usize = 0,

pub fn init(allocator: Allocator) !Loop {
    return .{
        .allocator = allocator,
        .poller = try Poller.init(),
        .table = ConnTable.init(allocator),
        .now_sec = os.nowSeconds(),
    };
}

pub fn deinit(self: *Loop) void {
    // reap anything still alive
    self.table.iterate(self, struct {
        fn f(loop: *Loop, h: Handle, ptr: *anyopaque) void {
            _ = h;
            const conn: *Conn = @ptrCast(@alignCast(ptr));
            conn.closed = true;
            loop.enqueueReap(conn);
        }
    }.f);
    self.processReapList();
    self.listeners.deinit(self.allocator);
    self.injected.deinit(self.allocator);
    self.inject_swap.deinit(self.allocator);
    self.table.deinit();
    self.poller.deinit();
    self.* = undefined;
}

// ---------------------------------------------------------------------------
// attach / close (loop thread only)
// ---------------------------------------------------------------------------

/// takes ownership of a connected nonblocking fd
pub fn attach(self: *Loop, fd: os.fd_t, protocol: *const Conn.Protocol, udata: ?*anyopaque, timeout_sec: u8) !*Conn {
    const conn = try self.allocator.create(Conn);
    errdefer self.allocator.destroy(conn);
    conn.* = .{
        .loop_allocator = self.allocator,
        .loop = self,
        .fd = fd,
        .handle = undefined,
        .protocol = protocol,
        .udata = udata,
        .timeout_sec = timeout_sec,
        .last_active = self.now_sec,
    };
    const handle = try self.table.insert(@intCast(fd), conn);
    errdefer self.table.remove(handle);
    conn.handle = handle;
    try self.poller.add(fd, handle.tag());
    return conn;
}

/// swaps the protocol on a live connection (websocket upgrade); the old
/// protocol's on_close is NOT fired (fio_attach parity is handled by the
/// http layer explicitly)
pub fn switchProtocol(self: *Loop, conn: *Conn, protocol: *const Conn.Protocol, udata: ?*anyopaque, timeout_sec: u8) void {
    conn.protocol = protocol;
    conn.udata = udata;
    conn.timeout_sec = timeout_sec;
    conn.last_active = self.now_sec;
}

pub fn resolve(self: *Loop, h: Handle) ?*Conn {
    const ptr = self.table.get(h) orelse return null;
    return @ptrCast(@alignCast(ptr));
}

pub fn enqueueReap(self: *Loop, conn: *Conn) void {
    // idempotent: reap_node is only linked once (closed flips once)
    if (conn.reap_linked) return;
    conn.reap_linked = true;
    self.reap_list.append(&conn.reap_node);
}

fn processReapList(self: *Loop) void {
    while (self.reap_list.popFirst()) |node| {
        const conn: *Conn = @fieldParentPtr("reap_node", node);
        self.table.remove(conn.handle);
        self.poller.remove(conn.fd);
        conn.deinitAndFree();
    }
}

// ---------------------------------------------------------------------------
// listeners
// ---------------------------------------------------------------------------

pub fn addListener(self: *Loop, fd: os.fd_t, on_accept: AcceptFn, ctx: ?*anyopaque) !void {
    try self.listeners.append(self.allocator, .{ .fd = fd, .on_accept = on_accept, .ctx = ctx });
    const tag = (Handle{ .fd = @intCast(fd), .gen = listener_gen }).tag();
    try self.poller.addListener(fd, tag);
}

// ---------------------------------------------------------------------------
// cross-thread injection
// ---------------------------------------------------------------------------

/// queue a task from any thread; wakes the loop
pub fn inject(self: *Loop, task: Task) !void {
    self.inject_lock.lock();
    const res = self.injected.append(self.allocator, task);
    self.inject_lock.unlock();
    try res;
    self.poller.wake();
}

/// run `run(conn, ctx)` on the owning loop; `fallback(ctx)` if the handle
/// went stale (fio_defer_io_task parity)
pub fn injectConnTask(
    self: *Loop,
    handle: Handle,
    task_fn: *const fn (*Conn, ?*anyopaque) void,
    fallback: ?*const fn (?*anyopaque) void,
    ctx: ?*anyopaque,
) !void {
    try self.inject(.{ .conn = .{ .handle = handle, .run = task_fn, .fallback = fallback, .ctx = ctx } });
}

fn drainInjected(self: *Loop) void {
    // swap the queues under the lock, run outside it
    self.inject_lock.lock();
    std.mem.swap(std.ArrayList(Task), &self.injected, &self.inject_swap);
    self.inject_lock.unlock();
    for (self.inject_swap.items) |task| {
        switch (task) {
            .plain => |p| p.run(p.ctx1, p.ctx2),
            .conn => |ct| {
                if (self.resolve(ct.handle)) |conn| {
                    if (!conn.closed) {
                        ct.run(conn, ct.ctx);
                        if (conn.closed) self.enqueueReap(conn);
                        continue;
                    }
                }
                if (ct.fallback) |fb| fb(ct.ctx);
            },
        }
    }
    self.inject_swap.clearRetainingCapacity();
}

// ---------------------------------------------------------------------------
// the loop
// ---------------------------------------------------------------------------

pub fn stop(self: *Loop) void {
    self.running.store(false, .release);
    self.poller.wake();
}

/// one poll/dispatch/inject/sweep/reap cycle
fn tick(self: *Loop, events: []Poller.Event, timeout_ms: i32) void {
    const n = self.poller.wait(events, timeout_ms);
    self.now_sec = os.nowSeconds();

    for (events[0..n]) |ev| {
        if (ev.is_wakeup) continue; // injected tasks drained below
        const h = Handle.fromTag(ev.tag);
        if (h.gen == listener_gen) {
            self.dispatchAccept(@intCast(h.fd));
            continue;
        }
        const conn = self.resolve(h) orelse continue;
        if (conn.closed) continue;
        if (ev.writable) {
            conn.flush();
        }
        if (!conn.closed and ev.readable) {
            conn.touch(self.now_sec);
            conn.protocol.on_data(conn);
        }
        if (!conn.closed and ev.hangup) {
            conn.closed = true;
        }
        if (conn.closed) self.enqueueReap(conn);
    }

    self.drainInjected();

    // 1Hz timeout sweep (fio parity)
    if (self.now_sec != self.last_sweep) {
        self.last_sweep = self.now_sec;
        self.sweepTimeouts();
    }

    self.processReapList();
}

/// runs until stop(); dispatches events, injected tasks, timeouts, reaping
pub fn run(self: *Loop) void {
    self.running.store(true, .release);
    var events: [64]Poller.Event = undefined;
    while (self.running.load(.acquire)) {
        self.tick(&events, 1000);
    }
    // drain any last injected work before exiting so no tasks leak
    self.drainInjected();
    self.processReapList();
}

/// graceful shutdown pump: asks every connection to close (flushing
/// pending writes; protocols may force-close via on_shutdown) and keeps
/// dispatching until the table empties or the deadline passes, then
/// force-closes the rest. Called after run() has exited.
pub fn drainUntil(self: *Loop, deadline_sec: u64) void {
    const CloseAll = struct {
        fn f(loop: *Loop, h: Handle, ptr: *anyopaque) void {
            _ = h;
            const conn: *Conn = @ptrCast(@alignCast(ptr));
            if (conn.closed) return;
            var force = false;
            if (conn.protocol.on_shutdown) |on_shutdown| force = on_shutdown(conn);
            if (force) conn.forceClose() else conn.close();
            if (conn.closed) loop.enqueueReap(conn);
        }
    };
    self.table.iterate(self, CloseAll.f);
    self.processReapList();

    var events: [64]Poller.Event = undefined;
    while (self.table.count > 0 and os.nowSeconds() <= deadline_sec) {
        self.tick(&events, 100);
    }
    // grace expired: force-close whatever is left
    const ForceAll = struct {
        fn f(loop: *Loop, h: Handle, ptr: *anyopaque) void {
            _ = h;
            const conn: *Conn = @ptrCast(@alignCast(ptr));
            conn.forceClose();
            loop.enqueueReap(conn);
        }
    };
    self.table.iterate(self, ForceAll.f);
    self.processReapList();
}

fn dispatchAccept(self: *Loop, fd: os.fd_t) void {
    for (self.listeners.items) |l| {
        if (l.fd == fd) {
            l.on_accept(self, fd, l.ctx);
            return;
        }
    }
}

fn sweepTimeouts(self: *Loop) void {
    const SweepCtx = struct {
        loop: *Loop,
        fn f(ctx: @This(), h: Handle, ptr: *anyopaque) void {
            _ = h;
            const conn: *Conn = @ptrCast(@alignCast(ptr));
            if (conn.closed or conn.timeout_sec == 0) return;
            if (ctx.loop.now_sec -| conn.last_active > conn.timeout_sec) {
                if (conn.protocol.on_timeout) |on_timeout| {
                    conn.touch(ctx.loop.now_sec); // pings reset the clock
                    on_timeout(conn);
                } else {
                    conn.close();
                }
                if (conn.closed) ctx.loop.enqueueReap(conn);
            }
        }
    };
    self.table.iterate(SweepCtx{ .loop = self }, SweepCtx.f);
}
