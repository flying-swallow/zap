//! Mustache templating for Zap.
//!
//! Thin compatibility shim over the pure-Zig `mustache` package
//! (https://github.com/flying-swallow/mustache), a port of the mustache engine
//! from facil.io. It preserves Zap's historical API — `fromData`/`fromFile`,
//! then `build(data)` returning a `BuildResult` with `.str()`/`.deinit()` — so
//! callers don't need to thread an allocator through themselves.
const std = @import("std");
const mustache = @import("mustache");

const Mustache = @This();

/// libc is already linked in (via facil.io), so `c_allocator` is available and
/// captured here to keep the historical allocator-free public API.
const gpa = std.heap.c_allocator;

/// Handle to the underlying pure-Zig mustache template.
inner: mustache.Mustache,

/// Errors that can occur while loading/compiling a template.
pub const Error = mustache.Mustache.Error;

/// Load arguments used when creating a new Mustache instance.
pub const LoadArgs = struct {
    /// Filename. This enables partial templates on filesystem.
    filename: ?[]const u8 = null,

    /// String data. Should be used if no filename is specified.
    data: ?[]const u8 = null,
};

/// Create a new `Mustache` instance; `deinit()` should be called to free
/// the object after usage.
pub fn init(load_args: LoadArgs) Error!Mustache {
    if (load_args.filename) |filename| {
        // The io is only needed while the template (and any filesystem partials)
        // is compiled, so a temporary threaded io scoped to init suffices.
        var threaded: std.Io.Threaded = .init(gpa, .{});
        defer threaded.deinit();
        return .{ .inner = try mustache.Mustache.init(gpa, .{
            .io = threaded.io(),
            .filename = filename,
            .data = load_args.data,
        }) };
    }
    return .{ .inner = try mustache.Mustache.fromData(gpa, load_args.data.?) };
}

/// Convenience function to create a new `Mustache` instance with in-memory data loaded;
/// `deinit()` should be called to free the object after usage..
pub fn fromData(data: []const u8) Error!Mustache {
    return Mustache.init(.{ .data = data });
}

/// Convenience function to create a new `Mustache` instance with file-based data loaded;
/// `deinit()` should be called to free the object after usage..
pub fn fromFile(filename: []const u8) Error!Mustache {
    return Mustache.init(.{ .filename = filename });
}

/// Free the data backing a `Mustache` instance.
pub fn deinit(self: *Mustache) void {
    self.inner.deinit();
}

/// The result from calling `build`.
pub const BuildResult = struct {
    /// The rendered template, owned by this result, or `null` if rendering failed.
    result: ?[]const u8 = null,

    /// Free the data backing a `BuildResult` instance.
    pub fn deinit(m: *const BuildResult) void {
        if (m.result) |s| gpa.free(s);
    }

    /// Retrieve a string representation of the built template.
    pub fn str(m: *const BuildResult) ?[]const u8 {
        return m.result;
    }
};

/// Build the Mustache template; `deinit()` should be called on the build
/// result to free the data. On failure, `str()` returns `null`.
pub fn build(self: *Mustache, data: anytype) BuildResult {
    return .{ .result = self.inner.build(gpa, data) catch null };
}
