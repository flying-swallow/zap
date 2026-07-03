const std = @import("std");
const Allocator = std.mem.Allocator;

const http = @import("http.zig");
const engine = @import("engine.zig");
const types = @import("engine/types.zig");

const zap = @import("zap.zig");

const ContentType = zap.ContentType;

// Backend-neutral leaf types live in engine/types.zig; re-exported here 1:1
// so user code keeps referring to `zap.Request.HttpParam` etc. unchanged.
pub const HttpError = types.HttpError;
pub const HttpParamStrKV = types.HttpParamStrKV;
pub const HttpParamStrKVList = types.HttpParamStrKVList;
pub const HttpParamKVList = types.HttpParamKVList;
pub const HttpParamValueType = types.HttpParamValueType;
pub const HttpParam = types.HttpParam;
pub const HttpParamKV = types.HttpParamKV;
pub const HttpParamBinaryFile = types.HttpParamBinaryFile;
pub const CookieSameSite = types.CookieSameSite;
pub const CookieArgs = types.CookieArgs;
pub const HttpHeaderCommon = types.HttpHeaderCommon;

/// Parse FIO object into a typed Http param. Supports file uploads.
/// Allocator is only used for file uploads.
/// NOTE: facilio-backend specific (takes a FIOBJ); prefer the backend-neutral
/// parametersToOwnedList() family.
pub const fiobj2HttpParam = if (engine.kind == .facilio)
    engine.impl.fiobj2HttpParam
else
    @compileError("fiobj2HttpParam is only available on the facilio backend");

path: ?[]const u8,
query: ?[]const u8,
body: ?[]const u8,
method: ?[]const u8,
h: engine.RequestHandle,

/// NEVER touch this field!!!!
/// if you absolutely MUST, then you may provide context here
/// via setUserContext and getUserContext
_user_context: *UserContext,
/// NEVER touch this field!!!!
/// use markAsFinished() and isFinished() instead
/// this is a hack: the listener will put a pointer to this into the udata
/// field of `h`. So copies of the Request will all have way to the
/// same instance of this field.
_is_finished_request_global: bool,
/// NEVER touch this field!!!!
/// this is part of the hack.
_is_finished: *bool = undefined,

pub const UserContext = struct {
    user_context: ?*anyopaque = null,
};

const Request = @This();

/// mark the current request as finished. Important for middleware-style
/// request handler chaining. Called when sending a body, redirecting, etc.
pub fn markAsFinished(self: *const Request, finished: bool) void {
    // we might be a copy
    self._is_finished.* = finished;
}

/// tell whether request processing has finished. (e.g. response sent,
/// redirected, ...)
pub fn isFinished(self: *const Request) bool {
    // we might be a copy
    return self._is_finished.*;
}

/// if you absolutely must, you can set any context on the request here
// (note, this line is linked to from the readme) -- TODO: sync
pub fn setUserContext(self: *const Request, context: *anyopaque) void {
    self._user_context.*.user_context = context;
}

/// get the associated user context of the request.
pub fn getUserContext(self: *const Request, comptime Context: type) ?*Context {
    if (self._user_context.*.user_context) |ptr| {
        return @as(*Context, @ptrCast(@alignCast(ptr)));
    } else {
        return null;
    }
}
/// Tries to send an error stack trace.
/// Use like this:
/// ```zig
/// const err = zap.HttpError; // this is to show that `err` is an Error
/// r.sendError(err, if (@errorReturnTrace()) |t| t.* else null, 505);
/// ```
pub fn sendError(self: *const Request, err: anyerror, err_trace: ?std.builtin.StackTrace, errorcode_num: usize) void {
    // TODO: query accept headers
    if (self._internal_sendError(err, err_trace, errorcode_num)) {
        return;
    } else |_| {
        self.sendBody(@errorName(err)) catch return;
    }
}

