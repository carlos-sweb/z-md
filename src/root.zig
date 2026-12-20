//! z-md: Pure-Zig 0.17 CommonMark 0.31.2 parser, AST, and HTML5 renderer.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const ast = @import("ast.zig");
pub const limits = @import("limits.zig");
pub const entities = @import("entities.zig");
pub const blocks = @import("blocks.zig");
pub const inlines = @import("inlines.zig");
pub const renderer = @import("renderer.zig");

pub const Document = ast.Document;
pub const Node = ast.Node;
pub const NodeKind = ast.NodeKind;
pub const ListType = ast.ListType;
pub const ParseError = ast.ParseError;
pub const RenderOptions = renderer.RenderOptions;

pub const version = "1.0.0";
pub const abi_version: u32 = 1;

pub fn parse(backing_alloc: Allocator, input: []const u8) ParseError!Document {
    if (input.len > limits.max_input_bytes) return error.InputTooLarge;
    var doc = try Document.init(backing_alloc);
    errdefer doc.deinit();

    var scratch_arena = std.heap.ArenaAllocator.init(backing_alloc);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    try blocks.BlockParser.parse(&doc, scratch, input);
    try inlines.processInlines(&doc, scratch);
    return doc;
}

pub fn toHtml(backing_alloc: Allocator, input: []const u8, opts: RenderOptions) ![]u8 {
    var doc = try parse(backing_alloc, input);
    defer doc.deinit();
    return renderer.renderHtml(backing_alloc, &doc, opts);
}
