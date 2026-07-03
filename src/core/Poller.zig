//! Comptime epoll/kqueue poller for the native engine loops.
//!
//! Connections are registered edge-triggered for read+write+hup with a
//! caller-supplied u64 tag (the connection handle); the loop's wakeup
//! channel (eventfd on linux, EVFILT_USER on kqueue) is folded in as a
//! reserved tag. Edge semantics: consumers must read/write until
//! WouldBlock, or reschedule themselves via the loop injector.
const std = @import("std");
const builtin = @import("builtin");
const os = @import("os.zig");

const is_linux = builtin.os.tag == .linux;
const linux = std.os.linux;
const c = std.c;

const Poller = @This();

pub const wakeup_tag: u64 = std.math.maxInt(u64);

pub const Event = struct {
    tag: u64,
    readable: bool = false,
    writable: bool = false,
    hangup: bool = false,
    is_wakeup: bool = false,
};

poll_fd: os.fd_t,
wake_fd: os.fd_t, // eventfd (linux); unused on kqueue (EVFILT_USER)

pub fn init() !Poller {
    if (is_linux) {
        const epfd_rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
        const signed: isize = @bitCast(epfd_rc);
        if (signed < 0) return error.Unexpected;
        const epfd: os.fd_t = @intCast(epfd_rc);
        errdefer os.close(epfd);
        const efd_rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        const esigned: isize = @bitCast(efd_rc);
        if (esigned < 0) return error.Unexpected;
        const efd: os.fd_t = @intCast(efd_rc);
        var ev = linux.epoll_event{
            .events = linux.EPOLL.IN,
            .data = .{ .u64 = wakeup_tag },
        };
        _ = linux.epoll_ctl(epfd, linux.EPOLL.CTL_ADD, efd, &ev);
        return .{ .poll_fd = epfd, .wake_fd = efd };
    } else {
        const kq = c.kqueue();
        if (kq < 0) return error.Unexpected;
        const kqfd: os.fd_t = @intCast(kq);
        // register the user wakeup event
        var kev = [1]c.Kevent{.{
            .ident = 0,
            .filter = c.EVFILT.USER,
            .flags = c.EV.ADD | c.EV.CLEAR,
            .fflags = 0,
            .data = 0,
            .udata = wakeup_tag,
        }};
        var no_events: [0]c.Kevent = .{};
        _ = c.kevent(kqfd, &kev, 1, &no_events, 0, null);
        return .{ .poll_fd = kqfd, .wake_fd = -1 };
    }
}

pub fn deinit(self: *Poller) void {
    os.close(self.poll_fd);
    if (is_linux) os.close(self.wake_fd);
    self.* = undefined;
}

/// registers a connection fd, edge-triggered read+write+hup
pub fn add(self: *Poller, fd: os.fd_t, tag: u64) !void {
    if (is_linux) {
        var ev = linux.epoll_event{
            .events = linux.EPOLL.IN | linux.EPOLL.OUT | linux.EPOLL.RDHUP | linux.EPOLL.ET,
            .data = .{ .u64 = tag },
        };
        const rc = linux.epoll_ctl(self.poll_fd, linux.EPOLL.CTL_ADD, fd, &ev);
        const signed: isize = @bitCast(rc);
        if (signed < 0) return error.Unexpected;
    } else {
        var kevs = [2]c.Kevent{ .{
            .ident = @intCast(fd),
            .filter = c.EVFILT.READ,
            .flags = c.EV.ADD | c.EV.CLEAR,
            .fflags = 0,
            .data = 0,
            .udata = tag,
        }, .{
            .ident = @intCast(fd),
            .filter = c.EVFILT.WRITE,
            .flags = c.EV.ADD | c.EV.CLEAR,
            .fflags = 0,
            .data = 0,
            .udata = tag,
        } };
        var no_events: [0]c.Kevent = .{};
        if (c.kevent(self.poll_fd, &kevs, 2, &no_events, 0, null) < 0) return error.Unexpected;
    }
}

/// registers a listener fd, read-only. On linux uses level-triggered +
/// EPOLLEXCLUSIVE so multiple loops can share the listener without
/// thundering herds; on kqueue the caller should register on one loop only.
pub fn addListener(self: *Poller, fd: os.fd_t, tag: u64) !void {
    if (is_linux) {
        var ev = linux.epoll_event{
            .events = linux.EPOLL.IN | linux.EPOLL.EXCLUSIVE,
            .data = .{ .u64 = tag },
        };
        const rc = linux.epoll_ctl(self.poll_fd, linux.EPOLL.CTL_ADD, fd, &ev);
        const signed: isize = @bitCast(rc);
        if (signed < 0) return error.Unexpected;
    } else {
        var kevs = [1]c.Kevent{.{
            .ident = @intCast(fd),
            .filter = c.EVFILT.READ,
            .flags = c.EV.ADD,
            .fflags = 0,
            .data = 0,
            .udata = tag,
        }};
        var no_events: [0]c.Kevent = .{};
        if (c.kevent(self.poll_fd, &kevs, 1, &no_events, 0, null) < 0) return error.Unexpected;
    }
}

