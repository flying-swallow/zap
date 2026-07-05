//! Pure-Zig HTTP/1.x parser — a self-contained, bounds-checked replacement for
//! facil.io's callback-based `http1_parser.h` (MIT, Boaz Segev), the state
//! machine that `http1.c` `#include`s and drives. It parses the *skeleton* of
//! the protocol (request/response line, headers, streamed & chunked bodies) and
//! leaves validation, storage and size limits to the caller's handler — exactly
//! as the C original does.
//!
//! Like the C parser, this module:
//!   - is resumable: `parse` returns the number of bytes consumed; 0 means "not
//!     enough data, resubmit the same buffer with more appended"; a value below
//!     `buffer.len` means a request/response completed (pipelining) or more data
//!     is required — resubmit the remainder
//!   - stops after at most one completed request/response per call (the complete
//!     callback resets parser state)
//!   - lowercases header names IN PLACE in the caller's mutable buffer
//!   - synthesizes a `content-length` header after a chunked body (when none was
//!     sent) and a `host` header for absolute-form request URIs
//!   - imposes NO size or count limits — line/header/body caps are the protocol
//!     layer's job (as in http1.c)
//!
//! Deliberate, bounds-safe deviations from the C parser (pinned separately by
//! the differential test in src/tests/test_http1_parser.zig):
//!   1. every read is bounds-checked against the buffer — the C parser reads a
//!      few bytes past `length` in some states and sniffs `start[0..7]`
//!      unconditionally on the request line
//!   2. a request bearing BOTH `Content-Length` and `Transfer-Encoding` is
//!      rejected (the C parser silently prefers one — a request-smuggling
//!      hazard)
//!   3. a negative chunk size is rejected (the C parser pointer-underflows → UB)
//!
//! The handler is any value exposing these methods, each returning `bool`
//! (`true` = continue, `false` = abort → the parser fires `onError` and resets):
//!   onMethod(name: []const u8) bool
//!   onStatus(status: i64, text: []const u8) bool
//!   onPath(path: []const u8) bool
//!   onQuery(query: []const u8) bool
//!   onVersion(version: []const u8) bool
//!   onHeader(name: []const u8, value: []const u8) bool
//!   onBodyChunk(data: []const u8) bool
//!   onRequest() bool
//!   onResponse() bool
//!   onError() bool
//! Reported slices point INTO the caller's buffer; header names are already
//! lowercased in place when `onHeader` fires. Copy anything that must outlive
//! the buffer.

const std = @import("std");

// ===========================================================================
// state flags (mirror http1_parser.h's `reserved` byte). The low 3 bits
// (STATUS_LINE|HEADER_COMPLETE|COMPLETE) drive the stage machine.
// ===========================================================================

const F_STATUS_LINE: u8 = 1;
const F_HEADER_COMPLETE: u8 = 2;
const F_COMPLETE: u8 = 4;
const F_CLENGTH: u8 = 8;
const F_CHUNKED: u8 = 64;
const F_RESPONSE: u8 = 128;

const BodyResult = enum { ok, err, reeval };

