//! Native HTTP/1.1 backend modules (umbrella import).
pub const parser = @import("parser.zig");
pub const request_data = @import("request_data.zig");
pub const response = @import("response.zig");
