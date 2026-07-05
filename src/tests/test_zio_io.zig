//! zio std.Io go/no-go spike.
//!
//! Proves that a `std.Io` produced by `zio.Runtime.io()` is a drop-in for the
//! exact std.Io surface zap already consumes on the facil.io backend:
//!
//!   - `std.Io.RwLock` .lockUncancelable/.unlock/.lockSharedUncancelable/
//!     .unlockShared  (src/App.zig get_arena)
//!   - `std.Io.Mutex`  .lockUncancelable/.unlock                (src/http_auth.zig)
//!   - `std.Io.Timestamp.now(io, .real).nanoseconds`            (src/http_auth.zig)
//!   - `io.sleep(Duration, .awake)`                             (examples/app/basic.zig)
//!
//! The primitives are exercised from inside a spawned coroutine (how real
//! request handlers run) AND from the main executor thread. If this compiles
//! and passes, zio's std.Io vtable covers what zap needs. Run:
//!
//!   zig build test-zio-io
const std = @import("std");
const zio = @import("zio");

/// Mirror of App.InstanceData's lock + http_auth's locks, driven by `io`.
const SharedState = struct {
    io: std.Io,
    rwlock: std.Io.RwLock = .init,
    mutex: std.Io.Mutex = .init,
    counter: u64 = 0,

    fn bumpUnderWrite(self: *SharedState) void {
        self.rwlock.lockUncancelable(self.io);
        defer self.rwlock.unlock(self.io);
        self.counter += 1;
    }

    fn readUnderShared(self: *SharedState) u64 {
        self.rwlock.lockSharedUncancelable(self.io);
        defer self.rwlock.unlockShared(self.io);
        return self.counter;
    }

    fn bumpUnderMutex(self: *SharedState) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.counter += 1;
    }
};

/// Runs the full primitive surface. Spawned as a coroutine below.
fn exercise(state: *SharedState) !void {
    const io = state.io;

    // RwLock: exclusive + shared, exactly as App.get_arena does.
    state.bumpUnderWrite();
    try std.testing.expectEqual(@as(u64, 1), state.readUnderShared());

    // Mutex: exclusive, exactly as UserPassSession does.
    state.bumpUnderMutex();
    try std.testing.expectEqual(@as(u64, 2), state.readUnderShared());

    // Timestamp: the monotonic-ish read used for session token timing.
    const t0 = std.Io.Timestamp.now(io, .real).nanoseconds;

    // sleep: the yielding sleep handlers can call.
    try io.sleep(std.Io.Duration.fromMilliseconds(5), .awake);

    const t1 = std.Io.Timestamp.now(io, .real).nanoseconds;
    try std.testing.expect(t1 >= t0);
}

test "zio io drives std.Io.RwLock/Mutex/Timestamp/sleep from a coroutine" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var state = SharedState{ .io = rt.io() };

    var handle = try rt.spawn(exercise, .{&state});
    try handle.join();

    try std.testing.expectEqual(@as(u64, 2), state.counter);
}

test "zio io drives the same surface inline on the main executor" {
    const rt = try zio.Runtime.init(std.testing.allocator, .{});
    defer rt.deinit();

    var state = SharedState{ .io = rt.io() };
    try exercise(&state);
    try std.testing.expectEqual(@as(u64, 2), state.counter);
}