/// HTTP/1.x parser state (mirrors http1_parser.h's `http1_parser_s.state`).
pub const Parser = struct {
    /// body length; negative values track the remaining bytes of the current
    /// chunk while unchunking (mirrors the C `content_length` sign trick)
    content_length: i64 = 0,
    /// total body bytes handed to `onBodyChunk` so far
    read: i64 = 0,
    /// offset into the buffer of the end of the completed request/response,
    /// valid inside `onRequest`/`onResponse` (mirrors the C `next` pointer)
    next: usize = 0,
    /// state flags (see the `F_*` constants above)
    flags: u8 = 0,

    /// Feed a mutable buffer to the parser. Returns the number of bytes
    /// consumed; see the module doc comment for the resumption contract.
    pub fn parse(self: *Parser, handler: anytype, buffer: []u8) usize {
        if (buffer.len == 0) return 0;
        const stop = buffer.len;
        var start: usize = 0;
        var end: usize = 0;
        self.next = 0;

        outer: while (true) {
            // --- request / response line ------------------------------------
            if ((self.flags & 7) == 0) {
                // clear any leading white space / stray EOL / NUL
                while (start < stop and switch (buffer[start]) {
                    '\r', '\n', ' ', 0 => true,
                    else => false,
                }) start += 1;
                end = start;
                const eol_len = seek2eol(buffer, &end, stop);
                if (eol_len == 0) return start; // line not yet complete
                const line_end = end + 1 - eol_len; // exclusive end of content

                if (start + 3 < stop and buffer[start] == 'H' and
                    buffer[start + 1] == 'T' and buffer[start + 2] == 'T' and
                    buffer[start + 3] == 'P')
                {
                    if (!consumeResponseLine(self, handler, buffer, start, line_end))
                        return self.fail(handler, stop);
                } else if (start < stop and toLower(buffer[start]) >= 'a' and
                    toLower(buffer[start]) <= 'z')
                {
                    if (!consumeRequestLine(handler, buffer, start, line_end))
                        return self.fail(handler, stop);
                } else {
                    return self.fail(handler, stop);
                }
                start = end + 1;
                self.flags |= F_STATUS_LINE;
                // fall through to headers
            }

            // --- headers ----------------------------------------------------
            if ((self.flags & 7) == F_STATUS_LINE) {
                while (true) {
                    if (start >= stop) return start; // buffer ended on a header
                    if (buffer[start] == '\r' or buffer[start] == '\n')
                        break; // empty line: end of headers
                    end = start;
                    const eol_len = seek2eol(buffer, &end, stop);
                    if (eol_len == 0) return start;
                    if (!self.consumeHeader(handler, buffer, start, end + 1 - eol_len))
                        return self.fail(handler, stop);
                    start = end + 1;
                }
                // consume the blank line terminating the headers
                start += 1;
                if (start < stop and buffer[start] == '\n') start += 1;
                self.flags |= F_HEADER_COMPLETE;
                // fall through to body
            }

            // --- body -------------------------------------------------------
            if ((self.flags & 7) == (F_STATUS_LINE | F_HEADER_COMPLETE)) {
                switch (self.consumeBody(handler, buffer, &start, stop)) {
                    .err => return self.fail(handler, stop),
                    .reeval => continue :outer,
                    .ok => {},
                }
            }
            break;
        }

        // are we done?
        if (self.flags & F_COMPLETE != 0) {
            self.next = start;
            const ok = if (self.flags & F_RESPONSE != 0)
                handler.onResponse()
            else
                handler.onRequest();
            if (!ok) return self.fail(handler, stop);
            self.reset();
        }
        return start;
    }

    /// Zero the parser state (the C code assigns `state = {0}` after a complete
    /// request or an error).
    pub fn reset(self: *Parser) void {
        self.* = .{};
    }

    // fire onError, reset, and report the whole buffer consumed (mirrors the C
    // `error:` label)
    fn fail(self: *Parser, handler: anytype, length: usize) usize {
        _ = handler.onError();
        self.reset();
        return length;
    }

    // -----------------------------------------------------------------------
    // header handling
    // -----------------------------------------------------------------------

    fn consumeHeader(self: *Parser, handler: anytype, buffer: []u8, start: usize, end: usize) bool {
        var end_name = start;
        if (!seek2ch(buffer, &end_name, end, ':')) return false;
        if (end_name > start and (buffer[end_name - 1] == ' ' or buffer[end_name - 1] == '\t'))
            return false;
        // lowercase the header name in place
        var t = start;
        while (t < end_name) : (t += 1) buffer[t] = toLower(buffer[t]);
        // skip leading white space in the value
        var start_value = end_name + 1;
        while (start_value < end and (buffer[start_value] == ' ' or buffer[start_value] == '\t'))
            start_value += 1;
        return if (self.read != 0)
            consumeHeaderTrailer(handler, buffer, start, end_name, start_value, end)
        else
            self.consumeHeaderTop(handler, buffer, start, end_name, start_value, end);
    }

    fn consumeHeaderTop(self: *Parser, handler: anytype, buffer: []u8, start: usize, end_name: usize, start_value: usize, end: usize) bool {
        const name = buffer[start..end_name];
        if (name.len == 14 and std.mem.eql(u8, name, "content-length")) {
            if (self.flags & F_CHUNKED != 0) return false; // DEVIATION 2: CL + TE
            const old = self.content_length;
            self.content_length = atol(buffer, start_value);
            if (self.flags & F_CLENGTH != 0 and old != self.content_length)
                return false; // conflicting repeated content-length
            self.flags |= F_CLENGTH;
        } else if (name.len == 17 and std.mem.eql(u8, name, "transfer-encoding") and
            (end - start_value) >= 7)
        {
            return self.consumeTransferEncoding(handler, buffer, start, end_name, start_value, end);
        }
        return handler.onHeader(buffer[start..end_name], buffer[start_value..end]);
    }

    fn consumeTransferEncoding(self: *Parser, handler: anytype, buffer: []u8, start: usize, end_name: usize, start_value_in: usize, end_in: usize) bool {
        var start_value = start_value_in;
        var end = end_in;
        // strip trailing commas / spaces
        while (start_value < end and (buffer[end - 1] == ',' or buffer[end - 1] == ' ')) end -= 1;

        if ((end - start_value) == 7 and eqlChunked(buffer, start_value)) {
            if (self.flags & F_CLENGTH != 0) return false; // DEVIATION 2
            self.flags |= F_CHUNKED;
            self.content_length = 0;
            start_value += 7;
            while (start_value < end and (buffer[start_value] == ',' or buffer[start_value] == ' '))
                start_value += 1;
            if (end == start_value) return true; // nothing left to report
        } else if ((end - start_value) > 7 and eqlChunked(buffer, end - 7)) {
            if (self.flags & F_CLENGTH != 0) return false; // DEVIATION 2
            self.flags |= F_CHUNKED;
            self.content_length = 0;
            end -= 7;
            while (start_value < end and (buffer[end - 1] == ',' or buffer[end - 1] == ' ')) end -= 1;
            if (end == start_value) return true;
        }
        return handler.onHeader(buffer[start..end_name], buffer[start_value..end]);
    }

    fn consumeHeaderTrailer(handler: anytype, buffer: []u8, start: usize, end_name: usize, start_value: usize, end: usize) bool {
        const name = buffer[start..end_name];
        const whitelisted = (name.len > 1 and name[0] == 'x') or
            (name.len == 13 and std.mem.eql(u8, name, "server-timing"));
        if (!whitelisted) return true; // silently drop disallowed trailer
        return handler.onHeader(name, buffer[start_value..end]);
    }

    // -----------------------------------------------------------------------
    // body handling
    // -----------------------------------------------------------------------

    fn consumeBody(self: *Parser, handler: anytype, buffer: []u8, start: *usize, stop: usize) BodyResult {
        if (self.content_length > 0 and self.content_length > self.read) {
            return self.consumeBodyStreamed(handler, buffer, start, stop);
        } else if (self.content_length <= 0 and self.flags & F_CHUNKED != 0) {
            return self.consumeBodyChunked(handler, buffer, start, stop);
        } else {
            self.flags |= F_COMPLETE;
        }
        return .ok;
    }

    fn consumeBodyStreamed(self: *Parser, handler: anytype, buffer: []u8, start: *usize, stop: usize) BodyResult {
        const remaining: usize = @intCast(self.content_length - self.read);
        var end = start.* + remaining;
        if (end > stop) end = stop;
        if (end > start.*) {
            if (!handler.onBodyChunk(buffer[start.*..end])) return .err;
        }
        self.read += @intCast(end - start.*);
        start.* = end;
        if (self.content_length <= self.read) self.flags |= F_COMPLETE;
        return .ok;
    }

    fn consumeBodyChunked(self: *Parser, handler: anytype, buffer: []u8, start: *usize, stop: usize) BodyResult {
        var end = start.*;
        while (start.* < stop) {
            if (self.content_length == 0) {
                if (end + 2 >= stop) return .ok; // need more data
                if (buffer[end] == '\r' and buffer[end + 1] == '\n') {
                    // trailing EOL of the previous chunk not yet consumed
                    end += 2;
                    start.* = end;
                    if (end + 2 >= stop) return .ok;
                }
                const parsed = atol16(buffer, end);
                const chunk_len = parsed.val;
                end = parsed.end;
                if (end + 2 > stop) return .ok; // size line not fully available
                if (buffer[end] != '\r' or buffer[end + 1] != '\n') return .err;
                if (chunk_len < 0) return .err; // DEVIATION 3: negative chunk size
                end += 2;
                self.content_length = 0 - chunk_len;
                start.* = end;

                if (self.content_length == 0) {
                    // last chunk: finalize content-length = total bytes read
                    self.content_length = self.read;
                    if (self.flags & F_CLENGTH == 0) {
                        // build the decimal exactly as facil.io does — note that
                        // a zero-length body yields an EMPTY value (the C digit
                        // loop `while (tmp_len)` never runs), not "0".
                        var buf: [24]u8 = undefined;
                        var buf_len: usize = buf.len;
                        var tmp_len: u64 = @intCast(self.read);
                        while (tmp_len != 0) {
                            const mod = tmp_len / 10;
                            buf_len -= 1;
                            buf[buf_len] = '0' + @as(u8, @intCast(tmp_len - mod * 10));
                            tmp_len = mod;
                        }
                        if (!handler.onHeader("content-length", buf[buf_len..])) return .err;
                    }
                    // consume the trailing EOL, else re-eval to parse trailers
                    if (start.* + 2 <= stop and (buffer[start.*] == '\r' or buffer[start.*] == '\n')) {
                        start.* += 1 + @as(usize, @intFromBool(buffer[start.* + 1] == '\r' or buffer[start.* + 1] == '\n'));
                    } else {
                        self.flags = F_STATUS_LINE | F_CLENGTH;
                        return .reeval;
                    }
                    self.flags |= F_COMPLETE;
                    return .ok;
                }
            }
            const chunk_remaining: usize = @intCast(0 - self.content_length);
            end = start.* + chunk_remaining;
            if (end > stop) end = stop;
            if (end > start.*) {
                if (!handler.onBodyChunk(buffer[start.*..end])) return .err;
            }
            const delta: i64 = @intCast(end - start.*);
            self.read += delta;
            self.content_length += delta;
            start.* = end;
        }
        return .ok;
    }
};

