//! The facil.io (C) engine backend.
//!
//! This is the original zap implementation, moved verbatim out of
//! request.zig / zap.zig behind the engine seam. All facil.io/FIOBJ access of
//! the HTTP request path lives here; it is deleted wholesale when the native
//! backend becomes the only one (see doc/native-backend.md).
const std = @import("std");
const Allocator = std.mem.Allocator;

const fio = @import("../fio.zig");
const util = @import("../util.zig");
const types = @import("types.zig");
const zap = @import("../zap.zig");
const Logging = @import("../Logging.zig");

const HttpError = types.HttpError;

/// The per-request handle: the facil.io C request struct.
pub const RequestHandle = [*c]fio.http_s;

/// Handle passed to the public on_finish callback: the C settings struct.
pub const FinishHandle = [*c]fio.struct_http_settings_s;

/// Plain-Zig-callconv callbacks the frontend (zap.HttpListener) registers;
/// this backend trampolines facil.io's C callbacks onto them.
pub const Callbacks = struct {
    on_request: ?*const fn (RequestHandle) void = null,
    on_response: ?*const fn (RequestHandle) void = null,
    on_upgrade: ?*const fn (RequestHandle, target: []const u8) void = null,
    on_finish: ?*const fn (FinishHandle) void = null,
};

// ---------------------------------------------------------------------------
// request-line snapshots (called once at dispatch)
// ---------------------------------------------------------------------------

pub fn getPath(h: RequestHandle) ?[]const u8 {
    return util.fio2str(h.*.path);
}

pub fn getQuery(h: RequestHandle) ?[]const u8 {
    return util.fio2str(h.*.query);
}

pub fn getBody(h: RequestHandle) ?[]const u8 {
    return util.fio2str(h.*.body);
}

pub fn getMethod(h: RequestHandle) ?[]const u8 {
    return util.fio2str(h.*.method);
}

// ---------------------------------------------------------------------------
// status
// ---------------------------------------------------------------------------

pub fn getStatus(h: RequestHandle) usize {
    return h.*.status;
}

pub fn setStatus(h: RequestHandle, status: usize) void {
    h.*.status = status;
}

// ---------------------------------------------------------------------------
// response
// ---------------------------------------------------------------------------

pub fn sendBody(h: RequestHandle, body: []const u8) HttpError!void {
    const ret = fio.http_send_body(h, @as(
        *anyopaque,
        @ptrFromInt(@intFromPtr(body.ptr)),
    ), body.len);
    if (ret == -1) return error.HttpSendBody;
}

pub fn setHeader(h: RequestHandle, name: []const u8, value: []const u8) HttpError!void {
    const hname: fio.fio_str_info_s = .{
        .data = util.toCharPtr(name),
        .len = name.len,
        .capa = name.len,
    };

    const vname: fio.fio_str_info_s = .{
        .data = util.toCharPtr(value),
        .len = value.len,
        .capa = value.len,
    };
    const ret = fio.http_set_header2(h, hname, vname);

    // FIXME without the following if, we get errors in release builds
    // at least we don't have to log unconditionally
    if (ret == -1) {
        zap.log.debug("***************** zap.zig:274", .{});
    }

    if (ret == 0) return;
    return error.HttpSetHeader;
}

pub fn setCookie(h: RequestHandle, args: types.CookieArgs) HttpError!void {
    const c: fio.http_cookie_args_s = .{ .name = util.toCharPtr(args.name), .name_len = @as(isize, @intCast(args.name.len)), .value = util.toCharPtr(args.value), .value_len = @as(isize, @intCast(args.value.len)), .domain = if (args.domain) |p| util.toCharPtr(p) else null, .domain_len = if (args.domain) |p| @as(isize, @intCast(p.len)) else 0, .path = if (args.path) |p| util.toCharPtr(p) else null, .path_len = if (args.path) |p| @as(isize, @intCast(p.len)) else 0, .max_age = args.max_age_s, .flags = (((if (args.secure) @as(c_uint, 1) else 0) << 0) |
        ((if (args.http_only) @as(c_uint, 1) else 0) << 1) |
        ((if (args.partitioned) @as(c_uint, 1) else 0) << 2) |
        ((switch (args.same_site) {
            .Default => @as(c_uint, 0),
            .Lax => @as(c_uint, 1),
            .Strict => @as(c_uint, 2),
            .None => @as(c_uint, 3),
        }) << 3)) };

    // TODO WAT?
    // if we:
    //     if(fio.http_set_cookie(...) == -1)
    // instead of capturing it in `ret` first and then checking it,
    // all ReleaseXXX builds return an error!
    // TODO: still happening?
    const ret = fio.http_set_cookie(h, c);
    if (ret == -1) {
        zap.log.err("fio.http_set_cookie returned: {}", .{ret});
        return error.SetCookie;
    }
}