/// Used internally. Probably does not need to be public.
pub fn _internal_sendError(self: *const Request, err: anyerror, err_trace: ?std.builtin.StackTrace, errorcode_num: usize) !void {
    // TODO: query accept headers
    // TODO: let's hope 20k is enough. Maybe just really allocate here
    engine.impl.setStatus(self.h, errorcode_num);
    var buf: [20 * 1024]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try writer.print("ERROR: {any}\n\n", .{err});

    if (err_trace) |trace| {
        // Zig 0.16: `@errorReturnTrace()` yields a `std.builtin.StackTrace`,
        // but `writeStackTrace` now takes a `*const std.debug.StackTrace`.
        const dbg_trace: std.debug.StackTrace = .{
            .return_addresses = trace.instruction_addresses[0..@min(trace.index, trace.instruction_addresses.len)],
            .skipped = .none,
        };
        const term: std.Io.Terminal = .{ .writer = &writer, .mode = .no_color };
        try std.debug.writeStackTrace(&dbg_trace, term);
    }

    try self.sendBody(writer.buffered());
}

/// Send body.
pub fn sendBody(self: *const Request, body: []const u8) HttpError!void {
    try engine.impl.sendBody(self.h, body);
    self.markAsFinished(true);
}

/// Set content type and send json buffer.
pub fn sendJson(self: *const Request, json: []const u8) HttpError!void {
    if (self.setContentType(.JSON)) {
        try engine.impl.sendBody(self.h, json);
        self.markAsFinished(true);
    } else |err| return err;
}

/// Set content type.
pub fn setContentType(self: *const Request, c: ContentType) HttpError!void {
    const s = switch (c) {
        .TEXT => "text/plain",
        .JSON => "application/json",
        else => "text/html",
    };
    zap.log.debug("setting content-type to {s}", .{s});
    return self.setHeader("content-type", s);
}

/// redirect to path with status code 302 by default
pub fn redirectTo(self: *const Request, path: []const u8, code: ?http.StatusCode) HttpError!void {
    self.setStatus(if (code) |status| status else .found);
    try self.setHeader("Location", path);
    try self.sendBody("moved");
    self.markAsFinished(true);
}

/// Tries to determine the content type by file extension of request path, and sets it.
pub fn setContentTypeFromPath(self: *const Request) !void {
    return engine.impl.setContentTypeFromPath(self.h);
}

/// Tries to determine the content type by filename extension, and sets it.
/// If the extension cannot be determined, NoExtensionInFilename error is
/// returned.
pub fn setContentTypeFromFilename(self: *const Request, filename: []const u8) !void {
    const ext = std.fs.path.extension(filename);

    if (ext.len > 1) {
        const e = ext[1..];
        if (engine.impl.mimetypeFind(e)) |mime_str| {
            try self.setHeader("content-type", mime_str);
        }
    } else {
        return error.NoExtensionInFilename;
    }
}

/// Returns the header value of given key name.
/// NOTE that header-names are lowerased automatically while parsing the request.
///     so please only use lowercase keys!
/// Returned mem is temp. Do not free it.
pub fn getHeader(self: *const Request, name: []const u8) ?[]const u8 {
    return engine.impl.getHeader(self.h, name);
}

/// Returns the header value of a given common header key. Returned memory
/// should not be freed.
pub fn getHeaderCommon(self: *const Request, which: HttpHeaderCommon) ?[]const u8 {
    return engine.impl.getHeaderCommon(self.h, which);
}

/// Set header.
pub fn setHeader(self: *const Request, name: []const u8, value: []const u8) HttpError!void {
    return engine.impl.setHeader(self.h, name, value);
}

pub fn headersToOwnedList(self: *const Request, a: Allocator) !HttpParamStrKVList {
    return engine.impl.headersToOwnedList(self.h, a);
}

/// Set status by numeric value.
pub fn setStatusNumeric(self: *const Request, status: usize) void {
    engine.impl.setStatus(self.h, status);
}

/// Set status by enum.
pub fn setStatus(self: *const Request, status: http.StatusCode) void {
    engine.impl.setStatus(self.h, @as(usize, @intCast(@intFromEnum(status))));
}

/// Sends a file if present in the filesystem orelse returns an error.
///
/// - efficiently sends a file using gzip compression
/// - also handles range requests if `Range` or `If-Range` headers are present in the request.
/// - sends the response headers and the specified file (the response's body).
///
/// On success, the `self.h` handle will be consumed and invalid.
/// On error, the handle will still be valid and should be used to send an error response
///
/// Important: sets last-modified and cache-control headers with a max-age value of 1 hour!
/// You can override that by setting those headers yourself, e.g.: setHeader("Cache-Control", "no-cache")
pub fn sendFile(self: *const Request, file_path: []const u8) !void {
    try engine.impl.sendFile(self.h, file_path);
    self.markAsFinished(true);
}

