//! Native-Zig port of facil.io's IO-reactor core state
//! (`facil.io/lib/facil/fio.c`). Ports the central reactor state `fio_data_s`
//! (`fio.c:192-220`) and its per-connection table entry `fio_fd_data_s`
//! (`fio.c:152-190`) into `FdData`, plus the shared-memory lifecycle.
//!
//! Unlike facil.io — which packs everything into one `mmap`ed `fio_data_s`
//! behind the global `fio_data` pointer — this module *is* the engine: the
//! scalar reactor state is plain module-level globals and the only shared thing
//! is the `FdData` connection table (`info`), which lives in its own
//! `mmap(MAP_SHARED | MAP_ANONYMOUS)` region allocated *before* fork so every
//! worker shares one physical copy. Free functions (`init`, `start`, `stop`,
//! `fdData`) operate on those globals — mirroring fio.c's file-static +
//! free-function shape without a handle to thread around.
//!
//! Worker model: on POSIX, after `fork` each worker gets its own copy of the
//! scalar globals; only `info`'s pages are shared. So the per-connection locks
//! inside `FdData` must be cross-process-safe and use `SharedLock` (an atomic
//! spinlock ported from `fio_lock_i`); the process-local scalar state does not.
//! The POSIX fork/supervise/signal layer lives in `cluster.zig`. Windows has no
//! `fork`/`mmap(MAP_SHARED)`/signals, so it runs a single process (the table is
//! a plain allocation, concurrency comes from the reactor's thread pool, and
//! console-control events drive shutdown). `std.Io` remains the threading model
//! for the higher-level reactor/task layer.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

/// Cross-process atomic spinlock (see `SharedLock.zig`).
const Lock = @import("SharedLock.zig");

/// Lifecycle / state callbacks (see `lifecycle.zig`).
const lifecycle = @import("lifecycle.zig");

/// True on Windows, which has no `fork`/`mmap(MAP_SHARED)`/POSIX signals: the
/// engine runs a single process there (concurrency comes from the reactor's
/// thread pool) and traps console-control events for shutdown.
const is_windows = builtin.os.tag == .windows;

/// POSIX process/signal layer — fork, waitpid, kill, sigaction (see
/// `cluster.zig`). Imported only on POSIX; the Windows single-process path below
/// replaces it, so `cluster.zig` is never compiled on Windows.
const cluster = if (is_windows) struct {} else @import("cluster.zig");

// ===========================================================================
// Reactor hook — the backend seam.
//
// facil.io runs its own C event loop; the native (zio) backend installs a
// per-worker reactor here. `workerStartup` invokes it at the point facil.io
// would push `fio_cycle` and spin up the thread pool. The hook takes only
// primitives (thread count + a pointer to the atomic `active` flag), so
// engine.zig stays backend-agnostic and standalone-compilable — it never
// imports zio. The native backend binds this in `zap.zig`:
//
//     engine.reactor_run = &native_server.reactorEntry;
//
// The native reactor body lives in `src/native/server.zig` (`runWorker`); it
// creates this worker's `zio.Runtime`, binds the listener, and runs the accept
// loop until `active` clears. A worker's runtime is process-local (io_uring /
// kqueue rings and executor threads do not survive `fork()`), which is exactly
// why it is not part of the shared `mmap` region.
// ===========================================================================

/// Per-worker reactor entry point. `threads` is this worker's executor count;
/// `active` points at the module `active` flag so the loop can observe `stop()`.
pub const ReactorFn = *const fn (threads: u16, active: *const u8) void;

/// Installed by the active backend before `start`; null when the backend drives
/// its own loop (facil.io).
pub var reactor_run: ?ReactorFn = null;

/// Upper bound on worker processes (facil.io caps via `FIO_CPU_CORES_LIMIT`).
/// The fork/supervise/reap machinery lives in `cluster.zig` (POSIX only);
/// Windows is always single-process.
pub const max_workers = 256;

// ===========================================================================
// Windows shutdown trap. Windows has no SIGINT/SIGTERM, so map console-control
// events (Ctrl-C / close / logoff / shutdown) to `stop()` via the Win32
// console-control handler. `SetConsoleCtrlHandler` isn't in std, so declare the
// kernel32 entry point. Everything here is referenced only from the Windows
// branch of `start`, so on POSIX these decls are never analyzed or linked.
// ===========================================================================