// ===========================================================================
// request / response line (free functions — no parser state needed beyond the
// RESPONSE flag, which consumeResponseLine sets on `self`)
// ===========================================================================

fn consumeResponseLine(self: *Parser, handler: anytype, buffer: []u8, start_in: usize, end: usize) bool {
    self.flags |= F_RESPONSE;
    var start = start_in;
    var tmp = start;
    if (!seek2ch(buffer, &tmp, end, ' ')) return false;
    if (!handler.onVersion(buffer[start..tmp])) return false;
    tmp += 1;
    start = tmp;
    if (!seek2ch(buffer, &tmp, end, ' ')) return false;
    const status = atol(buffer, start);
    // NOTE: facil.io passes `end - tmp` for the reason-phrase length (one past
    // the phrase, i.e. including the terminator byte). Replicated verbatim so
    // the differential test matches byte-for-byte.
    const text = buffer[tmp + 1 .. tmp + 1 + (end - tmp)];
    return handler.onStatus(status, text);
}

fn consumeRequestLine(handler: anytype, buffer: []u8, start_in: usize, end: usize) bool {
    const stop = buffer.len;
    var start = start_in;
    var tmp = start;
    var host_start: ?usize = null;
    var host_end: usize = 0;

    if (!seek2ch(buffer, &tmp, end, ' ')) return false;
    if (!handler.onMethod(buffer[start..tmp])) return false;
    tmp += 1;
    start = tmp;

    // absolute-form request target (http://host/path) → emulate a Host header
    if (start + 3 < stop and buffer[start] == 'h' and buffer[start + 1] == 't' and
        buffer[start + 2] == 't' and buffer[start + 3] == 'p')
    {
        var prefixed = false;
        if (start + 6 < stop and buffer[start + 4] == ':' and buffer[start + 5] == '/' and
            buffer[start + 6] == '/')
        {
            start += 7;
            prefixed = true;
        } else if (start + 7 < stop and buffer[start + 4] == 's' and buffer[start + 5] == ':' and
            buffer[start + 6] == '/' and buffer[start + 7] == '/')
        {
            start += 8;
            prefixed = true;
        }
        if (prefixed) {
            host_start = start;
            host_end = start;
            tmp = start;
            if (!seek2ch(buffer, &tmp, end, ' ')) return false; // space after URI
            if (!seek2ch(buffer, &host_end, tmp, '/')) {
                // authority with no path → default path "/"
                if (!handler.onPath("/")) return false;
                return finishVersionAndHost(handler, buffer, tmp, end, host_start, host_end);
            }
            // path begins at the '/' that ends the authority
            start = host_end;
        }
    }

    // origin-form path (and optional query)
    tmp = start;
    if (seek2ch(buffer, &tmp, end, '?')) {
        if (!handler.onPath(buffer[start..tmp])) return false;
        tmp += 1;
        start = tmp;
        if (!seek2ch(buffer, &tmp, end, ' ')) return false;
        if (tmp > start and !handler.onQuery(buffer[start..tmp])) return false;
    } else {
        tmp = start;
        if (!seek2ch(buffer, &tmp, end, ' ')) return false;
        if (!handler.onPath(buffer[start..tmp])) return false;
    }

    return finishVersionAndHost(handler, buffer, tmp, end, host_start, host_end);
}

