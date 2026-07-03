//! Differential test: the native HTTP/1 parser (src/http1/parser.zig) vs the
//! vendored facil.io C parser (via src/tests/c/http1_ref.c).
//!
//! Both parsers are driven through an identical rolling-buffer feed loop
//! (mirroring http1.c's consume loop) and record their callback streams in
//! the same binary encoding; the streams must match byte-for-byte — for
//! whole-buffer feeds AND for every possible split point (resumability).
//!
//! Known, deliberate deviations (excluded from equality, asserted
//! separately — see doc/native-backend.md):
//!   - Content-Length + Transfer-Encoding together → native rejects
//!   - negative chunk sizes → native rejects (C pointer-underflows, UB)
const std = @import("std");
const Allocator = std.mem.Allocator;
const http1 = @import("native").http1.parser;

// C reference wrapper (see src/tests/c/http1_ref.c)
extern fn zap_ref_set_sink(buf: [*]u8, capa: usize) void;
extern fn zap_ref_sink_len() usize;
extern fn zap_ref_sink_overflow() c_int;
extern fn zap_ref_parser_size() usize;
extern fn zap_ref_parser_init(parser: *anyopaque) void;
extern fn zap_ref_parse(parser: *anyopaque, buffer: [*]u8, length: usize) usize;

/// bytes of 0xFF poison appended past the C parser's buffer: it reads a few
/// bytes beyond `length` in some states (the native parser is fully bounded)
const c_sentinel_pad = 16;

// ---------------------------------------------------------------------------
// native-side event recorder (mirrors the C encoding)
// ---------------------------------------------------------------------------

const Recorder = struct {
    a: Allocator,
    out: std.ArrayList(u8) = .empty,
    parser: ?*NativeParser = null,
    oom: bool = false,

    fn bytes(self: *Recorder, data: []const u8) void {
        self.out.appendSlice(self.a, data) catch {
            self.oom = true;
        };
    }
    fn tag(self: *Recorder, t: u8) void {
        self.bytes(&[1]u8{t});
    }
    fn u32le(self: *Recorder, v: u32) void {
        self.bytes(&std.mem.toBytes(std.mem.nativeToLittle(u32, v)));
    }
    fn u64le(self: *Recorder, v: u64) void {
        self.bytes(&std.mem.toBytes(std.mem.nativeToLittle(u64, v)));
    }
    fn slice(self: *Recorder, t: u8, s: []const u8) void {
        self.tag(t);
        self.u32le(@intCast(s.len));
        self.bytes(s);
    }

    pub fn onMethod(self: *Recorder, m: []u8) bool {
        self.slice('M', m);
        return true;
    }
    pub fn onStatus(self: *Recorder, status: i64, s: []u8) bool {
        self.tag('S');
        self.u64le(@bitCast(status));
        self.u32le(@intCast(s.len));
        self.bytes(s);
        return true;
    }
    pub fn onPath(self: *Recorder, p: []u8) bool {
        self.slice('P', p);
        return true;
    }
    pub fn onQuery(self: *Recorder, q: []u8) bool {
        self.slice('Q', q);
        return true;
    }
    pub fn onVersion(self: *Recorder, v: []u8) bool {
        self.slice('V', v);
        return true;
    }
    pub fn onHeader(self: *Recorder, name: []u8, value: []u8) bool {
        self.tag('H');
        self.u32le(@intCast(name.len));
        self.bytes(name);
        self.u32le(@intCast(value.len));
        self.bytes(value);
        return true;
    }
    pub fn onBodyChunk(self: *Recorder, data: []u8) bool {
        self.slice('B', data);
        return true;
    }
    pub fn onRequest(self: *Recorder) bool {
        self.tag('R');
        self.u64le(@intCast(self.parser.?.state.next.?));
        return true;
    }
    pub fn onResponse(self: *Recorder) bool {
        self.tag('O');
        self.u64le(@intCast(self.parser.?.state.next.?));
        return true;
    }
    pub fn onError(self: *Recorder) void {
        self.tag('X');
    }
};

const NativeParser = http1.Parser(Recorder);

// ---------------------------------------------------------------------------
// feed runners: identical rolling-buffer loop for both parsers
// ---------------------------------------------------------------------------

