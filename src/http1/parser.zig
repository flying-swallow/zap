//! Native HTTP/1.x parser for the zap native backend.
//!
//! This is a faithful, bounds-checked port of facil.io's callback-based
//! `http1_parser.h` (MIT, Boaz Segev) — the wire-observable behavior is
//! pinned by a differential test against the still-vendored C parser
//! (src/tests/test_http1_parser.zig). Like the C original it:
//!
//! - is resumable: returns the number of bytes consumed; 0 means "need more
//!   data, resubmit the same buffer with more appended"; a value smaller
//!   than the buffer means a request completed (pipelining) or more data is
//!   required — resubmit the remainder
//! - stops after at most one completed request/response per call
//! - lowercases header names IN PLACE in the caller's buffer
//! - synthesizes a `content-length` header after a chunked body when none
//!   was present, and a `host` header for absolute-form request URIs
//! - imposes NO size/count limits — line/header/body caps are the protocol
//!   layer's job (as in facil.io's http1.c)
//!
//! Deliberate deviations from the C parser (documented in
//! doc/native-backend.md):
//!
//! - a request bearing both Content-Length and Transfer-Encoding is rejected
//!   (C silently prefers Content-Length — a request-smuggling hazard)
//! - a negative chunk size is rejected (C pointer-underflows, UB)
//! - all reads are bounds-checked (C reads a few bytes past `len` in some
//!   states, relying on the surrounding buffer)
const std = @import("std");

pub const Flags = struct {
    pub const status_line: u8 = 1;
    pub const header_complete: u8 = 2;
    pub const complete: u8 = 4;
    pub const clength: u8 = 8;
    pub const chunked: u8 = 64;
    pub const response: u8 = 128;
};

pub const State = struct {
    /// negative values indicate chunked data state (bytes left in chunk)
    content_length: i64 = 0,
    /// total number of body bytes read so far
    read: i64 = 0,
    /// offset (into the last parse() buffer) one past the end of the
    /// completed request; only valid DURING the onRequest/onResponse
    /// callback (used for websocket-upgrade leftover handoff)
    next: ?usize = null,
    flags: u8 = 0,
};

