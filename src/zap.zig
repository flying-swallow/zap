// zig type definitions for facilio lib
// or maybe let's just make it zap directly...

const std = @import("std");

/// The facilio C API. No need to use this.
/// NOTE: only available on the facilio backend (-Dzap-backend=facilio).
pub const fio = @import("fio.zig");

/// The engine seam: comptime-selected HTTP backend (facilio C / native Zig).
/// Used internally; see doc/native-backend.md.
const engine = @import("engine.zig");
const types = @import("engine/types.zig");

/// Server-Side TLS function wrapper
pub const Tls = @import("tls.zig");

pub const Endpoint = @import("endpoint.zig");

pub const Router = @import("router.zig");

pub const App = @import("App.zig");

/// A struct to handle Mustache templating.
///
/// This is a wrapper around fiobj's mustache template handling.
/// See http://facil.io/0.7.x/fiobj_mustache for more information.
pub const Mustache = @import("mustache.zig");

/// Authenticators
pub const Auth = @import("http_auth.zig");

/// Http request and supporting types.
pub const Request = @import("request.zig");

/// Middleware support.
/// Contains a special Listener and a Handler struct that support chaining
/// requests handlers, with an optional stop once a handler indicates it
/// processed the request. Also sports an EndpointHandler for using regular zap
/// Endpoints as Handlers.
pub const Middleware = @import("middleware.zig");

/// Websocket API
pub const WebSockets = @import("websockets.zig");

pub const Logging = @import("Logging.zig");
pub const log = std.log.scoped(.zap);

pub const http = @import("http.zig");
pub const util = @import("util.zig");

/// Arguments for zap.start()
pub const StartArgs = types.StartArgs;

/// Start the IO reactor
///
/// Will start listeners etc.
pub fn start(args: StartArgs) void {
    engine.impl.start(args);
}

/// Stop ZAP:
///
/// 1. Stop accepting further incoming requests
/// 2. Wait for all running request handlers to return
/// 3. return from `zap.start(...)`
pub fn stop() void {
    engine.impl.stop();
}

/// Extremely simplistic zap debug function, to save a few keystrokes
pub fn debug(comptime fmt: []const u8, args: anytype) void {
    log.debug("[zap] - " ++ fmt, args);
}

/// Registers a new mimetype to be used for files ending with the given extension.
pub fn mimetypeRegister(file_extension: []const u8, mime_type_str: []const u8) void {
    engine.impl.mimetypeRegister(file_extension, mime_type_str);
}

/// Clears the Mime-Type registry (it will be empty after this call).
pub fn mimetypeClear() void {
    engine.impl.mimetypeClear();
}

pub const ListenError = types.ListenError;

pub const HttpError = types.HttpError;

/// Http Content Type enum.
/// Needs some love.
pub const ContentType = enum {
    TEXT,
    HTML,
    XML,
    JSON,
    XHTML,
    // TODO: more content types

    pub const string_map = std.StaticStringMap(ContentType).initComptime(.{
        .{ "text/plain", .TEXT },
        .{ "text/html", .HTML },
        .{ "application/xml", .XML },
        .{ "application/json", .JSON },
        .{ "application/xhtml+xml", .XHTML },
    });
};

/// Used internally: facilio Http request callback function type
pub const FioHttpRequestFn = *const fn (r: [*c]fio.http_s) callconv(.c) void;

/// Zap Http request callback function type.
pub const HttpRequestFn = *const fn (Request) anyerror!void;

/// websocket connection upgrade callback type
/// fn(request, targetstring)
pub const HttpUpgradeFn = *const fn (r: Request, target_protocol: []const u8) anyerror!void;

/// http finish, called when zap finishes. You get your udata back in the
/// HttpFinishSetting struct.
pub const HttpFinishSettings = engine.FinishHandle;

/// Http finish callback type
pub const HttpFinishFn = *const fn (HttpFinishSettings) anyerror!void;

/// Listener settings
pub const HttpListenerSettings = struct {
    port: usize,
    interface: [*c]const u8 = null,
    on_request: ?HttpRequestFn,
    on_response: ?HttpRequestFn = null,
    on_upgrade: ?HttpUpgradeFn = null,
    on_finish: ?HttpFinishFn = null,
    // provide any pointer in there for "user data". it will be passed pack in
    // on_finish()'s copy of the struct_http_settings_s
    udata: ?*anyopaque = null,
    public_folder: ?[]const u8 = null,
    max_clients: ?isize = null,
    max_body_size: ?usize = null,
    timeout: ?u8 = null,
    log: bool = false,
    ws_timeout: u8 = 40,
    ws_max_msg_size: usize = 262144,
    tls: ?Tls = null,
};