pub fn sendFile(h: RequestHandle, file_path: []const u8) error{SendFile}!void {
    if (fio.http_sendfile2(h, util.toCharPtr(file_path), file_path.len, null, 0) != 0)
        return error.SendFile;
}

pub fn setContentTypeFromPath(h: RequestHandle) !void {
    const t = fio.http_mimetype_find2(h.*.path);
    if (fio.is_invalid(t) == 1) return error.HttpSetContentType;
    const ret = fio.fiobj_hash_set(
        h.*.private_data.out_headers,
        fio.HTTP_HEADER_CONTENT_TYPE,
        t,
    );
    if (ret == -1) return error.HttpSetContentType;
}

// ---------------------------------------------------------------------------
// incoming headers
// ---------------------------------------------------------------------------

pub fn getHeader(h: RequestHandle, name: []const u8) ?[]const u8 {
    const hname = fio.fiobj_str_new(util.toCharPtr(name), name.len);
    defer fio.fiobj_free_wrapped(hname);
    // fio2str is OK since headers are always strings -> slice is returned
    // (and not a slice into some threadlocal "global")
    return util.fio2str(fio.fiobj_hash_get(h.*.headers, hname));
}

pub fn getHeaderCommon(h: RequestHandle, which: types.HttpHeaderCommon) ?[]const u8 {
    const field = switch (which) {
        .accept => fio.HTTP_HEADER_ACCEPT,
        .cache_control => fio.HTTP_HEADER_CACHE_CONTROL,
        .connection => fio.HTTP_HEADER_CONNECTION,
        .content_encoding => fio.HTTP_HEADER_CONTENT_ENCODING,
        .content_length => fio.HTTP_HEADER_CONTENT_LENGTH,
        .content_range => fio.HTTP_HEADER_CONTENT_RANGE,
        .content_type => fio.HTTP_HEADER_CONTENT_TYPE,
        .cookie => fio.HTTP_HEADER_COOKIE,
        .date => fio.HTTP_HEADER_DATE,
        .etag => fio.HTTP_HEADER_ETAG,
        .host => fio.HTTP_HEADER_HOST,
        .last_modified => fio.HTTP_HEADER_LAST_MODIFIED,
        .origin => fio.HTTP_HEADER_ORIGIN,
        .set_cookie => fio.HTTP_HEADER_SET_COOKIE,
        .upgrade => fio.HTTP_HEADER_UPGRADE,
    };
    const fiobj = fio.fiobj_hash_get(h.*.headers, field);
    // fio2str is OK since headers are always strings -> slice is returned
    // (and not a slice into some threadlocal "global")
    return util.fio2str(fiobj);
}

pub fn headersToOwnedList(h: RequestHandle, a: Allocator) !types.HttpParamStrKVList {
    var headers = std.ArrayList(types.HttpParamStrKV).empty;
    var context: CallbackContext_StrKV = .{
        .params = &headers,
        .allocator = a,
    };
    const howmany = fio.fiobj_each1(h.*.headers, 0, CallbackContext_StrKV.callback, &context);
    if (howmany != headers.items.len) {
        return error.HttpIterHeaders;
    }
    return .{ .items = try headers.toOwnedSlice(a), .allocator = a };
}

// ---------------------------------------------------------------------------
// parsing
// ---------------------------------------------------------------------------

pub fn parseBody(h: RequestHandle) HttpError!void {
    if (fio.http_parse_body(h) == -1) return error.HttpParseBody;
}

pub fn parseQuery(h: RequestHandle) void {
    fio.http_parse_query(h);
}

pub fn parseCookies(h: RequestHandle, url_encoded: bool) void {
    fio.http_parse_cookies(h, if (url_encoded) 1 else 0);
}

