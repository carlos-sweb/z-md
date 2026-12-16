//! Phase 2: CommonMark 0.31.2 Inline Structure Parser (§6).
//! Implements delimiter stack (*, _), bracket stack ([ , ![), code spans,
//! autolinks, raw HTML inlines, backslash escapes, and HTML5 entities.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const blocks = @import("blocks.zig");
const ent = @import("entities.zig");
const limits = @import("limits.zig");

const INLINE_SPECIAL_TABLE: [128]bool = blk: {
    var t: [128]bool = @splat(false);
    for ("\n\\`*_[]!<&") |c| t[c] = true;
    break :blk t;
};

const Delimiter = struct {
    cc: u8, // '*' or '_'
    numdelims: usize,
    origdelims: usize,
    node: *ast.Node,
    prev: ?*Delimiter = null,
    next: ?*Delimiter = null,
    can_open: bool,
    can_close: bool,
};

const Bracket = struct {
    node: *ast.Node,
    prev: ?*Bracket = null,
    prev_delim: ?*Delimiter = null,
    index: usize, // byte offset in subject right after `[` or `![`
    image: bool,
    active: bool = true,
    bracket_after: bool = false,
};

pub fn processInlines(doc: *ast.Document, scratch: Allocator) ast.ParseError!void {
    try walkBlocks(doc, scratch, doc.root, 0);
}

fn walkBlocks(doc: *ast.Document, scratch: Allocator, node: *ast.Node, depth: usize) ast.ParseError!void {
    if (depth > limits.max_nesting_depth) return error.DepthLimitExceeded;
    if (node.kind == .paragraph or node.kind == .heading) {
        const trimmed = trimInlineBlock(node.literal.items);
        var ip = InlineParser{
            .doc = doc,
            .alloc = doc.allocator(),
            .scratch = scratch,
            .parent = node,
            .subject = trimmed,
            .pos = 0,
        };
        try ip.parse();
        return;
    }
    var child = node.first_child;
    while (child) |c| : (child = c.next) {
        try walkBlocks(doc, scratch, c, depth + 1);
    }
}

fn trimInlineBlock(s: []const u8) []const u8 {
    var start: usize = 0;
    while (start < s.len and (s[start] == ' ' or s[start] == '\t')) : (start += 1) {}
    var end = s.len;
    while (end > start and (s[end - 1] == ' ' or s[end - 1] == '\t' or s[end - 1] == '\n')) : (end -= 1) {}
    return s[start..end];
}

