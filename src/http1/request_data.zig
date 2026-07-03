//! Request/response data model for the native backend — replaces the FIOBJ
//! hashes inside facil.io's `http_s` (headers/cookies/params/out_headers).
//!
//! Memory contract: everything is allocated from a per-connection arena that
//! is reset after the handler returns and the response is flushed (facil.io
//! equivalently frees the request FIOBJs in `h1_reset`). Incoming header
//! names/values are slices into the connection read buffer (no per-header
//! allocation — the parser lowercases names in place); outgoing headers own
//! arena copies (http_set_header2 copies at call time).
const std = @import("std");
const Allocator = std.mem.Allocator;
const os = @import("../core/os.zig");

// ---------------------------------------------------------------------------
// incoming headers: insertion-ordered, multi-value
// ---------------------------------------------------------------------------

/// Repeated request headers collect into a list, mirroring facil.io's
/// `set_header_add` (repeated names become FIOBJ arrays). Lookups are exact
/// byte matches — the parser has already lowercased names in place.
pub const HeaderMap = struct {
    entries: std.ArrayList(Entry) = .empty,

    pub const Entry = struct {
        name: []const u8,
        value: union(enum) {
            single: []const u8,
            list: std.ArrayList([]const u8),
        },

        /// first value (for single-valued headers this is the value)
        pub fn first(e: *const Entry) []const u8 {
            return switch (e.value) {
                .single => |s| s,
                .list => |l| l.items[0],
            };
        }
    };

    pub fn add(m: *HeaderMap, a: Allocator, name: []const u8, value: []const u8) !void {
        if (m.getEntry(name)) |e| {
            switch (e.value) {
                .single => |old| {
                    var list: std.ArrayList([]const u8) = .empty;
                    try list.ensureTotalCapacity(a, 2);
                    list.appendAssumeCapacity(old);
                    list.appendAssumeCapacity(value);
                    e.value = .{ .list = list };
                },
                .list => |*l| try l.append(a, value),
            }
            return;
        }
        try m.entries.append(a, .{ .name = name, .value = .{ .single = value } });
    }

    pub fn getEntry(m: *HeaderMap, name: []const u8) ?*Entry {
        for (m.entries.items) |*e| {
            if (std.mem.eql(u8, e.name, name)) return e;
        }
        return null;
    }

    /// single value or null; repeated headers return the FIRST value.
    /// (facilio quirk difference: fio stringifies the whole array into
    /// "unknown_type"-ish output via fio2str — the native backend returns
    /// the first value, which is strictly more useful; the wire suites
    /// don't pin the fio behavior)
    pub fn get(m: *HeaderMap, name: []const u8) ?[]const u8 {
        const e = m.getEntry(name) orelse return null;
        return e.first();
    }

    pub fn count(m: *const HeaderMap) usize {
        return m.entries.items.len;
    }

    pub fn deinit(m: *HeaderMap, a: Allocator) void {
        for (m.entries.items) |*e| {
            switch (e.value) {
                .single => {},
                .list => |*l| l.deinit(a),
            }
        }
        m.entries.deinit(a);
    }
};

// ---------------------------------------------------------------------------
// params / cookies: FIOBJ-equivalent dynamic value tree
// ---------------------------------------------------------------------------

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

// ---------------------------------------------------------------------------
// outgoing headers
// ---------------------------------------------------------------------------

