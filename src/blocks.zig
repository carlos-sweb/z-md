//! Phase 1: CommonMark 0.31.2 Block Structure Parser (Appendix A).
//! Implements exact 4-column tab stops, container continuation, leaf blocks,
//! binary-searched HTML blocks (types 1-7), link reference definitions, tight/loose
//! lists, scratch-arena temporaries, and nesting-depth enforcement.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const ent = @import("entities.zig");
const limits = @import("limits.zig");
const diagnostic = @import("diagnostic.zig");

pub const BlockParser = struct {
    doc: *ast.Document,
    alloc: Allocator,
    scratch: Allocator,
    tip: *ast.Node,
    oldtip: *ast.Node,
    last_matched_container: *ast.Node,
    all_closed: bool = true,
    tip_depth: usize = 0,
    line_num: u32 = 0,
    line_offset: usize = 0,

    // Current line state
    line: []const u8 = "",
    offset: usize = 0,
    column: usize = 0,
    next_nonspace: usize = 0,
    next_nonspace_column: usize = 0,
    indent: usize = 0,
    indented: bool = false,
    blank: bool = false,
    partially_consumed_tab: bool = false,

    pub fn parse(doc: *ast.Document, scratch: Allocator, input: []const u8) ast.ParseError!void {
        return parseWithDiagnostic(doc, scratch, input, null);
    }

    pub fn parseWithDiagnostic(
        doc: *ast.Document,
        scratch: Allocator,
        input: []const u8,
        diag: ?*diagnostic.Diagnostic,
    ) ast.ParseError!void {
        const alloc = doc.allocator();
        var bp = BlockParser{
            .doc = doc,
            .alloc = alloc,
            .scratch = scratch,
            .tip = doc.root,
            .oldtip = doc.root,
            .last_matched_container = doc.root,
            .tip_depth = 0,
        };

        // Preprocess NUL bytes -> U+FFFD in scratch arena (zero dead memory in Document)
        const clean: []const u8 = if (std.mem.indexOfScalar(u8, input, 0) != null) blk: {
            var buf: std.ArrayListUnmanaged(u8) = .empty;
            try buf.ensureTotalCapacity(scratch, input.len);
            for (input) |b| {
                if (b == 0) {
                    try buf.appendSlice(scratch, "\xEF\xBF\xBD");
                } else {
                    try buf.append(scratch, b);
                }
            }
            break :blk buf.items;
        } else input;

        var i: usize = 0;
        while (i < clean.len) {
            const line_start = i;
            bp.line_num +|= 1;
            bp.line_offset = line_start;
            while (i < clean.len and clean[i] != '\n' and clean[i] != '\r') : (i += 1) {}
            const line = clean[line_start..i];
            if (i < clean.len) {
                if (clean[i] == '\r') {
                    i += 1;
                    if (i < clean.len and clean[i] == '\n') i += 1;
                } else {
                    i += 1;
                }
            }
            bp.incorporateLine(line) catch |err| {
                if (diag) |d| {
                    const code = diagnostic.parseErrorToCode(err);
                    if (code == .out_of_memory) {
                        d.* = .{ .code = code };
                    } else {
                        const rel = @min(bp.offset, bp.line.len);
                        d.* = .{
                            .code = code,
                            .offset = bp.line_offset + rel,
                            .line = bp.line_num,
                            .column = @intCast(@min(rel + 1, std.math.maxInt(u32))),
                        };
                    }
                }
                return err;
            };
        }

        while (bp.tip != doc.root) {
            bp.finalize(bp.tip) catch |err| {
                if (diag) |d| d.* = .{ .code = diagnostic.parseErrorToCode(err) };
                return err;
            };
            bp.tip = bp.tip.parent orelse doc.root;
        }
        bp.finalize(doc.root) catch |err| {
            if (diag) |d| d.* = .{ .code = diagnostic.parseErrorToCode(err) };
            return err;
        };
    }

    fn findNextNonspace(self: *BlockParser) void {
        var i = self.offset;
        var cols = self.column;
        while (i < self.line.len) {
            const c = self.line[i];
            if (c == ' ') {
                i += 1;
                cols += 1;
            } else if (c == '\t') {
                i += 1;
                cols += 4 - (cols % 4);
            } else {
                break;
            }
        }
        self.blank = (i >= self.line.len);
        self.next_nonspace = i;
        self.next_nonspace_column = cols;
        self.indent = self.next_nonspace_column - self.column;
        self.indented = self.indent >= 4;
    }

    fn advanceOffset(self: *BlockParser, count_in: usize, columns: bool) void {
        var count = count_in;
        while (count > 0 and self.offset < self.line.len) {
            const c = self.line[self.offset];
            if (c == '\t') {
                const chars_to_tab = 4 - (self.column % 4);
                if (columns) {
                    self.partially_consumed_tab = chars_to_tab > count;
                    const chars_to_advance = if (chars_to_tab > count) count else chars_to_tab;
                    self.column += chars_to_advance;
                    self.offset += if (self.partially_consumed_tab) 0 else 1;
                    count -= chars_to_advance;
                } else {
                    self.partially_consumed_tab = false;
                    self.column += chars_to_tab;
                    self.offset += 1;
                    count -= 1;
                }
            } else {
                self.partially_consumed_tab = false;
                self.offset += 1;
                self.column += 1;
                count -= 1;
            }
        }
    }

    fn advanceNextNonspace(self: *BlockParser) void {
        self.offset = self.next_nonspace;
        self.column = self.next_nonspace_column;
        self.partially_consumed_tab = false;
    }

    fn incorporateLine(self: *BlockParser, line: []const u8) ast.ParseError!void {
        self.line = line;
        self.offset = 0;
        self.column = 0;
        self.blank = false;
        self.partially_consumed_tab = false;
        self.oldtip = self.tip;

        var container = self.doc.root;
        var all_matched = true;

        // 1. Check open containers from root downward
        while (container.last_child) |last_child| {
            if (!last_child.open) break;
            container = last_child;
            self.findNextNonspace();

            switch (container.kind) {
                .block_quote => {
                    if (!self.indented and self.next_nonspace < self.line.len and self.line[self.next_nonspace] == '>') {
                        self.advanceNextNonspace();
                        self.advanceOffset(1, false);
                        if (self.offset < self.line.len and (self.line[self.offset] == ' ' or self.line[self.offset] == '\t')) {
                            self.advanceOffset(1, true);
                        }
                    } else {
                        all_matched = false;
                    }
                },
                .item => {
                    if (self.blank) {
                        if (container.first_child == null) {
                            all_matched = false;
                        } else {
                            self.advanceNextNonspace();
                        }
                    } else if (self.indent >= @as(usize, container.data.list.marker_offset) + @as(usize, container.data.list.padding)) {
                        self.advanceOffset(@as(usize, container.data.list.marker_offset) + @as(usize, container.data.list.padding), true);
                    } else {
                        all_matched = false;
                    }
                },
                .code_block => {
                    const cb = &container.data.code_block;
                    if (!cb.is_fenced) {
                        if (self.indent >= 4) {
                            self.advanceOffset(4, true);
                        } else if (self.blank) {
                            self.advanceNextNonspace();
                        } else {
                            all_matched = false;
                        }
                    } else {
                        if (!self.indented and self.next_nonspace < self.line.len and self.line[self.next_nonspace] == cb.fence_char) {
                            var flen: usize = 0;
                            var k = self.next_nonspace;
                            while (k < self.line.len and self.line[k] == cb.fence_char) : (k += 1) {
                                flen += 1;
                            }
                            if (flen >= cb.fence_len and isRestBlank(self.line[k..])) {
                                try self.finalize(container);
                                self.setTip(container.parent orelse self.doc.root);
                                return;
                            }
                        }
                        var strip: usize = cb.fence_offset;
                        while (strip > 0 and self.offset < self.line.len and (self.line[self.offset] == ' ' or self.line[self.offset] == '\t')) {
                            self.advanceOffset(1, true);
                            strip -= 1;
                        }
                    }
                },
                .html_block => {
                    const ht = container.data.html_block_type;
                    if (self.blank and (ht == 6 or ht == 7)) {
                        all_matched = false;
                    }
                },
                .paragraph => {
                    if (self.blank) all_matched = false;
                },
                .heading, .thematic_break => {
                    all_matched = false;
                },
                else => {},
            }

            if (!all_matched) {
                container = container.parent orelse self.doc.root;
                break;
            }
        }

        self.all_closed = (container == self.oldtip);
        self.last_matched_container = container;

        var matched_leaf = (container.kind != .paragraph and !container.isContainer());

        // 2. Check for new block starts
        while (!matched_leaf) {
            self.findNextNonspace();
            if (!self.indented and self.next_nonspace < self.line.len) {
                const c = self.line[self.next_nonspace];
                if (c != '>' and c != '#' and c != '`' and c != '~' and c != '<' and
                    c != '-' and c != '=' and c != '*' and c != '_' and c != '+' and
                    !std.ascii.isDigit(c))
                {
                    self.advanceNextNonspace();
                    break;
                }
            }

            // (a) Block quote `>`
            if (!self.indented and self.next_nonspace < self.line.len and self.line[self.next_nonspace] == '>') {
                self.advanceNextNonspace();
                self.advanceOffset(1, false);
                if (self.offset < self.line.len and (self.line[self.offset] == ' ' or self.line[self.offset] == '\t')) {
                    self.advanceOffset(1, true);
                }
                container = try self.addChild(.block_quote);
                continue;
            }

            // (b) ATX Heading `#{1..6}`
            if (!self.indented and self.next_nonspace < self.line.len and self.line[self.next_nonspace] == '#') {
                if (parseAtxHeading(self.line[self.next_nonspace..])) |atx| {
                    self.advanceNextNonspace();
                    self.offset = self.line.len;
                    container = try self.addChild(.heading);
                    container.data = .{ .heading_level = atx.level };
                    try container.literal.appendSlice(self.alloc, atx.content);
                    try self.finalize(container);
                    self.setTip(container.parent orelse self.doc.root);
                    return;
                }
            }

            // (c) Fenced code block `` ``` `` or `~~~`
            if (!self.indented and self.next_nonspace < self.line.len and
                (self.line[self.next_nonspace] == '`' or self.line[self.next_nonspace] == '~'))
            {
                if (parseCodeFenceOpen(self.line[self.next_nonspace..])) |fence| {
                    const fence_offset: u16 = @intCast(@min(self.indent, std.math.maxInt(u16)));
                    container = try self.addChild(.code_block);
                    container.data = .{
                        .code_block = .{
                            .is_fenced = true,
                            .fence_char = fence.char,
                            .fence_len = @intCast(@min(fence.len, std.math.maxInt(u32))),
                            .fence_offset = fence_offset,
                            .info = if (fence.info.len > 0) try ent.unescapeString(self.alloc, fence.info) else "",
                        },
                    };
                    self.offset = self.line.len;
                    return;
                }
            }

            // (d) HTML block types 1..7
            if (!self.indented and self.next_nonspace < self.line.len and self.line[self.next_nonspace] == '<') {
                const allow_type7 = (self.tip.kind != .paragraph or !self.tip.open) and
                    !(container.kind == .paragraph and !self.all_closed);
                if (matchHtmlBlockStart(self.line[self.next_nonspace..], allow_type7)) |htype| {
                    container = try self.addChild(.html_block);
                    container.data = .{ .html_block_type = htype };
                    matched_leaf = true;
                    break;
                }
            }

            // (e) Setext heading underline (only if container is open paragraph)
            if (!self.indented and container.kind == .paragraph and self.next_nonspace < self.line.len and
                (self.line[self.next_nonspace] == '=' or self.line[self.next_nonspace] == '-'))
            {
                if (matchSetextUnderline(self.line[self.next_nonspace..])) |level| {
                    try self.extractLinkRefDefs(container);
                    if (container.literal.items.len > 0) {
                        container.kind = .heading;
                        container.data = .{ .heading_level = level };
                        self.offset = self.line.len;
                        try self.finalize(container);
                        self.setTip(container.parent orelse self.doc.root);
                        return;
                    }
                }
            }

            // (f) Thematic break (`***`, `---`, `___`)
            if (!self.indented and self.next_nonspace < self.line.len and
                (self.line[self.next_nonspace] == '*' or self.line[self.next_nonspace] == '-' or self.line[self.next_nonspace] == '_'))
            {
                if (matchThematicBreak(self.line[self.next_nonspace..])) {
                    container = try self.addChild(.thematic_break);
                    self.offset = self.line.len;
                    try self.finalize(container);
                    self.setTip(container.parent orelse self.doc.root);
                    return;
                }
            }

            // (g) List item
            if (!self.indented and self.next_nonspace < self.line.len) {
                const in_para = (container.kind == .paragraph);
                if (self.parseListMarker(in_para)) |lm| {
                    self.advanceNextNonspace();
                    self.advanceOffset(lm.marker_len, false);

                    const spaces_start_col = self.column;
                    const spaces_start_off = self.offset;
                    const saved_partial = self.partially_consumed_tab;
                    while (self.offset < self.line.len and (self.line[self.offset] == ' ' or self.line[self.offset] == '\t') and (self.column - spaces_start_col) < 5) {
                        self.advanceOffset(1, true);
                    }
                    const blank_item = self.offset >= self.line.len;
                    const spaces_after = self.column - spaces_start_col;
                    var padding: usize = lm.marker_len + spaces_after;
                    if (spaces_after >= 5 or spaces_after < 1 or blank_item) {
                        padding = lm.marker_len + 1;
                        self.column = spaces_start_col;
                        self.offset = spaces_start_off;
                        self.partially_consumed_tab = saved_partial;
                        if (self.offset < self.line.len and (self.line[self.offset] == ' ' or self.line[self.offset] == '\t')) {
                            self.advanceOffset(1, true);
                        }
                    }

                    if (container.kind != .list or !listsMatch(container, lm)) {
                        container = try self.addChild(.list);
                        container.data = .{
                            .list = .{
                                .list_type = lm.list_type,
                                .start = lm.start,
                                .delim = lm.delim,
                                .bullet = lm.bullet,
                                .tight = true,
                            },
                        };
                    }

                    container = try self.addChild(.item);
                    container.data = .{
                        .list = .{
                            .list_type = lm.list_type,
                            .start = lm.start,
                            .delim = lm.delim,
                            .bullet = lm.bullet,
                            .marker_offset = @intCast(@min(lm.marker_offset, std.math.maxInt(u16))),
                            .padding = @intCast(@min(padding, std.math.maxInt(u16))),
                            .tight = true,
                        },
                    };
                    continue;
                }
            }

            // (h) Indented code block
            if (self.indented and self.tip.kind != .paragraph and !self.blank) {
                self.advanceOffset(4, true);
                container = try self.addChild(.code_block);
                container.data = .{ .code_block = .{ .is_fenced = false } };
                matched_leaf = true;
                break;
            }

            break;
        }

        // 3. Add remaining text on the line to tip / container
        if (!self.all_closed and !self.blank and self.tip.kind == .paragraph) {
            try self.addLine(self.tip);
        } else {
            try self.closeUnmatchedBlocks();

            if (self.blank and container.last_child != null) {
                container.last_child.?.last_line_blank = true;
            }

            const last_line_blank = self.blank and
                !(container.kind == .block_quote or
                    (container.kind == .code_block and container.data.code_block.is_fenced) or
                    (container.kind == .item and container.first_child == null));

            var anc: ?*ast.Node = container;
            while (anc) |a| {
                a.last_line_blank = last_line_blank;
                anc = a.parent;
            }

            switch (container.kind) {
                .code_block => try self.addLine(container),
                .html_block => {
                    try self.addLine(container);
                    if (matchHtmlBlockEnd(container.data.html_block_type, self.line[self.offset..])) {
                        try self.finalize(container);
                        self.setTip(container.parent orelse self.doc.root);
                    }
                },
                .paragraph => {
                    self.advanceNextNonspace();
                    try self.addLine(container);
                },
                else => {
                    if (!self.blank) {
                        self.advanceNextNonspace();
                        container = try self.addChild(.paragraph);
                        try self.addLine(container);
                    }
                },
            }
        }
    }

    fn setTip(self: *BlockParser, node: *ast.Node) void {
        self.tip = node;
        var d: usize = 0;
        var cur: ?*ast.Node = node;
        while (cur) |c| {
            if (c.parent == null) break;
            d += 1;
            cur = c.parent;
        }
        self.tip_depth = d;
    }

    fn closeUnmatchedBlocks(self: *BlockParser) ast.ParseError!void {
        if (!self.all_closed) {
            while (self.oldtip != self.last_matched_container) {
                const parent = self.oldtip.parent orelse self.doc.root;
                try self.finalize(self.oldtip);
                self.oldtip = parent;
            }
            self.setTip(self.last_matched_container);
            self.all_closed = true;
        }
    }

    fn addChild(self: *BlockParser, kind: ast.NodeKind) ast.ParseError!*ast.Node {
        try self.closeUnmatchedBlocks();
        while (!canContain(self.tip.kind, kind)) {
            const parent = self.tip.parent orelse self.doc.root;
            try self.finalize(self.tip);
            self.tip = parent;
            if (self.tip_depth > 0) self.tip_depth -= 1;
        }
        if (self.tip_depth + 1 > limits.max_nesting_depth) {
            return error.DepthLimitExceeded;
        }
        const child = try self.doc.createNode(kind);
        self.tip.appendChild(child);
        self.tip = child;
        self.tip_depth += 1;
        return child;
    }

    fn addLine(self: *BlockParser, node: *ast.Node) ast.ParseError!void {
        if (self.partially_consumed_tab) {
            self.offset += 1;
            const chars_to_tab = 4 - (self.column % 4);
            try node.literal.appendNTimes(self.alloc, ' ', chars_to_tab);
        }
        if (self.offset < self.line.len) {
            try node.literal.appendSlice(self.alloc, self.line[self.offset..]);
        }
        try node.literal.append(self.alloc, '\n');
    }

    fn finalize(self: *BlockParser, block: *ast.Node) ast.ParseError!void {
        if (!block.open) return;
        block.open = false;

        switch (block.kind) {
            .paragraph => {
                try self.extractLinkRefDefs(block);
                if (block.literal.items.len == 0) {
                    block.unlink();
                }
            },
            .code_block => {
                if (!block.data.code_block.is_fenced) {
                    var end = block.literal.items.len;
                    while (end > 0) {
                        var line_start = end;
                        if (line_start > 0 and block.literal.items[line_start - 1] == '\n') line_start -= 1;
                        while (line_start > 0 and block.literal.items[line_start - 1] != '\n') : (line_start -= 1) {}
                        const seg = block.literal.items[line_start..end];
                        if (isRestBlank(seg)) {
                            end = line_start;
                        } else {
                            break;
                        }
                    }
                    block.literal.items.len = end;
                }
            },
            .list => {
                var item = block.first_child;
                while (item) |it| : (item = it.next) {
                    if (endsWithBlankLine(it) and it.next != null) {
                        block.data.list.tight = false;
                        break;
                    }
                    var sub = it.first_child;
                    while (sub) |s| : (sub = s.next) {
                        if (endsWithBlankLine(s) and (it.next != null or s.next != null)) {
                            block.data.list.tight = false;
                            break;
                        }
                    }
                    if (!block.data.list.tight) break;
                }
            },
            else => {},
        }
    }

    fn endsWithBlankLine(block: *ast.Node) bool {
        var cur: ?*ast.Node = block;
        while (cur) |b| {
            if (b.last_line_blank) return true;
            if (!b.last_line_checked and (b.kind == .list or b.kind == .item)) {
                b.last_line_checked = true;
                cur = b.last_child;
            } else {
                b.last_line_checked = true;
                break;
            }
        }
        return false;
    }

    /// Extracts zero or more CommonMark §4.7 link reference definitions in-place (zero dead arena bytes).
    fn extractLinkRefDefs(self: *BlockParser, para: *ast.Node) ast.ParseError!void {
        var text = para.literal.items;
        var consumed_total: usize = 0;
        while (text.len > 0) {
            var lead: usize = 0;
            while (lead < 3 and lead < text.len and text[lead] == ' ') : (lead += 1) {}
            if (lead >= text.len or text[lead] != '[') break;
            const consumed = try self.parseLinkRefDef(text[lead..]);
            if (consumed == 0) break;
            const step = lead + consumed;
            text = text[step..];
            consumed_total += step;
        }
        if (consumed_total > 0) {
            const rem_len = para.literal.items.len - consumed_total;
            if (rem_len > 0) {
                std.mem.copyForwards(u8, para.literal.items[0..rem_len], para.literal.items[consumed_total..]);
            }
            para.literal.items.len = rem_len;
        }
    }

    fn parseLinkRefDef(self: *BlockParser, s: []const u8) ast.ParseError!usize {
        if (s.len < 4 or s[0] != '[') return 0;
        var i: usize = 1;
        var label_len: usize = 0;
        var has_nonspace = false;
        while (i < s.len and label_len <= 999) {
            if (s[i] == '\\' and i + 1 < s.len) {
                i += 2;
                label_len += 2;
                has_nonspace = true;
                continue;
            }
            if (s[i] == '[') return 0;
            if (s[i] == ']') break;
            if (s[i] != ' ' and s[i] != '\t' and s[i] != '\n') has_nonspace = true;
            i += 1;
            label_len += 1;
        }
        if (!has_nonspace or label_len > 999 or i >= s.len or s[i] != ']') return 0;
        const raw_label = s[1..i];
        i += 1;
        if (i >= s.len or s[i] != ':') return 0;
        i += 1;

        i = skipSpacesAndOneNewline(s, i);
        if (i >= s.len) return 0;

        const dest_res = parseLinkDestination(s, i) orelse return 0;
        i = dest_res.next;
        const before_title = i;

        var title_raw: []const u8 = "";
        const after_ws = skipSpacesAndOneNewline(s, i);
        const had_sep = after_ws > i;
        var parsed_title = false;
        if (had_sep and after_ws < s.len) {
            if (parseLinkTitle(s, after_ws)) |t_res| {
                var k = t_res.next;
                while (k < s.len and (s[k] == ' ' or s[k] == '\t')) : (k += 1) {}
                if (k >= s.len or s[k] == '\n') {
                    title_raw = t_res.slice;
                    i = if (k < s.len and s[k] == '\n') k + 1 else k;
                    parsed_title = true;
                }
            }
        }

        if (!parsed_title) {
            var k = before_title;
            while (k < s.len and (s[k] == ' ' or s[k] == '\t')) : (k += 1) {}
            if (k < s.len and s[k] != '\n') return 0;
            i = if (k < s.len and s[k] == '\n') k + 1 else k;
        }

        const norm_label = try ent.normalizeLabel(self.scratch, raw_label);
        if (norm_label.len == 0) return 0;

        if (!self.doc.refmap.contains(norm_label)) {
            const key_owned = try self.alloc.dupe(u8, norm_label);
            const url = try ent.unescapeString(self.alloc, dest_res.slice);
            const title = if (title_raw.len > 0) try ent.unescapeString(self.alloc, title_raw) else "";
            try self.doc.refmap.put(self.alloc, key_owned, .{ .url = url, .title = title });
        }
        return i;
    }

    const ListMarker = struct {
        list_type: ast.ListType,
        start: u32 = 1,
        delim: u8 = '.',
        bullet: u8 = '-',
        marker_len: usize,
        marker_offset: usize,
    };

    fn parseListMarker(self: *const BlockParser, in_para: bool) ?ListMarker {
        const s = self.line[self.next_nonspace..];
        if (s.len == 0) return null;

        if (s[0] == '-' or s[0] == '+' or s[0] == '*') {
            if (s.len > 1 and s[1] != ' ' and s[1] != '\t') return null;
            if (in_para and isRestBlank(s[1..])) return null;
            return .{
                .list_type = .bullet,
                .bullet = s[0],
                .marker_len = 1,
                .marker_offset = self.indent,
            };
        }

        if (std.ascii.isDigit(s[0])) {
            var k: usize = 0;
            while (k < s.len and k < 9 and std.ascii.isDigit(s[k])) : (k += 1) {}
            if (k == 0 or k >= s.len) return null;
            const delim = s[k];
            if (delim != '.' and delim != ')') return null;
            if (k + 1 < s.len and s[k + 1] != ' ' and s[k + 1] != '\t') return null;
            const start = std.fmt.parseInt(u32, s[0..k], 10) catch return null;
            if (in_para) {
                if (start != 1) return null;
                if (isRestBlank(s[k + 1 ..])) return null;
            }
            return .{
                .list_type = .ordered,
                .start = start,
                .delim = delim,
                .marker_len = k + 1,
                .marker_offset = self.indent,
            };
        }

        return null;
    }

    fn listsMatch(list: *const ast.Node, lm: ListMarker) bool {
        if (list.data.list.list_type != lm.list_type) return false;
        return switch (lm.list_type) {
            .bullet => list.data.list.bullet == lm.bullet,
            .ordered => list.data.list.delim == lm.delim,
        };
    }
};