const windows = std.os.windows;
const CtrlHandlerRoutine = *const fn (ctrl_type: windows.DWORD) callconv(.winapi) windows.BOOL;
extern "kernel32" fn SetConsoleCtrlHandler(handler: ?CtrlHandlerRoutine, add: windows.BOOL) callconv(.winapi) windows.BOOL;

fn winCtrlHandler(_: windows.DWORD) callconv(.winapi) windows.BOOL {
    // Treat every control event as a stop request; the reactor observes `active`.
    stop();
    return windows.BOOL.TRUE; // handled
}

fn installStopHandler() void {
    _ = SetConsoleCtrlHandler(winCtrlHandler, windows.BOOL.TRUE);
}

fn resetStopHandler() void {
    _ = SetConsoleCtrlHandler(winCtrlHandler, windows.BOOL.FALSE);
}

// ===========================================================================
// Placeholders for facil.io types not yet ported. These keep `FdData`
// compiling now; each is filled in by a later step.
// ===========================================================================

/// TODO: port `fio_packet_s` (`fio.c:139-150`).
pub const Packet = opaque {};
/// TODO: port `fio_protocol_s` (`fio.h:561`).
pub const Protocol = opaque {};
/// TODO: port `fio_rw_hook_s` (`fio.h:1363`).
pub const RwHook = opaque {};
/// TODO: port `fio_uuid_links_s` (embedded by value in `fio_fd_data_s`).
pub const UuidLinks = struct {};

// ===========================================================================
// FdData — per-connection table entry (port of `fio_fd_data_s`, fio.c:152-190).
// ===========================================================================

pub const FdData = struct {
    /// current data to be sent
    packet: ?*Packet = null,
    /// the last packet in the queue
    packet_last: ?*?*Packet = null,
    /// data sent so far
    sent: usize = 0,
    /// fd protocol
    protocol: ?*Protocol = null,
    /// timer handler (seconds of last activity)
    active: i64 = 0,
    /// number of pending packets in the queue
    packet_count: u16 = 0,
    /// timeout settings
    timeout: u8 = 0,
    /// indicates the fd should be considered scheduled (added to poll)
    scheduled: Lock = .{},
    /// protocol lock
    protocol_lock: Lock = .{},
    /// used to convert `fd` to `uuid` and validate connections
    counter: u8 = 0,
    /// socket lock
    sock_lock: Lock = .{},
    /// connection is open
    open: bool = false,
    /// the connection should be closed
    close: bool = false,
    /// peer address length
    addr_len: u8 = 0,
    /// peer address
    addr: [48]u8 = undefined,
    /// RW hooks
    rw_hooks: ?*RwHook = null,
    /// RW udata
    rw_udata: ?*anyopaque = null,
    /// objects linked to the UUID
    links: UuidLinks = .{},

    /// Reset a connection slot to its default state (port of `fio_clear_fd`,
    /// fio.c:3630-3631). `counter` is carried in so the uuid⇄fd counter can be
    /// preserved/bumped by the caller.
    pub fn clear(fd: *FdData, counter: u8) void {
        fd.* = .{ .counter = counter };
    }
};

// ===========================================================================
// Reactor state (port of `fio_data_s`, fio.c:192-220).
//
// facil.io keeps this in a single `mmap`ed `fio_data_s`. Here the only field
// that must be process-shared is the `FdData` connection table (`info`, below);
// the scalar reactor state is process-local — plain module globals. After
// `fork`, each worker gets its own copy of these scalars (only `info`'s pages
// are shared), so the master stops workers by signalling them rather than by
// writing a shared flag they would observe.
// ===========================================================================

/// active worker processes
pub var workers: u16 = 0;
/// worker threads
pub var threads: u16 = 0;
/// spinning-down flag (port of `volatile active`; access via `@atomicLoad`/
/// `@atomicStore`). Process-local: the master's supervisor reads its own copy
/// and TODO(multi-worker) stops workers via signals, not this flag.
pub var active: u8 = 0;
/// worker process flag — true also for single process
pub var is_worker: bool = false;

// TODO (later steps): re-add the `fio_data_s` fields as their port steps land —
// `last_cycle` (fio_mark_time), `connection_count`, `need_review`,
// `max_protocol_fd`, the global `lock`, `parent` (root pid) — plus `thread_ids`
// (fio_ls_s), `poll` (struct pollfd*, poll backend), uuid⇄fd helpers,
// capacity/rlimit detection, and the reactor loop. Capacity now lives in
// `info.len`.

