//! Thin OS wrappers for the native engine core.
//!
//! Zig master's `std.posix` no longer exposes most file/socket syscalls
//! (they moved behind `std.Io`); the engine deliberately stays off `std.Io`
//! in the hot path (see doc/native-backend.md), so this module wraps the
//! raw primitives directly: `std.os.linux` syscalls on Linux, libc via
//! `std.c` elsewhere (macOS/BSD). Extended with socket/event primitives as
//! the reactor needs them.
const std = @import("std");
const builtin = @import("builtin");

pub const fd_t = std.posix.fd_t;
const is_linux = builtin.os.tag == .linux;
const linux = std.os.linux;
const c = std.c;

pub const Error = error{ AccessDenied, WouldBlock, BadFd, PathAlreadyExists, FileNotFound, NoSpaceLeft, DiskQuota, FileTooBig, Interrupted, InvalidArgument, IsDir, TooManyOpenFiles, NoDevice, NotDir, Unseekable, BrokenPipe, Unexpected };

fn errnoToError(e: anytype) Error {
    return switch (e) {
        .ACCES, .PERM => error.AccessDenied,
        .AGAIN => error.WouldBlock,
        .BADF => error.BadFd,
        .EXIST => error.PathAlreadyExists,
        .NOENT => error.FileNotFound,
        .NOSPC => error.NoSpaceLeft,
        .DQUOT => error.DiskQuota,
        .FBIG => error.FileTooBig,
        .INTR => error.Interrupted,
        .INVAL => error.InvalidArgument,
        .ISDIR => error.IsDir,
        .MFILE, .NFILE => error.TooManyOpenFiles,
        .NODEV, .NXIO => error.NoDevice,
        .NOTDIR => error.NotDir,
        .SPIPE => error.Unseekable,
        .PIPE => error.BrokenPipe,
        else => error.Unexpected,
    };
}

/// interprets a linux syscall return, mapping errno to Error
fn linuxRet(rc: usize) Error!usize {
    const signed: isize = @bitCast(rc);
    if (signed < 0 and signed >= -4096) return errnoToError(linux.errno(rc));
    return rc;
}

fn cRet(rc: isize) Error!usize {
    if (rc < 0) return errnoToError(@as(c.E, @enumFromInt(c._errno().*)));
    return @intCast(rc);
}

pub const OpenFlags = struct {
    read: bool = true,
    write: bool = false,
    create: bool = false,
    exclusive: bool = false,
    truncate: bool = false,
};

pub fn open(path: [*:0]const u8, flags: OpenFlags, mode: u32) Error!fd_t {
    if (is_linux) {
        var o: linux.O = .{ .ACCMODE = if (flags.write) .RDWR else .RDONLY };
        o.CREAT = flags.create;
        o.EXCL = flags.exclusive;
        o.TRUNC = flags.truncate;
        o.CLOEXEC = true;
        const rc = try linuxRet(linux.openat(linux.AT.FDCWD, path, o, mode));
        return @intCast(rc);
    } else {
        var o: c.O = .{ .ACCMODE = if (flags.write) .RDWR else .RDONLY };
        o.CREAT = flags.create;
        o.EXCL = flags.exclusive;
        o.TRUNC = flags.truncate;
        o.CLOEXEC = true;
        const rc = c.open(path, o, mode);
        return @intCast(try cRet(rc));
    }
}

pub fn unlink(path: [*:0]const u8) Error!void {
    if (is_linux) {
        _ = try linuxRet(linux.unlinkat(linux.AT.FDCWD, path, 0));
    } else {
        _ = try cRet(c.unlink(path));
    }
}

pub fn close(fd: fd_t) void {
    if (is_linux) {
        _ = linux.close(fd);
    } else {
        _ = c.close(fd);
    }
}

pub fn pread(fd: fd_t, buf: []u8, offset: u64) Error!usize {
    if (is_linux) {
        return try linuxRet(linux.pread(fd, buf.ptr, buf.len, @bitCast(offset)));
    } else {
        return try cRet(c.pread(fd, buf.ptr, buf.len, @bitCast(offset)));
    }
}

pub fn pwrite(fd: fd_t, buf: []const u8, offset: u64) Error!usize {
    if (is_linux) {
        return try linuxRet(linux.pwrite(fd, buf.ptr, buf.len, @bitCast(offset)));
    } else {
        return try cRet(c.pwrite(fd, buf.ptr, buf.len, @bitCast(offset)));
    }
}

pub const Stat = struct {
    size: u64,
    mtime_sec: i64,
    is_file: bool,
};