fn canContain(parent: ast.NodeKind, child: ast.NodeKind) bool {
    return switch (parent) {
        .document, .block_quote, .item => child != .item,
        .list => child == .item,
        else => false,
    };
}

fn isRestBlank(s: []const u8) bool {
    for (s) |c| {
        if (c != ' ' and c != '\t' and c != '\n' and c != '\r') return false;
    }
    return true;
}

const AtxHeading = struct { level: u8, content: []const u8 };

fn parseAtxHeading(s: []const u8) ?AtxHeading {
    var level: usize = 0;
    while (level < s.len and level < 7 and s[level] == '#') : (level += 1) {}
    if (level == 0 or level > 6) return null;
    if (level < s.len and s[level] != ' ' and s[level] != '\t') return null;

    var start = level;
    while (start < s.len and (s[start] == ' ' or s[start] == '\t')) : (start += 1) {}
    var end = s.len;
    while (end > start and (s[end - 1] == ' ' or s[end - 1] == '\t')) : (end -= 1) {}

    var h = end;
    while (h > start and s[h - 1] == '#') : (h -= 1) {}
    if (h < end) {
        if (h == start) {
            end = start;
        } else if (s[h - 1] == ' ' or s[h - 1] == '\t') {
            end = h;
            while (end > start and (s[end - 1] == ' ' or s[end - 1] == '\t')) : (end -= 1) {}
        }
    }

    return .{ .level = @intCast(level), .content = s[start..end] };
}