/// Attempts to decode the request's body.
/// This should be called BEFORE parseQuery
/// Result is accessible via parametersToOwnedSlice(), parametersToOwnedStrSlice()
///
/// Supported body types:
/// - application/x-www-form-urlencoded
/// - application/json
/// - multipart/form-data
pub fn parseBody(self: *const Request) HttpError!void {
    return engine.impl.parseBody(self.h);
}

/// Parses the query part of an HTTP request
/// This should be called AFTER parseBody(), just in case the body is a JSON
/// object that doesn't have a hash map at its root.
///
/// Result is accessible via parametersToOwnedSlice(), parametersToOwnedStrSlice()
pub fn parseQuery(self: *const Request) void {
    engine.impl.parseQuery(self.h);
}

/// Parse received cookie headers
pub fn parseCookies(self: *const Request, url_encoded: bool) void {
    engine.impl.parseCookies(self.h, url_encoded);
}

pub const AcceptItem = struct {
    raw: []const u8,
    type: Fragment,
    subtype: Fragment,
    q: f64,

    const Fragment = union(enum) {
        glob,
        value: []const u8,
    };

    pub fn lessThan(_: void, lhs: AcceptItem, rhs: AcceptItem) bool {
        return lhs.q < rhs.q;
    }

    pub fn toContentType(item: AcceptItem) ?ContentType {
        if (ContentType.string_map.get(item.raw)) |common| {
            return common;
        }
        return null;
    }
};

/// List holding access headers parsed by parseAcceptHeaders()
const AcceptHeaderList = std.ArrayList(AcceptItem);

/// Parses `Accept:` http header into `list`, ordered from highest q factor to lowest
pub fn parseAcceptHeaders(self: *const Request, allocator: Allocator) !AcceptHeaderList {
    const accept_str = self.getHeaderCommon(.accept) orelse return error.NoAcceptHeader;

    const comma_count = std.mem.count(u8, accept_str, ",");

    var list = try AcceptHeaderList.initCapacity(allocator, comma_count + 1);
    errdefer list.deinit();

    var tok_iter = std.mem.splitSequence(u8, accept_str, ", ");
    while (tok_iter.next()) |tok| {
        var split_iter = std.mem.splitScalar(u8, tok, ';');
        const mimetype_str = split_iter.next().?;
        const q_factor = q_factor: {
            const q_factor_str = split_iter.next() orelse break :q_factor 1;
            var eq_iter = std.mem.splitScalar(u8, q_factor_str, '=');
            const q = eq_iter.next().?;
            if (q[0] != 'q') break :q_factor 1;
            const value = eq_iter.next() orelse break :q_factor 1;
            const parsed = std.fmt.parseFloat(f64, value) catch break :q_factor 1;
            break :q_factor parsed;
        };

        var type_split_iter = std.mem.splitScalar(u8, mimetype_str, '/');

        const mimetype_type_str = type_split_iter.next() orelse continue;
        const mimetype_subtype_str = type_split_iter.next() orelse continue;

        const new_item: AcceptItem = .{
            .raw = mimetype_str,
            .type = if (std.mem.eql(u8, "*", mimetype_type_str)) .glob else .{ .value = mimetype_type_str },
            .subtype = if (std.mem.eql(u8, "*", mimetype_subtype_str)) .glob else .{ .value = mimetype_subtype_str },
            .q = q_factor,
        };
        for (list.items, 1..) |item, i| {
            if (AcceptItem.lessThan({}, new_item, item)) {
                list.insertAssumeCapacity(i, new_item);
                break;
            }
        } else {
            list.appendAssumeCapacity(new_item);
        }
    }
    return list;
}

/// Set a response cookie
pub fn setCookie(self: *const Request, args: CookieArgs) HttpError!void {
    return engine.impl.setCookie(self.h, args);
}

/// Returns named cookie. Works like getParamStr().
pub fn getCookieStr(self: *const Request, a: Allocator, name: []const u8) !?[]const u8 {
    return engine.impl.getCookieStr(self.h, a, name);
}

/// Returns the number of cookies after parsing.
///
/// Parse with parseCookies()
pub fn getCookiesCount(self: *const Request) isize {
    return engine.impl.getCookiesCount(self.h);
}

/// Returns the number of parameters after parsing.
///
/// Parse with parseBody() and / or parseQuery()
pub fn getParamCount(self: *const Request) isize {
    return engine.impl.getParamCount(self.h);
}

