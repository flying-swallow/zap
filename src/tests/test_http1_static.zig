//! Unit tests for native static file serving (src/http1/static.zig) and
//! the mimetype registry, against a fixture directory created in /tmp.
//! Pins http_sendfile2 semantics (see doc/native-backend.md).
const std = @import("std");
const native = @import("native");
const static = native.http1.static;
const mime = native.http1.mime;
const request_data = native.http1.request_data;
const os = native.os;
const RequestData = request_data.RequestData;

// ---------------------------------------------------------------------------
// fixture management
// ---------------------------------------------------------------------------

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    mimes: mime.Registry,
    dir: [:0]u8 = undefined,
    created: std.ArrayList([:0]const u8) = .empty,

    fn init() !Fixture {
        var f = Fixture{
            .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
            .mimes = try mime.Registry.init(std.testing.allocator),
        };
        var prng = std.Random.DefaultPrng.init(@intFromPtr(&f) ^ @returnAddress());
        f.dir = try std.fmt.allocPrintSentinel(f.arena.allocator(), "/tmp/zap_static_{x}", .{prng.random().int(u64)}, 0);
        try os.mkdir(f.dir.ptr, 0o700);
        return f;
    }

    fn a(f: *Fixture) std.mem.Allocator {
        return f.arena.allocator();
    }

    fn addFile(f: *Fixture, name: []const u8, content: []const u8) ![]const u8 {
        const ga = f.arena.allocator();
        const path = try std.fmt.allocPrintSentinel(ga, "{s}/{s}", .{ f.dir, name }, 0);
        const fd = try os.open(path.ptr, .{ .write = true, .create = true, .exclusive = true }, 0o600);
        defer os.close(fd);
        var off: u64 = 0;
        while (off < content.len) {
            off += try os.pwrite(fd, content[@intCast(off)..], off);
        }
        try f.created.append(ga, path);
        return path;
    }

    fn deinit(f: *Fixture) void {
        for (f.created.items) |p| os.unlink(p.ptr) catch {};
        os.rmdir(f.dir.ptr) catch {};
        f.mimes.deinit();
        f.arena.deinit();
    }

    fn req(f: *Fixture, method: []const u8) RequestData {
        _ = f;
        var r = RequestData{};
        r.method = method;
        return r;
    }
};

fn serve(f: *Fixture, r: *RequestData, encoded_path: ?[]const u8) !static.Action {
    return static.sendfile2(f.a(), r, &f.mimes, f.dir, encoded_path);
}

fn readAll(a: std.mem.Allocator, fd: os.fd_t, offset: u64, length: u64) ![]u8 {
    const buf = try a.alloc(u8, @intCast(length));
    var off: u64 = 0;
    while (off < length) {
        const n = try os.pread(fd, buf[@intCast(off)..], offset + off);
        if (n == 0) break;
        off += n;
    }
    os.close(fd);
    return buf[0..@intCast(off)];
}

// ---------------------------------------------------------------------------

test "GET basic file with headers and mimetype" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.addFile("hello.html", "<h1>hi</h1>");

    var r = f.req("GET");
    const action = try serve(&f, &r, "/hello.html");
    try std.testing.expect(action == .send_fd);
    const out = action.send_fd;
    try std.testing.expectEqual(@as(u64, 0), out.offset);
    try std.testing.expectEqual(@as(u64, 11), out.length);
    const body = try readAll(f.a(), out.fd, out.offset, out.length);
    try std.testing.expectEqualStrings("<h1>hi</h1>", body);

    try std.testing.expectEqualStrings("text/html", r.out_headers.get("content-type").?);
    try std.testing.expectEqualStrings("max-age=3600", r.out_headers.get("cache-control").?);
    try std.testing.expect(r.out_headers.get("last-modified") != null);
    try std.testing.expect(r.out_headers.get("etag") != null);
    try std.testing.expectEqual(@as(usize, 200), r.status);
}

test "trailing slash serves index.html" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.addFile("index.html", "INDEX");

    var r = f.req("GET");
    const action = try serve(&f, &r, "/");
    try std.testing.expect(action == .send_fd);
    const body = try readAll(f.a(), action.send_fd.fd, 0, action.send_fd.length);
    try std.testing.expectEqualStrings("INDEX", body);
}