/// follows symlinks (like C's stat); is_file covers regular files
pub fn stat(path: [*:0]const u8) Error!Stat {
    if (is_linux) {
        var stx: linux.Statx = undefined;
        _ = try linuxRet(linux.statx(
            linux.AT.FDCWD,
            path,
            0, // follow symlinks
            .{ .TYPE = true, .SIZE = true, .MTIME = true },
            &stx,
        ));
        return .{
            .size = stx.size,
            .mtime_sec = stx.mtime.sec,
            .is_file = linux.S.ISREG(stx.mode) or linux.S.ISLNK(stx.mode),
        };
    } else {
        var st: c.Stat = undefined;
        _ = try cRet(c.fstatat(c.AT.FDCWD, path, &st, 0));
        return .{
            .size = @intCast(@max(st.size, 0)),
            .mtime_sec = st.mtime().sec,
            .is_file = c.S.ISREG(st.mode) or c.S.ISLNK(st.mode),
        };
    }
}

pub fn mkdir(path: [*:0]const u8, mode: u32) Error!void {
    if (is_linux) {
        _ = try linuxRet(linux.mkdirat(linux.AT.FDCWD, path, mode));
    } else {
        _ = try cRet(c.mkdir(path, @intCast(mode)));
    }
}

pub fn rmdir(path: [*:0]const u8) Error!void {
    if (is_linux) {
        _ = try linuxRet(linux.unlinkat(linux.AT.FDCWD, path, linux.AT.REMOVEDIR));
    } else {
        _ = try cRet(c.rmdir(path));
    }
}

pub fn read(fd: fd_t, buf: []u8) Error!usize {
    if (is_linux) {
        return try linuxRet(linux.read(fd, buf.ptr, buf.len));
    } else {
        return try cRet(c.read(fd, buf.ptr, buf.len));
    }
}

pub fn write(fd: fd_t, buf: []const u8) Error!usize {
    if (is_linux) {
        return try linuxRet(linux.write(fd, buf.ptr, buf.len));
    } else {
        return try cRet(c.write(fd, buf.ptr, buf.len));
    }
}

// ---------------------------------------------------------------------------
// sockets
// ---------------------------------------------------------------------------

/// parses a dotted-quad IPv4 address; null on failure
pub fn parseIp4(s: []const u8) ?u32 {
    var out: u32 = 0;
    var it = std.mem.splitScalar(u8, s, '.');
    var parts: usize = 0;
    while (it.next()) |part| {
        const v = std.fmt.parseInt(u8, part, 10) catch return null;
        out = (out << 8) | v;
        parts += 1;
    }
    if (parts != 4) return null;
    return out;
}

/// nonblocking, cloexec TCP listener on addr4 (host order; 0 = INADDR_ANY)
pub fn tcpListen(addr4: u32, port: u16, backlog: u32, reuseport: bool) Error!fd_t {
    const sa = std.posix.sockaddr.in{
        .family = AF_INET,
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, addr4),
        .zero = @splat(0),
    };
    if (is_linux) {
        const fd_rc = try linuxRet(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0));
        const fd: fd_t = @intCast(fd_rc);
        errdefer close(fd);
        var one: c_int = 1;
        _ = try linuxRet(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, @ptrCast(&one), @sizeOf(c_int)));
        if (reuseport)
            _ = try linuxRet(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEPORT, @ptrCast(&one), @sizeOf(c_int)));
        _ = try linuxRet(linux.bind(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa))));
        _ = try linuxRet(linux.listen(fd, backlog));
        return fd;
    } else {
        const fd: fd_t = @intCast(try cRet(c.socket(c.AF.INET, c.SOCK.STREAM, 0)));
        errdefer close(fd);
        try setNonblockCloexec(fd);
        var one: c_int = 1;
        _ = try cRet(c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEADDR, @ptrCast(&one), @sizeOf(c_int)));
        if (reuseport)
            _ = try cRet(c.setsockopt(fd, c.SOL.SOCKET, c.SO.REUSEPORT, @ptrCast(&one), @sizeOf(c_int)));
        _ = try cRet(c.bind(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa))));
        _ = try cRet(c.listen(fd, @intCast(backlog)));
        return fd;
    }
}

const AF_INET: u16 = if (is_linux) linux.AF.INET else c.AF.INET;

/// nonblocking accept; null when no pending connection
pub fn accept(listener: fd_t) Error!?fd_t {
    if (is_linux) {
        const rc = linux.accept4(listener, null, null, linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC);
        const n = linuxRet(rc) catch |err| switch (err) {
            error.WouldBlock, error.Interrupted => return null,
            else => return err,
        };
        return @intCast(n);
    } else {
        const rc = c.accept(listener, null, null);
        const n = cRet(rc) catch |err| switch (err) {
            error.WouldBlock, error.Interrupted => return null,
            else => return err,
        };
        const fd: fd_t = @intCast(n);
        try setNonblockCloexec(fd);
        return fd;
    }
}

