//! Wire-level characterization tests for zap's WebSocket behavior (RFC 6455).
//!
//! A raw TCP client performs the upgrade handshake and speaks websocket
//! frames directly, pinning down: Sec-WebSocket-Accept computation, echo of
//! text/binary messages, fragmentation reassembly, ping/pong, close
//! handshake, 64-bit payload lengths, and pub/sub broadcast across two
//! connections. This is part of the acceptance gate for replacing the
//! facil.io C backend with the native Zig backend.

const std = @import("std");
const zap = @import("zap");
const net = std.Io.net;
const WebSockets = zap.WebSockets;

pub const std_options: std.Options = .{
    .log_level = .warn,
};

const WS_PORT = 3093;
const CHANNEL = "wire-chan";

var client_err: ?anyerror = null;
var current_scenario: []const u8 = "none";

fn scenario(name: []const u8) void {
    current_scenario = name;
}

// ---------------------------------------------------------------------------
// server side
// ---------------------------------------------------------------------------

const Context = struct {
    subscribeArgs: WebsocketHandler.SubscribeArgs,
    settings: WebsocketHandler.WebSocketSettings,
};

var contexts: [8]Context = undefined;
var context_count: usize = 0;

const WebsocketHandler = WebSockets.Handler(Context);

fn onWsOpen(context: ?*Context, handle: WebSockets.WsHandle) !void {
    if (context) |ctx| {
        _ = try WebsocketHandler.subscribe(handle, &ctx.subscribeArgs);
    }
}

fn onWsMessage(
    context: ?*Context,
    handle: WebSockets.WsHandle,
    message: []const u8,
    is_text: bool,
) !void {
    _ = context;
    if (std.mem.startsWith(u8, message, "bcast:")) {
        WebsocketHandler.publish(.{ .channel = CHANNEL, .message = message["bcast:".len..] });
    } else {
        try WebsocketHandler.write(handle, message, is_text);
    }
}

fn onUpgrade(r: zap.Request, target_protocol: []const u8) !void {
    if (!std.mem.eql(u8, target_protocol, "websocket")) {
        r.setStatus(.bad_request);
        try r.sendBody("400 - BAD REQUEST");
        return;
    }
    const ctx = &contexts[context_count];
    context_count += 1;
    ctx.* = .{
        .subscribeArgs = .{
            .channel = CHANNEL,
            .force_text = true,
            .context = ctx,
        },
        .settings = .{
            .on_open = onWsOpen,
            .on_message = onWsMessage,
            .context = ctx,
        },
    };
    try WebsocketHandler.upgrade(r.h, &ctx.settings);
}

fn onRequest(r: zap.Request) !void {
    try r.sendBody("not a websocket");
}

// ---------------------------------------------------------------------------
// client side: minimal RFC 6455 codec over raw TCP
// ---------------------------------------------------------------------------

const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xa,
    _,
};

const Frame = struct {
    fin: bool,
    opcode: Opcode,
    payload: []u8,
};

