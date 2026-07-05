//! Pure-Zig HTTP parameter parsing (query strings, cookies, and
//! url-encoded / multipart / JSON request bodies).
//!
//! This is a port of facil.io's `http_parse_query`, `http_parse_cookies`,
//! `http_parse_body`, `http_add2hash`/`http_str2fiobj` (http.c) and the
//! multipart parser (`http_mime_parser.h`), lifted from zap's native-backend
//! `body_parser.zig` and retargeted at zap's public `HttpParam` types so the
//! `zap.Request` API is unchanged. facil.io as a server backend is no longer
//! consulted for parameter parsing.
//!
//! Pinned facil.io quirks replicated on purpose:
//! - scalar type coercion happens on the RAW (still-encoded) text:
//!   "true"/"false"/"null" (case-insensitive), fio_atol integers (with
//!   0x/x hex, 0b/b binary and leading-0 octal bases!), floats
//! - `?flag` without '=' is dropped; a literal "&amp;" separator is skipped
//! - nesting: `a[b]` hash, `a[]` array, `a[][k]` hash-in-array with
//!   key-uniqueness advancing, depth <= 32, `a[][]` errors (silently)
//! - a repeated plain key converts the existing value into an array
//! - multipart file parts become `name[data]`, `name[name]`, `name[type]`
//!   sub-keys; coercion applies to [data] too
//! - a malformed multipart body yields the params parsed so far and SUCCESS

const std = @import("std");
const Allocator = std.mem.Allocator;
const fio_number = @import("fio_number.zig");

// ===========================================================================
// Public HttpParam types (owned here, re-exported from request.zig)
// ===========================================================================

/// Key value pair of strings from HTTP parameters
pub const HttpParamStrKV = struct {
    key: []const u8,
    value: []const u8,
};

/// List of key value pairs of Http param strings.
pub const HttpParamStrKVList = struct {
    items: []HttpParamStrKV,
    allocator: Allocator,

    pub fn deinit(self: *HttpParamStrKVList) void {
        for (self.items) |item| {
            self.allocator.free(item.key);
            self.allocator.free(item.value);
        }
        self.allocator.free(self.items);
    }
};

/// List of key value pairs of Http params (might be of different types).
pub const HttpParamKVList = struct {
    items: []HttpParamKV,
    allocator: Allocator,
    pub fn deinit(self: *HttpParamKVList) void {
        for (self.items) |*item| {
            self.allocator.free(item.key);
            if (item.value) |*v| {
                v.free(self.allocator);
            }
        }
        self.allocator.free(self.items);
    }
};

/// Enum for HttpParam tagged union
pub const HttpParamValueType = enum {
    Bool,
    Int,
    Float,
    String,
    Unsupported,
    Hash_Binfile,
    Array_Binfile,
};

/// Tagged union holding a typed Http param
pub const HttpParam = union(HttpParamValueType) {
    Bool: bool,
    Int: isize,
    Float: f64,
    /// we don't do writable strings here
    String: []const u8,
    /// value will always be null
    Unsupported: ?void,
    /// we assume hashes are because of file transmissions
    Hash_Binfile: HttpParamBinaryFile,
    /// value will always be null
    Array_Binfile: std.ArrayList(HttpParamBinaryFile),

    pub fn free(self: *HttpParam, alloc: Allocator) void {
        switch (self.*) {
            .String => |s| alloc.free(s),
            .Array_Binfile => |*a| {
                a.deinit(alloc);
            },
            else => {
                // nothing to free
            },
        }
    }
};

/// Key value pair of one typed Http param
pub const HttpParamKV = struct {
    key: []const u8,
    value: ?HttpParam,
};

/// Struct representing an uploaded file.
pub const HttpParamBinaryFile = struct {
    ///  file contents
    data: ?[]const u8 = null,
    /// mimetype
    mimetype: ?[]const u8 = null,
    /// filename
    filename: ?[]const u8 = null,

    /// format function for printing file upload data
    pub fn format(value: HttpParamBinaryFile, comptime _: []const u8, _: std.fmt.FormatOptions, writer: anytype) !void {
        const d = value.data orelse "\\0";
        const m = value.mimetype orelse "null";
        const f = value.filename orelse "null";
        return writer.print("<{s} ({s}): {any}>", .{ f, m, d });
    }
};

// ===========================================================================
// Internal value tree (FIOBJ-equivalent) that the parser builds into
// ===========================================================================

/// The value shapes `http_add2hash` + `http_str2fiobj` produce: scalars with
/// type coercion, nested hashes (`user[name]`), arrays (`files[]`).
pub const Value = union(enum) {
    nul,
    boolean: bool,
    int: isize,
    float: f64,
    /// decoded string (arena-owned)
    str: []const u8,
    array: std.ArrayList(Value),
    hash: ValueMap,

    pub fn deinit(v: *Value, a: Allocator) void {
        switch (v.*) {
            .array => |*arr| {
                for (arr.items) |*item| item.deinit(a);
                arr.deinit(a);
            },
            .hash => |*h| h.deinit(a),
            else => {},
        }
    }

    /// stringified form, mirroring util.fio2strAlloc's conversions
    /// (Bool -> "true"/"false", numbers via decimal, null -> "null")
    pub fn toOwnedString(v: *const Value, a: Allocator) ![]const u8 {
        return switch (v.*) {
            .nul => try a.dupe(u8, "null"),
            .boolean => |b| try a.dupe(u8, if (b) "true" else "false"),
            .int => |i| try std.fmt.allocPrint(a, "{d}", .{i}),
            .float => |f| try std.fmt.allocPrint(a, "{d}", .{f}),
            .str => |s| try a.dupe(u8, s),
            else => try a.dupe(u8, "unknown_type"),
        };
    }
};