/// Same as parametersToOwnedStrList() but for cookies
pub fn cookiesToOwnedStrList(self: *const Request, a: Allocator) anyerror!HttpParamStrKVList {
    return engine.impl.cookiesToOwnedStrList(self.h, a);
}

/// Same as parametersToOwnedList() but for cookies
pub fn cookiesToOwnedList(self: *const Request, a: Allocator) !HttpParamKVList {
    return engine.impl.cookiesToOwnedList(self.h, a);
}

/// Returns the query / body parameters as key/value pairs, as strings.
/// Supported param types that will be converted:
///
/// - Bool
/// - Int
/// - Float
/// - String
///
/// At the moment, no fio ARRAYs are supported as well as HASH maps.
/// So, for JSON body payloads: parse the body instead.
///
/// Requires parseBody() and/or parseQuery() have been called.
/// Returned list needs to be deinited.
pub fn parametersToOwnedStrList(self: *const Request, a: Allocator) anyerror!HttpParamStrKVList {
    return engine.impl.parametersToOwnedStrList(self.h, a);
}

/// Returns the query / body parameters as key/value pairs
/// Supported param types that will be converted:
///
/// - Bool
/// - Int
/// - Float
/// - String
///
/// At the moment, no fio ARRAYs are supported as well as HASH maps.
/// So, for JSON body payloads: parse the body instead.
///
/// Requires parseBody() and/or parseQuery() have been called.
/// Returned slice needs to be freed.
pub fn parametersToOwnedList(self: *const Request, a: Allocator) !HttpParamKVList {
    return engine.impl.parametersToOwnedList(self.h, a);
}

/// get named parameter (parsed) as string
/// Supported param types that will be converted:
///
/// - Bool
/// - Int
/// - Float
/// - String
///
/// At the moment, no fio ARRAYs are supported as well as HASH maps.
/// So, for JSON body payloads: parse the body instead.
///
/// Requires parseBody() and/or parseQuery() have been called.
/// The returned string needs to be deallocated.
pub fn getParamStr(self: *const Request, a: Allocator, name: []const u8) !?[]const u8 {
    return engine.impl.getParamStr(self.h, a, name);
}

/// similar to getParamStr, except it will return the part of the querystring
/// after the equals sign, non-decoded, and always as character slice.
/// - no allocation!
/// - does not requre parseQuery() or anything to be called in advance
pub fn getParamSlice(self: *const Request, name: []const u8) ?[]const u8 {
    if (self.query) |query| {
        var amp_it = std.mem.tokenizeScalar(u8, query, '&');
        while (amp_it.next()) |maybe_pair| {
            if (std.mem.indexOfScalar(u8, maybe_pair, '=')) |pos_of_eq| {
                const pname = maybe_pair[0..pos_of_eq];
                if (std.mem.eql(u8, pname, name)) {
                    if (maybe_pair.len > pos_of_eq) {
                        const pval = maybe_pair[pos_of_eq + 1 ..];
                        return pval;
                    }
                }
            }
        }
    }
    return null;
}

pub const ParameterSlices = struct { name: []const u8, value: []const u8 };

pub const ParamSliceIterator = struct {
    amp_it: std.mem.TokenIterator(u8, .scalar),

    pub fn init(query: []const u8) ParamSliceIterator {
        return .{
            .amp_it = std.mem.tokenizeScalar(u8, query, '&'),
        };
    }

    pub fn next(self: *ParamSliceIterator) ?ParameterSlices {
        while (self.amp_it.next()) |maybe_pair| {
            if (std.mem.indexOfScalar(u8, maybe_pair, '=')) |pos_of_eq| {
                const pname = maybe_pair[0..pos_of_eq];
                if (maybe_pair.len > pos_of_eq) {
                    const pval = maybe_pair[pos_of_eq + 1 ..];
                    return .{ .name = pname, .value = pval };
                }
            }
        }
        return null;
    }
};

/// Returns an iterator that yields all query parameters on next() in the
/// form of a ParameterSlices struct { .name, .value }
/// As with getParamSlice(), the value is not decoded
pub fn getParamSlices(self: *const Request) ParamSliceIterator {
    const query = self.query orelse "";
    return ParamSliceIterator.init(query);
}

pub fn methodAsEnum(self: *const Request) http.Method {
    return http.methodToEnum(self.method);
}
