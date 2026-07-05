//! Pure-Zig FIOBJ number & float objects plus numeric conversion helpers —
//! a self-contained native replacement for facil.io's `fiobj_numbers.c`
//! (`fiobj_num_new`, `fiobj_float_new`, `fio_atol`, `fio_ltoa`, ...).
//!
//! `FIOBJ` is a tagged, pointer-sized handle: small integers are encoded inline
//! (no allocation, bit 0 set) exactly as facil.io does, while large integers and
//! floats are heap objects with a `{type, ref}` header. The tag math and object
//! model mirror `fiobject.h`/`fiobj_numbers.c` faithfully so results match the C
//! implementation, but this module is standalone — it neither links to nor is
//! ABI-compatible with facil.io's C `fiobject.c` runtime. It uses an explicit Zig
//! allocator and its own reference counting.
//!
//! The numeric helpers (`atol`/`atof`/`ltoa`/`ftoa`) are plain functions and the
//! reusable core; `src/params.zig` uses `atolFull` for scalar coercion.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// Tagged, pointer-sized object handle (facil.io's `FIOBJ`). Only valid on
/// 64-bit targets, matching facil.io's supported platforms.
pub const FIOBJ = usize;

comptime {
    if (@bitSizeOf(usize) != 64) @compileError("fio_number assumes a 64-bit target");
}

// ===========================================================================
// tag constants (fiobject.h:227-243, 64-bit path)
// ===========================================================================

const NUMBER_FLAG: usize = 1; // bit 0 set => inline tagged integer
const PRIMITIVE_FLAG: usize = 6;
const TYPE_MASK: usize = ~@as(usize, 7);
const SIGN_MASK: usize = (~@as(usize, 0)) >> 1; // all bits but the top one
const SIGN_BIT: usize = ~SIGN_MASK; // the top bit
const SIGN_EXCLUDE_BIT: usize = SIGN_BIT >> 1;
const SIGN_TWO_BITS: usize = SIGN_BIT | SIGN_EXCLUDE_BIT;

/// A temporary object's reference count is saturated so `free` never releases
/// it (facil.io's `(~(uint32_t)0) >> 4`).
const TMP_REF: u32 = (~@as(u32, 0)) >> 4;

// ===========================================================================
// object type & layout (native replacement for fiobj_object_header_s)
// ===========================================================================

/// Faithful to `fiobject.h:50-61`. Only `.number`/`.float` are produced here.
pub const Type = enum(u8) {
    number = 0x01,
    nul = 0x06,
    true_ = 0x16,
    false_ = 0x26,
    float = 0x27,
    string = 0x28,
    array = 0x29,
    hash = 0x2a,
    data = 0x2b,
    unknown = 0x2c,
};

// `extern` guarantees field order so `head` sits at offset 0 of both objects
// and a `*NumObj`/`*FloatObj` can be read as a `*Header` before the type is known.
const Header = extern struct {
    type: Type,
    ref: u32,
};

const NumObj = extern struct {
    head: Header,
    i: i64,
};

const FloatObj = extern struct {
    head: Header,
    f: f64,
};

inline fn isAllocated(o: FIOBJ) bool {
    return o != 0 and (o & NUMBER_FLAG) == 0 and (o & PRIMITIVE_FLAG) != PRIMITIVE_FLAG;
}

inline fn headerOf(o: FIOBJ) *Header {
    return @ptrFromInt(o & TYPE_MASK);
}

inline fn numObjOf(o: FIOBJ) *NumObj {
    return @ptrFromInt(o & TYPE_MASK);
}

inline fn floatObjOf(o: FIOBJ) *FloatObj {
    return @ptrFromInt(o & TYPE_MASK);
}

/// The dynamic type of a handle (`null` for the NULL handle / primitives this
/// module doesn't own).
pub fn typeOf(o: FIOBJ) ?Type {
    if (o == 0) return null;
    if (o & NUMBER_FLAG != 0) return .number;
    if (!isAllocated(o)) return null; // a primitive we don't own
    return headerOf(o).type;
}

