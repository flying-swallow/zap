//! Wire-level characterization tests for zap's HTTP/1.1 behavior.
//!
//! These tests speak raw TCP to a running zap listener and pin down the
//! observable protocol contract (keep-alive, pipelining, chunked bodies,
//! error handling, header behavior). They define the acceptance gate for
//! swapping the facil.io C backend for the native Zig backend: both
//! backends must pass this suite unchanged.

const std = @import("std");
const zap = @import("zap");
const net = std.Io.net;

pub const std_options: std.Options = .{
    .log_level = .warn,
};

const HTTP1_PORT = 3091;

var client_err: ?anyerror = null;
var current_scenario: []const u8 = "none";

fn scenario(name: []const u8) void {
    current_scenario = name;
}

// ---------------------------------------------------------------------------
// server side: echo handlers exercising the Request API
// ---------------------------------------------------------------------------

fn onRequest(r: zap.Request) !void {
    const path = r.path orelse {
        try r.sendBody("NOPATH");
        return;
    };
    if (std.mem.eql(u8, path, "/hello")) {
        try r.sendBody("hello from zap");
    } else if (std.mem.eql(u8, path, "/query")) {
        r.parseQuery();
        var strbuf: [512]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&strbuf);
        const a = (r.getParamStr(fba.allocator(), "a") catch null) orelse "-";
        const b = (r.getParamStr(fba.allocator(), "b") catch null) orelse "-";
        var buf: [512]u8 = undefined;
        const out = try std.fmt.bufPrint(&buf, "a={s};b={s}", .{ a, b });
        try r.sendBody(out);
    } else if (std.mem.eql(u8, path, "/body")) {
        const body = r.body orelse "";
        var buf: [128]u8 = undefined;
        const head = try std.fmt.bufPrint(&buf, "len={d};", .{body.len});
        // avoid a giant stack buffer for the large-body scenario: hash the body
        var digest: [std.crypto.hash.Md5.digest_length]u8 = undefined;
        std.crypto.hash.Md5.hash(body, &digest, .{});
        var out: [128 + 2 * digest.len]u8 = undefined;
        const full = try std.fmt.bufPrint(&out, "{s}md5={x}", .{ head, &digest });
        try r.sendBody(full);
    } else if (std.mem.eql(u8, path, "/cookies")) {
        r.parseCookies(false);
        var strbuf: [512]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&strbuf);
        const foo = (r.getCookieStr(fba.allocator(), "foo") catch null) orelse "-";
        try r.setCookie(.{ .name = "baz", .value = "qux", .path = "/", .secure = false, .http_only = false });
        var buf: [512]u8 = undefined;
        const out = try std.fmt.bufPrint(&buf, "foo={s}", .{foo});
        try r.sendBody(out);
    } else {
        r.setStatus(.not_found);
        try r.sendBody("wire-404");
    }
}

// ---------------------------------------------------------------------------
// client side: raw TCP helpers
// ---------------------------------------------------------------------------

