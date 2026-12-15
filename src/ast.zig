//! Arena-backed CommonMark 0.31.2 AST (Block & Inline nodes + Link Reference Map).
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const NodeKind = enum(u8) {
    // Container blocks
    document = 0,
    block_quote = 1,
    list = 2,
    item = 3,
    // Leaf blocks
    thematic_break = 4,
    heading = 5,
    code_block = 6,
    html_block = 7,
    paragraph = 8,
    // Inlines
    text = 9,
    softbreak = 10,
    linebreak = 11,
    code = 12,
    html_inline = 13,
    emph = 14,
    strong = 15,
    link = 16,
    image = 17,
};

pub const ListType = enum(u8) {
    bullet = 0,
    ordered = 1,
};

pub const LinkRef = struct {
    url: []const u8,
    title: []const u8,
};

pub const Node = struct {
    kind: NodeKind,
    parent: ?*Node = null,
    first_child: ?*Node = null,
    last_child: ?*Node = null,
    prev: ?*Node = null,
    next: ?*Node = null,

    // Block parser state
    open: bool = true,
    last_line_blank: bool = false,
    last_line_checked: bool = false,

    // Raw text content (for leaf blocks during Phase 1, or inline text/code/html)
    literal: std.ArrayListUnmanaged(u8) = .empty,

    // Heading level (1..6)
    heading_level: u8 = 0,

    // Code block fields
    is_fenced: bool = false,
    fence_char: u8 = 0,
    fence_len: usize = 0,
    fence_offset: usize = 0,
    info: []const u8 = "",

    // HTML block type (1..7)
    html_block_type: u8 = 0,

    // List / Item fields
    list_type: ListType = .bullet,
    list_tight: bool = true,
    list_start: u32 = 1,
    list_delim: u8 = '.', // '.' or ')'
    list_bullet: u8 = '-', // '-', '+', '*'
    list_marker_offset: usize = 0,
    list_padding: usize = 0,

    // Link / Image fields
    url: []const u8 = "",
    title: []const u8 = "",

    pub fn appendChild(self: *Node, child: *Node) void {
        child.unlink();
        child.parent = self;
        if (self.last_child) |last| {
            last.next = child;
            child.prev = last;
            self.last_child = child;
        } else {
            self.first_child = child;
            self.last_child = child;
        }
    }

    pub fn insertBefore(self: *Node, new_node: *Node) void {
        new_node.unlink();
        new_node.parent = self.parent;
        new_node.next = self;
        new_node.prev = self.prev;
        if (self.prev) |p| {
            p.next = new_node;
        } else if (self.parent) |par| {
            par.first_child = new_node;
        }
        self.prev = new_node;
    }

    pub fn insertAfter(self: *Node, new_node: *Node) void {
        new_node.unlink();
        new_node.parent = self.parent;
        new_node.prev = self;
        new_node.next = self.next;
        if (self.next) |n| {
            n.prev = new_node;
        } else if (self.parent) |par| {
            par.last_child = new_node;
        }
        self.next = new_node;
    }

    pub fn unlink(self: *Node) void {
        if (self.prev) |p| {
            p.next = self.next;
        } else if (self.parent) |par| {
            par.first_child = self.next;
        }
        if (self.next) |n| {
            n.prev = self.prev;
        } else if (self.parent) |par| {
            par.last_child = self.prev;
        }
        self.parent = null;
        self.prev = null;
        self.next = null;
    }

    pub fn isContainer(self: *const Node) bool {
        return switch (self.kind) {
            .document, .block_quote, .list, .item => true,
            else => false,
        };
    }
};

pub const Document = struct {
    arena: std.heap.ArenaAllocator,
    root: *Node,
    refmap: std.StringHashMapUnmanaged(LinkRef) = .empty,

    pub fn init(backing: Allocator) !Document {
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        const alloc = arena.allocator();
        const root = try alloc.create(Node);
        root.* = .{ .kind = .document, .open = true };
        return .{
            .arena = arena,
            .root = root,
            .refmap = .empty,
        };
    }

    pub fn deinit(self: *Document) void {
        self.arena.deinit();
    }

    pub fn allocator(self: *Document) Allocator {
        return self.arena.allocator();
    }

    pub fn createNode(self: *Document, kind: NodeKind) !*Node {
        const n = try self.allocator().create(Node);
        n.* = .{ .kind = kind, .open = true };
        return n;
    }
};
