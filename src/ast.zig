//! Optional flat-arena AST consumer built directly on top of `vellum.parse()`.
//!
//! Callers that want an inspectable tree (e.g. linters, converters, static analyzers) can
//! call `vellum.parseAst()`, while streaming consumers like `mdview` or `renderHtml` pay
//! zero AST allocation cost.

const std = @import("std");
const ev = @import("events.zig");

pub const NodeKind = union(enum) {
    block: ev.Block,
    span: ev.Span,
    text: struct { kind: ev.TextKind, content: []const u8 },
};

pub const none: u32 = std.math.maxInt(u32);

pub const Node = struct {
    kind: NodeKind,
    source: ev.SourceSpan,
    parent: u32 = none,
    first_child: u32 = none,
    last_child: u32 = none,
    next_sibling: u32 = none,
};

pub const Document = struct {
    arena: std.heap.ArenaAllocator,
    nodes: std.ArrayList(Node) = .empty,

    pub fn deinit(self: *Document) void {
        self.nodes.deinit(self.arena.child_allocator);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn root(self: *const Document) ?u32 {
        return if (self.nodes.items.len > 0) 0 else null;
    }
};

pub const Builder = struct {
    doc: Document,
    stack: std.ArrayList(u32) = .empty,

    pub fn init(gpa: std.mem.Allocator) Builder {
        return .{ .doc = .{ .arena = .init(gpa) } };
    }

    pub fn deinitOnError(self: *Builder) void {
        self.stack.deinit(self.doc.arena.child_allocator);
        self.doc.deinit();
    }

    pub fn finish(self: *Builder) Document {
        self.stack.deinit(self.doc.arena.child_allocator);
        return self.doc;
    }

    fn appendNode(self: *Builder, kind: NodeKind, source: ev.SourceSpan) !u32 {
        const gpa = self.doc.arena.child_allocator;
        const idx: u32 = @intCast(self.doc.nodes.items.len);
        const parent = if (self.stack.items.len > 0) self.stack.items[self.stack.items.len - 1] else none;
        try self.doc.nodes.append(gpa, .{ .kind = kind, .source = source, .parent = parent });
        if (parent != none) {
            const p = &self.doc.nodes.items[parent];
            if (p.first_child == none) {
                p.first_child = idx;
                p.last_child = idx;
            } else {
                self.doc.nodes.items[p.last_child].next_sibling = idx;
                p.last_child = idx;
            }
        }
        return idx;
    }

    pub fn enterBlock(self: *Builder, block: ev.Block, span: ev.SourceSpan) !void {
        const idx = try self.appendNode(.{ .block = try dupeBlock(self.doc.arena.allocator(), block) }, span);
        try self.stack.append(self.doc.arena.child_allocator, idx);
    }

    pub fn leaveBlock(self: *Builder, _: ev.Block, span: ev.SourceSpan) !void {
        if (self.stack.pop()) |idx| self.doc.nodes.items[idx].source.end = span.end;
    }

    pub fn enterSpan(self: *Builder, span_ev: ev.Span, span: ev.SourceSpan) !void {
        const idx = try self.appendNode(.{ .span = try dupeSpan(self.doc.arena.allocator(), span_ev) }, span);
        try self.stack.append(self.doc.arena.child_allocator, idx);
    }

    pub fn leaveSpan(self: *Builder, _: ev.Span, span: ev.SourceSpan) !void {
        if (self.stack.pop()) |idx| self.doc.nodes.items[idx].source.end = span.end;
    }

    pub fn text(self: *Builder, kind: ev.TextKind, content: []const u8, span: ev.SourceSpan) !void {
        const copy = try self.doc.arena.allocator().dupe(u8, content);
        _ = try self.appendNode(.{ .text = .{ .kind = kind, .content = copy } }, span);
    }
};

fn dupeBlock(a: std.mem.Allocator, b: ev.Block) !ev.Block {
    return switch (b) {
        .front_matter => |fm| .{ .front_matter = .{ .kind = fm.kind, .raw = try a.dupe(u8, fm.raw) } },
        .callout => |c| .{ .callout = .{
            .kind_name = try a.dupe(u8, c.kind_name),
            .foldable = c.foldable,
            .attrs = try a.dupe(u8, c.attrs),
        } },
        .heading => |h| .{ .heading = .{
            .level = h.level,
            .id = if (h.id.len > 0) try a.dupe(u8, h.id) else "",
        } },
        .code_block => |cb| .{ .code_block = .{
            .fenced = cb.fenced,
            .fence_char = cb.fence_char,
            .info = try a.dupe(u8, cb.info),
            .lang = try a.dupe(u8, cb.lang),
        } },
        .raw_latex => |rl| .{ .raw_latex = .{ .kind = rl.kind, .env_name = try a.dupe(u8, rl.env_name) } },
        .table => |t| .{ .table = .{ .alignments = try a.dupe(ev.Align, t.alignments) } },
        // Preserve ref_count so AST consumers see all back-references for footnote definitions.
        .footnote_def => |fd| .{ .footnote_def = .{ .label = try a.dupe(u8, fd.label), .index = fd.index, .ref_count = fd.ref_count } },
        .anchor => |an| .{ .anchor = .{ .id = try a.dupe(u8, an.id), .attach_prev = an.attach_prev } },
        else => b,
    };
}

fn dupeSpan(a: std.mem.Allocator, s: ev.Span) !ev.Span {
    return switch (s) {
        .link => |l| .{ .link = .{ .href = try a.dupe(u8, l.href), .title = try a.dupe(u8, l.title), .autolink = l.autolink } },
        .image => |im| .{ .image = .{ .src = try a.dupe(u8, im.src), .title = try a.dupe(u8, im.title) } },
        .wikilink => |wl| .{ .wikilink = .{ .target = try a.dupe(u8, wl.target) } },
        // Preserve ref_num so AST consumers can distinguish repeated references to the same footnote.
        .footnote_ref => |fr| .{ .footnote_ref = .{ .label = try a.dupe(u8, fr.label), .index = fr.index, .ref_num = fr.ref_num } },
        .anchor => |an| .{ .anchor = .{ .id = try a.dupe(u8, an.id), .bracketed = an.bracketed } },
        else => s,
    };
}