/// `Handler` must provide (all returning `true` to continue, `false` to
/// reject, except onError):
///
///   fn onMethod(h: *Handler, method: []u8) bool
///   fn onStatus(h: *Handler, status: i64, status_str: []u8) bool
///   fn onPath(h: *Handler, path: []u8) bool
///   fn onQuery(h: *Handler, query: []u8) bool
///   fn onVersion(h: *Handler, version: []u8) bool
///   fn onHeader(h: *Handler, name: []u8, value: []u8) bool
///   fn onBodyChunk(h: *Handler, data: []u8) bool
///   fn onRequest(h: *Handler) bool
///   fn onResponse(h: *Handler) bool
///   fn onError(h: *Handler) void
pub fn Parser(comptime Handler: type) type {
    return struct {
        const Self = @This();

        handler: *Handler,
        state: State = .{},

        pub fn init(handler: *Handler) Self {
            return .{ .handler = handler };
        }

        /// Returns the amount of data actually consumed; see module docs.
        /// May mutate `buf` (header names are lowercased in place).
        pub fn parse(self: *Self, buf: []u8) usize {
            if (buf.len == 0) return 0;
            self.state.next = null;
            const stop = buf.len;
            var start: usize = 0;
            var end: usize = 0;

            re_eval: while (true) {
                if ((self.state.flags & 7) == 0) {
                    // request / response line
                    // clear out any leading white space
                    while (start < stop and
                        (buf[start] == '\r' or buf[start] == '\n' or
                            buf[start] == ' ' or buf[start] == 0))
                    {
                        start += 1;
                    }
                    end = start;
                    // make sure the whole line is available
                    const eol_len = seek2eol(buf, &end) orelse return start;
                    const line_end = end - eol_len + 1;

                    if (line_end - start >= 4 and std.mem.eql(u8, buf[start..][0..4], "HTTP")) {
                        // HTTP response
                        if (!self.consumeResponseLine(buf, start, line_end))
                            return self.fail(buf);
                    } else if (start < line_end and std.ascii.isAlphabetic(buf[start])) {
                        // HTTP request
                        if (!self.consumeRequestLine(buf, start, line_end))
                            return self.fail(buf);
                    } else return self.fail(buf);
                    start = end + 1;
                    end = start;
                    self.state.flags |= Flags.status_line;
                }

                if ((self.state.flags & 7) == Flags.status_line) {
                    // headers (and, when state.read != 0, chunked trailers)
                    while (true) {
                        if (start >= stop)
                            return start; // buffer ended on header line
                        if (buf[start] == '\r' or buf[start] == '\n')
                            break; // empty line, end of headers
                        end = start;
                        const eol_len = seek2eol(buf, &end) orelse return start;
                        if (!self.consumeHeader(buf, start, end - eol_len + 1))
                            return self.fail(buf);
                        start = end + 1;
                        end = start;
                    }
                    // finished headers: consume the (CR)LF blank line. When the
                    // buffer ends right after a lone CR, the LF is absorbed by
                    // the leading-whitespace skip of the next request (exactly
                    // the C parser's observable behavior).
                    start += 1;
                    if (start < stop and buf[start] == '\n')
                        start += 1;
                    end = start;
                    self.state.flags |= Flags.header_complete;
                }

                if ((self.state.flags & 7) == (Flags.status_line | Flags.header_complete)) {
                    switch (self.consumeBody(buf, &start)) {
                        .err => return self.fail(buf),
                        .re_eval => continue :re_eval,
                        .ok => {},
                    }
                }
                break;
            }

            // are we done?
            if (self.state.flags & Flags.complete != 0) {
                self.state.next = start;
                const ok = if (self.state.flags & Flags.response != 0)
                    self.handler.onResponse()
                else
                    self.handler.onRequest();
                if (!ok) return self.fail(buf);
                self.state = .{};
            }
            return start;
        }

        fn fail(self: *Self, buf: []u8) usize {
            self.handler.onError();
            self.state = .{};
            return buf.len;
        }

        // -------------------------------------------------------------------
        // request / response line
        // -------------------------------------------------------------------

        fn consumeResponseLine(self: *Self, buf: []u8, start0: usize, end: usize) bool {
            self.state.flags |= Flags.response;
            var start = start0;
            var tmp = start;
            if (!seek2ch(buf, &tmp, end, ' ')) return false;
            if (!self.handler.onVersion(buf[start..tmp])) return false;
            start = tmp + 1;
            tmp = start;
            if (!seek2ch(buf, &tmp, end, ' ')) return false;
            // C quirk replicated: the status string slice is
            // [tmp+1, tmp+1+(end-tmp)) — i.e. it includes the byte AT `end`
            // (the CR for CRLF lines).
            const status = atol10(buf, start, buf.len);
            const str_end = @min(tmp + 1 + (end - tmp), buf.len);
            return self.handler.onStatus(status, buf[tmp + 1 .. str_end]);
        }

        fn consumeRequestLine(self: *Self, buf: []u8, start0: usize, end: usize) bool {
            var start = start0;
            var tmp = start;
            var host_start: ?usize = null;
            var host_end: usize = 0;
            if (!seek2ch(buf, &tmp, end, ' ')) return false;
            if (!self.handler.onMethod(buf[start..tmp])) return false;
            start = tmp + 1;
            tmp = start;
            const rest = buf[start..end];
            const abs_prefix: usize = if (std.mem.startsWith(u8, rest, "http://"))
                7
            else if (std.mem.startsWith(u8, rest, "https://"))
                8
            else
                0;
            if (abs_prefix != 0) {
                // Request URI is in long form... emulate Host header instead.
                start += abs_prefix;
                host_start = start;
                host_end = start;
                tmp = start;
                if (!seek2ch(buf, &tmp, end, ' ')) return false;
                if (!seek2ch(buf, &host_end, tmp, '/')) {
                    if (!self.handler.onPath(@constCast("/"))) return false;
                    return self.finishRequestLine(buf, tmp, end, host_start, host_end);
                }
                start = host_end;
            }
            // review_path:
            tmp = start;
            if (seek2ch(buf, &tmp, end, '?')) {
                if (!self.handler.onPath(buf[start..tmp])) return false;
                start = tmp + 1;
                tmp = start;
                if (!seek2ch(buf, &tmp, end, ' ')) return false;
                if (tmp - start > 0 and !self.handler.onQuery(buf[start..tmp])) return false;
            } else {
                tmp = start;
                if (!seek2ch(buf, &tmp, end, ' ')) return false;
                if (!self.handler.onPath(buf[start..tmp])) return false;
            }
            return self.finishRequestLine(buf, tmp, end, host_start, host_end);
        }

        fn finishRequestLine(self: *Self, buf: []u8, space_pos: usize, end: usize, host_start: ?usize, host_end: usize) bool {
            // start_version:
            const start = space_pos + 1;
            if (start + 5 >= end) // require "HTTP/"
                return false;
            if (!self.handler.onVersion(buf[start..end])) return false;
            if (host_start) |hs| {
                if (!self.handler.onHeader(@constCast("host"), buf[hs..host_end]))
                    return false;
            }
            return true;
        }

        // -------------------------------------------------------------------
        // headers
        // -------------------------------------------------------------------

        fn consumeHeader(self: *Self, buf: []u8, start: usize, end: usize) bool {
            var end_name = start;
            // divide header name from data
            if (!seek2ch(buf, &end_name, end, ':')) return false;
            if (end_name > 0 and (buf[end_name - 1] == ' ' or buf[end_name - 1] == '\t'))
                return false;
            for (buf[start..end_name]) |*c| {
                c.* = std.ascii.toLower(c.*);
            }
            var start_value = end_name + 1;
            // clear away leading white space from value.
            while (start_value < end and
                (buf[start_value] == ' ' or buf[start_value] == '\t'))
            {
                start_value += 1;
            }
            return if (self.state.read != 0)
                self.consumeHeaderTrailer(buf, start, end_name, start_value, end)
            else
                self.consumeHeaderTop(buf, start, end_name, start_value, end);
        }

        fn consumeHeaderTop(self: *Self, buf: []u8, start: usize, end_name: usize, start_value: usize, end: usize) bool {
            const name = buf[start..end_name];
            if (std.mem.eql(u8, name, "content-length")) {
                // handle the special `content-length` header
                if (self.state.flags & Flags.chunked != 0) {
                    // DEVIATION: C silently drops a Content-Length that
                    // follows Transfer-Encoding: chunked; we reject
                    // (request-smuggling hazard).
                    return false;
                }
                const old_clen = self.state.content_length;
                self.state.content_length = atol10(buf, start_value, buf.len);
                if (self.state.flags & Flags.clength != 0 and
                    old_clen != self.state.content_length)
                {
                    // content-length header repeated with conflict
                    return false;
                }
                self.state.flags |= Flags.clength;
            } else if (std.mem.eql(u8, name, "transfer-encoding")) {
                if (self.state.flags & Flags.clength != 0) {
                    // DEVIATION: C only processes Transfer-Encoding when no
                    // (non-zero) Content-Length was seen, silently preferring
                    // Content-Length; we reject the combination.
                    return false;
                }
                if (end - start_value >= 7 and self.state.content_length == 0) {
                    // handle the special `transfer-encoding: chunked` header
                    return self.consumeHeaderTransferEncoding(buf, start, end_name, start_value, end);
                }
            }
            // perform callback
            return self.handler.onHeader(name, buf[start_value..end]);
        }

        fn consumeHeaderTransferEncoding(self: *Self, buf: []u8, start: usize, end_name: usize, start_value0: usize, end0: usize) bool {
            // this removes the `chunked` marker and prepares to "unchunk" the data
            var start_value = start_value0;
            var end = end0;
            while (start_value < end and (buf[end - 1] == ',' or buf[end - 1] == ' '))
                end -= 1;
            if (end - start_value == 7 and eqlChunked(buf[start_value..end])) {
                // simple case, only `chunked` as a value
                self.state.flags |= Flags.chunked;
                self.state.content_length = 0;
                start_value += 7;
                while (start_value < end and (buf[start_value] == ',' or buf[start_value] == ' '))
                    start_value += 1;
                if (end - start_value == 0) return true;
            } else if (end - start_value > 7 and eqlChunked(buf[end - 7 .. end])) {
                // simple case, `chunked` at the end of list (RFC required)
                self.state.flags |= Flags.chunked;
                self.state.content_length = 0;
                end -= 7;
                while (start_value < end and (buf[end - 1] == ',' or buf[end - 1] == ' '))
                    end -= 1;
                if (end - start_value == 0) return true;
            }
            // perform callback
            return self.handler.onHeader(buf[start..end_name], buf[start_value..end]);
        }

        fn consumeHeaderTrailer(self: *Self, buf: []u8, start: usize, end_name: usize, start_value: usize, end: usize) bool {
            const name = buf[start..end_name];
            const white_listed = (name.len > 1 and name[0] == 'x') or
                std.mem.eql(u8, name, "server-timing");
            if (!white_listed) return true; // header disallowed here: dropped
            // perform callback
            return self.handler.onHeader(name, buf[start_value..end]);
        }

        // -------------------------------------------------------------------
        // body
        // -------------------------------------------------------------------

        const BodyResult = enum { ok, err, re_eval };

        fn consumeBody(self: *Self, buf: []u8, start: *usize) BodyResult {
            if (self.state.content_length > 0 and
                self.state.content_length > self.state.read)
            {
                // normal, streamed data
                return self.consumeBodyStreamed(buf, start);
            } else if (self.state.content_length <= 0 and
                (self.state.flags & Flags.chunked) != 0)
            {
                // chunked encoding
                return self.consumeBodyChunked(buf, start);
            } else {
                // nothing to do - parsing complete
                self.state.flags |= Flags.complete;
            }
            return .ok;
        }

        fn consumeBodyStreamed(self: *Self, buf: []u8, start: *usize) BodyResult {
            const stop = buf.len;
            const missing: u64 = @intCast(self.state.content_length - self.state.read);
            const avail: u64 = stop - start.*;
            const n: usize = @intCast(@min(missing, avail));
            const end = start.* + n;
            if (end > start.* and !self.handler.onBodyChunk(buf[start.*..end]))
                return .err;
            self.state.read += @intCast(n);
            start.* = end;
            if (self.state.content_length <= self.state.read)
                self.state.flags |= Flags.complete;
            return .ok;
        }

        fn consumeBodyChunked(self: *Self, buf: []u8, start: *usize) BodyResult {
            const stop = buf.len;
            var end = start.*;
            while (start.* < stop) {
                if (self.state.content_length == 0) {
                    if (end + 2 >= stop)
                        return .ok;
                    if (buf[end] == '\r' and buf[end + 1] == '\n') {
                        // remove tailing EOL that wasn't processed and retest
                        end += 2;
                        start.* = end;
                        if (end + 2 >= stop)
                            return .ok;
                    }
                    const chunk_len = atol16(buf, &end, stop);
                    if (end + 2 > stop) // overflowed?
                        return .ok;
                    if (buf[end] != '\r' or buf[end + 1] != '\n')
                        return .err; // required EOL after content length
                    end += 2;
                    if (chunk_len < 0) {
                        // DEVIATION: C accepts a negative chunk size and
                        // pointer-underflows (UB); we reject.
                        return .err;
                    }

                    self.state.content_length = -chunk_len;
                    start.* = end;
                    if (self.state.content_length == 0) {
                        // all chunked data was parsed
                        // update content-length
                        self.state.content_length = self.state.read;
                        { // add virtual header ... ?
                            var numbuf: [24]u8 = undefined;
                            var buf_len: usize = numbuf.len;
                            var tmp_len: u64 = @intCast(self.state.read);
                            while (tmp_len != 0) {
                                buf_len -= 1;
                                numbuf[buf_len] = '0' + @as(u8, @intCast(tmp_len % 10));
                                tmp_len /= 10;
                            }
                            if (self.state.flags & Flags.clength == 0 and
                                !self.handler.onHeader(@constCast("content-length"), numbuf[buf_len..]))
                            {
                                return .err;
                            }
                        }
                        // consume trailing EOL (else: chunked trailers)
                        if (start.* + 2 <= stop and
                            (buf[start.*] == '\r' or buf[start.*] == '\n'))
                        {
                            start.* += 1;
                            if (buf[start.*] == '\r' or buf[start.*] == '\n')
                                start.* += 1;
                        } else {
                            // remove the "headers complete" and "trailer" flags
                            // (C quirk: the response flag is dropped too)
                            self.state.flags = Flags.status_line | Flags.clength;
                            return .re_eval;
                        }
                        // the parsing complete flag
                        self.state.flags |= Flags.complete;
                        return .ok;
                    }
                }
                // consume chunk data
                const missing: u64 = @intCast(-self.state.content_length);
                const avail: u64 = stop - start.*;
                const n: usize = @intCast(@min(missing, avail));
                end = start.* + n;
                if (end > start.* and !self.handler.onBodyChunk(buf[start.*..end]))
                    return .err;
                self.state.read += @intCast(n);
                self.state.content_length += @intCast(n);
                start.* = end;
            }
            return .ok;
        }
    };
}