/// Outgoing response headers with facil.io semantics:
/// - `add` collects repeated names into multiple values (one wire line per
///   value — how multiple Set-Cookie headers work)
/// - lookups are EXACT-case byte matches (fiobj hash equality): a user
///   header "Connection" does NOT satisfy an internal "connection" lookup,
///   matching the C behavior
/// - names and values are copied (http_set_header2 copies at call time)
pub const OutHeaders = struct {
    entries: std.ArrayList(Entry) = .empty,

    pub const Entry = struct {
        name: []const u8,
        values: std.ArrayList([]const u8) = .empty,
    };

    pub fn add(h: *OutHeaders, a: Allocator, name: []const u8, value: []const u8) !void {
        const v = try a.dupe(u8, value);
        if (h.getEntry(name)) |e| {
            try e.values.append(a, v);
            return;
        }
        var e: Entry = .{ .name = try a.dupe(u8, name) };
        try e.values.append(a, v);
        try h.entries.append(a, e);
    }

    /// sets only if the name is not present (set_header_if_missing)
    pub fn setIfMissing(h: *OutHeaders, a: Allocator, name: []const u8, value: []const u8) !void {
        if (h.getEntry(name) != null) return;
        try h.add(a, name, value);
    }

    /// replaces all existing values (fiobj_hash_set)
    pub fn replace(h: *OutHeaders, a: Allocator, name: []const u8, value: []const u8) !void {
        if (h.getEntry(name)) |e| {
            for (e.values.items) |v| a.free(v);
            e.values.clearRetainingCapacity();
            try e.values.append(a, try a.dupe(u8, value));
            return;
        }
        try h.add(a, name, value);
    }

    pub fn getEntry(h: *OutHeaders, name: []const u8) ?*Entry {
        for (h.entries.items) |*e| {
            if (std.mem.eql(u8, e.name, name)) return e;
        }
        return null;
    }

    pub fn get(h: *OutHeaders, name: []const u8) ?[]const u8 {
        const e = h.getEntry(name) orelse return null;
        return e.values.items[0];
    }

    pub fn count(h: *const OutHeaders) usize {
        return h.entries.items.len;
    }

    pub fn deinit(h: *OutHeaders, a: Allocator) void {
        for (h.entries.items) |*e| {
            for (e.values.items) |v| a.free(v);
            e.values.deinit(a);
            a.free(e.name);
        }
        h.entries.deinit(a);
    }
};

// ---------------------------------------------------------------------------
// body storage
// ---------------------------------------------------------------------------

/// Request body: small bodies with a known Content-Length live in the arena
/// (facil.io: `fiobj_data_newstr` when 0 < CL <= 8192); larger or chunked
/// bodies spill to an unlinked temp file (`fiobj_data_newtmpfile`). The
/// spill decision is the protocol layer's (http1.c on_body_chunk parity).
pub const Body = struct {
    storage: Storage = .none,
    /// lazily materialized full body (for `r.body` slice semantics)
    materialized: ?[]const u8 = null,

    pub const spill_threshold = 8192; // HTTP_MAX_HEADER_LENGTH

    const Storage = union(enum) {
        none,
        ram: std.ArrayList(u8),
        file: struct {
            fd: os.fd_t,
            len: u64,
        },
    };

    pub fn initRam() Body {
        return .{ .storage = .{ .ram = .empty } };
    }

    pub fn initTmpFile() !Body {
        return .{ .storage = .{ .file = .{ .fd = try createUnlinkedTmp(), .len = 0 } } };
    }

    pub fn append(b: *Body, a: Allocator, chunk: []const u8) !void {
        switch (b.storage) {
            .none => {
                b.storage = .{ .ram = .empty };
                try b.storage.ram.appendSlice(a, chunk);
            },
            .ram => |*r| try r.appendSlice(a, chunk),
            .file => |*f| {
                var off: u64 = f.len;
                var rest = chunk;
                while (rest.len > 0) {
                    const n = try os.pwrite(f.fd, rest, off);
                    off += n;
                    rest = rest[n..];
                }
                f.len += chunk.len;
            },
        }
    }

    pub fn len(b: *const Body) u64 {
        return switch (b.storage) {
            .none => 0,
            .ram => |r| r.items.len,
            .file => |f| f.len,
        };
    }

    /// Full body as one slice; file-backed bodies are read into `a` once
    /// and cached (fio2str on a fiobj_data materializes the same way).
    pub fn materialize(b: *Body, a: Allocator) !?[]const u8 {
        switch (b.storage) {
            .none => return null,
            .ram => |r| return r.items,
            .file => |f| {
                if (b.materialized) |m| return m;
                const buf = try a.alloc(u8, f.len);
                errdefer a.free(buf);
                var off: u64 = 0;
                while (off < f.len) {
                    const n = try os.pread(f.fd, buf[@intCast(off)..], off);
                    if (n == 0) return error.UnexpectedEof;
                    off += n;
                }
                b.materialized = buf;
                return buf;
            },
        }
    }

    /// read a range without materializing (multipart windowing)
    pub fn pread(b: *const Body, buf: []u8, offset: u64) !usize {
        switch (b.storage) {
            .none => return 0,
            .ram => |r| {
                if (offset >= r.items.len) return 0;
                const n = @min(buf.len, r.items.len - @as(usize, @intCast(offset)));
                @memcpy(buf[0..n], r.items[@intCast(offset)..][0..n]);
                return n;
            },
            .file => |f| return os.pread(f.fd, buf, offset),
        }
    }

    pub fn deinit(b: *Body, a: Allocator) void {
        switch (b.storage) {
            .none => {},
            .ram => |*r| r.deinit(a),
            .file => |f| os.close(f.fd),
        }
        if (b.materialized) |m| a.free(m);
        b.* = .{};
    }
};

