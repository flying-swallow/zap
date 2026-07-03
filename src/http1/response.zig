//! HTTP/1.1 response serialization for the native backend — parity port of
//! facil.io's `headers2str` (http1.c), `add_date`/`add_content_length`
//! (http.c) and the `http_set_cookie` serializer, without FIOBJ.
const std = @import("std");
const Allocator = std.mem.Allocator;
const request_data = @import("request_data.zig");
const OutHeaders = request_data.OutHeaders;

// ---------------------------------------------------------------------------
// status lines
// ---------------------------------------------------------------------------

const StatusEntry = struct { status: u16, text: []const u8 };
// exact facil.io table, including the 306 typo — parity is pinned by the
// wire characterization suite
const status_table = [_]StatusEntry{
    .{ .status = 100, .text = "Continue" },
    .{ .status = 101, .text = "Switching Protocols" },
    .{ .status = 102, .text = "Processing" },
    .{ .status = 103, .text = "Early Hints" },
    .{ .status = 200, .text = "OK" },
    .{ .status = 201, .text = "Created" },
    .{ .status = 202, .text = "Accepted" },
    .{ .status = 203, .text = "Non-Authoritative Information" },
    .{ .status = 204, .text = "No Content" },
    .{ .status = 205, .text = "Reset Content" },
    .{ .status = 206, .text = "Partial Content" },
    .{ .status = 207, .text = "Multi-Status" },
    .{ .status = 208, .text = "Already Reported" },
    .{ .status = 226, .text = "IM Used" },
    .{ .status = 300, .text = "Multiple Choices" },
    .{ .status = 301, .text = "Moved Permanently" },
    .{ .status = 302, .text = "Found" },
    .{ .status = 303, .text = "See Other" },
    .{ .status = 304, .text = "Not Modified" },
    .{ .status = 305, .text = "Use Proxy" },
    .{ .status = 306, .text = "(Unused), " },
    .{ .status = 307, .text = "Temporary Redirect" },
    .{ .status = 308, .text = "Permanent Redirect" },
    .{ .status = 400, .text = "Bad Request" },
    .{ .status = 401, .text = "Unauthorized" },
    .{ .status = 402, .text = "Payment Required" },
    .{ .status = 403, .text = "Forbidden" },
    .{ .status = 404, .text = "Not Found" },
    .{ .status = 405, .text = "Method Not Allowed" },
    .{ .status = 406, .text = "Not Acceptable" },
    .{ .status = 407, .text = "Proxy Authentication Required" },
    .{ .status = 408, .text = "Request Timeout" },
    .{ .status = 409, .text = "Conflict" },
    .{ .status = 410, .text = "Gone" },
    .{ .status = 411, .text = "Length Required" },
    .{ .status = 412, .text = "Precondition Failed" },
    .{ .status = 413, .text = "Payload Too Large" },
    .{ .status = 414, .text = "URI Too Long" },
    .{ .status = 415, .text = "Unsupported Media Type" },
    .{ .status = 416, .text = "Range Not Satisfiable" },
    .{ .status = 417, .text = "Expectation Failed" },
    .{ .status = 421, .text = "Misdirected Request" },
    .{ .status = 422, .text = "Unprocessable Entity" },
    .{ .status = 423, .text = "Locked" },
    .{ .status = 424, .text = "Failed Dependency" },
    .{ .status = 425, .text = "Unassigned" },
    .{ .status = 426, .text = "Upgrade Required" },
    .{ .status = 427, .text = "Unassigned" },
    .{ .status = 428, .text = "Precondition Required" },
    .{ .status = 429, .text = "Too Many Requests" },
    .{ .status = 430, .text = "Unassigned" },
    .{ .status = 431, .text = "Request Header Fields Too Large" },
    .{ .status = 500, .text = "Internal Server Error" },
    .{ .status = 501, .text = "Not Implemented" },
    .{ .status = 502, .text = "Bad Gateway" },
    .{ .status = 503, .text = "Service Unavailable" },
    .{ .status = 504, .text = "Gateway Timeout" },
    .{ .status = 505, .text = "HTTP Version Not Supported" },
    .{ .status = 506, .text = "Variant Also Negotiates" },
    .{ .status = 507, .text = "Insufficient Storage" },
    .{ .status = 508, .text = "Loop Detected" },
    .{ .status = 509, .text = "Unassigned" },
    .{ .status = 510, .text = "Not Extended" },
    .{ .status = 511, .text = "Network Authentication Required" },
};

