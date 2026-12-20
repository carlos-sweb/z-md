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

test "multiple link reference definitions with 1-3 spaces indentation (CommonMark §4.7)" {
    const alloc = testing.allocator;

    // 1, 2, and 3 spaces of leading indentation in the same paragraph followed by text
    const md =
        \\   [a]: /a "Title A"
        \\  [b]: /b
        \\ [c]: /c
        \\[a] [b] [c]
    ;
    const html = try zmd.toHtml(alloc, md, .{});
    defer alloc.free(html);
    try testing.expectEqualStrings(
        "<p><a href=\"/a\" title=\"Title A\">a</a> <a href=\"/b\">b</a> <a href=\"/c\">c</a></p>\n",
        html,
    );

    // 4 spaces of indentation at block start is an indented code block, NOT a link ref def (§4.7 Ex 211)
    const md4 =
        \\    [d]: /d
        \\
        \\[d]
    ;
    const html4 = try zmd.toHtml(alloc, md4, .{});
    defer alloc.free(html4);
    try testing.expectEqualStrings(
        "<pre><code>[d]: /d\n</code></pre>\n<p>[d]</p>\n",
        html4,
    );
}

test "entities table has only semicolon-terminated entries in strict lexicographical order" {
    const entries = zmd.entities.entities_table.entries;
    try testing.expect(entries.len > 2000);
    for (entries, 0..) |entry, i| {
        try testing.expect(entry.name.len > 0 and entry.name[entry.name.len - 1] == ';');
        if (i > 0) {
            try testing.expectEqual(std.math.Order.lt, std.mem.order(u8, entries[i - 1].name, entry.name));
        }
    }
    // Semicolon-terminated entities decode; legacy without semicolon does not
    try testing.expect(zmd.entities.decodeEntity("&amp;") != null);
    try testing.expect(zmd.entities.decodeEntity("&AElig;") != null);
    try testing.expect(zmd.entities.decodeEntity("&amp") == null);
    try testing.expect(zmd.entities.decodeEntity("&AElig") == null);
}

test "structured Diagnostic reports code, line, column, offset on depth limit" {
    const alloc = testing.allocator;

    // 1. Valid Markdown clears diagnostic
    var ok_diag = zmd.Diagnostic{ .code = .depth_limit_exceeded, .line = 9, .column = 3, .offset = 20 };
    const ok_html = try zmd.toHtmlWithDiagnostic(alloc, "# Hi\n", .{}, &ok_diag);
    defer alloc.free(ok_html);
    try testing.expectEqual(zmd.ErrorCode.ok, ok_diag.code);
    try testing.expectEqual(@as(u32, 0), ok_diag.line);

    // 2. Excessively nested blockquotes on line 3 -> DEPTH_LIMIT_EXCEEDED with exact line & offset
    const prefix = "# Title\n\n";
    const depth = zmd.limits.max_nesting_depth + 20;
    const buf = try alloc.alloc(u8, prefix.len + depth * 2 + 1);
    defer alloc.free(buf);
    @memcpy(buf[0..prefix.len], prefix);
    for (0..depth) |i| {
        buf[prefix.len + i * 2] = '>';
        buf[prefix.len + i * 2 + 1] = ' ';
    }
    buf[prefix.len + depth * 2] = 'x';

    var d1: zmd.Diagnostic = .{};
    try testing.expectError(error.DepthLimitExceeded, zmd.parseWithDiagnostic(alloc, buf, &d1));
    try testing.expectEqual(zmd.ErrorCode.depth_limit_exceeded, d1.code);
    try testing.expectEqualStrings("DEPTH_LIMIT_EXCEEDED", zmd.diagnostic.codeName(d1.code));
    try testing.expectEqual(@as(u32, 3), d1.line);
    try testing.expect(d1.column >= 1);
    try testing.expect(d1.offset >= prefix.len);

    var msg_buf: [256]u8 = undefined;
    const msg = zmd.diagnostic.formatMessage(&msg_buf, d1);
    try testing.expect(std.mem.indexOf(u8, msg, "Markdown [DEPTH_LIMIT_EXCEEDED] at 3:") != null);
}
