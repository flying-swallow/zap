//! Native WebSocket connection protocol, layered on top of `core.Conn`.
//!
//! Owns the post-upgrade lifetime of a socket: frame decode + message
//! reassembly, ping/pong, the close handshake, `on_message`/`on_open`/
//! `on_ready`/`on_shutdown`/`on_close` dispatch, idle→ping timeouts, and
//! pub/sub via `core.PubSub` (with per-connection loop affinity so deliveries
//! write on the owning loop and the broadcast payload is framed once).
//!
//! Callbacks are type-erased (`Callbacks`): the generic `WebSockets.Handler`
//! in `src/websockets.zig` supplies trampolines that recover the user's typed
//! context. `WsConn` is the native `WsHandle`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Conn = @import("../core/Conn.zig");
const Loop = @import("../core/Loop.zig");
const PubSub = @import("../core/PubSub.zig");
const frame = @import("frame.zig");
const handshake = @import("handshake.zig");

pub const Opcode = frame.Opcode;

/// Type-erased connection callbacks. `udata` is the user's WebSocketSettings.
pub const Callbacks = struct {
    on_message: ?*const fn (udata: ?*anyopaque, ws: *WsConn, msg: []const u8, is_text: bool) void = null,
    on_open: ?*const fn (udata: ?*anyopaque, ws: *WsConn) void = null,
    on_ready: ?*const fn (udata: ?*anyopaque, ws: *WsConn) void = null,
    on_shutdown: ?*const fn (udata: ?*anyopaque, ws: *WsConn) void = null,
    on_close: ?*const fn (udata: ?*anyopaque, uuid: isize) void = null,
    udata: ?*anyopaque = null,
};

pub const Settings = struct {
    callbacks: Callbacks,
    max_msg_size: usize = 262144,
    timeout: u8 = 40,
    pubsub: *PubSub,
    allocator: Allocator,
    /// inherited from the HTTP listener's max_clients counter; decremented
    /// on close when `WsConn.counted` is set (an upgraded connection keeps
    /// occupying its slot)
    client_count: ?*std.atomic.Value(usize) = null,
};

/// Per-subscription forwarding info (direct-forward when no user on_message).
const SubInfo = struct {
    ws: *WsConn,
    on_message: ?*const fn (udata: ?*anyopaque, ws: *WsConn, channel: []const u8, message: []const u8) void,
    on_unsubscribe: ?*const fn (udata: ?*anyopaque) void,
    udata: ?*anyopaque,
    force_text: bool,
    force_binary: bool,
    allocator: Allocator,
};