/// full status line including "HTTP/1.1 " prefix and trailing CRLF.
/// C parity quirk: an unknown status falls back to the *500* line
/// (fio indexes `status2str[400]` which is entry 100+400).
pub fn statusLine(status: usize) []const u8 {
    comptime var max_status: u16 = 0;
    comptime for (status_table) |e| {
        if (e.status > max_status) max_status = e.status;
    };
    const lines = comptime blk: {
        @setEvalBranchQuota(100_000);
        var arr: [max_status + 1 - 100]?[]const u8 = @splat(null);
        for (status_table) |e| {
            arr[e.status - 100] = std.fmt.comptimePrint("HTTP/1.1 {d} {s}\r\n", .{ e.status, e.text });
        }
        break :blk arr;
    };
    if (status >= 100 and status - 100 < lines.len) {
        if (lines[status - 100]) |l| return l;
    }
    return lines[400].?; // fio fallback: status2str[400] == the 500 line
}

// ---------------------------------------------------------------------------
// cached HTTP date (RFC 7231)
// ---------------------------------------------------------------------------

const day_names = [_][]const u8{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
const month_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

pub const date_len = 29; // "Tue, 02 Jul 2026 12:34:56 GMT"

pub fn formatHttpDate(buf: *[date_len]u8, epoch_sec: u64) []const u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = epoch_sec };
    const day = es.getEpochDay();
    const year_day = day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = es.getDaySeconds();
    const weekday = (day.day + 4) % 7; // 1970-01-01 was a Thursday

    var w = std.Io.Writer.fixed(buf);
    w.print("{s}, {d:0>2} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} GMT", .{
        day_names[weekday],
        month_day.day_index + 1,
        month_names[month_day.month.numeric() - 1],
        year_day.year,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        day_secs.getSecondsIntoMinute(),
    }) catch unreachable;
    return w.buffered();
}

threadlocal var date_cache_sec: u64 = std.math.maxInt(u64);
threadlocal var date_cache_buf: [date_len]u8 = undefined;
threadlocal var date_cache_len: usize = 0;

/// per-second cached date string (http_time2str parity: thread-local cache)
pub fn httpDate(epoch_sec: u64) []const u8 {
    if (epoch_sec != date_cache_sec) {
        date_cache_len = formatHttpDate(&date_cache_buf, epoch_sec).len;
        date_cache_sec = epoch_sec;
    }
    return date_cache_buf[0..date_cache_len];
}

// ---------------------------------------------------------------------------
// automatic headers (http.c add_date / add_content_length)
// ---------------------------------------------------------------------------

/// adds `date` and (server responses) `last-modified` when missing.
/// NOTE: like C's add_date, the lookup is lowercase — a user-set "Date"
/// (different case) does not suppress it.
pub fn addDate(h: *OutHeaders, a: Allocator, now_sec: u64) !void {
    const date = httpDate(now_sec);
    if (h.getEntry("date") == null) try h.add(a, "date", date);
    if (h.getEntry("last-modified") == null) try h.add(a, "last-modified", date);
}

pub fn addContentLength(h: *OutHeaders, a: Allocator, length: u64) !void {
    if (h.getEntry("content-length") != null) return;
    var buf: [20]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, "{d}", .{length}) catch unreachable;
    try h.add(a, "content-length", s);
}

// ---------------------------------------------------------------------------
// head serialization (http1.c headers2str, server branch)
// ---------------------------------------------------------------------------

pub const HeadResult = struct {
    /// the connection must be closed after this response
    close: bool,
};

pub const ConnContext = struct {
    /// value of the REQUEST's `connection` header, if any
    request_connection: ?[]const u8 = null,
    /// request was HTTP/1.1
    http_1_1: bool = true,
    /// close already decided (e.g. protocol error)
    close: bool = false,
};

/// Writes "HTTP/1.1 <status> <text>\r\n" + connection header + all out
/// headers (one `name:value\r\n` line per value — no space after ':',
/// exactly like C) + the blank line.
pub fn writeHead(
    out: *std.ArrayList(u8),
    a: Allocator,
    status: usize,
    headers: *OutHeaders,
    ctx: ConnContext,
) !HeadResult {
    var close = ctx.close;
    try out.appendSlice(a, statusLine(status));

    // connection-header decision tree (headers2str parity): an explicit
    // outgoing "connection" header wins (close if it starts with c/C);
    // otherwise mirror the request's connection header; otherwise
    // keep-alive iff HTTP/1.1
    if (headers.getEntry("connection")) |e| {
        const v = e.values.items[0];
        if (v.len > 0 and (v[0] == 'c' or v[0] == 'C')) close = true;
    } else if (ctx.request_connection) |rc| {
        if (rc.len == 0 or rc[0] == 'k' or rc[0] == 'K') {
            try out.appendSlice(a, "connection:keep-alive\r\n");
        } else {
            try out.appendSlice(a, "connection:close\r\n");
            close = true;
        }
    } else if (!close and ctx.http_1_1) {
        try out.appendSlice(a, "connection:keep-alive\r\n");
    } else {
        try out.appendSlice(a, "connection:close\r\n");
        close = true;
    }

    for (headers.entries.items) |*e| {
        for (e.values.items) |v| {
            try out.appendSlice(a, e.name);
            try out.append(a, ':');
            try out.appendSlice(a, v);
            try out.appendSlice(a, "\r\n");
        }
    }
    try out.appendSlice(a, "\r\n");
    return .{ .close = close };
}