fn runNative(a: Allocator, feeds: []const []const u8, events: *std.ArrayList(u8)) !void {
    var rec = Recorder{ .a = a };
    defer rec.out.deinit(a);
    var parser = NativeParser.init(&rec);
    rec.parser = &parser;

    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(a);
    for (feeds) |feed| {
        try pending.appendSlice(a, feed);
        while (pending.items.len > 0) {
            const consumed = parser.parse(pending.items);
            if (consumed == 0) break;
            try pending.replaceRange(a, 0, consumed, &.{});
        }
    }
    try std.testing.expect(!rec.oom);
    try events.appendSlice(a, rec.out.items);
}

fn runRef(a: Allocator, feeds: []const []const u8, events: *std.ArrayList(u8), sink_size: usize) !void {
    var parser_state: [128]u8 align(16) = undefined;
    std.debug.assert(zap_ref_parser_size() <= parser_state.len);
    zap_ref_parser_init(@ptrCast(&parser_state));

    const sink = try a.alloc(u8, sink_size);
    defer a.free(sink);
    zap_ref_set_sink(sink.ptr, sink.len);

    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(a);
    for (feeds) |feed| {
        try pending.appendSlice(a, feed);
        while (pending.items.len > 0) {
            // poison the bytes past the buffer that the C parser may read
            try pending.ensureUnusedCapacity(a, c_sentinel_pad);
            @memset(pending.items.ptr[pending.items.len..][0..c_sentinel_pad], 0xFF);
            const consumed = zap_ref_parse(@ptrCast(&parser_state), pending.items.ptr, pending.items.len);
            if (consumed == 0) break;
            try pending.replaceRange(a, 0, consumed, &.{});
        }
    }
    try std.testing.expect(zap_ref_sink_overflow() == 0);
    try events.appendSlice(a, sink[0..zap_ref_sink_len()]);
}

fn expectSameEvents(a: Allocator, feeds: []const []const u8) !void {
    var native_events: std.ArrayList(u8) = .empty;
    defer native_events.deinit(a);
    var ref_events: std.ArrayList(u8) = .empty;
    defer ref_events.deinit(a);

    var total: usize = 0;
    for (feeds) |f| total += f.len;

    try runNative(a, feeds, &native_events);
    try runRef(a, feeds, &ref_events, @max(1 << 20, total * 4 + 4096));
    try std.testing.expectEqualSlices(u8, ref_events.items, native_events.items);
}

/// whole buffer + every 2-way split + a few 3-way splits
fn differential(a: Allocator, input: []const u8) !void {
    try expectSameEvents(a, &.{input});
    var i: usize = 1;
    while (i < input.len) : (i += 1) {
        try expectSameEvents(a, &.{ input[0..i], input[i..] });
    }
    if (input.len >= 3) {
        const third = input.len / 3;
        try expectSameEvents(a, &.{
            input[0..third],
            input[third .. 2 * third],
            input[2 * third ..],
        });
        // byte-at-a-time drip for one representative case is covered by the
        // 2-way splits (parser state is the same after any resume point)
    }
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    outer: while (i + needle.len <= haystack.len) : (i += 1) {
        for (needle, haystack[i..][0..needle.len]) |n, h| {
            if (std.ascii.toLower(n) != std.ascii.toLower(h)) continue :outer;
        }
        return true;
    }
    return false;
}

/// true when the input hits a documented deviation (excluded from equality)
fn hitsDeviation(input: []const u8) bool {
    return containsIgnoreCase(input, "transfer-encoding") and
        containsIgnoreCase(input, "content-length");
}

// ---------------------------------------------------------------------------
// corpus
// ---------------------------------------------------------------------------

