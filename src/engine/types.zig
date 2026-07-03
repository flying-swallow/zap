//! Backend-neutral leaf types shared by the public API and both engine
//! backends (facilio C / native Zig). Moved out of request.zig so that
//! backends can produce these shapes without importing the public Request.
//!
//! request.zig re-exports all of these 1:1, so user code keeps referring to
//! `zap.Request.HttpParam` etc. unchanged.
const std = @import("std");
const Allocator = std.mem.Allocator;
const engine = @import("../engine.zig");

pub const HttpError = error{
    HttpSendBody,
    HttpSetContentType,
    HttpSetHeader,
    HttpParseBody,
    HttpIterParams,
    SetCookie,
    SendFile,
};

/// Key value pair of strings from HTTP parameters
pub const HttpParamStrKV = struct {
    key: []const u8,
    value: []const u8,
};

/// List of key value pairs of Http param strings.
pub const HttpParamStrKVList = struct {
    items: []HttpParamStrKV,
    allocator: Allocator,

    pub fn deinit(self: *HttpParamStrKVList) void {
        for (self.items) |item| {
            self.allocator.free(item.key);
            self.allocator.free(item.value);
        }
        self.allocator.free(self.items);
    }
};

/// List of key value pairs of Http params (might be of different types).
pub const HttpParamKVList = struct {
    items: []HttpParamKV,
    allocator: Allocator,
    pub fn deinit(self: *HttpParamKVList) void {
        for (self.items) |*item| {
            self.allocator.free(item.key);
            if (item.value) |*v| {
                v.free(self.allocator);
            }
        }
        self.allocator.free(self.items);
    }
};

/// Enum for HttpParam tagged union
pub const HttpParamValueType = enum {
    // Null,
    Bool,
    Int,
    Float,
    String,
    Unsupported,
    Hash_Binfile,
    Array_Binfile,
};

/// Tagged union holding a typed Http param
pub const HttpParam = union(HttpParamValueType) {
    Bool: bool,
    Int: isize,
    Float: f64,
    /// we don't do writable strings here
    String: []const u8,
    /// value will always be null
    Unsupported: ?void,
    /// we assume hashes are because of file transmissions
    Hash_Binfile: HttpParamBinaryFile,
    /// value will always be null
    Array_Binfile: std.ArrayList(HttpParamBinaryFile),

    pub fn free(self: *HttpParam, alloc: Allocator) void {
        switch (self.*) {
            .String => |s| alloc.free(s),
            .Array_Binfile => |*a| {
                a.deinit(alloc);
            },
            else => {
                // nothing to free
            },
        }
    }
};

/// Key value pair of one typed Http param
pub const HttpParamKV = struct {
    key: []const u8,
    value: ?HttpParam,
};

/// Struct representing an uploaded file.
pub const HttpParamBinaryFile = struct {
    ///  file contents
    data: ?[]const u8 = null,
    /// mimetype
    mimetype: ?[]const u8 = null,
    /// filename
    filename: ?[]const u8 = null,

    /// format function for printing file upload data
    pub fn format(value: HttpParamBinaryFile, comptime _: []const u8, _: std.fmt.FormatOptions, writer: anytype) !void {
        const d = value.data orelse "\\0";
        const m = value.mimetype orelse "null";
        const f = value.filename orelse "null";
        return writer.print("<{s} ({s}): {any}>", .{ f, m, d });
    }
};

pub const CookieSameSite = enum(u8) { Default, Lax, Strict, None };

/// Args for setting a cookie
pub const CookieArgs = struct {
    name: []const u8,
    value: []const u8,
    domain: ?[]const u8 = null,
    path: ?[]const u8 = null,
    /// max age in seconds. 0 -> session
    max_age_s: c_int = 0,
    secure: bool = true,
    http_only: bool = true,
    partitioned: bool = false,
    same_site: CookieSameSite = .Default,
};

pub const HttpHeaderCommon = enum(usize) {
    /// Represents the HTTP Header "Accept".
    accept,
    /// Represents the HTTP Header "Cache-Control".
    cache_control,
    /// Represents the HTTP Header "Connection".
    connection,
    /// Represents the HTTP Header "Content-Encoding".
    content_encoding,
    /// Represents the HTTP Header "Content-Length".
    content_length,
    /// Represents the HTTP Header "Content-Range".
    content_range,
    /// Represents the HTTP Header "Content-Type".
    content_type,
    /// Represents the HTTP Header "Cookie".
    cookie,
    /// Represents the HTTP Header "Date".
    date,
    /// Represents the HTTP Header "Etag".
    etag,
    /// Represents the HTTP Header "Host".
    host,
    /// Represents the HTTP Header "Last-Modified".
    last_modified,
    /// Represents the HTTP Header "Origin".
    origin,
    /// Represents the HTTP Header "Set-Cookie".
    set_cookie,
    /// Represents the HTTP Header "Upgrade".
    upgrade,
};

/// Non-owning string slice used at API boundaries (facil.io's
/// `fio_str_info_s`). Aliased to the C struct while the facilio backend
/// exists so user code typed against `zap.fio.fio_str_info_s` compiles
/// unchanged; the native definition is layout-identical.
pub const StrInfo = if (engine.kind == .facilio)
    @import("../fio.zig").fio_str_info_s
else
    extern struct {
        capa: usize,
        len: usize,
        data: [*c]u8,
    };

/// Channel-name match function for pub/sub pattern subscriptions
/// (was `fio.fio_match_fn`).
pub const MatchFn = ?*const fn (StrInfo, StrInfo) callconv(.c) c_int;

/// Arguments for zap.start() (was `fio.fio_start_args`).
pub const StartArgs = extern struct {
    /// The number of threads to run in the thread pool.
    threads: i16 = 0,
    /// The number of worker processes to run (in addition to a root process)
    ///
    /// This invokes facil.io's cluster mode, where a crashed worker will be
    /// automatically re-spawned and "hot restart" is enabled (using the USR1
    /// signal). NOTE: worker processes are a facil.io-backend feature; the
    /// native backend runs a single process.
    workers: i16 = 0,
};

pub const ListenError = error{
    AlreadyListening,
    ListenError,
};
