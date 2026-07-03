const std = @import("std");
const zap = @import("zap.zig");
const fio = @import("fio.zig");
const util = @import("util.zig");
const engine = @import("engine.zig");
const types = @import("engine/types.zig");
const native_ws = @import("ws/connection.zig");

/// The Handle type used for WebSocket connections. Do not mess with this.
/// facilio: `?*fio.ws_s`; native: `?*ws.connection.WsConn`.
pub const WsHandle = if (engine.kind == .facilio) ?*fio.ws_s else ?*native_ws.WsConn;

/// WebSocket Handler. Pass in a Context type and it will give you a struct that
/// contains all the types and functions you need. See the websocket example
/// for more details.
pub fn Handler(comptime ContextType: type) type {
    return struct {
        /// OnMessage Callback on a websocket, type.
        pub const WsOnMessageFn = *const fn (
            /// user-provided context, passed in from websocketHttpUpgrade()
            context: ?*ContextType,
            /// websocket handle, used to identify the websocket internally
            handle: WsHandle,
            /// the received message
            message: []const u8,
            /// indicator if message is text or binary
            is_text: bool,
        ) anyerror!void;

        /// Callback (type) when websocket is closed. uuid is a connection identifier,
        /// it is -1 if a connection could not be established
        pub const WsOnCloseFn = *const fn (context: ?*ContextType, uuid: isize) anyerror!void;

        /// A websocket callback function type. provides the context passed in at
        /// websocketHttpUpgrade().
        pub const WsFn = *const fn (context: ?*ContextType, handle: WsHandle) anyerror!void;

        /// Websocket connection handler creation settings. Provide the callbacks you need,
        /// and an optional context.
        pub const WebSocketSettings = struct {
            /// on_message(context, handle, message, is_text)
            on_message: ?WsOnMessageFn = null,
            /// on_open(context)
            on_open: ?WsFn = null,
            /// on_ready(context)
            on_ready: ?WsFn = null,
            /// on_shutdown(context, uuid)
            on_shutdown: ?WsFn = null,
            /// on_close(context)
            on_close: ?WsOnCloseFn = null,
            /// passed-in user-defined context
            context: ?*ContextType = null,
        };

        /// This function will end the HTTP stage of the connection and attempt to "upgrade" to a WebSockets connection.
        pub fn upgrade(h: engine.RequestHandle, settings: *WebSocketSettings) WebSocketError!void {
            if (engine.kind == .native) {
                engine.impl.wsUpgrade(h, .{
                    .on_message = native_on_message,
                    .on_open = native_on_open,
                    .on_ready = native_on_ready,
                    .on_shutdown = native_on_shutdown,
                    .on_close = native_on_close,
                    .udata = settings,
                }) catch return error.UpgradeError;
            } else {
                const fio_settings: fio.websocket_settings_s = .{
                    .on_message = internal_on_message,
                    .on_open = internal_on_open,
                    .on_ready = internal_on_ready,
                    .on_shutdown = internal_on_shutdown,
                    .on_close = internal_on_close,
                    .udata = settings,
                };
                if (fio.http_upgrade2ws(h, fio_settings) != 0) {
                    return error.UpgradeError;
                }
            }
        }

        fn internal_on_message(handle: WsHandle, msg: fio.fio_str_info_s, is_text: u8) callconv(.c) void {
            const user_provided_settings: ?*WebSocketSettings = @as(?*WebSocketSettings, @ptrCast(@alignCast(fio.websocket_udata_get(handle))));
            const message = msg.data[0..msg.len];
            if (user_provided_settings) |settings| {
                if (settings.on_message) |on_message| {
                    on_message(settings.context, handle, message, is_text == 1) catch |err| {
                        zap.Logging.on_uncaught_error("WebSocket Handler on_message", err);
                    };
                }
            }
        }

        fn internal_on_open(handle: WsHandle) callconv(.c) void {
            const user_provided_settings: ?*WebSocketSettings = @as(?*WebSocketSettings, @ptrCast(@alignCast(fio.websocket_udata_get(handle))));
            if (user_provided_settings) |settings| {
                if (settings.on_open) |on_open| {
                    on_open(settings.context, handle) catch |err| {
                        zap.Logging.on_uncaught_error("WebSocket Handler on_open", err);
                    };
                }
            }
        }

        fn internal_on_ready(handle: WsHandle) callconv(.c) void {
            const user_provided_settings: ?*WebSocketSettings = @as(?*WebSocketSettings, @ptrCast(@alignCast(fio.websocket_udata_get(handle))));
            if (user_provided_settings) |settings| {
                if (settings.on_ready) |on_ready| {
                    on_ready(settings.context, handle) catch |err| {
                        zap.Logging.on_uncaught_error("WebSocket Handler on_ready", err);
                    };
                }
            }
        }

        fn internal_on_shutdown(handle: WsHandle) callconv(.c) void {
            const user_provided_settings: ?*WebSocketSettings = @as(?*WebSocketSettings, @ptrCast(@alignCast(fio.websocket_udata_get(handle))));
            if (user_provided_settings) |settings| {
                if (settings.on_shutdown) |on_shutdown| {
                    on_shutdown(settings.context, handle) catch |err| {
                        zap.Logging.on_uncaught_error("WebSocket Handler on_shutdown", err);
                    };
                }
            }
        }

        fn internal_on_close(uuid: isize, udata: ?*anyopaque) callconv(.c) void {
            const user_provided_settings: ?*WebSocketSettings = @as(?*WebSocketSettings, @ptrCast(@alignCast(udata)));
            if (user_provided_settings) |settings| {
                if (settings.on_close) |on_close| {
                    on_close(settings.context, uuid) catch |err| {
                        zap.Logging.on_uncaught_error("WebSocket Handler on_close", err);
                    };
                }
            }
        }

        // -- native-backend trampolines (type-erased udata -> typed context) --
        // Only referenced on the native backend (the fio path above uses the
        // callconv(.c) trampolines); pruned on facilio.
        fn native_on_message(udata: ?*anyopaque, handle: *native_ws.WsConn, message: []const u8, is_text: bool) void {
            const settings: *WebSocketSettings = @ptrCast(@alignCast(udata.?));
            if (settings.on_message) |on_message| {
                on_message(settings.context, handle, message, is_text) catch |err| {
                    zap.Logging.on_uncaught_error("WebSocket Handler on_message", err);
                };
            }
        }
        fn native_on_open(udata: ?*anyopaque, handle: *native_ws.WsConn) void {
            const settings: *WebSocketSettings = @ptrCast(@alignCast(udata.?));
            if (settings.on_open) |on_open| {
                on_open(settings.context, handle) catch |err| {
                    zap.Logging.on_uncaught_error("WebSocket Handler on_open", err);
                };
            }
        }
        fn native_on_ready(udata: ?*anyopaque, handle: *native_ws.WsConn) void {
            const settings: *WebSocketSettings = @ptrCast(@alignCast(udata.?));
            if (settings.on_ready) |on_ready| {
                on_ready(settings.context, handle) catch |err| {
                    zap.Logging.on_uncaught_error("WebSocket Handler on_ready", err);
                };
            }
        }
        fn native_on_shutdown(udata: ?*anyopaque, handle: *native_ws.WsConn) void {
            const settings: *WebSocketSettings = @ptrCast(@alignCast(udata.?));
            if (settings.on_shutdown) |on_shutdown| {
                on_shutdown(settings.context, handle) catch |err| {
                    zap.Logging.on_uncaught_error("WebSocket Handler on_shutdown", err);
                };
            }
        }
        fn native_on_close(udata: ?*anyopaque, uuid: isize) void {
            const settings: *WebSocketSettings = @ptrCast(@alignCast(udata.?));
            if (settings.on_close) |on_close| {
                on_close(settings.context, uuid) catch |err| {
                    zap.Logging.on_uncaught_error("WebSocket Handler on_close", err);
                };
            }
        }

        pub const WebSocketError = error{
            WriteError,
            UpgradeError,
            SubscribeError,
        };

        /// Write to the websocket identified by the handle.
        pub inline fn write(handle: WsHandle, message: []const u8, is_text: bool) WebSocketError!void {
            if (engine.kind == .native) {
                engine.impl.wsWrite(handle, message, is_text) catch return error.WriteError;
            } else {
                if (fio.websocket_write(
                    handle,
                    util.str2fio(message),
                    if (is_text) 1 else 0,
                ) != 0) {
                    return error.WriteError;
                }
            }
        }

        /// The context pointer is stored in facilio's udata pointer. Use
        /// this function to turn that pointer into a pointer to your
        /// ContextType.
        pub fn udataToContext(udata: *anyopaque) *ContextType {
            return @as(*ContextType, @ptrCast(@alignCast(udata)));
        }

        /// Close the websocket connection.
        pub inline fn close(handle: WsHandle) void {
            if (engine.kind == .native) engine.impl.wsClose(handle) else fio.websocket_close(handle);
        }

        /// Settings for publishing a message in a channel.
        const PublishArgs = struct {
            channel: []const u8,
            message: []const u8,
            is_json: bool = false,
        };

        /// Publish a message in a channel.
        pub inline fn publish(args: PublishArgs) void {
            if (engine.kind == .native) {
                engine.impl.wsPublish(args.channel, args.message, args.is_json);
            } else {
                fio.fio_publish(.{
                    .channel = util.str2fio(args.channel),
                    .message = util.str2fio(args.message),
                    .is_json = if (args.is_json) 1 else 0,
                });
            }
        }

        /// Type for callback on subscription message.
        pub const SubscriptionOnMessageFn = *const fn (context: ?*ContextType, handle: WsHandle, channel: []const u8, message: []const u8) anyerror!void;

        /// Type for callback on unsubscribe message.
        pub const SubscriptionOnUnsubscribeFn = *const fn (context: ?*ContextType) anyerror!void;

        /// Settings for subscribing to a channel.
        pub const SubscribeArgs = struct {
            /// channel name
            channel: []const u8,
            /// on message callback
            on_message: ?SubscriptionOnMessageFn = null,
            /// on unsubscribe callback
            on_unsubscribe: ?SubscriptionOnUnsubscribeFn = null,
            /// this is not wrapped nicely yet
            match: types.MatchFn = null,
            /// When using direct message forwarding (no on_message callback), this indicates if
            /// messages should be sent to the client as binary blobs, which is the safest approach.
            /// By default, facil.io will test for UTF-8 data validity and send the data as text if
            /// it's a valid UTF-8. Messages above ~32Kb might be assumed to be binary rather than
            /// tested.
            force_binary: bool = false,
            /// When using direct message forwarding (no on_message callback), this indicates if
            /// messages should be sent to the client as UTF-8 text. By default, facil.io will test
            /// for UTF-8 data validity and send the data as text if it's a valid UTF-8. Messages
            /// above ~32Kb might be assumed to be binary rather than tested. force_binary has
            /// precedence over force_text.
            force_text: bool = false,
            /// your provided arbitrary context
            context: ?*ContextType = null,
        };

        /// Subscribe to a channel.
        /// Returns a subscription ID on success and 0 on failure.
        /// we copy the pointer so make sure the struct stays  valid.
        /// we need it to look up the ziggified callbacks.
        pub inline fn subscribe(handle: WsHandle, args: *SubscribeArgs) WebSocketError!usize {
            if (handle == null) return error.SubscribeError;
            if (engine.kind == .native) {
                return engine.impl.wsSubscribe(handle, .{
                    .channel = args.channel,
                    .match = @ptrCast(args.match),
                    .on_message = if (args.on_message) |_| native_sub_on_message else null,
                    .on_unsubscribe = if (args.on_unsubscribe) |_| native_sub_on_unsubscribe else null,
                    .force_text = args.force_text,
                    .force_binary = args.force_binary,
                    .udata = args,
                }) catch return error.SubscribeError;
            }
            const fio_args: fio.websocket_subscribe_s_zigcompat = .{
                .ws = handle.?,
                .channel = util.str2fio(args.channel),
                .on_message = if (args.on_message) |_| internal_subscription_on_message else null,
                .on_unsubscribe = if (args.on_unsubscribe) |_| internal_subscription_on_unsubscribe else null,
                // native StrInfo is a distinct (layout-identical) type, so the
                // callconv(.c) fn-pointer needs a reinterpret there; on facilio
                // the types are identical and it passes straight through.
                .match = if (engine.kind == .native) @ptrCast(args.match) else args.match,
                .force_binary = if (args.force_binary) 1 else 0,
                .force_text = if (args.force_text) 1 else 0,
                .udata = args,
            };
            const ret = fio.websocket_subscribe_zigcompat(fio_args);
            if (ret == 0) {
                return error.SubscribeError;
            }
            return ret;
        }

        pub fn internal_subscription_on_message(handle: WsHandle, channel: fio.fio_str_info_s, message: fio.fio_str_info_s, udata: ?*anyopaque) callconv(.c) void {
            if (udata) |p| {
                const args = @as(*SubscribeArgs, @ptrCast(@alignCast(p)));
                if (args.on_message) |on_message| {
                    on_message(args.context, handle, channel.data[0..channel.len], message.data[0..message.len]) catch |err| {
                        zap.Logging.on_uncaught_error("WebSocket Subscription on_message", err);
                    };
                }
            }
        }
        pub fn internal_subscription_on_unsubscribe(udata: ?*anyopaque) callconv(.c) void {
            if (udata) |p| {
                const args = @as(*SubscribeArgs, @ptrCast(@alignCast(p)));
                if (args.on_unsubscribe) |on_unsubscribe| {
                    on_unsubscribe(args.context) catch |err| {
                        zap.Logging.on_uncaught_error("WebSocket Subscription on_unsubscribe", err);
                    };
                }
            }
        }

        // native-backend subscription trampolines (pruned on facilio)
        fn native_sub_on_message(udata: ?*anyopaque, handle: *native_ws.WsConn, channel: []const u8, message: []const u8) void {
            const args: *SubscribeArgs = @ptrCast(@alignCast(udata.?));
            if (args.on_message) |on_message| {
                on_message(args.context, handle, channel, message) catch |err| {
                    zap.Logging.on_uncaught_error("WebSocket Subscription on_message", err);
                };
            }
        }
        fn native_sub_on_unsubscribe(udata: ?*anyopaque) void {
            const args: *SubscribeArgs = @ptrCast(@alignCast(udata.?));
            if (args.on_unsubscribe) |on_unsubscribe| {
                on_unsubscribe(args.context) catch |err| {
                    zap.Logging.on_uncaught_error("WebSocket Subscription on_unsubscribe", err);
                };
            }
        }
    };
}
