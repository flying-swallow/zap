//! HTTP/1.1 connection protocol for the native backend — the glue between
//! the reactor (core.Conn/Loop) and the http1 modules: read loop, resumable
//! parsing with in-buffer zero-copy headers, the internal request handler
//! (Host validation, Upgrade detection, public-folder dispatch — http1.c +
//! http_internal.c parity), response serialization, keep-alive reuse with
//! arena reset, pipelining budget (8 requests per read burst, then
//! rescheduled via the loop injector), and the 400/413/431 error paths.
const std = @import("std");
const Allocator = std.mem.Allocator;
const core_os = @import("../core/os.zig");
const Conn = @import("../core/Conn.zig");
const Loop = @import("../core/Loop.zig");
const PubSub = @import("../core/PubSub.zig");
const parser_mod = @import("parser.zig");
const request_data = @import("request_data.zig");
const response = @import("response.zig");
const body_parser = @import("body_parser.zig");
const static = @import("static.zig");
const mime = @import("mime.zig");
const ws_conn = @import("../ws/connection.zig");
const ws_handshake = @import("../ws/handshake.zig");
const build_options = @import("zap_build_options");
// TLS bridge onto Conn's stream vtable; only pulled in (and only links
// libssl) when built with -Dopenssl. `tls_ctx` stays null otherwise.
const tls_stream = if (build_options.openssl) @import("../tls/stream.zig") else struct {};

pub const RequestData = request_data.RequestData;

/// listener-scoped configuration + dispatch callbacks (plain Zig, provided
/// by the engine backend)
pub const Settings = struct {
    public_folder: ?[]const u8 = null,
    max_header_size: usize = 32 * 1024,
    max_body_size: usize = 50 * 1024 * 1024,
    /// keep-alive timeout (seconds)
    timeout: u8 = 40,
    ws_timeout: u8 = 40,
    ws_max_msg_size: usize = 262144,
    log: bool = false,
    max_clients: ?isize = null,
    /// server-side TLS context (`*tls.openssl.Context`), or null for plaintext.
    /// When set, each accepted connection is wrapped in an SSL session before
    /// any protocol I/O. Only consulted when built with -Dopenssl.
    tls_ctx: ?*anyopaque = null,
    /// live-connection counter for max_clients enforcement (shared across
    /// loops; owned by the listener). fio uses the raw fd number as a
    /// capacity proxy, which rejects valid connections once the process's fd
    /// numbers climb past max_clients; the native backend counts actual open
    /// connections instead (documented deviation).
    client_count: ?*std.atomic.Value(usize) = null,
    mimes: *mime.Registry,
    allocator: Allocator,

    on_request: ?*const fn (*Http1Conn) void = null,
    on_upgrade: ?*const fn (*Http1Conn, target: []const u8) void = null,
    udata: ?*anyopaque = null,
};

const pipeline_budget = 8; // requests per read burst (http1.c parity)

