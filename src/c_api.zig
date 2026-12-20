//! Zero-libc C-ABI v1 for libzmd (hardened FFI boundary).
const std = @import("std");
const zmd = @import("root.zig");

const alloc = std.heap.smp_allocator;

pub const ZMdStr = extern struct {
    ptr: ?[*]const u8,
    len: usize,
};

const empty_str: ZMdStr = .{ .ptr = "", .len = 0 };
const null_str: ZMdStr = .{ .ptr = null, .len = 0 };
const INVALID_KIND: u32 = std.math.maxInt(u32);

fn toStr(s: []const u8) ZMdStr {
    return if (s.len == 0) empty_str else .{ .ptr = s.ptr, .len = s.len };
}

pub export fn zmd_abi_version() callconv(.c) u32 {
    return zmd.abi_version;
}

pub export fn zmd_version() callconv(.c) [*:0]const u8 {
    return zmd.version;
}

pub export fn zmd_to_html(input: ?[*]const u8, input_len: usize, safe_mode: bool) callconv(.c) ZMdStr {
    if (input == null and input_len > 0) return null_str;
    const slice: []const u8 = if (input) |p| p[0..input_len] else "";
    const html = zmd.toHtml(alloc, slice, .{ .safe = safe_mode }) catch return null_str;
    if (html.len == 0) {
        alloc.free(html);
        return empty_str;
    }
    return .{ .ptr = html.ptr, .len = html.len };
}

pub export fn zmd_string_free(s: ZMdStr) callconv(.c) void {
    const p = s.ptr orelse return;
    if (s.len == 0) return;
    alloc.free(p[0..s.len]);
}

pub export fn zmd_parse(input: ?[*]const u8, input_len: usize) callconv(.c) ?*zmd.Document {
    if (input == null and input_len > 0) return null;
    const slice: []const u8 = if (input) |p| p[0..input_len] else "";
    const doc_ptr = alloc.create(zmd.Document) catch return null;
    doc_ptr.* = zmd.parse(alloc, slice) catch {
        alloc.destroy(doc_ptr);
        return null;
    };
    return doc_ptr;
}

pub export fn zmd_free(doc: ?*zmd.Document) callconv(.c) void {
    const d = doc orelse return;
    d.deinit();
    alloc.destroy(d);
}

pub export fn zmd_doc_to_html(doc: ?*const zmd.Document, safe_mode: bool) callconv(.c) ZMdStr {
    const d = doc orelse return null_str;
    const html = zmd.renderer.renderHtml(alloc, d, .{ .safe = safe_mode }) catch return null_str;
    if (html.len == 0) {
        alloc.free(html);
        return empty_str;
    }
    return .{ .ptr = html.ptr, .len = html.len };
}

pub export fn zmd_doc_root(doc: ?*const zmd.Document) callconv(.c) ?*const zmd.Node {
    const d = doc orelse return null;
    return d.root;
}

pub export fn zmd_node_kind(node: ?*const zmd.Node) callconv(.c) u32 {
    const n = node orelse return INVALID_KIND;
    return @backingInt(n.kind);
}

pub export fn zmd_node_first_child(node: ?*const zmd.Node) callconv(.c) ?*const zmd.Node {
    const n = node orelse return null;
    return n.first_child;
}

pub export fn zmd_node_next(node: ?*const zmd.Node) callconv(.c) ?*const zmd.Node {
    const n = node orelse return null;
    return n.next;
}

pub export fn zmd_node_literal(node: ?*const zmd.Node) callconv(.c) ZMdStr {
    const n = node orelse return empty_str;
    return toStr(n.literal.items);
}

pub export fn zmd_node_url(node: ?*const zmd.Node) callconv(.c) ZMdStr {
    const n = node orelse return empty_str;
    return switch (n.kind) {
        .link, .image => toStr(n.data.link.url),
        else => empty_str,
    };
}