test "missing file and traversal are rejected" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.addFile("real.txt", "data");

    var r = f.req("GET");
    try std.testing.expect((try serve(&f, &r, "/nope.txt")) == .not_found);
    try std.testing.expect((try serve(&f, &r, "/../etc/passwd")) == .not_found);
    try std.testing.expect((try serve(&f, &r, "/a/../real.txt")) == .not_found);
    try std.testing.expect((try serve(&f, &r, "//real.txt")) == .not_found);
    // encoded traversal is caught after decoding
    try std.testing.expect((try serve(&f, &r, "/%2e%2e/etc/passwd")) == .not_found);
    // invalid percent encoding
    try std.testing.expect((try serve(&f, &r, "/%zz.txt")) == .not_found);
}

test "percent-decoded path resolves" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.addFile("a b.txt", "spaced");

    var r = f.req("GET");
    const action = try serve(&f, &r, "/a%20b.txt");
    try std.testing.expect(action == .send_fd);
    const body = try readAll(f.a(), action.send_fd.fd, 0, action.send_fd.length);
    try std.testing.expectEqualStrings("spaced", body);
}

test "gzip sibling with accept-encoding" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.addFile("page.html", "PLAIN");
    _ = try f.addFile("page.html.gz", "GZDATA");

    // without accept-encoding: the plain file
    {
        var r = f.req("GET");
        const action = try serve(&f, &r, "/page.html");
        const body = try readAll(f.a(), action.send_fd.fd, 0, action.send_fd.length);
        try std.testing.expectEqualStrings("PLAIN", body);
        try std.testing.expect(r.out_headers.get("content-encoding") == null);
    }
    // with gzip accept-encoding: the .gz sibling, mimetype from pre-.gz ext
    {
        var r = f.req("GET");
        try r.headers.add(f.a(), "accept-encoding", "deflate, gzip;q=1.0");
        const action = try serve(&f, &r, "/page.html");
        const body = try readAll(f.a(), action.send_fd.fd, 0, action.send_fd.length);
        try std.testing.expectEqualStrings("GZDATA", body);
        try std.testing.expectEqualStrings("gzip", r.out_headers.get("content-encoding").?);
        try std.testing.expectEqualStrings("text/html", r.out_headers.get("content-type").?);
    }
}

test "etag and if-none-match -> 304" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.addFile("tagged.txt", "content");

    var r1 = f.req("GET");
    const first = try serve(&f, &r1, "/tagged.txt");
    os.close(first.send_fd.fd);
    const etag = r1.out_headers.get("etag").?;

    var r2 = f.req("GET");
    try r2.headers.add(f.a(), "if-none-match", etag);
    const second = try serve(&f, &r2, "/tagged.txt");
    try std.testing.expect(second == .finish);
    try std.testing.expectEqual(@as(usize, 304), r2.status);
}

test "range requests" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.addFile("range.bin", "0123456789");

    // bytes=2-5 -> 206 with the slice
    {
        var r = f.req("GET");
        try r.headers.add(f.a(), "range", "bytes=2-5");
        const action = try serve(&f, &r, "/range.bin");
        try std.testing.expectEqual(@as(usize, 206), r.status);
        try std.testing.expectEqual(@as(u64, 2), action.send_fd.offset);
        try std.testing.expectEqual(@as(u64, 4), action.send_fd.length);
        const body = try readAll(f.a(), action.send_fd.fd, action.send_fd.offset, action.send_fd.length);
        try std.testing.expectEqualStrings("2345", body);
        try std.testing.expectEqualStrings("bytes 2-5/10", r.out_headers.get("content-range").?);
        try std.testing.expectEqualStrings("bytes", r.out_headers.get("accept-ranges").?);
    }
    // open-ended "bytes=2-": C parity — whole file, plain 200
    {
        var r = f.req("GET");
        try r.headers.add(f.a(), "range", "bytes=2-");
        const action = try serve(&f, &r, "/range.bin");
        try std.testing.expectEqual(@as(usize, 200), r.status);
        try std.testing.expectEqual(@as(u64, 10), action.send_fd.length);
        os.close(action.send_fd.fd);
    }
    // suffix "bytes=-4": deviation — correct RFC last-4
    {
        var r = f.req("GET");
        try r.headers.add(f.a(), "range", "bytes=-4");
        const action = try serve(&f, &r, "/range.bin");
        try std.testing.expectEqual(@as(usize, 206), r.status);
        const body = try readAll(f.a(), action.send_fd.fd, action.send_fd.offset, action.send_fd.length);
        try std.testing.expectEqualStrings("6789", body);
    }
    // end clamped to EOF
    {
        var r = f.req("GET");
        try r.headers.add(f.a(), "range", "bytes=8-99");
        const action = try serve(&f, &r, "/range.bin");
        try std.testing.expectEqual(@as(usize, 206), r.status);
        const body = try readAll(f.a(), action.send_fd.fd, action.send_fd.offset, action.send_fd.length);
        try std.testing.expectEqualStrings("89", body);
    }
    // if-range with matching etag disables the range
    {
        var r0 = f.req("GET");
        const act0 = try serve(&f, &r0, "/range.bin");
        os.close(act0.send_fd.fd);
        const etag = r0.out_headers.get("etag").?;

        var r = f.req("GET");
        try r.headers.add(f.a(), "if-range", etag);
        try r.headers.add(f.a(), "range", "bytes=2-5");
        const action = try serve(&f, &r, "/range.bin");
        try std.testing.expectEqual(@as(usize, 200), r.status);
        try std.testing.expectEqual(@as(u64, 10), action.send_fd.length);
        os.close(action.send_fd.fd);
    }
}

