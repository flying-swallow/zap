//! Differential test: the native HTTP/1 parser (src/http1.zig) vs the vendored
//! facil.io C parser (via src/tests/c/http1_ref.c).
//!
//! Both parsers are driven through an identical rolling-buffer feed loop
//! (mirroring http1.c's consume loop) and record their callback streams in the
//! same binary encoding; the streams must match byte-for-byte — for
//! whole-buffer feeds AND for every split point (resumability, exercised by the
//! one-byte-at-a-time schedule).
//!
//! Known, deliberate deviations (NOT in the shared corpus; asserted separately
//! below — see src/http1.zig's module doc):
//!   - Content-Length + Transfer-Encoding together → native rejects
//!   - a negative chunk size → native rejects (C pointer-underflows, UB)

const std = @import("std");
const testing = std.testing;
const NativeParser = @import("http1").Parser;

// C reference wrapper (see src/tests/c/http1_ref.c)
extern fn zap_ref_set_sink(buf: [*]u8, capa: usize) void;
extern fn zap_ref_sink_len() usize;
extern fn zap_ref_sink_overflow() c_int;
extern fn zap_ref_parser_size() usize;
extern fn zap_ref_parser_init(parser: *anyopaque) void;
extern fn zap_ref_parse(parser: *anyopaque, buffer: [*]u8, length: usize) usize;

/// 0xFF poison appended past the C parser's buffer: it reads a few bytes beyond
/// `length` in some states (the native parser is fully bounded).
const c_sentinel_pad = 16;

// ---------------------------------------------------------------------------
// native-side event recorder (mirrors the C binary encoding exactly)
// ---------------------------------------------------------------------------

const NativeRec = struct {
    a: std.mem.Allocator,
    out: *std.ArrayList(u8),
    parser: *const NativeParser,
    oom: bool = false,

    fn raw(self: *NativeRec, bytes: []const u8) void {
        self.out.appendSlice(self.a, bytes) catch {
            self.oom = true;
        };
    }
    fn tag(self: *NativeRec, t: u8) void {
        self.raw(&[_]u8{t});
    }
    fn u32v(self: *NativeRec, v: u32) void {
        self.raw(&std.mem.toBytes(v));
    }
    fn u64v(self: *NativeRec, v: u64) void {
        self.raw(&std.mem.toBytes(v));
    }
    fn i64v(self: *NativeRec, v: i64) void {
        self.raw(&std.mem.toBytes(v));
    }
    fn slice(self: *NativeRec, t: u8, s: []const u8) void {
        self.tag(t);
        self.u32v(@intCast(s.len));
        self.raw(s);
    }

    pub fn onMethod(self: *NativeRec, m: []const u8) bool {
        self.slice('M', m);
        return true;
    }
    pub fn onStatus(self: *NativeRec, status: i64, text: []const u8) bool {
        self.tag('S');
        self.i64v(status);
        self.u32v(@intCast(text.len));
        self.raw(text);
        return true;
    }
    pub fn onPath(self: *NativeRec, p: []const u8) bool {
        self.slice('P', p);
        return true;
    }
    pub fn onQuery(self: *NativeRec, q: []const u8) bool {
        self.slice('Q', q);
        return true;
    }
    pub fn onVersion(self: *NativeRec, v: []const u8) bool {
        self.slice('V', v);
        return true;
    }
    pub fn onHeader(self: *NativeRec, name: []const u8, value: []const u8) bool {
        self.tag('H');
        self.u32v(@intCast(name.len));
        self.raw(name);
        self.u32v(@intCast(value.len));
        self.raw(value);
        return true;
    }
    pub fn onBodyChunk(self: *NativeRec, data: []const u8) bool {
        self.slice('B', data);
        return true;
    }
    pub fn onRequest(self: *NativeRec) bool {
        self.tag('R');
        self.u64v(@intCast(self.parser.next));
        return true;
    }
    pub fn onResponse(self: *NativeRec) bool {
        self.tag('O');
        self.u64v(@intCast(self.parser.next));
        return true;
    }
    pub fn onError(self: *NativeRec) bool {
        self.tag('X');
        return true;
    }
};

// ---------------------------------------------------------------------------
// identical rolling-buffer drivers (same visibility schedule for both parsers)
// ---------------------------------------------------------------------------

/// Drive the native parser; returns the recorded event stream (caller frees).
fn driveNative(a: std.mem.Allocator, data: []const u8, step: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const work = try a.dupe(u8, data);
    defer a.free(work);
    var p = NativeParser{};
    var rec = NativeRec{ .a = a, .out = &out, .parser = &p };

    var visible: usize = 0;
    var off: usize = 0;
    while (off < work.len) {
        if (visible < work.len) visible = @min(visible + step, work.len);
        const c = p.parse(&rec, work[off..visible]);
        if (c == 0) {
            if (visible == work.len) break;
            continue;
        }
        off += c;
    }
    try testing.expect(!rec.oom);
    return out.toOwnedSlice(a);
}