/// unlinked temp file (fiobj_data_newtmpfile parity); portable
/// create+unlink — the fd is the only reference
var tmp_counter = std.atomic.Value(u64).init(0);

fn createUnlinkedTmp() !os.fd_t {
    const tmpdir = "/tmp";
    var prng = std.Random.DefaultPrng.init(tmp_counter.fetchAdd(1, .monotonic) ^ @intFromPtr(&tmp_counter) ^ @returnAddress());
    const rnd = prng.random();
    var attempt: usize = 0;
    while (attempt < 32) : (attempt += 1) {
        var namebuf: [64]u8 = undefined;
        const name = std.mem.printSentinel(&namebuf, "{s}/zap_body_{x}", .{ tmpdir, rnd.int(u64) }, 0) catch unreachable;
        const fd = os.open(name.ptr, .{ .write = true, .create = true, .exclusive = true }, 0o600) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        os.unlink(name.ptr) catch {};
        return fd;
    }
    return error.TmpFileFailed;
}

// ---------------------------------------------------------------------------
// the per-request record
// ---------------------------------------------------------------------------

/// Native replacement for facil.io's `http_s`. One instance per connection,
/// reused across keep-alive requests (arena reset between requests).
pub const RequestData = struct {
    /// request-line slices into the connection read buffer
    method: []const u8 = "",
    path: []const u8 = "",
    /// raw, undecoded query (matches `r.query` semantics)
    query: ?[]const u8 = null,
    /// full version slice ("HTTP/1.1"); empty for HTTP/0.9-ish input
    version: []const u8 = "",

    headers: HeaderMap = .{},
    body: Body = .{},

    /// built by parseQuery/parseBody/parseCookies
    params: ?ValueMap = null,
    cookies: ?ValueMap = null,

    status: usize = 200,
    out_headers: OutHeaders = .{},
    /// a terminal send (sendBody/sendFile/finish) already ran
    responded: bool = false,

    pub fn isHttp11(r: *const RequestData) bool {
        return r.version.len >= 8 and r.version[5] == '1' and
            r.version[6] == '.' and r.version[7] == '1';
    }

    /// frees non-arena resources and resets for the next request on the
    /// connection; arena memory is reclaimed by the caller's arena reset
    pub fn reset(r: *RequestData, a: Allocator) void {
        r.headers.deinit(a);
        r.body.deinit(a);
        if (r.params) |*p| p.deinit(a);
        if (r.cookies) |*c| c.deinit(a);
        r.out_headers.deinit(a);
        r.* = .{};
    }
};