const Conn = struct {
    stream: net.Stream,
    io: std.Io,
    buf: [256 * 1024]u8 = undefined,
    filled: usize = 0,
    consumed: usize = 0,

    fn open(io: std.Io, port: u16) !Conn {
        const addr: net.IpAddress = .{ .ip4 = .loopback(port) };
        const stream = try addr.connect(io, .{ .mode = .stream });
        return .{ .stream = stream, .io = io };
    }

    fn close(self: *Conn) void {
        self.stream.close(self.io);
    }

    fn sendAll(self: *Conn, bytes: []const u8) !void {
        var wbuf: [4096]u8 = undefined;
        var w = self.stream.writer(self.io, &wbuf);
        try w.interface.writeAll(bytes);
        try w.interface.flush();
    }

    /// One low-level read into the internal buffer. Returns bytes read (0 on EOF).
    fn fill(self: *Conn) !usize {
        var dest: [1][]u8 = .{self.buf[self.filled..]};
        const n = self.stream.read(self.io, &dest) catch |err| switch (err) {
            error.ConnectionResetByPeer => return 0, // treat RST as close
            else => return err,
        };
        self.filled += n;
        return n;
    }

    const Response = struct {
        status: u16,
        head: []const u8,
        body: []const u8,

        /// case-insensitive lookup of a header value in the raw head
        fn header(self: Response, name: []const u8) ?[]const u8 {
            var lines = std.mem.splitSequence(u8, self.head, "\r\n");
            while (lines.next()) |line| {
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                if (std.ascii.eqlIgnoreCase(line[0..colon], name)) {
                    return std.mem.trim(u8, line[colon + 1 ..], " ");
                }
            }
            return null;
        }
    };

    /// Read exactly one HTTP response (headers + content-length body, or
    /// read-to-EOF when no content-length). Handles pipelined data already
    /// in the buffer.
    fn readResponse(self: *Conn) !Response {
        // read until we have the full header block
        const head_end = while (true) {
            if (std.mem.indexOf(u8, self.buf[self.consumed..self.filled], "\r\n\r\n")) |i| {
                break self.consumed + i;
            }
            if (try self.fill() == 0) return error.ClosedBeforeHeaders;
        };
        const head = self.buf[self.consumed .. head_end + 2];
        const body_start = head_end + 4;

        if (head.len < 12 or !std.mem.startsWith(u8, head, "HTTP/1.")) return error.BadStatusLine;
        const status = try std.fmt.parseInt(u16, head[9..12], 10);

        var resp: Response = .{ .status = status, .head = head, .body = &.{} };
        if (resp.header("Content-Length")) |cl_str| {
            const cl = try std.fmt.parseInt(usize, cl_str, 10);
            while (self.filled < body_start + cl) {
                if (try self.fill() == 0) return error.ClosedMidBody;
            }
            resp.body = self.buf[body_start .. body_start + cl];
            self.consumed = body_start + cl;
        } else {
            // no content-length: read until close
            while (try self.fill() != 0) {}
            resp.body = self.buf[body_start..self.filled];
            self.consumed = self.filled;
        }
        return resp;
    }

    /// Expect the server to close the connection (EOF or RST) without
    /// further data.
    fn expectClosed(self: *Conn) !void {
        if (self.consumed != self.filled) return error.UnexpectedTrailingData;
        const n = try self.fill();
        if (n != 0) return error.ExpectedClose;
    }

    /// Read and discard everything until the server closes the connection.
    fn drainToClose(self: *Conn) !void {
        while (try self.fill() != 0) {
            // reclaim buffer space; we don't care about the contents
            self.filled = self.consumed;
        }
    }
};

fn expectBody(resp: Conn.Response, expected: []const u8) !void {
    try std.testing.expectEqualStrings(expected, resp.body);
}

// ---------------------------------------------------------------------------
// scenarios
// ---------------------------------------------------------------------------

