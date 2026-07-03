//! Bridges an OpenSSL server session onto `core.Conn`'s stream vtable: the
//! connection's read/write route through SSL_read/SSL_write, and the sendfile
//! path is forced onto the pread fallback (no kernel sendfile over TLS). The
//! TLS handshake is driven transparently — the first SSL_read (accept state)
//! performs it, surfacing WANT_READ/WANT_WRITE as `would_block`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Conn = @import("../core/Conn.zig");
const os = @import("../core/os.zig");
const openssl = @import("openssl.zig");

pub const Context = openssl.Context;

fn streamRead(ctx: *anyopaque, fd: os.fd_t, buf: []u8) Conn.ReadResult {
    _ = fd; // the SSL session already owns the fd
    const sess: *openssl.Session = @ptrCast(@alignCast(ctx));
    return switch (sess.read(buf)) {
        .data => |n| .{ .data = n },
        .want_io => .would_block,
        .closed => .closed,
    };
}

fn streamWrite(ctx: *anyopaque, fd: os.fd_t, data: []const u8) error{Closed}!usize {
    _ = fd;
    const sess: *openssl.Session = @ptrCast(@alignCast(ctx));
    return sess.write(data);
}

fn streamDeinit(ctx: *anyopaque) void {
    const sess: *openssl.Session = @ptrCast(@alignCast(ctx));
    sess.deinit();
}

const vtable = Conn.StreamVTable{
    .read = streamRead,
    .write = streamWrite,
    .deinit = streamDeinit,
};

/// Wraps `conn` in a server-side TLS session created from `ctx`. After this,
/// every read/write on the connection is encrypted. Called right after the
/// connection is attached to the loop, before any protocol I/O.
pub fn attachServer(conn: *Conn, ctx: *Context, allocator: Allocator) !void {
    const sess = try openssl.Session.accept(allocator, ctx, @intCast(conn.fd));
    conn.stream_ctx = sess;
    conn.stream_vt = &vtable;
}
