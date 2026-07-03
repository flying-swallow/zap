//! Unit tests for the native body/query/cookie parser
//! (src/http1/body_parser.zig), pinning facil.io's http_parse_query /
//! http_parse_body / http_parse_cookies / http_add2hash semantics.
//! Corpora mirror the cases exercised end-to-end by test_http_params.zig
//! and test_recvfile*.zig.
const std = @import("std");
const native = @import("native");
const bp = native.http1.body_parser;
const request_data = native.http1.request_data;
const Value = request_data.Value;
const ValueMap = request_data.ValueMap;
const HeaderMap = request_data.HeaderMap;
const Body = request_data.Body;

// parse results live in an arena, like the per-request arena in production
const Ctx = struct {
    arena: std.heap.ArenaAllocator,
    params: ValueMap = .{},

    fn init() Ctx {
        return .{ .arena = std.heap.ArenaAllocator.init(std.testing.allocator) };
    }
    fn a(self: *Ctx) std.mem.Allocator {
        return self.arena.allocator();
    }
    fn deinit(self: *Ctx) void {
        self.arena.deinit();
    }
};

fn expectStr(v: ?Value, expected: []const u8) !void {
    try std.testing.expect(v != null);
    try std.testing.expect(v.? == .str);
    try std.testing.expectEqualStrings(expected, v.?.str);
}

fn expectInt(v: ?Value, expected: i64) !void {
    try std.testing.expect(v != null);
    try std.testing.expect(v.? == .int);
    try std.testing.expectEqual(expected, v.?.int);
}

// ---------------------------------------------------------------------------
// scalar coercion
// ---------------------------------------------------------------------------

test "strToValue: coercion on raw text (http_str2fiobj parity)" {
    var ctx = Ctx.init();
    defer ctx.deinit();
    const a = ctx.a();

    try expectStr(try bp.strToValue(a, "", true), "");
    try std.testing.expect((try bp.strToValue(a, "true", true)).boolean == true);
    try std.testing.expect((try bp.strToValue(a, "TRUE", true)).boolean == true);
    try std.testing.expect((try bp.strToValue(a, "false", true)).boolean == false);
    try std.testing.expect((try bp.strToValue(a, "null", true)) == .nul);
    try expectInt(try bp.strToValue(a, "123", true), 123);
    try expectInt(try bp.strToValue(a, "-42", true), -42);
    try expectInt(try bp.strToValue(a, "+7", true), 7);
    // fio_atol bases: hex, binary, octal
    try expectInt(try bp.strToValue(a, "0x10", true), 16);
    try expectInt(try bp.strToValue(a, "x10", true), 16);
    try expectInt(try bp.strToValue(a, "0b101", true), 5);
    try expectInt(try bp.strToValue(a, "017", true), 15);
    // cursed fio_atol quirk: a bare base prefix with zero digits is a
    // fully-consumed number -> Int 0 ("b"/"x" values coerce to 0!)
    try expectInt(try bp.strToValue(a, "b", true), 0);
    try expectInt(try bp.strToValue(a, "x", true), 0);
    try expectInt(try bp.strToValue(a, "0x", true), 0);
    // floats
    try std.testing.expectEqual(@as(f64, 1.1), (try bp.strToValue(a, "1.1", true)).float);
    try std.testing.expectEqual(@as(f64, 1000), (try bp.strToValue(a, "1e3", true)).float);
    // strings, with decoding when encoded=1
    try expectStr(try bp.strToValue(a, "hello", true), "hello");
    try expectStr(try bp.strToValue(a, "a%20b", true), "a b");
    try expectStr(try bp.strToValue(a, "a+b", true), "a b");
    try expectStr(try bp.strToValue(a, "a+b", false), "a+b");
    try expectStr(try bp.strToValue(a, "12x", true), "12x");
}

// ---------------------------------------------------------------------------
// query parsing
// ---------------------------------------------------------------------------