// ===========================================================================
// Number API (fiobj_numbers.c + fiobj_numbers.h inline encode)
// ===========================================================================

/// Creates a Number object. Small values are encoded inline (no allocation);
/// values needing all 64 bits allocate a bignum. Free with `free`.
pub fn numNew(alloc: Allocator, num: i64) Allocator.Error!FIOBJ {
    const u: usize = @bitCast(num);
    const masked = u & SIGN_TWO_BITS;
    if (masked == 0 or masked == SIGN_TWO_BITS) {
        const num_abs = u & SIGN_MASK;
        const num_sign = u & SIGN_BIT;
        return (num_abs << 1) | num_sign | NUMBER_FLAG;
    }
    return numNewBignum(alloc, num);
}

/// Always allocates a heap Number object (facil.io's `fiobj_num_new_bignum`).
pub fn numNewBignum(alloc: Allocator, num: i64) Allocator.Error!FIOBJ {
    const o = try alloc.create(NumObj);
    o.* = .{ .head = .{ .type = .number, .ref = 1 }, .i = num };
    return @intFromPtr(o);
}

/// Creates a temporary Number object backed by thread-local storage. Ignores
/// `free`. Only valid until the next `numTmp` call on the same thread.
pub fn numTmp(num: i64) FIOBJ {
    const S = struct {
        threadlocal var obj: NumObj = undefined;
    };
    S.obj = .{ .head = .{ .type = .number, .ref = TMP_REF }, .i = num };
    return @intFromPtr(&S.obj);
}

/// Reads a handle's integer value (facil.io's `fiobj_obj2num`).
pub fn obj2num(o: FIOBJ) i64 {
    if (o & NUMBER_FLAG != 0) {
        const sign: usize = if (o & SIGN_BIT != 0) SIGN_TWO_BITS else 0;
        return @bitCast(((o & SIGN_MASK) >> 1) | sign);
    }
    return switch (typeOf(o) orelse return 0) {
        .number => numObjOf(o).i,
        .float => @intFromFloat(@floor(floatObjOf(o).f)),
        else => 0,
    };
}

// ===========================================================================
// Float API (fiobj_numbers.c)
// ===========================================================================

/// Creates a Float object. Free with `free`.
pub fn floatNew(alloc: Allocator, num: f64) Allocator.Error!FIOBJ {
    const o = try alloc.create(FloatObj);
    o.* = .{ .head = .{ .type = .float, .ref = 1 }, .f = num };
    return @intFromPtr(o);
}

/// Mutates a Float object's value. Affects every reference to it.
pub fn floatSet(o: FIOBJ, num: f64) void {
    std.debug.assert(typeOf(o) == .float);
    floatObjOf(o).f = num;
}

/// Creates a temporary Float object backed by thread-local storage. Ignores
/// `free`. Only valid until the next `floatTmp` call on the same thread.
pub fn floatTmp(num: f64) FIOBJ {
    const S = struct {
        threadlocal var obj: FloatObj = undefined;
    };
    S.obj = .{ .head = .{ .type = .float, .ref = TMP_REF }, .f = num };
    return @intFromPtr(&S.obj);
}

/// Reads a handle's floating-point value (facil.io's `fiobj_obj2float`).
pub fn obj2float(o: FIOBJ) f64 {
    if (o & NUMBER_FLAG != 0) return @floatFromInt(obj2num(o));
    return switch (typeOf(o) orelse return 0) {
        .float => floatObjOf(o).f,
        .number => @floatFromInt(numObjOf(o).i),
        else => 0,
    };
}

// ===========================================================================
// lifecycle (native ref-counting; fiobj_free / fiobj_dup semantics)
// ===========================================================================

/// Increases an allocated object's reference count; returns the handle. Inline
/// numbers and temporaries are returned unchanged.
pub fn dup(o: FIOBJ) FIOBJ {
    if (isAllocated(o)) headerOf(o).ref +%= 1;
    return o;
}