fn finishVersionAndHost(handler: anytype, buffer: []u8, tmp: usize, end: usize, host_start: ?usize, host_end: usize) bool {
    const vstart = tmp + 1;
    if (vstart + 5 >= end) return false; // require at least "HTTP/…"
    if (!handler.onVersion(buffer[vstart..end])) return false;
    if (host_start) |hs| {
        if (!handler.onHeader("host", buffer[hs..host_end])) return false;
    }
    return true;
}

// ===========================================================================
// character / number helpers (ports of the http1_parser.h utilities)
// ===========================================================================

/// Seek `ch` in `buffer[pos.* .. limit]`. On success sets `pos.*` to the match
/// and returns true; otherwise sets `pos.*` to `limit` and returns false.
fn seek2ch(buffer: []const u8, pos: *usize, limit: usize, ch: u8) bool {
    if (pos.* >= limit) return false;
    if (buffer[pos.*] == ch) return true;
    if (std.mem.indexOfScalarPos(u8, buffer[0..limit], pos.*, ch)) |idx| {
        pos.* = idx;
        return true;
    }
    pos.* = limit;
    return false;
}

/// Advance `pos.*` to the next `\n` and return the terminator length (2 for
/// `\r\n`, 1 for a bare `\n`, 0 if none found).
fn seek2eol(buffer: []const u8, pos: *usize, limit: usize) u8 {
    if (!seek2ch(buffer, pos, limit, '\n')) return 0;
    if (pos.* > 0 and buffer[pos.* - 1] == '\r') return 2;
    return 1;
}

