//! The native (pure Zig) engine backend.
//!
//! NOT IMPLEMENTED YET — this stub exists so `-Dzap-backend=native` is wired
//! through the build; every decl fails with a clear message when referenced.
//! The real implementation lands with the reactor + HTTP/1.1 core
//! (see doc/native-backend.md).
const stub_msg = "zap: the native backend (-Dzap-backend=native) is not implemented yet; build with -Dzap-backend=facilio (the default)";

pub const RequestHandle = @compileError(stub_msg);
pub const FinishHandle = @compileError(stub_msg);
pub const Callbacks = @compileError(stub_msg);

pub const getPath = @compileError(stub_msg);
pub const getQuery = @compileError(stub_msg);
pub const getBody = @compileError(stub_msg);
pub const getMethod = @compileError(stub_msg);
pub const getStatus = @compileError(stub_msg);
pub const setStatus = @compileError(stub_msg);
pub const sendBody = @compileError(stub_msg);
pub const setHeader = @compileError(stub_msg);
pub const setCookie = @compileError(stub_msg);
pub const sendFile = @compileError(stub_msg);
pub const setContentTypeFromPath = @compileError(stub_msg);
pub const getHeader = @compileError(stub_msg);
pub const getHeaderCommon = @compileError(stub_msg);
pub const headersToOwnedList = @compileError(stub_msg);
pub const parseBody = @compileError(stub_msg);
pub const parseQuery = @compileError(stub_msg);
pub const parseCookies = @compileError(stub_msg);
pub const getParamCount = @compileError(stub_msg);
pub const getCookiesCount = @compileError(stub_msg);
pub const getParamStr = @compileError(stub_msg);
pub const getCookieStr = @compileError(stub_msg);
pub const parametersToOwnedList = @compileError(stub_msg);
pub const parametersToOwnedStrList = @compileError(stub_msg);
pub const cookiesToOwnedList = @compileError(stub_msg);
pub const cookiesToOwnedStrList = @compileError(stub_msg);
pub const listen = @compileError(stub_msg);
pub const start = @compileError(stub_msg);
pub const stop = @compileError(stub_msg);
pub const mimetypeRegister = @compileError(stub_msg);
pub const mimetypeFind = @compileError(stub_msg);
pub const mimetypeClear = @compileError(stub_msg);