test "parseQuery: basic pairs, types, ordering" {
    var ctx = Ctx.init();
    defer ctx.deinit();
    const a = ctx.a();

    try bp.parseQuery(a, &ctx.params, "one=1&two=hello&pi=3.14&yes=true&empty=");
    try std.testing.expectEqual(@as(usize, 5), ctx.params.count());
    try expectInt(ctx.params.get("one"), 1);
    try expectStr(ctx.params.get("two"), "hello");
    try std.testing.expectEqual(@as(f64, 3.14), ctx.params.get("pi").?.float);
    try std.testing.expect(ctx.params.get("yes").?.boolean);
    try expectStr(ctx.params.get("empty"), "");

    // insertion order
    const keys = ctx.params.map.keys();
    try std.testing.expectEqualStrings("one", keys[0]);
    try std.testing.expectEqualStrings("empty", keys[4]);
}

test "parseQuery: bare flag dropped, &amp; skipped, decoded key/value" {
    var ctx = Ctx.init();
    defer ctx.deinit();
    const a = ctx.a();

    try bp.parseQuery(a, &ctx.params, "flag&a=1&amp;b=2&k%20ey=v%26al");
    try std.testing.expect(ctx.params.get("flag") == null);
    try expectInt(ctx.params.get("a"), 1);
    try expectInt(ctx.params.get("b"), 2);
    try expectStr(ctx.params.get("k ey"), "v&al");
}

test "parseQuery: nesting (http_add2hash)" {
    var ctx = Ctx.init();
    defer ctx.deinit();
    const a = ctx.a();

    try bp.parseQuery(a, &ctx.params, "user[name]=joe&user[age]=33&files[]=aa&files[]=bb&k=1&k=2");

    const user = ctx.params.get("user").?.hash;
    try expectStr(user.get("name"), "joe");
    try expectInt(user.get("age"), 33);

    const files = ctx.params.get("files").?.array;
    try std.testing.expectEqual(@as(usize, 2), files.items.len);
    try expectStr(files.items[0], "aa");
    try expectStr(files.items[1], "bb");

    // repeated plain key -> array promotion
    const k = ctx.params.get("k").?.array;
    try expectInt(k.items[0], 1);
    try expectInt(k.items[1], 2);
}

test "parseQuery: hash-in-array with key-uniqueness advancing" {
    var ctx = Ctx.init();
    defer ctx.deinit();
    const a = ctx.a();

    try bp.parseQuery(a, &ctx.params, "a[][k]=1&a[][v]=xx&a[][k]=2");
    const arr = ctx.params.get("a").?.array;
    // first hash holds k+v, the repeated k advances to a second hash
    try std.testing.expectEqual(@as(usize, 2), arr.items.len);
    try expectInt(arr.items[0].hash.get("k"), 1);
    try expectStr(arr.items[0].hash.get("v"), "xx");
    try expectInt(arr.items[1].hash.get("k"), 2);
}

test "parseQuery: malformed nesting silently dropped" {
    var ctx = Ctx.init();
    defer ctx.deinit();
    const a = ctx.a();

    try bp.parseQuery(a, &ctx.params, "a[][]=1&[]=2&=3&ok=4");
    // C parity: "a[][]" and "=3" are dropped, but "[]=2" strips down to an
    // EMPTY key that IS inserted (http_add2hash quirk)
    try std.testing.expectEqual(@as(usize, 2), ctx.params.count());
    try expectInt(ctx.params.get(""), 2);
    try expectInt(ctx.params.get("ok"), 4);
}

test "parseQuery: encoded bracket names stay flat" {
    var ctx = Ctx.init();
    defer ctx.deinit();
    const a = ctx.a();

    // %5B / %5D decode AFTER nesting analysis -> flat key "a[b]"
    try bp.parseQuery(a, &ctx.params, "a%5Bb%5D=1");
    try expectInt(ctx.params.get("a[b]"), 1);
}