pub fn setNonblockCloexec(fd: fd_t) Error!void {
    const F_GETFL = 3;
    const F_SETFL = 4;
    const F_SETFD = 2;
    const O_NONBLOCK: usize = if (is_linux) 0o4000 else 0x0004;
    if (is_linux) {
        const flags = try linuxRet(linux.fcntl(fd, F_GETFL, 0));
        _ = try linuxRet(linux.fcntl(fd, F_SETFL, flags | O_NONBLOCK));
        _ = try linuxRet(linux.fcntl(fd, F_SETFD, 1)); // FD_CLOEXEC
    } else {
        const flags = try cRet(c.fcntl(fd, F_GETFL, @as(c_int, 0)));
        _ = try cRet(c.fcntl(fd, F_SETFL, @as(c_int, @intCast(@as(usize, @intCast(flags)) | O_NONBLOCK))));
        _ = try cRet(c.fcntl(fd, F_SETFD, @as(c_int, 1)));
    }
}

/// sets TCP_NODELAY + larger buffers on an accepted socket (fio parity)
pub fn tuneAccepted(fd: fd_t) void {
    var one: c_int = 1;
    var bufsize: c_int = 131072;
    if (is_linux) {
        _ = linux.setsockopt(fd, linux.IPPROTO.TCP, linux.TCP.NODELAY, @ptrCast(&one), @sizeOf(c_int));
        _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.SNDBUF, @ptrCast(&bufsize), @sizeOf(c_int));
        _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.RCVBUF, @ptrCast(&bufsize), @sizeOf(c_int));
    } else {
        _ = c.setsockopt(fd, c.IPPROTO.TCP, c.TCP.NODELAY, @ptrCast(&one), @sizeOf(c_int));
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.SNDBUF, @ptrCast(&bufsize), @sizeOf(c_int));
        _ = c.setsockopt(fd, c.SOL.SOCKET, c.SO.RCVBUF, @ptrCast(&bufsize), @sizeOf(c_int));
    }
}

pub fn shutdownWrite(fd: fd_t) void {
    if (is_linux) {
        _ = linux.shutdown(fd, linux.SHUT.WR);
    } else {
        _ = c.shutdown(fd, c.SHUT.WR);
    }
}

/// zero-copy file->socket; returns bytes sent (may be short). On platforms
/// without a usable sendfile the caller falls back to pread+write.
pub fn sendFile(out_fd: fd_t, in_fd: fd_t, offset: u64, count: usize) Error!usize {
    if (is_linux) {
        var off: linux.off_t = @intCast(offset);
        return try linuxRet(linux.sendfile(out_fd, in_fd, &off, count));
    } else {
        return error.Unexpected; // darwin: caller uses the pread+write fallback
    }
}

/// the locally-bound port of a socket (for port-0 test listeners)
pub fn boundPort(fd: fd_t) Error!u16 {
    var sa: std.posix.sockaddr.in = undefined;
    var len: u32 = @sizeOf(@TypeOf(sa));
    if (is_linux) {
        _ = try linuxRet(linux.getsockname(fd, @ptrCast(&sa), &len));
    } else {
        _ = try cRet(c.getsockname(fd, @ptrCast(&sa), &len));
    }
    return std.mem.bigToNative(u16, sa.port);
}

/// BLOCKING IPv4 connect — test helper only
pub fn tcpConnectBlocking(addr4: u32, port: u16) Error!fd_t {
    const sa = std.posix.sockaddr.in{
        .family = AF_INET,
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, addr4),
        .zero = @splat(0),
    };
    if (is_linux) {
        const fd: fd_t = @intCast(try linuxRet(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
        errdefer close(fd);
        _ = try linuxRet(linux.connect(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa))));
        return fd;
    } else {
        const fd: fd_t = @intCast(try cRet(c.socket(c.AF.INET, c.SOCK.STREAM, 0)));
        errdefer close(fd);
        _ = try cRet(c.connect(fd, @ptrCast(&sa), @sizeOf(@TypeOf(sa))));
        return fd;
    }
}

/// monotonic-ish wall clock seconds (for timeouts and the Date header)
pub fn nowSeconds() u64 {
    if (is_linux) {
        var ts: linux.timespec = undefined;
        _ = linux.clock_gettime(.REALTIME, &ts);
        return @intCast(@max(ts.sec, 0));
    } else {
        var ts: c.timespec = undefined;
        _ = c.clock_gettime(c.CLOCK.REALTIME, &ts);
        return @intCast(@max(ts.sec, 0));
    }
}

test "open/write/pread/unlink roundtrip" {
    const path = "/tmp/zap_os_test_file";
    _ = unlink(path) catch {};
    const fd = try open(path, .{ .write = true, .create = true, .exclusive = true }, 0o600);
    defer close(fd);
    try unlink(path);

    var off: u64 = 0;
    const data = "hello, syscall world";
    while (off < data.len) {
        off += try pwrite(fd, data[@intCast(off)..], off);
    }
    var buf: [64]u8 = undefined;
    const n = try pread(fd, &buf, 7);
    try std.testing.expectEqualStrings("syscall world", buf[0..n]);
}