/// insertion-ordered map (fiobj hashes iterate in insertion order — pinned
/// by test_http_params). Owns its keys (duped on first insert) and values.
pub const ValueMap = struct {
    map: std.StringArrayHashMapUnmanaged(Value) = .empty,

    /// insert or replace; the old value (if any) is freed
    pub fn put(m: *ValueMap, a: Allocator, key: []const u8, value: Value) !void {
        const gop = try m.map.getOrPut(a, key);
        if (gop.found_existing) {
            gop.value_ptr.deinit(a);
        } else {
            gop.key_ptr.* = try a.dupe(u8, key);
        }
        gop.value_ptr.* = value;
    }

    /// insert or swap: returns the previous value (caller owns it) instead
    /// of freeing — fiobj_hash_replace semantics for http_add2hash
    pub fn fetchPut(m: *ValueMap, a: Allocator, key: []const u8, value: Value) !?Value {
        const gop = try m.map.getOrPut(a, key);
        var old: ?Value = null;
        if (gop.found_existing) {
            old = gop.value_ptr.*;
        } else {
            gop.key_ptr.* = try a.dupe(u8, key);
        }
        gop.value_ptr.* = value;
        return old;
    }

    pub fn get(m: *const ValueMap, key: []const u8) ?Value {
        return m.map.get(key);
    }

    pub fn getPtr(m: *ValueMap, key: []const u8) ?*Value {
        return m.map.getPtr(key);
    }

    pub fn count(m: *const ValueMap) usize {
        return m.map.count();
    }

    pub fn deinit(m: *ValueMap, a: Allocator) void {
        for (m.map.keys()) |k| a.free(k);
        for (m.map.values()) |*v| v.deinit(a);
        m.map.deinit(a);
    }
};

/// In-memory body wrapper, exposing the read interface the multipart driver
/// needs. The whole body is already resident on the facil.io backend, so
/// pread/materialize just index into the slice.
const Body = struct {
    data: []const u8,

    fn len(self: *const Body) u64 {
        return self.data.len;
    }

    fn pread(self: *const Body, buf: []u8, off: u64) !usize {
        if (off >= self.data.len) return 0;
        const start: usize = @intCast(off);
        const n = @min(buf.len, self.data.len - start);
        @memcpy(buf[0..n], self.data[start..][0..n]);
        return n;
    }

    fn materialize(self: *const Body, a: Allocator) !?[]const u8 {
        _ = a;
        return self.data;
    }
};

// ===========================================================================
// URL decoding (http_decode_url)
// ===========================================================================

fn hexVal(c: u8) ?u4 {
    return switch (c) {
        '0'...'9' => @intCast(c - '0'),
        'a'...'f' => @intCast(c - 'a' + 10),
        'A'...'F' => @intCast(c - 'A' + 10),
        else => null,
    };
}

/// decodes %XX and '+'->space; invalid %-sequences fail (C returns -1)
pub fn decodeUrl(a: Allocator, s: []const u8) error{ OutOfMemory, InvalidEncoding }![]u8 {
    var out = try std.ArrayList(u8).initCapacity(a, s.len);
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < s.len) {
        switch (s[i]) {
            '+' => {
                out.appendAssumeCapacity(' ');
                i += 1;
            },
            '%' => {
                if (i + 2 >= s.len) return error.InvalidEncoding;
                const hi = hexVal(s[i + 1]) orelse return error.InvalidEncoding;
                const lo = hexVal(s[i + 2]) orelse return error.InvalidEncoding;
                out.appendAssumeCapacity((@as(u8, hi) << 4) | lo);
                i += 3;
            },
            else => {
                out.appendAssumeCapacity(s[i]);
                i += 1;
            },
        }
    }
    return out.toOwnedSlice(a);
}

/// decode, falling back to an empty string on error (http_urlstr2fiobj)
fn decodeUrlOrEmpty(a: Allocator, s: []const u8) Allocator.Error![]u8 {
    return decodeUrl(a, s) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidEncoding => try a.alloc(u8, 0),
    };
}

// ===========================================================================
// scalar coercion (http_str2fiobj + fio_atol/fio_atof)
// ===========================================================================

/// fio_atol port lives in fio_number.zig; re-exported here for existing callers.
pub const fioAtol = fio_number.atol;

/// full-slice variant: null unless the number consumes the whole slice
/// (the http_str2fiobj `end == s + len` test)
const atolFull = fio_number.atolFull;

/// http_str2fiobj port: coercion on the RAW text, decode only for strings
pub fn strToValue(a: Allocator, s: []const u8, encoded: bool) Allocator.Error!Value {
    if (s.len == 0) return .{ .str = try a.alloc(u8, 0) };
    if (s.len == 4) {
        if (std.ascii.eqlIgnoreCase(s, "true")) return .{ .boolean = true };
        if (std.ascii.eqlIgnoreCase(s, "null")) return .nul;
    }
    if (s.len == 5 and std.ascii.eqlIgnoreCase(s, "false")) return .{ .boolean = false };
    if (atolFull(s)) |n| return .{ .int = @intCast(n) };
    if (std.fmt.parseFloat(f64, s)) |f| {
        return .{ .float = f };
    } else |_| {}
    if (encoded) return .{ .str = try decodeUrlOrEmpty(a, s) };
    return .{ .str = try a.dupe(u8, s) };
}

// ===========================================================================
// nested parameter insertion (http_add2hash2)
// ===========================================================================

const Add2HashError = error{ OutOfMemory, Unsupported };