// ---------------------------------------------------------------------------
// cookies
// ---------------------------------------------------------------------------

test "parseCookies: cookie and set-cookie request headers" {
    var ctx = Ctx.init();
    defer ctx.deinit();
    const a = ctx.a();

    var headers = HeaderMap{};
    try headers.add(a, "cookie", "a=1; b=hello; c=true");
    try headers.add(a, "set-cookie", "sc=v; Max-Age=100; secure");

    var cookies = ValueMap{};
    try bp.parseCookies(a, &cookies, &headers, true);

    try expectInt(cookies.get("a"), 1);
    try expectStr(cookies.get("b"), "hello");
    try std.testing.expect(cookies.get("c").?.boolean);
    // set-cookie: only the first name=value pair
    try expectStr(cookies.get("sc"), "v");
    try std.testing.expect(cookies.get("Max-Age") == null);
    try std.testing.expectEqual(@as(usize, 4), cookies.count());
}

// ---------------------------------------------------------------------------
// parseBody: urlencoded + json
// ---------------------------------------------------------------------------

fn bodyFrom(a: std.mem.Allocator, data: []const u8) !Body {
    var b = Body.initRam();
    try b.append(a, data);
    return b;
}

test "parseBody: urlencoded" {
    var ctx = Ctx.init();
    defer ctx.deinit();
    const a = ctx.a();

    var body = try bodyFrom(a, "one=1&two=2&string=hello&float=1.1&bool=true");
    try bp.parseBody(a, &ctx.params, false, &body, "application/x-www-form-urlencoded");
    try expectInt(ctx.params.get("one"), 1);
    try expectInt(ctx.params.get("two"), 2);
    try expectStr(ctx.params.get("string"), "hello");
    try std.testing.expectEqual(@as(f64, 1.1), ctx.params.get("float").?.float);
    try std.testing.expect(ctx.params.get("bool").?.boolean);
}

test "parseBody: json object root" {
    var ctx = Ctx.init();
    defer ctx.deinit();
    const a = ctx.a();

    var body = try bodyFrom(a, "{\"name\":\"joe\",\"age\":33,\"tags\":[1,\"two\"]}");
    try bp.parseBody(a, &ctx.params, false, &body, "application/json");
    try expectStr(ctx.params.get("name"), "joe");
    try expectInt(ctx.params.get("age"), 33);
    const tags = ctx.params.get("tags").?.array;
    try expectInt(tags.items[0], 1);
    try expectStr(tags.items[1], "two");
}

test "parseBody: json non-object root wraps as JSON key" {
    var ctx = Ctx.init();
    defer ctx.deinit();
    const a = ctx.a();

    var body = try bodyFrom(a, "[1,2,3]");
    try bp.parseBody(a, &ctx.params, false, &body, "application/json");
    const arr = ctx.params.get("JSON").?.array;
    try std.testing.expectEqual(@as(usize, 3), arr.items.len);
}

test "parseBody: error conditions" {
    var ctx = Ctx.init();
    defer ctx.deinit();
    const a = ctx.a();

    // no body
    var empty = Body{};
    try std.testing.expectError(error.ParseBody, bp.parseBody(a, &ctx.params, false, &empty, "application/json"));
    // content-type too short (< 16 chars)
    var body = try bodyFrom(a, "x=1");
    try std.testing.expectError(error.ParseBody, bp.parseBody(a, &ctx.params, false, &body, "text/plain"));
    // no content-type
    try std.testing.expectError(error.ParseBody, bp.parseBody(a, &ctx.params, false, &body, null));
    // json when params already exist
    var body2 = try bodyFrom(a, "{\"a\":1}");
    try std.testing.expectError(error.ParseBody, bp.parseBody(a, &ctx.params, true, &body2, "application/json"));
    // invalid json
    var body3 = try bodyFrom(a, "{nope");
    try std.testing.expectError(error.ParseBody, bp.parseBody(a, &ctx.params, false, &body3, "application/json"));
}