/// Decreases an allocated object's reference count, releasing it at zero.
/// Inline numbers and temporaries (saturated ref) are no-ops.
pub fn free(alloc: Allocator, o: FIOBJ) void {
    if (!isAllocated(o)) return;
    const head = headerOf(o);
    head.ref -%= 1;
    if (head.ref != 0) return;
    switch (head.type) {
        .number => alloc.destroy(numObjOf(o)),
        .float => alloc.destroy(floatObjOf(o)),
        else => {},
    }
}

// ===========================================================================
// vtable behaviors (fiobj_numbers.c:38-101)
// ===========================================================================

/// Truthiness: nonzero value is true.
pub fn isTrue(o: FIOBJ) bool {
    return switch (typeOf(o) orelse return false) {
        .float => obj2float(o) != 0,
        else => obj2num(o) != 0,
    };
}

/// Value equality between two same-kind number handles.
pub fn isEq(self: FIOBJ, other: FIOBJ) bool {
    const t = typeOf(self) orelse return false;
    if (t != typeOf(other)) return false;
    return switch (t) {
        .float => obj2float(self) == obj2float(other),
        else => obj2num(self) == obj2num(other),
    };
}

/// Renders a handle as a string into thread-local storage. The returned slice
/// is valid until the next `obj2str` call on the same thread (facil.io's
/// `__thread char[512]` contract). Floats special-case NaN/Infinity.
pub fn obj2str(o: FIOBJ) []const u8 {
    const S = struct {
        threadlocal var buf: [512]u8 = undefined;
    };
    switch (typeOf(o) orelse return "") {
        .float => {
            const f = obj2float(o);
            if (std.math.isNan(f)) return "NaN";
            if (std.math.isInf(f)) return if (f > 0) "Infinity" else "-Infinity";
            return S.buf[0..ftoa(&S.buf, f, 10)];
        },
        else => return S.buf[0..ltoa(&S.buf, obj2num(o), 10)],
    }
}

// ===========================================================================
// numeric helpers (fio.c:4069-4341) — not FIOBJ specific, but the reusable core
// ===========================================================================

fn hexVal(c: u8) ?u4 {
    return switch (c) {
        '0'...'9' => @intCast(c - '0'),
        'a'...'f' => @intCast(c - 'a' + 10),
        'A'...'F' => @intCast(c - 'A' + 10),
        else => null,
    };
}

/// `fio_atol` port: optional whitespace + one sign, then 0b/b binary, 0x/x hex,
/// leading-0 octal, else base 10. Streaming: advances `pos` past the consumed
/// characters (fio_atol's `char **pstr` contract). Returns null when no digits
/// could be consumed at all.
pub fn atol(s: []const u8, pos: *usize) ?i64 {
    var i = pos.*;
    var invert = false;
    while (i < s.len and std.ascii.isWhitespace(s[i])) i += 1;
    if (i < s.len and s[i] == '-') {
        invert = true;
        i += 1;
    } else if (i < s.len and s[i] == '+') {
        i += 1;
    }
    if (i >= s.len) return null;
    var result: u64 = 0;
    var overflow_clamp = false;
    var overflowed = false;

    if (s[i] == 'b' or s[i] == 'B' or
        (s[i] == '0' and i + 1 < s.len and (s[i + 1] == 'b' or s[i + 1] == 'B')))
    {
        // base 2 (no overflow protection: sign may be embedded)
        if (s[i] == '0') i += 1;
        i += 1;
        while (i < s.len and s[i] == '0') i += 1;
        while (i < s.len and (s[i] == '0' or s[i] == '1')) : (i += 1) {
            result = (result << 1) | (s[i] - '0');
        }
    } else if (s[i] == 'x' or s[i] == 'X' or
        (s[i] == '0' and i + 1 < s.len and (s[i + 1] == 'x' or s[i + 1] == 'X')))
    {
        // base 16
        if (s[i] == '0') i += 1;
        i += 1;
        while (i < s.len and s[i] == '0') i += 1;
        var digits: usize = 0;
        while (i < s.len and hexVal(s[i]) != null) : (i += 1) {
            if (digits >= 16) {
                overflowed = true; // C: "too large" -> value 0, digit unconsumed
                break;
            }
            result = (result << 4) | hexVal(s[i]).?;
            digits += 1;
        }
    } else if (s[i] == '0') {
        while (i < s.len and s[i] == '0') i += 1;
        // base 8
        while (i < s.len and s[i] >= '0' and s[i] <= '7') : (i += 1) {
            if (result > (std.math.maxInt(u64) - 7) / 8) {
                overflowed = true;
                break;
            }
            result = result * 8 + (s[i] - '0');
        }
        overflow_clamp = true;
    } else {
        // base 10
        const start = i;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
            if (result > (std.math.maxInt(u64) - 9) / 10) {
                overflowed = true;
                break;
            }
            result = result * 10 + (s[i] - '0');
        }
        if (i == start) return null; // no digits at all
        overflow_clamp = true;
    }
    pos.* = i;
    if (overflowed) return 0; // pos stops at a digit -> full-parse fails (C parity)
    if (overflow_clamp and result & (@as(u64, 1) << 63) != 0)
        result = std.math.maxInt(i64);
    if (invert) result = 0 -% result;
    return @bitCast(result);
}

