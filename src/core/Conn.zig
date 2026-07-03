//! A single connection owned by a Loop: protocol dispatch, buffered write
//! queue (copied / caller-owned / file packets, like fio's packet types),
//! sendfile with pread+write fallback, graceful vs forced close, and
//! activity timeouts. All methods must be called on the owning loop thread;
//! cross-thread work goes through Loop.injectConnTask.
const std = @import("std");
const Allocator = std.mem.Allocator;
const os = @import("os.zig");
const ConnTable = @import("ConnTable.zig");
const Loop = @import("Loop.zig");

const Conn = @This();

pub const Handle = ConnTable.Handle;

/// protocol callbacks, dispatched by the loop (never concurrently for the
/// same connection — connections are pinned to one loop thread)
pub const Protocol = struct {
    /// data is available to read
    on_data: *const fn (*Conn) void,
    /// the write queue just drained
    on_ready: ?*const fn (*Conn) void = null,
    /// the engine is shutting down; return true to close immediately
    on_shutdown: ?*const fn (*Conn) bool = null,
    /// the connection is gone (fd closed); free protocol state here
    on_close: *const fn (*Conn) void,
    /// activity timeout expired (send a ping or close)
    on_timeout: ?*const fn (*Conn) void = null,
};

/// Pluggable byte-stream hooks (TLS). When `stream_vt` is null the connection
/// uses raw syscalls (the common, zero-overhead path); a TLS stream swaps in
/// SSL_read/SSL_write and forces the sendfile pread fallback (no kernel
/// sendfile over an encrypted socket). `read`/`write` share `Conn`'s raw
/// semantics: read -> ReadResult; write -> bytes accepted (0 = would block).
pub const StreamVTable = struct {
    read: *const fn (ctx: *anyopaque, fd: os.fd_t, buf: []u8) ReadResult,
    write: *const fn (ctx: *anyopaque, fd: os.fd_t, data: []const u8) error{Closed}!usize,
    deinit: *const fn (ctx: *anyopaque) void,
};

const Packet = struct {
    data: union(enum) {
        /// engine-owned copy (freed with the loop allocator)
        copy: []u8,
        /// caller-owned buffer with a deallocation callback
        owned: struct {
            buf: []const u8,
            dealloc: *const fn (?*anyopaque, []const u8) void,
            ctx: ?*anyopaque,
        },
        /// borrowed static memory (never freed)
        static: []const u8,
        /// stream from a file descriptor (closed when finished)
        file: struct {
            fd: os.fd_t,
            offset: u64,
            remaining: u64,
        },
    },
    sent: usize = 0,
    node: std.DoublyLinkedList.Node = .{},
};

loop_allocator: Allocator,
loop: *Loop,
fd: os.fd_t,
handle: Handle,
protocol: *const Protocol,
udata: ?*anyopaque = null,

/// optional TLS (or other) byte-stream hooks; null = raw syscalls
stream_ctx: ?*anyopaque = null,
stream_vt: ?*const StreamVTable = null,

write_queue: std.DoublyLinkedList = .{},
queued_packets: usize = 0,

/// activity timeout in seconds (0 = none) + last-activity stamp
timeout_sec: u8 = 0,
last_active: u64 = 0,

/// close after the write queue drains
close_when_drained: bool = false,
/// fd already closed / slot freed (guards double close)
closed: bool = false,
/// membership in the loop's reap list
reap_node: std.DoublyLinkedList.Node = .{},
reap_linked: bool = false,

/// scratch for the darwin sendfile fallback
const file_chunk = 65536;

// ---------------------------------------------------------------------------
// reading
// ---------------------------------------------------------------------------

pub const ReadResult = union(enum) {
    /// bytes read (0 never appears here)
    data: usize,
    /// no more data available right now
    would_block,
    /// peer closed (EOF or reset)
    closed,
};

pub fn read(self: *Conn, buf: []u8) ReadResult {
    if (self.closed) return .closed;
    if (self.stream_vt) |vt| return vt.read(self.stream_ctx.?, self.fd, buf);
    const n = os.read(self.fd, buf) catch |err| switch (err) {
        error.WouldBlock, error.Interrupted => return .would_block,
        else => return .closed,
    };
    if (n == 0) return .closed;
    return .{ .data = n };
}

