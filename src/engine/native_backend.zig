//! The native (pure Zig) engine backend: implements the engine seam's decl
//! set (see engine.zig / facil_backend.zig) on top of the native reactor
//! (src/core) and HTTP/1.1 modules (src/http1). No facil.io.
const std = @import("std");
const Allocator = std.mem.Allocator;

const native = @import("../native.zig");
const types = @import("types.zig");
const zap = @import("../zap.zig");
const Logging = @import("../Logging.zig");

const protocol = native.http1.protocol;
const request_data = native.http1.request_data;
const response = native.http1.response;
const body_parser = native.http1.body_parser;
const mime = native.http1.mime;
const Engine = native.Engine;

const HttpError = types.HttpError;
const Value = request_data.Value;

/// module-wide allocator for engine/backends state (mirrors fio's globals)
const gpa: Allocator = std.heap.smp_allocator;

/// The per-request handle: the native HTTP/1 connection (one request is
/// live per connection at a time; pipelined requests run sequentially).
pub const RequestHandle = *protocol.Http1Conn;

/// on_finish handle: nothing native to expose (no example/test reads it)
pub const FinishHandle = ?*anyopaque;

pub const Callbacks = struct {
    on_request: ?*const fn (RequestHandle) void = null,
    on_response: ?*const fn (RequestHandle) void = null,
    on_upgrade: ?*const fn (RequestHandle, target: []const u8) void = null,
    on_finish: ?*const fn (FinishHandle) void = null,
};

// ---------------------------------------------------------------------------
// request-line snapshots
// ---------------------------------------------------------------------------

pub fn getPath(h: RequestHandle) ?[]const u8 {
    return if (h.req.path.len > 0) h.req.path else null;
}

pub fn getQuery(h: RequestHandle) ?[]const u8 {
    return h.req.query;
}

pub fn getBody(h: RequestHandle) ?[]const u8 {
    return h.req.body.materialize(h.a()) catch null;
}

pub fn getMethod(h: RequestHandle) ?[]const u8 {
    return if (h.req.method.len > 0) h.req.method else null;
}

// ---------------------------------------------------------------------------
// status
// ---------------------------------------------------------------------------

pub fn getStatus(h: RequestHandle) usize {
    return h.req.status;
}

pub fn setStatus(h: RequestHandle, status: usize) void {
    h.req.status = status;
}

// ---------------------------------------------------------------------------
// response
// ---------------------------------------------------------------------------

pub fn sendBody(h: RequestHandle, body: []const u8) HttpError!void {
    h.sendBody(body) catch return error.HttpSendBody;
}

pub fn setHeader(h: RequestHandle, name: []const u8, value: []const u8) HttpError!void {
    // http_set_header2 parity: empty name or empty (non-null) value errors
    if (name.len == 0 or value.len == 0) return error.HttpSetHeader;
    h.req.out_headers.add(h.a(), name, value) catch return error.HttpSetHeader;
}

pub fn setCookie(h: RequestHandle, args: types.CookieArgs) HttpError!void {
    const cookie = response.serializeCookie(h.a(), .{
        .name = args.name,
        .value = args.value,
        .domain = args.domain,
        .path = args.path,
        .max_age_s = args.max_age_s,
        .secure = args.secure,
        .http_only = args.http_only,
        .partitioned = args.partitioned,
        .same_site = @enumFromInt(@intFromEnum(args.same_site)),
    }) catch return error.SetCookie;
    h.req.out_headers.add(h.a(), "set-cookie", cookie) catch return error.SetCookie;
}

pub fn sendFile(h: RequestHandle, file_path: []const u8) error{SendFile}!void {
    try h.sendFilePath(file_path);
}

pub fn setContentTypeFromPath(h: RequestHandle) !void {
    const path = h.req.path;
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return error.HttpSetContentType;
    const mt = mimes().find(path[dot + 1 ..]) orelse return error.HttpSetContentType;
    h.req.out_headers.replace(h.a(), "content-type", mt) catch return error.HttpSetContentType;
}

// ---------------------------------------------------------------------------
// incoming headers
// ---------------------------------------------------------------------------

pub fn getHeader(h: RequestHandle, name: []const u8) ?[]const u8 {
    return h.req.headers.get(name);
}

