//! Unit tests for the native request data model (src/http1/request_data.zig)
//! and response serializer (src/http1/response.zig). Behavior is pinned
//! against facil.io's C semantics (see doc/native-backend.md).
const std = @import("std");
const http1 = @import("native").http1;
const request_data = http1.request_data;
const response = http1.response;

const HeaderMap = request_data.HeaderMap;
const OutHeaders = request_data.OutHeaders;
const Body = request_data.Body;
const Value = request_data.Value;
const ValueMap = request_data.ValueMap;

// ---------------------------------------------------------------------------
// HeaderMap
// ---------------------------------------------------------------------------

test "HeaderMap: multi-value collection and lookup" {
    const a = std.testing.allocator;
    var m = HeaderMap{};
    defer m.deinit(a);

    try m.add(a, "host", "example.com");
    try m.add(a, "accept", "text/html");
    try m.add(a, "set-cookie", "a=1");
    try m.add(a, "set-cookie", "b=2");
    try m.add(a, "set-cookie", "c=3");

    try std.testing.expectEqual(@as(usize, 3), m.count());
    try std.testing.expectEqualStrings("example.com", m.get("host").?);
    try std.testing.expectEqualStrings("a=1", m.get("set-cookie").?);
    try std.testing.expect(m.get("missing") == null);

    const e = m.getEntry("set-cookie").?;
    try std.testing.expectEqual(@as(usize, 3), e.value.list.items.len);
    try std.testing.expectEqualStrings("c=3", e.value.list.items[2]);
}

// ---------------------------------------------------------------------------
// OutHeaders
// ---------------------------------------------------------------------------

test "OutHeaders: add / setIfMissing / replace / exact-case lookup" {
    const a = std.testing.allocator;
    var h = OutHeaders{};
    defer h.deinit(a);

    try h.add(a, "content-type", "text/plain");
    try h.setIfMissing(a, "content-type", "IGNORED");
    try std.testing.expectEqualStrings("text/plain", h.get("content-type").?);

    try h.replace(a, "content-type", "application/json");
    try std.testing.expectEqualStrings("application/json", h.get("content-type").?);
    try std.testing.expectEqual(@as(usize, 1), h.getEntry("content-type").?.values.items.len);

    // exact-case semantics (fiobj hash equality): "Connection" != "connection"
    try h.add(a, "Connection", "close");
    try std.testing.expect(h.getEntry("connection") == null);
    try std.testing.expect(h.getEntry("Connection") != null);

    // repeated add -> multiple values (multi Set-Cookie)
    try h.add(a, "set-cookie", "a=1; secure;");
    try h.add(a, "set-cookie", "b=2; secure;");
    try std.testing.expectEqual(@as(usize, 2), h.getEntry("set-cookie").?.values.items.len);

    // values are copied at call time
    var buf: [8]u8 = .{ 'v', 'o', 'l', 'a', 't', 'i', 'l', 'e' };
    try h.add(a, "x-temp", buf[0..]);
    buf[0] = 'X';
    try std.testing.expectEqualStrings("volatile", h.get("x-temp").?);
}

// ---------------------------------------------------------------------------
// Body
// ---------------------------------------------------------------------------

test "Body: ram storage" {
    const a = std.testing.allocator;
    var b = Body.initRam();
    defer b.deinit(a);
    try b.append(a, "hello ");
    try b.append(a, "world");
    try std.testing.expectEqual(@as(u64, 11), b.len());
    try std.testing.expectEqualStrings("hello world", (try b.materialize(a)).?);

    var window: [5]u8 = undefined;
    const n = try b.pread(&window, 6);
    try std.testing.expectEqualStrings("world", window[0..n]);
}

