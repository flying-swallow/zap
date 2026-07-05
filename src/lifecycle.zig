//! Native-Zig port of facil.io's lifecycle / state callbacks
//! (`fio.c:3295-3445`). Process-local hooks fired at defined points in the
//! server lifecycle (startup, worker fork, idle, shutdown). Standalone: not
//! ABI-linked to facil.io's C `fio_state_callback_*`; consumed by `engine.zig`
//! as the reactor is ported.
//!
//! Like C's `static callback_collection`, storage is process-local (NOT in the
//! shared mmap region) — callbacks registered before fork are inherited as a
//! copy by each worker, and the relevant event is forced inside each process.
//! Each event's list is guarded by a `SharedLock` spinlock (port of
//! `fio_lock_i`), matching `callback_collection_s.lock`.
//!
//! Ordering (see `force`): registration appends at the tail. Startup/fork
//! events run in registration order (FIFO); teardown events run in reverse
//! (LIFO). This mirrors `fio.c`'s `unshift` vs `push` branches and yields
//! symmetric nesting — the last thing set up is the first torn down.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Lock = @import("SharedLock.zig");

/// Lifecycle event — port of facil.io's `callback_type_e` (`fio.c`/`cimport`).
pub const Event = enum {
    on_initialize,
    pre_start,
    before_fork,
    after_fork,
    in_child,
    in_master,
    on_start,
    on_idle,
    on_shutdown,
    on_finish,
    on_parent_crush,
    on_child_crush,
    at_exit,
    never,
};

/// Hook signature: `void (*)(?*anyopaque arg)`. Pure Zig (no `callconv(.c)`) —
/// callers are Zig.
pub const Callback = *const fn (?*anyopaque) void;

const Node = struct {
    next: ?*Node = null,
    func: Callback,
    arg: ?*anyopaque,
};

const Collection = struct {
    lock: Lock = .{},
    /// registration order — `add` appends at `tail` (port of `fio_ls_embd_push`
    /// onto `callback_collection.callbacks`).
    head: ?*Node = null,
    tail: ?*Node = null,
};

const count = @typeInfo(Event).@"enum".fields.len;

var collections: [count]Collection = @splat(.{});
var gpa: ?Allocator = null;

/// Whether `event`'s callbacks run in reverse-registration (LIFO) order. True
/// for the teardown group (`fio.c`'s `push` branch); startup/fork events and
/// `on_idle` run in registration order (FIFO).
fn runsLifo(event: Event) bool {
    return switch (event) {
        .on_shutdown,
        .on_finish,
        .on_parent_crush,
        .on_child_crush,
        .at_exit,
        .never,
        => true,
        else => false,
    };
}

/// Set the allocator used for callback nodes. Called once from `App.init`.
pub fn init(allocator: Allocator) void {
    gpa = allocator;
}

/// Register `func(arg)` to run when `event` is forced (port of
/// `fio_state_callback_add`, `fio.c:3323`).
pub fn add(event: Event, func: Callback, arg: ?*anyopaque) void {
    // TODO: mirror `fio.c:3325-3328` — if `event == .on_initialize` and the
    //       engine is already initialized, run `func(arg)` immediately instead
    //       of registering. Pending an "initialized" flag on `engine.zig`.
    const alloc = gpa orelse @panic("zap.lifecycle.init(gpa) not called");
    const node = alloc.create(Node) catch @panic("out of memory");
    node.* = .{ .func = func, .arg = arg };

    const c = &collections[@intFromEnum(event)];
    c.lock.lock();
    defer c.lock.unlock();
    if (c.tail) |t| t.next = node else c.head = node;
    c.tail = node;
}

/// Remove the first callback matching `func`/`arg` for `event`. Returns true if
/// one was removed (port of `fio_state_callback_remove`, `fio.c:3341`, mapping
/// C's `0 == success` to a bool).
pub fn remove(event: Event, func: Callback, arg: ?*anyopaque) bool {
    const alloc = gpa orelse return false;
    const c = &collections[@intFromEnum(event)];
    c.lock.lock();
    defer c.lock.unlock();

    var prev: ?*Node = null;
    var cur = c.head;
    while (cur) |node| {
        if (node.func == func and node.arg == arg) {
            if (prev) |p| p.next = node.next else c.head = node.next;
            if (c.tail == node) c.tail = prev;
            alloc.destroy(node);
            return true;
        }
        prev = node;
        cur = node.next;
    }
    return false;
}

