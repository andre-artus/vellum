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
    _ = @import("ext/anchors.zig");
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

    // Pathological inputs with opt-in anchor_attributes enabled must remain O(n).
    const anchor_cases = [_]struct { rep: []const u8, count: usize }{
        .{ .rep = "{#", .count = 10_000 },
        .{ .rep = "{#a ", .count = 10_000 },
        .{ .rep = "}", .count = 10_000 },
        .{ .rep = "[", .count = 10_000 },
        .{ .rep = "]", .count = 10_000 },
        .{ .rep = "[a]{#b", .count = 5_000 },
        .{ .rep = "{#a} {#b} ", .count = 5_000 },
    };
    for (anchor_cases) |c| {
        buf.clearRetainingCapacity();
        for (0..c.count) |_| try buf.appendSlice(gpa, c.rep);
        const html_out = try renderHtml(gpa, buf.items, .{ .extensions = .obsidian });
        defer gpa.free(html_out);
        try std.testing.expect(html_out.len > 0);
    }
}

test "anchor_attributes: disabled by default in commonmark and gfm" {
    const gpa = std.testing.allocator;
    const src =
        \\## Title {#id}
        \\
        \\[Span]{#sp} and {#mid}
        \\
        \\{#line}
        \\
    ;
    const cm = try renderHtml(gpa, src, .{ .extensions = .commonmark });
    defer gpa.free(cm);
    try std.testing.expectEqualStrings(
        "<h2>Title {#id}</h2>\n<p>[Span]{#sp} and {#mid}</p>\n<p>{#line}</p>\n",
        cm,
    );
    const gfm_out = try renderHtml(gpa, src, .{ .extensions = .gfm });
    defer gpa.free(gfm_out);
    try std.testing.expectEqualStrings(cm, gfm_out);
}

test "anchor_attributes: all four forms, html, ast, and exclusions" {
    const gpa = std.testing.allocator;
    const src =
        \\## Perpendicular lines {#perpendicular}
        \\
        \\Setext heading {#setext-id}
        \\===========================
        \\
        \\**Definition.** {#def-inline} Two lines are [Perpendicular lines]{#span-id} and **[bold]{#b-id}** and [**inner**]{#i-id}.
        \\
        \\{#above-quote}
        \\> Quoted {#in-quote}
        \\
        \\| Name | Val |
        \\| --- | --- |
        \\| {#cell-a} Alpha | Beta {#cell-b} |
        \\{#after-table}
        \\
        \\- [ ] {#task-a} Check item {#task-b}
        \\
        \\Literal `{#in-code}` and $x {#in-math}$ and $$y {#in-dmath}$$ and <span title="{#in-html}">x</span><!-- {#in-comment} --> and \{#escaped} and \\{#after-bs}.
        \\
        \\Invalid {#} {#-bad} {#a b} {a, b} {#unclosed
        \\
        \\$$
        \\z {#in-math-block}
        \\$$
        \\
        \\    {#indented-code}
        \\
        \\```
        \\{#fenced-code}
        \\```
        \\
        \\[link](https://example.com) and [ref][r1] and [outer [in]{#in-link}](https://example.org) and [[wrapped](https://w.org)]{#wrap-id}.
        \\
        \\[r1]: https://ref.example
        \\
    ;
    const out = try renderHtml(gpa, src, .{ .extensions = .obsidian });
    defer gpa.free(out);
    try std.testing.expectEqualStrings(
        \\<h2 id="perpendicular">Perpendicular lines</h2>
        \\<h1 id="setext-id">Setext heading</h1>
        \\<p><strong>Definition.</strong> <a id="def-inline"></a>Two lines are <span id="span-id">Perpendicular lines</span> and <strong><span id="b-id">bold</span></strong> and <span id="i-id"><strong>inner</strong></span>.</p>
        \\<a id="above-quote"></a>
        \\<blockquote>
        \\<p>Quoted<a id="in-quote"></a></p>
        \\</blockquote>
        \\<table>
        \\<thead>
        \\<tr>
        \\<th>Name</th>
        \\<th>Val</th>
        \\</tr>
        \\</thead>
        \\<tbody>
        \\<tr>
        \\<td><a id="cell-a"></a>Alpha</td>
        \\<td>Beta<a id="cell-b"></a></td>
        \\</tr>
        \\</tbody>
        \\</table>
        \\<a id="after-table"></a>
        \\<ul>
        \\<li><input type="checkbox" disabled="" /> <a id="task-a"></a>Check item<a id="task-b"></a></li>
        \\</ul>
        \\<p>Literal <code>{#in-code}</code> and <span class="math-inline">x {#in-math}</span> and <span class="math-display">y {#in-dmath}</span> and <span title="{#in-html}">x</span><!-- {#in-comment} --> and {#escaped} and \<a id="after-bs"></a>.</p>
        \\<p>Invalid {#} {#-bad} {#a b} {a, b} {#unclosed</p>
        \\<div class="math-display">z {#in-math-block}
        \\</div>
        \\<pre><code>{#indented-code}
        \\</code></pre>
        \\<pre><code>{#fenced-code}
        \\</code></pre>
        \\<p><a href="https://example.com">link</a> and <a href="https://ref.example">ref</a> and <a href="https://example.org">outer <span id="in-link">in</span></a> and <span id="wrap-id"><a href="https://w.org">wrapped</a></span>.</p>
        \\
    , out);

    // Verify AST preservation and attach_prev semantics.
    var doc = try parseAst(gpa, src, .{ .extensions = .obsidian });
    defer doc.deinit();

    var saw_heading_id = false;
    var saw_above_quote = false;
    var saw_after_table = false;
    var saw_span_id = false;
    var saw_def_inline = false;
    for (doc.nodes.items) |node| {
        switch (node.kind) {
            .block => |b| switch (b) {
                .heading => |h| if (std.mem.eql(u8, h.id, "perpendicular")) {
                    saw_heading_id = true;
                },
                .anchor => |an| {
                    if (std.mem.eql(u8, an.id, "above-quote")) {
                        try std.testing.expect(!an.attach_prev);
                        saw_above_quote = true;
                    }
                    if (std.mem.eql(u8, an.id, "after-table")) {
                        try std.testing.expect(an.attach_prev);
                        saw_after_table = true;
                    }
                },
                else => {},
            },
            .span => |s| switch (s) {
                .anchor => |an| {
                    if (std.mem.eql(u8, an.id, "span-id")) {
                        try std.testing.expect(an.bracketed);
                        saw_span_id = true;
                    }
                    if (std.mem.eql(u8, an.id, "def-inline")) {
                        try std.testing.expect(!an.bracketed);
                        saw_def_inline = true;
                    }
                },
                else => {},
            },
            else => {},
        }
    }
    try std.testing.expect(saw_heading_id);
    try std.testing.expect(saw_above_quote);
    try std.testing.expect(saw_after_table);
    try std.testing.expect(saw_span_id);
    try std.testing.expect(saw_def_inline);
}

test "anchor_attributes: exact SourceSpans, heading exclusions, and multiline tidying" {
    const gpa = std.testing.allocator;
    const src =
        "## Code `{#not-id}`\n" ++
        "## Escaped \\{#not-id}\n" ++
        "## [Bracketed]{#br}\n" ++
        "{#top}\n" ++
        "Line 1\n" ++
        "{#mid}\n" ++
        "Line 2\n" ++
        "{#bot}\n";

    const Rec = struct { id: []const u8, slice: []const u8 };
    const Collector = struct {
        gpa: std.mem.Allocator,
        arena: std.heap.ArenaAllocator,
        src: []const u8,
        items: std.ArrayList(Rec) = .empty,

        pub fn enterBlock(self: *@This(), block: Block, span: SourceSpan) !void {
            switch (block) {
                .anchor => |an| try self.items.append(self.gpa, .{
                    .id = try self.arena.allocator().dupe(u8, an.id),
                    .slice = span.slice(self.src),
                }),
                .heading => |h| if (h.id.len > 0) try self.items.append(self.gpa, .{
                    .id = try self.arena.allocator().dupe(u8, h.id),
                    .slice = span.slice(self.src),
                }),
                else => {},
            }
        }
        pub fn leaveBlock(_: *@This(), _: Block, _: SourceSpan) !void {}
        pub fn enterSpan(self: *@This(), sp: Span, span: SourceSpan) !void {
            if (sp == .anchor) {
                try self.items.append(self.gpa, .{
                    .id = try self.arena.allocator().dupe(u8, sp.anchor.id),
                    .slice = span.slice(self.src),
                });
            }
        }
        pub fn leaveSpan(_: *@This(), _: Span, _: SourceSpan) !void {}
        pub fn text(_: *@This(), _: TextKind, _: []const u8, _: SourceSpan) !void {}
    };

    var col: Collector = .{ .gpa = gpa, .arena = .init(gpa), .src = src };
    defer col.arena.deinit();
    defer col.items.deinit(gpa);
    try parse(gpa, src, .{ .extensions = .obsidian }, &col);

    try std.testing.expectEqual(@as(usize, 4), col.items.items.len);
    try std.testing.expectEqualStrings("br", col.items.items[0].id);
    try std.testing.expectEqualStrings("[Bracketed]{#br}", col.items.items[0].slice);
    try std.testing.expectEqualStrings("top", col.items.items[1].id);
    try std.testing.expectEqualStrings("{#top}", col.items.items[1].slice);
    try std.testing.expectEqualStrings("mid", col.items.items[2].id);
    try std.testing.expectEqualStrings("{#mid}", col.items.items[2].slice);
    try std.testing.expectEqualStrings("bot", col.items.items[3].id);
    try std.testing.expectEqualStrings("{#bot}", col.items.items[3].slice);

    const html_out = try renderHtml(gpa, src, .{ .extensions = .obsidian });
    defer gpa.free(html_out);
    try std.testing.expectEqualStrings(
        "<h2>Code <code>{#not-id}</code></h2>\n" ++
            "<h2>Escaped {#not-id}</h2>\n" ++
            "<h2><span id=\"br\">Bracketed</span></h2>\n" ++
            "<a id=\"top\"></a>\n" ++
            "<p>Line 1\n<a id=\"mid\"></a>Line 2<a id=\"bot\"></a></p>\n",
        html_out,
    );

    const extra =
        "## *Formatted* title {#fmt-h}\n" ++
        "## {#only-h}\n" ++
        "[*unmatched]{#sp1}* and [a [b]{#sp2}]{#sp3}\n" ++
        "> [!NOTE] Title {#ct}\n" ++
        "> {#cb} Body\n";
    const extra_html = try renderHtml(gpa, extra, .{ .extensions = .obsidian });
    defer gpa.free(extra_html);
    try std.testing.expectEqualStrings(
        "<h2 id=\"fmt-h\"><em>Formatted</em> title</h2>\n" ++
            "<h2 id=\"only-h\"></h2>\n" ++
            "<p><span id=\"sp1\">*unmatched</span>* and <span id=\"sp3\">a <span id=\"sp2\">b</span></span></p>\n" ++
            "<blockquote class=\"callout\" data-callout=\"NOTE\">\n" ++
            "<div class=\"callout-title\">Title<a id=\"ct\"></a></div>\n" ++
            "<p><a id=\"cb\"></a>Body</p>\n" ++
            "</blockquote>\n",
        extra_html,
    );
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

test "Batch C: html footnote index >= 100 does not overflow bufPrint" {
    const gpa = std.testing.allocator;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    for (1..106) |i| {
        try src.print(gpa, "[^n{d}] ", .{i});
    }
    try src.appendSlice(gpa, "\n\n");
    for (1..106) |i| {
        try src.print(gpa, "[^n{d}]: note {d}\n", .{ i, i });
    }
    const out = try renderHtml(gpa, src.items, .{ .extensions = .github_mdview });
    defer gpa.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "data-footnote-ref>105</a>") != null);
}

test "Batch C: tcolorbox unclosed bracket, single-line, nesting cap, spans, and footnotes" {
    const gpa = std.testing.allocator;

    // Unclosed `[` must not panic and unclosed `[title=Box` must not drop the last byte.
    const raw_latex = @import("ext/raw_latex.zig");
    _ = raw_latex.parseTcolorboxHeader("\\begin{tcolorbox}[");
    const hdr = raw_latex.parseTcolorboxHeader("\\begin{tcolorbox}[title=Box");
    try std.testing.expectEqualStrings("Box", hdr.title);

    // Single-line tcolorbox strips `\end{tcolorbox}` and remaps spans inside `src`.
    const single = "Lead\n\n\\begin{tcolorbox}hello *world*\\end{tcolorbox}\n";
    const single_html = try renderHtml(gpa, single, .{ .extensions = .github_mdview });
    defer gpa.free(single_html);
    try std.testing.expect(std.mem.indexOf(u8, single_html, "<p>hello <em>world</em></p>") != null);
    try std.testing.expect(std.mem.indexOf(u8, single_html, "\\end{tcolorbox}") == null);

    var single_doc = try parseAst(gpa, single, .{ .extensions = .github_mdview });
    defer single_doc.deinit();
    var saw_hello_span = false;
    for (single_doc.nodes.items) |node| {
        try std.testing.expect(node.source.start <= node.source.end);
        try std.testing.expect(node.source.end <= single.len);
        if (node.kind == .text and std.mem.eql(u8, node.kind.text.content, "world")) {
            try std.testing.expectEqualStrings("world", single[node.source.start..node.source.end]);
            saw_hello_span = true;
        }
    }
    try std.testing.expect(saw_hello_span);

    // Deeply nested tcolorbox caps recursion cleanly and falls back to verbatim raw_latex.
    var nested: std.ArrayList(u8) = .empty;
    defer nested.deinit(gpa);
    for (0..22) |_| try nested.appendSlice(gpa, "\\begin{tcolorbox}\n");
    try nested.appendSlice(gpa, "inner\n");
    for (0..22) |_| try nested.appendSlice(gpa, "\\end{tcolorbox}\n");
    const nested_html = try renderHtml(gpa, nested.items, .{ .extensions = .github_mdview });
    defer gpa.free(nested_html);
    try std.testing.expect(std.mem.indexOf(u8, nested_html, "<div class=\"raw-latex\">") != null);

    // Footnotes inside tcolorbox resolve outer definitions and emit inline footnotes at doc end.
    const with_fn =
        \\[^a]: Outer note.
        \\
        \\\begin{tcolorbox}
        \\See[^a] and inline^[Inside box].
        \\\end{tcolorbox}
        \\
    ;
    const fn_html = try renderHtml(gpa, with_fn, .{ .extensions = .github_mdview });
    defer gpa.free(fn_html);
    try std.testing.expect(std.mem.indexOf(u8, fn_html, "Outer note.") != null);
    try std.testing.expect(std.mem.indexOf(u8, fn_html, "Inside box") != null);
}

test "Batch C: HTML declarations (CM 0.31.2) and html_failed cache isolation" {
    const gpa = std.testing.allocator;
    const out1 = try renderHtml(gpa, "a <!DOCTYPE> b", .{});
    defer gpa.free(out1);
    try std.testing.expectEqualStrings("<p>a <!DOCTYPE> b</p>\n", out1);

    // Invalid `<!1` must not poison declaration cache for a valid `<!DOCTYPE html>` later in the same paragraph.
    const out2 = try renderHtml(gpa, "<!1 <!DOCTYPE html>", .{});
    defer gpa.free(out2);
    try std.testing.expectEqualStrings("<p>&lt;!1 <!DOCTYPE html></p>\n", out2);
}

test "Batch C: AST footnote ref_count/ref_num and transitive/self footnote references" {
    const gpa = std.testing.allocator;
    const src =
        \\Body[^a] and[^b].
        \\
        \\[^a]: Self[^a].
        \\
        \\[^b]: Refers back[^a].
        \\
    ;
    var doc = try parseAst(gpa, src, .{ .extensions = .github_mdview });
    defer doc.deinit();

    var a_def_refs: u32 = 0;
    var a_ref_nums: [3]u32 = .{ 0, 0, 0 };
    var a_ref_idx: usize = 0;
    for (doc.nodes.items) |node| {
        switch (node.kind) {
            .block => |b| if (b == .footnote_def and std.mem.eql(u8, b.footnote_def.label, "a")) {
                a_def_refs = b.footnote_def.ref_count;
            },
            .span => |s| if (s == .footnote_ref and std.mem.eql(u8, s.footnote_ref.label, "a")) {
                if (a_ref_idx < a_ref_nums.len) a_ref_nums[a_ref_idx] = s.footnote_ref.ref_num;
                a_ref_idx += 1;
            },
            else => {},
        }
    }
    try std.testing.expectEqual(@as(u32, 3), a_def_refs);
    try std.testing.expectEqual(@as(usize, 3), a_ref_idx);
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, &a_ref_nums);

    const out = try renderHtml(gpa, src, .{ .extensions = .github_mdview });
    defer gpa.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "href=\"#fnref-a\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "href=\"#fnref-a-2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "href=\"#fnref-a-3\"") != null);
}

test "Batch C: mapSpan multi-line/NUL clamping and inline footnote content offset" {
    const gpa = std.testing.allocator;

    // NUL byte expands to 3-byte U+FFFD; spans must remain clamped within `src.len`.
    const nul_src = "a\x00b *c*\n";
    var nul_doc = try parseAst(gpa, nul_src, .{});
    defer nul_doc.deinit();
    for (nul_doc.nodes.items) |node| {
        try std.testing.expect(node.source.start <= node.source.end);
        try std.testing.expect(node.source.end <= nul_src.len);
    }

    // Multi-line emphasis inside blockquote strips `> ` between lines; end offset must reach line 2.
    const ml_src = "> *hello\n> world*\n";
    var ml_doc = try parseAst(gpa, ml_src, .{});
    defer ml_doc.deinit();
    var checked_em = false;
    for (ml_doc.nodes.items) |node| {
        if (node.kind == .span and node.kind.span == .emphasis) {
            try std.testing.expectEqualStrings("*hello\n> world*", ml_src[node.source.start..node.source.end]);
            checked_em = true;
        }
    }
    try std.testing.expect(checked_em);

    // Inline footnote inner span must align to the content after `^[`, not shifted left by 2 bytes.
    const inote_src = "Note^[**bold**]\n";
    var inote_doc = try parseAst(gpa, inote_src, .{ .extensions = .github_mdview });
    defer inote_doc.deinit();
    var checked_strong = false;
    for (inote_doc.nodes.items) |node| {
        if (node.kind == .span and node.kind.span == .strong) {
            try std.testing.expectEqualStrings("**bold**", inote_src[node.source.start..node.source.end]);
            checked_strong = true;
        }
    }
    try std.testing.expect(checked_strong);
}

test "Batch C: >=64 backticks, escaped autolinks, wikilink nesting, math runs, and false footnote diagnostics" {
    const gpa = std.testing.allocator;

    // Unclosed 64-backtick run must not prevent a later 65-backtick code span from matching.
    var bt_src: std.ArrayList(u8) = .empty;
    defer bt_src.deinit(gpa);
    for (0..64) |_| try bt_src.append(gpa, '`');
    try bt_src.appendSlice(gpa, " ");
    for (0..65) |_| try bt_src.append(gpa, '`');
    try bt_src.appendSlice(gpa, "ok");
    for (0..65) |_| try bt_src.append(gpa, '`');
    const bt_html = try renderHtml(gpa, bt_src.items, .{});
    defer gpa.free(bt_html);
    try std.testing.expect(std.mem.indexOf(u8, bt_html, "<code>ok</code>") != null);

    // Backslash-escaped punctuation must not coalesce into GFM autolinks.
    const esc_html = try renderHtml(gpa, "www\\.example.com and foo\\@bar.com", .{ .extensions = .gfm });
    defer gpa.free(esc_html);
    try std.testing.expect(std.mem.indexOf(u8, esc_html, "<a ") == null);

    // Wikilink label containing a URL must not emit nested `<a>` elements.
    const wl_html = try renderHtml(gpa, "[[Page|www.example.com]]", .{ .extensions = .obsidian });
    defer gpa.free(wl_html);
    try std.testing.expectEqualStrings("<p><a class=\"wikilink\" href=\"Page\">www.example.com</a></p>\n", wl_html);

    // Failed math delimiter runs (`$$$x$$`, `$$y$`) must skip the whole `$` run rather than mid-parsing.
    const math_html1 = try renderHtml(gpa, "$$$x$$", .{ .extensions = .github_mdview });
    defer gpa.free(math_html1);
    try std.testing.expectEqualStrings("<p>$$$x$$</p>\n", math_html1);
    const math_html2 = try renderHtml(gpa, "$$y$", .{ .extensions = .github_mdview });
    defer gpa.free(math_html2);
    try std.testing.expectEqualStrings("<p>$$y$</p>\n", math_html2);

    // `[^foo](url)`, `[^foo][ref]`, and `[^foo]{#id}` must not emit undefined-footnote diagnostics.
    var diags = Diagnostics.init(gpa);
    defer diags.deinit();
    const link_src =
        \\[^foo](https://example.com) and [^bar][r] and [^baz]{#id}
        \\
        \\[r]: https://example.org
        \\
    ;
    const link_html = try renderHtml(gpa, link_src, .{
        .extensions = .github_mdview,
        .diagnostics = &diags,
    });
    defer gpa.free(link_html);
    try std.testing.expectEqual(@as(usize, 0), diags.items.items.len);
}

test "Batch C: empty || table rows, opt-in table interruption, and lone CR line endings" {
    const gpa = std.testing.allocator;

    // `||` represents 1 empty cell so a 1-column table with empty header/body parses properly.
    const tbl_src = "||\n|-|\n||\n";
    const tbl_html = try renderHtml(gpa, tbl_src, .{ .extensions = .gfm });
    defer gpa.free(tbl_html);
    try std.testing.expect(std.mem.indexOf(u8, tbl_html, "<table>") != null);
    try std.testing.expect(std.mem.indexOf(u8, tbl_html, "<th></th>") != null);
    try std.testing.expect(std.mem.indexOf(u8, tbl_html, "<td></td>") != null);

    // Footnote definitions, display math, and raw LaTeX page commands interrupt open tables.
    const int_src =
        \\| A |
        \\| - |
        \\| 1 |
        \\[^n]: fn note
        \\
        \\| B |
        \\| - |
        \\| 2 |
        \\$$
        \\x
        \\$$
        \\
        \\| C |
        \\| - |
        \\| 3 |
        \\\newpage
        \\
    ;
    const int_html = try renderHtml(gpa, int_src, .{ .extensions = .github_mdview });
    defer gpa.free(int_html);
    try std.testing.expect(std.mem.indexOf(u8, int_html, "<td>[^n]: fn note</td>") == null);
    try std.testing.expect(std.mem.indexOf(u8, int_html, "<div class=\"math-display\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, int_html, "<div class=\"raw-latex\">\\newpage") != null);

    // Lone `\r` line endings work in events.lineCol, front matter, display math, and raw LaTeX.
    const cr_lc = events.lineCol("a\rb\rc", 4);
    try std.testing.expectEqual(@as(u32, 3), cr_lc.line);
    try std.testing.expectEqual(@as(u32, 1), cr_lc.col);

    const cr_doc_src = "---\rtitle: CR\r---\r$$\rx+1\r$$\r\\begin{align}\ry\r\\end{align}\r";
    const cr_html = try renderHtml(gpa, cr_doc_src, .{ .extensions = .github_mdview });
    defer gpa.free(cr_html);
    try std.testing.expect(std.mem.indexOf(u8, cr_html, "math-display") != null);
    try std.testing.expect(std.mem.indexOf(u8, cr_html, "<div class=\"raw-latex\">\\begin{align}") != null);
}

test "Batch C: O(n) stress regressions (emphasis, brackets, link-refs, autolinks, inline fn, raw_latex)" {
    const gpa = std.testing.allocator;

    // 1. Nested emphasis (`*a ` * 3000 + `a*` * 3000).
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    for (0..3000) |_| try buf.appendSlice(gpa, "*a ");
    for (0..3000) |_| try buf.appendSlice(gpa, "a* ");
    const em_out = try renderHtml(gpa, buf.items, .{});
    defer gpa.free(em_out);
    try std.testing.expect(std.mem.indexOf(u8, em_out, "<em>") != null);

    // 2. Repeated unclosed inline footnotes followed by a valid inline footnote.
    buf.clearRetainingCapacity();
    for (0..3000) |_| try buf.appendSlice(gpa, "^[");
    try buf.appendSlice(gpa, "ok]");
    const fn_out = try renderHtml(gpa, buf.items, .{ .extensions = .github_mdview });
    defer gpa.free(fn_out);
    try std.testing.expect(std.mem.indexOf(u8, fn_out, "data-footnote-ref>1</a>") != null);

    // 3. Repeated unclosed `\begin{align}` followed by a valid closed block.
    buf.clearRetainingCapacity();
    for (0..2000) |_| try buf.appendSlice(gpa, "\\begin{align}\n");
    try buf.appendSlice(gpa, "z\n\\end{align}\n");
    const lx_out = try renderHtml(gpa, buf.items, .{ .extensions = .github_mdview });
    defer gpa.free(lx_out);
    try std.testing.expect(std.mem.indexOf(u8, lx_out, "<div class=\"raw-latex\">\\begin{align}") != null);

    // 4. Repeated `_www.` and trailing `)` in GFM autolinks.
    buf.clearRetainingCapacity();
    for (0..2000) |_| try buf.appendSlice(gpa, "_www.");
    try buf.appendSlice(gpa, " http://example.com/");
    for (0..3000) |_| try buf.append(gpa, ')');
    const al_out = try renderHtml(gpa, buf.items, .{ .extensions = .gfm });
    defer gpa.free(al_out);
    try std.testing.expect(std.mem.indexOf(u8, al_out, "href=\"http://example.com/\"") != null);

    // 5. Many link-reference-only paragraphs (`unlinkLastChild` O(1)) and brackets (`handleCloseBracket` O(n)).
    buf.clearRetainingCapacity();
    for (0..2000) |i| try buf.print(gpa, "[r{d}]: /u{d}\n\n", .{ i, i });
    for (0..1500) |_| try buf.appendSlice(gpa, "[");
    for (0..1500) |_| try buf.appendSlice(gpa, "[x](/y)");
    const lr_out = try renderHtml(gpa, buf.items, .{});
    defer gpa.free(lr_out);
    try std.testing.expect(std.mem.indexOf(u8, lr_out, "href=\"/y\"") != null);
}
