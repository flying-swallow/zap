//! Minimal thread-synchronization primitives for the native engine core.
//!
//! Zig master's std sync primitives (`std.Io.Mutex` etc.) are `std.Io`-based;
//! the engine core deliberately stays on plain OS threads without threading
//! an `Io` through the hot path (see doc/native-backend.md). facil.io guards
//! the same critical sections with byte spinlocks + reschedule backoff
//! (`fio_lock_i`); this is that, in Zig. Critical sections in the engine are
//! tiny (list/map updates), so a spinlock is appropriate.
const std = @import("std");

pub const Lock = struct {
    state: std.atomic.Value(u8) = .init(0),

    pub fn tryLock(l: *Lock) bool {
        return l.state.swap(1, .acquire) == 0;
    }

    pub fn lock(l: *Lock) void {
        var spins: u32 = 0;
        while (l.state.swap(1, .acquire) != 0) {
            spins += 1;
            if (spins < 64) {
                std.atomic.spinLoopHint();
            } else {
                // fio parity: reschedule instead of burning the core
                std.Thread.yield() catch {};
            }
        }
    }

    pub fn unlock(l: *Lock) void {
        l.state.store(0, .release);
    }
};

/// Blocking sleep for polling loops (tests, backoff). Not for hot paths.
/// Millisecond granularity (poll-based; std.posix has no nanosleep on
/// zig master, and poll() is portable across linux/macos/bsd).
pub fn sleepNs(ns: u64) void {
    const ms: i32 = @intCast(@min(@max(ns / std.time.ns_per_ms, 1), std.math.maxInt(i32)));
    var fds: [0]std.posix.pollfd = .{};
    _ = std.posix.poll(&fds, ms) catch {};
}

test "lock basics" {
    var l = Lock{};
    try std.testing.expect(l.tryLock());
    try std.testing.expect(!l.tryLock());
    l.unlock();
    l.lock();
    try std.testing.expect(!l.tryLock());
    l.unlock();
}

test "lock under contention" {
    var l = Lock{};
    var counter: usize = 0;
    const Worker = struct {
        fn run(lk: *Lock, c: *usize) void {
            var i: usize = 0;
            while (i < 10_000) : (i += 1) {
                lk.lock();
                c.* += 1;
                lk.unlock();
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{ &l, &counter });
    for (threads) |t| t.join();
    try std.testing.expectEqual(@as(usize, 40_000), counter);
}