/// Latin-only ASCII lower-casing.
fn toLower(c: u8) u8 {
    return if (c >= 'A' and c <= 'Z') c | 32 else c;
}

/// 7-byte case-insensitive match against "chunked" at `buffer[at..]`.
fn eqlChunked(buffer: []const u8, at: usize) bool {
    if (at + 7 > buffer.len) return false;
    const s = buffer[at .. at + 7];
    return (s[0] | 32) == 'c' and (s[1] | 32) == 'h' and (s[2] | 32) == 'u' and
        (s[3] | 32) == 'n' and (s[4] | 32) == 'k' and (s[5] | 32) == 'e' and
        (s[6] | 32) == 'd';
}

/// Base-10 string → i64 with facil.io's overflow clamping (port of
/// `http1_atol`; the callers never use the C `end` out-parameter).
fn atol(buffer: []const u8, start_in: usize) i64 {
    var pos = start_in;
    var i: u64 = 0;
    var inv = false;
    while (pos < buffer.len and (buffer[pos] == ' ' or buffer[pos] == '\t' or buffer[pos] == 0x0c))
        pos += 1;
    while (pos < buffer.len and (buffer[pos] == '-' or buffer[pos] == '+')) : (pos += 1) {
        if (buffer[pos] == '-') inv = !inv;
    }
    const max_div10: u64 = @as(u64, std.math.maxInt(i64)) / 10;
    while (pos < buffer.len and i <= max_div10 and buffer[pos] >= '0' and buffer[pos] <= '9') {
        i = i * 10 + (buffer[pos] - '0');
        pos += 1;
    }
    if (i >= (@as(u64, 1) << 63) or (pos < buffer.len and buffer[pos] >= '0' and buffer[pos] <= '9'))
        i = @as(u64, std.math.maxInt(i64));
    if (inv) i = 0 -% i;
    return @bitCast(i);
}