// ---------------------------------------------------------------------------
// parseBody: multipart
// ---------------------------------------------------------------------------

const boundary = "----zapTestBoundary1234";
const mp_ct = "multipart/form-data; boundary=" ++ boundary;

fn mpPart(a: std.mem.Allocator, out: *std.ArrayList(u8), headers: []const u8, value: []const u8) !void {
    try out.appendSlice(a, "--" ++ boundary ++ "\r\n");
    try out.appendSlice(a, headers);
    try out.appendSlice(a, "\r\n");
    try out.appendSlice(a, value);
    try out.appendSlice(a, "\r\n");
}

fn mpEnd(a: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
    try out.appendSlice(a, "--" ++ boundary ++ "--\r\n");
}

test "parseBody: multipart fields and file (with content-type)" {
    var ctx = Ctx.init();
    defer ctx.deinit();
    const a = ctx.a();

    var form: std.ArrayList(u8) = .empty;
    try mpPart(a, &form, "Content-Disposition: form-data; name=\"greeting\"\r\n", "hello world");
    try mpPart(a, &form, "Content-Disposition: form-data; name=\"count\"\r\n", "42");
    try mpPart(a, &form, "Content-Disposition: form-data; name=\"upload\"; filename=\"test.bin\"\r\nContent-Type: application/octet-stream\r\n", "BINARY\x00DATA");
    try mpEnd(a, &form);

    var body = try bodyFrom(a, form.items);
    try bp.parseBody(a, &ctx.params, false, &body, mp_ct);

    try expectStr(ctx.params.get("greeting"), "hello world");
    // pinned quirk: coercion applies to multipart field values too
    try expectInt(ctx.params.get("count"), 42);

    const upload = ctx.params.get("upload").?.hash;
    try expectStr(upload.get("data"), "BINARY\x00DATA");
    try expectStr(upload.get("name"), "test.bin");
    try expectStr(upload.get("type"), "application/octet-stream");
}

test "parseBody: multipart file without content-type has no [type]" {
    var ctx = Ctx.init();
    defer ctx.deinit();
    const a = ctx.a();

    var form: std.ArrayList(u8) = .empty;
    try mpPart(a, &form, "Content-Disposition: form-data; name=\"f\"; filename=\"x.txt\"\r\n", "content here");
    try mpEnd(a, &form);

    var body = try bodyFrom(a, form.items);
    try bp.parseBody(a, &ctx.params, false, &body, mp_ct);

    const f = ctx.params.get("f").?.hash;
    try expectStr(f.get("data"), "content here");
    try expectStr(f.get("name"), "x.txt");
    try std.testing.expect(f.get("type") == null);
}

test "parseBody: multipart large file spans 4096-byte windows (partial path)" {
    var ctx = Ctx.init();
    defer ctx.deinit();
    const a = ctx.a();

    // ~20KiB deterministic payload without boundary-like content
    var payload: std.ArrayList(u8) = .empty;
    {
        var i: usize = 0;
        while (i < 1000) : (i += 1) {
            const line = try std.fmt.allocPrint(a, "line {d} abcdefghijk\n", .{i});
            try payload.appendSlice(a, line);
        }
    }

    var form: std.ArrayList(u8) = .empty;
    try mpPart(a, &form, "Content-Disposition: form-data; name=\"big\"; filename=\"big.txt\"\r\nContent-Type: text/plain\r\n", payload.items);
    try mpPart(a, &form, "Content-Disposition: form-data; name=\"after\"\r\n", "tail");
    try mpEnd(a, &form);

    var body = try bodyFrom(a, form.items);
    try bp.parseBody(a, &ctx.params, false, &body, mp_ct);

    const big = ctx.params.get("big").?.hash;
    try expectStr(big.get("name"), "big.txt");
    try expectStr(big.get("type"), "text/plain");
    const data = big.get("data").?.str;
    try std.testing.expectEqual(payload.items.len, data.len);
    try std.testing.expect(std.mem.eql(u8, payload.items, data));
    try expectStr(ctx.params.get("after"), "tail");
}