// ---------------------------------------------------------------------------
// helpers
// ---------------------------------------------------------------------------

/// seeks `ch` in buf[pos..limit); on hit, positions pos AT the char.
inline fn seek2ch(buf: []const u8, pos: *usize, limit: usize, ch: u8) bool {
    if (pos.* >= limit) return false;
    if (std.mem.indexOfScalarPos(u8, buf[0..limit], pos.*, ch)) |i| {
        pos.* = i;
        return true;
    }
    pos.* = limit;
    return false;
}

/// seeks the EOL ('\n'); positions pos AT the '\n' and returns the EOL
/// length (2 for CRLF, 1 for lone LF), or null if no EOL in buffer.
inline fn seek2eol(buf: []const u8, pos: *usize) ?usize {
    if (!seek2ch(buf, pos, buf.len, '\n')) return null;
    if (pos.* > 0 and buf[pos.* - 1] == '\r') return 2;
    return 1;
}

/// Base-10 string-to-number, C `http1_atol` parity: skips leading
/// space/tab/formfeed, accepts any number of +/- signs (toggling), clamps
/// on overflow to maxInt(i64).
fn atol10(buf: []const u8, start: usize, stop: usize) i64 {
    var pos = start;
    var inv = false;
    while (pos < stop and (buf[pos] == ' ' or buf[pos] == '\t' or buf[pos] == 0x0c))
        pos += 1;
    while (pos < stop and (buf[pos] == '-' or buf[pos] == '+')) {
        if (buf[pos] == '-') inv = !inv;
        pos += 1;
    }
    var i: u64 = 0;
    while (pos < stop and i <= (std.math.maxInt(u64) >> 1) / 10 and
        buf[pos] >= '0' and buf[pos] <= '9')
    {
        i = i * 10 + (buf[pos] - '0');
        pos += 1;
    }
    // test for overflow
    if (i >= (std.math.maxInt(u64) >> 1) + 1 or
        (pos < stop and buf[pos] >= '0' and buf[pos] <= '9'))
    {
        i = std.math.maxInt(u64) >> 1;
    }
    if (inv) i = 0 -% i;
    return @bitCast(i);
}