// ===========================================================================
// Shared connection table.
//
// facil.io reaches its per-fd state through the `fd_data(fd)` macro over the
// single global `fio_data` (fio.c:228,242). Here the table is its own
// `mmap(MAP_SHARED)` region behind one module global, `info`, established by
// `init` before any `fork` so every worker shares the same physical pages.
// ===========================================================================

/// The shared per-connection table, indexed by fd (port of the flexible array
/// `fio_data->info[]`, fio.c:219). Empty before `init` / after `deinit`.
pub var info: []FdData = &.{};

/// The connection-table slot for `fd` (port of the `fd_data(fd)` macro,
/// fio.c:242).
pub fn fdData(fd: usize) *FdData {
    return &info[fd];
}

/// Allocate the fd-indexed connection table, clear every slot, and reset the
/// reactor scalars to a fresh state. Mirrors `fio.c:3612-3639` minus capacity
/// detection — callers pass the capacity explicitly.
///
/// POSIX allocates a single `mmap(MAP_SHARED | MAP_ANONYMOUS)` mapping so forked
/// workers share the table (a Zig allocator can't produce `MAP_SHARED` memory).
/// Windows never forks, so a plain page allocation is enough.
pub fn init(new_capa: u32) !void {
    if (is_windows) {
        info = try std.heap.page_allocator.alloc(FdData, new_capa);
    } else {
        const region = try posix.mmap(
            null,
            @as(usize, new_capa) * @sizeOf(FdData),
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED, .ANONYMOUS = true },
            -1,
            0,
        );
        const table: [*]FdData = @ptrCast(@alignCast(region.ptr));
        info = table[0..new_capa];
    }
    for (info, 0..) |*fd, i| fd.clear(@truncate(i));

    // Fresh reactor state. The scalars are process-local globals, so reset the
    // ones a run depends on (capacity now lives in `info.len`).
    workers = 0;
    threads = 0;
    @atomicStore(u8, &active, 0, .release);
    is_worker = false;
}

/// Release the connection table (mirrors releasing `fio_data`). Idempotent.
pub fn deinit() void {
    if (info.len == 0) return;
    if (is_windows) {
        std.heap.page_allocator.free(info);
    } else {
        const base: [*]align(std.heap.page_size_min) u8 = @ptrCast(@alignCast(info.ptr));
        posix.munmap(base[0 .. info.len * @sizeOf(FdData)]);
    }
    info = &.{};
}

// ===========================================================================
// Server startup (port of `fio_start`, fio.c:3916-3944).
// ===========================================================================

/// Startup concurrency settings (port of `struct fio_start_args`, fio.h:920-942).
/// `threads`/`workers` follow facil.io's shorthand: a positive value is an
/// absolute count; `0` requests a "smart" default; a negative value is a
/// fraction of the CPU-core count (e.g. `-2` ≈ cores/2). Named-field defaults
/// stand in for facil.io's `FIO_IGNORE_MACRO` designated-init trick.
pub const StartArgs = struct {
    /// thread-pool size; see `StartArgs` for the shorthand.
    threads: i16 = 0,
    /// worker processes; see `StartArgs` for the shorthand.
    workers: i16 = 0,
};

/// Number of online CPU cores, or 0 on failure (port of `fio_detect_cpu_cores`,
/// fio.c:1502-1514 — `sysconf(_SC_NPROCESSORS_ONLN)`).
fn detectCpuCores() i16 {
    const count = std.Thread.getCpuCount() catch return 0;
    return std.math.lossyCast(i16, count);
}