const corpus = [_][]const u8{
    "GET / HTTP/1.1\r\n\r\n",
    "GET /foo?a=1&b=2 HTTP/1.1\r\nHost: example.com\r\n\r\n",
    "GET /q? HTTP/1.1\r\n\r\n", // empty query is not reported
    "get /lower http/1.1\r\n\r\n",
    "OPTIONS * HTTP/1.1\r\n\r\n",
    "HEAD /h HTTP/1.0\r\nConnection: keep-alive\r\n\r\n",
    " GET /leading-space HTTP/1.1\r\n\r\n",
    "\r\n\r\nGET /after-crlfs HTTP/1.1\r\n\r\n",
    "GET / HTTP/1.1\nHost: lf-only\n\n",
    "GET  /double-space HTTP/1.1\r\n\r\n",
    "G\r\n\r\n",
    "GARBAGE\r\n\r\n",
    "\x01\x02\x03\r\n\r\n",
    // headers
    "GET / HTTP/1.1\r\nX-Empty:\r\nX-Padded:   v  \r\n\r\n",
    "GET / HTTP/1.1\r\nMiXeD-CaSe: V\r\nUPPER: X\r\n\r\n",
    "GET / HTTP/1.1\r\nBad Header: v\r\n\r\n", // space before colon
    "GET / HTTP/1.1\r\nNoColon\r\n\r\n",
    "GET / HTTP/1.1\r\nFold: a\r\n b\r\n\r\n", // obs-fold continuation
    "GET / HTTP/1.1\r\n:empty-name: v\r\n\r\n",
    "GET / HTTP/1.1\r\nTab:\tv\r\n\r\n",
    // content-length bodies
    "POST /p HTTP/1.1\r\nContent-Length: 5\r\n\r\nhello",
    "POST /p HTTP/1.1\r\nContent-Length: 0\r\n\r\n",
    "POST /p HTTP/1.1\r\ncontent-length: 5\r\ncontent-length: 5\r\n\r\nhello",
    "POST /p HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\nhello!",
    "POST /p HTTP/1.1\r\nContent-Length:  +42 \r\n\r\n",
    "POST /p HTTP/1.1\r\nContent-Length: 99999999999999999999999\r\n\r\n",
    "POST /big HTTP/1.1\r\nContent-Length: 20\r\n\r\n01234567890123456789",
    // chunked bodies (no content-length anywhere — deviation exclusion)
    "POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n",
    "POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
    "POST /c HTTP/1.1\r\nTransfer-Encoding: gzip, chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n",
    "POST /c HTTP/1.1\r\nTransfer-Encoding: gzip\r\n\r\n",
    "POST /c HTTP/1.1\r\ntransfer-encoding: CHUNKED\r\n\r\n2\r\nab\r\n0\r\n\r\n",
    "POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nab\r\n3\r\ncde\r\n0\r\n\r\n",
    "POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5;ext=1\r\nhello\r\n0\r\n\r\n", // chunk ext
    "POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\nA\r\n0123456789\r\n0\r\n\r\n", // hex size
    "POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0xA\r\n0123456789\r\n0\r\n\r\n",
    "POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\nX-Trail: 1\r\nDropped: x\r\nserver-timing: t\r\n\r\n",
    "POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhelloXX0\r\n\r\n", // missing chunk EOL
    // absolute-form URIs
    "GET http://example.com/abs/path?x=1 HTTP/1.1\r\n\r\n",
    "GET http://example.com HTTP/1.1\r\n\r\n",
    "GET https://h/ HTTP/1.1\r\n\r\n",
    "GET http:/notabs HTTP/1.1\r\n\r\n",
    // responses
    "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nab",
    "HTTP/1.1 404 Not Found\r\n\r\n",
    "HTTP/1.1 200\r\n\r\n", // no status text -> error
    "HTTPX / HTTP/1.1\r\n\r\n", // "HTTP" prefix forces response-line parsing
    // pipelining
    "GET /a HTTP/1.1\r\n\r\nGET /b HTTP/1.1\r\nHost: x\r\n\r\n",
    "GET /a HTTP/1.1\r\n\r\nPOST /b HTTP/1.1\r\nContent-Length: 3\r\n\r\nxyzGET /c HTTP/1.1\r\n\r\n",
    // incomplete tails (equality on "need more data" behavior)
    "GET / HTTP/1.1\r\nHost: exam",
    "POST /p HTTP/1.1\r\nContent-Length: 10\r\n\r\nhello",
    "POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhel",
    "POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n",
};

test "differential: corpus, whole and split at every byte" {
    const a = std.testing.allocator;
    for (corpus) |input| {
        std.debug.assert(!hitsDeviation(input));
        try differential(a, input);
    }
}

