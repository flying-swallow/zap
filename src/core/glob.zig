//! Binary glob matching for pub/sub pattern channels.
//!
//! Port of facil.io's `fio_glob_match` (fio.c — itself adapted from the
//! Linux kernel's lib/glob.c, MIT). Supports `?`, `*`, character classes
//! `[a-z]` / `[^a-z]` (a class may start with `]`), and `\` escapes.
//!
//! Unlike the C original (which relies on NUL-terminated pattern buffers and
//! reads past the end on malformed patterns), this port is fully bounded: a
//! malformed pattern — unterminated class or trailing backslash — simply
//! fails to match.
const std = @import("std");

/// The C-ABI match-function shape used at zap's public boundary
/// (`SubscribeArgs.match`); identical layout to facil.io's `fio_match_fn`.
pub const Str = extern struct {
    capa: usize = 0,
    len: usize,
    data: [*c]u8,
};
pub const MatchFn = ?*const fn (Str, Str) callconv(.c) c_int;

/// Returns true when `channel` matches the glob `pattern`.
pub fn match(pattern: []const u8, channel: []const u8) bool {
    var pat = pattern;
    var ch = channel;

    // Backtrack to previous * on mismatch and retry starting one
    // character later in the string. Because * matches all characters,
    // there's never a need to backtrack multiple levels.
    var back_pat: ?[]const u8 = null;
    var back_str: []const u8 = ch;

    while (ch.len != 0) {
        const c = ch[0];
        ch = ch[1..];

        if (pat.len == 0) {
            // pattern exhausted but string remains: backtrack or fail
            if (backtrack(&pat, &ch, &back_pat, &back_str)) continue;
            return false;
        }
        const d = pat[0];
        pat = pat[1..];

        switch (d) {
            '?' => {}, // wildcard: anything goes
            '*' => {
                if (pat.len == 0) return true; // optimize trailing * case
                back_pat = pat;
                // allow zero-length match: rewind so c is re-processed
                // against the pattern after the star
                ch = blk: {
                    var s = ch;
                    s.ptr -= 1;
                    s.len += 1;
                    break :blk s;
                };
                back_str = ch;
            },
            '[' => { // character class
                var cls = pat;
                const inverted = cls.len != 0 and cls[0] == '^';
                if (inverted) cls = cls[1..];

                var matched = false;
                var ok = false;
                if (cls.len != 0) {
                    var a = cls[0];
                    cls = cls[1..];
                    // iterate spans: single char `a` or range `a-b`;
                    // the first span may begin with `]`
                    while (true) {
                        var b = a;
                        if (cls.len >= 2 and cls[0] == '-' and cls[1] != ']') {
                            b = cls[1];
                            cls = cls[2..];
                            if (a > b) {
                                const tmp = a;
                                a = b;
                                b = tmp;
                            }
                        }
                        matched = matched or (a <= c and c <= b);
                        if (cls.len == 0) break; // malformed: unterminated class
                        a = cls[0];
                        cls = cls[1..];
                        if (a == ']') {
                            ok = true;
                            break;
                        }
                    }
                }
                if (!ok or matched == inverted) {
                    if (backtrack(&pat, &ch, &back_pat, &back_str)) continue;
                    return false;
                }
                pat = cls;
            },
            '\\' => {
                if (pat.len == 0 or c != pat[0]) {
                    if (backtrack(&pat, &ch, &back_pat, &back_str)) continue;
                    return false;
                }
                pat = pat[1..];
            },
            else => { // literal character
                if (c != d) {
                    if (backtrack(&pat, &ch, &back_pat, &back_str)) continue;
                    return false;
                }
            },
        }
    }
    // string exhausted: any remaining pattern must be stars (kernel glob
    // semantics — a trailing `*` matches the empty remainder; fio's rewrite
    // regressed this and fails "chat/*" vs "chat/", which nothing in zap
    // can observe since fio never exposed its glob to zap users)
    while (pat.len != 0 and pat[0] == '*') pat = pat[1..];
    return pat.len == 0;
}

inline fn backtrack(
    pat: *[]const u8,
    ch: *[]const u8,
    back_pat: *?[]const u8,
    back_str: *[]const u8,
) bool {
    const bp = back_pat.* orelse return false;
    // try again from last *, one character later in str
    pat.* = bp;
    back_str.* = back_str.*[1..];
    ch.* = back_str.*;
    return true;
}

/// C-ABI wrapper matching facil.io's `FIO_MATCH_GLOB` shape.
pub fn matchC(pattern: Str, channel: Str) callconv(.c) c_int {
    const p: []const u8 = if (pattern.data) |d| d[0..pattern.len] else "";
    const c: []const u8 = if (channel.data) |d| d[0..channel.len] else "";
    return @intFromBool(match(p, c));
}

pub const match_fn: MatchFn = matchC;

// ---------------------------------------------------------------------------

test "literal" {
    try std.testing.expect(match("chat", "chat"));
    try std.testing.expect(!match("chat", "chats"));
    try std.testing.expect(!match("chats", "chat"));
    try std.testing.expect(match("", ""));
    try std.testing.expect(!match("", "x"));
}

test "star" {
    try std.testing.expect(match("*", ""));
    try std.testing.expect(match("*", "anything"));
    try std.testing.expect(match("chat/*", "chat/room1"));
    try std.testing.expect(match("chat/*", "chat/"));
    try std.testing.expect(!match("chat/*", "chan/room1"));
    try std.testing.expect(match("*/room", "chat/room"));
    try std.testing.expect(match("a*b*c", "aXXbYYc"));
    try std.testing.expect(match("a*b*c", "abc"));
    try std.testing.expect(!match("a*b*c", "aXXbYY"));
    try std.testing.expect(match("a**b", "ab"));
}

test "question mark" {
    try std.testing.expect(match("r??m", "room"));
    try std.testing.expect(!match("r??m", "roam5"));
    try std.testing.expect(!match("r??m", "rm"));
}

test "character class" {
    try std.testing.expect(match("room[0-9]", "room5"));
    try std.testing.expect(!match("room[0-9]", "roomX"));
    try std.testing.expect(match("room[^0-9]", "roomX"));
    try std.testing.expect(!match("room[^0-9]", "room5"));
    try std.testing.expect(match("[]x]", "]"));
    try std.testing.expect(match("[]x]", "x"));
    try std.testing.expect(match("[9-0]", "5")); // reversed range is swapped
    try std.testing.expect(match("[abc]*", "born"));
}

test "escape" {
    try std.testing.expect(match("a\\*b", "a*b"));
    try std.testing.expect(!match("a\\*b", "aXb"));
    try std.testing.expect(match("a\\[b", "a[b"));
}

test "malformed patterns fail closed" {
    try std.testing.expect(!match("a[bc", "ab")); // unterminated class
    try std.testing.expect(!match("ab\\", "ab")); // trailing backslash
    try std.testing.expect(!match("a[", "ab"));
}

test "backtracking" {
    try std.testing.expect(match("*ab", "aab"));
    try std.testing.expect(match("*ab", "ababab"));
    try std.testing.expect(match("a*ab", "aXab"));
    try std.testing.expect(match("*[0-9]", "abc5"));
    try std.testing.expect(!match("*[0-9]", "abc"));
}

test "C ABI wrapper" {
    var pat = "chat/*".*;
    var ch = "chat/x".*;
    const r = matchC(
        .{ .len = pat.len, .data = @ptrCast(&pat) },
        .{ .len = ch.len, .data = @ptrCast(&ch) },
    );
    try std.testing.expectEqual(@as(c_int, 1), r);
}
