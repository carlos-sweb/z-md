//! z-md: Pure-Zig 0.17 CommonMark 0.31.2 parser, AST, and HTML5 renderer.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const ast = @import("ast.zig");
pub const limits = @import("limits.zig");
pub const entities = @import("entities.zig");
pub const diagnostic = @import("diagnostic.zig");
pub const blocks = @import("blocks.zig");
pub const inlines = @import("inlines.zig");
pub const renderer = @import("renderer.zig");

pub const Document = ast.Document;
pub const Node = ast.Node;
pub const NodeKind = ast.NodeKind;
pub const ListType = ast.ListType;
pub const ParseError = ast.ParseError;
pub const RenderError = renderer.RenderError;
pub const RenderOptions = renderer.RenderOptions;
pub const Diagnostic = diagnostic.Diagnostic;
pub const ErrorCode = diagnostic.ErrorCode;

pub const parseErrorToCode = diagnostic.parseErrorToCode;
pub const renderErrorToCode = diagnostic.renderErrorToCode;

pub const version = "1.0.1";
pub const abi_version: u32 = 1;

pub fn parse(backing_alloc: Allocator, input: []const u8) ParseError!Document {
    return parseWithDiagnostic(backing_alloc, input, null);
}

pub fn parseWithDiagnostic(
    backing_alloc: Allocator,
    input: []const u8,
    diag: ?*Diagnostic,
) ParseError!Document {
    if (diag) |d| d.* = .{};
    if (input.len > limits.max_input_bytes) {
        if (diag) |d| d.* = .{ .code = .input_too_large, .offset = limits.max_input_bytes };
        return error.InputTooLarge;
    }
    var doc = Document.init(backing_alloc) catch |err| {
        if (diag) |d| d.* = .{ .code = diagnostic.parseErrorToCode(err) };
        return err;
    };
    errdefer doc.deinit();

    var scratch_arena = std.heap.ArenaAllocator.init(backing_alloc);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    try blocks.BlockParser.parseWithDiagnostic(&doc, scratch, input, diag);
    inlines.processInlines(&doc, scratch) catch |err| {
        if (diag) |d| d.* = .{ .code = diagnostic.parseErrorToCode(err) };
        return err;
    };
    return doc;
}

pub fn toHtml(backing_alloc: Allocator, input: []const u8, opts: RenderOptions) ![]u8 {
    return toHtmlWithDiagnostic(backing_alloc, input, opts, null);
}

pub fn toHtmlWithDiagnostic(
    backing_alloc: Allocator,
    input: []const u8,
    opts: RenderOptions,
    diag: ?*Diagnostic,
) ![]u8 {
    var doc = try parseWithDiagnostic(backing_alloc, input, diag);
    defer doc.deinit();
    return renderer.renderHtml(backing_alloc, &doc, opts) catch |err| {
        if (diag) |d| d.* = .{ .code = diagnostic.renderErrorToCode(err) };
        return err;
    };
}
