//! The engine seam: selects the HTTP backend at comptime via the
//! `-Dzap-backend=facilio|native` build option.
//!
//! Everything in zap that talks to the underlying HTTP machinery goes through
//! `engine.impl` — the public API (Request, HttpListener, WebSockets, ...)
//! never calls facil.io directly. This is the switch point for the
//! native-backend migration (see doc/native-backend.md).
const build_options = @import("zap_build_options");

pub const Kind = enum { facilio, native };

pub const kind: Kind = switch (build_options.backend) {
    .facilio => .facilio,
    .native => .native,
};

pub const impl = switch (kind) {
    .facilio => @import("engine/facil_backend.zig"),
    .native => @import("engine/native_backend.zig"),
};

/// The per-request handle stored in `Request.h`.
/// facilio: `[*c]fio.http_s` — native: a pointer to the native request data.
pub const RequestHandle = impl.RequestHandle;

/// Backend handle passed to the public on_finish callback.
pub const FinishHandle = impl.FinishHandle;

comptime {
    // interface conformance: the selected backend must expose the full decl
    // set (decl *presence* only — bodies are analyzed lazily, so the native
    // stub passes this check and only errors when actually used)
    const required = [_][]const u8{
        "RequestHandle",  "FinishHandle",           "Callbacks",
        "getPath",        "getQuery",               "getBody",
        "getMethod",      "getStatus",              "setStatus",
        "sendBody",       "setHeader",              "setCookie",
        "sendFile",       "setContentTypeFromPath", "getHeader",
        "getHeaderCommon", "headersToOwnedList",    "parseBody",
        "parseQuery",     "parseCookies",           "getParamCount",
        "getCookiesCount", "getParamStr",           "getCookieStr",
        "parametersToOwnedList", "parametersToOwnedStrList",
        "cookiesToOwnedList",    "cookiesToOwnedStrList",
        "listen",         "start",                  "stop",
        "mimetypeRegister", "mimetypeFind",         "mimetypeClear",
    };
    for (required) |name| {
        if (!@hasDecl(impl, name))
            @compileError("zap engine backend '" ++ @tagName(kind) ++ "' is missing decl: " ++ name);
    }
}
