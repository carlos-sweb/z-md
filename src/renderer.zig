//! Exact CommonMark 0.31.2 HTML5 Renderer.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");

pub const RenderOptions = struct {
    /// If true, strips raw HTML blocks/inlines and unsafe link protocols (javascript:, vbscript:, data:).
    safe: bool = false,
};

pub fn renderHtml(alloc: Allocator, doc: *const ast.Document, opts: RenderOptions) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    try renderChildren(alloc, &out, doc.root, opts, false);
    return try out.toOwnedSlice(alloc);
}

fn ensureNewline(alloc: Allocator, out: *std.ArrayListUnmanaged(u8)) !void {
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') {
        try out.append(alloc, '\n');
    }
}

fn renderChildren(
    alloc: Allocator,
    out: *std.ArrayListUnmanaged(u8),
    parent: *const ast.Node,
    opts: RenderOptions,
    tight_item: bool,
) Allocator.Error!void {
    var cur = parent.first_child;
    while (cur) |child| : (cur = child.next) {
        try renderNode(alloc, out, child, opts, tight_item);
    }
}

fn renderNode(
    alloc: Allocator,
    out: *std.ArrayListUnmanaged(u8),
    node: *const ast.Node,
    opts: RenderOptions,
    tight_item: bool,
) Allocator.Error!void {
    switch (node.kind) {
        .document => try renderChildren(alloc, out, node, opts, false),
        .block_quote => {
            try ensureNewline(alloc, out);
            try out.appendSlice(alloc, "<blockquote>\n");
            try renderChildren(alloc, out, node, opts, false);
            try ensureNewline(alloc, out);
            try out.appendSlice(alloc, "</blockquote>\n");
        },
        .list => {
            try ensureNewline(alloc, out);
            if (node.list_type == .bullet) {
                try out.appendSlice(alloc, "<ul>\n");
            } else if (node.list_start == 1) {
                try out.appendSlice(alloc, "<ol>\n");
            } else {
                var buf: [32]u8 = undefined;
                const tag = std.fmt.bufPrint(&buf, "<ol start=\"{d}\">\n", .{node.list_start}) catch unreachable;
                try out.appendSlice(alloc, tag);
            }
            try renderChildren(alloc, out, node, opts, node.list_tight);
            try ensureNewline(alloc, out);
            try out.appendSlice(alloc, if (node.list_type == .bullet) "</ul>\n" else "</ol>\n");
        },
        .item => {
            try ensureNewline(alloc, out);
            try out.appendSlice(alloc, "<li>");
            if (node.first_child != null and !(tight_item and node.first_child.?.kind == .paragraph)) {
                try out.append(alloc, '\n');
            }
            try renderChildren(alloc, out, node, opts, tight_item);
            if (node.last_child != null and !(tight_item and node.last_child.?.kind == .paragraph)) {
                try ensureNewline(alloc, out);
            }
            try out.appendSlice(alloc, "</li>\n");
        },
        .thematic_break => {
            try ensureNewline(alloc, out);
            try out.appendSlice(alloc, "<hr />\n");
        },
        .heading => {
            try ensureNewline(alloc, out);
            const lvl = std.math.clamp(node.heading_level, 1, 6);
            try out.appendSlice(alloc, "<h");
            try out.append(alloc, '0' + lvl);
            try out.append(alloc, '>');
            try renderChildren(alloc, out, node, opts, false);
            try out.appendSlice(alloc, "</h");
            try out.append(alloc, '0' + lvl);
            try out.appendSlice(alloc, ">\n");
        },
        .code_block => {
            try ensureNewline(alloc, out);
            try out.appendSlice(alloc, "<pre><code");
            if (node.info.len > 0) {
                // First whitespace-delimited word of info string
                var end: usize = 0;
                while (end < node.info.len and node.info[end] != ' ' and node.info[end] != '\t') : (end += 1) {}
                if (end > 0) {
                    try out.appendSlice(alloc, " class=\"language-");
                    try escapeHtml(alloc, out, node.info[0..end]);
                    try out.append(alloc, '"');
                }
            }
            try out.append(alloc, '>');
            try escapeHtml(alloc, out, node.literal.items);
            try out.appendSlice(alloc, "</code></pre>\n");
        },
        .html_block => {
            try ensureNewline(alloc, out);
            if (opts.safe) {
                try out.appendSlice(alloc, "<!-- raw HTML omitted -->\n");
            } else {
                try out.appendSlice(alloc, node.literal.items);
            }
        },
        .paragraph => {
            if (tight_item) {
                if (node.prev != null) try ensureNewline(alloc, out);
                try renderChildren(alloc, out, node, opts, false);
                if (node.next != null) try out.append(alloc, '\n');
            } else {
                try ensureNewline(alloc, out);
                try out.appendSlice(alloc, "<p>");
                try renderChildren(alloc, out, node, opts, false);
                try out.appendSlice(alloc, "</p>\n");
            }
        },
        .text => try escapeHtml(alloc, out, node.literal.items),
        .softbreak => try out.append(alloc, '\n'),
        .linebreak => try out.appendSlice(alloc, "<br />\n"),
        .code => {
            try out.appendSlice(alloc, "<code>");
            try escapeHtml(alloc, out, node.literal.items);
            try out.appendSlice(alloc, "</code>");
        },
        .html_inline => {
            if (opts.safe) {
                try out.appendSlice(alloc, "<!-- raw HTML omitted -->");
            } else {
                try out.appendSlice(alloc, node.literal.items);
            }
        },
        .emph => {
            try out.appendSlice(alloc, "<em>");
            try renderChildren(alloc, out, node, opts, false);
            try out.appendSlice(alloc, "</em>");
        },
        .strong => {
            try out.appendSlice(alloc, "<strong>");
            try renderChildren(alloc, out, node, opts, false);
            try out.appendSlice(alloc, "</strong>");
        },
        .link => {
            try out.appendSlice(alloc, "<a href=\"");
            if (!(opts.safe and isUnsafeUrl(node.url))) {
                try escapeUrl(alloc, out, node.url);
            }
            try out.append(alloc, '"');
            if (node.title.len > 0) {
                try out.appendSlice(alloc, " title=\"");
                try escapeHtml(alloc, out, node.title);
                try out.append(alloc, '"');
            }
            try out.append(alloc, '>');
            try renderChildren(alloc, out, node, opts, false);
            try out.appendSlice(alloc, "</a>");
        },
        .image => {
            try out.appendSlice(alloc, "<img src=\"");
            if (!(opts.safe and isUnsafeUrl(node.url))) {
                try escapeUrl(alloc, out, node.url);
            }
            try out.appendSlice(alloc, "\" alt=\"");
            try renderAltText(alloc, out, node);
            try out.append(alloc, '"');
            if (node.title.len > 0) {
                try out.appendSlice(alloc, " title=\"");
                try escapeHtml(alloc, out, node.title);
                try out.append(alloc, '"');
            }
            try out.appendSlice(alloc, " />");
        },
    }
}