// ---------------------------------------------------------------------------
// params / cookies
// ---------------------------------------------------------------------------

pub fn getParamCount(h: RequestHandle) isize {
    if (h.*.params == 0) return 0;
    return fio.fiobj_obj2num(h.*.params);
}

pub fn getCookiesCount(h: RequestHandle) isize {
    if (h.*.cookies == 0) return 0;
    return fio.fiobj_obj2num(h.*.cookies);
}

pub fn getParamStr(h: RequestHandle, a: Allocator, name: []const u8) !?[]const u8 {
    if (h.*.params == 0) return null;
    const key = fio.fiobj_str_new(name.ptr, name.len);
    defer fio.fiobj_free_wrapped(key);
    const value = fio.fiobj_hash_get(h.*.params, key);
    if (value == fio.FIOBJ_INVALID) {
        return null;
    }
    return try util.fio2strAlloc(a, value);
}

pub fn getCookieStr(h: RequestHandle, a: Allocator, name: []const u8) !?[]const u8 {
    if (h.*.cookies == 0) return null;
    const key = fio.fiobj_str_new(name.ptr, name.len);
    defer fio.fiobj_free_wrapped(key);
    const value = fio.fiobj_hash_get(h.*.cookies, key);
    if (value == fio.FIOBJ_INVALID) {
        return null;
    }
    // we are not entirely sure if cookies fiobjs are always strings
    // hence. fio2strAlloc
    return try util.fio2strAlloc(a, value);
}

pub fn parametersToOwnedStrList(h: RequestHandle, a: Allocator) anyerror!types.HttpParamStrKVList {
    var params = try std.ArrayList(types.HttpParamStrKV).initCapacity(a, @as(usize, @intCast(getParamCount(h))));

    var context: CallbackContext_StrKV = .{
        .params = &params,
        .allocator = a,
    };

    const howmany = fio.fiobj_each1(h.*.params, 0, CallbackContext_StrKV.callback, &context);
    if (howmany != getParamCount(h)) {
        return error.HttpIterParams;
    }
    return .{ .items = try params.toOwnedSlice(a), .allocator = a };
}

pub fn parametersToOwnedList(h: RequestHandle, a: Allocator) !types.HttpParamKVList {
    var params = try std.ArrayList(types.HttpParamKV).initCapacity(a, @as(usize, @intCast(getParamCount(h))));

    var context: CallbackContext_KV = .{ .params = &params, .allocator = a };

    const howmany = fio.fiobj_each1(h.*.params, 0, CallbackContext_KV.callback, &context);
    if (howmany != getParamCount(h)) {
        return error.HttpIterParams;
    }
    return .{ .items = try params.toOwnedSlice(a), .allocator = a };
}

pub fn cookiesToOwnedStrList(h: RequestHandle, a: Allocator) anyerror!types.HttpParamStrKVList {
    var params = try std.ArrayList(types.HttpParamStrKV).initCapacity(a, @as(usize, @intCast(getCookiesCount(h))));
    var context: CallbackContext_StrKV = .{
        .params = &params,
        .allocator = a,
    };
    const howmany = fio.fiobj_each1(h.*.cookies, 0, CallbackContext_StrKV.callback, &context);
    if (howmany != getCookiesCount(h)) {
        return error.HttpIterParams;
    }
    return .{ .items = try params.toOwnedSlice(a), .allocator = a };
}

pub fn cookiesToOwnedList(h: RequestHandle, a: Allocator) !types.HttpParamKVList {
    var params = try std.ArrayList(types.HttpParamKV).initCapacity(a, @as(usize, @intCast(getCookiesCount(h))));
    var context: CallbackContext_KV = .{ .params = &params, .allocator = a };
    const howmany = fio.fiobj_each1(h.*.cookies, 0, CallbackContext_KV.callback, &context);
    if (howmany != getCookiesCount(h)) {
        return error.HttpIterParams;
    }
    return .{ .items = try params.toOwnedSlice(a), .allocator = a };
}

// ---------------------------------------------------------------------------
// FIOBJ -> HttpParam conversion (facilio-only; kept pub for compat via
// request.zig's guarded re-export)
// ---------------------------------------------------------------------------