pub const Http1Conn = struct {
    conn: *Conn,
    settings: *const Settings,
    parser: parser_mod.Parser(Http1Conn),
    arena: std.heap.ArenaAllocator,
    /// read buffer; capacity = max_header_size. Headers are slices in here.
    buf: []u8,
    buf_len: usize = 0,
    /// start of unconsumed data in buf
    parse_pos: usize = 0,
    req: RequestData = .{},
    /// terminal send ran for the current request
    responded: bool = false,
    /// close the connection after the current response flushes
    close_after: bool = false,
    /// protocol error already handled (stop parsing)
    errored: bool = false,
    requests_in_burst: u8 = 0,
    /// body bytes are diverted to req.body; total tracked for 413
    body_started: bool = false,
    /// buffer offset where the current request's body begins; headers live
    /// before it (as zero-copy slices) and must stay put, but consumed body
    /// bytes after it are already copied into req.body and can be reclaimed
    /// so a body larger than the buffer can keep streaming
    body_buf_start: ?usize = null,
    /// whether this connection holds a max_clients slot (decrement on close)
    counted: bool = false,
    /// set when the request upgraded to websockets; the HTTP layer stops
    /// parsing and the protocol swap runs after the read loop unwinds
    upgraded: bool = false,
    pending_ws: ?*ws_conn.WsConn = null,

    pub fn a(self: *Http1Conn) Allocator {
        return self.arena.allocator();
    }

    // -- parser callbacks (return true to continue) --------------------------

    pub fn onMethod(self: *Http1Conn, m: []u8) bool {
        self.req.method = m;
        return true;
    }
    pub fn onStatus(_: *Http1Conn, _: i64, _: []u8) bool {
        return false; // server: responses are protocol errors
    }
    pub fn onPath(self: *Http1Conn, p: []u8) bool {
        self.req.path = p;
        return true;
    }
    pub fn onQuery(self: *Http1Conn, q: []u8) bool {
        self.req.query = q;
        return true;
    }
    pub fn onVersion(self: *Http1Conn, v: []u8) bool {
        self.req.version = v;
        return true;
    }
    pub fn onHeader(self: *Http1Conn, name: []u8, value: []u8) bool {
        self.req.headers.add(self.a(), name, value) catch return false;
        return true;
    }
    pub fn onBodyChunk(self: *Http1Conn, data: []u8) bool {
        // 413 when the advertised or accumulated size exceeds the limit
        // (http1.c checks every chunk)
        const cl = self.parser.state.content_length;
        if ((cl > 0 and @as(u64, @intCast(cl)) > self.settings.max_body_size) or
            self.req.body.len() + data.len > self.settings.max_body_size)
        {
            self.sendErrorPage(413);
            self.close_after = true;
            return false;
        }
        if (!self.body_started) {
            self.body_started = true;
            self.req.body = if (cl > 0 and cl <= request_data.Body.spill_threshold)
                request_data.Body.initRam()
            else
                request_data.Body.initTmpFile() catch return false;
        }
        // remember where the body starts in the read buffer (first chunk only)
        if (self.body_buf_start == null) {
            self.body_buf_start = @intFromPtr(data.ptr) - @intFromPtr(self.buf.ptr);
        }
        self.req.body.append(self.a(), data) catch return false;
        return true;
    }
    pub fn onRequest(self: *Http1Conn) bool {
        self.requests_in_burst += 1;
        self.dispatch();
        // upgraded: return true (a clean request end, NOT a parser error);
        // the consume() loop stops on its own via the `!upgraded` guard and
        // the protocol swap is deferred to onData
        if (self.upgraded) return true;
        // stop the parse loop if the connection is going away
        return !(self.close_after or self.conn.isClosed());
    }

    /// websocket upgrade (called by the backend from the user's on_upgrade):
    /// writes the 101 response and stages a WsConn; the actual protocol swap
    /// + leftover handoff happens once the HTTP read loop unwinds.
    pub fn beginWsUpgrade(
        self: *Http1Conn,
        cbs: ws_conn.Callbacks,
        pubsub: *PubSub,
        allocator: Allocator,
    ) error{UpgradeError}!void {
        const key = self.req.headers.get("sec-websocket-key") orelse return error.UpgradeError;
        var respbuf: [ws_handshake.response_max]u8 = undefined;
        const resp = ws_handshake.response(&respbuf, key);
        self.conn.writeCopy(resp) catch return error.UpgradeError;
        const wsconn = ws_conn.WsConn.create(self.conn.loop, self.conn, .{
            .callbacks = cbs,
            .max_msg_size = self.settings.ws_max_msg_size,
            .timeout = self.settings.ws_timeout,
            .pubsub = pubsub,
            .allocator = allocator,
            .client_count = self.settings.client_count,
        }) catch return error.UpgradeError;
        // transfer the max_clients slot to the websocket connection
        wsconn.counted = self.counted;
        self.counted = false;
        self.upgraded = true;
        self.pending_ws = wsconn;
    }
    pub fn onResponse(_: *Http1Conn) bool {
        return false;
    }
    pub fn onError(self: *Http1Conn) void {
        if (self.errored) return;
        self.errored = true;
        if (!self.responded) self.sendErrorPage(400);
        self.close_after = true;
    }

    // -- request dispatch (http_on_request_handler______internal) ------------

    fn dispatch(self: *Http1Conn) void {
        self.responded = false;
        const s = self.settings;

        // Host header is required
        if (self.req.headers.get("host") == null) {
            self.sendErrorPage(400);
            self.finishRequest();
            return;
        }
        // Upgrade header -> on_upgrade (h2 is rejected)
        if (self.req.headers.get("upgrade")) |upgrade| {
            if (upgrade.len >= 2 and upgrade[0] == 'h' and upgrade[1] == '2') {
                self.sendErrorPage(400);
            } else if (s.on_upgrade) |on_upgrade| {
                on_upgrade(self, upgrade);
                // if the handler upgraded, the protocol swap is deferred to
                // onData — do NOT finish/reset the (now handed-off) request
                if (self.upgraded) return;
            } else {
                self.sendErrorPage(400);
            }
            self.finishRequest();
            return;
        }
        // SSE (accept: text/event-stream) -> on_upgrade("sse")
        if (self.req.headers.get("accept")) |accept_hdr| {
            if (std.mem.eql(u8, accept_hdr, "text/event-stream")) {
                if (s.on_upgrade) |on_upgrade| {
                    on_upgrade(self, "sse");
                } else {
                    self.sendErrorPage(400);
                }
                self.finishRequest();
                return;
            }
        }
        // public folder first (C parity)
        if (s.public_folder) |pf| {
            if (self.tryStatic(pf)) {
                self.finishRequest();
                return;
            }
        }
        if (s.on_request) |on_request| {
            on_request(self);
        }
        self.finishRequest();
    }

    /// serves from the public folder; false = not found (fall through)
    fn tryStatic(self: *Http1Conn, public_folder: []const u8) bool {
        const action = static.sendfile2(self.a(), &self.req, self.settings.mimes, public_folder, self.req.path) catch return false;
        switch (action) {
            .not_found => return false,
            .finish => self.finish() catch {},
            .send_error => |code| self.sendErrorPage(code),
            .send_fd => |f| self.sendHeadAndFile(f.fd, f.offset, f.length) catch {},
        }
        return true;
    }

    // -- responses ------------------------------------------------------------

    pub const SendError = error{ AlreadyResponded, Closed, OutOfMemory };

    fn connContext(self: *Http1Conn) response.ConnContext {
        return .{
            .request_connection = self.req.headers.get("connection"),
            .http_1_1 = self.req.isHttp11(),
            .close = self.close_after,
        };
    }

    /// http_send_body: empty body -> finish; else CL + Date + head + body
    pub fn sendBody(self: *Http1Conn, body: []const u8) SendError!void {
        if (self.responded) return error.AlreadyResponded;
        if (body.len == 0) return self.finish();
        const aa = self.a();
        response.addContentLength(&self.req.out_headers, aa, body.len) catch return error.OutOfMemory;
        response.addDate(&self.req.out_headers, aa, self.conn.loop.now_sec) catch return error.OutOfMemory;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(aa);
        const head = response.writeHead(&out, aa, self.req.status, &self.req.out_headers, self.connContext()) catch return error.OutOfMemory;
        out.appendSlice(aa, body) catch return error.OutOfMemory;
        self.conn.writeCopy(out.items) catch return error.Closed;
        self.afterResponse(head.close);
    }

    /// headers-only response with content-length: 0 (http_finish)
    pub fn finish(self: *Http1Conn) SendError!void {
        if (self.responded) return error.AlreadyResponded;
        const aa = self.a();
        response.addContentLength(&self.req.out_headers, aa, 0) catch return error.OutOfMemory;
        response.addDate(&self.req.out_headers, aa, self.conn.loop.now_sec) catch return error.OutOfMemory;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(aa);
        const head = response.writeHead(&out, aa, self.req.status, &self.req.out_headers, self.connContext()) catch return error.OutOfMemory;
        self.conn.writeCopy(out.items) catch return error.Closed;
        self.afterResponse(head.close);
    }

    /// head + fd streaming (http_sendfile)
    pub fn sendHeadAndFile(self: *Http1Conn, fd: core_os.fd_t, offset: u64, length: u64) SendError!void {
        if (self.responded) {
            core_os.close(fd);
            return error.AlreadyResponded;
        }
        const aa = self.a();
        response.addContentLength(&self.req.out_headers, aa, length) catch return error.OutOfMemory;
        response.addDate(&self.req.out_headers, aa, self.conn.loop.now_sec) catch return error.OutOfMemory;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(aa);
        const head = response.writeHead(&out, aa, self.req.status, &self.req.out_headers, self.connContext()) catch return error.OutOfMemory;
        self.conn.writeCopy(out.items) catch {
            core_os.close(fd);
            return error.Closed;
        };
        self.conn.writeFile(fd, offset, length) catch return error.Closed;
        self.afterResponse(head.close);
    }

    /// full sendfile path for Request.sendFile (prefix, no decoding)
    pub fn sendFilePath(self: *Http1Conn, path: []const u8) error{SendFile}!void {
        const action = static.sendfile2(self.a(), &self.req, self.settings.mimes, path, null) catch return error.SendFile;
        switch (action) {
            .not_found => return error.SendFile,
            .finish => self.finish() catch return error.SendFile,
            .send_error => |code| self.sendErrorPage(code),
            .send_fd => |f| self.sendHeadAndFile(f.fd, f.offset, f.length) catch return error.SendFile,
        }
    }

    /// http_send_error: error page from the public folder or plain text
    pub fn sendErrorPage(self: *Http1Conn, code: u16) void {
        if (self.responded) return;
        const action = static.errorPage(self.a(), &self.req, self.settings.mimes, self.settings.public_folder, code) catch {
            self.close_after = true;
            return;
        };
        switch (action) {
            .send_fd => |f| self.sendHeadAndFile(f.fd, f.offset, f.length) catch {},
            .plain_text => {
                if (self.settings.mimes.find("txt")) |mt| {
                    self.req.out_headers.add(self.a(), "content-type", mt) catch {};
                }
                self.sendBody(static.statusText(self.req.status)) catch {};
            },
        }
    }

    fn afterResponse(self: *Http1Conn, close: bool) void {
        self.responded = true;
        if (close) {
            self.close_after = true;
            self.conn.close(); // graceful: flush queued packets first
        }
    }

    /// resets per-request state for keep-alive reuse (h1_reset parity)
    fn finishRequest(self: *Http1Conn) void {
        if (!self.responded) {
            // zap handlers respond synchronously; an unresponsive handler
            // gets an empty 200 so the connection state stays consistent
            self.finish() catch {};
        }
        self.req.reset(self.a());
        _ = self.arena.reset(.retain_capacity);
        self.req = .{};
        self.body_started = false;
        self.body_buf_start = null;
        self.responded = false;
    }

    // -- read loop -------------------------------------------------------------

    fn consume(self: *Http1Conn) void {
        while (!self.close_after and !self.conn.isClosed() and !self.upgraded) {
            // compact between requests so slices never move mid-request
            if (self.parser.state.flags == 0 and self.parse_pos > 0) {
                std.mem.copyForwards(u8, self.buf[0 .. self.buf_len - self.parse_pos], self.buf[self.parse_pos..self.buf_len]);
                self.buf_len -= self.parse_pos;
                self.parse_pos = 0;
            } else if ((self.parser.state.flags & 7) == (parser_mod.Flags.status_line | parser_mod.Flags.header_complete)) {
                // mid-body: the header slices live in [0, body_buf_start) and
                // must stay put, but the consumed body bytes after it are
                // already copied into req.body — reclaim them (keeping any
                // unconsumed chunk-framing tail) so a body larger than the
                // buffer can keep streaming instead of stalling on a full buf
                if (self.body_buf_start) |bs| {
                    if (self.parse_pos > bs) {
                        const tail_len = self.buf_len - self.parse_pos;
                        std.mem.copyForwards(u8, self.buf[bs .. bs + tail_len], self.buf[self.parse_pos..self.buf_len]);
                        self.buf_len = bs + tail_len;
                        self.parse_pos = bs;
                    }
                }
            }
            // read more data
            const free = self.buf[self.buf_len..];
            if (free.len == 0) {
                if (self.parse_pos == 0 and self.parser.state.flags & 4 == 0) {
                    // a single head larger than the buffer: 431 (http1.c)
                    self.sendErrorPage(431);
                    self.close_after = true;
                    self.conn.close();
                    return;
                }
            } else {
                switch (self.conn.read(free)) {
                    .data => |n| self.buf_len += n,
                    .would_block => {},
                    .closed => {
                        self.conn.close();
                        return;
                    },
                }
            }
            if (self.buf_len == self.parse_pos) return; // nothing to parse

            const before = self.parse_pos;
            const consumed = self.parser.parse(self.buf[self.parse_pos..self.buf_len]);
            self.parse_pos += consumed;

            if (self.close_after or self.conn.isClosed()) {
                self.conn.close();
                return;
            }
            if (self.requests_in_burst >= pipeline_budget) {
                // yield to other connections; continue via the injector
                self.requests_in_burst = 0;
                if (self.parse_pos < self.buf_len) {
                    self.conn.loop.injectConnTask(self.conn.handle, resumeConsume, null, null) catch {};
                }
                return;
            }
            if (consumed == 0 and before == self.parse_pos) {
                // need more data
                if (self.buf_len == self.buf.len and self.parse_pos == 0) {
                    self.sendErrorPage(431);
                    self.close_after = true;
                    self.conn.close();
                }
                return;
            }
        }
        if (self.close_after) self.conn.close();
    }

    fn resumeConsume(conn: *Conn, _: ?*anyopaque) void {
        const self: *Http1Conn = @ptrCast(@alignCast(conn.udata));
        self.consume();
        if (self.upgraded) finishWsUpgrade(self);
    }
};