const WsConn = struct {
    stream: net.Stream,
    io: std.Io,
    alloc: std.mem.Allocator,
    buf: []u8,
    filled: usize = 0,
    consumed: usize = 0,

    fn connectAndUpgrade(io: std.Io, alloc: std.mem.Allocator, port: u16) !WsConn {
        const addr: net.IpAddress = .{ .ip4 = .loopback(port) };
        const stream = try addr.connect(io, .{ .mode = .stream });
        var self: WsConn = .{
            .stream = stream,
            .io = io,
            .alloc = alloc,
            .buf = try alloc.alloc(u8, 512 * 1024),
        };
        errdefer alloc.free(self.buf);

        // RFC 6455 handshake with a fixed key
        const key = "dGhlIHNhbXBsZSBub25jZQ==";
        try self.sendAll("GET /ws HTTP/1.1\r\nHost: t\r\n" ++
            "Upgrade: websocket\r\nConnection: Upgrade\r\n" ++
            "Sec-WebSocket-Key: " ++ key ++ "\r\n" ++
            "Sec-WebSocket-Version: 13\r\n\r\n");

        // read the 101 response head
        const head_end = while (true) {
            if (std.mem.indexOf(u8, self.buf[0..self.filled], "\r\n\r\n")) |i| break i;
            if (try self.fill() == 0) return error.ClosedDuringHandshake;
        };
        const head = self.buf[0..head_end];
        if (!std.mem.startsWith(u8, head, "HTTP/1.1 101")) return error.UpgradeRefused;

        // verify Sec-WebSocket-Accept = base64(sha1(key ++ GUID))
        var sha = std.crypto.hash.Sha1.init(.{});
        sha.update(key);
        sha.update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
        var digest: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
        sha.final(&digest);
        var expected_accept: [28]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&expected_accept, &digest);

        const accept = (findHeader(head, "Sec-WebSocket-Accept")) orelse return error.MissingAccept;
        if (!std.mem.eql(u8, accept, &expected_accept)) return error.BadAccept;

        self.consumed = head_end + 4;
        return self;
    }

    fn deinit(self: *WsConn) void {
        self.stream.close(self.io);
        self.alloc.free(self.buf);
    }

    fn findHeader(head: []const u8, name: []const u8) ?[]const u8 {
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        while (lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], name)) {
                return std.mem.trim(u8, line[colon + 1 ..], " ");
            }
        }
        return null;
    }

    fn sendAll(self: *WsConn, bytes: []const u8) !void {
        var wbuf: [4096]u8 = undefined;
        var w = self.stream.writer(self.io, &wbuf);
        try w.interface.writeAll(bytes);
        try w.interface.flush();
    }

    fn fill(self: *WsConn) !usize {
        if (self.filled == self.buf.len) return error.BufferFull;
        var dest: [1][]u8 = .{self.buf[self.filled..]};
        const n = self.stream.read(self.io, &dest) catch |err| switch (err) {
            error.ConnectionResetByPeer => return 0,
            else => return err,
        };
        self.filled += n;
        return n;
    }

    /// Send one client frame (always masked, as RFC 6455 requires).
    fn sendFrame(self: *WsConn, fin: bool, opcode: Opcode, payload: []const u8) !void {
        var header: [14]u8 = undefined;
        var header_len: usize = 2;
        header[0] = (@as(u8, if (fin) 0x80 else 0)) | @intFromEnum(opcode);
        if (payload.len < 126) {
            header[1] = 0x80 | @as(u8, @intCast(payload.len));
        } else if (payload.len <= 0xffff) {
            header[1] = 0x80 | 126;
            std.mem.writeInt(u16, header[2..4], @intCast(payload.len), .big);
            header_len = 4;
        } else {
            header[1] = 0x80 | 127;
            std.mem.writeInt(u64, header[2..10], payload.len, .big);
            header_len = 10;
        }
        const mask = [4]u8{ 0x12, 0x34, 0x56, 0x78 };
        @memcpy(header[header_len..][0..4], &mask);
        header_len += 4;
        try self.sendAll(header[0..header_len]);

        const masked = try self.alloc.alloc(u8, payload.len);
        defer self.alloc.free(masked);
        for (payload, 0..) |b, i| masked[i] = b ^ mask[i % 4];
        try self.sendAll(masked);
    }

    fn ensure(self: *WsConn, n: usize) !void {
        while (self.filled - self.consumed < n) {
            if (try self.fill() == 0) return error.ClosedMidFrame;
        }
    }

    /// Read one server frame. Server frames must not be masked.
    fn readFrame(self: *WsConn) !Frame {
        try self.ensure(2);
        const b0 = self.buf[self.consumed];
        const b1 = self.buf[self.consumed + 1];
        if (b1 & 0x80 != 0) return error.ServerFrameMasked;
        var offset: usize = 2;
        var len: u64 = b1 & 0x7f;
        if (len == 126) {
            try self.ensure(4);
            len = std.mem.readInt(u16, self.buf[self.consumed + 2 ..][0..2], .big);
            offset = 4;
        } else if (len == 127) {
            try self.ensure(10);
            len = std.mem.readInt(u64, self.buf[self.consumed + 2 ..][0..8], .big);
            offset = 10;
        }
        try self.ensure(offset + len);
        const payload = self.buf[self.consumed + offset ..][0..len];
        self.consumed += offset + len;
        if (self.consumed == self.filled) {
            self.consumed = 0;
            self.filled = 0;
        }
        return .{
            .fin = b0 & 0x80 != 0,
            .opcode = @enumFromInt(@as(u4, @truncate(b0))),
            .payload = payload,
        };
    }

    /// Read one complete (possibly server-fragmented) message.
    fn readMessage(self: *WsConn, out: *std.ArrayList(u8)) !Opcode {
        var first = try self.readFrame();
        const opcode = first.opcode;
        try out.appendSlice(self.alloc, first.payload);
        while (!first.fin) {
            first = try self.readFrame();
            try out.appendSlice(self.alloc, first.payload);
        }
        return opcode;
    }

    fn expectClosedTcp(self: *WsConn) !void {
        while (true) {
            self.filled = 0;
            self.consumed = 0;
            const n = try self.fill();
            if (n == 0) return;
        }
    }
};

// ---------------------------------------------------------------------------
// scenarios
// ---------------------------------------------------------------------------