/// Full-slice variant: null unless the number consumes the whole slice (the
/// `http_str2fiobj` `end == s + len` test).
pub fn atolFull(s: []const u8) ?i64 {
    var pos: usize = 0;
    const v = atol(s, &pos) orelse return null;
    if (pos != s.len) return null;
    return v;
}

/// `fio_atof` port: parse a signed double. Returns null when the slice is not a
/// valid float (C wraps `strtold`; we surface the parse failure instead).
pub fn atof(s: []const u8) ?f64 {
    return std.fmt.parseFloat(f64, s) catch null;
}

/// `fio_ltoa` port: writes a signed int64 to `dest` (NUL-terminated), returning
/// the byte count written (excluding the NUL). Supports base 2/8/16 (with 0b/0x
/// prefixes), rare bases 3-7/9, and base 10 (the silent default). `dest` must
/// hold at least 68 bytes (worst case base 2).
pub fn ltoa(dest: []u8, num: i64, base: u8) usize {
    const notation = "0123456789ABCDEF";
    var len: usize = 0;
    var buf: [48]u8 = undefined;

    if (num == 0) {
        switch (base) {
            1, 2 => {
                dest[len] = '0';
                len += 1;
                dest[len] = 'b';
                len += 1;
            },
            8 => {
                dest[len] = '0';
                len += 1;
            },
            16 => {
                dest[len] = '0';
                len += 1;
                dest[len] = 'x';
                len += 1;
                dest[len] = '0';
                len += 1;
            },
            else => {},
        }
        dest[len] = '0';
        len += 1;
        dest[len] = 0;
        return len;
    }

    switch (base) {
        1, 2 => {
            // Base 2: reinterpret bits so the sign bit isn't special-cased.
            var n: u64 = @bitCast(num);
            var i: u8 = 0;
            dest[len] = '0';
            len += 1;
            dest[len] = 'b';
            len += 1;
            while (i < 64 and (n & 0x8000000000000000) == 0) {
                n <<= 1;
                i += 1;
            }
            // keep the binary representation from appearing signed
            if (i != 0) {
                dest[len] = '0';
                len += 1;
            }
            while (i < 64) {
                dest[len] = if (n & 0x8000000000000000 != 0) '1' else '0';
                len += 1;
                n <<= 1;
                i += 1;
            }
            dest[len] = 0;
            return len;
        },
        16 => {
            var n: u64 = @bitCast(num);
            var i: u8 = 0;
            dest[len] = '0';
            len += 1;
            dest[len] = 'x';
            len += 1;
            while (i < 8 and (n & 0xFF00000000000000) == 0) {
                n <<= 8;
                i += 1;
            }
            // keep the hex representation from appearing misleadingly signed
            if (i != 0 and (n & 0x8000000000000000) != 0) {
                dest[len] = '0';
                len += 1;
                dest[len] = '0';
                len += 1;
            }
            while (i < 8) {
                dest[len] = notation[(n & 0xF000000000000000) >> 60];
                len += 1;
                dest[len] = notation[(n & 0x0F00000000000000) >> 56];
                len += 1;
                i += 1;
                n <<= 8;
            }
            dest[len] = 0;
            return len;
        },
        8 => {
            var mag = magnitude(num, &len, dest);
            dest[len] = '0'; // octal prefix
            len += 1;
            var l: usize = 0;
            while (mag != 0) {
                buf[l] = '0' + @as(u8, @intCast(mag & 7));
                l += 1;
                mag >>= 3;
            }
            len += reverseInto(dest[len..], buf[0..l]);
            dest[len] = 0;
            return len;
        },
        3, 4, 5, 6, 7, 9 => {
            var mag = magnitude(num, &len, dest);
            var l: usize = 0;
            while (mag != 0) {
                const t = mag / base;
                buf[l] = '0' + @as(u8, @intCast(mag - t * base));
                l += 1;
                mag = t;
            }
            len += reverseInto(dest[len..], buf[0..l]);
            dest[len] = 0;
            return len;
        },
        else => {
            // Base 10, the default base.
            var mag = magnitude(num, &len, dest);
            var l: usize = 0;
            while (mag != 0) {
                const t = mag / 10;
                buf[l] = '0' + @as(u8, @intCast(mag - t * 10));
                l += 1;
                mag = t;
            }
            len += reverseInto(dest[len..], buf[0..l]);
            dest[len] = 0;
            return len;
        },
    }
}