/// Completes a staged websocket upgrade after the HTTP read loop unwinds:
/// swaps the connection to the ws protocol (handing over any over-read
/// bytes) and frees the now-detached HTTP connection state.
fn finishWsUpgrade(hc: *Http1Conn) void {
    const wsconn = hc.pending_ws.?;
    const leftover = hc.buf[hc.parse_pos..hc.buf_len];
    wsconn.attach(leftover);
    // the socket now belongs to the websocket protocol; free HTTP-side state
    const allocator = hc.settings.allocator;
    hc.arena.deinit();
    allocator.free(hc.buf);
    allocator.destroy(hc);
}

// ---------------------------------------------------------------------------
// core.Conn protocol vtable
// ---------------------------------------------------------------------------

fn onData(conn: *Conn) void {
    const hc: *Http1Conn = @ptrCast(@alignCast(conn.udata));
    hc.requests_in_burst = 0;
    hc.consume();
    if (hc.upgraded) finishWsUpgrade(hc);
}

fn onClose(conn: *Conn) void {
    const hc: *Http1Conn = @ptrCast(@alignCast(conn.udata));
    if (hc.counted) if (hc.settings.client_count) |cnt| {
        _ = cnt.fetchSub(1, .monotonic);
    };
    const allocator = hc.settings.allocator;
    hc.req.reset(hc.arena.allocator());
    hc.arena.deinit();
    allocator.free(hc.buf);
    allocator.destroy(hc);
}

