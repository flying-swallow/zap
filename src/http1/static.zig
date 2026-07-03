//! Static file serving for the native backend — parity port of facil.io's
//! `http_sendfile2` and `http_send_error` (http.c) as PURE decision logic:
//! this module prepares status/headers on the RequestData and tells the
//! caller (the protocol layer) what to send; it performs no socket I/O.
//!
//! Ported semantics: percent-decoding of the encoded path (with `//` and
//! `/../` traversal rejection — the un-encoded `prefix` from
//! `Request.sendFile` is deliberately NOT checked, C parity), `index.html`
//! on trailing '/', `.gz` sibling when the request accepts gzip, ETag
//! (base64 of a hash of size^mtime) + If-None-Match -> 304, If-Range,
//! single-range 206 responses (multi-range uses the first range only),
//! GET/HEAD/OPTIONS handling (other methods -> 403), open failure -> 500,
//! `<status>.html` error pages from the public folder.
//!
//! DEVIATION (documented): suffix ranges ("bytes=-N") serve the last N
//! bytes per RFC 7233; fio computes `offset = size - start` with a negative
//! start (offset past EOF) and serves garbage.
const std = @import("std");
const Allocator = std.mem.Allocator;
const os = @import("../core/os.zig");
const request_data = @import("request_data.zig");
const response = @import("response.zig");
const body_parser = @import("body_parser.zig");
const mime = @import("mime.zig");
const RequestData = request_data.RequestData;

pub const Action = union(enum) {
    /// no such file (C returns -1): public-folder dispatch falls through to
    /// the user handler; Request.sendFile surfaces error.SendFile
    not_found,
    /// status + headers prepared on the request; send an empty-body finish
    /// (304 / OPTIONS / HEAD)
    finish,
    /// send the error page for this status (http_send_error)
    send_error: u16,
    /// headers prepared; stream `length` bytes from `fd` at `offset`, then
    /// close the fd
    send_fd: struct { fd: os.fd_t, offset: u64, length: u64 },
};

const max_path = 4096;