fn parseBinfilesFrom(a: Allocator, o: fio.FIOBJ) !types.HttpParam {
    const key_name = fio.fiobj_str_new("name", 4);
    const key_data = fio.fiobj_str_new("data", 4);
    const key_type = fio.fiobj_str_new("type", 4);
    defer {
        fio.fiobj_free_wrapped(key_name);
        fio.fiobj_free_wrapped(key_data);
        fio.fiobj_free_wrapped(key_type);
    } // files: they should have "data" and "filename" keys
    if (fio.fiobj_hash_haskey(o, key_data) == 1 and fio.fiobj_hash_haskey(o, key_name) == 1) {
        const filename = fio.fiobj_obj2cstr(fio.fiobj_hash_get(o, key_name));
        const data = fio.fiobj_hash_get(o, key_data);

        var mimetype: []const u8 = undefined;
        if (fio.fiobj_hash_haskey(o, key_type) == 1) {
            const mt_fiobj = fio.fiobj_hash_get(o, key_type);
            // for some reason, mimetype can be an array
            if (fio.fiobj_type_is(mt_fiobj, fio.FIOBJ_T_STRING) == 1) {
                const mt = fio.fiobj_obj2cstr(mt_fiobj);
                mimetype = mt.data[0..mt.len];
            } else {
                mimetype = &"application/octet-stream".*;
            }
        } else {
            mimetype = &"application/octet-stream".*;
        }

        var data_slice: ?[]const u8 = null;

        switch (fio.fiobj_type(data)) {
            fio.FIOBJ_T_DATA => {
                if (fio.is_invalid(data) == 1) {
                    data_slice = "(zap: invalid data)";
                    zap.log.warn("HTTP param binary file is not a data object", .{});
                } else {
                    // the data
                    const data_len = fio.fiobj_data_len(data);
                    var data_buf = fio.fiobj_data_read(data, data_len);

                    if (data_len < 0) {
                        zap.log.warn("HTTP param binary file size negative: {d}", .{data_len});
                        zap.log.warn("FIOBJ_TYPE of data is: {d}", .{fio.fiobj_type(data)});
                    } else {
                        if (data_buf.len != data_len) {
                            zap.log.warn("HTTP param binary file size mismatch: should {d}, is: {d}", .{ data_len, data_buf.len });
                        }

                        if (data_buf.len > 0) {
                            data_slice = data_buf.data[0..data_buf.len];
                        } else {
                            zap.log.warn("HTTP param binary file buffer size negative: {d}", .{data_buf.len});
                            data_slice = "(zap: invalid data: negative BUFFER size)";
                        }
                    }
                }
            },
            fio.FIOBJ_T_STRING => {
                const fiostr = fio.fiobj_obj2cstr(data);
                if (fiostr.len == 0) {
                    data_slice = "(zap: empty string data)";
                    zap.log.warn("WARNING: HTTP param binary file has empty string object\n", .{});
                } else {
                    data_slice = fiostr.data[0..fiostr.len];
                }
            },
            fio.FIOBJ_T_ARRAY => {
                // OK, data is an array
                const len = fio.fiobj_ary_count(data);
                const fn_ary = fio.fiobj_hash_get(o, key_name);
                const mt_ary = fio.fiobj_hash_get(o, key_type);

                if (fio.fiobj_ary_count(fn_ary) == len and fio.fiobj_ary_count(mt_ary) == len) {
                    var i: isize = 0;
                    var ret = std.ArrayList(types.HttpParamBinaryFile).empty;
                    while (i < len) : (i += 1) {
                        const file_data_obj = fio.fiobj_ary_entry(data, i);
                        const file_name_obj = fio.fiobj_ary_entry(fn_ary, i);
                        const file_mimetype_obj = fio.fiobj_ary_entry(mt_ary, i);
                        var has_error: bool = false;
                        if (fio.is_invalid(file_data_obj) == 1) {
                            zap.log.debug("file data invalid in array", .{});
                            has_error = true;
                        }
                        if (fio.is_invalid(file_name_obj) == 1) {
                            zap.log.debug("file name invalid in array", .{});
                            has_error = true;
                        }
                        if (fio.is_invalid(file_mimetype_obj) == 1) {
                            zap.log.debug("file mimetype invalid in array", .{});
                            has_error = true;
                        }
                        if (has_error) {
                            return error.Invalid;
                        }

                        const file_data = fio.fiobj_obj2cstr(file_data_obj);
                        const file_name = fio.fiobj_obj2cstr(file_name_obj);
                        const file_mimetype = fio.fiobj_obj2cstr(file_mimetype_obj);
                        try ret.append(a, .{
                            .data = file_data.data[0..file_data.len],
                            .mimetype = file_mimetype.data[0..file_mimetype.len],
                            .filename = file_name.data[0..file_name.len],
                        });
                    }
                    return .{ .Array_Binfile = ret };
                } else {
                    return error.ArrayLenMismatch;
                }
            },
            else => {
                // don't know what to do
                return error.Unsupported;
            },
        }

        return .{ .Hash_Binfile = .{
            .filename = filename.data[0..filename.len],
            .mimetype = mimetype,
            .data = data_slice,
        } };
    } else {
        return .{ .Hash_Binfile = .{} };
    }
}

