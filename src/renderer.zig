//! Exact CommonMark 0.31.2 HTML5 Renderer (chunked escaping + depth limit + hardened safe mode).
const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const limits = @import("limits.zig");

pub const RenderError = error{
    DepthLimitExceeded,
    OutOfMemory,
};

pub const RenderOptions = struct {
    /// If true, strips raw HTML blocks/inlines and unsafe link protocols (javascript:, vbscript:, file:, non-raster data:).
    safe: bool = false,
};

const URL_SAFE_TABLE: [128]bool = blk: {
    var t: [128]bool = @splat(false);
    var i: usize = 0;
    while (i < 128) : (i += 1) {
        const c: u8 = @intCast(i);
        if (std.ascii.isAlphanumeric(c)) {
            t[i] = true;
        }
    }
    for ("-_.!~*();/?:@=+$,#") |c| t[c] = true;
    break :blk t;
};

pub fn renderHtml(alloc: Allocator, doc: *const ast.Document, opts: RenderOptions) RenderError![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    const est = std.math.mul(usize, doc.node_count, 24) catch 4096;
    try out.ensureTotalCapacity(alloc, @max(@as(usize, 64), @min(est, 1024 * 1024)));

    try renderChildren(alloc, &out, doc.root, opts, false, 0);
    return try out.toOwnedSlice(alloc);
}

fn ensureNewline(alloc: Allocator, out: *std.ArrayListUnmanaged(u8)) Allocator.Error!void {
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
    depth: usize,
) RenderError!void {
    var cur = parent.first_child;
    while (cur) |child| : (cur = child.next) {
        try renderNode(alloc, out, child, opts, tight_item, depth);
    }
}