// ---------------------------------------------------------------------------
// cookie serialization (http.c http_set_cookie, server branch)
// ---------------------------------------------------------------------------

pub const CookieSameSite = enum(u8) { Default, Lax, Strict, None };

pub const Cookie = struct {
    name: []const u8,
    /// empty-as-null semantics are the caller's concern; null deletes
    /// (forces Max-Age=-1), like C's `value == NULL`
    value: ?[]const u8,
    domain: ?[]const u8 = null,
    path: ?[]const u8 = null,
    max_age_s: i32 = 0,
    secure: bool = true,
    http_only: bool = true,
    partitioned: bool = false,
    same_site: CookieSameSite = .Default,
};

pub const CookieError = error{ CookieTooLong, OutOfMemory };

// generated from the same valid-char sets as C's tables (see the ruby
// snippet above fio's invalid_cookie_*_char)
const cookie_name_valid = blk: {
    var t: [256]bool = @splat(false);
    for ('a'..('z' + 1)) |c| t[c] = true;
    for ('A'..('Z' + 1)) |c| t[c] = true;
    for ('0'..('9' + 1)) |c| t[c] = true;
    for ("!#$%&'*+-.^_`|~") |c| t[c] = true;
    break :blk t;
};
const cookie_value_valid = blk: {
    var t = cookie_name_valid;
    for ("()/:<=>?@[]{}") |c| t[c] = true;
    break :blk t;
};

const hex_chars = "0123456789ABCDEF";

fn writeCookieEscaped(out: *std.ArrayList(u8), a: Allocator, s: []const u8, comptime valid: *const [256]bool) !void {
    for (s) |c| {
        if (valid[c]) {
            try out.append(a, c);
        } else {
            // C logs a one-time warning and %-encodes; we just encode
            try out.append(a, '%');
            try out.append(a, hex_chars[(c >> 4) & 0xF]);
            try out.append(a, hex_chars[c & 0xF]);
        }
    }
}

/// Serializes the Set-Cookie VALUE (append with out_headers.add("set-cookie", ...)).
/// Attribute order matches C exactly:
/// `name=value; Max-Age=..; domain=..; path=..; HttpOnly;Partitioned;SameSite=..;secure;`
pub fn serializeCookie(a: Allocator, c: Cookie) CookieError![]u8 {
    if (c.name.len >= 32768) return error.CookieTooLong;
    if (c.value) |v| {
        if (v.len >= 131072) return error.CookieTooLong;
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);

    try writeCookieEscaped(&out, a, c.name, &cookie_name_valid);
    try out.append(a, '=');
    var max_age = c.max_age_s;
    if (c.value) |v| {
        try writeCookieEscaped(&out, a, v, &cookie_value_valid);
    } else {
        max_age = -1;
    }
    try out.appendSlice(a, "; ");
    if (max_age != 0) {
        try out.appendSlice(a, "Max-Age=");
        var buf: [12]u8 = undefined;
        try out.appendSlice(a, std.fmt.bufPrint(&buf, "{d}", .{max_age}) catch unreachable);
        try out.appendSlice(a, "; ");
    }
    if (c.domain) |d| {
        if (d.len > 0) {
            try out.appendSlice(a, "domain=");
            try out.appendSlice(a, d);
            try out.appendSlice(a, "; ");
        }
    }
    if (c.path) |p| {
        if (p.len > 0) {
            try out.appendSlice(a, "path=");
            try out.appendSlice(a, p);
            try out.appendSlice(a, "; ");
        }
    }
    if (c.http_only) try out.appendSlice(a, "HttpOnly;");
    if (c.partitioned) try out.appendSlice(a, "Partitioned;");
    switch (c.same_site) {
        .Default => {},
        .Lax => try out.appendSlice(a, "SameSite=Lax;"),
        .Strict => try out.appendSlice(a, "SameSite=Strict;"),
        .None => try out.appendSlice(a, "SameSite=None;"),
    }
    if (c.secure) try out.appendSlice(a, "secure;");
    return out.toOwnedSlice(a);
}