pub fn getHeaderCommon(h: RequestHandle, which: types.HttpHeaderCommon) ?[]const u8 {
    const name = switch (which) {
        .accept => "accept",
        .cache_control => "cache-control",
        .connection => "connection",
        .content_encoding => "content-encoding",
        .content_length => "content-length",
        .content_range => "content-range",
        .content_type => "content-type",
        .cookie => "cookie",
        .date => "date",
        .etag => "etag",
        .host => "host",
        .last_modified => "last-modified",
        .origin => "origin",
        .set_cookie => "set-cookie",
        .upgrade => "upgrade",
    };
    return h.req.headers.get(name);
}

pub fn headersToOwnedList(h: RequestHandle, a: Allocator) !types.HttpParamStrKVList {
    var out = try std.ArrayList(types.HttpParamStrKV).initCapacity(a, h.req.headers.count());
    errdefer {
        for (out.items) |kv| {
            a.free(kv.key);
            a.free(kv.value);
        }
        out.deinit(a);
    }
    for (h.req.headers.entries.items) |*e| {
        try out.append(a, .{
            .key = try a.dupe(u8, e.name),
            .value = try a.dupe(u8, e.first()),
        });
    }
    return .{ .items = try out.toOwnedSlice(a), .allocator = a };
}

// ---------------------------------------------------------------------------
// parsing
// ---------------------------------------------------------------------------

pub fn parseBody(h: RequestHandle) HttpError!void {
    const existed = h.req.params != null;
    if (h.req.params == null) h.req.params = .{};
    const ct = h.req.headers.get("content-type");
    body_parser.parseBody(h.a(), &h.req.params.?, existed, &h.req.body, ct) catch
        return error.HttpParseBody;
}

pub fn parseQuery(h: RequestHandle) void {
    const q = h.req.query orelse return;
    if (h.req.params == null) h.req.params = .{};
    body_parser.parseQuery(h.a(), &h.req.params.?, q) catch {};
}

pub fn parseCookies(h: RequestHandle, url_encoded: bool) void {
    if (h.req.cookies) |*c| {
        if (c.count() > 0) {
            zap.log.warn("(http) attempting to parse cookies more than once.", .{});
            return;
        }
    }
    if (h.req.cookies == null) h.req.cookies = .{};
    body_parser.parseCookies(h.a(), &h.req.cookies.?, &h.req.headers, url_encoded) catch {};
}

// ---------------------------------------------------------------------------
// params / cookies
// ---------------------------------------------------------------------------

pub fn getParamCount(h: RequestHandle) isize {
    const p = h.req.params orelse return 0;
    return @intCast(p.count());
}

pub fn getCookiesCount(h: RequestHandle) isize {
    const c = h.req.cookies orelse return 0;
    return @intCast(c.count());
}

pub fn getParamStr(h: RequestHandle, a: Allocator, name: []const u8) !?[]const u8 {
    const p = h.req.params orelse return null;
    const v = p.get(name) orelse return null;
    return try v.toOwnedString(a);
}

pub fn getCookieStr(h: RequestHandle, a: Allocator, name: []const u8) !?[]const u8 {
    const c = h.req.cookies orelse return null;
    const v = c.get(name) orelse return null;
    return try v.toOwnedString(a);
}

pub fn parametersToOwnedStrList(h: RequestHandle, a: Allocator) anyerror!types.HttpParamStrKVList {
    return valueMapToStrList(h.req.params, a);
}

pub fn parametersToOwnedList(h: RequestHandle, a: Allocator) !types.HttpParamKVList {
    return valueMapToList(h.req.params, a);
}

pub fn cookiesToOwnedStrList(h: RequestHandle, a: Allocator) anyerror!types.HttpParamStrKVList {
    return valueMapToStrList(h.req.cookies, a);
}

pub fn cookiesToOwnedList(h: RequestHandle, a: Allocator) !types.HttpParamKVList {
    return valueMapToList(h.req.cookies, a);
}

fn valueMapToStrList(map: ?request_data.ValueMap, a: Allocator) !types.HttpParamStrKVList {
    var out: std.ArrayList(types.HttpParamStrKV) = .empty;
    errdefer {
        for (out.items) |kv| {
            a.free(kv.key);
            a.free(kv.value);
        }
        out.deinit(a);
    }
    if (map) |m| {
        for (m.map.keys(), m.map.values()) |k, *v| {
            try out.append(a, .{
                .key = try a.dupe(u8, k),
                .value = try v.toOwnedString(a),
            });
        }
    }
    return .{ .items = try out.toOwnedSlice(a), .allocator = a };
}

