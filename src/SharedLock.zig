//! Cross-process atomic spinlock — port of facil.io's `fio_lock_i`
//! (`fio.h:2060`, ops at `fio.c:2993-3013`). Safe to place in a
//! `MAP_SHARED` mmap region shared across forked workers, where an
//! in-process primitive like `std.Io.Mutex` is not a drop-in.
const std = @import("std");

const SharedLock = @This();

flag: u8 = 0,

/// Returns true if the lock was acquired (port of `fio_trylock`,
/// fio.c:2993 — `fio_atomic_xchange(lock, 1)` returning the old value).
pub fn tryLock(l: *SharedLock) bool {
    return @atomicRmw(u8, &l.flag, .Xchg, 1, .acquire) == 0;
}

/// Spin until the lock is acquired (port of `fio_lock`, fio.c:2999).
pub fn lock(l: *SharedLock) void {
    while (!l.tryLock()) std.atomic.spinLoopHint();
}

/// Release the lock (port of `fio_unlock`, fio.c:3006).
pub fn unlock(l: *SharedLock) void {
    @atomicStore(u8, &l.flag, 0, .release);
}

/// Port of `fio_is_locked` (fio.c:3013).
pub fn isLocked(l: *const SharedLock) bool {
    return @atomicLoad(u8, &l.flag, .acquire) != 0;
}

test "lock acquire/release" {
    var l: SharedLock = .{};
    try std.testing.expect(!l.isLocked());
    try std.testing.expect(l.tryLock());
    try std.testing.expect(l.isLocked());
    try std.testing.expect(!l.tryLock()); // already held
    l.unlock();
    try std.testing.expect(!l.isLocked());
    l.lock();
    try std.testing.expect(l.isLocked());
    l.unlock();
}
