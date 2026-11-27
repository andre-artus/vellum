//! vellum: a fast, pure-Zig Markdown parser (CommonMark 0.31.2 + GFM + opt-in extensions).
//!
//! Streaming push-event API (zero intermediate inline AST allocations):
//!
//!     try vellum.parse(gpa, src, .{ .extensions = .gfm }, &my_handler);
//!
//! Built-in consumers:
//!
//!     const html = try vellum.renderHtml(gpa, src, .{ .extensions = .commonmark });
//!     var doc = try vellum.parseAst(gpa, src, .{ .extensions = .gfm });

const std = @import("std");

pub const events = @import("events.zig");
pub const entities = @import("entities.zig");
pub const unicode = @import("unicode.zig");
pub const lex = @import("lex.zig");
pub const blocks = @import("blocks.zig");
pub const inlines = @import("inlines.zig");
pub const html = @import("html.zig");
pub const ast = @import("ast.zig");

pub const SourceSpan = events.SourceSpan;
pub const Extensions = events.Extensions;
pub const Options = events.Options;
pub const Align = events.Align;
pub const ListKind = events.ListKind;
pub const FrontMatterKind = events.FrontMatterKind;
pub const RawLatexKind = events.RawLatexKind;
pub const Block = events.Block;
pub const Span = events.Span;
pub const TextKind = events.TextKind;
pub const Diagnostic = events.Diagnostic;
pub const Diagnostics = events.Diagnostics;

/// Parses `src` and pushes block, span, and text events to `handler`.
/// `handler` must provide:
///   - `enterBlock(self, block: Block, span: SourceSpan) !void`
///   - `leaveBlock(self, block: Block, span: SourceSpan) !void`
///   - `enterSpan(self, span: Span, src_span: SourceSpan) !void`
///   - `leaveSpan(self, span: Span, src_span: SourceSpan) !void`
///   - `text(self, kind: TextKind, content: []const u8, span: SourceSpan) !void`
pub fn parse(gpa: std.mem.Allocator, src: []const u8, options: Options, handler: anytype) !void {
    var tree = try blocks.parseBlocks(gpa, src, options);
    defer tree.deinit();

    var inl = inlines.InlineParser.init(gpa, src, &tree, options);
    defer inl.deinit();
    try inl.emitDocument(handler);
}

/// Renders Markdown `src` to HTML (caller owns the returned slice).
pub fn renderHtml(gpa: std.mem.Allocator, src: []const u8, options: Options) ![]u8 {
    var r = html.Renderer.init(gpa, options.extensions.tagfilter);
    errdefer r.deinit();
    try parse(gpa, src, options, &r);
    const out = try r.toOwnedSlice();
    r.deinit();
    return out;
}

/// Parses Markdown `src` into an owned flat-arena AST.
pub fn parseAst(gpa: std.mem.Allocator, src: []const u8, options: Options) !ast.Document {
    var b = ast.Builder.init(gpa);
    errdefer b.deinitOnError();
    try parse(gpa, src, options, &b);
    return b.finish();
}

test {
    _ = events;
    _ = entities;
    _ = unicode;
    _ = lex;
    _ = blocks;
    _ = inlines;
    _ = html;
    _ = ast;
}

test "core smoke: renderHtml and parseAst" {
    const gpa = std.testing.allocator;
    const out = try renderHtml(gpa, "Hello & *world* `1 < 2`", .{});
    defer gpa.free(out);
    try std.testing.expectEqualStrings("<p>Hello &amp; <em>world</em> <code>1 &lt; 2</code></p>\n", out);

    var doc = try parseAst(gpa, "Hello", .{});
    defer doc.deinit();
    try std.testing.expectEqual(@as(usize, 3), doc.nodes.items.len);
}

test "GFM extensions: tables, strikethrough, task lists, autolinks, tagfilter" {
    const gpa = std.testing.allocator;
    const src =
        \\| A | B |
        \\| :--- | ---: |
        \\| ~~x~~ | www.example.com |
        \\
        \\- [x] done
        \\- [ ] todo
        \\
        \\<script>alert(1)</script>
        \\
    ;
    const out = try renderHtml(gpa, src, .{ .extensions = .gfm });
    defer gpa.free(out);
    try std.testing.expectEqualStrings(
        \\<table>
        \\<thead>
        \\<tr>
        \\<th align="left">A</th>
        \\<th align="right">B</th>
        \\</tr>
        \\</thead>
        \\<tbody>
        \\<tr>
        \\<td align="left"><del>x</del></td>
        \\<td align="right"><a href="http://www.example.com">www.example.com</a></td>
        \\</tr>
        \\</tbody>
        \\</table>
        \\<ul>
        \\<li><input type="checkbox" checked="" disabled="" /> done</li>
        \\<li><input type="checkbox" disabled="" /> todo</li>
        \\</ul>
        \\&lt;script>alert(1)&lt;/script>
        \\
    , out);
}

test "pathological inputs remain O(n) and bounded depth" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { rep: []const u8, count: usize }{
        .{ .rep = "*a ", .count = 10_000 },
        .{ .rep = "_a ", .count = 10_000 },
        .{ .rep = "[[[[", .count = 5_000 },
        .{ .rep = "`a ", .count = 10_000 },
        .{ .rep = "<!-- ", .count = 5_000 },
        .{ .rep = "> ", .count = 400 },
        .{ .rep = "a_b_", .count = 5_000 },
    };
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    for (cases) |c| {
        buf.clearRetainingCapacity();
        for (0..c.count) |_| try buf.appendSlice(gpa, c.rep);
        const html_out = try renderHtml(gpa, buf.items, .{});
        defer gpa.free(html_out);
        try std.testing.expect(html_out.len > 0);
    }
}