pub export fn zmd_node_title(node: ?*const zmd.Node) callconv(.c) ZMdStr {
    const n = node orelse return empty_str;
    return switch (n.kind) {
        .link, .image => toStr(n.data.link.title),
        else => empty_str,
    };
}

pub export fn zmd_node_info(node: ?*const zmd.Node) callconv(.c) ZMdStr {
    const n = node orelse return empty_str;
    return switch (n.kind) {
        .code_block => toStr(n.data.code_block.info),
        else => empty_str,
    };
}

pub export fn zmd_node_heading_level(node: ?*const zmd.Node) callconv(.c) u8 {
    const n = node orelse return 0;
    return if (n.kind == .heading) n.data.heading_level else 0;
}

pub export fn zmd_node_list_ordered(node: ?*const zmd.Node) callconv(.c) bool {
    const n = node orelse return false;
    return switch (n.kind) {
        .list, .item => n.data.list.list_type == .ordered,
        else => false,
    };
}

pub export fn zmd_node_list_tight(node: ?*const zmd.Node) callconv(.c) bool {
    const n = node orelse return false;
    return switch (n.kind) {
        .list, .item => n.data.list.tight,
        else => false,
    };
}

pub export fn zmd_node_list_start(node: ?*const zmd.Node) callconv(.c) u32 {
    const n = node orelse return 1;
    return switch (n.kind) {
        .list, .item => n.data.list.start,
        else => 1,
    };
}

test "C-ABI: null_str on error vs empty_str on valid empty HTML and INVALID_KIND" {
    const testing = std.testing;

    try testing.expectEqual(@as(u32, 1), zmd_abi_version());
    try testing.expectEqual(@as(u32, 0xFFFFFFFF), zmd_node_kind(null));

    // Invalid FFI input: ptr == null with len > 0 -> null_str (ptr == null)
    const bad = zmd_to_html(null, 10, false);
    try testing.expect(bad.ptr == null);
    try testing.expectEqual(@as(usize, 0), bad.len);
    zmd_string_free(bad);

    // Parse error (excessive nesting depth) -> null_str (ptr == null)
    const depth = zmd.limits.max_nesting_depth + 20;
    const deep = try testing.allocator.alloc(u8, depth * 2 + 1);
    defer testing.allocator.free(deep);
    for (0..depth) |i| {
        deep[i * 2] = '>';
        deep[i * 2 + 1] = ' ';
    }
    deep[depth * 2] = 'x';
    const err_html = zmd_to_html(deep.ptr, deep.len, false);
    try testing.expect(err_html.ptr == null);
    try testing.expectEqual(@as(usize, 0), err_html.len);

    // Valid empty input -> empty_str (ptr != null, len == 0)
    const empty1 = zmd_to_html("", 0, false);
    try testing.expect(empty1.ptr != null);
    try testing.expectEqual(@as(usize, 0), empty1.len);
    zmd_string_free(empty1);

    const empty2 = zmd_to_html(null, 0, false);
    try testing.expect(empty2.ptr != null);
    try testing.expectEqual(@as(usize, 0), empty2.len);
    zmd_string_free(empty2);

    // zmd_doc_to_html(null, ...) -> null_str (ptr == null)
    const bad_doc_html = zmd_doc_to_html(null, false);
    try testing.expect(bad_doc_html.ptr == null);
    try testing.expectEqual(@as(usize, 0), bad_doc_html.len);

    // zmd_doc_to_html on valid empty document -> empty_str (ptr != null, len == 0)
    const empty_doc = zmd_parse("", 0) orelse return error.UnexpectedNull;
    defer zmd_free(empty_doc);
    try testing.expectEqual(@as(u32, @backingInt(zmd.NodeKind.document)), zmd_node_kind(zmd_doc_root(empty_doc)));
    const empty_doc_html = zmd_doc_to_html(empty_doc, false);
    try testing.expect(empty_doc_html.ptr != null);
    try testing.expectEqual(@as(usize, 0), empty_doc_html.len);
    zmd_string_free(empty_doc_html);
}