test "differential: random pipelined streams" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const rnd = prng.random();
    var round: usize = 0;
    while (round < 50) : (round += 1) {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(a);
        const n = 1 + rnd.uintLessThan(usize, 4);
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const pick = corpus[rnd.uintLessThan(usize, corpus.len)];
            try input.appendSlice(a, pick);
        }
        // random 2-way split (every-byte splits already covered per-entry)
        if (input.items.len > 2) {
            const split = 1 + rnd.uintLessThan(usize, input.items.len - 1);
            try expectSameEvents(a, &.{ input.items[0..split], input.items[split..] });
        }
        try expectSameEvents(a, &.{input.items});
    }
}

test "deviation: CL+TE is rejected by the native parser" {
    const a = std.testing.allocator;
    const inputs = [_][]const u8{
        "POST /s HTTP/1.1\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\nhello",
        "POST /s HTTP/1.1\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n5\r\nhello\r\n0\r\n\r\n",
        "POST /s HTTP/1.1\r\nContent-Length: 0\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
    };
    for (inputs) |input| {
        var events: std.ArrayList(u8) = .empty;
        defer events.deinit(a);
        try runNative(a, &.{input}, &events);
        // the stream must contain an error event and no completed request
        try std.testing.expect(std.mem.indexOfScalar(u8, events.items, 'X') != null);
        try std.testing.expect(!eventStreamHasRequest(events.items));
    }
}

test "deviation: negative chunk size is rejected by the native parser" {
    const a = std.testing.allocator;
    const input = "POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n-5\r\nhello\r\n0\r\n\r\n";
    var events: std.ArrayList(u8) = .empty;
    defer events.deinit(a);
    try runNative(a, &.{input}, &events);
    try std.testing.expect(!eventStreamHasRequest(events.items));
}

/// walks the encoded event stream checking for a completed request ('R' tag)
fn eventStreamHasRequest(events: []const u8) bool {
    var i: usize = 0;
    while (i < events.len) {
        const t = events[i];
        i += 1;
        switch (t) {
            'M', 'P', 'Q', 'V', 'B' => {
                const len = std.mem.readInt(u32, events[i..][0..4], .little);
                i += 4 + len;
            },
            'S' => {
                i += 8;
                const len = std.mem.readInt(u32, events[i..][0..4], .little);
                i += 4 + len;
            },
            'H' => {
                const nlen = std.mem.readInt(u32, events[i..][0..4], .little);
                i += 4 + nlen;
                const vlen = std.mem.readInt(u32, events[i..][0..4], .little);
                i += 4 + vlen;
            },
            'R' => return true,
            'O' => i += 8,
            'X' => {},
            else => unreachable,
        }
    }
    return false;
}

// ---------------------------------------------------------------------------
// plain unit tests of the native parser (readable expectations, no C)
// ---------------------------------------------------------------------------

const TestHandler = struct {
    events: std.ArrayList(u8) = .empty,
    a: Allocator,
    requests: usize = 0,
    errors: usize = 0,

    fn rec(self: *TestHandler, comptime tag: []const u8, slices: []const []const u8) void {
        self.events.appendSlice(self.a, tag) catch unreachable;
        for (slices, 0..) |s, i| {
            if (i > 0) self.events.append(self.a, '|') catch unreachable;
            self.events.appendSlice(self.a, s) catch unreachable;
        }
        self.events.append(self.a, ';') catch unreachable;
    }

    pub fn onMethod(self: *TestHandler, m: []u8) bool {
        self.rec("M:", &.{m});
        return true;
    }
    pub fn onStatus(self: *TestHandler, status: i64, s: []u8) bool {
        var b: [32]u8 = undefined;
        const n = std.fmt.bufPrint(&b, "{d}", .{status}) catch unreachable;
        self.rec("S:", &.{ n, s });
        return true;
    }
    pub fn onPath(self: *TestHandler, p: []u8) bool {
        self.rec("P:", &.{p});
        return true;
    }
    pub fn onQuery(self: *TestHandler, q: []u8) bool {
        self.rec("Q:", &.{q});
        return true;
    }
    pub fn onVersion(self: *TestHandler, v: []u8) bool {
        self.rec("V:", &.{v});
        return true;
    }
    pub fn onHeader(self: *TestHandler, name: []u8, value: []u8) bool {
        self.rec("H:", &.{ name, value });
        return true;
    }
    pub fn onBodyChunk(self: *TestHandler, data: []u8) bool {
        self.rec("B:", &.{data});
        return true;
    }
    pub fn onRequest(self: *TestHandler) bool {
        self.requests += 1;
        self.rec("R", &.{});
        return true;
    }
    pub fn onResponse(self: *TestHandler) bool {
        self.rec("RESP", &.{});
        return true;
    }
    pub fn onError(self: *TestHandler) void {
        self.errors += 1;
        self.rec("X", &.{});
    }
};