fn runScenarios(io: std.Io) !void {
    // --- basic GET + response invariants -----------------------------------
    {
        scenario("basic GET + keep-alive");
        var c = try Conn.open(io, HTTP1_PORT);
        defer c.close();
        try c.sendAll("GET /hello HTTP/1.1\r\nHost: t\r\n\r\n");
        const r = try c.readResponse();
        try std.testing.expectEqual(@as(u16, 200), r.status);
        try expectBody(r, "hello from zap");
        try std.testing.expect(r.header("Content-Length") != null);
        try std.testing.expect(r.header("Date") != null);

        // --- keep-alive: same connection serves a second request -----------
        try c.sendAll("GET /hello HTTP/1.1\r\nHost: t\r\n\r\n");
        const r2 = try c.readResponse();
        try std.testing.expectEqual(@as(u16, 200), r2.status);
        try expectBody(r2, "hello from zap");
    }

    // --- pipelining: two requests in one write, two responses in order -----
    {
        scenario("pipelining");
        var c = try Conn.open(io, HTTP1_PORT);
        defer c.close();
        try c.sendAll("GET /hello HTTP/1.1\r\nHost: t\r\n\r\n" ++
            "GET /missing HTTP/1.1\r\nHost: t\r\n\r\n");
        const r1 = try c.readResponse();
        try std.testing.expectEqual(@as(u16, 200), r1.status);
        try expectBody(r1, "hello from zap");
        const r2 = try c.readResponse();
        try std.testing.expectEqual(@as(u16, 404), r2.status);
        try expectBody(r2, "wire-404");
    }

    // --- Connection: close is honored ---------------------------------------
    {
        scenario("connection close");
        var c = try Conn.open(io, HTTP1_PORT);
        defer c.close();
        try c.sendAll("GET /hello HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
        const r = try c.readResponse();
        try std.testing.expectEqual(@as(u16, 200), r.status);
        try expectBody(r, "hello from zap");
        try c.expectClosed();
    }

    // --- HTTP/1.0 defaults to close -----------------------------------------
    {
        scenario("http/1.0 close");
        var c = try Conn.open(io, HTTP1_PORT);
        defer c.close();
        try c.sendAll("GET /hello HTTP/1.0\r\nHost: t\r\n\r\n");
        const r = try c.readResponse();
        try std.testing.expectEqual(@as(u16, 200), r.status);
        try expectBody(r, "hello from zap");
        try c.expectClosed();
    }

    // --- query parsing incl. percent decoding -------------------------------
    {
        scenario("query parsing");
        var c = try Conn.open(io, HTTP1_PORT);
        defer c.close();
        try c.sendAll("GET /query?a=1&b=hello%20world HTTP/1.1\r\nHost: t\r\n\r\n");
        const r = try c.readResponse();
        try std.testing.expectEqual(@as(u16, 200), r.status);
        try expectBody(r, "a=1;b=hello world");
    }

    // --- POST body with Content-Length --------------------------------------
    {
        scenario("post content-length");
        var c = try Conn.open(io, HTTP1_PORT);
        defer c.close();
        const payload = "some plain body";
        var req_buf: [256]u8 = undefined;
        const req = try std.fmt.bufPrint(
            &req_buf,
            "POST /body HTTP/1.1\r\nHost: t\r\nContent-Length: {d}\r\n\r\n{s}",
            .{ payload.len, payload },
        );
        try c.sendAll(req);
        const r = try c.readResponse();
        try std.testing.expectEqual(@as(u16, 200), r.status);
        var digest: [std.crypto.hash.Md5.digest_length]u8 = undefined;
        std.crypto.hash.Md5.hash(payload, &digest, .{});
        var expected_buf: [128]u8 = undefined;
        const expected = try std.fmt.bufPrint(&expected_buf, "len={d};md5={x}", .{ payload.len, &digest });
        try expectBody(r, expected);
    }

    // --- POST body with chunked transfer-encoding ---------------------------
    {
        scenario("post chunked");
        var c = try Conn.open(io, HTTP1_PORT);
        defer c.close();
        try c.sendAll("POST /body HTTP/1.1\r\nHost: t\r\nTransfer-Encoding: chunked\r\n\r\n" ++
            "5\r\nhello\r\n" ++
            "6\r\n world\r\n" ++
            "0\r\n\r\n");
        const r = try c.readResponse();
        try std.testing.expectEqual(@as(u16, 200), r.status);
        const payload = "hello world";
        var digest: [std.crypto.hash.Md5.digest_length]u8 = undefined;
        std.crypto.hash.Md5.hash(payload, &digest, .{});
        var expected_buf: [128]u8 = undefined;
        const expected = try std.fmt.bufPrint(&expected_buf, "len={d};md5={x}", .{ payload.len, &digest });
        try expectBody(r, expected);
    }

    // --- large body (bigger than the 8KiB connection buffer, spills) --------
    {
        scenario("large body");
        var c = try Conn.open(io, HTTP1_PORT);
        defer c.close();
        const payload_len = 100 * 1024;
        var payload: [payload_len]u8 = undefined;
        for (&payload, 0..) |*p, i| p.* = 'a' + @as(u8, @intCast(i % 26));
        var head_buf: [256]u8 = undefined;
        const head = try std.fmt.bufPrint(
            &head_buf,
            "POST /body HTTP/1.1\r\nHost: t\r\nContent-Length: {d}\r\n\r\n",
            .{payload_len},
        );
        try c.sendAll(head);
        try c.sendAll(&payload);
        const r = try c.readResponse();
        try std.testing.expectEqual(@as(u16, 200), r.status);
        var digest: [std.crypto.hash.Md5.digest_length]u8 = undefined;
        std.crypto.hash.Md5.hash(&payload, &digest, .{});
        var expected_buf: [128]u8 = undefined;
        const expected = try std.fmt.bufPrint(&expected_buf, "len={d};md5={x}", .{ payload_len, &digest });
        try expectBody(r, expected);
    }

    // --- cookie round-trip ---------------------------------------------------
    {
        scenario("cookie round-trip");
        var c = try Conn.open(io, HTTP1_PORT);
        defer c.close();
        try c.sendAll("GET /cookies HTTP/1.1\r\nHost: t\r\nCookie: foo=bar\r\n\r\n");
        const r = try c.readResponse();
        try std.testing.expectEqual(@as(u16, 200), r.status);
        try expectBody(r, "foo=bar");
        const set_cookie = r.header("Set-Cookie") orelse return error.MissingSetCookie;
        try std.testing.expect(std.mem.startsWith(u8, set_cookie, "baz=qux"));
    }

    // --- header lookup is case-insensitive on the request side --------------
    {
        scenario("header case-insensitive");
        var c = try Conn.open(io, HTTP1_PORT);
        defer c.close();
        try c.sendAll("GET /cookies HTTP/1.1\r\nHost: t\r\ncOoKiE: foo=bar\r\n\r\n");
        const r = try c.readResponse();
        try expectBody(r, "foo=bar");
    }

    // --- malformed request line: error status and/or close ------------------
    {
        scenario("malformed request line");
        var c = try Conn.open(io, HTTP1_PORT);
        defer c.close();
        try c.sendAll("THIS IS GARBAGE\r\n\r\n");
        if (c.readResponse()) |r| {
            try std.testing.expect(r.status >= 400);
            try c.expectClosed();
        } else |err| switch (err) {
            error.ClosedBeforeHeaders => {}, // silent close is acceptable
            else => return err,
        }
    }

    // --- oversized single header line: error and close ----------------------
    {
        scenario("oversized header");
        var c = try Conn.open(io, HTTP1_PORT);
        defer c.close();
        const big_len = 64 * 1024;
        var big: [big_len]u8 = undefined;
        @memset(&big, 'x');
        // the server may abort the connection while we are still sending;
        // a failed write is an acceptable rejection
        blk: {
            c.sendAll("GET /hello HTTP/1.1\r\nHost: t\r\nX-Big: ") catch break :blk;
            c.sendAll(&big) catch break :blk;
            c.sendAll("\r\n\r\n") catch break :blk;
        }
        if (c.readResponse()) |r| {
            // facil.io answers 413; it may emit a second error response for the
            // leftover bytes before closing, so only require error-then-close
            try std.testing.expect(r.status >= 400);
            c.consumed = c.filled; // discard any extra error responses
            try c.drainToClose();
        } else |err| switch (err) {
            error.ClosedBeforeHeaders => {},
            else => return err,
        }
    }
}

fn clientMain() void {
    defer zap.stop();
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    runScenarios(io) catch |err| {
        std.debug.print("wire client failed in scenario '{s}': {t}\n", .{ current_scenario, err });
        client_err = err;
    };
}

test "wire: http1 protocol characterization" {
    var listener = zap.HttpListener.init(.{
        .port = HTTP1_PORT,
        .on_request = onRequest,
        .log = false,
        .max_clients = 32,
    });
    try listener.listen();

    const thread = try std.Thread.spawn(.{}, clientMain, .{});
    defer thread.join();

    zap.start(.{ .threads = 1, .workers = 1 });

    if (client_err) |err| return err;
}