pub const WsConn = struct {
    conn: *Conn,
    loop: *Loop,
    handle: Conn.Handle,
    allocator: Allocator,
    pubsub: *PubSub,
    settings: Settings,

    /// bytes read but not yet forming a complete frame
    rbuf: std.ArrayList(u8) = .empty,
    /// reassembled (possibly multi-frame) message payload
    msg: std.ArrayList(u8) = .empty,
    msg_opcode: Opcode = .text,
    in_message: bool = false,

    /// subscriptions to unsubscribe on close
    subs: std.ArrayList(*PubSub.Subscription) = .empty,

    open_fired: bool = false,
    close_fired: bool = false,
    /// holds a max_clients slot inherited from the HTTP connection
    counted: bool = false,

    // -- lifecycle ----------------------------------------------------------

    /// Allocates a WsConn bound to an already-connected `conn` (protocol not
    /// yet switched). The caller writes the 101 response, then calls `attach`.
    pub fn create(loop: *Loop, conn: *Conn, settings: Settings) !*WsConn {
        const self = try settings.allocator.create(WsConn);
        self.* = .{
            .conn = conn,
            .loop = loop,
            .handle = conn.handle,
            .allocator = settings.allocator,
            .pubsub = settings.pubsub,
            .settings = settings,
        };
        return self;
    }

    /// Switches the connection to the websocket protocol, buffers any bytes
    /// the HTTP layer over-read, and schedules the deferred on_open. The
    /// leftover bytes are parsed inside fireOpen — AFTER on_open — so no
    /// on_message can precede on_open (fio's on_data_first ordering).
    pub fn attach(self: *WsConn, leftover: []const u8) void {
        self.loop.switchProtocol(self.conn, &ws_protocol, self, self.settings.timeout);
        if (leftover.len > 0) {
            self.rbuf.appendSlice(self.allocator, leftover) catch {
                self.conn.forceClose();
                return;
            };
        }
        // on_open runs deferred, after the handshake (fio parity): inject a
        // task onto this loop so subscriptions set up before any delivery
        self.loop.injectConnTask(self.handle, fireOpen, null, null) catch {};
    }

    fn fireOpen(conn: *Conn, _: ?*anyopaque) void {
        const self: *WsConn = @ptrCast(@alignCast(conn.udata));
        if (self.open_fired) return;
        self.open_fired = true;
        if (self.settings.callbacks.on_open) |cb| cb(self.settings.callbacks.udata, self);
        // now drain any pipelined frames that arrived with the upgrade
        if (self.rbuf.items.len > 0 and !self.conn.isClosed()) self.processBuffer();
    }

    fn destroy(self: *WsConn) void {
        self.rbuf.deinit(self.allocator);
        self.msg.deinit(self.allocator);
        self.subs.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    // -- reading / frame processing -----------------------------------------

    fn onData(self: *WsConn) void {
        // pull everything available into rbuf, then parse complete frames
        var tmp: [16 * 1024]u8 = undefined;
        while (true) {
            switch (self.conn.read(&tmp)) {
                .data => |n| {
                    self.rbuf.appendSlice(self.allocator, tmp[0..n]) catch {
                        self.conn.forceClose();
                        return;
                    };
                    // keep reading until WouldBlock (edge-triggered)
                },
                .would_block => break,
                .closed => {
                    self.conn.close();
                    return;
                },
            }
        }
        self.processBuffer();
    }

    /// Decodes and dispatches every complete frame currently in rbuf.
    fn processBuffer(self: *WsConn) void {
        var pos: usize = 0;
        while (pos < self.rbuf.items.len) {
            // reject an oversized frame from its declared length, before its
            // body is fully buffered (honors ws_max_msg_size; DoS guard)
            if (frame.peekPayloadLen(self.rbuf.items[pos..])) |plen| {
                if (plen > self.settings.max_msg_size) {
                    self.compact(pos);
                    self.failClose(1009);
                    return;
                }
            }
            const res = frame.parse(self.rbuf.items[pos..]) catch {
                self.compact(pos);
                self.failClose(1002); // protocol error
                return;
            };
            switch (res) {
                .incomplete => break,
                .frame => |f| {
                    pos += f.consumed;
                    if (!self.handleFrame(f)) {
                        // connection is closing; drop the rest
                        self.compact(pos);
                        return;
                    }
                },
            }
        }
        self.compact(pos);
    }

    fn compact(self: *WsConn, consumed: usize) void {
        if (consumed == 0) return;
        const rest = self.rbuf.items.len - consumed;
        if (rest > 0) {
            std.mem.copyForwards(u8, self.rbuf.items[0..rest], self.rbuf.items[consumed..]);
        }
        self.rbuf.shrinkRetainingCapacity(rest);
    }

    /// Returns false when the connection is going away.
    fn handleFrame(self: *WsConn, f: frame.Frame) bool {
        switch (f.opcode) {
            .ping => {
                self.sendControl(.pong, f.payload);
                return !self.conn.isClosed();
            },
            .pong => return true, // heartbeat ack; nothing to do
            .close => {
                // facil.io just drops the TCP connection; we flush queued
                // writes then close (an RFC close-frame echo is also fine)
                self.conn.close();
                return false;
            },
            .text, .binary => {
                if (self.in_message) {
                    self.failClose(1002); // new data frame mid-message
                    return false;
                }
                self.msg.clearRetainingCapacity();
                self.msg_opcode = f.opcode;
                return self.appendMessage(f);
            },
            .continuation => {
                if (!self.in_message and self.msg.items.len == 0) {
                    self.failClose(1002); // continuation with no start
                    return false;
                }
                return self.appendMessage(f);
            },
            else => {
                self.failClose(1002); // reserved opcode
                return false;
            },
        }
    }

    fn appendMessage(self: *WsConn, f: frame.Frame) bool {
        if (self.msg.items.len + f.payload.len > self.settings.max_msg_size) {
            self.failClose(1009); // message too big
            return false;
        }
        self.msg.appendSlice(self.allocator, f.payload) catch {
            self.conn.forceClose();
            return false;
        };
        self.in_message = !f.fin;
        if (f.fin) {
            const is_text = self.msg_opcode == .text;
            if (self.settings.callbacks.on_message) |cb| {
                cb(self.settings.callbacks.udata, self, self.msg.items, is_text);
            }
        }
        return !self.conn.isClosed();
    }

    fn sendControl(self: *WsConn, opcode: Opcode, payload: []const u8) void {
        var hdr: [frame.max_header]u8 = undefined;
        const hlen = frame.writeHeader(&hdr, true, opcode, payload.len);
        self.conn.writeCopy(hdr[0..hlen]) catch return;
        if (payload.len > 0) self.conn.writeCopy(payload) catch {};
    }

    /// Sends a close frame with `code` then closes (best-effort).
    fn failClose(self: *WsConn, code: u16) void {
        var buf: [2]u8 = undefined;
        std.mem.writeInt(u16, &buf, code, .big);
        self.sendControl(.close, &buf);
        self.conn.close();
    }

    // -- writing ------------------------------------------------------------

    pub fn write(self: *WsConn, message: []const u8, is_text: bool) !void {
        const op: Opcode = if (is_text) .text else .binary;
        var hdr: [frame.max_header]u8 = undefined;
        const hlen = frame.writeHeader(&hdr, true, op, message.len);
        self.conn.writeCopy(hdr[0..hlen]) catch return error.WriteError;
        if (message.len > 0) self.conn.writeCopy(message) catch return error.WriteError;
    }

    pub fn close(self: *WsConn) void {
        self.conn.close();
    }

    // -- pub/sub ------------------------------------------------------------

    pub fn subscribe(self: *WsConn, args: SubscribeArgs) !usize {
        const info = try self.allocator.create(SubInfo);
        errdefer self.allocator.destroy(info);
        info.* = .{
            .ws = self,
            .on_message = args.on_message,
            .on_unsubscribe = args.on_unsubscribe,
            .udata = args.udata,
            .force_text = args.force_text,
            .force_binary = args.force_binary,
            .allocator = self.allocator,
        };
        const sub = try self.pubsub.subscribe(.{
            .channel = args.channel,
            .match = args.match,
            .on_message = subOnMessage,
            .on_unsubscribe = subOnUnsubscribe,
            .udata = info,
            .affinity = self.loop, // deliver on this connection's loop
        });
        try self.subs.append(self.allocator, sub);
        return @intFromPtr(sub);
    }

    fn subOnMessage(sub: *PubSub.Subscription, msg: *PubSub.Message) PubSub.DeliveryResult {
        const info: *SubInfo = @ptrCast(@alignCast(sub.getUdata().?));
        const self = info.ws;
        if (self.conn.isClosed()) return .ok;

        if (info.on_message) |user_cb| {
            user_cb(info.udata, self, msg.channel, msg.data);
            return .ok;
        }
        // direct forward: frame once per (message, text/binary) and reuse
        const is_text = info.force_text or (!info.force_binary and !msg.is_json);
        const slot: PubSub.Message.FramedSlot = if (is_text) .text else .binary;
        const op: Opcode = if (is_text) .text else .binary;
        const framed = msg.framedPayload(slot, frameForSlot(op)) catch return .ok;
        self.conn.writeCopy(framed) catch {};
        return .ok;
    }

    fn subOnUnsubscribe(udata: ?*anyopaque) void {
        const info: *SubInfo = @ptrCast(@alignCast(udata.?));
        if (info.on_unsubscribe) |cb| cb(info.udata);
        info.allocator.destroy(info);
    }
};

pub const SubscribeArgs = struct {
    channel: []const u8,
    match: PubSub.glob.MatchFn = null,
    on_message: ?*const fn (udata: ?*anyopaque, ws: *WsConn, channel: []const u8, message: []const u8) void = null,
    on_unsubscribe: ?*const fn (udata: ?*anyopaque) void = null,
    force_text: bool = false,
    force_binary: bool = false,
    udata: ?*anyopaque = null,
};

/// Publishes to a channel via the given pubsub instance.
pub fn publish(pubsub: *PubSub, channel: []const u8, message: []const u8, is_json: bool) void {
    pubsub.publish(channel, message, is_json) catch {};
}

/// Returns a `Message.framedPayload` framing fn bound to `op` at comptime.
fn frameForSlot(op: Opcode) *const fn (Allocator, []const u8) Allocator.Error![]const u8 {
    return switch (op) {
        .text => struct {
            fn f(a: Allocator, data: []const u8) Allocator.Error![]const u8 {
                return frame.frameMessage(a, .text, data);
            }
        }.f,
        else => struct {
            fn f(a: Allocator, data: []const u8) Allocator.Error![]const u8 {
                return frame.frameMessage(a, .binary, data);
            }
        }.f,
    };
}

// ---------------------------------------------------------------------------
// core.Conn protocol vtable
// ---------------------------------------------------------------------------

fn wsOnData(conn: *Conn) void {
    const self: *WsConn = @ptrCast(@alignCast(conn.udata));
    self.onData();
}

fn wsOnReady(conn: *Conn) void {
    const self: *WsConn = @ptrCast(@alignCast(conn.udata));
    // fio installs on_ready only after on_open runs; never fire it earlier
    if (!self.open_fired) return;
    if (self.settings.callbacks.on_ready) |cb| cb(self.settings.callbacks.udata, self);
}

fn wsOnShutdown(conn: *Conn) bool {
    const self: *WsConn = @ptrCast(@alignCast(conn.udata));
    if (self.settings.callbacks.on_shutdown) |cb| cb(self.settings.callbacks.udata, self);
    return false; // let queued writes flush during drain
}

fn wsOnTimeout(conn: *Conn) void {
    const self: *WsConn = @ptrCast(@alignCast(conn.udata));
    self.sendControl(.ping, &.{}); // idle keep-alive ping
}

fn wsOnClose(conn: *Conn) void {
    const self: *WsConn = @ptrCast(@alignCast(conn.udata));
    // unsubscribe first so no further deliveries target this connection
    for (self.subs.items) |sub| self.pubsub.unsubscribe(sub);
    if (self.counted) if (self.settings.client_count) |cnt| {
        _ = cnt.fetchSub(1, .monotonic);
    };
    if (!self.close_fired) {
        self.close_fired = true;
        if (self.settings.callbacks.on_close) |cb| {
            cb(self.settings.callbacks.udata, @intCast(conn.fd));
        }
    }
    self.destroy();
}

pub const ws_protocol = Conn.Protocol{
    .on_data = wsOnData,
    .on_ready = wsOnReady,
    .on_shutdown = wsOnShutdown,
    .on_timeout = wsOnTimeout,
    .on_close = wsOnClose,
};