fn testParse(h: *TestHandler, input: []const u8) usize {
    var p = http1.Parser(TestHandler).init(h);
    const buf = std.testing.allocator.dupe(u8, input) catch unreachable;
    defer std.testing.allocator.free(buf);
    var consumed: usize = 0;
    while (consumed < buf.len) {
        const c = p.parse(buf[consumed..]);
        if (c == 0) break;
        consumed += c;
    }
    return consumed;
}

test "unit: simple GET" {
    var h = TestHandler{ .a = std.testing.allocator };
    defer h.events.deinit(h.a);
    const n = testParse(&h, "GET /foo?a=1 HTTP/1.1\r\nHost: example.com\r\nX-Test: yes\r\n\r\n");
    try std.testing.expectEqual(@as(usize, 57), n);
    try std.testing.expectEqualStrings(
        "M:GET;P:/foo;Q:a=1;V:HTTP/1.1;H:host|example.com;H:x-test|yes;R;",
        h.events.items,
    );
    try std.testing.expectEqual(@as(usize, 1), h.requests);
}

test "unit: POST with content-length body" {
    var h = TestHandler{ .a = std.testing.allocator };
    defer h.events.deinit(h.a);
    _ = testParse(&h, "POST /p HTTP/1.1\r\ncontent-length: 5\r\n\r\nhello");
    try std.testing.expectEqualStrings(
        "M:POST;P:/p;V:HTTP/1.1;H:content-length|5;B:hello;R;",
        h.events.items,
    );
}

test "unit: chunked body with synthesized content-length" {
    var h = TestHandler{ .a = std.testing.allocator };
    defer h.events.deinit(h.a);
    _ = testParse(&h, "POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n");
    try std.testing.expectEqualStrings(
        "M:POST;P:/c;V:HTTP/1.1;B:hello;H:content-length|5;R;",
        h.events.items,
    );
}

test "unit: pipelined requests parse one at a time" {
    var h = TestHandler{ .a = std.testing.allocator };
    defer h.events.deinit(h.a);
    var p = http1.Parser(TestHandler).init(&h);
    const input = "GET /a HTTP/1.1\r\n\r\nGET /b HTTP/1.1\r\n\r\n";
    var buf: [64]u8 = undefined;
    @memcpy(buf[0..input.len], input);
    const c1 = p.parse(buf[0..input.len]);
    try std.testing.expectEqual(input.len / 2, c1);
    try std.testing.expectEqual(@as(usize, 1), h.requests);
    const c2 = p.parse(buf[c1..input.len]);
    try std.testing.expectEqual(input.len / 2, c2);
    try std.testing.expectEqual(@as(usize, 2), h.requests);
}

test "unit: malformed request line" {
    var h = TestHandler{ .a = std.testing.allocator };
    defer h.events.deinit(h.a);
    _ = testParse(&h, "GARBAGE\r\n\r\n");
    try std.testing.expectEqual(@as(usize, 1), h.errors);
}

test "fuzz: differential vs C parser" {
    try std.testing.fuzz({}, fuzzOne, .{});
}

fn fuzzOne(_: void, smith: *std.testing.Smith) !void {
    const a = std.testing.allocator;
    var buf: [8192]u8 = undefined;
    const len = smith.sliceWithHash(&buf, 0x517caf3);
    const input = buf[0..len];
    if (containsIgnoreCase(input, "transfer-encoding")) {
        // chunked inputs can drive the C parser into UB (negative chunk
        // sizes); chunked parity is pinned by the curated corpus instead.
        // Still run the native parser alone as a robustness check.
        var events: std.ArrayList(u8) = .empty;
        defer events.deinit(a);
        try runNative(a, &.{input}, &events);
        return;
    }
    try expectSameEvents(a, &.{input});
}
