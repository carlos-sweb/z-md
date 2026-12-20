//! CommonMark 0.31.2 character helpers, HTML5 entity decoding, backslash
//! unescaping, and Unicode punctuation / whitespace classification.
const std = @import("std");
const Allocator = std.mem.Allocator;
pub const entities_table = @import("entities_table.zig");

/// Branchless comptime lookup table for CommonMark §2.4 ASCII punctuation characters.
pub const ASCII_PUNCT_TABLE: [128]bool = blk: {
    var tbl: [128]bool = @splat(false);
    for ([_]u8{
        '!', '"', '#', '$', '%', '&', '\'', '(', ')',  '*', '+', ',', '-', '.', '/',
        ':', ';', '<', '=', '>', '?', '@',  '[', '\\', ']', '^', '_', '`', '{', '|',
        '}', '~',
    }) |ch| {
        tbl[ch] = true;
    }
    break :blk tbl;
};

/// CommonMark §2.4 ASCII punctuation characters (escapable with `\`).
pub inline fn isAsciiPunct(c: u8) bool {
    return c < 0x80 and ASCII_PUNCT_TABLE[c];
}

/// CommonMark §2.2 Unicode whitespace character.
pub inline fn isUnicodeWhitespace(cp: u21) bool {
    return switch (cp) {
        0x0009,
        0x000A,
        0x000C,
        0x000D,
        0x0020,
        0x00A0,
        0x1680,
        0x2000...0x200A,
        0x202F,
        0x205F,
        0x3000,
        => true,
        else => false,
    };
}

/// CommonMark §2.1 Unicode punctuation character (ASCII punct + Unicode P & S categories).
pub fn isUnicodePunct(cp: u21) bool {
    if (cp < 0x80) return isAsciiPunct(@intCast(cp));
    return switch (cp) {
        // Latin-1 punctuation & symbols
        0x00A1...0x00BF,
        0x00D7,
        0x00F7,
        // General Punctuation
        0x2010...0x2027,
        0x2030...0x205E,
        // Currency Symbols, Arrows, Math, Misc Symbols, Dingbats
        0x20A0...0x20CF,
        0x2190...0x27BF,
        // Supplemental Punctuation
        0x2E00...0x2E7F,
        // CJK Symbols & Punctuation
        0x3001...0x303F,
        // Fullwidth & Halfwidth ASCII punctuation/symbols
        0xFE10...0xFE19,
        0xFE30...0xFE6B,
        0xFF01...0xFF0F,
        0xFF1A...0xFF20,
        0xFF3B...0xFF40,
        0xFF5B...0xFF65,
        0xFFE0...0xFFEE,
        => true,
        else => false,
    };
}

/// Decodes one UTF-8 scalar value at `s[pos..]`. Returns replacement char U+FFFD on invalid bytes.
pub fn decodeUtf8At(s: []const u8, pos: usize) struct { cp: u21, len: u3 } {
    if (pos >= s.len) return .{ .cp = 0, .len = 0 };
    const b0 = s[pos];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
    const n = std.unicode.utf8ByteSequenceLength(b0) catch return .{ .cp = 0xFFFD, .len = 1 };
    if (pos + n > s.len) return .{ .cp = 0xFFFD, .len = 1 };
    const cp = std.unicode.utf8Decode(s[pos .. pos + n]) catch return .{ .cp = 0xFFFD, .len = 1 };
    return .{ .cp = cp, .len = n };
}

/// Decodes the UTF-8 scalar value immediately preceding `s[pos]`.
pub fn decodeUtf8Before(s: []const u8, pos: usize) u21 {
    if (pos == 0) return ' ';
    var i = pos - 1;
    while (i > 0 and (s[i] & 0xC0) == 0x80) : (i -= 1) {}
    return decodeUtf8At(s, i).cp;
}

/// Binary search in HTML5 named character references table (`name` must include trailing `;`).
fn lookupNamedEntity(name_with_semi: []const u8) ?[]const u8 {
    var lo: usize = 0;
    var hi: usize = entities_table.entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const entry = entities_table.entries[mid];
        switch (std.mem.order(u8, name_with_semi, entry.name)) {
            .eq => return entry.value,
            .lt => hi = mid,
            .gt => lo = mid + 1,
        }
    }
    return null;
}

pub const EntityResult = struct {
    consumed: usize,
    utf8_buf: [8]u8 = undefined,
    utf8_len: usize = 0,

    pub fn slice(self: *const EntityResult) []const u8 {
        return self.utf8_buf[0..self.utf8_len];
    }
};