/// Http listener
pub const HttpListener = struct {
    settings: HttpListenerSettings,

    var the_one_and_only_listener: ?*HttpListener = null;

    /// Create a listener
    pub fn init(settings: HttpListenerSettings) HttpListener {
        std.debug.assert(settings.on_request != null);
        return .{
            .settings = settings,
        };
    }

    // we could make it dynamic by passing a HttpListener via udata
    /// Used internally: dispatches the backend's on_request to the user callback
    fn dispatchRequest(h: engine.RequestHandle) void {
        if (the_one_and_only_listener) |l| {
            var req: Request = .{
                .path = engine.impl.getPath(h),
                .query = engine.impl.getQuery(h),
                .body = engine.impl.getBody(h),
                .method = engine.impl.getMethod(h),
                .h = h,
                ._is_finished_request_global = false,
                ._user_context = undefined,
            };
            req._is_finished = &req._is_finished_request_global;

            var user_context: Request.UserContext = .{};
            req._user_context = &user_context;

            req.markAsFinished(false);
            std.debug.assert(l.settings.on_request != null);
            if (l.settings.on_request) |on_request| {
                on_request(req) catch |err| {
                    Logging.on_uncaught_error("HttpListener on_request", err);
                };
            }
        }
    }

    /// Used internally: dispatches the backend's on_response to the user callback
    fn dispatchResponse(h: engine.RequestHandle) void {
        if (the_one_and_only_listener) |l| {
            var req: Request = .{
                .path = engine.impl.getPath(h),
                .query = engine.impl.getQuery(h),
                .body = engine.impl.getBody(h),
                .method = engine.impl.getMethod(h),
                .h = h,
                ._is_finished_request_global = false,
                ._user_context = undefined,
            };
            req._is_finished = &req._is_finished_request_global;

            var user_context: Request.UserContext = .{};
            req._user_context = &user_context;

            l.settings.on_response.?(req) catch |err| {
                Logging.on_uncaught_error("HttpListener on_response", err);
            };
        }
    }

    /// Used internally: dispatches the backend's on_upgrade to the user callback
    fn dispatchUpgrade(h: engine.RequestHandle, target: []const u8) void {
        if (the_one_and_only_listener) |l| {
            var req: Request = .{
                .path = engine.impl.getPath(h),
                .query = engine.impl.getQuery(h),
                .body = engine.impl.getBody(h),
                .method = engine.impl.getMethod(h),
                .h = h,
                ._is_finished_request_global = false,
                ._user_context = undefined,
            };
            req._is_finished = &req._is_finished_request_global;

            var user_context: Request.UserContext = .{};
            req._user_context = &user_context;

            l.settings.on_upgrade.?(req, target) catch |err| {
                Logging.on_uncaught_error("HttpListener on_upgrade", err);
            };
        }
    }

    /// Used internally: dispatches the backend's on_finish to the user callback
    fn dispatchFinish(s: engine.FinishHandle) void {
        if (the_one_and_only_listener) |l| {
            l.settings.on_finish.?(s) catch |err| {
                Logging.on_uncaught_error("HttpListener on_finish", err);
            };
        }
    }

    /// Start listening
    pub fn listen(self: *HttpListener) !void {
        try engine.impl.listen(self.settings, .{
            .on_request = if (self.settings.on_request != null) HttpListener.dispatchRequest else null,
            .on_response = if (self.settings.on_response != null) HttpListener.dispatchResponse else null,
            .on_upgrade = if (self.settings.on_upgrade != null) HttpListener.dispatchUpgrade else null,
            .on_finish = if (self.settings.on_finish != null) HttpListener.dispatchFinish else null,
        });

        // set ourselves up to handle requests:
        // TODO: do we mind the race condition?
        // the HttpRequestFn will check if this is null and not process
        // the request if it isn't set. hence, if started under full load, the
        // first request(s) might not be serviced, as long as it takes from
        // fio.http_listen() to here
        HttpListener.the_one_and_only_listener = self;
    }
};

/// Low-level API
/// NOTE: facilio-backend only; talks to facil.io directly, bypassing the
/// engine seam.
pub const LowLevel = struct {
    /// lower level listening, if you don't want to use a listener but rather use
    /// the listen() function.
    pub const ListenSettings = struct {
        on_request: ?FioHttpRequestFn = null,
        on_upgrade: ?FioHttpRequestFn = null,
        on_response: ?FioHttpRequestFn = null,
        on_finish: ?FioHttpRequestFn = null,
        public_folder: ?[]const u8 = null,
        max_header_size: usize = 32 * 1024,
        max_body_size: usize = 50 * 1024 * 1024,
        max_clients: isize = 100,
        keepalive_timeout_s: u8 = 5,
        log: bool = false,

        /// Create settings with defaults
        pub fn init() ListenSettings {
            return .{};
        }
    };

    /// Low level listen function
    pub fn listen(port: [*c]const u8, interface: [*c]const u8, settings: ListenSettings) ListenError!void {
        var pfolder: [*c]const u8 = null;
        var pfolder_len: usize = 0;

        if (settings.public_folder) |pf| {
            pfolder_len = pf.len;
            pfolder = pf.ptr;
        }
        const x: fio.http_settings_s = .{
            .on_request = settings.on_request,
            .on_upgrade = settings.on_upgrade,
            .on_response = settings.on_response,
            .on_finish = settings.on_finish,
            .udata = null,
            .public_folder = pfolder,
            .public_folder_length = pfolder_len,
            .max_header_size = settings.max_header_size,
            .max_body_size = settings.max_body_size,
            .max_clients = settings.max_clients,
            .tls = null,
            .reserved1 = 0,
            .reserved2 = 0,
            .reserved3 = 0,
            .ws_max_msg_size = settings.ws_max_msg_size,
            .timeout = settings.keepalive_timeout_s,
            .ws_timeout = 0,
            .log = if (settings.log) 1 else 0,
            .is_client = 0,
        };
        if (fio.http_listen(port, interface, x) == -1) {
            return error.ListenError;
        }
    }

    /// lower level sendBody
    pub fn sendBody(request: [*c]fio.http_s, body: []const u8) HttpError!void {
        const ret = fio.http_send_body(request, @as(
            *anyopaque,
            @ptrFromInt(@intFromPtr(body.ptr)),
        ), body.len);
        if (ret != -1) return error.HttpSendBody;
    }
};