test "Body: tmpfile spill and materialization" {
    const a = std.testing.allocator;
    var b = try Body.initTmpFile();
    defer b.deinit(a);

    // write > 8KiB in chunks and md5 both sides
    var expected_hash: [16]u8 = undefined;
    {
        var md5 = std.crypto.hash.Md5.init(.{});
        var chunk: [1024]u8 = undefined;
        var i: usize = 0;
        while (i < 20) : (i += 1) {
            @memset(&chunk, 'a' + @as(u8, @intCast(i)));
            md5.update(&chunk);
            try b.append(a, &chunk);
        }
        md5.final(&expected_hash);
    }
    try std.testing.expectEqual(@as(u64, 20 * 1024), b.len());

    const full = (try b.materialize(a)).?;
    var actual_hash: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(full, &actual_hash, .{});
    try std.testing.expectEqualSlices(u8, &expected_hash, &actual_hash);

    // second materialize returns the cached slice
    const again = (try b.materialize(a)).?;
    try std.testing.expectEqual(full.ptr, again.ptr);

    // windowed read without touching the cache
    var window: [4]u8 = undefined;
    _ = try b.pread(&window, 1024);
    try std.testing.expectEqualStrings("bbbb", &window);
}

test "Body: empty" {
    const a = std.testing.allocator;
    var b = Body{};
    defer b.deinit(a);
    try std.testing.expectEqual(@as(u64, 0), b.len());
    try std.testing.expect((try b.materialize(a)) == null);
}

// ---------------------------------------------------------------------------
// Value / ValueMap
// ---------------------------------------------------------------------------

test "ValueMap: insertion order and nested values" {
    const a = std.testing.allocator;
    var m = ValueMap{};
    defer m.deinit(a);

    try m.put(a, "z", .{ .int = 1 });
    try m.put(a, "a", .{ .str = "two" });
    try m.put(a, "m", .{ .boolean = true });

    // insertion order preserved (pinned by test_http_params on fiobj)
    const keys = m.map.keys();
    try std.testing.expectEqualStrings("z", keys[0]);
    try std.testing.expectEqualStrings("a", keys[1]);
    try std.testing.expectEqualStrings("m", keys[2]);

    const s = try m.get("z").?.toOwnedString(a);
    defer a.free(s);
    try std.testing.expectEqualStrings("1", s);
}

// ---------------------------------------------------------------------------
// status lines
// ---------------------------------------------------------------------------

test "statusLine: known, unknown fallback quirk, 306 typo" {
    try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r\n", response.statusLine(200));
    try std.testing.expectEqualStrings("HTTP/1.1 404 Not Found\r\n", response.statusLine(404));
    try std.testing.expectEqualStrings("HTTP/1.1 431 Request Header Fields Too Large\r\n", response.statusLine(431));
    // C quirk: unknown status -> the 500 line (fio indexes status2str[400])
    try std.testing.expectEqualStrings("HTTP/1.1 500 Internal Server Error\r\n", response.statusLine(599));
    try std.testing.expectEqualStrings("HTTP/1.1 500 Internal Server Error\r\n", response.statusLine(310));
    try std.testing.expectEqualStrings("HTTP/1.1 500 Internal Server Error\r\n", response.statusLine(42));
    // the vendored table's 306 typo, kept verbatim
    try std.testing.expectEqualStrings("HTTP/1.1 306 (Unused), \r\n", response.statusLine(306));
}

// ---------------------------------------------------------------------------
// date
// ---------------------------------------------------------------------------

test "formatHttpDate: RFC 7231" {
    var buf: [response.date_len]u8 = undefined;
    // classic RFC example: Sun, 06 Nov 1994 08:49:37 GMT
    try std.testing.expectEqualStrings("Sun, 06 Nov 1994 08:49:37 GMT", response.formatHttpDate(&buf, 784111777));
    // epoch zero
    try std.testing.expectEqualStrings("Thu, 01 Jan 1970 00:00:00 GMT", response.formatHttpDate(&buf, 0));
    // leap-year day
    try std.testing.expectEqualStrings("Sat, 29 Feb 2020 12:00:00 GMT", response.formatHttpDate(&buf, 1582977600));
}