fn renderNode(
    alloc: Allocator,
    out: *std.ArrayListUnmanaged(u8),
    node: *const ast.Node,
    opts: RenderOptions,
    tight_item: bool,
    depth: usize,
) RenderError!void {
    if (depth > limits.max_nesting_depth) return error.DepthLimitExceeded;
    switch (node.kind) {
        .document => try renderChildren(alloc, out, node, opts, false, depth + 1),
        .block_quote => {
            try ensureNewline(alloc, out);
            try out.appendSlice(alloc, "<blockquote>\n");
            try renderChildren(alloc, out, node, opts, false, depth + 1);
            try ensureNewline(alloc, out);
            try out.appendSlice(alloc, "</blockquote>\n");
        },
        .list => {
            const list = node.data.list;
            try ensureNewline(alloc, out);
            if (list.list_type == .bullet) {
                try out.appendSlice(alloc, "<ul>\n");
            } else if (list.start == 1) {
                try out.appendSlice(alloc, "<ol>\n");
            } else {
                var buf: [32]u8 = undefined;
                const tag = std.fmt.bufPrint(&buf, "<ol start=\"{d}\">\n", .{list.start}) catch unreachable;
                try out.appendSlice(alloc, tag);
            }
            try renderChildren(alloc, out, node, opts, list.tight, depth + 1);
            try ensureNewline(alloc, out);
            try out.appendSlice(alloc, if (list.list_type == .bullet) "</ul>\n" else "</ol>\n");
        },
        .item => {
            try ensureNewline(alloc, out);
            try out.appendSlice(alloc, "<li>");
            if (node.first_child != null and !(tight_item and node.first_child.?.kind == .paragraph)) {
                try out.append(alloc, '\n');
            }
            try renderChildren(alloc, out, node, opts, tight_item, depth + 1);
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
            const lvl = std.math.clamp(node.data.heading_level, 1, 6);
            try out.appendSlice(alloc, "<h");
            try out.append(alloc, '0' + lvl);
            try out.append(alloc, '>');
            try renderChildren(alloc, out, node, opts, false, depth + 1);
            try out.appendSlice(alloc, "</h");
            try out.append(alloc, '0' + lvl);
            try out.appendSlice(alloc, ">\n");
        },
        .code_block => {
            const info = node.data.code_block.info;
            try ensureNewline(alloc, out);
            try out.appendSlice(alloc, "<pre><code");
            if (info.len > 0) {
                // First whitespace-delimited word of info string
                var end: usize = 0;
                while (end < info.len and info[end] != ' ' and info[end] != '\t') : (end += 1) {}
                if (end > 0) {
                    try out.appendSlice(alloc, " class=\"language-");
                    try escapeHtml(alloc, out, info[0..end]);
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
                try renderChildren(alloc, out, node, opts, false, depth + 1);
                if (node.next != null) try out.append(alloc, '\n');
            } else {
                try ensureNewline(alloc, out);
                try out.appendSlice(alloc, "<p>");
                try renderChildren(alloc, out, node, opts, false, depth + 1);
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
            try renderChildren(alloc, out, node, opts, false, depth + 1);
            try out.appendSlice(alloc, "</em>");
        },
        .strong => {
            try out.appendSlice(alloc, "<strong>");
            try renderChildren(alloc, out, node, opts, false, depth + 1);
            try out.appendSlice(alloc, "</strong>");
        },
        .link => {
            const link = node.data.link;
            try out.appendSlice(alloc, "<a href=\"");
            if (!(opts.safe and isUnsafeUrl(link.url))) {
                try escapeUrl(alloc, out, link.url);
            }
            try out.append(alloc, '"');
            if (link.title.len > 0) {
                try out.appendSlice(alloc, " title=\"");
                try escapeHtml(alloc, out, link.title);
                try out.append(alloc, '"');
            }
            try out.append(alloc, '>');
            try renderChildren(alloc, out, node, opts, false, depth + 1);
            try out.appendSlice(alloc, "</a>");
        },
        .image => {
            const link = node.data.link;
            try out.appendSlice(alloc, "<img src=\"");
            if (!(opts.safe and isUnsafeUrl(link.url))) {
                try escapeUrl(alloc, out, link.url);
            }
            try out.appendSlice(alloc, "\" alt=\"");
            try renderAltText(alloc, out, node, depth + 1);
            try out.append(alloc, '"');
            if (link.title.len > 0) {
                try out.appendSlice(alloc, " title=\"");
                try escapeHtml(alloc, out, link.title);
                try out.append(alloc, '"');
            }
            try out.appendSlice(alloc, " />");
        },
    }
}

fn renderAltText(alloc: Allocator, out: *std.ArrayListUnmanaged(u8), node: *const ast.Node, depth: usize) RenderError!void {
    if (depth > limits.max_nesting_depth) return error.DepthLimitExceeded;
    var cur = node.first_child;
    while (cur) |c| : (cur = c.next) {
        switch (c.kind) {
            .text, .code => try escapeHtml(alloc, out, c.literal.items),
            .softbreak, .linebreak => try out.append(alloc, '\n'),
            else => try renderAltText(alloc, out, c, depth + 1),
        }
    }
}

fn escapeHtml(alloc: Allocator, out: *std.ArrayListUnmanaged(u8), s: []const u8) Allocator.Error!void {
    var chunk_start: usize = 0;
    for (s, 0..) |c, i| {
        const repl: ?[]const u8 = switch (c) {
            '&' => "&amp;",
            '<' => "&lt;",
            '>' => "&gt;",
            '"' => "&quot;",
            else => null,
        };
        if (repl) |r| {
            if (i > chunk_start) try out.appendSlice(alloc, s[chunk_start..i]);
            try out.appendSlice(alloc, r);
            chunk_start = i + 1;
        }
    }
    if (chunk_start < s.len) try out.appendSlice(alloc, s[chunk_start..]);
}

/// CommonMark URL percent-encoding + `&` HTML entity escaping (matching cmark).
fn escapeUrl(alloc: Allocator, out: *std.ArrayListUnmanaged(u8), url: []const u8) Allocator.Error!void {
    const hex = "0123456789ABCDEF";
    var chunk_start: usize = 0;
    var i: usize = 0;
    while (i < url.len) : (i += 1) {
        const c = url[i];
        if (isUrlSafeByte(c)) continue;
        if (c == '%' and i + 2 < url.len and std.ascii.isHex(url[i + 1]) and std.ascii.isHex(url[i + 2])) {
            // Preserve existing valid percent-encoding inside current chunk
            i += 2;
            continue;
        }
        if (i > chunk_start) try out.appendSlice(alloc, url[chunk_start..i]);
        if (c == '&') {
            try out.appendSlice(alloc, "&amp;");
        } else if (c == '\'') {
            try out.appendSlice(alloc, "%27");
        } else {
            const enc: [3]u8 = .{ '%', hex[c >> 4], hex[c & 0x0F] };
            try out.appendSlice(alloc, &enc);
        }
        chunk_start = i + 1;
    }
    if (chunk_start < url.len) try out.appendSlice(alloc, url[chunk_start..]);
}

inline fn isUrlSafeByte(c: u8) bool {
    return c < 128 and URL_SAFE_TABLE[c];
}

fn isUnsafeUrl(url: []const u8) bool {
    // Strip ALL leading ASCII control/whitespace bytes (<= 0x20) to block \x01javascript: etc.
    var start: usize = 0;
    while (start < url.len and url[start] <= 0x20) : (start += 1) {}
    const trimmed = url[start..];
    if (startsWithCI(trimmed, "javascript:") or
        startsWithCI(trimmed, "vbscript:") or
        startsWithCI(trimmed, "file:"))
    {
        return true;
    }
    if (startsWithCI(trimmed, "data:")) {
        return !(startsWithCI(trimmed, "data:image/png;") or
            startsWithCI(trimmed, "data:image/gif;") or
            startsWithCI(trimmed, "data:image/jpeg;") or
            startsWithCI(trimmed, "data:image/webp;"));
    }
    return false;
}

fn startsWithCI(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}