const CodeFence = struct { char: u8, len: usize, info: []const u8 };

fn parseCodeFenceOpen(s: []const u8) ?CodeFence {
    const ch = s[0];
    var len: usize = 0;
    while (len < s.len and s[len] == ch) : (len += 1) {}
    if (len < 3) return null;

    const rest = std.mem.trim(u8, s[len..], " \t");
    if (ch == '`' and std.mem.indexOfScalar(u8, rest, '`') != null) return null;
    return .{ .char = ch, .len = len, .info = rest };
}

fn matchSetextUnderline(s: []const u8) ?u8 {
    const ch = s[0];
    if (ch != '=' and ch != '-') return null;
    var i: usize = 0;
    while (i < s.len and s[i] == ch) : (i += 1) {}
    if (!isRestBlank(s[i..])) return null;
    return if (ch == '=') 1 else 2;
}

fn matchThematicBreak(s: []const u8) bool {
    const ch = s[0];
    if (ch != '*' and ch != '-' and ch != '_') return false;
    var count: usize = 0;
    for (s) |c| {
        if (c == ch) {
            count += 1;
        } else if (c != ' ' and c != '\t') {
            return false;
        }
    }
    return count >= 3;
}

/// Strictly sorted alphabetically for O(log N) binary search.
const html_type6_tags = [_][]const u8{
    "address", "article",  "aside",   "base",     "basefont", "blockquote", "body",
    "caption", "center",   "col",     "colgroup", "dd",       "details",    "dialog",
    "dir",     "div",      "dl",      "dt",       "fieldset", "figcaption", "figure",
    "footer",  "form",     "frame",   "frameset", "h1",       "h2",         "h3",
    "h4",      "h5",       "h6",      "head",     "header",   "hr",         "html",
    "iframe",  "legend",   "li",      "link",     "main",     "menu",       "menuitem",
    "nav",     "noframes", "ol",      "optgroup", "option",   "p",          "param",
    "search",  "section",  "summary", "table",    "tbody",    "td",         "tfoot",
    "th",      "thead",    "title",   "tr",       "track",    "ul",
};