/// Decodes a CommonMark §2.5 entity or numeric character reference starting at `s[0] == '&'`.
/// Returns null if not a valid entity reference.
pub fn decodeEntity(s: []const u8) ?EntityResult {
    if (s.len < 3 or s[0] != '&') return null;

    // Numeric character reference: `&#123;` (1..7 dec digits) or `&#x1A;` (1..6 hex digits)
    if (s[1] == '#') {
        if (s.len >= 4 and (s[2] == 'x' or s[2] == 'X')) {
            var i: usize = 3;
            var val: u32 = 0;
            var digits: usize = 0;
            while (i < s.len and s[i] != ';') : (i += 1) {
                const c = s[i];
                const d: u32 = switch (c) {
                    '0'...'9' => c - '0',
                    'a'...'f' => c - 'a' + 10,
                    'A'...'F' => c - 'A' + 10,
                    else => return null,
                };
                digits += 1;
                if (digits > 6) return null;
                val = (val << 4) | d;
            }
            if (digits == 0 or i >= s.len or s[i] != ';') return null;
            return encodeNumericCp(val, i + 1);
        } else {
            var i: usize = 2;
            var val: u32 = 0;
            var digits: usize = 0;
            while (i < s.len and s[i] != ';') : (i += 1) {
                const c = s[i];
                if (c < '0' or c > '9') return null;
                digits += 1;
                if (digits > 7) return null;
                val = val * 10 + (c - '0');
            }
            if (digits == 0 or i >= s.len or s[i] != ';') return null;
            return encodeNumericCp(val, i + 1);
        }
    }

    // Named entity: `&` + 2..31 ASCII alphanumeric chars + `;`
    var i: usize = 1;
    while (i < s.len and i <= entities_table.max_name_len and s[i] != ';') : (i += 1) {
        if (!std.ascii.isAlphanumeric(s[i])) return null;
    }
    if (i < 3 or i >= s.len or s[i] != ';') return null;

    const val = lookupNamedEntity(s[1 .. i + 1]) orelse return null;
    var res = EntityResult{ .consumed = i + 1, .utf8_len = val.len };
    @memcpy(res.utf8_buf[0..val.len], val);
    return res;
}

fn encodeNumericCp(val: u32, consumed: usize) EntityResult {
    const cp: u21 = if (val == 0 or val > 0x10FFFF or (val >= 0xD800 and val <= 0xDFFF))
        0xFFFD
    else
        @intCast(val);
    var res = EntityResult{ .consumed = consumed };
    res.utf8_len = std.unicode.utf8Encode(cp, &res.utf8_buf) catch 0;
    return res;
}

/// Unescapes CommonMark backslash escapes and HTML5 entities in a string
/// (used for link destinations, link titles, and fenced code info strings).
pub fn unescapeString(alloc: Allocator, s: []const u8) ![]u8 {
    if (std.mem.indexOfAny(u8, s, "\\&") == null) {
        return try alloc.dupe(u8, s);
    }
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.ensureTotalCapacity(alloc, s.len);

    var i: usize = 0;
    var chunk_start: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len and isAsciiPunct(s[i + 1])) {
            if (i > chunk_start) try out.appendSlice(alloc, s[chunk_start..i]);
            try out.append(alloc, s[i + 1]);
            i += 2;
            chunk_start = i;
        } else if (s[i] == '&') {
            if (decodeEntity(s[i..])) |ent| {
                if (i > chunk_start) try out.appendSlice(alloc, s[chunk_start..i]);
                try out.appendSlice(alloc, ent.slice());
                i += ent.consumed;
                chunk_start = i;
            } else {
                i += 1;
            }
        } else {
            i += 1;
        }
    }
    if (s.len > chunk_start) try out.appendSlice(alloc, s[chunk_start..]);
    return try out.toOwnedSlice(alloc);
}

/// Normalizes a CommonMark link reference label: trim, collapse internal
/// whitespace to single space, and Unicode case-fold (ASCII + common Latin/Greek).
pub fn normalizeLabel(alloc: Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    var i: usize = 0;
    // Skip leading whitespace
    while (i < raw.len and isSpaceOrNewline(raw[i])) : (i += 1) {}
    var end = raw.len;
    while (end > i and isSpaceOrNewline(raw[end - 1])) : (end -= 1) {}

    var prev_space = false;
    while (i < end) {
        const b = raw[i];
        if (isSpaceOrNewline(b)) {
            if (!prev_space) {
                try out.append(alloc, ' ');
                prev_space = true;
            }
            i += 1;
            continue;
        }
        prev_space = false;
        if (b < 0x80) {
            try out.append(alloc, std.ascii.toLower(b));
            i += 1;
        } else {
            const d = decodeUtf8At(raw, i);
            // CommonMark spec case-folding edge cases (ß -> ss, Latin-1 uppercase, Greek)
            if (d.cp == 0x00DF) { // ß -> ss
                try out.appendSlice(alloc, "ss");
            } else if (d.cp == 0x1E9E) { // ẞ -> ss
                try out.appendSlice(alloc, "ss");
            } else if (d.cp >= 0x00C0 and d.cp <= 0x00D6) {
                try appendUtf8(alloc, &out, d.cp + 32);
            } else if (d.cp >= 0x00D8 and d.cp <= 0x00DE) {
                try appendUtf8(alloc, &out, d.cp + 32);
            } else if (d.cp >= 0x0391 and d.cp <= 0x03A1) {
                try appendUtf8(alloc, &out, d.cp + 32);
            } else if (d.cp >= 0x03A3 and d.cp <= 0x03AB) {
                try appendUtf8(alloc, &out, d.cp + 32);
            } else {
                try out.appendSlice(alloc, raw[i .. i + d.len]);
            }
            i += d.len;
        }
    }
    return try out.toOwnedSlice(alloc);
}

inline fn isSpaceOrNewline(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\n' or b == '\r';
}

fn appendUtf8(alloc: Allocator, out: *std.ArrayListUnmanaged(u8), cp: u21) !void {
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch return;
    try out.appendSlice(alloc, buf[0..n]);
}