fn renderAltText(alloc: Allocator, out: *std.ArrayListUnmanaged(u8), node: *const ast.Node) Allocator.Error!void {
    var cur = node.first_child;
    while (cur) |c| : (cur = c.next) {
        switch (c.kind) {
            .text, .code => try escapeHtml(alloc, out, c.literal.items),
            .softbreak, .linebreak => try out.append(alloc, '\n'),
            else => try renderAltText(alloc, out, c),
        }
    }
}

fn escapeHtml(alloc: Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '&' => try out.appendSlice(alloc, "&amp;"),
            '<' => try out.appendSlice(alloc, "&lt;"),
            '>' => try out.appendSlice(alloc, "&gt;"),
            '"' => try out.appendSlice(alloc, "&quot;"),
            else => try out.append(alloc, c),
        }
    }
}

/// CommonMark URL percent-encoding + `&` HTML entity escaping (matching cmark).
fn escapeUrl(alloc: Allocator, out: *std.ArrayListUnmanaged(u8), url: []const u8) !void {
    const hex = "0123456789ABCDEF";
    var i: usize = 0;
    while (i < url.len) : (i += 1) {
        const c = url[i];
        if (c == '&') {
            try out.appendSlice(alloc, "&amp;");
        } else if (c == '\'') {
            try out.appendSlice(alloc, "%27");
        } else if (c == '%' and i + 2 < url.len and std.ascii.isHex(url[i + 1]) and std.ascii.isHex(url[i + 2])) {
            // Preserve existing valid percent-encoding
            try out.appendSlice(alloc, url[i .. i + 3]);
            i += 2;
        } else if (isUrlSafeByte(c)) {
            try out.append(alloc, c);
        } else {
            try out.append(alloc, '%');
            try out.append(alloc, hex[c >> 4]);
            try out.append(alloc, hex[c & 0x0F]);
        }
    }
}

inline fn isUrlSafeByte(c: u8) bool {
    if (std.ascii.isAlphanumeric(c)) return true;
    return switch (c) {
        '-', '_', '.', '!', '~', '*', '(', ')', ';', '/', '?', ':', '@', '=', '+', '$', ',', '#' => true,
        else => false,
    };
}

fn isUnsafeUrl(url: []const u8) bool {
    const trimmed = std.mem.trimStart(u8, url, " \t\n\r");
    return startsWithCI(trimmed, "javascript:") or
        startsWithCI(trimmed, "vbscript:") or
        startsWithCI(trimmed, "file:") or
        (startsWithCI(trimmed, "data:") and !startsWithCI(trimmed, "data:image/"));
}

fn startsWithCI(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}