test "httpDate: per-second cache" {
    const d1 = response.httpDate(784111777);
    try std.testing.expectEqualStrings("Sun, 06 Nov 1994 08:49:37 GMT", d1);
    const d2 = response.httpDate(784111777);
    try std.testing.expectEqual(d1.ptr, d2.ptr);
    const d3 = response.httpDate(784111778);
    try std.testing.expectEqualStrings("Sun, 06 Nov 1994 08:49:38 GMT", d3);
}

test "addDate and addContentLength honor existing headers" {
    const a = std.testing.allocator;
    var h = OutHeaders{};
    defer h.deinit(a);

    try response.addDate(&h, a, 784111777);
    try std.testing.expectEqualStrings("Sun, 06 Nov 1994 08:49:37 GMT", h.get("date").?);
    try std.testing.expectEqualStrings("Sun, 06 Nov 1994 08:49:37 GMT", h.get("last-modified").?);

    // user-set values are not overwritten
    var h2 = OutHeaders{};
    defer h2.deinit(a);
    try h2.add(a, "date", "custom");
    try h2.add(a, "last-modified", "custom2");
    try response.addDate(&h2, a, 784111777);
    try std.testing.expectEqualStrings("custom", h2.get("date").?);
    try std.testing.expectEqualStrings("custom2", h2.get("last-modified").?);

    try response.addContentLength(&h, a, 12345);
    try std.testing.expectEqualStrings("12345", h.get("content-length").?);
    try response.addContentLength(&h, a, 999);
    try std.testing.expectEqualStrings("12345", h.get("content-length").?);
}

// ---------------------------------------------------------------------------
// writeHead
// ---------------------------------------------------------------------------

fn head(a: std.mem.Allocator, status: usize, h: *OutHeaders, ctx: response.ConnContext, expect_close: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const r = try response.writeHead(&out, a, status, h, ctx);
    try std.testing.expectEqual(expect_close, r.close);
    return out.toOwnedSlice(a);
}

test "writeHead: connection decision tree (headers2str parity)" {
    const a = std.testing.allocator;

    // no request connection header, HTTP/1.1 -> keep-alive
    {
        var h = OutHeaders{};
        defer h.deinit(a);
        const s = try head(a, 200, &h, .{ .http_1_1 = true }, false);
        defer a.free(s);
        try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r\nconnection:keep-alive\r\n\r\n", s);
    }
    // no request connection header, HTTP/1.0 -> close
    {
        var h = OutHeaders{};
        defer h.deinit(a);
        const s = try head(a, 200, &h, .{ .http_1_1 = false }, true);
        defer a.free(s);
        try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r\nconnection:close\r\n\r\n", s);
    }
    // request "keep-alive" (HTTP/1.0 style) -> keep-alive
    {
        var h = OutHeaders{};
        defer h.deinit(a);
        const s = try head(a, 200, &h, .{ .http_1_1 = false, .request_connection = "keep-alive" }, false);
        defer a.free(s);
        try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r\nconnection:keep-alive\r\n\r\n", s);
    }
    // request "close" -> close
    {
        var h = OutHeaders{};
        defer h.deinit(a);
        const s = try head(a, 200, &h, .{ .http_1_1 = true, .request_connection = "close" }, true);
        defer a.free(s);
        try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r\nconnection:close\r\n\r\n", s);
    }
    // explicit outgoing connection header wins; written by the header loop
    {
        var h = OutHeaders{};
        defer h.deinit(a);
        try h.add(a, "connection", "close");
        const s = try head(a, 200, &h, .{ .http_1_1 = true }, true);
        defer a.free(s);
        try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r\nconnection:close\r\n\r\n", s);
    }
    // forced close (ctx.close) with no headers -> close line
    {
        var h = OutHeaders{};
        defer h.deinit(a);
        const s = try head(a, 200, &h, .{ .http_1_1 = true, .close = true }, true);
        defer a.free(s);
        try std.testing.expectEqualStrings("HTTP/1.1 200 OK\r\nconnection:close\r\n\r\n", s);
    }
}