/// Base-16 string → { value, end index } (port of `http1_atol16`; overflow
/// stops once the top 4 bits are set, matching the C limit).
fn atol16(buffer: []const u8, start_in: usize) struct { val: i64, end: usize } {
    var pos = start_in;
    var i: u64 = 0;
    var inv = false;
    {
        var limit: usize = 0;
        while (pos < buffer.len and limit < 32 and
            (buffer[pos] == ' ' or buffer[pos] == '\t' or buffer[pos] == 0x0c)) : (limit += 1)
            pos += 1;
    }
    {
        var limit: usize = 0;
        while (pos < buffer.len and limit < 32 and (buffer[pos] == '-' or buffer[pos] == '+')) : (limit += 1) {
            if (buffer[pos] == '-') inv = !inv;
            pos += 1;
        }
    }
    if (pos < buffer.len and buffer[pos] == '0') pos += 1;
    if (pos < buffer.len and (buffer[pos] | 32) == 'x') pos += 1;
    {
        var limit: usize = 0;
        while (pos < buffer.len and limit < 32 and buffer[pos] == '0') : (limit += 1) pos += 1;
    }
    const top4: u64 = ~(~@as(u64, 0) >> 4); // 0xF000000000000000
    while ((i & top4) == 0 and pos < buffer.len) {
        const c = buffer[pos];
        if (c >= '0' and c <= '9') {
            i = (i << 4) | (c - '0');
        } else if ((c | 32) >= 'a' and (c | 32) <= 'f') {
            i = (i << 4) | ((c | 32) - ('a' - 10));
        } else break;
        pos += 1;
    }
    if (inv) i = 0 -% i;
    return .{ .val = @bitCast(i), .end = pos };
}

// ===========================================================================
// tests
// ===========================================================================

const testing = std.testing;