/// port of http_add2hash2; on .Unsupported the value is freed (callers in C
/// ignore the error, so callers here `catch {}`)
pub fn add2hashValue(a: Allocator, dest_root: *ValueMap, name_in: []const u8, val_in: Value, encoded: bool) Add2HashError!void {
    var val = val_in;
    errdefer val.deinit(a);

    var name = name_in;
    var dest = dest_root;
    var nested_ary: ?*std.ArrayList(Value) = null;

    // we can't start with an empty object name
    while (name.len != 0 and name[0] == '[') name = name[1..];
    if (name.len == 0) return error.Unsupported;

    var nesting: u32 = ~@as(u32, 0);
    rebase: while (true) {
        // test for nesting level limit (limit at 32)
        if (nesting == 0) return error.Unsupported;
        nesting >>= 1;

        const cut1 = std.mem.indexOfScalar(u8, name, '[') orelse {
            // place_in_hash
            var key_raw = name;
            if (key_raw[key_raw.len - 1] == ']') key_raw = key_raw[0 .. key_raw.len - 1];
            const key = if (encoded) try decodeUrlOrEmpty(a, key_raw) else try a.dupe(u8, key_raw);
            defer a.free(key);
            const old = try dest.fetchPut(a, key, val);
            if (old) |o| {
                if (nested_ary) |ary| {
                    // key uniqueness advances the (array-nested) hash
                    _ = try dest.fetchPut(a, key, o);
                    var fresh = ValueMap{};
                    try fresh.put(a, key, val);
                    try ary.append(a, .{ .hash = fresh });
                } else {
                    var old_v = o;
                    if (old_v != .array) {
                        var tmp: std.ArrayList(Value) = .empty;
                        try tmp.append(a, old_v);
                        old_v = .{ .array = tmp };
                    }
                    try old_v.array.append(a, val);
                    _ = try dest.fetchPut(a, key, old_v);
                }
            }
            return;
        };

        // simple case "name=" was handled above; empty name is an error
        if (cut1 == 0) return error.Unsupported;

        if (cut1 + 1 == name.len) {
            // we have "name[=" ... autocorrect
            return placeInArray(a, dest, name[0 .. name.len - 1], val, encoded);
        }

        if (name[cut1 + 1] == ']') {
            // nested array "name[]..."
            if (cut1 + 2 == name.len) {
                // "name[]="
                return placeInArray(a, dest, name[0 .. name.len - 2], val, encoded);
            }
            // nested array format error ("name[][]" or "name[]x")
            if (name[cut1 + 2] != '[' or (cut1 + 3 < name.len and name[cut1 + 3] == ']'))
                return error.Unsupported;

            // we have "name[][key...="
            const key_len = if (cut1 > 0 and name[cut1 - 1] == ']') cut1 - 1 else cut1;
            const key = if (encoded) try decodeUrlOrEmpty(a, name[0..key_len]) else try a.dupe(u8, name[0..key_len]);
            defer a.free(key);

            const slot = dest.getPtr(key);
            if (slot == null or slot.?.* != .array) {
                if (slot) |existing| {
                    // convert existing object to an array - auto correction
                    var tmp: std.ArrayList(Value) = .empty;
                    try tmp.append(a, existing.*);
                    existing.* = .{ .array = tmp };
                } else {
                    _ = try dest.fetchPut(a, key, .{ .array = .empty });
                }
            }
            const ary = &dest.getPtr(key).?.array;

            // last object in the array must be a hash - create if not
            const need_hash = ary.items.len == 0 or ary.items[ary.items.len - 1] != .hash;
            if (need_hash) try ary.append(a, .{ .hash = ValueMap{} });
            nested_ary = ary;
            dest = &ary.items[ary.items.len - 1].hash;

            name = name[cut1 + 3 ..]; // consume "[]["
            continue :rebase;
        } else {
            // we have "name[key]..."
            const key_len = if (cut1 > 0 and name[cut1 - 1] == ']') cut1 - 1 else cut1;
            const key = if (encoded) try decodeUrlOrEmpty(a, name[0..key_len]) else try a.dupe(u8, name[0..key_len]);
            defer a.free(key);

            if (dest.getPtr(key)) |existing| {
                // referencing an existing object that isn't a Hash: error
                if (existing.* != .hash) return error.Unsupported;
            } else {
                _ = try dest.fetchPut(a, key, .{ .hash = ValueMap{} });
            }
            dest = &dest.getPtr(key).?.hash;
            // no rollback is possible once we enter the new nesting level
            nested_ary = null;
            name = name[cut1 + 1 ..]; // consume "["
            continue :rebase;
        }
    }
}

fn placeInArray(a: Allocator, dest: *ValueMap, name_raw: []const u8, val: Value, encoded: bool) Add2HashError!void {
    var name = name_raw;
    if (name.len != 0 and name[name.len - 1] == ']') name = name[0 .. name.len - 1];
    const key = if (encoded) try decodeUrlOrEmpty(a, name) else try a.dupe(u8, name);
    defer a.free(key);

    if (dest.getPtr(key)) |existing| {
        if (existing.* != .array) {
            var tmp: std.ArrayList(Value) = .empty;
            try tmp.append(a, existing.*);
            existing.* = .{ .array = tmp };
        }
    } else {
        _ = try dest.fetchPut(a, key, .{ .array = .empty });
    }
    try dest.getPtr(key).?.array.append(a, val);
}

/// http_add2hash: coerce the value text, then insert with nesting
pub fn add2hash(a: Allocator, dest: *ValueMap, name: []const u8, value: []const u8, encoded: bool) Allocator.Error!void {
    const val = try strToValue(a, value, encoded);
    add2hashValue(a, dest, name, val, encoded) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // C callers ignore add2hash errors; the value was freed
        error.Unsupported => {},
    };
}

// ===========================================================================
// query parsing (http_parse_query)
// ===========================================================================

pub fn parseQuery(a: Allocator, params: *ValueMap, query: []const u8) Allocator.Error!void {
    var q = query;
    while (q.len != 0) {
        const amp = std.mem.indexOfScalar(u8, q, '&') orelse q.len;
        const pair = q[0..amp];
        if (std.mem.indexOfScalar(u8, pair, '=')) |eq| {
            // we only add named elements...
            try add2hash(a, params, pair[0..eq], pair[eq + 1 ..], true);
        }
        var next = amp;
        if (next < q.len) {
            // protecting against some ...less informed... clients
            if (q.len >= next + 5 and std.mem.eql(u8, q[next + 1 ..][0..4], "amp;")) {
                next += 5;
            } else {
                next += 1;
            }
        }
        q = q[next..];
    }
}