/// Writes a leading '-' for negatives and returns the absolute value. `0 -% num`
/// bit-cast to u64 yields the correct magnitude for all i64, including minInt.
fn magnitude(num: i64, len: *usize, dest: []u8) u64 {
    if (num < 0) {
        dest[len.*] = '-';
        len.* += 1;
        return @bitCast(0 -% num);
    }
    return @bitCast(num);
}

/// Copies `src` reversed into `dest`, returning the count written.
fn reverseInto(dest: []u8, src: []const u8) usize {
    var l = src.len;
    var w: usize = 0;
    while (l != 0) {
        l -= 1;
        dest[w] = src[l];
        w += 1;
    }
    return w;
}

/// `fio_ftoa` port: writes a double to `dest` (NUL-terminated), returning the
/// byte count written. Base 2/16 reinterpret the double's bits as an int64 and
/// delegate to `ltoa`; every other base renders a decimal float, guaranteeing a
/// `.`/`e` so the result reads as a float. `dest` must hold at least 130 bytes.
///
/// Note: unlike C's `sprintf("%g", ...)`, base 10 uses Zig's shortest
/// round-trippable formatting, so digit counts can differ from facil.io while
/// remaining a valid float string.
pub fn ftoa(dest: []u8, num: f64, base: u8) usize {
    if (base == 2 or base == 16) {
        const bits: u64 = @bitCast(num);
        return ltoa(dest, @bitCast(bits), base);
    }
    const s = std.fmt.bufPrint(dest, "{d}", .{num}) catch return 0;
    var written = s.len;
    var need_zero = true;
    for (dest[0..written]) |c| {
        if (c == '.' or c == 'e') {
            need_zero = false;
            break;
        }
    }
    if (need_zero) {
        dest[written] = '.';
        written += 1;
        dest[written] = '0';
        written += 1;
    }
    return written;
}

// ===========================================================================
// tests
// ===========================================================================

const testing = std.testing;

test "inline number round-trip" {
    const a = testing.allocator;
    for ([_]i64{ 0, 8, -1, 1000, -1000, (1 << 60), -(1 << 60) }) |n| {
        const o = try numNew(a, n);
        try testing.expect(o & NUMBER_FLAG != 0); // encoded inline, no allocation
        try testing.expectEqual(n, obj2num(o));
        try testing.expectEqual(Type.number, typeOf(o).?);
        free(a, o); // no-op for inline
    }
}