fn valueMapToList(map: ?request_data.ValueMap, a: Allocator) !types.HttpParamKVList {
    var out: std.ArrayList(types.HttpParamKV) = .empty;
    errdefer {
        for (out.items) |*kv| {
            a.free(kv.key);
            if (kv.value) |*v| v.free(a);
        }
        out.deinit(a);
    }
    if (map) |m| {
        for (m.map.keys(), m.map.values()) |k, *v| {
            const param = value2HttpParam(a, v) catch return error.HttpIterParams;
            try out.append(a, .{
                .key = try a.dupe(u8, k),
                .value = param,
            });
        }
    }
    return .{ .items = try out.toOwnedSlice(a), .allocator = a };
}

/// fiobj2HttpParam parity over the native Value tree
fn value2HttpParam(a: Allocator, v: *const Value) !?types.HttpParam {
    return switch (v.*) {
        .nul => null,
        .boolean => |b| .{ .Bool = b },
        .int => |i| .{ .Int = i },
        .float => |f| .{ .Float = f },
        .str => |s| .{ .String = try a.dupe(u8, s) },
        .array => .{ .Unsupported = null },
        .hash => |hash| try parseBinfilesFrom(a, hash),
    };
}

/// parseBinfilesFrom parity: hashes are assumed to be file uploads with
/// data/name(/type) keys; a scalar non-string data is an error (pinned)
fn parseBinfilesFrom(a: Allocator, hash: request_data.ValueMap) !types.HttpParam {
    const data = hash.get("data");
    const name = hash.get("name");
    if (data == null or name == null) return .{ .Hash_Binfile = .{} };

    const mimetype: []const u8 = blk: {
        if (hash.get("type")) |t| {
            if (t == .str) break :blk t.str;
        }
        break :blk "application/octet-stream";
    };

    switch (data.?) {
        .str => |s| {
            return .{ .Hash_Binfile = .{
                .data = s,
                .mimetype = mimetype,
                .filename = if (name.? == .str) name.?.str else "",
            } };
        },
        .array => |data_arr| {
            // multi-file: name/type must be arrays of the same length
            if (name.? != .array) return error.ArrayLenMismatch;
            const type_v = hash.get("type") orelse return error.ArrayLenMismatch;
            if (type_v != .array) return error.ArrayLenMismatch;
            const n = data_arr.items.len;
            if (name.?.array.items.len != n or type_v.array.items.len != n)
                return error.ArrayLenMismatch;
            var ret: std.ArrayList(types.HttpParamBinaryFile) = .empty;
            errdefer ret.deinit(a);
            for (data_arr.items, name.?.array.items, type_v.array.items) |d, fname, ftype| {
                if (d != .str or fname != .str or ftype != .str) return error.Invalid;
                try ret.append(a, .{
                    .data = d.str,
                    .mimetype = ftype.str,
                    .filename = fname.str,
                });
            }
            return .{ .Array_Binfile = ret };
        },
        else => return error.Unsupported,
    }
}

// ---------------------------------------------------------------------------
// listener / engine lifecycle
// ---------------------------------------------------------------------------

const NativeListener = struct {
    settings: protocol.Settings,
    fd: native.os.fd_t,
    cbs: Callbacks,
    /// live-connection counter for max_clients (referenced by settings)
    client_count: std.atomic.Value(usize) = .init(0),
};

var pending_listeners: std.ArrayList(*NativeListener) = .empty;
var the_engine: ?*Engine = null;
/// the one-and-only callback target (same pattern as the facil backend)
var active_cbs: Callbacks = .{};

fn trampolineRequest(hc: *protocol.Http1Conn) void {
    if (active_cbs.on_request) |f| f(hc);
}

fn trampolineUpgrade(hc: *protocol.Http1Conn, target: []const u8) void {
    if (active_cbs.on_upgrade) |f| f(hc, target);
}