// ===========================================================================
// cookie parsing (http_parse_cookies)
// ===========================================================================

fn parseCookieStr(a: Allocator, dest: *ValueMap, s_in: []const u8, encoded: bool) Allocator.Error!void {
    var s = s_in;
    while (s.len != 0) {
        if (s[0] == ' ') {
            s = s[1..];
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse 0;
        const semi = std.mem.indexOfScalarPos(u8, s, eq, ';') orelse s.len;
        if (semi > eq) {
            const name = s[0..eq];
            const value = s[@min(eq + 1, semi)..semi];
            try add2hash(a, dest, name, value, encoded);
        }
        if (semi + 1 >= s.len) break;
        s = s[semi + 1 ..];
    }
}

/// parses a `cookie` request header string into `cookies`
pub fn parseCookies(a: Allocator, cookies: *ValueMap, cookie_header: []const u8, url_encoded: bool) Allocator.Error!void {
    try parseCookieStr(a, cookies, cookie_header, url_encoded);
}

// ===========================================================================
// JSON bodies (fiobj_json2obj -> Value)
// ===========================================================================

fn jsonToValue(a: Allocator, j: std.json.Value) Allocator.Error!Value {
    return switch (j) {
        .null => .nul,
        .bool => |b| .{ .boolean = b },
        .integer => |i| .{ .int = @intCast(i) },
        .float => |f| .{ .float = f },
        .number_string => |s| blk: {
            if (atolFull(s)) |n| break :blk .{ .int = @intCast(n) };
            break :blk .{ .float = std.fmt.parseFloat(f64, s) catch 0 };
        },
        .string => |s| .{ .str = try a.dupe(u8, s) },
        .array => |arr| blk: {
            var out: std.ArrayList(Value) = .empty;
            for (arr.items) |item| {
                try out.append(a, try jsonToValue(a, item));
            }
            break :blk .{ .array = out };
        },
        .object => |obj| blk: {
            var out = ValueMap{};
            var it = obj.iterator();
            while (it.next()) |kv| {
                try out.put(a, kv.key_ptr.*, try jsonToValue(a, kv.value_ptr.*));
            }
            break :blk .{ .hash = out };
        },
    };
}

// ===========================================================================
// multipart (http_mime_parser.h port, windowed over Body)
// ===========================================================================

const window_size = 4096;

const MimeState = struct {
    boundary: []const u8,
    in_obj: bool = false,
    done: bool = false,
    err: bool = false,
    // partial (streamed) object state
    partial_name: ?[]u8 = null,
    partial_offset: u64 = 0,
    partial_length: u64 = 0,
};

fn mimeInit(content_type: []const u8) ?[]const u8 {
    if (content_type.len < 14 or
        !std.ascii.eqlIgnoreCase(content_type[0..14], "multipart/form")) return null;
    var rest = content_type;
    while (std.mem.indexOfScalar(u8, rest, ';')) |semi| {
        rest = rest[semi + 1 ..];
        while (rest.len != 0 and rest[0] == ' ') rest = rest[1..];
        if (rest.len <= 9) return null;
        if (!std.ascii.eqlIgnoreCase(rest[0..9], "boundary=")) continue;
        rest = rest[9..];
        const end = std.mem.indexOfScalar(u8, rest, ';') orelse rest.len;
        return rest[0..end];
    }
    return null;
}

/// finds the next "\n--<boundary>" from `from`; returns the index ONE PAST
/// the '\n' (C's `end` after the memchr/++ loop), or null
fn findBoundaryLine(win: []const u8, from: usize, boundary: []const u8) ?usize {
    var i = from;
    while (std.mem.indexOfScalarPos(u8, win, i, '\n')) |nl| {
        const end = nl + 1;
        if (win.len - end < 4 + boundary.len) return null; // not enough left to test
        if (win[end] == '-' and win[end + 1] == '-' and
            std.mem.eql(u8, win[end + 2 ..][0..boundary.len], boundary))
        {
            return end;
        }
        i = end;
    }
    return null;
}

const MimeDriver = struct {
    a: Allocator,
    params: *ValueMap,
    body: *const Body,
    st: MimeState,

    fn onData(d: *MimeDriver, name: []const u8, filename: ?[]const u8, mime: ?[]const u8, value: []const u8) !void {
        if (filename == null or filename.?.len == 0) {
            try add2hash(d.a, d.params, name, value, false);
            return;
        }
        var namebuf: std.ArrayList(u8) = .empty;
        defer namebuf.deinit(d.a);
        try namebuf.appendSlice(d.a, name);
        try namebuf.appendSlice(d.a, "[data]");
        try add2hash(d.a, d.params, namebuf.items, value, false);
        namebuf.shrinkRetainingCapacity(name.len);
        try namebuf.appendSlice(d.a, "[name]");
        try add2hash(d.a, d.params, namebuf.items, filename.?, false);
        if (mime != null and mime.?.len != 0) {
            namebuf.shrinkRetainingCapacity(name.len);
            try namebuf.appendSlice(d.a, "[type]");
            try add2hash(d.a, d.params, namebuf.items, mime.?, false);
        }
    }

    fn onPartialStart(d: *MimeDriver, name: []const u8, filename: ?[]const u8, mime: ?[]const u8) !void {
        d.st.partial_length = 0;
        d.st.partial_offset = 0;
        var namebuf: std.ArrayList(u8) = .empty;
        errdefer namebuf.deinit(d.a);
        try namebuf.appendSlice(d.a, name);
        if (filename != null) {
            var tmp: std.ArrayList(u8) = .empty;
            defer tmp.deinit(d.a);
            try tmp.appendSlice(d.a, name);
            try tmp.appendSlice(d.a, "[type]");
            try add2hash(d.a, d.params, tmp.items, if (mime) |m| m else "", false);
            tmp.shrinkRetainingCapacity(name.len);
            try tmp.appendSlice(d.a, "[name]");
            try add2hash(d.a, d.params, tmp.items, filename.?, false);
            try namebuf.appendSlice(d.a, "[data]");
        }
        d.st.partial_name = try namebuf.toOwnedSlice(d.a);
    }

    /// value is a range in the BODY (absolute offset), accumulated
    fn onPartialData(d: *MimeDriver, abs_offset: u64, len: u64) void {
        if (d.st.partial_offset == 0) d.st.partial_offset = abs_offset;
        d.st.partial_length += len;
    }

    fn onPartialEnd(d: *MimeDriver) !void {
        const name = d.st.partial_name orelse return;
        defer {
            d.a.free(name);
            d.st.partial_name = null;
            d.st.partial_offset = 0;
        }
        if (d.st.partial_length == 0) return;
        const buf = try d.a.alloc(u8, @intCast(d.st.partial_length));
        var off: u64 = 0;
        while (off < d.st.partial_length) {
            const n = d.body.pread(buf[@intCast(off)..], d.st.partial_offset + off) catch return;
            if (n == 0) break;
            off += n;
        }
        const val = Value{ .str = buf[0..@intCast(off)] };
        add2hashValue(d.a, d.params, name, val, false) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Unsupported => {},
        };
    }

    /// one window pass; `base` is the window's absolute offset in the body.
    /// Returns bytes consumed (http_mime_parse port).
    fn parseWindow(d: *MimeDriver, win: []const u8, base: u64) !usize {
        const st = &d.st;
        const boundary = st.boundary;
        var first_run = true;
        var pos: usize = 0;
        if (win.len == 0) return 0;

        if (st.in_obj) {
            // we're in an object longer than the buffer
            const start = pos;
            if (findBoundaryLine(win, pos, boundary)) |end| {
                // complete: data ends before the boundary's newline
                var dlen = (end - start) - 1;
                if (dlen > 0 and win[start + dlen - 1] == '\r') dlen -= 1;
                if (dlen > 0) d.onPartialData(base + start, dlen);
                try d.onPartialEnd();
                pos = end;
                st.in_obj = false;
                first_run = false;
            } else {
                // boundary not in window: consume what we safely can
                // (keep enough tail to re-test a split boundary)
                const keep = @min(win.len, 4 + boundary.len + 2);
                const end = win.len - keep;
                if (end > start) {
                    d.onPartialData(base + start, end - start);
                    return end;
                }
                return 0;
            }
        } else {
            if (win.len < 4 + boundary.len or win[0] != '-' or win[1] != '-' or
                !std.mem.eql(u8, win[2..][0..boundary.len], boundary))
            {
                st.err = true;
                return pos;
            }
        }

        // We're at a boundary (pos points at "--boundary")
        while (pos < win.len) {
            // test for ending "--boundary--"
            if (win.len - pos >= 4 + boundary.len and
                win[pos + 2 + boundary.len] == '-' and win[pos + 3 + boundary.len] == '-')
            {
                pos = @min(pos + 5 + boundary.len, win.len);
                if (pos < win.len and win[pos] == '\n') pos += 1;
                st.done = true;
                return pos;
            }
            var start = pos + 3 + boundary.len;
            if (start < win.len and win[start] == '\n') start += 1;

            var name: ?[]const u8 = null;
            var filename: ?[]const u8 = null;
            var mime: ?[]const u8 = null;
            var header_count: usize = 0;

            // consume part headers until blank line
            while (start + 4 < win.len and win[start] != '\n' and win[start + 1] != '\n') {
                const nl = std.mem.indexOfScalarPos(u8, win, start, '\n') orelse {
                    if (first_run) {
                        st.err = true;
                        return pos;
                    }
                    return pos;
                };
                const line = trimCr(win[start..nl]);
                if (line.len > 29 and std.ascii.eqlIgnoreCase(line[0..20], "content-disposition:")) {
                    var rest = line[20..];
                    while (std.mem.indexOfScalar(u8, rest, ';')) |semi| {
                        rest = rest[semi + 1 ..];
                        var item = std.mem.trimStart(u8, rest, " ");
                        if (item.len > 5 and std.ascii.eqlIgnoreCase(item[0..5], "name=")) {
                            var v = item[5..];
                            const end2 = std.mem.indexOfScalar(u8, v, ';') orelse v.len;
                            v = v[0..end2];
                            name = trimQuotes(v);
                            rest = item[@min(5 + end2, item.len)..];
                        } else if (item.len > 8 and std.ascii.eqlIgnoreCase(item[0..8], "filename")) {
                            var v = item[8..];
                            var encoded = false;
                            if (v.len != 0 and v[0] == '*') {
                                encoded = true;
                                v = v[1..];
                            }
                            if (v.len == 0 or v[0] != '=') {
                                st.err = true;
                                return pos;
                            }
                            v = v[1..];
                            v = std.mem.trimStart(u8, v, " ");
                            const end2 = std.mem.indexOfScalar(u8, v, ';') orelse v.len;
                            const fval = trimQuotes(v[0..end2]);
                            // prefer the URL-encoded variant (decoded here)
                            if (filename == null or encoded) {
                                filename = if (encoded)
                                    decodeUrlOrEmpty(d.a, fval) catch fval
                                else
                                    fval;
                            }
                            rest = v[end2..];
                        } else {
                            rest = item;
                        }
                    }
                } else if (line.len > 14 and std.ascii.eqlIgnoreCase(line[0..13], "content-type:")) {
                    var v = std.mem.trimStart(u8, line[13..], " ");
                    const end2 = std.mem.indexOfScalar(u8, v, ';') orelse v.len;
                    mime = v[0..end2];
                }
                start = nl + 1;
                header_count += 1;
                if (header_count > 5) {
                    st.err = true;
                    return pos;
                }
            }
            if (name == null) {
                if (start + 4 >= win.len) return pos; // need more data
                st.err = true;
                return pos;
            }

            // advance past the blank line to the value
            start += 1;
            if (start < win.len and win[start] == '\n') start += 1;
            const value_start = start;

            if (findBoundaryLine(win, value_start, boundary)) |end| {
                var vlen = (end - value_start) - 1;
                if (vlen > 0 and win[value_start + vlen - 1] == '\r') vlen -= 1;
                pos = end;
                try d.onData(name.?, filename, mime, win[value_start..][0..vlen]);
                first_run = false;
            } else {
                if (first_run) {
                    try d.onPartialStart(name.?, filename, mime);
                    st.in_obj = true;
                    // re-enter the in_obj path within this window
                    const consumed_here = try d.parseWindowPartialTail(win, base, value_start);
                    return consumed_here;
                }
                return pos;
            }
        }
        return pos;
    }

    /// in_obj continuation for the same window starting at `from`
    fn parseWindowPartialTail(d: *MimeDriver, win: []const u8, base: u64, from: usize) !usize {
        const boundary = d.st.boundary;
        if (findBoundaryLine(win, from, boundary)) |end| {
            var dlen = (end - from) - 1;
            if (dlen > 0 and win[from + dlen - 1] == '\r') dlen -= 1;
            if (dlen > 0) d.onPartialData(base + from, dlen);
            try d.onPartialEnd();
            d.st.in_obj = false;
            return end;
        }
        const keep = @min(win.len - from, 4 + boundary.len + 2);
        const end = win.len - keep;
        if (end > from) {
            d.onPartialData(base + from, end - from);
            return end;
        }
        return from;
    }
};