test "bignum allocation round-trip" {
    const a = testing.allocator;
    for ([_]i64{ std.math.maxInt(i64), std.math.minInt(i64) }) |n| {
        const o = try numNew(a, n);
        try testing.expect(o & NUMBER_FLAG == 0); // dynamically allocated
        try testing.expectEqual(Type.number, typeOf(o).?);
        try testing.expectEqual(n, obj2num(o));
        free(a, o);
    }
}

test "float round-trip and coercion" {
    const a = testing.allocator;
    for ([_]f64{ 1.0, -1.0, 3.5 }) |f| {
        const o = try floatNew(a, f);
        try testing.expect(o & NUMBER_FLAG == 0);
        try testing.expectEqual(Type.float, typeOf(o).?);
        try testing.expectEqual(f, obj2float(o));
        free(a, o);
    }
    const o = try floatNew(a, 3.9);
    defer free(a, o);
    try testing.expectEqual(@as(i64, 3), obj2num(o)); // floor
}

test "ref counting" {
    const a = testing.allocator;
    const o = try numNewBignum(a, 42);
    _ = dup(o); // ref 1 -> 2
    free(a, o); // ref 2 -> 1, retained
    try testing.expectEqual(@as(i64, 42), obj2num(o));
    free(a, o); // ref 1 -> 0, released
}

test "tmp objects are never freed" {
    const a = testing.allocator;
    const o = numTmp(7);
    try testing.expectEqual(@as(i64, 7), obj2num(o));
    free(a, o); // saturated ref -> no-op
    try testing.expectEqual(@as(i64, 7), obj2num(o));
}

test "atol bases and edge cases" {
    try testing.expectEqual(@as(i64, 42), atolFull("42").?);
    try testing.expectEqual(@as(i64, -7), atolFull("-7").?);
    try testing.expectEqual(@as(i64, 10), atolFull("0b1010").?);
    try testing.expectEqual(@as(i64, 255), atolFull("0xFF").?);
    try testing.expectEqual(@as(i64, 493), atolFull("0755").?); // octal
    try testing.expectEqual(@as(i64, 5), atolFull("  5").?); // whitespace
    try testing.expect(atolFull("nope") == null);
    // streaming: pos advances past the number, stops at the trailing text
    var pos: usize = 0;
    try testing.expectEqual(@as(i64, 12), atol("12px", &pos).?);
    try testing.expectEqual(@as(usize, 2), pos);
}

test "ltoa bases" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("0", buf[0..ltoa(&buf, 0, 10)]);
    try testing.expectEqualStrings("42", buf[0..ltoa(&buf, 42, 10)]);
    try testing.expectEqualStrings("-42", buf[0..ltoa(&buf, -42, 10)]);
    // facil.io pads positive hex/binary with a leading 0 so they don't look signed
    try testing.expectEqualStrings("0x00FF", buf[0..ltoa(&buf, 255, 16)]);
    try testing.expectEqualStrings("0b01010", buf[0..ltoa(&buf, 10, 2)]);
    try testing.expectEqualStrings("0777", buf[0..ltoa(&buf, 511, 8)]);
    // minInt magnitude renders correctly (no negation overflow)
    try testing.expectEqualStrings("-9223372036854775808", buf[0..ltoa(&buf, std.math.minInt(i64), 10)]);
}

test "ftoa and float obj2str" {
    var buf: [130]u8 = undefined;
    try testing.expectEqualStrings("1.0", buf[0..ftoa(&buf, 1.0, 10)]);
    try testing.expectEqualStrings("3.5", buf[0..ftoa(&buf, 3.5, 10)]);

    const a = testing.allocator;
    const nan = try floatNew(a, std.math.nan(f64));
    defer free(a, nan);
    try testing.expectEqualStrings("NaN", obj2str(nan));
    const inf = try floatNew(a, std.math.inf(f64));
    defer free(a, inf);
    try testing.expectEqualStrings("Infinity", obj2str(inf));
}