/// Parse FIO object into a typed Http param. Supports file uploads.
/// Allocator is only used for file uploads.
pub fn fiobj2HttpParam(a: Allocator, o: fio.FIOBJ) !?types.HttpParam {
    return switch (fio.fiobj_type(o)) {
        fio.FIOBJ_T_NULL => null,
        fio.FIOBJ_T_TRUE => .{ .Bool = true },
        fio.FIOBJ_T_FALSE => .{ .Bool = false },
        fio.FIOBJ_T_NUMBER => .{ .Int = fio.fiobj_obj2num(o) },
        fio.FIOBJ_T_FLOAT => .{ .Float = fio.fiobj_obj2float(o) },
        fio.FIOBJ_T_STRING => .{ .String = try util.fio2strAlloc(a, o) },
        fio.FIOBJ_T_ARRAY => {
            return .{ .Unsupported = null };
        },
        fio.FIOBJ_T_HASH => {
            const file = try parseBinfilesFrom(a, o);
            return file;
        },
        else => .{ .Unsupported = null },
    };
}

const CallbackContext_KV = struct {
    allocator: Allocator,
    params: *std.ArrayList(types.HttpParamKV),
    last_error: ?anyerror = null,

    pub fn callback(fiobj_value: fio.FIOBJ, context_: ?*anyopaque) callconv(.c) c_int {
        const ctx: *CallbackContext_KV = @as(*CallbackContext_KV, @ptrCast(@alignCast(context_)));
        // this is thread-safe, guaranteed by fio
        const fiobj_key: fio.FIOBJ = fio.fiobj_hash_key_in_loop();
        ctx.params.append(ctx.allocator, .{
            .key = util.fio2strAlloc(ctx.allocator, fiobj_key) catch |err| {
                ctx.last_error = err;
                return -1;
            },
            .value = fiobj2HttpParam(ctx.allocator, fiobj_value) catch |err| {
                ctx.last_error = err;
                return -1;
            },
        }) catch |err| {
            // what to do?
            // signal the caller that an error occured by returning -1
            // also, set the error
            ctx.last_error = err;
            return -1;
        };
        return 0;
    }
};

const CallbackContext_StrKV = struct {
    allocator: Allocator,
    params: *std.ArrayList(types.HttpParamStrKV),
    last_error: ?anyerror = null,

    pub fn callback(fiobj_value: fio.FIOBJ, context_: ?*anyopaque) callconv(.c) c_int {
        const ctx: *CallbackContext_StrKV = @as(*CallbackContext_StrKV, @ptrCast(@alignCast(context_)));
        // this is thread-safe, guaranteed by fio
        const fiobj_key: fio.FIOBJ = fio.fiobj_hash_key_in_loop();
        ctx.params.append(ctx.allocator, .{
            .key = util.fio2strAlloc(ctx.allocator, fiobj_key) catch |err| {
                ctx.last_error = err;
                return -1;
            },
            .value = util.fio2strAlloc(ctx.allocator, fiobj_value) catch |err| {
                ctx.last_error = err;
                return -1;
            },
        }) catch |err| {
            // what to do?
            // signal the caller that an error occured by returning -1
            // also, set the error
            ctx.last_error = err;
            return -1;
        };
        return 0;
    }
};

