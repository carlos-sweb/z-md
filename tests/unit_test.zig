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
