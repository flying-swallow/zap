//! POSIX worker-cluster + signal layer for the native reactor (port of
//! facil.io's `fio_sentinel_task` + `fio_start` worker loop +
//! `fio_worker_cleanup` master branch, and `fio_signal_handler_*`).
//!
//! `engine.zig` imports this **only on POSIX targets**: it relies on `fork`,
//! `waitpid`, `kill`, and `sigaction`, none of which exist on Windows — there
//! the engine runs a single process and traps console-control events instead
//! (see the Windows path in `engine.zig`).
//!
//! `fork`/`_exit` aren't exposed by `std.posix` in 0.16, and `std.os.linux.fork`
//! is Linux-only; use the cross-platform libc wrappers `std.c.fork`/`std.c._exit`
//! (libc is always linked) so this builds on macOS/kqueue as well as Linux.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

const engine = @import("engine.zig");
const lifecycle = @import("lifecycle.zig");

const log = std.log.scoped(.zap_engine);

/// Master-only: pids of live workers. Only the first `alive` entries are valid.
var child_pids: [engine.max_workers]std.c.pid_t = undefined;

/// SIGINT/SIGTERM handler: flip the process-local `active` flag so the master's
/// supervisor wakes; the master then signals its workers (port of
/// `sig_int_handler`, fio.c:1392 → `fio_stop`).
fn onExitSignal(_: posix.SIG) callconv(.c) void {
    engine.stop();
}

/// Install SIGINT/SIGTERM → stop and ignore SIGPIPE (port of
/// `fio_signal_handler_setup`, fio.c:1424). No `SA.RESTART`, so a blocking
/// `waitpid` in the supervisor is interrupted by the signal.
pub fn installSignalHandlers() void {
    const act: posix.Sigaction = .{
        .handler = .{ .handler = onExitSignal },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.INT, &act, null);
    posix.sigaction(.TERM, &act, null);

    const ign: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.IGN },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.PIPE, &ign, null);
}

/// Restore default dispositions after `start` returns (port of
/// `fio_signal_handler_reset`, fio.c:1459).
pub fn resetSignalHandlers() void {
    const dfl: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.INT, &dfl, null);
    posix.sigaction(.TERM, &dfl, null);
    posix.sigaction(.PIPE, &dfl, null);
}

/// Reset SIGINT/SIGTERM to default in a freshly forked worker so a signal
/// terminates it promptly. Interim measure until the reactor observes `active` /
/// supports zio cancellation (TODO in `native/server.zig`), after which a worker
/// can shut down gracefully off the shared flag instead.
fn childSignalReset() void {
    const dfl: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.INT, &dfl, null);
    posix.sigaction(.TERM, &dfl, null);
}

/// Swap-remove `pid` from `child_pids[0..alive]`, shrinking `alive`.
fn removePid(pid: std.c.pid_t, alive: *u16) void {
    var i: u16 = 0;
    while (i < alive.*) : (i += 1) {
        if (child_pids[i] == pid) {
            child_pids[i] = child_pids[alive.* - 1];
            alive.* -= 1;
            return;
        }
    }
}

fn cErrno() c_int {
    return std.c._errno().*;
}

/// Fork one worker (port of `fio_sentinel_task` + the fork branch of
/// `fio_sentinel_worker_thread`, fio.c:3837-3903). Returns the child pid in the
/// master; the child runs the reactor to completion and never returns.
fn spawnWorker() std.c.pid_t {
    lifecycle.force(.before_fork); // fio.c:3892
    const pid = std.c.fork(); // fio.c:3839
    if (pid < 0) {
        log.err("couldn't fork worker: errno {d}", .{cErrno()});
        engine.stop(); // fio.c:3846
        return -1;
    }
    if (pid == 0) {
        // CHILD. The reactor scalars are process-local now, so this `is_worker`
        // write only affects the child (which is what we want); the master
        // keeps its own copy false.
        engine.is_worker = true; // fio.c:3529
        lifecycle.onFork(); // reset process-local lifecycle lock (fio.c:3878)
        lifecycle.force(.after_fork); // fio.c:3879
        lifecycle.force(.in_child); // fio.c:3880
        childSignalReset();
        engine.workerStartup(); // fio.c:3881 — runs reactor_run
        engine.workerCleanup(); // fio.c:3882
        std.c._exit(0); // fio.c:3883
    }
    // MASTER.
    lifecycle.force(.after_fork); // fio.c:3899
    lifecycle.force(.in_master); // fio.c:3900
    return pid;
}