// ---------------------------------------------------------------------------
// writing
// ---------------------------------------------------------------------------

pub const WriteError = error{ Closed, OutOfMemory };

/// copies `data` into the engine and queues it (fio_write semantics)
pub fn writeCopy(self: *Conn, data: []const u8) WriteError!void {
    if (self.closed or self.close_when_drained) return error.Closed;
    // fast path: empty queue, try writing straight through
    var start: usize = 0;
    if (self.write_queue.first == null) {
        start = self.writeRaw(data) catch {
            self.scheduleClose();
            return error.Closed;
        };
        if (start == data.len) return;
    }
    const copy = try self.loop_allocator.dupe(u8, data[start..]);
    errdefer self.loop_allocator.free(copy);
    try self.pushPacket(.{ .data = .{ .copy = copy } });
}

/// queues a caller-owned buffer; dealloc(ctx, buf) runs when finished
pub fn writeOwned(self: *Conn, buf: []const u8, dealloc: *const fn (?*anyopaque, []const u8) void, ctx: ?*anyopaque) WriteError!void {
    if (self.closed or self.close_when_drained) {
        dealloc(ctx, buf);
        return error.Closed;
    }
    self.pushPacket(.{ .data = .{ .owned = .{ .buf = buf, .dealloc = dealloc, .ctx = ctx } } }) catch |err| {
        dealloc(ctx, buf);
        return err;
    };
    self.flush();
}

/// queues static (never-freed) memory
pub fn writeStatic(self: *Conn, buf: []const u8) WriteError!void {
    if (self.closed or self.close_when_drained) return error.Closed;
    var start: usize = 0;
    if (self.write_queue.first == null) {
        start = self.writeRaw(buf) catch {
            self.scheduleClose();
            return error.Closed;
        };
        if (start == buf.len) return;
    }
    try self.pushPacket(.{ .data = .{ .static = buf[start..] } });
}

/// queues `length` bytes of `fd` starting at `offset`; the engine closes
/// the fd when done (fio_sendfile semantics)
pub fn writeFile(self: *Conn, fd: os.fd_t, offset: u64, length: u64) WriteError!void {
    if (self.closed or self.close_when_drained) {
        os.close(fd);
        return error.Closed;
    }
    self.pushPacket(.{ .data = .{ .file = .{ .fd = fd, .offset = offset, .remaining = length } } }) catch |err| {
        os.close(fd);
        return err;
    };
    self.flush();
}

pub fn pendingWrites(self: *const Conn) usize {
    return self.queued_packets;
}

fn pushPacket(self: *Conn, packet: Packet) WriteError!void {
    const p = try self.loop_allocator.create(Packet);
    p.* = packet;
    self.write_queue.append(&p.node);
    self.queued_packets += 1;
}

/// raw nonblocking write loop; returns bytes accepted (may be short)
fn writeRaw(self: *Conn, data: []const u8) !usize {
    if (self.stream_vt) |vt| {
        var sent: usize = 0;
        while (sent < data.len) {
            const n = vt.write(self.stream_ctx.?, self.fd, data[sent..]) catch |err| {
                if (sent > 0) return sent; // report progress; surface error next call
                return err;
            };
            if (n == 0) return sent; // WANT_READ/WANT_WRITE -> retry later
            sent += n;
        }
        return sent;
    }
    var sent: usize = 0;
    while (sent < data.len) {
        const n = os.write(self.fd, data[sent..]) catch |err| switch (err) {
            error.WouldBlock => return sent,
            error.Interrupted => continue,
            else => return err,
        };
        if (n == 0) return sent;
        sent += n;
    }
    return sent;
}

/// drains as much of the write queue as the socket accepts. Returns true
/// when the queue became empty. Fires on_ready on the empty transition and
/// completes a pending graceful close.
pub fn flush(self: *Conn) void {
    if (self.closed) return;
    const had_packets = self.write_queue.first != null;
    while (self.write_queue.first) |node| {
        const p: *Packet = @fieldParentPtr("node", node);
        switch (p.data) {
            .file => |*f| {
                if (!self.flushFile(f)) return; // blocked or failed
            },
            inline .copy, .static => |buf| {
                const rest: []const u8 = buf[p.sent..];
                const n = self.writeRaw(rest) catch {
                    self.scheduleClose();
                    return;
                };
                p.sent += n;
                if (p.sent < bufLen(p)) return; // socket full
            },
            .owned => |o| {
                const rest = o.buf[p.sent..];
                const n = self.writeRaw(rest) catch {
                    self.scheduleClose();
                    return;
                };
                p.sent += n;
                if (p.sent < o.buf.len) return;
            },
        }
        self.popPacket(node);
    }
    if (had_packets and self.write_queue.first == null) {
        if (self.protocol.on_ready) |on_ready| on_ready(self);
    }
    if (self.close_when_drained and self.write_queue.first == null) {
        self.scheduleClose();
    }
}