/// Drive the C reference parser through the SAME schedule; returns a copy of
/// its recorded event stream (caller frees).
///
/// Each call copies ONLY the currently-visible window `data[off..visible]` into
/// a scratch buffer followed by `0xFF` sentinel padding, so the C parser's
/// deliberate over-reads land in the sentinel — never in real bytes that the
/// native parser (bounded to the same window) cannot see. Feeding the C parser
/// the whole `data` buffer directly would let it peek past `visible` at genuine
/// not-yet-delivered bytes and diverge on positional bookkeeping (e.g. the final
/// blank-line `\n`).
fn driveRef(a: std.mem.Allocator, data: []const u8, step: usize) ![]u8 {
    const sink = try a.alloc(u8, 1 << 20);
    defer a.free(sink);
    const scratch = try a.alloc(u8, data.len + c_sentinel_pad);
    defer a.free(scratch);

    var state: [32]u64 align(8) = undefined; // >= sizeof(http1_parser_s)
    try testing.expect(zap_ref_parser_size() <= @sizeOf(@TypeOf(state)));
    const pstate: *anyopaque = @ptrCast(&state);
    zap_ref_parser_init(pstate);
    zap_ref_set_sink(sink.ptr, sink.len);

    var visible: usize = 0;
    var off: usize = 0;
    while (off < data.len) {
        if (visible < data.len) visible = @min(visible + step, data.len);
        const win = visible - off;
        @memcpy(scratch[0..win], data[off..visible]);
        @memset(scratch[win .. win + c_sentinel_pad], 0xFF);
        const c = zap_ref_parse(pstate, scratch.ptr, win);
        if (c == 0) {
            if (visible == data.len) break;
            continue;
        }
        off += c;
    }
    try testing.expect(zap_ref_sink_overflow() == 0);
    return a.dupe(u8, sink[0..zap_ref_sink_len()]);
}

fn expectSame(a: std.mem.Allocator, data: []const u8, step: usize) !void {
    const native = try driveNative(a, data, step);
    defer a.free(native);
    const ref = try driveRef(a, data, step);
    defer a.free(ref);
    testing.expectEqualSlices(u8, ref, native) catch |err| {
        std.debug.print("\ndivergence (step={d}) on:\n{s}\n", .{ step, data });
        return err;
    };
}

// messages with NO deliberate deviation — native must equal C at every split
const corpus = [_][]const u8{
    "GET / HTTP/1.1\r\n\r\n",
    "GET /foo?bar=1&baz=2 HTTP/1.1\r\nHost: example.com\r\nAccept: */*\r\n\r\n",
    "GET /no-query HTTP/1.0\r\nUser-Agent: zap\r\n\r\n",
    "GET http://example.com/path?x=1 HTTP/1.1\r\nAccept: text/html\r\n\r\n",
    "GET https://example.com HTTP/1.1\r\n\r\n",
    "POST /submit HTTP/1.1\r\nHost: h\r\nContent-Length: 11\r\n\r\nhello world",
    "POST /submit HTTP/1.1\r\nContent-Length: 0\r\n\r\n",
    "POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n",
    "POST /c HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n",
    "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello",
    "HTTP/1.1 204 No Content\r\nServer: zap\r\n\r\n",
    "HTTP/1.1 301 Moved Permanently\r\nLocation: /new\r\nContent-Length: 0\r\n\r\n",
    "DELETE /item/42 HTTP/1.1\r\nHost: api\r\nX-Trace: abc\r\n\r\n",
    "PUT /r HTTP/1.1\r\nContent-Length: 3\r\nContent-Type: text/plain\r\n\r\nabc",
};

test "differential: whole-buffer feed matches C" {
    const a = testing.allocator;
    for (corpus) |msg| try expectSame(a, msg, msg.len + 1);
}

test "differential: byte-by-byte feed matches C (resumability, all splits)" {
    const a = testing.allocator;
    for (corpus) |msg| try expectSame(a, msg, 1);
}

test "differential: assorted chunk-step feeds match C" {
    const a = testing.allocator;
    for ([_]usize{ 2, 3, 5, 7 }) |step| {
        for (corpus) |msg| try expectSame(a, msg, step);
    }
}

// ---------------------------------------------------------------------------
// deliberate deviations — asserted directly (native rejects, C does not)
// ---------------------------------------------------------------------------

fn nativeErrors(a: std.mem.Allocator, data: []const u8) !bool {
    const stream = try driveNative(a, data, data.len + 1);
    defer a.free(stream);
    return stream.len > 0 and stream[stream.len - 1] == 'X';
}

fn refErrors(a: std.mem.Allocator, data: []const u8) !bool {
    const stream = try driveRef(a, data, data.len + 1);
    defer a.free(stream);
    return stream.len > 0 and stream[stream.len - 1] == 'X';
}

test "deviation: Content-Length + Transfer-Encoding is rejected by native" {
    const a = testing.allocator;
    // C prefers Content-Length (5 bytes streamed) and treats the chunked TE as a
    // plain header, completing cleanly; native rejects the ambiguous framing.
    const msg = "POST / HTTP/1.1\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\nhello";
    try testing.expect(try nativeErrors(a, msg));
    try testing.expect(!try refErrors(a, msg)); // C silently accepts
}

test "deviation: negative chunk size is rejected by native" {
    const a = testing.allocator;
    const msg = "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n-5\r\nhello\r\n0\r\n\r\n";
    try testing.expect(try nativeErrors(a, msg));
}