const InlineParser = struct {
    doc: *ast.Document,
    alloc: Allocator,
    scratch: Allocator,
    parent: *ast.Node,
    subject: []const u8,
    pos: usize,
    delimiters: ?*Delimiter = null,
    brackets: ?*Bracket = null,
    failed_backticks: [64]bool = @splat(false),
    failed_backticks_large: std.AutoHashMapUnmanaged(usize, void) = .empty,
    no_gt_ahead: bool = false,
    no_html_comment_end: bool = false,
    no_html_pi_end: bool = false,
    no_html_cdata_end: bool = false,
    no_html_decl_end: bool = false,

    fn appendText(self: *InlineParser, s: []const u8) !*ast.Node {
        const n = try self.doc.createNode(.text);
        try n.literal.appendSlice(self.alloc, s);
        self.parent.appendChild(n);
        return n;
    }

    fn parse(self: *InlineParser) !void {
        while (self.pos < self.subject.len) {
            const c = self.subject[self.pos];
            switch (c) {
                '\n' => try self.handleNewline(),
                '\\' => try self.handleBackslash(),
                '`' => try self.handleBackticks(),
                '*', '_' => try self.handleDelim(c),
                '[' => try self.handleOpenBracket(false),
                '!' => {
                    if (self.pos + 1 < self.subject.len and self.subject[self.pos + 1] == '[') {
                        try self.handleOpenBracket(true);
                    } else {
                        _ = try self.appendText("!");
                        self.pos += 1;
                    }
                },
                ']' => try self.handleCloseBracket(),
                '<' => {
                    if (!try self.handleAutolink() and !try self.handleHtmlInline()) {
                        _ = try self.appendText("<");
                        self.pos += 1;
                    }
                },
                '&' => try self.handleEntity(),
                else => try self.handleString(),
            }
        }
        try self.processEmphasis(null);
    }

    fn handleNewline(self: *InlineParser) !void {
        self.pos += 1; // consume '\n'
        var hard = false;
        if (self.parent.last_child) |last| {
            if (last.kind == .text and last.literal.items.len > 0) {
                var len = last.literal.items.len;
                var spaces: usize = 0;
                while (len > 0 and last.literal.items[len - 1] == ' ') {
                    len -= 1;
                    spaces += 1;
                }
                if (spaces >= 2) hard = true;
                last.literal.items.len = len;
            }
        }
        const br = try self.doc.createNode(if (hard) .linebreak else .softbreak);
        self.parent.appendChild(br);

        // Skip leading spaces on next line
        while (self.pos < self.subject.len and (self.subject[self.pos] == ' ' or self.subject[self.pos] == '\t')) : (self.pos += 1) {}
    }

    fn handleBackslash(self: *InlineParser) !void {
        self.pos += 1;
        if (self.pos < self.subject.len) {
            const next = self.subject[self.pos];
            if (next == '\n') {
                self.pos += 1;
                const br = try self.doc.createNode(.linebreak);
                self.parent.appendChild(br);
                while (self.pos < self.subject.len and (self.subject[self.pos] == ' ' or self.subject[self.pos] == '\t')) : (self.pos += 1) {}
                return;
            }
            if (ent.isAsciiPunct(next)) {
                _ = try self.appendText(self.subject[self.pos .. self.pos + 1]);
                self.pos += 1;
                return;
            }
        }
        _ = try self.appendText("\\");
    }

    fn handleBackticks(self: *InlineParser) !void {
        const start = self.pos;
        while (self.pos < self.subject.len and self.subject[self.pos] == '`') : (self.pos += 1) {}
        const ticks = self.pos - start;
        const after_open = self.pos;

        // O(1) short-circuit if a previous scan to EOF proved no closing run of length `ticks` exists
        const already_failed = if (ticks < self.failed_backticks.len)
            self.failed_backticks[ticks]
        else
            self.failed_backticks_large.contains(ticks);

        if (!already_failed) {
            // Find matching run of EXACTLY `ticks` backticks
            var i = after_open;
            while (i < self.subject.len) {
                if (self.subject[i] == '`') {
                    const run_start = i;
                    while (i < self.subject.len and self.subject[i] == '`') : (i += 1) {}
                    if (i - run_start == ticks) {
                        var raw = self.subject[after_open..run_start];
                        // Strip one leading and one trailing space/newline if both ends are space/newline and not all spaces/newlines
                        if (raw.len >= 2 and (raw[0] == ' ' or raw[0] == '\n') and (raw[raw.len - 1] == ' ' or raw[raw.len - 1] == '\n')) {
                            var all_spaces = true;
                            for (raw) |b| {
                                if (b != ' ' and b != '\n') {
                                    all_spaces = false;
                                    break;
                                }
                            }
                            if (!all_spaces) {
                                raw = raw[1 .. raw.len - 1];
                            }
                        }
                        const node = try self.doc.createNode(.code);
                        try node.literal.ensureTotalCapacityPrecise(self.alloc, raw.len);
                        node.literal.items.len = raw.len;
                        for (raw, 0..) |b, idx| {
                            node.literal.items[idx] = if (b == '\n') ' ' else b;
                        }
                        self.parent.appendChild(node);
                        self.pos = i;
                        return;
                    }
                } else {
                    i += 1;
                }
            }
            if (ticks < self.failed_backticks.len) {
                self.failed_backticks[ticks] = true;
            } else {
                try self.failed_backticks_large.put(self.scratch, ticks, {});
            }
        }

        // No matching closing backticks: emit literal backticks
        _ = try self.appendText(self.subject[start..after_open]);
        self.pos = after_open;
    }

    fn handleDelim(self: *InlineParser, cc: u8) !void {
        const start = self.pos;
        while (self.pos < self.subject.len and self.subject[self.pos] == cc) : (self.pos += 1) {}
        const num = self.pos - start;

        const before_cp: u21 = if (start == 0)
            '\n'
        else if (self.subject[start - 1] < 0x80)
            self.subject[start - 1]
        else
            ent.decodeUtf8Before(self.subject, start);
        const after_cp: u21 = if (self.pos >= self.subject.len)
            '\n'
        else if (self.subject[self.pos] < 0x80)
            self.subject[self.pos]
        else
            ent.decodeUtf8At(self.subject, self.pos).cp;

        const before_ws = ent.isUnicodeWhitespace(before_cp);
        const before_punct = ent.isUnicodePunct(before_cp);
        const after_ws = ent.isUnicodeWhitespace(after_cp);
        const after_punct = ent.isUnicodePunct(after_cp);

        const left_flanking = !after_ws and (!after_punct or before_ws or before_punct);
        const right_flanking = !before_ws and (!before_punct or after_ws or after_punct);

        const can_open = if (cc == '_')
            left_flanking and (!right_flanking or before_punct)
        else
            left_flanking;
        const can_close = if (cc == '_')
            right_flanking and (!left_flanking or after_punct)
        else
            right_flanking;

        const node = try self.appendText(self.subject[start..self.pos]);
        if (can_open or can_close) {
            const d = try self.scratch.create(Delimiter);
            d.* = .{
                .cc = cc,
                .numdelims = num,
                .origdelims = num,
                .node = node,
                .prev = self.delimiters,
                .next = null,
                .can_open = can_open,
                .can_close = can_close,
            };
            if (self.delimiters) |prev| prev.next = d;
            self.delimiters = d;
        }
    }

    fn handleOpenBracket(self: *InlineParser, is_image: bool) !void {
        const node = try self.appendText(if (is_image) "![" else "[");
        self.pos += if (is_image) @as(usize, 2) else @as(usize, 1);

        if (self.brackets) |b| b.bracket_after = true;
        const br = try self.scratch.create(Bracket);
        br.* = .{
            .node = node,
            .prev = self.brackets,
            .prev_delim = self.delimiters,
            .index = self.pos,
            .image = is_image,
            .active = true,
            .bracket_after = false,
        };
        self.brackets = br;
    }

    fn handleCloseBracket(self: *InlineParser) !void {
        self.pos += 1; // consume ']'
        const opener = self.brackets orelse {
            _ = try self.appendText("]");
            return;
        };
        if (!opener.active) {
            self.brackets = opener.prev;
            _ = try self.appendText("]");
            return;
        }

        const startpos = self.pos;
        var matched = false;
        var url: []const u8 = "";
        var title: []const u8 = "";

        // 1. Inline link: `[text](url "title")`
        if (self.pos < self.subject.len and self.subject[self.pos] == '(') {
            const saved = self.pos;
            var i = self.pos + 1;
            i = skipInlineWs(self.subject, i);
            if (i < self.subject.len and self.subject[i] == ')') {
                // Empty destination `()`
                self.pos = i + 1;
                matched = true;
            } else if (blocks.parseLinkDestination(self.subject, i)) |dest| {
                i = dest.next;
                const after_dest_ws = skipInlineWs(self.subject, i);
                var t_raw: []const u8 = "";
                if (after_dest_ws > i and after_dest_ws < self.subject.len and self.subject[after_dest_ws] != ')') {
                    if (blocks.parseLinkTitle(self.subject, after_dest_ws)) |t_res| {
                        i = skipInlineWs(self.subject, t_res.next);
                        t_raw = t_res.slice;
                    } else {
                        i = after_dest_ws;
                    }
                } else {
                    i = after_dest_ws;
                }
                if (i < self.subject.len and self.subject[i] == ')') {
                    url = try ent.unescapeString(self.alloc, dest.slice);
                    title = try ent.unescapeString(self.alloc, t_raw);
                    self.pos = i + 1;
                    matched = true;
                } else {
                    self.pos = saved;
                }
            } else {
                self.pos = saved;
            }
        }

        // 2. Reference link: full `[text][label]`, collapsed `[text][]`, or shortcut `[text]`
        if (!matched) {
            var ref_label_raw: ?[]const u8 = null;
            var end_after_ref = startpos;

            if (self.pos < self.subject.len and self.subject[self.pos] == '[') {
                if (parseBracketLabel(self.subject, self.pos)) |lbl| {
                    if (lbl.slice.len == 0) {
                        // Collapsed reference `[text][]`
                        ref_label_raw = self.subject[opener.index .. startpos - 1];
                        end_after_ref = lbl.next;
                    } else {
                        // Full reference `[text][label]`
                        ref_label_raw = lbl.slice;
                        end_after_ref = lbl.next;
                    }
                }
            }
            if (ref_label_raw == null and !opener.bracket_after) {
                // Shortcut reference `[text]`
                ref_label_raw = self.subject[opener.index .. startpos - 1];
                end_after_ref = startpos;
            }

            if (ref_label_raw) |raw_lbl| {
                const norm = try ent.normalizeLabel(self.scratch, raw_lbl);
                if (norm.len > 0) {
                    if (self.doc.refmap.get(norm)) |ref| {
                        url = ref.url;
                        title = ref.title;
                        self.pos = end_after_ref;
                        matched = true;
                    }
                }
            }
        }

        if (!matched) {
            self.brackets = opener.prev;
            self.pos = startpos;
            _ = try self.appendText("]");
            return;
        }

        // Construct link or image node and move all nodes after `opener.node` inside it
        const link_node = try self.doc.createNode(if (opener.image) .image else .link);
        link_node.data = .{ .link = .{ .url = url, .title = title } };

        var cur = opener.node.next;
        while (cur) |c| {
            const next = c.next;
            link_node.appendChild(c);
            cur = next;
        }
        self.parent.appendChild(link_node);

        // Process emphasis inside the link/image
        try self.processEmphasis(opener.prev_delim);
        opener.node.unlink();
        self.brackets = opener.prev;

        // If this was a link (not an image), deactivate all earlier non-image `[` openers
        if (!opener.image) {
            var b = self.brackets;
            while (b) |br| : (b = br.prev) {
                if (!br.image) br.active = false;
            }
        }
    }

    fn processEmphasis(self: *InlineParser, stack_bottom: ?*Delimiter) ast.ParseError!void {
        var openers_bottom: [6]?*Delimiter = @splat(stack_bottom);

        // Find first closer above stack_bottom
        var closer: ?*Delimiter = self.delimiters;
        while (closer != null and closer.?.prev != stack_bottom) {
            closer = closer.?.prev;
        }

        while (closer) |cl| {
            if (!cl.can_close) {
                closer = cl.next;
                continue;
            }

            const cc = cl.cc;
            const slot: usize = (if (cc == '_') @as(usize, 3) else @as(usize, 0)) + (cl.origdelims % 3);
            var opener = cl.prev;
            var found = false;
            const odd_match_base = cl.can_open;

            while (opener != null and opener != stack_bottom and opener != openers_bottom[slot]) {
                const op = opener.?;
                const odd_match = (odd_match_base or op.can_close) and
                    ((op.origdelims + cl.origdelims) % 3 == 0) and
                    !(op.origdelims % 3 == 0 and cl.origdelims % 3 == 0);
                if (op.cc == cc and op.can_open and !odd_match) {
                    found = true;
                    break;
                }
                opener = op.prev;
            }

            if (!found) {
                openers_bottom[slot] = cl.prev;
                if (!cl.can_open) {
                    const next_c = cl.next;
                    self.removeDelimiter(cl);
                    closer = next_c;
                } else {
                    closer = cl.next;
                }
                continue;
            }

            const op = opener.?;
            const use_delims: usize = if (cl.numdelims >= 2 and op.numdelims >= 2) 2 else 1;
            op.numdelims -= use_delims;
            cl.numdelims -= use_delims;

            // Trim delimiter text nodes
            op.node.literal.items.len -= use_delims;
            cl.node.literal.items.len -= use_delims;

            const emph = try self.doc.createNode(if (use_delims == 2) .strong else .emph);
            var tmp = op.node.next;
            while (tmp != null and tmp != cl.node) {
                const next = tmp.?.next;
                emph.appendChild(tmp.?);
                tmp = next;
            }
            op.node.insertAfter(emph);

            // Remove any delimiters strictly between op and cl
            var mid = op.next;
            while (mid != null and mid != cl) {
                const next_m = mid.?.next;
                self.removeDelimiter(mid.?);
                mid = next_m;
            }

            if (op.numdelims == 0) {
                op.node.unlink();
                self.removeDelimiter(op);
            }
            if (cl.numdelims == 0) {
                const next_c = cl.next;
                cl.node.unlink();
                self.removeDelimiter(cl);
                closer = next_c;
            }
        }

        // Clean up remaining delimiters above stack_bottom
        while (self.delimiters != null and self.delimiters != stack_bottom) {
            self.removeDelimiter(self.delimiters.?);
        }
    }

    fn removeDelimiter(self: *InlineParser, d: *Delimiter) void {
        if (d.prev) |p| p.next = d.next;
        if (d.next) |n| {
            n.prev = d.prev;
        } else {
            self.delimiters = d.prev;
        }
    }

    fn handleAutolink(self: *InlineParser) !bool {
        if (self.no_gt_ahead) return false;
        const s = self.subject[self.pos..];
        if (s.len < 4 or s[0] != '<') return false;
        const close = std.mem.indexOfScalarPos(u8, s, 1, '>') orelse {
            self.no_gt_ahead = true;
            return false;
        };
        const inner = s[1..close];
        if (inner.len == 0) return false;

        // URI autolink: scheme (2..32 chars) + ':' + non-space/non-<>/non-control
        if (matchUriAutolink(inner)) {
            const link = try self.doc.createNode(.link);
            link.data = .{ .link = .{ .url = try self.alloc.dupe(u8, inner), .title = "" } };
            const txt = try self.doc.createNode(.text);
            try txt.literal.appendSlice(self.alloc, inner);
            link.appendChild(txt);
            self.parent.appendChild(link);
            self.pos += close + 1;
            return true;
        }

        // Email autolink
        if (matchEmailAutolink(inner)) {
            const link = try self.doc.createNode(.link);
            link.data = .{ .link = .{ .url = try std.fmt.allocPrint(self.alloc, "mailto:{s}", .{inner}), .title = "" } };
            const txt = try self.doc.createNode(.text);
            try txt.literal.appendSlice(self.alloc, inner);
            link.appendChild(txt);
            self.parent.appendChild(link);
            self.pos += close + 1;
            return true;
        }

        return false;
    }

    fn handleHtmlInline(self: *InlineParser) !bool {
        if (self.no_gt_ahead) return false;
        const s = self.subject[self.pos..];
        const end = self.matchRawHtmlInline(s) orelse return false;
        const node = try self.doc.createNode(.html_inline);
        try node.literal.appendSlice(self.alloc, s[0..end]);
        self.parent.appendChild(node);
        self.pos += end;
        return true;
    }

    fn matchRawHtmlInline(self: *InlineParser, s: []const u8) ?usize {
        if (s.len < 3 or s[0] != '<') return null;

        // HTML comment per CommonMark 0.31.2 (§6.6): `<!-->`, `<!--->`, or `<!-- ... -->`
        if (std.mem.startsWith(u8, s, "<!--")) {
            if (s.len >= 5 and s[4] == '>') return 5;
            if (s.len >= 6 and s[4] == '-' and s[5] == '>') return 6;
            if (self.no_html_comment_end) return null;
            const end = std.mem.indexOfPos(u8, s, 4, "-->") orelse {
                self.no_html_comment_end = true;
                return null;
            };
            return end + 3;
        }

        // Processing instruction: <? ... ?>
        if (std.mem.startsWith(u8, s, "<?")) {
            if (self.no_html_pi_end) return null;
            const end = std.mem.indexOfPos(u8, s, 2, "?>") orelse {
                self.no_html_pi_end = true;
                return null;
            };
            return end + 2;
        }

        // CDATA: <![CDATA[ ... ]]>
        if (std.mem.startsWith(u8, s, "<![CDATA[")) {
            if (self.no_html_cdata_end) return null;
            const end = std.mem.indexOfPos(u8, s, 9, "]]>") orelse {
                self.no_html_cdata_end = true;
                return null;
            };
            return end + 3;
        }

        // Declaration: <! + ASCII letter + ... >
        if (s.len >= 4 and s[1] == '!' and std.ascii.isAlphabetic(s[2])) {
            var i: usize = 3;
            while (i < s.len and std.ascii.isAlphabetic(s[i])) : (i += 1) {}
            if (i >= s.len or (s[i] != ' ' and s[i] != '\t' and s[i] != '\n')) return null;
            if (self.no_html_decl_end) return null;
            const end = std.mem.indexOfScalarPos(u8, s, i + 1, '>') orelse {
                self.no_html_decl_end = true;
                self.no_gt_ahead = true;
                return null;
            };
            return end + 1;
        }

        return blocks.matchRawHtmlTag(s);
    }

    fn handleEntity(self: *InlineParser) !void {
        if (ent.decodeEntity(self.subject[self.pos..])) |decoded| {
            _ = try self.appendText(decoded.slice());
            self.pos += decoded.consumed;
        } else {
            _ = try self.appendText("&");
            self.pos += 1;
        }
    }

    fn handleString(self: *InlineParser) !void {
        const start = self.pos;
        self.pos += 1;
        while (self.pos < self.subject.len) {
            const c = self.subject[self.pos];
            if (c < 128 and INLINE_SPECIAL_TABLE[c]) break;
            self.pos += 1;
        }
        _ = try self.appendText(self.subject[start..self.pos]);
    }
};