pub fn listen(settings: zap.HttpListenerSettings, cbs: Callbacks) !void {
    const l = try gpa.create(NativeListener);
    errdefer gpa.destroy(l);
    l.* = .{
        .settings = .{
            .public_folder = settings.public_folder,
            .max_header_size = 32 * 1024,
            .max_body_size = settings.max_body_size orelse 50 * 1024 * 1024,
            .timeout = settings.timeout orelse 5,
            .ws_timeout = settings.ws_timeout,
            .ws_max_msg_size = settings.ws_max_msg_size,
            .log = settings.log,
            .max_clients = settings.max_clients,
            // native TLS: Tls.fio_tls holds a *tls.openssl.Context on native
            .tls_ctx = if (settings.tls) |t| t.fio_tls else null,
            .client_count = null, // patched below once `l` has a stable address
            .mimes = mimes(),
            .allocator = gpa,
            .on_request = if (cbs.on_request != null) trampolineRequest else null,
            .on_upgrade = if (cbs.on_upgrade != null) trampolineUpgrade else null,
            .udata = settings.udata,
        },
        .fd = undefined,
        .cbs = cbs,
    };
    l.settings.client_count = &l.client_count;
    // bind eagerly so callers see bind errors here (http_listen parity)
    const interface: ?[]const u8 = if (settings.interface) |ifc| std.mem.span(ifc) else null;
    l.fd = Engine.bindTcp(interface, @intCast(settings.port)) catch return error.ListenError;
    try pending_listeners.append(gpa, l);
    active_cbs = cbs;
}

fn listenerOnOpen(loop: *native.Loop, fd: native.os.fd_t, ctx: ?*anyopaque) void {
    const l: *NativeListener = @ptrCast(@alignCast(ctx));
    protocol.accept(loop, fd, &l.settings);
}

pub fn start(args: types.StartArgs) void {
    if (args.workers > 1) {
        Logging.fio_log_warning("zap native backend: fork clustering was removed; `workers` is ignored (single process, N loop threads).");
    }
    const threads: usize = if (args.threads > 0)
        @intCast(args.threads)
    else
        std.Thread.getCpuCount() catch 1;

    const engine = Engine.init(gpa, threads) catch {
        Logging.fio_log_fatal("zap native backend: engine init failed");
        return;
    };
    the_engine = engine;
    for (pending_listeners.items) |l| {
        engine.adoptListener(l.fd, listenerOnOpen, l) catch {
            Logging.fio_log_error("zap native backend: listener registration failed");
        };
    }
    engine.start();

    // fio parity: on_finish fires as the listeners shut down
    for (pending_listeners.items) |l| {
        if (l.cbs.on_finish) |f| f(null);
        gpa.destroy(l);
    }
    pending_listeners.clearRetainingCapacity();
    the_engine = null;
    engine.deinit();
}

pub fn stop() void {
    if (the_engine) |e| e.stop();
}

// ---------------------------------------------------------------------------
// mimetype registry
// ---------------------------------------------------------------------------

var mime_registry: ?mime.Registry = null;

fn mimes() *mime.Registry {
    if (mime_registry == null) {
        mime_registry = mime.Registry.init(gpa) catch @panic("zap: mime registry allocation failed");
    }
    return &mime_registry.?;
}

pub fn mimetypeRegister(file_extension: []const u8, mime_type_str: []const u8) void {
    mimes().register(file_extension, mime_type_str) catch {};
}

pub fn mimetypeFind(file_extension: []const u8) ?[]const u8 {
    return mimes().find(file_extension);
}

pub fn mimetypeClear() void {
    mimes().clear();
}

// ---------------------------------------------------------------------------
// websockets
// ---------------------------------------------------------------------------

const ws = native.ws;

/// The native websocket handle (mirrors fio's `?*ws_s`).
pub const WsHandle = ?*ws.connection.WsConn;
/// Type-erased connection callbacks supplied by `WebSockets.Handler`.
pub const WsCallbacks = ws.connection.Callbacks;
pub const WsSubscribeArgs = ws.connection.SubscribeArgs;

pub fn wsUpgrade(h: RequestHandle, cbs: WsCallbacks) error{UpgradeError}!void {
    const engine = the_engine orelse return error.UpgradeError;
    return h.beginWsUpgrade(cbs, &engine.pubsub, gpa);
}

pub fn wsWrite(handle: WsHandle, message: []const u8, is_text: bool) error{WriteError}!void {
    const conn = handle orelse return error.WriteError;
    return conn.write(message, is_text);
}

pub fn wsClose(handle: WsHandle) void {
    if (handle) |conn| conn.close();
}

pub fn wsSubscribe(handle: WsHandle, args: WsSubscribeArgs) error{SubscribeError}!usize {
    const conn = handle orelse return error.SubscribeError;
    return conn.subscribe(args) catch return error.SubscribeError;
}

pub fn wsPublish(channel: []const u8, message: []const u8, is_json: bool) void {
    if (the_engine) |e| e.pubsub.publish(channel, message, is_json) catch {};
}
