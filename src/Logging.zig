//! zap's logging facilities (native Zig implementation).
//!
//! Zap uses Zig's standard logging facilities, which you can control like this:
//!
//! ```zig
//! pub const std_options: std.Options = .{
//!     // general log level
//!     .log_level = .info,
//!     .log_scope_levels = &[_]std.log.ScopeLevel{
//!         // log level specific to zap
//!         .{ .scope = .zap, .level = .debug },
//!     },
//! };
//! ```
//!
//! The `fio_log_*` API below controls the framework's own logging (startup
//! banner, request logs) and mirrors facil.io's log levels.
const Logging = @This();
const std = @import("std");

/// Logging level of zero (no logging).
pub const fio_log_level_none: c_int = 0;
/// Log fatal errors.
pub const fio_log_level_fatal: c_int = 1;
/// Log errors and fatal errors.
pub const fio_log_level_error: c_int = 2;
/// Log warnings, errors and fatal errors.
pub const fio_log_level_warning: c_int = 3;
/// Log every message (info, warnings, errors and fatal errors).
pub const fio_log_level_info: c_int = 4;
/// Log everything, including debug messages.
pub const fio_log_level_debug: c_int = 5;

// While the facil.io C backend is linked, its internal logging (request logs,
// startup banner) reads this global; write through so one knob controls both
// the C and the Zig side. Removed together with the C backend.
extern var FIO_LOG_LEVEL: c_int;

pub fn fio_set_log_level(level: c_int) void {
    FIO_LOG_LEVEL = level;
}

pub fn fio_get_log_level() c_int {
    return FIO_LOG_LEVEL;
}

pub fn fio_log_print(level: c_int, msg: [*c]const u8) void {
    if (level > fio_get_log_level()) return;
    std.debug.print("{s}\n", .{std.mem.span(msg orelse return)});
}

fn logPrefixed(level: c_int, comptime prefix: []const u8, msg: [*c]const u8) void {
    if (level > fio_get_log_level()) return;
    std.debug.print(prefix ++ "{s}\n", .{std.mem.span(msg orelse return)});
}

pub fn fio_log_debug(msg: [*c]const u8) void {
    logPrefixed(fio_log_level_debug, "DEBUG: ", msg);
}
pub fn fio_log_info(msg: [*c]const u8) void {
    logPrefixed(fio_log_level_info, "INFO: ", msg);
}
pub fn fio_log_warning(msg: [*c]const u8) void {
    logPrefixed(fio_log_level_warning, "WARNING: ", msg);
}
pub fn fio_log_error(msg: [*c]const u8) void {
    logPrefixed(fio_log_level_error, "ERROR: ", msg);
}
pub fn fio_log_fatal(msg: [*c]const u8) void {
    logPrefixed(fio_log_level_fatal, "FATAL: ", msg);
}

/// Error reporting of last resort
pub fn on_uncaught_error(comptime domain: []const u8, err: anyerror) void {
    const log = std.log.scoped(.zap);
    log.err(domain ++ " : {}", .{err});
}