/// Test handler that records the callback stream into a flat, human-diffable
/// list of events. Reused by the split-feed resumability check.
const Recorder = struct {
    a: std.mem.Allocator,
    events: std.ArrayList([]u8) = .empty,
    oom: bool = false,

    fn deinit(self: *Recorder) void {
        for (self.events.items) |e| self.a.free(e);
        self.events.deinit(self.a);
    }

    fn push(self: *Recorder, comptime fmt: []const u8, args: anytype) bool {
        const s = std.fmt.allocPrint(self.a, fmt, args) catch {
            self.oom = true;
            return false;
        };
        self.events.append(self.a, s) catch {
            self.a.free(s);
            self.oom = true;
            return false;
        };
        return true;
    }

    pub fn onMethod(self: *Recorder, m: []const u8) bool {
        return self.push("M:{s}", .{m});
    }
    pub fn onStatus(self: *Recorder, status: i64, text: []const u8) bool {
        return self.push("S:{d}:{s}", .{ status, text });
    }
    pub fn onPath(self: *Recorder, p: []const u8) bool {
        return self.push("P:{s}", .{p});
    }
    pub fn onQuery(self: *Recorder, q: []const u8) bool {
        return self.push("Q:{s}", .{q});
    }
    pub fn onVersion(self: *Recorder, v: []const u8) bool {
        return self.push("V:{s}", .{v});
    }
    pub fn onHeader(self: *Recorder, name: []const u8, value: []const u8) bool {
        return self.push("H:{s}={s}", .{ name, value });
    }
    pub fn onBodyChunk(self: *Recorder, data: []const u8) bool {
        return self.push("B:{s}", .{data});
    }
    pub fn onRequest(self: *Recorder) bool {
        return self.push("R", .{});
    }
    pub fn onResponse(self: *Recorder) bool {
        return self.push("O", .{});
    }
    pub fn onError(self: *Recorder) bool {
        return self.push("X", .{});
    }
};

// drive the parser to completion over a fresh mutable copy of `raw`
fn feedWhole(a: std.mem.Allocator, rec: *Recorder, raw: []const u8) !void {
    const work = try a.dupe(u8, raw);
    defer a.free(work);
    var p = Parser{};
    var off: usize = 0;
    while (off < work.len) {
        const c = p.parse(rec, work[off..]);
        if (c == 0) break;
        off += c;
    }
}

// drive the parser one byte at a time through a stable rolling buffer
fn feedSplit(a: std.mem.Allocator, rec: *Recorder, raw: []const u8) !void {
    const work = try a.dupe(u8, raw);
    defer a.free(work);
    var p = Parser{};
    var visible: usize = 0;
    var off: usize = 0;
    while (off < work.len) {
        if (visible < work.len) visible += 1;
        const c = p.parse(rec, work[off..visible]);
        if (c == 0) {
            if (visible == work.len) break; // no further progress possible
            continue;
        }
        off += c;
    }
}

test "simple GET with query and header" {
    const a = testing.allocator;
    var rec = Recorder{ .a = a };
    defer rec.deinit();
    try feedWhole(a, &rec, "GET /foo?bar=1 HTTP/1.1\r\nHost: example\r\n\r\n");
    const want = [_][]const u8{ "M:GET", "P:/foo", "Q:bar=1", "V:HTTP/1.1", "H:host=example", "R" };
    try testing.expectEqual(want.len, rec.events.items.len);
    for (want, rec.events.items) |w, got| try testing.expectEqualStrings(w, got);
}

test "response line and header names lowercased" {
    const a = testing.allocator;
    var rec = Recorder{ .a = a };
    defer rec.deinit();
    try feedWhole(a, &rec, "HTTP/1.1 200 OK\r\nCONTENT-Length: 0\r\n\r\n");
    const want = [_][]const u8{ "V:HTTP/1.1", "S:200:OK\r", "H:content-length=0", "O" };
    try testing.expectEqual(want.len, rec.events.items.len);
    for (want, rec.events.items) |w, got| try testing.expectEqualStrings(w, got);
}