fn runScenarios(io: std.Io, alloc: std.mem.Allocator) !void {
    scenario("handshake");
    var c = try WsConn.connectAndUpgrade(io, alloc, WS_PORT);
    defer c.deinit();

    // --- text echo ----------------------------------------------------------
    {
        scenario("text echo");
        try c.sendFrame(true, .text, "hello ws");
        var msg: std.ArrayList(u8) = .empty;
        defer msg.deinit(alloc);
        const op = try c.readMessage(&msg);
        try std.testing.expectEqual(Opcode.text, op);
        try std.testing.expectEqualStrings("hello ws", msg.items);
    }

    // --- binary echo keeps binary opcode ------------------------------------
    {
        scenario("binary echo");
        const payload = [_]u8{ 0, 1, 2, 3, 255, 254 };
        try c.sendFrame(true, .binary, &payload);
        var msg: std.ArrayList(u8) = .empty;
        defer msg.deinit(alloc);
        const op = try c.readMessage(&msg);
        try std.testing.expectEqual(Opcode.binary, op);
        try std.testing.expectEqualSlices(u8, &payload, msg.items);
    }

    // --- client fragmentation is reassembled --------------------------------
    {
        scenario("fragmentation");
        try c.sendFrame(false, .text, "frag");
        try c.sendFrame(false, .continuation, "mented ");
        try c.sendFrame(true, .continuation, "message");
        var msg: std.ArrayList(u8) = .empty;
        defer msg.deinit(alloc);
        const op = try c.readMessage(&msg);
        try std.testing.expectEqual(Opcode.text, op);
        try std.testing.expectEqualStrings("fragmented message", msg.items);
    }

    // --- ping is answered with pong (same payload) --------------------------
    {
        scenario("ping/pong");
        try c.sendFrame(true, .ping, "ping-payload");
        const f = try c.readFrame();
        try std.testing.expectEqual(Opcode.pong, f.opcode);
        try std.testing.expectEqualStrings("ping-payload", f.payload);
    }

    // --- large message (16-bit and 64-bit length paths) ----------------------
    {
        scenario("large message");
        const big = try alloc.alloc(u8, 70 * 1024); // > 0xffff -> 64-bit length
        defer alloc.free(big);
        for (big, 0..) |*b, i| b.* = 'a' + @as(u8, @intCast(i % 26));
        try c.sendFrame(true, .binary, big);
        var msg: std.ArrayList(u8) = .empty;
        defer msg.deinit(alloc);
        const op = try c.readMessage(&msg);
        try std.testing.expectEqual(Opcode.binary, op);
        try std.testing.expectEqualSlices(u8, big, msg.items);
    }

    // --- pub/sub: broadcast reaches both connections -------------------------
    {
        scenario("pubsub broadcast");
        var c2 = try WsConn.connectAndUpgrade(io, alloc, WS_PORT);
        defer c2.deinit();

        // on_open (and thus the channel subscription) runs deferred after the
        // 101 handshake; give it a moment before publishing
        try io.sleep(.fromMilliseconds(200), .awake);

        try c.sendFrame(true, .text, "bcast:fan-out!");

        scenario("pubsub: read on publisher connection");
        var msg1: std.ArrayList(u8) = .empty;
        defer msg1.deinit(alloc);
        const op1 = try c.readMessage(&msg1);
        try std.testing.expectEqual(Opcode.text, op1);
        try std.testing.expectEqualStrings("fan-out!", msg1.items);

        scenario("pubsub: read on second connection");
        var msg2: std.ArrayList(u8) = .empty;
        defer msg2.deinit(alloc);
        const op2 = try c2.readMessage(&msg2);
        try std.testing.expectEqual(Opcode.text, op2);
        try std.testing.expectEqualStrings("fan-out!", msg2.items);

        scenario("pubsub: close second connection");
        try expectCloseAfterCloseFrame(&c2);
    }

    // --- close handshake ------------------------------------------------------
    {
        scenario("close handshake");
        try expectCloseAfterCloseFrame(&c);
    }
}

/// Send a close frame (code 1000) and expect the server to terminate the
/// connection. facil.io 0.7 closes the TCP connection without echoing a
/// close frame (an RFC 6455 5.5.1 deviation); an RFC-correct close-frame
/// echo followed by TCP close is also accepted.
fn expectCloseAfterCloseFrame(c: *WsConn) !void {
    var code_buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &code_buf, 1000, .big);
    try c.sendFrame(true, .close, &code_buf);
    if (c.readFrame()) |cf| {
        try std.testing.expectEqual(Opcode.close, cf.opcode);
        try c.expectClosedTcp();
    } else |err| switch (err) {
        error.ClosedMidFrame => {}, // plain TCP close, facil.io style
        else => return err,
    }
}

fn clientMain() void {
    defer zap.stop();
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    var threaded: std.Io.Threaded = .init(gpa.allocator(), .{});
    defer threaded.deinit();
    const io = threaded.io();
    runScenarios(io, gpa.allocator()) catch |err| {
        std.debug.print("ws wire client failed in scenario '{s}': {t}\n", .{ current_scenario, err });
        client_err = err;
    };
}

test "wire: websocket characterization" {
    var listener = zap.HttpListener.init(.{
        .port = WS_PORT,
        .on_request = onRequest,
        .on_upgrade = onUpgrade,
        .log = false,
        .max_clients = 32,
    });
    try listener.listen();

    const thread = try std.Thread.spawn(.{}, clientMain, .{});
    defer thread.join();

    zap.start(.{ .threads = 1, .workers = 1 });

    if (client_err) |err| return err;
}