fn isHtmlType6Tag(s: []const u8) bool {
    var lower_buf: [16]u8 = undefined;
    var n: usize = 0;
    while (n < s.len) : (n += 1) {
        const c = s[n];
        if (std.ascii.isAlphanumeric(c)) {
            if (n >= lower_buf.len) return false;
            lower_buf[n] = std.ascii.toLower(c);
        } else break;
    }
    if (n == 0) return false;
    // Must be followed by EOL, space, tab, `>`, or `/>`
    if (n < s.len) {
        const next = s[n];
        const valid_term = next == ' ' or next == '\t' or next == '>' or
            (next == '/' and n + 1 < s.len and s[n + 1] == '>');
        if (!valid_term) return false;
    }
    const key = lower_buf[0..n];
    var lo: usize = 0;
    var hi: usize = html_type6_tags.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, key, html_type6_tags[mid])) {
            .eq => return true,
            .lt => hi = mid,
            .gt => lo = mid + 1,
        }
    }
    return false;
}

fn matchHtmlBlockStart(s: []const u8, allow_type7: bool) ?u8 {
    if (s.len < 2 or s[0] != '<') return null;

    if (std.mem.startsWith(u8, s, "<!--")) return 2;
    if (std.mem.startsWith(u8, s, "<?")) return 3;
    if (std.mem.startsWith(u8, s, "<![CDATA[")) return 5;
    if (s.len >= 3 and s[1] == '!' and std.ascii.isAlphabetic(s[2])) return 4;

    for ([_][]const u8{ "pre", "script", "style", "textarea" }) |t1| {
        if (s.len >= 1 + t1.len and std.ascii.eqlIgnoreCase(s[1 .. 1 + t1.len], t1)) {
            if (s.len == 1 + t1.len or s[1 + t1.len] == ' ' or s[1 + t1.len] == '\t' or s[1 + t1.len] == '>') {
                return 1;
            }
        }
    }

    const tag_start: usize = if (s[1] == '/') 2 else 1;
    if (isHtmlType6Tag(s[tag_start..])) return 6;

    if (allow_type7) {
        if (matchCompleteHtmlTagLine(s)) return 7;
    }

    return null;
}