/// Base-16 string-to-number, C `http1_atol16` parity; advances `pos` past
/// the consumed characters (bounded by stop).
fn atol16(buf: []const u8, pos: *usize, stop: usize) i64 {
    var p = pos.*;
    var inv = false;
    var limit: usize = 0;
    while (p < stop and limit < 32 and
        (buf[p] == ' ' or buf[p] == '\t' or buf[p] == 0x0c)) : (limit += 1)
    {
        p += 1;
    }
    limit = 0;
    while (p < stop and limit < 32 and (buf[p] == '-' or buf[p] == '+')) : (limit += 1) {
        if (buf[p] == '-') inv = !inv;
        p += 1;
    }
    if (p < stop and buf[p] == '0')
        p += 1;
    if (p < stop and (buf[p] | 32) == 'x')
        p += 1;
    limit = 0;
    while (p < stop and limit < 32 and buf[p] == '0') : (limit += 1)
        p += 1;
    var i: u64 = 0;
    const top_nibble: u64 = ~(@as(u64, std.math.maxInt(u64)) >> 4);
    while (p < stop and (i & top_nibble) == 0) {
        const c = buf[p];
        if (c >= '0' and c <= '9') {
            i = (i << 4) | (c - '0');
        } else if ((c | 32) >= 'a' and (c | 32) <= 'f') {
            i = (i << 4) | ((c | 32) - ('a' - 10));
        } else break;
        p += 1;
    }
    if (inv) i = 0 -% i;
    pos.* = p;
    return @bitCast(i);
}

/// case-insensitive "chunked" comparison for exactly-7-byte slices
inline fn eqlChunked(s: []const u8) bool {
    return (s[0] | 32) == 'c' and (s[1] | 32) == 'h' and (s[2] | 32) == 'u' and
        (s[3] | 32) == 'n' and (s[4] | 32) == 'k' and (s[5] | 32) == 'e' and
        (s[6] | 32) == 'd';
}

// unit + differential tests live in src/tests/test_http1_parser.zig
// (this file is imported there as a separate module)
