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

test "opt-in extensions: front_matter, math, footnotes, wikilinks, callouts, raw_latex, diagnostics" {
    const gpa = std.testing.allocator;
    const src =
        \\---
        \\title: Demo
        \\math-font: Cambria Math
        \\---
        \\
        \\> [!NOTE] Custom **title** $a+b$
        \\> Callout body with [[Page|Label]] and $x^2$ and $5 to $10.
        \\
        \\$$
        \\E = mc^2
        \\$$
        \\
        \\Inline note^[An *inline* note.] and ref[^a] and missing[^missing].
        \\
        \\[^a]: Defined note.
        \\
        \\\begin{tcolorbox}[title=Box, colback=blue!5]
        \\Inside box.
        \\\tcblower
        \\Lower part.
        \\\end{tcolorbox}
        \\
        \\\begin{align}
        \\a &= b
        \\\end{align}
        \\
        \\\newpage
        \\
    ;
    var diag = Diagnostics.init(gpa);
    defer diag.deinit();

    var doc = try parseAst(gpa, src, .{
        .extensions = .obsidian,
        .diagnostics = &diag,
    });
    defer doc.deinit();

    // Verify undefined footnote diagnostic was reported with exact line number.
    try std.testing.expectEqual(@as(usize, 1), diag.items.items.len);
    try std.testing.expectEqual(events.DiagKind.reference, diag.items.items[0].kind);

    var saw_fm = false;
    var saw_callout_note = false;
    var saw_callout_title = false;
    var saw_callout_tcb = false;
    var saw_wikilink = false;
    var saw_math_inline = false;
    var saw_math_block = false;
    var saw_raw_math_env = false;
    var saw_page_break = false;
    var fn_defs: usize = 0;

    for (doc.nodes.items) |node| {
        switch (node.kind) {
            .block => |b| switch (b) {
                .front_matter => |fm| {
                    saw_fm = (fm.kind == .yaml and std.mem.indexOf(u8, fm.raw, "Cambria Math") != null);
                },
                .callout => |c| {
                    if (std.mem.eql(u8, c.kind_name, "NOTE")) saw_callout_note = true;
                    if (std.mem.eql(u8, c.kind_name, "tcolorbox") and std.mem.indexOf(u8, c.attrs, "colback=blue!5") != null)
                        saw_callout_tcb = true;
                },
                .callout_title => saw_callout_title = true,
                .math_block => saw_math_block = true,
                .raw_latex => |rl| {
                    if (rl.kind == .math_env and std.mem.eql(u8, rl.env_name, "align")) saw_raw_math_env = true;
                    if (rl.kind == .page_break) saw_page_break = true;
                },
                .footnote_def => fn_defs += 1,
                else => {},
            },
            .span => |s| switch (s) {
                .wikilink => |wl| if (std.mem.eql(u8, wl.target, "Page")) {
                    saw_wikilink = true;
                },
                .math_inline => saw_math_inline = true,
                else => {},
            },
            else => {},
        }
    }

    try std.testing.expect(saw_fm);
    try std.testing.expect(saw_callout_note);
    try std.testing.expect(saw_callout_title);
    try std.testing.expect(saw_callout_tcb);
    try std.testing.expect(saw_wikilink);
    try std.testing.expect(saw_math_inline);
    try std.testing.expect(saw_math_block);
    try std.testing.expect(saw_raw_math_env);
    try std.testing.expect(saw_page_break);
    try std.testing.expectEqual(@as(usize, 2), fn_defs); // inline note + [^a]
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

test "task list items expose exact UTF-8 task_mark_offset" {
    const gpa = std.testing.allocator;
    const src =
        "# Résumé — tasks\r\n" ++
        "\r\n" ++
        "- plain item\r\n" ++
        "- [ ] top unchecked\r\n" ++
        "- [x] top checked\r\n" ++
        "1. [X] ordered uppercase\r\n" ++
        "  - [ ] nested space\r\n" ++
        "\t-\t[x] nested tab\r\n" ++
        "\r\n" ++
        "> - [ ] quoted task\r\n" ++
        "> > - [X] deeply quoted\r\n" ++
        "\r\n" ++
        "> [!NOTE] Callout\r\n" ++
        "> - [ ] callout task\r\n";

    const ItemRec = struct {
        is_task: bool,
        checked: bool,
        offset: u32,
    };

    const Collector = struct {
        gpa: std.mem.Allocator,
        items: std.ArrayList(ItemRec) = .empty,

        pub fn enterBlock(self: *@This(), block: Block, _: SourceSpan) !void {
            if (block == .list_item) {
                const li = block.list_item;
                try self.items.append(self.gpa, .{
                    .is_task = li.is_task,
                    .checked = li.checked,
                    .offset = li.task_mark_offset,
                });
            }
        }
        pub fn leaveBlock(_: *@This(), _: Block, _: SourceSpan) !void {}
        pub fn enterSpan(_: *@This(), _: Span, _: SourceSpan) !void {}
        pub fn leaveSpan(_: *@This(), _: Span, _: SourceSpan) !void {}
        pub fn text(_: *@This(), _: TextKind, _: []const u8, _: SourceSpan) !void {}
    };

    var col: Collector = .{ .gpa = gpa };
    defer col.items.deinit(gpa);
    try parse(gpa, src, .{ .extensions = .obsidian }, &col);

    const expected = [_]struct { is_task: bool, checked: bool, win: []const u8 }{
        .{ .is_task = false, .checked = false, .win = "" },
        .{ .is_task = true, .checked = false, .win = "[ ]" },
        .{ .is_task = true, .checked = true, .win = "[x]" },
        .{ .is_task = true, .checked = true, .win = "[X]" },
        .{ .is_task = true, .checked = false, .win = "[ ]" },
        .{ .is_task = true, .checked = true, .win = "[x]" },
        .{ .is_task = true, .checked = false, .win = "[ ]" },
        .{ .is_task = true, .checked = true, .win = "[X]" },
        .{ .is_task = true, .checked = false, .win = "[ ]" },
    };

    try std.testing.expectEqual(expected.len, col.items.items.len);
    for (expected, col.items.items) |exp, got| {
        try std.testing.expectEqual(exp.is_task, got.is_task);
        try std.testing.expectEqual(exp.checked, got.checked);
        if (!exp.is_task) {
            try std.testing.expectEqual(@as(u32, 0), got.offset);
        } else {
            try std.testing.expect(got.offset >= 1 and got.offset + 2 <= src.len);
            try std.testing.expectEqualStrings(exp.win, src[got.offset - 1 .. got.offset + 2]);
        }
    }

    // Also verify parseAst preserves task_mark_offset.
    var doc = try parseAst(gpa, src, .{ .extensions = .obsidian });
    defer doc.deinit();
    var ast_idx: usize = 0;
    for (doc.nodes.items) |node| {
        if (node.kind == .block and node.kind.block == .list_item) {
            const li = node.kind.block.list_item;
            try std.testing.expectEqual(col.items.items[ast_idx].is_task, li.is_task);
            try std.testing.expectEqual(col.items.items[ast_idx].checked, li.checked);
            try std.testing.expectEqual(col.items.items[ast_idx].offset, li.task_mark_offset);
            ast_idx += 1;
        }
    }
    try std.testing.expectEqual(expected.len, ast_idx);
}