fn onShutdown(conn: *Conn) bool {
    _ = conn;
    return false; // graceful: let pending responses flush
}

pub const http1_protocol = Conn.Protocol{
    .on_data = onData,
    .on_close = onClose,
    .on_shutdown = onShutdown,
};

/// attaches a fresh HTTP/1 connection to the loop (listener on_open path)
pub fn accept(loop: *Loop, fd: core_os.fd_t, settings: *const Settings) void {
    // max_clients: reject once the live-connection count reaches the limit
    // (C parity: http_on_server_protocol_http1 sends a canned 503 and closes,
    // but counting real connections rather than fio's fd-number proxy). The
    // count is decremented in onClose (or here, if setup fails).
    var counted = false;
    if (settings.max_clients) |mc| {
        if (mc > 0) {
            if (settings.client_count) |cnt| {
                const prev = cnt.fetchAdd(1, .monotonic);
                if (prev >= @as(usize, @intCast(mc))) {
                    _ = cnt.fetchSub(1, .monotonic);
                    const busy = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 13\r\nConnection: close\r\n\r\nServer Busy.\n";
                    _ = core_os.write(fd, busy) catch {};
                    core_os.close(fd);
                    return;
                }
                counted = true;
            }
        }
    }

    const allocator = settings.allocator;
    const hc = allocator.create(Http1Conn) catch return failedAccept(settings, fd, counted);
    const buf = allocator.alloc(u8, settings.max_header_size) catch {
        allocator.destroy(hc);
        return failedAccept(settings, fd, counted);
    };
    hc.* = .{
        .conn = undefined,
        .settings = settings,
        .parser = undefined,
        .arena = std.heap.ArenaAllocator.init(allocator),
        .buf = buf,
        .counted = counted,
    };
    hc.parser = parser_mod.Parser(Http1Conn).init(hc);
    const conn = loop.attach(fd, &http1_protocol, hc, settings.timeout) catch {
        hc.arena.deinit();
        allocator.free(buf);
        allocator.destroy(hc);
        return failedAccept(settings, fd, counted);
    };
    hc.conn = conn;

    // Wrap the connection in a server TLS session (handshake is driven lazily
    // by the first read). On failure, close through the normal path so the
    // protocol's onClose reclaims hc/buf/arena and the client slot.
    if (comptime build_options.openssl) {
        if (settings.tls_ctx) |ctx_ptr| {
            tls_stream.attachServer(conn, @ptrCast(@alignCast(ctx_ptr)), allocator) catch {
                conn.forceClose();
            };
        }
    }
}

/// rolls back the connection count and closes the fd when setup fails after
/// the max_clients slot was reserved
fn failedAccept(settings: *const Settings, fd: core_os.fd_t, counted: bool) void {
    if (counted) if (settings.client_count) |cnt| {
        _ = cnt.fetchSub(1, .monotonic);
    };
    core_os.close(fd);
}