/// Normalize the requested thread/worker counts, resolving the smart-default
/// (`0`) and fraction-of-cores (negative) shorthands into concrete positive
/// values (port of `fio_expected_concurrency`, fio.c:1525-1592). Both pointers
/// are overwritten with the result. The `FIO_CPU_CORES_LIMIT` cap/warning is
/// intentionally omitted (a compile-time knob, not essential to the port).
/// (Params carry a `req_` prefix so they don't shadow the `threads`/`workers`
/// module globals.)
pub fn expectedConcurrency(req_threads: *i16, req_workers: *i16) void {
    if (req_threads.* == 0 and req_workers.* == 0) {
        // both options set to 0 - default to cores*cores matrix
        const cpu_count = detectCpuCores();
        req_threads.* = cpu_count;
        req_workers.* = cpu_count;
        if (cpu_count > 3) {
            // leave a core available for the kernel
            req_workers.* -= 1;
        }
    } else if (req_threads.* < 0 or req_workers.* < 0) {
        // Set any option that is less than 0 be equal to cores/value.
        // Set any option equal to 0 be equal to the other option in value.
        const cpu_count = detectCpuCores();
        var thread_cpu_adjust = req_threads.* <= 0;
        var worker_cpu_adjust = req_workers.* <= 0;

        if (cpu_count > 0) {
            var tmp: i16 = 0;
            if (req_threads.* < 0) {
                tmp = @divTrunc(cpu_count, req_threads.* * -1);
            } else if (req_threads.* == 0) {
                tmp = -1 * req_workers.*;
                thread_cpu_adjust = false;
            } else {
                tmp = req_threads.*;
            }
            if (req_workers.* < 0) {
                req_workers.* = @divTrunc(cpu_count, req_workers.* * -1);
            } else if (req_workers.* == 0) {
                req_workers.* = -1 * req_threads.*;
                worker_cpu_adjust = false;
            }
            req_threads.* = tmp;
            tmp = req_workers.*;
            if (worker_cpu_adjust and (req_workers.* * req_threads.*) >= cpu_count and cpu_count > 3) {
                // leave resources available for the kernel
                req_workers.* -= 1;
            }
            if (thread_cpu_adjust and (req_threads.* * tmp) >= cpu_count and cpu_count > 3) {
                // leave resources available for the kernel
                req_threads.* -= 1;
            }
        }
    }

    // make sure we have at least one process and at least one thread
    if (req_workers.* <= 0) req_workers.* = 1;
    if (req_threads.* <= 0) req_threads.* = 1;
}

/// Signal the reactor to spin down (port of `fio_stop`, fio.c:431-434). Uses an
/// atomic store to match `active`'s `volatile` semantics.
pub fn stop() void {
    @atomicStore(u8, &active, 0, .release);
}

/// Start the server: normalize concurrency, mark the engine active, spawn any
/// worker processes, then run the reactor until stopped (port of `fio_start`,
/// fio.c:3916-3944).
pub fn start(args: StartArgs) void {
    var a = args;
    expectedConcurrency(&a.threads, &a.workers);
    if (is_windows) {
        // No `fork` on Windows: always one process. Concurrency comes from the
        // reactor's `threads`, not `workers`.
        a.workers = 1;
    } else if (a.workers > max_workers) {
        a.workers = max_workers;
    }

    workers = @intCast(a.workers);
    threads = @intCast(a.threads);
    @atomicStore(u8, &active, 1, .release);
    is_worker = false;

    if (is_windows) {
        installStopHandler();
        defer resetStopHandler();

        lifecycle.force(.pre_start); // fio.c:3922
        // Single process is the sole worker.
        workerStartup();
        workerCleanup();
    } else {
        cluster.installSignalHandlers(); // fio.c:3918
        defer cluster.resetSignalHandlers(); // fio.c:3828

        lifecycle.force(.pre_start); // fio.c:3922
        // TODO: log the "Server is running ..." banner (fio.c:3925).

        if (a.workers > 1) {
            // Multi-worker: master forks, supervises and reaps; it does not
            // serve (workers each bind SO_REUSEPORT). fio.c:3937-3943.
            cluster.run(@intCast(a.workers));
        } else {
            // Single process: the root is the sole worker (fio.c:3942-3943 with
            // workers == 1).
            workerStartup();
            workerCleanup();
        }
    }
}

/// Bring a worker (or the single-process root) online and enter the reactor
/// loop (port of `fio_worker_startup`, fio.c:3765-3795). Only the field-level
/// bookkeeping with no external dependencies is ported so far. Public so the
/// POSIX `cluster` layer can drive it from a forked child.
pub fn workerStartup() void {
    // Fire the on_start callbacks for worker processes (fio.c:3766-3769).
    if (workers == 1 or is_worker) {
        lifecycle.force(.on_start);
        lifecycle.clear(.on_start);
    }

    if (workers == 1) {
        // Single Process - the root is also a worker
        is_worker = true;
    } else if (!is_worker) {
        // Root Process should run in single thread mode
        threads = 1;
    }

    // Enter the backend's reactor loop (facil.io: fio_cycle + thread pool,
    // fio.c:3788-3794; native: the per-worker zio runtime + accept loop). Blocks
    // until `stop()` clears `active`. Null on backends that run their own loop.
    if (reactor_run) |run| run(threads, &active);
}