fn trimCr(s: []const u8) []const u8 {
    if (s.len > 0 and s[s.len - 1] == '\r') return s[0 .. s.len - 1];
    return s;
}

fn trimQuotes(s_in: []const u8) []const u8 {
    var s = s_in;
    s = trimCr(s);
    if (s.len > 0 and s[0] == '"') s = s[1..];
    if (s.len > 0 and s[s.len - 1] == '"') s = s[0 .. s.len - 1];
    return s;
}

// ===========================================================================
// http_parse_body
// ===========================================================================

pub const ParseBodyError = error{ OutOfMemory, ParseBody };

/// Parses the request body into `params` (http_parse_body port).
/// `params_existed` mirrors `h->params != NULL` for the JSON guard.
pub fn parseBody(
    a: Allocator,
    params: *ValueMap,
    params_existed: bool,
    body_bytes: []const u8,
    content_type: ?[]const u8,
) ParseBodyError!void {
    var body = Body{ .data = body_bytes };
    if (body.len() == 0) return error.ParseBody;
    const ct = content_type orelse return error.ParseBody;
    if (ct.len < 16) return error.ParseBody;

    if (ct.len >= 33 and std.ascii.eqlIgnoreCase(ct[0..33], "application/x-www-form-urlencoded")) {
        const data = (body.materialize(a) catch return error.ParseBody) orelse return error.ParseBody;
        try parseQuery(a, params, data);
        return;
    }
    if (std.ascii.eqlIgnoreCase(ct[0..16], "application/json")) {
        if (params_existed) return error.ParseBody;
        const data = (body.materialize(a) catch return error.ParseBody) orelse return error.ParseBody;
        const parsed = std.json.parseFromSlice(std.json.Value, a, data, .{}) catch return error.ParseBody;
        defer parsed.deinit();
        var root = try jsonToValue(a, parsed.value);
        if (root == .hash) {
            // transplant the root object's entries into params
            var it = root.hash.map.iterator();
            while (it.next()) |kv| {
                try params.put(a, kv.key_ptr.*, kv.value_ptr.*);
                a.free(kv.key_ptr.*);
            }
            root.hash.map.deinit(a);
            return;
        }
        try params.put(a, "JSON", root);
        return;
    }

    // multipart
    const boundary = mimeInit(ct) orelse return error.ParseBody;
    var driver = MimeDriver{
        .a = a,
        .params = params,
        .body = &body,
        .st = .{ .boundary = boundary },
    };
    defer if (driver.st.partial_name) |n| a.free(n);

    var window: [window_size]u8 = undefined;
    var pos: u64 = 0;
    while (!driver.st.done and !driver.st.err) {
        const n = body.pread(&window, pos) catch break;
        if (n == 0) break;
        const consumed = try driver.parseWindow(window[0..n], pos);
        if (consumed == 0 and n == window.len) break; // no progress on a full window
        if (consumed == 0 and n < window.len) break; // EOF without progress
        pos += consumed;
    }
    // C parity: multipart parse errors after init still return success,
    // keeping whatever params were collected
}