// ---------------------------------------------------------------------------
// listener / reactor
// ---------------------------------------------------------------------------

/// The frontend's plain-Zig callbacks; set once in listen(). Same
/// "one and only" pattern the listener itself uses.
var callbacks: Callbacks = .{};

fn theOneAndOnlyRequestCallBack(r: [*c]fio.http_s) callconv(.c) void {
    if (callbacks.on_request) |on_request| on_request(r);
}

fn theOneAndOnlyResponseCallBack(r: [*c]fio.http_s) callconv(.c) void {
    if (callbacks.on_response) |on_response| on_response(r);
}

fn theOneAndOnlyUpgradeCallBack(r: [*c]fio.http_s, target: [*c]u8, target_len: usize) callconv(.c) void {
    if (callbacks.on_upgrade) |on_upgrade| on_upgrade(r, target[0..target_len]);
}

fn theOneAndOnlyFinishCallBack(s: [*c]fio.struct_http_settings_s) callconv(.c) void {
    if (callbacks.on_finish) |on_finish| on_finish(s);
}

pub fn listen(settings: zap.HttpListenerSettings, cbs: Callbacks) !void {
    var pfolder: [*c]const u8 = null;
    var pfolder_len: usize = 0;

    if (settings.public_folder) |pf| {
        zap.debug("HttpListener.listen(): public folder is {s}\n", .{pf});
        pfolder_len = pf.len;
        pfolder = pf.ptr;
    }

    const x: fio.http_settings_s = .{
        .on_request = if (cbs.on_request) |_| theOneAndOnlyRequestCallBack else null,
        .on_upgrade = if (cbs.on_upgrade) |_| theOneAndOnlyUpgradeCallBack else null,
        .on_response = if (cbs.on_response) |_| theOneAndOnlyResponseCallBack else null,
        .on_finish = if (cbs.on_finish) |_| theOneAndOnlyFinishCallBack else null,
        .udata = null,
        .public_folder = pfolder,
        .public_folder_length = pfolder_len,
        .max_header_size = 32 * 1024,
        .max_body_size = settings.max_body_size orelse 50 * 1024 * 1024,
        // fio provides good default:
        .max_clients = settings.max_clients orelse 0,
        .tls = if (settings.tls) |tls| tls.fio_tls else null,
        .reserved1 = 0,
        .reserved2 = 0,
        .reserved3 = 0,
        .ws_max_msg_size = 0,
        .timeout = settings.timeout orelse 5,
        .ws_timeout = settings.ws_timeout,
        .log = if (settings.log) 1 else 0,
        .is_client = 0,
    };
    var portbuf: [100]u8 = undefined;
    const printed_port = try std.mem.printSentinel(&portbuf, "{d}", .{settings.port}, 0);

    const ret = fio.http_listen(printed_port.ptr, settings.interface, x);
    if (ret == -1) {
        return error.ListenError;
    }

    // the callbacks are stored only after http_listen succeeded; the C
    // trampolines check for null, mirroring the pre-seam race documented in
    // HttpListener.listen()
    callbacks = cbs;
}

pub fn start(args: types.StartArgs) void {
    fio.fio_start(.{ .threads = args.threads, .workers = args.workers });
}

pub fn stop() void {
    fio.fio_stop();
}

// ---------------------------------------------------------------------------
// mimetype registry
// ---------------------------------------------------------------------------

pub fn mimetypeRegister(file_extension: []const u8, mime_type_str: []const u8) void {
    // NOTE: facil.io is expecting a non-const pointer to u8 values, but it does not
    // not appear to actually modify the value.  Here we do a const cast so
    // that it is easy to pass static strings to http_mimetype_register without
    // needing to allocate a buffer on the heap.
    const extension = @constCast(file_extension);
    const mimetype = fio.fiobj_str_new(mime_type_str.ptr, mime_type_str.len);

    fio.http_mimetype_register(extension.ptr, extension.len, mimetype);
}

pub fn mimetypeFind(file_extension: []const u8) ?[]const u8 {
    const obj = fio.http_mimetype_find(@constCast(file_extension.ptr), file_extension.len);
    // fio2str is OK since setHeader takes a copy
    return util.fio2str(obj);
}

pub fn mimetypeClear() void {
    fio.http_mimetype_clear();
}