fn skipInlineWs(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\n')) : (i += 1) {}
    return i;
}

fn parseBracketLabel(s: []const u8, start: usize) ?blocks.SliceResult {
    if (start >= s.len or s[start] != '[') return null;
    var i = start + 1;
    var count: usize = 0;
    while (i < s.len and count <= 999) {
        if (s[i] == '\\' and i + 1 < s.len) {
            i += 2;
            count += 2;
            continue;
        }
        if (s[i] == '[') return null;
        if (s[i] == ']') return .{ .slice = s[start + 1 .. i], .next = i + 1 };
        i += 1;
        count += 1;
    }
    return null;
}

fn matchUriAutolink(s: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse return false;
    if (colon < 2 or colon > 32) return false;
    if (!std.ascii.isAlphabetic(s[0])) return false;
    for (s[1..colon]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '+' or c == '.' or c == '-')) return false;
    }
    for (s[colon + 1 ..]) |c| {
        if (c <= 0x20 or c == 0x7F or c == '<' or c == '>') return false;
    }
    return true;
}

fn matchEmailAutolink(s: []const u8) bool {
    const at = std.mem.indexOfScalar(u8, s, '@') orelse return false;
    if (at == 0 or at + 1 >= s.len) return false;
    for (s[0..at]) |c| {
        const ok = std.ascii.isAlphanumeric(c) or switch (c) {
            '.', '!', '#', '$', '%', '&', '\'', '*', '+', '/', '=', '?', '^', '_', '`', '{', '|', '}', '~', '-' => true,
            else => false,
        };
        if (!ok) return false;
    }
    const host = s[at + 1 ..];
    var it = std.mem.splitScalar(u8, host, '.');
    var labels: usize = 0;
    while (it.next()) |lbl| {
        if (lbl.len == 0 or lbl.len > 63) return false;
        if (!std.ascii.isAlphanumeric(lbl[0]) or !std.ascii.isAlphanumeric(lbl[lbl.len - 1])) return false;
        for (lbl) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
        }
        labels += 1;
    }
    return labels >= 1;
}
