//! Generation-checked connection slot map — the native replacement for
//! facil.io's uuid scheme (fio.c packs an 8-bit counter next to the fd,
//! wrapping after 256 reuses; this uses a full 32-bit generation).
//!
//! `Handle` is the loop-safe reference: it can be stored anywhere and
//! resolved only on the owning loop; a recycled slot bumps the generation
//! so stale handles resolve to null instead of a new connection.
const std = @import("std");
const Allocator = std.mem.Allocator;

const ConnTable = @This();

pub const Handle = packed struct(u64) {
    fd: u32,
    gen: u32,

    pub const invalid: Handle = .{ .fd = std.math.maxInt(u32), .gen = std.math.maxInt(u32) };

    pub fn tag(h: Handle) u64 {
        return @bitCast(h);
    }
    pub fn fromTag(t: u64) Handle {
        return @bitCast(t);
    }
    pub fn eql(a: Handle, b: Handle) bool {
        return a.tag() == b.tag();
    }
};

const Slot = struct {
    gen: u32 = 0,
    ptr: ?*anyopaque = null,
};

slots: std.ArrayList(Slot) = .empty,
allocator: Allocator,
count: usize = 0,

pub fn init(allocator: Allocator) ConnTable {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *ConnTable) void {
    self.slots.deinit(self.allocator);
    self.* = undefined;
}

/// registers `ptr` under `fd`, returning the generation-checked handle
pub fn insert(self: *ConnTable, fd: u32, ptr: *anyopaque) !Handle {
    if (fd >= self.slots.items.len) {
        const old_len = self.slots.items.len;
        try self.slots.resize(self.allocator, fd + 1);
        for (self.slots.items[old_len..]) |*s| s.* = .{};
    }
    const slot = &self.slots.items[fd];
    std.debug.assert(slot.ptr == null);
    slot.ptr = ptr;
    self.count += 1;
    return .{ .fd = fd, .gen = slot.gen };
}

/// resolves a handle; null when the slot was recycled or freed
pub fn get(self: *ConnTable, h: Handle) ?*anyopaque {
    if (h.fd >= self.slots.items.len) return null;
    const slot = &self.slots.items[h.fd];
    if (slot.gen != h.gen) return null;
    return slot.ptr;
}

/// frees the slot and bumps the generation (stale handles die)
pub fn remove(self: *ConnTable, h: Handle) void {
    if (h.fd >= self.slots.items.len) return;
    const slot = &self.slots.items[h.fd];
    if (slot.gen != h.gen or slot.ptr == null) return;
    slot.ptr = null;
    slot.gen +%= 1;
    self.count -= 1;
}

/// iterate all live connections (owner loop only)
pub fn iterate(self: *ConnTable, ctx: anytype, comptime f: fn (@TypeOf(ctx), Handle, *anyopaque) void) void {
    for (self.slots.items, 0..) |slot, fd| {
        if (slot.ptr) |p| {
            f(ctx, .{ .fd = @intCast(fd), .gen = slot.gen }, p);
        }
    }
}

test "insert/get/remove with generation checking" {
    var t = ConnTable.init(std.testing.allocator);
    defer t.deinit();

    var a: u32 = 1;
    var b: u32 = 2;
    const h1 = try t.insert(5, &a);
    try std.testing.expectEqual(@as(?*anyopaque, &a), t.get(h1));
    try std.testing.expectEqual(@as(usize, 1), t.count);

    t.remove(h1);
    try std.testing.expect(t.get(h1) == null);
    try std.testing.expectEqual(@as(usize, 0), t.count);

    // fd reuse: the old handle stays dead
    const h2 = try t.insert(5, &b);
    try std.testing.expect(t.get(h1) == null);
    try std.testing.expectEqual(@as(?*anyopaque, &b), t.get(h2));
    try std.testing.expect(!h1.eql(h2));

    // double remove with a stale handle is a no-op
    t.remove(h1);
    try std.testing.expectEqual(@as(?*anyopaque, &b), t.get(h2));
    t.remove(h2);
    try std.testing.expect(t.get(h2) == null);
}

test "handle tag roundtrip" {
    const h = Handle{ .fd = 42, .gen = 7 };
    try std.testing.expect(Handle.fromTag(h.tag()).eql(h));
    try std.testing.expect(!Handle.invalid.eql(h));
}