test "parseBody: multipart multi-file, plain name promotes to arrays" {
    var ctx = Ctx.init();
    defer ctx.deinit();
    const a = ctx.a();

    // name WITHOUT brackets repeated: name[data] keys repeat and promote to
    // arrays inside one hash — the shape fiobj2HttpParam reads as
    // Array_Binfile
    var form: std.ArrayList(u8) = .empty;
    try mpPart(a, &form, "Content-Disposition: form-data; name=\"file\"; filename=\"a.txt\"\r\nContent-Type: text/plain\r\n", "AAA");
    try mpPart(a, &form, "Content-Disposition: form-data; name=\"file\"; filename=\"b.txt\"\r\nContent-Type: text/plain\r\n", "BBB");
    try mpEnd(a, &form);

    var body = try bodyFrom(a, form.items);
    try bp.parseBody(a, &ctx.params, false, &body, mp_ct);

    const file = ctx.params.get("file").?.hash;
    const datas = file.get("data").?.array;
    try expectStr(datas.items[0], "AAA");
    try expectStr(datas.items[1], "BBB");
    const names = file.get("name").?.array;
    try expectStr(names.items[0], "a.txt");
    try expectStr(names.items[1], "b.txt");
}

test "parseBody: multipart multi-file with [] name becomes array of hashes" {
    var ctx = Ctx.init();
    defer ctx.deinit();
    const a = ctx.a();

    // name="files[]": "files[][data]" hits the array-of-hash nesting path;
    // the repeated [data] key advances to a fresh hash per file (C parity)
    var form: std.ArrayList(u8) = .empty;
    try mpPart(a, &form, "Content-Disposition: form-data; name=\"files[]\"; filename=\"a.txt\"\r\nContent-Type: text/plain\r\n", "AAA");
    try mpPart(a, &form, "Content-Disposition: form-data; name=\"files[]\"; filename=\"b.txt\"\r\nContent-Type: text/plain\r\n", "BBB");
    try mpEnd(a, &form);

    var body = try bodyFrom(a, form.items);
    try bp.parseBody(a, &ctx.params, false, &body, mp_ct);

    const files = ctx.params.get("files").?.array;
    try std.testing.expectEqual(@as(usize, 2), files.items.len);
    try expectStr(files.items[0].hash.get("data"), "AAA");
    try expectStr(files.items[0].hash.get("name"), "a.txt");
    try expectStr(files.items[1].hash.get("data"), "BBB");
    try expectStr(files.items[1].hash.get("name"), "b.txt");
}

test "parseBody: malformed multipart returns success with partial params (C parity)" {
    var ctx = Ctx.init();
    defer ctx.deinit();
    const a = ctx.a();

    // a valid part followed by a part with headers but no name= attribute:
    // the parser errors there, keeping the params collected so far
    var form: std.ArrayList(u8) = .empty;
    try mpPart(a, &form, "Content-Disposition: form-data; name=\"good\"\r\n", "1");
    try form.appendSlice(a, "--" ++ boundary ++ "\r\nContent-Disposition: form-data; nameless\r\n\r\nvalue that never terminates properly");

    var body = try bodyFrom(a, form.items);
    try bp.parseBody(a, &ctx.params, false, &body, mp_ct);
    try expectInt(ctx.params.get("good"), 1);
}

test "parseBody: multipart boundary missing in content-type" {
    var ctx = Ctx.init();
    defer ctx.deinit();
    const a = ctx.a();
    var body = try bodyFrom(a, "irrelevant");
    try std.testing.expectError(error.ParseBody, bp.parseBody(a, &ctx.params, false, &body, "multipart/form-data"));
}