fn matchHtmlBlockEnd(htype: u8, s: []const u8) bool {
    return switch (htype) {
        1 => containsCI(s, "</pre>") or containsCI(s, "</script>") or containsCI(s, "</style>") or containsCI(s, "</textarea>"),
        2 => std.mem.indexOf(u8, s, "-->") != null,
        3 => std.mem.indexOf(u8, s, "?>") != null,
        4 => std.mem.indexOfScalar(u8, s, '>') != null,
        5 => std.mem.indexOf(u8, s, "]]>") != null,
        else => false,
    };
}

fn containsCI(haystack: []const u8, needle: []const u8) bool {
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn matchCompleteHtmlTagLine(s: []const u8) bool {
    const end = matchRawHtmlTag(s) orelse return false;
    return isRestBlank(s[end..]);
}

pub fn matchRawHtmlTag(s: []const u8) ?usize {
    if (s.len < 3 or s[0] != '<') return null;
    var i: usize = 1;
    if (s[i] == '/') {
        i += 1;
        if (i >= s.len or !std.ascii.isAlphabetic(s[i])) return null;
        i += 1;
        while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '-')) : (i += 1) {}
        while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\n')) : (i += 1) {}
        if (i >= s.len or s[i] != '>') return null;
        return i + 1;
    }

    if (!std.ascii.isAlphabetic(s[i])) return null;
    i += 1;
    while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '-')) : (i += 1) {}

    while (i < s.len) {
        const ws_start = i;
        while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\n')) : (i += 1) {}
        if (i >= s.len) return null;
        if (s[i] == '>') return i + 1;
        if (s[i] == '/' and i + 1 < s.len and s[i + 1] == '>') return i + 2;
        if (i == ws_start) return null;

        if (!(std.ascii.isAlphabetic(s[i]) or s[i] == '_' or s[i] == ':')) return null;
        i += 1;
        while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_' or s[i] == '.' or s[i] == ':' or s[i] == '-')) : (i += 1) {}

        const after_name = i;
        while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\n')) : (i += 1) {}
        if (i < s.len and s[i] == '=') {
            i += 1;
            while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\n')) : (i += 1) {}
            if (i >= s.len) return null;
            if (s[i] == '"' or s[i] == '\'') {
                const q = s[i];
                i += 1;
                while (i < s.len and s[i] != q) : (i += 1) {}
                if (i >= s.len) return null;
                i += 1;
            } else {
                const vstart = i;
                while (i < s.len and s[i] != ' ' and s[i] != '\t' and s[i] != '\n' and
                    s[i] != '"' and s[i] != '\'' and s[i] != '=' and s[i] != '<' and s[i] != '>' and s[i] != '`') : (i += 1)
                {}
                if (i == vstart) return null;
            }
        } else {
            i = after_name;
        }
    }
    return null;
}