test "content-length streamed body" {
    const a = testing.allocator;
    var rec = Recorder{ .a = a };
    defer rec.deinit();
    try feedWhole(a, &rec, "POST / HTTP/1.1\r\nContent-Length: 5\r\n\r\nhello");
    const want = [_][]const u8{ "M:POST", "P:/", "V:HTTP/1.1", "H:content-length=5", "B:hello", "R" };
    try testing.expectEqual(want.len, rec.events.items.len);
    for (want, rec.events.items) |w, got| try testing.expectEqualStrings(w, got);
}

test "chunked body synthesizes content-length" {
    const a = testing.allocator;
    var rec = Recorder{ .a = a };
    defer rec.deinit();
    try feedWhole(a, &rec, "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n");
    const want = [_][]const u8{ "M:POST", "P:/", "V:HTTP/1.1", "B:hello", "H:content-length=5", "R" };
    try testing.expectEqual(want.len, rec.events.items.len);
    for (want, rec.events.items) |w, got| try testing.expectEqualStrings(w, got);
}

test "absolute-form URI emulates host header" {
    const a = testing.allocator;
    var rec = Recorder{ .a = a };
    defer rec.deinit();
    try feedWhole(a, &rec, "GET http://example.com/path HTTP/1.1\r\n\r\n");
    const want = [_][]const u8{ "M:GET", "P:/path", "V:HTTP/1.1", "H:host=example.com", "R" };
    try testing.expectEqual(want.len, rec.events.items.len);
    for (want, rec.events.items) |w, got| try testing.expectEqualStrings(w, got);
}

test "CL + TE together is rejected (deviation 2)" {
    const a = testing.allocator;
    var rec = Recorder{ .a = a };
    defer rec.deinit();
    try feedWhole(a, &rec, "POST / HTTP/1.1\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n");
    // last recorded event must be the protocol error
    try testing.expect(rec.events.items.len > 0);
    try testing.expectEqualStrings("X", rec.events.items[rec.events.items.len - 1]);
}

// join a recorder's events into one string, merging adjacent body chunks (a
// streamed/chunked body is delivered in as many pieces as the feed granularity
// dictates, so only the concatenation is stable across split points)
fn canonical(a: std.mem.Allocator, rec: *const Recorder) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    var prev_body = false;
    for (rec.events.items) |e| {
        const is_body = e.len >= 2 and e[0] == 'B' and e[1] == ':';
        if (is_body and prev_body) {
            try out.appendSlice(a, e[2..]); // continue the current body run
        } else {
            if (out.items.len != 0) try out.append(a, '\n');
            try out.appendSlice(a, e);
        }
        prev_body = is_body;
    }
    return out.toOwnedSlice(a);
}

test "byte-by-byte feed matches whole-buffer feed (resumability)" {
    // Bodyless messages are split-clean. Body-bearing messages are deliberately
    // NOT asserted whole-vs-split here: like the C parser, a segment boundary
    // between the header-terminating `\r` and its `\n` leaks that `\n` into the
    // body as its first byte (facil.io over-reads `buffer[stop]`; we bounds-check
    // to the same effect). That C-parity behavior is pinned by the differential
    // test in src/tests/test_http1_parser.zig, which drives both parsers the
    // same way — so it never manifests as a native-vs-C divergence.
    const a = testing.allocator;
    const cases = [_][]const u8{
        "GET /foo?bar=1 HTTP/1.1\r\nHost: example\r\nAccept: */*\r\n\r\n",
        "GET http://example.com/p HTTP/1.1\r\nAccept: */*\r\n\r\n",
        "HTTP/1.1 204 No Content\r\nServer: zap\r\n\r\n",
    };
    for (cases) |raw| {
        var whole = Recorder{ .a = a };
        defer whole.deinit();
        var split = Recorder{ .a = a };
        defer split.deinit();
        try feedWhole(a, &whole, raw);
        try feedSplit(a, &split, raw);
        const cw = try canonical(a, &whole);
        defer a.free(cw);
        const cs = try canonical(a, &split);
        defer a.free(cs);
        try testing.expectEqualStrings(cw, cs);
    }
}
