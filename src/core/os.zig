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
    if (rc < 0) return errnoToError(c._errno().*);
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