// ===========================================================================
// Value -> HttpParam conversion (fiobj2HttpParam + parseBinfilesFrom port)
// ===========================================================================

/// borrow a value's string form (arena-backed) — used for binfile fields,
/// which in facil.io point into request-scoped memory (not copied out).
fn valueBorrowStr(v: Value) ?[]const u8 {
    return switch (v) {
        .str => |s| s,
        else => null,
    };
}

/// port of parseBinfilesFrom: a hash with "data"/"name"/"type" keys is a file
/// upload. `a` is only used for the Array_Binfile container; the file slices
/// are borrowed from the (arena-backed) value tree, matching facil.io.
fn binfileFromHash(a: Allocator, h: ValueMap) !HttpParam {
    const data = h.get("data");
    const name = h.get("name");
    if (data == null or name == null) {
        return .{ .Hash_Binfile = .{} };
    }
    const filename = valueBorrowStr(name.?);

    var mimetype: []const u8 = "application/octet-stream";
    if (h.get("type")) |t| {
        if (valueBorrowStr(t)) |mt| mimetype = mt;
    }

    switch (data.?) {
        .str => |s| {
            return .{ .Hash_Binfile = .{
                .filename = filename,
                .mimetype = mimetype,
                .data = s,
            } };
        },
        .array => |data_ary| {
            const name_ary = switch (name.?) {
                .array => |arr| arr,
                else => return error.Unsupported,
            };
            const type_ary: ?std.ArrayList(Value) = switch (h.get("type") orelse Value.nul) {
                .array => |arr| arr,
                else => null,
            };
            const len = data_ary.items.len;
            if (name_ary.items.len != len) return error.Unsupported;
            if (type_ary) |ta| {
                if (ta.items.len != len) return error.Unsupported;
            }
            var ret = std.ArrayList(HttpParamBinaryFile).empty;
            errdefer ret.deinit(a);
            var i: usize = 0;
            while (i < len) : (i += 1) {
                try ret.append(a, .{
                    .data = valueBorrowStr(data_ary.items[i]),
                    .filename = valueBorrowStr(name_ary.items[i]),
                    .mimetype = if (type_ary) |ta| valueBorrowStr(ta.items[i]) else null,
                });
            }
            return .{ .Array_Binfile = ret };
        },
        else => return error.Unsupported,
    }
}