/// http_sendfile2: serves `prefix` + percent-decoded(`encoded`).
pub fn sendfile2(
    a: Allocator,
    r: *RequestData,
    mimes: *const mime.Registry,
    prefix: []const u8,
    encoded: ?[]const u8,
) Allocator.Error!Action {
    var pathbuf: [max_path]u8 = undefined;
    var plen: usize = 0;

    // build filename: prefix, dropping a duplicate '/' at the join
    var prefix_len = prefix.len;
    if (encoded != null and prefix_len > 0 and prefix[prefix_len - 1] == '/' and
        encoded.?.len > 0 and encoded.?[0] == '/')
    {
        prefix_len -= 1;
    }
    if (prefix_len + 16 >= max_path) return .not_found;
    @memcpy(pathbuf[0..prefix_len], prefix[0..prefix_len]);
    plen = prefix_len;

    if (encoded) |enc| {
        // decode '%XX' (no '+' handling here — C parity)
        var i: usize = 0;
        while (i < enc.len) {
            if (plen + 14 >= max_path) return .not_found;
            if (enc[i] == '%') {
                if (i + 2 >= enc.len) return .not_found;
                const hi = hexVal(enc[i + 1]) orelse return .not_found;
                const lo = hexVal(enc[i + 2]) orelse return .not_found;
                pathbuf[plen] = (@as(u8, hi) << 4) | lo;
                plen += 1;
                i += 3;
            } else {
                pathbuf[plen] = enc[i];
                plen += 1;
                i += 1;
            }
        }
        // test for path manipulations after decoding
        if (testEncodedPath(pathbuf[prefix_len..plen])) return .not_found;
    }
    if (plen == 0) return .not_found;
    if (pathbuf[plen - 1] == '/') {
        @memcpy(pathbuf[plen..][0..10], "index.html");
        plen += 10;
    }

    // test for file existence (with optional .gz sibling)
    var is_gz = false;
    var st: os.Stat = undefined;
    found: {
        if (r.headers.get("accept-encoding")) |ac| {
            if (std.mem.indexOf(u8, ac, "gzip") != null) {
                if (!(plen >= 3 and pathbuf[plen - 3] == '.' and
                    pathbuf[plen - 2] == 'g' and pathbuf[plen - 1] == 'z'))
                {
                    @memcpy(pathbuf[plen..][0..3], ".gz");
                    pathbuf[plen + 3] = 0;
                    if (os.stat(pathbuf[0 .. plen + 3 :0])) |gz_st| {
                        if (gz_st.is_file) {
                            plen += 3;
                            is_gz = true;
                            st = gz_st;
                            break :found;
                        }
                    } else |_| {}
                }
            }
        }
        pathbuf[plen] = 0;
        st = os.stat(pathbuf[0..plen :0]) catch return .not_found;
        if (!st.is_file) return .not_found;
    }
    const path = blk: {
        pathbuf[plen] = 0;
        break :blk pathbuf[0..plen :0];
    };

    // last-modified (file mtime) + cache-control
    {
        var datebuf: [response.date_len]u8 = undefined;
        const lm = response.formatHttpDate(&datebuf, @intCast(@max(st.mtime_sec, 0)));
        try r.out_headers.add(a, "last-modified", lm);
    }
    try r.out_headers.add(a, "cache-control", "max-age=3600");

    // etag: base64 of a hash of size ^ mtime (self-consistent; the exact
    // hash function differs from fio's siphash — only equality matters)
    var etag_buf: [16]u8 = undefined;
    const etag: []const u8 = blk: {
        const seed: u64 = st.size ^ @as(u64, @bitCast(st.mtime_sec));
        const h = std.hash.Wyhash.hash(0, std.mem.asBytes(&seed));
        const n = std.base64.standard.Encoder.encode(&etag_buf, std.mem.asBytes(&h));
        break :blk n;
    };
    try r.out_headers.add(a, "etag", etag);

    // if-none-match -> 304
    if (r.headers.get("if-none-match")) |inm| {
        if (std.mem.eql(u8, inm, etag)) {
            r.status = 304;
            return .finish;
        }
    }

    // ranges (if-range with a matching etag disables them)
    var offset: u64 = 0;
    var length: u64 = st.size;
    {
        const if_range_matches = if (r.headers.get("if-range")) |ir|
            std.mem.eql(u8, ir, etag)
        else
            false;
        if (!if_range_matches) {
            if (r.headers.get("range")) |range| parse_range: {
                if (!std.mem.startsWith(u8, range, "bytes=")) break :parse_range;
                const spec = range[6..];
                var pos: usize = 0;
                const start_at = body_parser.fioAtol(spec, &pos) orelse break :parse_range;
                if (start_at >= 0 and @as(u64, @intCast(start_at)) >= st.size) break :parse_range;
                var end_at: i64 = 0;
                if (start_at >= 0) {
                    pos += 1; // skip '-'
                    end_at = body_parser.fioAtol(spec, &pos) orelse 0;
                    // C parity: open-ended "bytes=N-" serves the WHOLE file
                    // as a plain 200 (fio never parses an end here)
                    if (end_at <= 0) break :parse_range;
                }
                // we ignore multiple ranges, responding with the first only
                if (start_at < 0) {
                    // DEVIATION: correct RFC suffix range (fio computes an
                    // offset past EOF here and serves garbage)
                    const suffix: u64 = @intCast(-start_at);
                    if (suffix < st.size) {
                        offset = st.size - suffix;
                        length = suffix;
                    }
                } else {
                    offset = @intCast(start_at);
                    const end_u: u64 = @intCast(end_at);
                    // DEVIATION: end < start serves the whole file (fio
                    // computes a negative length); end past EOF is clamped
                    if (end_u < offset) {
                        offset = 0;
                        break :parse_range;
                    }
                    length = @min(end_u, st.size - 1) - offset + 1;
                }
                r.status = 206;
                var crange: [80]u8 = undefined;
                const cr = std.fmt.bufPrint(&crange, "bytes {d}-{d}/{d}", .{ offset, offset + length - 1, st.size }) catch unreachable;
                try r.out_headers.add(a, "content-range", cr);
                try r.out_headers.add(a, "accept-ranges", "bytes");
            }
        }
    }

    // method dispatch
    const m = r.method;
    if (m.len == 7 and std.ascii.eqlIgnoreCase(m, "options")) {
        try r.out_headers.add(a, "allow", "GET, HEAD");
        r.status = 200;
        return .finish;
    }
    const is_get = m.len == 3 and std.ascii.eqlIgnoreCase(m, "get");
    const is_head = m.len == 4 and std.ascii.eqlIgnoreCase(m, "head");
    if (!is_get and !is_head) {
        return .{ .send_error = 403 };
    }

    if (is_head) {
        try response.addContentLength(&r.out_headers, a, length);
        return .finish;
    }

    // GET: open and stream
    const fd = os.open(path, .{}, 0) catch {
        return .{ .send_error = 500 };
    };
    if (is_gz) {
        try r.out_headers.add(a, "content-encoding", "gzip");
    }
    // content-type from the extension (before ".gz" for gzipped siblings)
    {
        const base = if (is_gz) path[0 .. path.len - 3] else path[0..path.len];
        if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| {
            if (mimes.find(base[dot + 1 ..])) |mt| {
                try r.out_headers.add(a, "content-type", mt);
            }
        }
    }
    return .{ .send_fd = .{ .fd = fd, .offset = offset, .length = length } };
}

