//! Structured error codes and cold-path diagnostic formatting for z-md.
const std = @import("std");
const ast = @import("ast.zig");
const renderer = @import("renderer.zig");

/// Stable C-ABI v1 error codes (`0 = OK`, `1..5 = ZMD_ERR_*`).
pub const ErrorCode = enum(u32) {
    ok = 0,
    input_too_large = 1,
    node_limit_exceeded = 2,
    depth_limit_exceeded = 3,
    out_of_memory = 4,
    invalid_argument = 5,
};

/// Structured error diagnostic populated only when parsing or rendering fails.
/// Block-phase limit errors report 1-based `line`/`column` and 0-based `offset`;
/// `input_too_large` reports `offset = limits.max_input_bytes` with `line = 0, column = 0`;
/// inline/render/OOM/FFI errors report `line = 0, column = 0, offset = 0`.
pub const Diagnostic = struct {
    code: ErrorCode = .ok,
    offset: usize = 0,
    line: u32 = 0,
    column: u32 = 0,
};

pub fn parseErrorToCode(err: ast.ParseError) ErrorCode {
    return switch (err) {
        error.InputTooLarge => .input_too_large,
        error.NodeLimitExceeded => .node_limit_exceeded,
        error.DepthLimitExceeded => .depth_limit_exceeded,
        error.OutOfMemory => .out_of_memory,
    };
}

pub fn renderErrorToCode(err: renderer.RenderError) ErrorCode {
    return switch (err) {
        error.DepthLimitExceeded => .depth_limit_exceeded,
        error.OutOfMemory => .out_of_memory,
    };
}

pub fn codeFromU32(raw: u32) ?ErrorCode {
    if (raw > @backingInt(ErrorCode.invalid_argument)) return null;
    return @fromBackingInt(raw);
}

pub fn codeName(code: ErrorCode) [:0]const u8 {
    return switch (code) {
        .ok => "OK",
        .input_too_large => "INPUT_TOO_LARGE",
        .node_limit_exceeded => "NODE_LIMIT_EXCEEDED",
        .depth_limit_exceeded => "DEPTH_LIMIT_EXCEEDED",
        .out_of_memory => "OUT_OF_MEMORY",
        .invalid_argument => "INVALID_ARGUMENT",
    };
}

pub fn codeMessage(code: ErrorCode) [:0]const u8 {
    return switch (code) {
        .ok => "",
        .input_too_large => "Markdown input exceeds maximum allowed size",
        .node_limit_exceeded => "maximum Markdown AST node count exceeded",
        .depth_limit_exceeded => "maximum Markdown nesting depth exceeded",
        .out_of_memory => "out of memory",
        .invalid_argument => "invalid null pointer or document argument",
    };
}

/// Formats a human-readable, NUL-terminated diagnostic message into `buf` without heap allocation.
pub fn formatMessage(buf: []u8, diag: Diagnostic) [:0]const u8 {
    if (buf.len == 0) return "";
    if (diag.code == .ok) {
        buf[0] = 0;
        return buf[0..0 :0];
    }
    const name = codeName(diag.code);
    const reason = codeMessage(diag.code);
    const limit = buf.len - 1;
    const written = if (diag.line > 0)
        std.fmt.bufPrint(buf[0..limit], "Markdown [{s}] at {d}:{d}: {s}", .{
            name, diag.line, diag.column, reason,
        })
    else
        std.fmt.bufPrint(buf[0..limit], "Markdown [{s}]: {s}", .{
            name, reason,
        });
    if (written) |s| {
        buf[s.len] = 0;
        return buf[0..s.len :0];
    } else |_| {
        const copy_len = @min(reason.len, limit);
        @memcpy(buf[0..copy_len], reason[0..copy_len]);
        buf[copy_len] = 0;
        return buf[0..copy_len :0];
    }
}