test "writeHead: header lines, multi-value, no space after colon" {
    const a = std.testing.allocator;
    var h = OutHeaders{};
    defer h.deinit(a);
    try h.add(a, "content-type", "text/plain");
    try h.add(a, "set-cookie", "a=1;");
    try h.add(a, "set-cookie", "b=2;");
    const s = try head(a, 404, &h, .{ .http_1_1 = true }, false);
    defer a.free(s);
    try std.testing.expectEqualStrings(
        "HTTP/1.1 404 Not Found\r\n" ++
            "connection:keep-alive\r\n" ++
            "content-type:text/plain\r\n" ++
            "set-cookie:a=1;\r\n" ++
            "set-cookie:b=2;\r\n" ++
            "\r\n",
        s,
    );
}

// ---------------------------------------------------------------------------
// cookies
// ---------------------------------------------------------------------------

fn expectCookie(expected: []const u8, c: response.Cookie) !void {
    const a = std.testing.allocator;
    const s = try response.serializeCookie(a, c);
    defer a.free(s);
    try std.testing.expectEqualStrings(expected, s);
}

test "serializeCookie: attribute order and flags (http_set_cookie parity)" {
    try expectCookie("n=v; HttpOnly;secure;", .{ .name = "n", .value = "v" });
    try expectCookie("n=v; Max-Age=3600; HttpOnly;secure;", .{ .name = "n", .value = "v", .max_age_s = 3600 });
    try expectCookie(
        "n=v; Max-Age=60; domain=example.com; path=/x; HttpOnly;secure;",
        .{ .name = "n", .value = "v", .max_age_s = 60, .domain = "example.com", .path = "/x" },
    );
    // deleting: null value forces Max-Age=-1
    try expectCookie("n=; Max-Age=-1; HttpOnly;secure;", .{ .name = "n", .value = null });
    // flag variations
    try expectCookie("n=v; secure;", .{ .name = "n", .value = "v", .http_only = false });
    try expectCookie("n=v; HttpOnly;", .{ .name = "n", .value = "v", .secure = false });
    try expectCookie(
        "n=v; HttpOnly;Partitioned;SameSite=Lax;secure;",
        .{ .name = "n", .value = "v", .partitioned = true, .same_site = .Lax },
    );
    try expectCookie(
        "n=v; HttpOnly;SameSite=Strict;secure;",
        .{ .name = "n", .value = "v", .same_site = .Strict },
    );
    try expectCookie(
        "n=v; HttpOnly;SameSite=None;secure;",
        .{ .name = "n", .value = "v", .same_site = .None },
    );
}

test "serializeCookie: illegal characters are percent-encoded" {
    try expectCookie("a%20b=sp%20ace; HttpOnly;secure;", .{ .name = "a b", .value = "sp ace" });
    try expectCookie("n=a%3Bb; HttpOnly;secure;", .{ .name = "n", .value = "a;b" });
    try expectCookie("n=a%2Cb; HttpOnly;secure;", .{ .name = "n", .value = "a,b" });
    // '=' is not a valid cookie-name char in C's table either
    try expectCookie("a%3Db=v; HttpOnly;secure;", .{ .name = "a=b", .value = "v" });
    // value allows more than name: ()/:<=>?@[]{}
    try expectCookie("n=(v)/[ok]; HttpOnly;secure;", .{ .name = "n", .value = "(v)/[ok]" });
}

test "serializeCookie: size limits" {
    const a = std.testing.allocator;
    const big_name = try a.alloc(u8, 32768);
    defer a.free(big_name);
    @memset(big_name, 'n');
    try std.testing.expectError(error.CookieTooLong, response.serializeCookie(a, .{ .name = big_name, .value = "v" }));
}