fn bufLen(p: *Packet) usize {
    return switch (p.data) {
        .copy => |b| b.len,
        .static => |b| b.len,
        .owned => |o| o.buf.len,
        .file => unreachable,
    };
}

/// returns true when the file packet completed, false when blocked/closed
fn flushFile(self: *Conn, f: *@FieldType(@FieldType(Packet, "data"), "file")) bool {
    // no kernel sendfile over an encrypted stream: pread + SSL_write instead
    if (self.stream_vt != null) {
        while (f.remaining > 0) {
            if (!self.flushFileFallback(f)) return false;
        }
        return true;
    }
    while (f.remaining > 0) {
        const want: usize = @intCast(@min(f.remaining, 1 << 20));
        if (os.sendFile(self.fd, f.fd, f.offset, want)) |n| {
            if (n == 0) break;
            f.offset += n;
            f.remaining -= n;
            continue;
        } else |err| switch (err) {
            error.WouldBlock => return false,
            error.Unexpected, error.InvalidArgument, error.Unseekable => {
                // pread+write fallback (TLS streams and darwin land here too)
                if (!self.flushFileFallback(f)) return false;
                continue;
            },
            else => {
                self.scheduleClose();
                return false;
            },
        }
    }
    return true;
}

fn flushFileFallback(self: *Conn, f: *@FieldType(@FieldType(Packet, "data"), "file")) bool {
    var chunk: [file_chunk]u8 = undefined;
    const want: usize = @intCast(@min(f.remaining, chunk.len));
    const got = os.pread(f.fd, chunk[0..want], f.offset) catch {
        self.scheduleClose();
        return false;
    };
    if (got == 0) {
        f.remaining = 0; // truncated file: stop
        return true;
    }
    const sent = self.writeRaw(chunk[0..got]) catch {
        self.scheduleClose();
        return false;
    };
    f.offset += sent;
    f.remaining -= sent;
    if (sent < got) return false; // socket full
    return true;
}

fn popPacket(self: *Conn, node: *std.DoublyLinkedList.Node) void {
    const p: *Packet = @fieldParentPtr("node", node);
    self.write_queue.remove(node);
    self.queued_packets -= 1;
    switch (p.data) {
        .copy => |b| self.loop_allocator.free(b),
        .owned => |o| o.dealloc(o.ctx, o.buf),
        .static => {},
        .file => |f| os.close(f.fd),
    }
    self.loop_allocator.destroy(p);
}

// ---------------------------------------------------------------------------
// closing
// ---------------------------------------------------------------------------

/// graceful: close once the write queue drains (fio_close)
pub fn close(self: *Conn) void {
    if (self.closed) return;
    if (self.write_queue.first == null) {
        self.scheduleClose();
        return;
    }
    self.close_when_drained = true;
}

/// immediate close, dropping queued writes (fio_force_close)
pub fn forceClose(self: *Conn) void {
    self.scheduleClose();
}

pub fn isClosed(self: *const Conn) bool {
    return self.closed;
}

pub fn touch(self: *Conn, now_sec: u64) void {
    self.last_active = now_sec;
}

fn scheduleClose(self: *Conn) void {
    if (self.closed) return;
    self.closed = true;
    self.loop.enqueueReap(self);
}

/// reaps resources; called only by the owning loop
pub fn deinitAndFree(self: *Conn) void {
    while (self.write_queue.first) |node| self.popPacket(node);
    // TLS: SSL_shutdown + SSL_free before closing the fd (BIO is NOCLOSE)
    if (self.stream_vt) |vt| vt.deinit(self.stream_ctx.?);
    os.close(self.fd);
    self.protocol.on_close(self);
    self.loop_allocator.destroy(self);
}