/// Spawn `n` workers, supervise them (respawn on unexpected death in release,
/// stop the cluster in Debug — matching facil.io fio.c:3851-3875), then on stop
/// signal the workers and reap them all (master branch of `fio_worker_cleanup`,
/// fio.c:3819-3823).
pub fn run(n: u16) void {
    var alive: u16 = 0;
    {
        var i: u16 = 0;
        while (i < n and @atomicLoad(u8, &engine.active, .acquire) != 0) : (i += 1) {
            const pid = spawnWorker();
            if (pid > 0) {
                child_pids[alive] = pid;
                alive += 1;
            }
        }
    }

    // Supervisor. `waitpid` blocks but is interrupted by SIGINT/SIGTERM (no
    // SA.RESTART), so the loop re-checks `active` after each wake.
    while (@atomicLoad(u8, &engine.active, .acquire) != 0 and alive > 0) {
        var status: c_int = 0;
        const dead = std.c.waitpid(-1, &status, 0);
        if (dead <= 0) continue; // EINTR / no child yet
        removePid(dead, &alive);
        if (@atomicLoad(u8, &engine.active, .acquire) == 0) break; // expected shutdown

        // Unexpected worker exit while still active.
        const st: u32 = @bitCast(status);
        const crashed = !std.c.W.IFEXITED(st) or std.c.W.EXITSTATUS(st) != 0;
        lifecycle.force(.on_child_crush); // fio.c:3855 / 3868
        if (builtin.mode == .Debug) {
            // Debug: fail fast — a dead worker takes the cluster down (fio.c:3851).
            log.err("worker {d} {s}; stopping cluster", .{ dead, if (crashed) "crashed" else "exited" });
            engine.stop();
        } else {
            // Release: respawn to keep the fleet at N (fio.c:3873).
            log.warn("worker {d} {s}; respawning", .{ dead, if (crashed) "crashed" else "exited" });
            const pid = spawnWorker();
            if (pid > 0) {
                child_pids[alive] = pid;
                alive += 1;
            }
        }
    }

    // Shutdown: signal every remaining worker, then reap all (fio.c:3819-3823).
    lifecycle.force(.on_shutdown); // fio.c:3804
    {
        var i: u16 = 0;
        while (i < alive) : (i += 1) _ = std.c.kill(child_pids[i], posix.SIG.TERM);
    }
    while (alive > 0) {
        var status: c_int = 0;
        const dead = std.c.waitpid(-1, &status, 0);
        if (dead <= 0) {
            if (cErrno() == @intFromEnum(posix.E.INTR)) continue;
            break; // ECHILD or other — nothing left to reap
        }
        removePid(dead, &alive);
    }
    lifecycle.force(.on_finish); // fio.c:3826
}

test "removePid swap-removes and shrinks alive" {
    var alive: u16 = 4;
    child_pids[0] = 10;
    child_pids[1] = 20;
    child_pids[2] = 30;
    child_pids[3] = 40;

    // Remove a middle pid: last entry (40) takes its slot.
    removePid(20, &alive);
    try std.testing.expectEqual(@as(u16, 3), alive);
    try std.testing.expectEqual(@as(std.c.pid_t, 40), child_pids[1]);

    // Remove the last remaining unique pid.
    removePid(30, &alive);
    try std.testing.expectEqual(@as(u16, 2), alive);

    // Unknown pid is a no-op.
    removePid(999, &alive);
    try std.testing.expectEqual(@as(u16, 2), alive);

    // Drain.
    removePid(child_pids[0], &alive);
    removePid(child_pids[0], &alive);
    try std.testing.expectEqual(@as(u16, 0), alive);
}

test "crash decode: clean exit vs non-zero exit vs signal" {
    const W = std.c.W;
    const decode = struct {
        fn crashed(status: u32) bool {
            return !W.IFEXITED(status) or W.EXITSTATUS(status) != 0;
        }
    }.crashed;

    // exit(0): normal termination, status byte 0 -> not a crash.
    try std.testing.expect(!decode(0));
    // exit(3): exited but non-zero -> treated as crash/unexpected.
    try std.testing.expect(decode(@as(u32, 3) << 8));
    // killed by signal (e.g. SIGKILL=9): low bits carry the signal, not WIFEXITED.
    try std.testing.expect(decode(9));
}