test "method handling: OPTIONS, HEAD, POST" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.addFile("m.txt", "12345");

    {
        var r = f.req("OPTIONS");
        const action = try serve(&f, &r, "/m.txt");
        try std.testing.expect(action == .finish);
        try std.testing.expectEqual(@as(usize, 200), r.status);
        try std.testing.expectEqualStrings("GET, HEAD", r.out_headers.get("allow").?);
    }
    {
        var r = f.req("HEAD");
        const action = try serve(&f, &r, "/m.txt");
        try std.testing.expect(action == .finish);
        try std.testing.expectEqualStrings("5", r.out_headers.get("content-length").?);
    }
    {
        var r = f.req("POST");
        const action = try serve(&f, &r, "/m.txt");
        try std.testing.expect(action == .send_error);
        try std.testing.expectEqual(@as(u16, 403), action.send_error);
    }
}

test "error pages: custom page and plain-text fallback" {
    var f = try Fixture.init();
    defer f.deinit();
    _ = try f.addFile("404.html", "CUSTOM NOT FOUND");

    // custom page exists
    {
        var r = f.req("GET");
        const action = try static.errorPage(f.a(), &r, &f.mimes, f.dir, 404);
        try std.testing.expect(action == .send_fd);
        try std.testing.expectEqual(@as(usize, 404), r.status);
        const body = try readAll(f.a(), action.send_fd.fd, 0, action.send_fd.length);
        try std.testing.expectEqualStrings("CUSTOM NOT FOUND", body);
    }
    // no page for this status -> plain text
    {
        var r = f.req("GET");
        const action = try static.errorPage(f.a(), &r, &f.mimes, f.dir, 500);
        try std.testing.expect(action == .plain_text);
        try std.testing.expectEqual(@as(usize, 500), r.status);
    }
    // no public folder at all
    {
        var r = f.req("GET");
        const action = try static.errorPage(f.a(), &r, &f.mimes, null, 403);
        try std.testing.expect(action == .plain_text);
    }
}

test "statusText extracts the reason phrase" {
    try std.testing.expectEqualStrings("Not Found", static.statusText(404));
    try std.testing.expectEqualStrings("OK", static.statusText(200));
    try std.testing.expectEqualStrings("Internal Server Error", static.statusText(599));
}

test "sendFile prefix path is not traversal-checked (C parity)" {
    var f = try Fixture.init();
    defer f.deinit();
    const abs = try f.addFile("direct.txt", "DIRECT");

    // Request.sendFile passes the whole path as prefix with encoded=null
    var r = f.req("GET");
    const action = try static.sendfile2(f.a(), &r, &f.mimes, abs, null);
    try std.testing.expect(action == .send_fd);
    const body = try readAll(f.a(), action.send_fd.fd, 0, action.send_fd.length);
    try std.testing.expectEqualStrings("DIRECT", body);
    try std.testing.expectEqualStrings("text/plain", r.out_headers.get("content-type").?);

    // an unknown extension gets no content-type header
    const abs2 = try f.addFile("noext.zzz", "X");
    var r2 = f.req("GET");
    const action2 = try static.sendfile2(f.a(), &r2, &f.mimes, abs2, null);
    try std.testing.expect(action2 == .send_fd);
    os.close(action2.send_fd.fd);
    try std.testing.expect(r2.out_headers.get("content-type") == null);
}