/// port of fiobj2HttpParam. `a` is used for String copies and Array_Binfile
/// containers only.
pub fn valueToHttpParam(a: Allocator, v: Value) !?HttpParam {
    return switch (v) {
        .nul => null,
        .boolean => |b| .{ .Bool = b },
        .int => |i| .{ .Int = i },
        .float => |f| .{ .Float = f },
        .str => |s| .{ .String = try a.dupe(u8, s) },
        .array => .{ .Unsupported = null },
        .hash => |h| try binfileFromHash(a, h),
    };
}

// ===========================================================================
// Per-request parse context
// ===========================================================================

/// Request-scoped parameter/cookie storage. Replaces facil.io's `h->params`
/// and `h->cookies` FIOBJ hashes. All parsed data lives in `arena`, which the
/// listener callback resets after the handler returns; getters copy owned
/// results out with the caller's allocator (matching the old FIOBJ getters).
pub const ParsedState = struct {
    arena: std.heap.ArenaAllocator,
    params: ValueMap = .{},
    cookies: ValueMap = .{},
    /// mirrors facil.io's `h->params != NULL` for the JSON body guard
    any_params: bool = false,

    pub fn init(gpa: Allocator) ParsedState {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *ParsedState) void {
        self.arena.deinit();
    }

    fn a(self: *ParsedState) Allocator {
        return self.arena.allocator();
    }

    /// http_parse_query
    pub fn parseQueryStr(self: *ParsedState, query: []const u8) void {
        parseQuery(self.a(), &self.params, query) catch {};
        self.any_params = self.params.count() != 0;
    }

    /// http_parse_cookies (cookie request header)
    pub fn parseCookieHeader(self: *ParsedState, cookie_header: []const u8, url_encoded: bool) void {
        parseCookies(self.a(), &self.cookies, cookie_header, url_encoded) catch {};
    }

    /// http_parse_body
    pub fn parseBodyBytes(self: *ParsedState, body: []const u8, content_type: ?[]const u8) ParseBodyError!void {
        defer self.any_params = self.params.count() != 0;
        try parseBody(self.a(), &self.params, self.any_params, body, content_type);
    }

    // ---- getters (copy out with caller allocator) ------------------------

    fn mapGetStr(map: *const ValueMap, out: Allocator, name: []const u8) !?[]const u8 {
        const v = map.get(name) orelse return null;
        return try v.toOwnedString(out);
    }

    fn mapToStrList(map: *const ValueMap, out: Allocator) !HttpParamStrKVList {
        var list = try std.ArrayList(HttpParamStrKV).initCapacity(out, map.count());
        errdefer {
            for (list.items) |item| {
                out.free(item.key);
                out.free(item.value);
            }
            list.deinit(out);
        }
        var it = map.map.iterator();
        while (it.next()) |kv| {
            list.appendAssumeCapacity(.{
                .key = try out.dupe(u8, kv.key_ptr.*),
                .value = try kv.value_ptr.toOwnedString(out),
            });
        }
        return .{ .items = try list.toOwnedSlice(out), .allocator = out };
    }

    fn mapToList(map: *const ValueMap, out: Allocator) !HttpParamKVList {
        var list = try std.ArrayList(HttpParamKV).initCapacity(out, map.count());
        errdefer {
            for (list.items) |*item| {
                out.free(item.key);
                if (item.value) |*v| v.free(out);
            }
            list.deinit(out);
        }
        var it = map.map.iterator();
        while (it.next()) |kv| {
            list.appendAssumeCapacity(.{
                .key = try out.dupe(u8, kv.key_ptr.*),
                .value = try valueToHttpParam(out, kv.value_ptr.*),
            });
        }
        return .{ .items = try list.toOwnedSlice(out), .allocator = out };
    }

    pub fn paramCount(self: *const ParsedState) isize {
        return @intCast(self.params.count());
    }

    pub fn cookieCount(self: *const ParsedState) isize {
        return @intCast(self.cookies.count());
    }

    pub fn getParamStr(self: *const ParsedState, out: Allocator, name: []const u8) !?[]const u8 {
        return mapGetStr(&self.params, out, name);
    }

    pub fn getCookieStr(self: *const ParsedState, out: Allocator, name: []const u8) !?[]const u8 {
        return mapGetStr(&self.cookies, out, name);
    }

    pub fn paramsToStrList(self: *const ParsedState, out: Allocator) !HttpParamStrKVList {
        return mapToStrList(&self.params, out);
    }

    pub fn paramsToList(self: *const ParsedState, out: Allocator) !HttpParamKVList {
        return mapToList(&self.params, out);
    }

    pub fn cookiesToStrList(self: *const ParsedState, out: Allocator) !HttpParamStrKVList {
        return mapToStrList(&self.cookies, out);
    }

    pub fn cookiesToList(self: *const ParsedState, out: Allocator) !HttpParamKVList {
        return mapToList(&self.cookies, out);
    }
};

// ===========================================================================
// tests (pure — no facil.io / no server needed)
// ===========================================================================

const testing = std.testing;