/// Drain connections and fire shutdown callbacks after the reactor stops (port
/// of `fio_worker_cleanup`, fio.c:3798-3834). Reactor-dependent; stubbed until
/// the defer queue and connection table are ported. Public so the POSIX
/// `cluster` layer can drive it from a forked child.
pub fn workerCleanup() void {
    lifecycle.force(.on_shutdown); // fio.c:3804
    // TODO: drain / force-close connections and reap children (fio.c:3806-3824).
    lifecycle.force(.on_finish); // fio.c:3826
    // TODO: reset signal handlers (fio.c:3828-3833).
}

test "engine init/clear" {
    try init(64);
    defer deinit();

    try std.testing.expectEqual(@as(usize, 64), info.len);

    for (info) |fd| {
        try std.testing.expectEqual(false, fd.open);
        try std.testing.expectEqual(@as(usize, 0), fd.sent);
        try std.testing.expectEqual(false, fd.sock_lock.isLocked());
    }
}

test "init establishes the shared table; fdData indexes it; deinit clears it" {
    try std.testing.expectEqual(@as(usize, 0), info.len);

    try init(16);
    try std.testing.expectEqual(@as(usize, 16), info.len);
    // fdData(fd) resolves to the same slot as direct indexing (port of fd_data).
    try std.testing.expectEqual(&info[7], fdData(7));

    deinit();
    try std.testing.expectEqual(@as(usize, 0), info.len);
}

test "reactor hook fires in workerStartup with the worker thread count" {
    const Probe = struct {
        var fired: bool = false;
        var saw_threads: u16 = 0;
        var saw_active: u8 = 0xFF;
        // Params renamed so they don't shadow the `threads`/`active` globals.
        fn run(n: u16, flag: *const u8) void {
            fired = true;
            saw_threads = n;
            saw_active = flag.*;
        }
    };
    Probe.fired = false;
    reactor_run = &Probe.run;
    defer reactor_run = null;

    try init(8);
    defer deinit();

    // Single-process path: workerStartup runs the reactor inline.
    start(.{ .threads = 3, .workers = 1 });

    try std.testing.expect(Probe.fired);
    try std.testing.expectEqual(@as(u16, 3), Probe.saw_threads);
    // start() marks the engine active before entering the reactor.
    try std.testing.expectEqual(@as(u8, 1), Probe.saw_active);
}

test "expectedConcurrency shorthands" {
    // explicit positive values pass through unchanged
    var t: i16 = 4;
    var w: i16 = 2;
    expectedConcurrency(&t, &w);
    try std.testing.expectEqual(@as(i16, 4), t);
    try std.testing.expectEqual(@as(i16, 2), w);

    // both zero -> smart default; never below 1, workers never exceed threads
    t = 0;
    w = 0;
    expectedConcurrency(&t, &w);
    try std.testing.expect(t >= 1);
    try std.testing.expect(w >= 1);
    try std.testing.expect(w <= t);

    // one negative with the other zero -> mirrors, still clamped to >= 1
    t = -2;
    w = 0;
    expectedConcurrency(&t, &w);
    try std.testing.expect(t >= 1);
    try std.testing.expect(w >= 1);
}

test "start scaffolding (single process)" {
    try init(64);
    defer deinit();

    // workers == 1 takes the single-process path (no fork)
    start(.{ .threads = 2, .workers = 1 });

    try std.testing.expectEqual(@as(u8, 1), @atomicLoad(u8, &active, .acquire));
    try std.testing.expectEqual(true, is_worker); // set by workerStartup
    try std.testing.expectEqual(@as(u16, 1), workers);
    try std.testing.expectEqual(@as(u16, 2), threads);
}

test "stop clears active" {
    try init(8);
    defer deinit();

    start(.{ .threads = 1, .workers = 1 });
    try std.testing.expectEqual(@as(u8, 1), @atomicLoad(u8, &active, .acquire));

    stop();
    try std.testing.expectEqual(@as(u8, 0), @atomicLoad(u8, &active, .acquire));
}
