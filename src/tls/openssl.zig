//! Minimal OpenSSL FFI for the native backend's server-side TLS.
//!
//! Hand-written externs (no cImport) covering exactly what zap's public
//! `Tls` API needs: one SSL_CTX holding the certificate(s), an optional
//! trust/verify list, and a per-connection SSL object driven over the socket
//! fd (`SSL_set_fd`) with non-blocking WANT_READ/WANT_WRITE handling. Multiple
//! certs load into the same context (OpenSSL auto-selects; fio parity). std
//! crypto is used elsewhere; only the TLS record layer needs libssl.
const std = @import("std");
const Allocator = std.mem.Allocator;

// ---------------------------------------------------------------------------
// OpenSSL externs (opaque handles; only the calls zap uses)
// ---------------------------------------------------------------------------

pub const SSL_CTX = opaque {};
pub const SSL = opaque {};
pub const SSL_METHOD = opaque {};

// constants (stable across OpenSSL 1.1/3.x)
const SSL_FILETYPE_PEM: c_int = 1;
const SSL_ERROR_WANT_READ: c_int = 2;
const SSL_ERROR_WANT_WRITE: c_int = 3;
const SSL_VERIFY_PEER: c_int = 0x01;
const SSL_VERIFY_FAIL_IF_NO_PEER_CERT: c_int = 0x02;
// SSL_CTRL_* commands + flags (from openssl/ssl.h, stable ABI)
const SSL_CTRL_OPTIONS: c_int = 32;
const SSL_CTRL_MODE: c_int = 33;
const SSL_CTRL_SET_MIN_PROTO_VERSION: c_int = 123;
const SSL_MODE_ENABLE_PARTIAL_WRITE: c_long = 0x1;
const SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER: c_long = 0x2;
const SSL_OP_NO_COMPRESSION: c_long = 0x00020000;
const TLS1_2_VERSION: c_long = 0x0303;

extern fn TLS_server_method() ?*const SSL_METHOD;
extern fn SSL_CTX_new(method: ?*const SSL_METHOD) ?*SSL_CTX;
extern fn SSL_CTX_free(ctx: ?*SSL_CTX) void;
extern fn SSL_CTX_use_certificate_chain_file(ctx: ?*SSL_CTX, file: [*:0]const u8) c_int;
extern fn SSL_CTX_use_PrivateKey_file(ctx: ?*SSL_CTX, file: [*:0]const u8, type: c_int) c_int;
extern fn SSL_CTX_check_private_key(ctx: ?*const SSL_CTX) c_int;
extern fn SSL_CTX_load_verify_locations(ctx: ?*SSL_CTX, ca_file: ?[*:0]const u8, ca_path: ?[*:0]const u8) c_int;
extern fn SSL_CTX_set_verify(ctx: ?*SSL_CTX, mode: c_int, cb: ?*const anyopaque) void;
extern fn SSL_CTX_ctrl(ctx: ?*SSL_CTX, cmd: c_int, larg: c_long, parg: ?*anyopaque) c_long;
extern fn SSL_CTX_set_default_passwd_cb_userdata(ctx: ?*SSL_CTX, u: ?*anyopaque) void;

extern fn SSL_new(ctx: ?*SSL_CTX) ?*SSL;
extern fn SSL_free(ssl: ?*SSL) void;
extern fn SSL_set_fd(ssl: ?*SSL, fd: c_int) c_int;
extern fn SSL_set_accept_state(ssl: ?*SSL) void;
extern fn SSL_read(ssl: ?*SSL, buf: [*]u8, num: c_int) c_int;
extern fn SSL_write(ssl: ?*SSL, buf: [*]const u8, num: c_int) c_int;
extern fn SSL_get_error(ssl: ?*const SSL, ret: c_int) c_int;
extern fn SSL_shutdown(ssl: ?*SSL) c_int;

/// SSL_CTX_set_mode / set_options / set_min_proto_version are header macros
/// over SSL_CTX_ctrl; bind at that level for a stable ABI. TLS 1.2 minimum +
/// no compression + partial/moving write buffers (fio parity + safety).
fn configureCtx(ctx: *SSL_CTX) void {
    _ = SSL_CTX_ctrl(ctx, SSL_CTRL_MODE, SSL_MODE_ENABLE_PARTIAL_WRITE | SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER, null);
    _ = SSL_CTX_ctrl(ctx, SSL_CTRL_OPTIONS, SSL_OP_NO_COMPRESSION, null);
    _ = SSL_CTX_ctrl(ctx, SSL_CTRL_SET_MIN_PROTO_VERSION, TLS1_2_VERSION, null);
}

// ---------------------------------------------------------------------------
// Context: one SSL_CTX per certificate + SNI selection
// ---------------------------------------------------------------------------