test "decodeUrl percent and plus" {
    const a = testing.allocator;
    const s = try decodeUrl(a, "hello+world%21%20%2F");
    defer a.free(s);
    try testing.expectEqualStrings("hello world! /", s);
    try testing.expectError(error.InvalidEncoding, decodeUrl(a, "bad%2"));
}

test "strToValue coercion" {
    const a = testing.allocator;
    {
        var v = try strToValue(a, "42", true);
        defer v.deinit(a);
        try testing.expectEqual(@as(isize, 42), v.int);
    }
    {
        var v = try strToValue(a, "0x1f", true);
        defer v.deinit(a);
        try testing.expectEqual(@as(isize, 31), v.int);
    }
    {
        var v = try strToValue(a, "TRUE", true);
        defer v.deinit(a);
        try testing.expect(v.boolean);
    }
    {
        var v = try strToValue(a, "3.14", true);
        defer v.deinit(a);
        try testing.expectEqual(@as(f64, 3.14), v.float);
    }
    {
        // in production `.str` is arena-owned (Value.deinit intentionally does
        // not free it); free explicitly here to keep the test leak-clean.
        const v = try strToValue(a, "hello+world", true);
        defer a.free(v.str);
        try testing.expectEqualStrings("hello world", v.str);
    }
}

test "query flat: order + coercion + typed" {
    var st = ParsedState.init(testing.allocator);
    defer st.deinit();
    st.parseQueryStr("one=1&two=2&string=hello+world&float=6.28&bool=true");
    try testing.expectEqual(@as(isize, 5), st.paramCount());

    var slist = try st.paramsToStrList(testing.allocator);
    defer slist.deinit();
    try testing.expectEqualStrings("one", slist.items[0].key);
    try testing.expectEqualStrings("1", slist.items[0].value);
    try testing.expectEqualStrings("string", slist.items[2].key);
    try testing.expectEqualStrings("hello world", slist.items[2].value);
    try testing.expectEqualStrings("bool", slist.items[4].key);
    try testing.expectEqualStrings("true", slist.items[4].value);

    var tlist = try st.paramsToList(testing.allocator);
    defer tlist.deinit();
    try testing.expectEqual(@as(isize, 1), tlist.items[0].value.?.Int);
    try testing.expectEqualStrings("hello world", tlist.items[2].value.?.String);
    try testing.expectEqual(@as(f64, 6.28), tlist.items[3].value.?.Float);
    try testing.expect(tlist.items[4].value.?.Bool);

    const one = try st.getParamStr(testing.allocator, "one");
    defer if (one) |o| testing.allocator.free(o);
    try testing.expectEqualStrings("1", one.?);
    try testing.expect((try st.getParamStr(testing.allocator, "nope")) == null);
}

test "query repeated key becomes array" {
    var st = ParsedState.init(testing.allocator);
    defer st.deinit();
    st.parseQueryStr("a=hi&a=ho");
    try testing.expectEqual(@as(isize, 1), st.paramCount());
    const v = st.params.get("a").?;
    try testing.expectEqual(@as(usize, 2), v.array.items.len);
}

test "cookies parse" {
    var st = ParsedState.init(testing.allocator);
    defer st.deinit();
    st.parseCookieHeader("session=abc; theme=dark", false);
    try testing.expectEqual(@as(isize, 2), st.cookieCount());
    const s = try st.getCookieStr(testing.allocator, "theme");
    defer if (s) |x| testing.allocator.free(x);
    try testing.expectEqualStrings("dark", s.?);
}

test "body urlencoded" {
    var st = ParsedState.init(testing.allocator);
    defer st.deinit();
    try st.parseBodyBytes("x=1&y=hello+there", "application/x-www-form-urlencoded");
    try testing.expectEqual(@as(isize, 2), st.paramCount());
    const y = try st.getParamStr(testing.allocator, "y");
    defer if (y) |v| testing.allocator.free(v);
    try testing.expectEqualStrings("hello there", y.?);
}

test "body json object root" {
    var st = ParsedState.init(testing.allocator);
    defer st.deinit();
    try st.parseBodyBytes("{\"name\":\"zap\",\"n\":7}", "application/json");
    try testing.expectEqual(@as(isize, 2), st.paramCount());
    const name = try st.getParamStr(testing.allocator, "name");
    defer if (name) |v| testing.allocator.free(v);
    try testing.expectEqualStrings("zap", name.?);
    var tl = try st.paramsToList(testing.allocator);
    defer tl.deinit();
    // n=7 is an integer
    const n = st.params.get("n").?;
    try testing.expectEqual(@as(isize, 7), n.int);
}

test "body multipart file upload" {
    var st = ParsedState.init(testing.allocator);
    defer st.deinit();
    const body =
        "--ABC\r\n" ++
        "Content-Disposition: form-data; name=\"field\"\r\n" ++
        "\r\n" ++
        "value\r\n" ++
        "--ABC\r\n" ++
        "Content-Disposition: form-data; name=\"file\"; filename=\"a.txt\"\r\n" ++
        "Content-Type: text/plain\r\n" ++
        "\r\n" ++
        "hello file\r\n" ++
        "--ABC--\r\n";
    try st.parseBodyBytes(body, "multipart/form-data; boundary=ABC");

    const field = try st.getParamStr(testing.allocator, "field");
    defer if (field) |v| testing.allocator.free(v);
    try testing.expectEqualStrings("value", field.?);

    var tl = try st.paramsToList(testing.allocator);
    defer tl.deinit();
    var found = false;
    for (tl.items) |kv| {
        if (std.mem.eql(u8, kv.key, "file")) {
            found = true;
            const bf = kv.value.?.Hash_Binfile;
            try testing.expectEqualStrings("a.txt", bf.filename.?);
            try testing.expectEqualStrings("text/plain", bf.mimetype.?);
            try testing.expectEqualStrings("hello file", bf.data.?);
        }
    }
    try testing.expect(found);
}