/// Run all callbacks registered for `event`, as if the event occurred (port of
/// `fio_state_callback_force`, `fio.c:3362`). The list is snapshotted under the
/// lock and the callbacks run *after* releasing it, so a callback may itself
/// register/force without deadlocking. Registrations are not consumed.
pub fn force(event: Event) void {
    const c = &collections[@intFromEnum(event)];

    c.lock.lock();
    defer c.lock.unlock();

    var n: usize = 0;
    var it = c.head;
    while (it) |node| : (it = node.next) n += 1;
    if (n == 0) {
        return;
    }
    const alloc = gpa orelse @panic("zap.lifecycle.init(gpa) not called");
    const snapshot = alloc.alloc(Node, n) catch @panic("out of memory");
    it = c.head;
    var i: usize = 0;
    while (it) |node| : (it = node.next) {
        snapshot[i] = .{ .func = node.func, .arg = node.arg };
        i += 1;
    }
    c.lock.unlock();
    defer alloc.free(snapshot);

    // TODO: for `.on_idle`, route each callback to the engine defer queue once
    //       ported (`fio.c:3385-3391`); until then it runs inline in
    //       registration order.
    if (runsLifo(event)) {
        var j = n;
        while (j > 0) {
            j -= 1;
            snapshot[j].func(snapshot[j].arg);
        }
    } else {
        for (snapshot) |e| e.func(e.arg);
    }
}

/// Remove and free every callback registered for `event` (port of
/// `fio_state_callback_clear`, `fio.c:3422`).
pub fn clear(event: Event) void {
    const alloc = gpa orelse return;
    const c = &collections[@intFromEnum(event)];
    c.lock.lock();
    defer c.lock.unlock();
    var cur = c.head;
    while (cur) |node| {
        const next = node.next;
        alloc.destroy(node);
        cur = next;
    }
    c.head = null;
    c.tail = null;
}

/// Clear every event's callbacks (port of `fio_state_callback_clear_all`,
/// `fio.c:3441`).
pub fn clearAll() void {
    inline for (std.meta.tags(Event)) |event| clear(event);
}

/// Re-initialize every event's lock, dropping any lock held across a `fork`
/// (port of `fio_state_callback_on_fork`, `fio.c:3436`). Call in the child
/// immediately after forking.
pub fn onFork() void {
    for (&collections) |*c| c.lock = .{};
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

var test_order: std.ArrayList(usize) = .empty;

fn record(arg: ?*anyopaque) void {
    const id: usize = @intFromPtr(arg);
    test_order.append(testing.allocator, id) catch unreachable;
}

test "startup events run in registration order (FIFO)" {
    init(testing.allocator);
    defer clearAll();
    test_order = .empty;
    defer test_order.deinit(testing.allocator);

    add(.on_start, record, @ptrFromInt(1));
    add(.on_start, record, @ptrFromInt(2));
    add(.on_start, record, @ptrFromInt(3));
    force(.on_start);

    try testing.expectEqualSlices(usize, &.{ 1, 2, 3 }, test_order.items);
}

test "teardown events run in reverse order (LIFO)" {
    init(testing.allocator);
    defer clearAll();
    test_order = .empty;
    defer test_order.deinit(testing.allocator);

    add(.at_exit, record, @ptrFromInt(1));
    add(.at_exit, record, @ptrFromInt(2));
    add(.at_exit, record, @ptrFromInt(3));
    force(.at_exit);

    try testing.expectEqualSlices(usize, &.{ 3, 2, 1 }, test_order.items);
}

test "force does not consume registrations" {
    init(testing.allocator);
    defer clearAll();
    test_order = .empty;
    defer test_order.deinit(testing.allocator);

    add(.on_start, record, @ptrFromInt(7));
    force(.on_start);
    force(.on_start);

    try testing.expectEqualSlices(usize, &.{ 7, 7 }, test_order.items);
}

test "remove reports whether a callback was present" {
    init(testing.allocator);
    defer clearAll();
    test_order = .empty;
    defer test_order.deinit(testing.allocator);

    add(.on_start, record, @ptrFromInt(1));
    add(.on_start, record, @ptrFromInt(2));

    try testing.expect(remove(.on_start, record, @ptrFromInt(1)));
    try testing.expect(!remove(.on_start, record, @ptrFromInt(1))); // already gone

    force(.on_start);
    try testing.expectEqualSlices(usize, &.{2}, test_order.items);
}

test "clear empties an event" {
    init(testing.allocator);
    defer clearAll();
    test_order = .empty;
    defer test_order.deinit(testing.allocator);

    add(.on_finish, record, @ptrFromInt(1));
    clear(.on_finish);
    force(.on_finish);

    try testing.expectEqual(@as(usize, 0), test_order.items.len);
}