/// http_send_error: try `<public_folder>/<status>.html`, else tell the
/// caller to send the plain status text with the txt mimetype.
pub const ErrorPageAction = union(enum) {
    /// stream the error page file (status already set on the request)
    send_fd: struct { fd: os.fd_t, offset: u64, length: u64 },
    /// no page: send the plain status-text body (txt mimetype)
    plain_text,
};

pub fn errorPage(
    a: Allocator,
    r: *RequestData,
    mimes: *const mime.Registry,
    public_folder: ?[]const u8,
    status: u16,
) Allocator.Error!ErrorPageAction {
    var err: u16 = status;
    if (err < 100 or err >= 1000) err = 500;
    r.status = err;
    if (public_folder) |pf| {
        var buf: [16]u8 = undefined;
        const page = std.fmt.bufPrint(&buf, "/{d}.html", .{err}) catch unreachable;
        switch (try sendfile2(a, r, mimes, pf, page)) {
            .send_fd => |f| {
                // an error page overrides whatever status sendfile2 chose
                r.status = err;
                return .{ .send_fd = .{ .fd = f.fd, .offset = f.offset, .length = f.length } };
            },
            .finish => {
                // e.g. 304 on the error page itself; treat as plain text
                r.status = err;
            },
            .not_found, .send_error => {},
        }
    }
    return .plain_text;
}

/// status text for plain error bodies (http_status2str — the status-line
/// text without the protocol prefix)
pub fn statusText(status: usize) []const u8 {
    const line = response.statusLine(status);
    // "HTTP/1.1 XXX <text>\r\n"
    const start = std.mem.indexOfScalarPos(u8, line, 9, ' ').? + 1;
    return line[start .. line.len - 2];
}

/// rejects "//" and "/../" in the decoded path (http_test_encoded_path)
fn testEncodedPath(p: []const u8) bool {
    var rest = p;
    while (std.mem.indexOfScalar(u8, rest, '/')) |i| {
        const after = rest[i + 1 ..];
        if (after.len >= 1 and after[0] == '/') return true;
        if (after.len >= 3 and after[0] == '.' and after[1] == '.' and after[2] == '/') return true;
        rest = after;
    }
    return false;
}

fn hexVal(c: u8) ?u4 {
    return switch (c) {
        '0'...'9' => @intCast(c - '0'),
        'a'...'f' => @intCast(c - 'a' + 10),
        'A'...'F' => @intCast(c - 'A' + 10),
        else => null,
    };
}