pub const Error = error{
    ContextInit,
    CertLoad,
    KeyLoad,
    TrustLoad,
    OutOfMemory,
};

/// A server TLS configuration wrapping one SSL_CTX. Multiple certificates
/// (`addCert`) are loaded into the same context and OpenSSL auto-selects by
/// key type / SNI — fio parity (fio also uses a single CTX and does not
/// install a manual per-hostname servername callback).
pub const Context = struct {
    allocator: Allocator,
    ctx: *SSL_CTX,

    pub fn init(
        allocator: Allocator,
        server_name: ?[*:0]const u8,
        cert_file: ?[*:0]const u8,
        key_file: ?[*:0]const u8,
        key_password: ?[*:0]const u8,
    ) Error!*Context {
        const self = try allocator.create(Context);
        errdefer allocator.destroy(self);
        const ctx = SSL_CTX_new(TLS_server_method()) orelse return error.ContextInit;
        errdefer SSL_CTX_free(ctx);
        configureCtx(ctx);
        self.* = .{ .allocator = allocator, .ctx = ctx };
        try self.addCert(server_name, cert_file, key_file, key_password);
        return self;
    }

    pub fn deinit(self: *Context) void {
        SSL_CTX_free(self.ctx);
        self.allocator.destroy(self);
    }

    pub fn addCert(
        self: *Context,
        server_name: ?[*:0]const u8,
        cert_file: ?[*:0]const u8,
        key_file: ?[*:0]const u8,
        key_password: ?[*:0]const u8,
    ) Error!void {
        _ = server_name; // certs are auto-selected; no per-name CTX (fio parity)
        if (key_password) |pw| {
            SSL_CTX_set_default_passwd_cb_userdata(self.ctx, @constCast(@ptrCast(pw)));
        }
        if (cert_file) |cf| {
            if (SSL_CTX_use_certificate_chain_file(self.ctx, cf) != 1) return error.CertLoad;
        }
        if (key_file) |kf| {
            if (SSL_CTX_use_PrivateKey_file(self.ctx, kf, SSL_FILETYPE_PEM) != 1) return error.KeyLoad;
            if (SSL_CTX_check_private_key(self.ctx) != 1) return error.KeyLoad;
        }
    }

    pub fn trust(self: *Context, ca_file: [*:0]const u8) Error!void {
        if (SSL_CTX_load_verify_locations(self.ctx, ca_file, null) != 1) return error.TrustLoad;
        SSL_CTX_set_verify(self.ctx, SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT, null);
    }
};

// ---------------------------------------------------------------------------
// Session: per-connection SSL over the socket fd
// ---------------------------------------------------------------------------

pub const Session = struct {
    ssl: *SSL,
    allocator: Allocator,

    pub fn accept(allocator: Allocator, ctx: *Context, fd: c_int) Error!*Session {
        const self = try allocator.create(Session);
        errdefer allocator.destroy(self);
        const ssl = SSL_new(ctx.ctx) orelse return error.ContextInit;
        errdefer SSL_free(ssl);
        if (SSL_set_fd(ssl, fd) != 1) return error.ContextInit;
        SSL_set_accept_state(ssl);
        self.* = .{ .ssl = ssl, .allocator = allocator };
        return self;
    }

    /// Reads into buf. Returns bytes read (>0), or .want_io (retry later),
    /// or .closed (peer/error). Drives the handshake transparently.
    pub fn read(self: *Session, buf: []u8) union(enum) { data: usize, want_io, closed } {
        const rc = SSL_read(self.ssl, buf.ptr, @intCast(@min(buf.len, std.math.maxInt(c_int))));
        if (rc > 0) return .{ .data = @intCast(rc) };
        return switch (SSL_get_error(self.ssl, rc)) {
            SSL_ERROR_WANT_READ, SSL_ERROR_WANT_WRITE => .want_io,
            else => .closed,
        };
    }

    /// Writes data. Returns bytes written (>=0; 0 = would block), or error on
    /// fatal failure.
    pub fn write(self: *Session, data: []const u8) error{Closed}!usize {
        if (data.len == 0) return 0;
        const rc = SSL_write(self.ssl, data.ptr, @intCast(@min(data.len, std.math.maxInt(c_int))));
        if (rc > 0) return @intCast(rc);
        return switch (SSL_get_error(self.ssl, rc)) {
            SSL_ERROR_WANT_READ, SSL_ERROR_WANT_WRITE => 0,
            else => error.Closed,
        };
    }

    pub fn deinit(self: *Session) void {
        _ = SSL_shutdown(self.ssl);
        SSL_free(self.ssl);
        self.allocator.destroy(self);
    }
};