/// removes an fd (close() also removes it implicitly; this is for
/// detach-without-close, e.g. protocol handoff between loops)
pub fn remove(self: *Poller, fd: os.fd_t) void {
    if (is_linux) {
        _ = linux.epoll_ctl(self.poll_fd, linux.EPOLL.CTL_DEL, fd, null);
    } else {
        var kevs = [2]c.Kevent{ .{
            .ident = @intCast(fd),
            .filter = c.EVFILT.READ,
            .flags = c.EV.DELETE,
            .fflags = 0,
            .data = 0,
            .udata = 0,
        }, .{
            .ident = @intCast(fd),
            .filter = c.EVFILT.WRITE,
            .flags = c.EV.DELETE,
            .fflags = 0,
            .data = 0,
            .udata = 0,
        } };
        var no_events: [0]c.Kevent = .{};
        _ = c.kevent(self.poll_fd, &kevs, 2, &no_events, 0, null);
    }
}

/// wakes the loop from another thread
pub fn wake(self: *Poller) void {
    if (is_linux) {
        const one: u64 = 1;
        _ = linux.write(self.wake_fd, @ptrCast(&one), 8);
    } else {
        var kev = [1]c.Kevent{.{
            .ident = 0,
            .filter = c.EVFILT.USER,
            .flags = 0,
            .fflags = c.NOTE.TRIGGER,
            .data = 0,
            .udata = wakeup_tag,
        }};
        var no_events: [0]c.Kevent = .{};
        _ = c.kevent(self.poll_fd, &kev, 1, &no_events, 0, null);
    }
}

/// blocks up to timeout_ms; fills `out` and returns the number of events.
/// Wakeup events are drained and flagged (`is_wakeup`).
pub fn wait(self: *Poller, out: []Event, timeout_ms: i32) usize {
    if (is_linux) {
        var evs: [64]linux.epoll_event = undefined;
        const max: u32 = @intCast(@min(evs.len, out.len));
        const rc = linux.epoll_wait(self.poll_fd, &evs, max, timeout_ms);
        const signed: isize = @bitCast(rc);
        if (signed <= 0) return 0;
        const n: usize = @intCast(rc);
        var count: usize = 0;
        for (evs[0..n]) |ev| {
            if (ev.data.u64 == wakeup_tag) {
                var buf: u64 = 0;
                _ = linux.read(self.wake_fd, @ptrCast(&buf), 8);
                out[count] = .{ .tag = wakeup_tag, .is_wakeup = true };
                count += 1;
                continue;
            }
            out[count] = .{
                .tag = ev.data.u64,
                .readable = ev.events & (linux.EPOLL.IN | linux.EPOLL.RDHUP) != 0,
                .writable = ev.events & linux.EPOLL.OUT != 0,
                .hangup = ev.events & (linux.EPOLL.HUP | linux.EPOLL.ERR) != 0,
            };
            count += 1;
        }
        return count;
    } else {
        var kevs: [64]c.Kevent = undefined;
        const max: c_int = @intCast(@min(kevs.len, out.len));
        var ts: c.timespec = .{
            .sec = @intCast(@divTrunc(@max(timeout_ms, 0), 1000)),
            .nsec = @intCast(@mod(@max(timeout_ms, 0), 1000) * 1_000_000),
        };
        var no_changes: [0]c.Kevent = .{};
        const n = c.kevent(self.poll_fd, &no_changes, 0, &kevs, max, if (timeout_ms < 0) null else &ts);
        if (n <= 0) return 0;
        var count: usize = 0;
        for (kevs[0..@intCast(n)]) |kev| {
            if (kev.filter == c.EVFILT.USER) {
                out[count] = .{ .tag = wakeup_tag, .is_wakeup = true };
                count += 1;
                continue;
            }
            out[count] = .{
                .tag = @intCast(kev.udata),
                .readable = kev.filter == c.EVFILT.READ,
                .writable = kev.filter == c.EVFILT.WRITE,
                .hangup = kev.flags & c.EV.EOF != 0 and kev.filter == c.EVFILT.READ,
            };
            count += 1;
        }
        return count;
    }
}