pub fn skipSpacesAndOneNewline(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t')) : (i += 1) {}
    if (i < s.len and s[i] == '\n') {
        i += 1;
        while (i < s.len and (s[i] == ' ' or s[i] == '\t')) : (i += 1) {}
    }
    return i;
}

pub const SliceResult = struct { slice: []const u8, next: usize };

pub fn parseLinkDestination(s: []const u8, start: usize) ?SliceResult {
    if (start >= s.len) return null;
    if (s[start] == '<') {
        var i = start + 1;
        while (i < s.len) {
            if (s[i] == '\\' and i + 1 < s.len and ent.isAsciiPunct(s[i + 1])) {
                i += 2;
                continue;
            }
            if (s[i] == '\n' or s[i] == '<') return null;
            if (s[i] == '>') return .{ .slice = s[start + 1 .. i], .next = i + 1 };
            i += 1;
        }
        return null;
    }

    var i = start;
    var parens: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '\\' and i + 1 < s.len and ent.isAsciiPunct(s[i + 1])) {
            i += 2;
            continue;
        }
        if (c <= 0x20 or c == 0x7F) break;
        if (c == '(') {
            parens += 1;
            if (parens > 32) return null;
        } else if (c == ')') {
            if (parens == 0) break;
            parens -= 1;
        }
        i += 1;
    }
    if (parens != 0 or i == start) return null;
    return .{ .slice = s[start..i], .next = i };
}

pub fn parseLinkTitle(s: []const u8, start: usize) ?SliceResult {
    if (start >= s.len) return null;
    const open = s[start];
    const close: u8 = switch (open) {
        '"' => '"',
        '\'' => '\'',
        '(' => ')',
        else => return null,
    };
    var i = start + 1;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len and ent.isAsciiPunct(s[i + 1])) {
            i += 2;
            continue;
        }
        if (s[i] == close) return .{ .slice = s[start + 1 .. i], .next = i + 1 };
        if (open == '(' and s[i] == '(') return null;
        if (s[i] == '\n') {
            var k = i + 1;
            while (k < s.len and (s[k] == ' ' or s[k] == '\t')) : (k += 1) {}
            if (k < s.len and s[k] == '\n') return null;
        }
        i += 1;
    }
    return null;
}
