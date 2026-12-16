const std = @import("std");
const testing = std.testing;
const zmd = @import("zmd");

test "render basic CommonMark heading, emphasis, list, code, and link" {
    const alloc = testing.allocator;
    const html = try zmd.toHtml(alloc,
        \\# Hello **z-md**
        \\
        \\Visit [CommonMark](https://commonmark.org "Spec") and `code`.
        \\
        \\- one
        \\- *two*
    , .{});
    defer alloc.free(html);

    try testing.expectEqualStrings(
        \\<h1>Hello <strong>z-md</strong></h1>
        \\<p>Visit <a href="https://commonmark.org" title="Spec">CommonMark</a> and <code>code</code>.</p>
        \\<ul>
        \\<li>one</li>
        \\<li><em>two</em></li>
        \\</ul>
        \\
    , html);
}

test "safe mode omits raw HTML and javascript: links" {
    const alloc = testing.allocator;
    const html = try zmd.toHtml(alloc, "<script>alert(1)</script>\n\n[click](javascript:alert(1))", .{ .safe = true });
    defer alloc.free(html);
    try testing.expect(std.mem.indexOf(u8, html, "<script>") == null);
    try testing.expect(std.mem.indexOf(u8, html, "javascript:") == null);
}

test "safe mode blocks XSS bypasses (control chars, data:image/svg+xml) and allows raster data:" {
    const alloc = testing.allocator;
    const md =
        \\[ctrl](&#1;javascript:alert(1))
        \\[svg](data:image/svg+xml;base64,PHN2Zz4=)
        \\[png](data:image/png;base64,iVBORw0KGgo=)
        \\[webp](data:image/webp;base64,UklGRg==)
    ;
    const html = try zmd.toHtml(alloc, md, .{ .safe = true });
    defer alloc.free(html);
    try testing.expect(std.mem.indexOf(u8, html, "<a href=\"\">ctrl</a>") != null);
    try testing.expect(std.mem.indexOf(u8, html, "<a href=\"\">svg</a>") != null);
    try testing.expect(std.mem.indexOf(u8, html, "javascript:") == null);
    try testing.expect(std.mem.indexOf(u8, html, "svg+xml") == null);
    try testing.expect(std.mem.indexOf(u8, html, "data:image/png;base64,") != null);
    try testing.expect(std.mem.indexOf(u8, html, "data:image/webp;base64,") != null);
}

test "nesting depth limit rejects excessively nested blockquotes" {
    const alloc = testing.allocator;
    const depth = zmd.limits.max_nesting_depth + 20;
    const buf = try alloc.alloc(u8, depth * 2 + 1);
    defer alloc.free(buf);
    for (0..depth) |i| {
        buf[i * 2] = '>';
        buf[i * 2 + 1] = ' ';
    }
    buf[depth * 2] = 'x';
    try testing.expectError(error.DepthLimitExceeded, zmd.parse(alloc, buf));
}

test "unclosed backticks and HTML comments complete in linear time" {
    const alloc = testing.allocator;
    var list: std.ArrayListUnmanaged(u8) = .empty;
    defer list.deinit(alloc);
    for (0..5000) |_| {
        try list.appendSlice(alloc, "`a <!--b <?c ");
    }
    const html = try zmd.toHtml(alloc, list.items, .{});
    defer alloc.free(html);
    try testing.expect(html.len > 5000);
}
