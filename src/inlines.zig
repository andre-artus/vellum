//! Phase 2: Guaranteed O(n) CommonMark 0.31.2 inline parser.
//!
//! Uses a reusable flat doubly-linked token array (`InlineItem`), an O(n) delimiter stack
//! with opener-bottom caching (CommonMark §6.2 Rule of 3 + Unicode flanking rules), a
//! bracket stack for links/images (§6.3–6.4), and failure-position memoization for code
//! spans and raw HTML so adversarial inputs never degrade to quadratic time.

const std = @import("std");
const ev = @import("events.zig");
const blocks = @import("blocks.zig");
const entities = @import("entities.zig");
const gfm_autolinks = @import("gfm_autolinks.zig");
const lex = @import("lex.zig");
const uni = @import("unicode.zig");
const ext_math = @import("ext/math.zig");
const ext_wiki = @import("ext/wikilinks.zig");
const ext_latex = @import("ext/raw_latex.zig");
const ext_fn = @import("ext/footnotes.zig");
const ext_anchors = @import("ext/anchors.zig");

const none: u32 = std.math.maxInt(u32);

const ItemKind = enum(u8) {
    text,
    /// Backslash-escaped ASCII punctuation; kept separate from `.text` so GFM autolinks do not coalesce across escapes.
    escaped_text,
    code,
    html,
    math,
    entity,
    soft_break,
    hard_break,
    delim,
    open_bracket,
    open_span,
    close_span,
    anchor,
    skip,
};

const InlineItem = struct {
    kind: ItemKind,
    prev: u32 = none,
    next: u32 = none,
    /// Slice into the inline content buffer (for text/html/delim) or arena (for code/entity).
    text: []const u8 = "",
    src_span: ev.SourceSpan = .{},
    span_ev: ev.Span = .emphasis,
    /// For `.delim`: remaining unused characters in the delimiter run.
    delim_count: u32 = 0,
};

const Delim = struct {
    item_idx: u32,
    char: u8,
    orig_len: u32,
    count: u32,
    can_open: bool,
    can_close: bool,
    // Intrusive doubly-linked links populated in processEmphasis so consumed/intervening delims unlink in O(1).
    prev: u32 = none,
    next: u32 = none,
};

const Bracket = struct {
    item_idx: u32,
    /// Byte offset immediately after `[` (or `![`) in the inline buffer.
    content_start: usize,
    delim_bottom: usize,
    is_image: bool,
    active: bool = true,
    bracket_after: bool = false,
};

const LineMap = struct {
    buf_start: u32,
    src_start: u32,
    src_end: u32,
};

const SpanSegment = struct {
    body_start: u32,
    body_end: u32,
    src_start: u32,
    src_end: u32,
};

const FootnotePhase = enum(u8) {
    body,
    prepass,
    emit_defs,
};

const RefFootnote = struct {
    label: []const u8,
    node_idx: u32,
    inline_content: []const u8 = "",
    inline_span: ev.SourceSpan = .{},
    inline_content_start: u32 = 0,
    ref_count: u32 = 0,
    emitted_count: u32 = 0,
};

pub const InlineParser = struct {
    gpa: std.mem.Allocator,
    src: []const u8,
    tree: *const blocks.BlockTree,
    options: ev.Options,

    // Reusable per-block scratch buffers (zero allocations after warm-up).
    buf: std.ArrayList(u8) = .empty,
    line_map: std.ArrayList(LineMap) = .empty,
    items: std.ArrayList(InlineItem) = .empty,
    head: u32 = none,
    tail: u32 = none,
    delims: std.ArrayList(Delim) = .empty,
    brackets: std.ArrayList(Bracket) = .empty,
    arena: std.heap.ArenaAllocator,
    fn_arena: std.heap.ArenaAllocator,
    tmp_buf: std.ArrayList(u8) = .empty,
    label_buf: std.ArrayList(u8) = .empty,
    table_cells: std.ArrayList(blocks.TableCellSlice) = .empty,
    cell_unesc: std.ArrayList(u8) = .empty,

    // Document-scoped footnote tracking (referenced order):
    ref_footnotes: std.ArrayList(RefFootnote) = .empty,
    ref_footnote_map: std.StringHashMapUnmanaged(u32) = .empty,
    inline_fn_counter: u32 = 0,
    footnote_phase: FootnotePhase = .body,
    is_subdoc: bool = false,
    // Subdocument link to top-level parser (for tcolorbox depth cap, shared footnotes/link refs, and span remapping).
    parent_parser: ?*InlineParser = null,
    tcolorbox_depth: u32 = 0,
    span_segments: []const SpanSegment = &.{},

    // O(n) failure-position caches per block:
    backtick_failed: [64]usize = @splat(0),
    // Per-length failure map for >= 64-backtick runs so one unclosed run does not suppress other lengths.
    backtick_long_failed: std.AutoHashMapUnmanaged(usize, usize) = .empty,
    backtick_dirty: bool = false,
    arena_dirty: bool = false,
    html_failed: [6]usize = @splat(0), // 0=open, 1=close, 2=comment, 3=pi, 4=decl, 5=cdata
    math_failed_single: usize = 0,
    math_failed_double: usize = 0,
    wikilink_failed: usize = 0,
    // Lazily populated sorted offsets of unclosed `[` brackets for O(n) inline footnote `^[` failure handling.
    unclosed_inline_fn_built: bool = false,
    unclosed_inline_fn_cursor: usize = 0,
    unclosed_inline_fn_brackets: std.ArrayList(usize) = .empty,
    saw_standalone_anchor: bool = false,
    special: [256]bool = @splat(false),

    pub fn init(gpa: std.mem.Allocator, src: []const u8, tree: *const blocks.BlockTree, options: ev.Options) InlineParser {
        var sp: [256]bool = @splat(false);
        for ("\n\\`&<*_![]") |c| sp[c] = true;
        if (options.extensions.strikethrough) sp['~'] = true;
        if (options.extensions.math) sp['$'] = true;
        if (options.extensions.footnotes) sp['^'] = true;
        if (options.extensions.anchor_attributes) sp['{'] = true;
        return .{
            .gpa = gpa,
            .src = src,
            .tree = tree,
            .options = options,
            .arena = .init(gpa),
            .fn_arena = .init(gpa),
            .special = sp,
        };
    }

    pub fn deinit(self: *InlineParser) void {
        self.buf.deinit(self.gpa);
        self.line_map.deinit(self.gpa);
        self.items.deinit(self.gpa);
        self.delims.deinit(self.gpa);
        self.brackets.deinit(self.gpa);
        self.tmp_buf.deinit(self.gpa);
        self.label_buf.deinit(self.gpa);
        self.table_cells.deinit(self.gpa);
        self.cell_unesc.deinit(self.gpa);
        self.ref_footnotes.deinit(self.gpa);
        self.ref_footnote_map.deinit(self.gpa);
        self.backtick_long_failed.deinit(self.gpa);
        self.unclosed_inline_fn_brackets.deinit(self.gpa);
        self.arena.deinit();
        self.fn_arena.deinit();
    }

    fn rootParser(self: *InlineParser) *InlineParser {
        return self.parent_parser orelse self;
    }

    fn lookupFootnoteDef(self: *const InlineParser, label: []const u8) ?u32 {
        if (self.tree.footnote_defs.get(label)) |def_node| return def_node;
        if (self.parent_parser) |parent| return parent.tree.footnote_defs.get(label);
        return null;
    }

    fn lookupLinkRef(self: *const InlineParser, norm_label: []const u8) ?blocks.LinkRef {
        if (self.tree.link_refs.get(norm_label)) |ref| return ref;
        if (self.parent_parser) |parent| return parent.tree.link_refs.get(norm_label);
        return null;
    }

    /// Walks the block tree and streams all block, inline span, and text events to `handler`.
    pub fn emitDocument(self: *InlineParser, handler: anytype) !void {
        try self.emitNode(0, handler);
    }

    fn emitNode(self: *InlineParser, idx: u32, handler: anytype) anyerror!void {
        const n = self.tree.nodes.items[idx];
        switch (n.kind) {
            .document => {
                if (!self.is_subdoc) try handler.enterBlock(.document, n.source);
                if (!self.is_subdoc) {
                    if (self.tree.front_matter) |fm| {
                        const fm_blk: ev.Block = .{ .front_matter = .{ .kind = fm.kind, .raw = fm.raw } };
                        try handler.enterBlock(fm_blk, fm.span);
                        try handler.leaveBlock(fm_blk, fm.span);
                    }
                }
                try self.emitChildren(idx, handler);
                if (!self.is_subdoc) {
                    try self.emitReferencedFootnotes(handler);
                    try handler.leaveBlock(.document, n.source);
                }
            },
            .block_quote => {
                try handler.enterBlock(.block_quote, n.source);
                try self.emitChildren(idx, handler);
                try handler.leaveBlock(.block_quote, n.source);
            },
            .callout => {
                const blk: ev.Block = .{ .callout = .{
                    .kind_name = n.callout_kind_name,
                    .foldable = n.callout_foldable,
                    .attrs = n.callout_attrs,
                } };
                try handler.enterBlock(blk, n.source);
                try self.emitChildren(idx, handler);
                try handler.leaveBlock(blk, n.source);
            },
            .callout_title => {
                try handler.enterBlock(.callout_title, n.source);
                try self.parseAndEmitInlines(idx, false, handler);
                try handler.leaveBlock(.callout_title, n.source);
            },
            .list => {
                const blk: ev.Block = .{ .list = .{
                    .kind = n.list_kind,
                    .tight = n.list_tight,
                    .start = n.list_start,
                    .marker = n.list_marker,
                } };
                try handler.enterBlock(blk, n.source);
                try self.emitChildren(idx, handler);
                try handler.leaveBlock(blk, n.source);
            },
            .list_item => {
                const blk: ev.Block = .{ .list_item = .{
                    .is_task = n.is_task,
                    .checked = n.task_checked,
                    .task_mark_offset = n.task_mark_offset,
                } };
                try handler.enterBlock(blk, n.source);
                try self.emitChildren(idx, handler);
                try handler.leaveBlock(blk, n.source);
            },
            .thematic_break => {
                try handler.enterBlock(.thematic_break, n.source);
                try handler.leaveBlock(.thematic_break, n.source);
            },
            .atx_heading, .setext_heading => {
                if (self.options.extensions.anchor_attributes and self.nodeHasByte(idx, '{')) {
                    try self.emitHeadingWithAttrs(idx, n.heading_level, n.source, n.kind == .setext_heading, handler);
                } else {
                    const blk: ev.Block = .{ .heading = .{ .level = n.heading_level } };
                    try handler.enterBlock(blk, n.source);
                    try self.parseAndEmitInlines(idx, n.kind == .setext_heading, handler);
                    try handler.leaveBlock(blk, n.source);
                }
            },
            .paragraph => {
                try handler.enterBlock(.paragraph, n.source);
                try self.parseAndEmitInlines(idx, true, handler);
                try handler.leaveBlock(.paragraph, n.source);
            },
            .indented_code => {
                const blk: ev.Block = .{ .code_block = .{ .fenced = false } };
                try handler.enterBlock(blk, n.source);
                try self.emitVerbatimLines(idx, .code, true, handler);
                try handler.leaveBlock(blk, n.source);
            },
            .fenced_code => {
                _ = self.arena.reset(.retain_capacity);
                var info: []const u8 = "";
                var lang: []const u8 = "";
                if (n.info_end > n.info_start) {
                    try lex.unescapeInto(self.gpa, &self.tmp_buf, self.src[n.info_start..n.info_end]);
                    info = try self.arenaAlloc().dupe(u8, self.tmp_buf.items);
                    var sp: usize = 0;
                    while (sp < info.len and info[sp] != ' ' and info[sp] != '\t') sp += 1;
                    lang = info[0..sp];
                }
                const blk: ev.Block = .{ .code_block = .{
                    .fenced = true,
                    .fence_char = n.fence_char,
                    .info = info,
                    .lang = lang,
                } };
                try handler.enterBlock(blk, n.source);
                try self.emitVerbatimLines(idx, .code, true, handler);
                try handler.leaveBlock(blk, n.source);
            },
            .html_block => {
                try handler.enterBlock(.html_block, n.source);
                try self.emitVerbatimLines(idx, .html, false, handler);
                try handler.leaveBlock(.html_block, n.source);
            },
            .table => {
                try self.emitTable(idx, handler);
            },
            .math_block => {
                try handler.enterBlock(.math_block, n.source);
                try self.emitVerbatimLines(idx, .math, true, handler);
                try handler.leaveBlock(.math_block, n.source);
            },
            .raw_latex => {
                if (n.raw_latex_kind == .tcolorbox) {
                    try self.emitTcolorbox(idx, handler);
                } else {
                    const blk: ev.Block = .{ .raw_latex = .{
                        .kind = n.raw_latex_kind,
                        .env_name = n.raw_latex_env,
                    } };
                    try handler.enterBlock(blk, n.source);
                    try self.emitVerbatimLines(idx, .code, true, handler);
                    try handler.leaveBlock(blk, n.source);
                }
            },
            .footnote_def => {
                // Footnote definitions are emitted at document end in reference order.
            },
            .anchor => {
                const blk: ev.Block = .{ .anchor = .{
                    .id = n.anchor_id,
                    .attach_prev = n.anchor_attach_prev,
                } };
                try handler.enterBlock(blk, n.source);
                try handler.leaveBlock(blk, n.source);
            },
        }
    }

    fn emitReferencedFootnotes(self: *InlineParser, handler: anytype) anyerror!void {
        if (self.ref_footnotes.items.len == 0) return;

        // Pre-scan referenced footnote definitions to discover transitive/self references and finalize
        // every footnote's `ref_count` before emitting any `.footnote_def` header event.
        const saved_inline_counter = self.inline_fn_counter;
        self.footnote_phase = .prepass;
        defer self.footnote_phase = .body;
        {
            var null_handler = NullHandler{};
            var pi: usize = 0;
            while (pi < self.ref_footnotes.items.len) : (pi += 1) {
                const rf = self.ref_footnotes.items[pi];
                if (rf.node_idx != none) {
                    try self.emitChildren(rf.node_idx, &null_handler);
                } else {
                    try self.parseAndEmitSingleSlice(rf.inline_content, rf.inline_content_start, &null_handler);
                }
            }
        }

        // Emit all referenced footnotes in reference order using finalized `ref_count` values.
        self.footnote_phase = .emit_defs;
        self.inline_fn_counter = saved_inline_counter;
        var fi: usize = 0;
        while (fi < self.ref_footnotes.items.len) : (fi += 1) {
            const rf = self.ref_footnotes.items[fi];
            const span = if (rf.node_idx != none) self.tree.nodes.items[rf.node_idx].source else rf.inline_span;
            const blk: ev.Block = .{ .footnote_def = .{
                .label = rf.label,
                .index = @intCast(fi + 1),
                .ref_count = rf.ref_count,
            } };
            try handler.enterBlock(blk, span);
            if (rf.node_idx != none) {
                try self.emitChildren(rf.node_idx, handler);
            } else {
                try handler.enterBlock(.paragraph, span);
                // Pass `inline_content_start` (after `^[`) rather than `span.start` so inner spans align with `self.src`.
                try self.parseAndEmitSingleSlice(rf.inline_content, rf.inline_content_start, handler);
                try handler.leaveBlock(.paragraph, span);
            }
            try handler.leaveBlock(blk, span);
        }
    }

    fn emitTcolorbox(self: *InlineParser, idx: u32, handler: anytype) anyerror!void {
        const n = self.tree.nodes.items[idx];
        const lines = self.tree.nodeLines(idx);
        if (lines.len == 0) return;

        // Cap recursive tcolorbox parsing depth to avoid O(n^2) re-parsing and stack exhaustion on nested boxes.
        const max_tcolorbox_depth: u32 = @min(self.options.max_depth, 16);
        if (self.tcolorbox_depth >= max_tcolorbox_depth) {
            const raw_blk: ev.Block = .{ .raw_latex = .{
                .kind = n.raw_latex_kind,
                .env_name = n.raw_latex_env,
            } };
            try handler.enterBlock(raw_blk, n.source);
            try self.emitVerbatimLines(idx, .code, true, handler);
            try handler.leaveBlock(raw_blk, n.source);
            return;
        }

        const first_line = self.src[lines[0].start..lines[0].end];
        const hdr = ext_latex.parseTcolorboxHeader(first_line);

        var attrs_buf: std.ArrayList(u8) = .empty;
        defer attrs_buf.deinit(self.gpa);
        if (hdr.colback.len > 0) {
            try attrs_buf.appendSlice(self.gpa, "colback=");
            try attrs_buf.appendSlice(self.gpa, hdr.colback);
        }
        if (hdr.colframe.len > 0) {
            if (attrs_buf.items.len > 0) try attrs_buf.append(self.gpa, '|');
            try attrs_buf.appendSlice(self.gpa, "colframe=");
            try attrs_buf.appendSlice(self.gpa, hdr.colframe);
        }

        const blk: ev.Block = .{ .callout = .{
            .kind_name = "tcolorbox",
            .attrs = attrs_buf.items,
        } };
        try handler.enterBlock(blk, n.source);

        if (hdr.title.len > 0) {
            const t_off: u32 = @intCast(@intFromPtr(hdr.title.ptr) - @intFromPtr(self.src.ptr));
            const t_span: ev.SourceSpan = .{ .start = t_off, .end = t_off + @as(u32, @intCast(hdr.title.len)) };
            try handler.enterBlock(.callout_title, t_span);
            try self.parseAndEmitSingleSlice(hdr.title, t_span.start, handler);
            try handler.leaveBlock(.callout_title, t_span);
        }

        // Assemble inner Markdown body (converting \tcblower to thematic break `---`) while
        // recording body->src segments so sub-parser spans remap accurately to `self.src`.
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.gpa);
        var segs: std.ArrayList(SpanSegment) = .empty;
        defer segs.deinit(self.gpa);

        if (hdr.rest.len > 0) {
            // Handle single-line `\begin{tcolorbox}hello\end{tcolorbox}` by stripping the closing tag from `hdr.rest`.
            var rest = hdr.rest;
            if (lines.len == 1) {
                if (std.mem.indexOf(u8, rest, "\\end{tcolorbox}")) |end_pos| {
                    rest = std.mem.trimEnd(u8, rest[0..end_pos], " \t\r");
                }
            }
            if (rest.len > 0) {
                const src_off: u32 = @intCast(@intFromPtr(rest.ptr) - @intFromPtr(self.src.ptr));
                const bstart: u32 = @intCast(body.items.len);
                try body.appendSlice(self.gpa, rest);
                try body.append(self.gpa, '\n');
                const sp = remapSpan(self.span_segments, .{ .start = src_off, .end = src_off + @as(u32, @intCast(rest.len)) });
                try segs.append(self.gpa, .{
                    .body_start = bstart,
                    .body_end = @intCast(body.items.len),
                    .src_start = sp.start,
                    .src_end = sp.end,
                });
            }
        }
        if (lines.len > 2) {
            for (lines[1 .. lines.len - 1]) |ls| {
                const l = self.src[ls.start..ls.end];
                const trimmed = std.mem.trim(u8, l, " \t\r");
                const bstart: u32 = @intCast(body.items.len);
                if (std.mem.startsWith(u8, trimmed, "\\tcblower")) {
                    try body.appendSlice(self.gpa, "\n---\n\n");
                } else {
                    try body.appendSlice(self.gpa, l);
                    try body.append(self.gpa, '\n');
                }
                const sp = remapSpan(self.span_segments, .{ .start = ls.start, .end = ls.end });
                try segs.append(self.gpa, .{
                    .body_start = bstart,
                    .body_end = @intCast(body.items.len),
                    .src_start = sp.start,
                    .src_end = sp.end,
                });
            }
        }
        if (lines.len >= 2) {
            const last_ls = lines[lines.len - 1];
            const last = self.src[last_ls.start..last_ls.end];
            if (std.mem.indexOf(u8, last, "\\end{tcolorbox}")) |end_pos| {
                const before = std.mem.trim(u8, last[0..end_pos], " \t\r");
                if (before.len > 0) {
                    const src_off: u32 = @intCast(@intFromPtr(before.ptr) - @intFromPtr(self.src.ptr));
                    const bstart: u32 = @intCast(body.items.len);
                    try body.appendSlice(self.gpa, before);
                    try body.append(self.gpa, '\n');
                    const sp = remapSpan(self.span_segments, .{ .start = src_off, .end = src_off + @as(u32, @intCast(before.len)) });
                    try segs.append(self.gpa, .{
                        .body_start = bstart,
                        .body_end = @intCast(body.items.len),
                        .src_start = sp.start,
                        .src_end = sp.end,
                    });
                }
            }
        }

        if (body.items.len > 0) {
            var sub_opts = self.options;
            sub_opts.extensions.front_matter = false;
            // Suppress diagnostics against the temporary `body` buffer (its offsets/lines do not match `self.src`).
            sub_opts.diagnostics = null;
            var sub_tree = try blocks.parseBlocks(self.gpa, body.items, sub_opts);
            defer sub_tree.deinit();
            var sub_inl = InlineParser.init(self.gpa, body.items, &sub_tree, sub_opts);
            defer sub_inl.deinit();
            sub_inl.is_subdoc = true;
            sub_inl.parent_parser = self.rootParser();
            sub_inl.tcolorbox_depth = self.tcolorbox_depth + 1;
            sub_inl.span_segments = segs.items;
            // Reuse a single flat `RemapSpanHandler` type across nested tcolorboxes to prevent recursive comptime instantiation.
            var remap_handler = makeRemapSpanHandler(handler, segs.items);
            try sub_inl.emitDocument(&remap_handler);
        }

        try handler.leaveBlock(blk, n.source);
    }

    fn emitTable(self: *InlineParser, idx: u32, handler: anytype) !void {
        const n = self.tree.nodes.items[idx];
        const alignments = self.tree.nodeTableAlignments(idx);
        const lines = self.tree.nodeLines(idx);
        if (lines.len == 0 or alignments.len == 0) return;

        const tbl_ev: ev.Block = .{ .table = .{ .alignments = alignments } };
        try handler.enterBlock(tbl_ev, n.source);

        // Header row (lines[0])
        const hdr_ls = lines[0];
        const hdr_span: ev.SourceSpan = .{ .start = hdr_ls.start, .end = hdr_ls.end };
        try handler.enterBlock(.table_head, hdr_span);
        try self.emitTableRow(hdr_ls, alignments, true, handler);
        try handler.leaveBlock(.table_head, hdr_span);

        // Body rows (lines[1..])
        if (lines.len > 1) {
            const body_span: ev.SourceSpan = .{ .start = lines[1].start, .end = lines[lines.len - 1].end };
            try handler.enterBlock(.table_body, body_span);
            for (lines[1..]) |row_ls| {
                try self.emitTableRow(row_ls, alignments, false, handler);
            }
            try handler.leaveBlock(.table_body, body_span);
        }

        try handler.leaveBlock(tbl_ev, n.source);
    }

    fn emitTableRow(
        self: *InlineParser,
        row_ls: blocks.LineSlice,
        alignments: []const ev.Align,
        is_header: bool,
        handler: anytype,
    ) !void {
        const row_span: ev.SourceSpan = .{ .start = row_ls.start, .end = row_ls.end };
        try handler.enterBlock(.table_row, row_span);
        const raw_row = self.src[row_ls.start..row_ls.end];
        try blocks.splitTableRow(self.gpa, raw_row, &self.table_cells);

        for (alignments, 0..) |al, col| {
            const cell_span: ev.SourceSpan = if (col < self.table_cells.items.len)
                .{
                    .start = row_ls.start + @as(u32, @intCast(self.table_cells.items[col].start)),
                    .end = row_ls.start + @as(u32, @intCast(self.table_cells.items[col].end)),
                }
            else
                .{ .start = row_ls.end, .end = row_ls.end };
            const cell_ev: ev.Block = .{ .table_cell = .{ .header = is_header, .alignment = al } };
            try handler.enterBlock(cell_ev, cell_span);
            if (col < self.table_cells.items.len) {
                const cs = self.table_cells.items[col];
                if (cs.end > cs.start) {
                    try blocks.unescapeTablePipes(self.gpa, &self.cell_unesc, raw_row[cs.start..cs.end]);
                    try self.parseAndEmitSingleSlice(self.cell_unesc.items, cell_span.start, handler);
                }
            }
            try handler.leaveBlock(cell_ev, cell_span);
        }
        try handler.leaveBlock(.table_row, row_span);
    }

    fn emitChildren(self: *InlineParser, parent_idx: u32, handler: anytype) !void {
        var child = self.tree.nodes.items[parent_idx].first_child;
        while (child != none) : (child = self.tree.nodes.items[child].next_sibling) {
            try self.emitNode(child, handler);
        }
    }

    fn emitVerbatimLines(self: *InlineParser, idx: u32, kind: ev.TextKind, force_trailing_nl: bool, handler: anytype) !void {
        const lines = self.tree.nodeLines(idx);
        const spaces_lit = "   ";
        for (lines, 0..) |ls, i| {
            if (ls.prefix_spaces > 0) {
                try handler.text(kind, spaces_lit[0..ls.prefix_spaces], .{ .start = ls.start, .end = ls.start });
            }
            const raw = self.src[ls.start..ls.end];
            if (raw.len > 0) {
                try self.emitTextReplacingNul(kind, raw, .{ .start = ls.start, .end = ls.end }, handler);
            }
            if (ls.has_nl or (force_trailing_nl and i + 1 == lines.len)) {
                try handler.text(kind, "\n", .{ .start = ls.end, .end = ls.end });
            }
        }
    }

    fn emitTextReplacingNul(self: *InlineParser, kind: ev.TextKind, s: []const u8, span: ev.SourceSpan, handler: anytype) !void {
        if (std.mem.indexOfScalar(u8, s, 0) == null) {
            try handler.text(kind, s, span);
            return;
        }
        self.tmp_buf.clearRetainingCapacity();
        try lex.appendReplaceNul(self.gpa, &self.tmp_buf, s);
        try handler.text(kind, self.tmp_buf.items, span);
    }

    // -----------------------------------------------------------------------
    // Inline parsing
    // -----------------------------------------------------------------------

    fn resetBlockState(self: *InlineParser) void {
        self.buf.clearRetainingCapacity();
        self.line_map.clearRetainingCapacity();
        self.items.clearRetainingCapacity();
        self.head = none;
        self.tail = none;
        self.delims.clearRetainingCapacity();
        self.brackets.clearRetainingCapacity();
        if (self.arena_dirty) {
            _ = self.arena.reset(.retain_capacity);
            self.arena_dirty = false;
        }
        if (self.backtick_dirty) {
            self.backtick_failed = @splat(0);
            if (self.backtick_long_failed.count() > 0) self.backtick_long_failed.clearRetainingCapacity();
            self.backtick_dirty = false;
        }
        self.html_failed = @splat(0);
        self.math_failed_single = 0;
        self.math_failed_double = 0;
        self.wikilink_failed = 0;
        self.unclosed_inline_fn_built = false;
        self.unclosed_inline_fn_cursor = 0;
        self.unclosed_inline_fn_brackets.clearRetainingCapacity();
        self.saw_standalone_anchor = false;
    }

    fn arenaAlloc(self: *InlineParser) std.mem.Allocator {
        self.arena_dirty = true;
        return self.arena.allocator();
    }

    fn hasInlineSpecial(self: *const InlineParser, s: []const u8) bool {
        const sp = &self.special;
        for (s) |c| {
            if (sp[c] or c == 0) return true;
        }
        return false;
    }

    fn parseAndEmitSingleSlice(self: *InlineParser, raw: []const u8, src_start: u32, handler: anytype) !void {
        if (raw.len == 0) return;
        if (!self.hasInlineSpecial(raw)) {
            const span: ev.SourceSpan = .{ .start = src_start, .end = src_start + @as(u32, @intCast(raw.len)) };
            if (self.options.extensions.autolinks) {
                _ = self.arena.reset(.retain_capacity);
                try gfm_autolinks.emitWithAutolinks(self.arenaAlloc(), raw, span, handler);
            } else {
                try handler.text(.normal, raw, span);
            }
            return;
        }
        self.resetBlockState();
        const src_end = @min(src_start +| @as(u32, @intCast(raw.len)), @as(u32, @intCast(self.src.len)));
        try self.line_map.append(self.gpa, .{ .buf_start = 0, .src_start = src_start, .src_end = src_end });
        try lex.appendReplaceNul(self.gpa, &self.buf, raw);
        try self.parseCurrentBuffer(handler);
    }

    fn nodeHasByte(self: *const InlineParser, idx: u32, byte: u8) bool {
        for (self.tree.nodeLines(idx)) |ls| {
            if (std.mem.indexOfScalar(u8, self.src[ls.start..ls.end], byte) != null) return true;
        }
        return false;
    }

    fn assembleBlockBuffer(self: *InlineParser, lines: []const blocks.LineSlice, trim_final_ws: bool) !void {
        self.resetBlockState();

        // Assemble inline content into `self.buf`, replacing NUL -> U+FFFD, stripping final
        // spaces/tabs per CommonMark §4.8 / §4.3.
        for (lines, 0..) |ls, li| {
            const raw = self.src[ls.start..ls.end];
            try self.line_map.append(self.gpa, .{
                .buf_start = @intCast(self.buf.items.len),
                .src_start = ls.start,
                .src_end = ls.end,
            });
            // Leading spaces on lines of paragraphs/setext headings were already stripped in blocks.zig.
            try lex.appendReplaceNul(self.gpa, &self.buf, raw);
            if (li + 1 < lines.len) try self.buf.append(self.gpa, '\n');
        }

        if (trim_final_ws) {
            while (self.buf.items.len > 0) {
                const last = self.buf.items[self.buf.items.len - 1];
                if (last == ' ' or last == '\t') {
                    self.buf.items.len -= 1;
                } else break;
            }
        }
    }

    fn emitHeadingWithAttrs(
        self: *InlineParser,
        idx: u32,
        level: u8,
        source: ev.SourceSpan,
        trim_final_ws: bool,
        handler: anytype,
    ) !void {
        const lines = self.tree.nodeLines(idx);
        try self.assembleBlockBuffer(lines, trim_final_ws);
        if (self.buf.items.len > 0) {
            try self.parseBufferItems();
        }
        const heading_id = self.extractHeadingAnchorId();
        if (self.saw_standalone_anchor) self.tidyAnchorWhitespace();

        const blk: ev.Block = .{ .heading = .{ .level = level, .id = heading_id } };
        try handler.enterBlock(blk, source);
        if (self.head != none) try self.emitItemList(handler);
        try handler.leaveBlock(blk, source);
    }

    fn parseAndEmitInlines(self: *InlineParser, idx: u32, trim_final_ws: bool, handler: anytype) !void {
        const lines = self.tree.nodeLines(idx);
        if (lines.len == 0) return;

        // Zero-copy fast path for single-line blocks with no inline syntax triggers!
        if (lines.len == 1) {
            var raw = self.src[lines[0].start..lines[0].end];
            if (trim_final_ws) {
                while (raw.len > 0 and (raw[raw.len - 1] == ' ' or raw[raw.len - 1] == '\t')) raw.len -= 1;
            }
            if (raw.len == 0) return;
            if (!self.hasInlineSpecial(raw)) {
                const span: ev.SourceSpan = .{ .start = lines[0].start, .end = lines[0].start + @as(u32, @intCast(raw.len)) };
                if (self.options.extensions.autolinks) {
                    _ = self.arena.reset(.retain_capacity);
                    try gfm_autolinks.emitWithAutolinks(self.arenaAlloc(), raw, span, handler);
                } else {
                    try handler.text(.normal, raw, span);
                }
                return;
            }
        }

        try self.assembleBlockBuffer(lines, trim_final_ws);
        try self.parseCurrentBuffer(handler);
    }

    fn parseCurrentBuffer(self: *InlineParser, handler: anytype) !void {
        if (self.buf.items.len == 0) return;
        try self.parseBufferItems();
        if (self.saw_standalone_anchor) self.tidyAnchorWhitespace();
        try self.emitItemList(handler);
    }

    fn parseBufferItems(self: *InlineParser) !void {
        const text = self.buf.items;
        if (text.len == 0) return;

        // Scan inline tokens into the doubly-linked item list.
        var pos: usize = 0;
        var text_start: usize = 0;
        const sp_tbl = &self.special;

        while (pos < text.len) {
            while (pos < text.len and !sp_tbl[text[pos]]) pos += 1;
            if (pos >= text.len) break;
            const c = text[pos];
            switch (c) {
                '\n' => {
                    // Hard or soft line break (§6.7–6.8).
                    // Check trailing spaces before '\n'.
                    var end_before_ws = pos;
                    while (end_before_ws > text_start and text[end_before_ws - 1] == ' ') end_before_ws -= 1;
                    const trailing_spaces = pos - end_before_ws;
                    // Also check if preceding emitted item ended with spaces!
                    if (end_before_ws > text_start) {
                        _ = try self.appendItem(.{
                            .kind = .text,
                            .text = text[text_start..end_before_ws],
                            .src_span = self.mapSpan(text_start, end_before_ws),
                        });
                    }
                    var total_trailing_spaces = trailing_spaces;
                    if (end_before_ws == text_start) {
                        // Trim trailing spaces from the last text item if any.
                        if (self.tail != none and self.items.items[self.tail].kind == .text) {
                            var t = self.items.items[self.tail].text;
                            while (t.len > 0 and t[t.len - 1] == ' ') {
                                t.len -= 1;
                                total_trailing_spaces += 1;
                            }
                            self.items.items[self.tail].text = t;
                            if (t.len == 0) self.items.items[self.tail].kind = .skip;
                        }
                    }
                    // Strip trailing tabs before soft break too (CommonMark §6.8: spaces stripped; tabs before \n remain!).
                    _ = try self.appendItem(.{
                        .kind = if (total_trailing_spaces >= 2) .hard_break else .soft_break,
                        .src_span = self.mapSpan(pos, pos + 1),
                    });
                    pos += 1;
                    // Strip leading spaces/tabs after newline (CommonMark §6.7–6.8).
                    while (pos < text.len and (text[pos] == ' ' or text[pos] == '\t')) pos += 1;
                    text_start = pos;
                },
                '\\' => {
                    if (pos + 1 < text.len) {
                        const next = text[pos + 1];
                        if (next == '\n') {
                            try self.flushText(text, text_start, pos);
                            _ = try self.appendItem(.{
                                .kind = .hard_break,
                                .src_span = self.mapSpan(pos, pos + 2),
                            });
                            pos += 2;
                            while (pos < text.len and (text[pos] == ' ' or text[pos] == '\t')) pos += 1;
                            text_start = pos;
                            continue;
                        }
                        if (uni.isAsciiPunct(next)) {
                            try self.flushText(text, text_start, pos);
                            // Tag escaped punctuation as `.escaped_text` so GFM autolinks do not coalesce across escapes.
                            _ = try self.appendItem(.{
                                .kind = .escaped_text,
                                .text = text[pos + 1 .. pos + 2],
                                .src_span = self.mapSpan(pos, pos + 2),
                            });
                            pos += 2;
                            text_start = pos;
                            continue;
                        }
                    }
                    pos += 1;
                },
                '`' => {
                    try self.flushText(text, text_start, pos);
                    pos = try self.parseCodeSpan(text, pos);
                    text_start = pos;
                },
                '&' => {
                    var ebuf: [8]u8 = undefined;
                    if (entities.decode(text[pos..], &ebuf)) |dec| {
                        try self.flushText(text, text_start, pos);
                        const copy = try self.arenaAlloc().dupe(u8, dec.text);
                        _ = try self.appendItem(.{
                            .kind = .entity,
                            .text = copy,
                            .src_span = self.mapSpan(pos, pos + dec.consumed),
                        });
                        pos += dec.consumed;
                        text_start = pos;
                    } else {
                        pos += 1;
                    }
                },
                '<' => {
                    if (lex.matchAutolink(text[pos..])) |al| {
                        try self.flushText(text, text_start, pos);
                        const href = if (al.is_email)
                            try std.fmt.allocPrint(self.arenaAlloc(), "mailto:{s}", .{al.inner})
                        else
                            al.inner;
                        const sp = self.mapSpan(pos, pos + al.consumed);
                        const link_ev: ev.Span = .{ .link = .{ .href = href, .autolink = true } };
                        _ = try self.appendItem(.{ .kind = .open_span, .span_ev = link_ev, .src_span = sp });
                        _ = try self.appendItem(.{ .kind = .text, .text = al.inner, .src_span = sp });
                        _ = try self.appendItem(.{ .kind = .close_span, .span_ev = link_ev, .src_span = sp });
                        pos += al.consumed;
                        text_start = pos;
                    } else if (self.matchRawHtmlCached(text, pos)) |hlen| {
                        try self.flushText(text, text_start, pos);
                        _ = try self.appendItem(.{
                            .kind = .html,
                            .text = text[pos .. pos + hlen],
                            .src_span = self.mapSpan(pos, pos + hlen),
                        });
                        pos += hlen;
                        text_start = pos;
                    } else {
                        pos += 1;
                    }
                },
                '*', '_' => {
                    try self.flushText(text, text_start, pos);
                    pos = try self.parseDelimiterRun(text, pos, c);
                    text_start = pos;
                },
                '~' => {
                    if (self.options.extensions.strikethrough) {
                        try self.flushText(text, text_start, pos);
                        pos = try self.parseDelimiterRun(text, pos, '~');
                        text_start = pos;
                    } else {
                        pos += 1;
                    }
                },
                '!' => {
                    if (pos + 1 < text.len and text[pos + 1] == '[') {
                        // Do not swallow `![` as an image opener when `[^label]` is a defined footnote!
                        if (self.options.extensions.footnotes and pos + 2 < text.len and text[pos + 2] == '^') {
                            if (ext_fn.matchRef(text, pos + 1)) |fref| {
                                if (self.lookupFootnoteDef(fref.label) != null) {
                                    pos += 1;
                                    continue;
                                }
                            }
                        }
                        try self.flushText(text, text_start, pos);
                        const item_idx = try self.appendItem(.{
                            .kind = .open_bracket,
                            .text = "![",
                            .src_span = self.mapSpan(pos, pos + 2),
                        });
                        try self.pushBracket(item_idx, pos + 2, true);
                        pos += 2;
                        text_start = pos;
                    } else {
                        pos += 1;
                    }
                },
                '[' => {
                    // Opt-in: Wikilinks `[[target]]` / `[[target|label]]`
                    if (self.options.extensions.wikilinks and pos + 1 < text.len and text[pos + 1] == '[') {
                        if (ext_wiki.match(text, pos, &self.wikilink_failed)) |wl| {
                            try self.flushText(text, text_start, pos);
                            const sp = self.mapSpan(pos, pos + wl.consumed);
                            const target = try self.arenaAlloc().dupe(u8, wl.target);
                            const wl_ev: ev.Span = .{ .wikilink = .{ .target = target } };
                            _ = try self.appendItem(.{ .kind = .open_span, .span_ev = wl_ev, .src_span = sp });
                            _ = try self.appendItem(.{ .kind = .text, .text = wl.label, .src_span = sp });
                            _ = try self.appendItem(.{ .kind = .close_span, .span_ev = wl_ev, .src_span = sp });
                            pos += wl.consumed;
                            text_start = pos;
                            continue;
                        }
                    }
                    // Opt-in: Footnote references `[^label]`
                    if (self.options.extensions.footnotes and pos + 1 < text.len and text[pos + 1] == '^') {
                        if (ext_fn.matchRef(text, pos)) |fref| {
                            if (self.lookupFootnoteDef(fref.label)) |def_node| {
                                try self.flushText(text, text_start, pos);
                                const sp = self.mapSpan(pos, pos + fref.consumed);
                                const ref_info = try self.rootParser().registerFootnoteRef(fref.label, def_node);
                                const fn_ev: ev.Span = .{ .footnote_ref = .{
                                    .label = ref_info.label,
                                    .index = ref_info.index,
                                    .ref_num = ref_info.ref_num,
                                } };
                                _ = try self.appendItem(.{ .kind = .open_span, .span_ev = fn_ev, .src_span = sp });
                                _ = try self.appendItem(.{ .kind = .close_span, .span_ev = fn_ev, .src_span = sp });
                                pos += fref.consumed;
                                text_start = pos;
                                continue;
                            } else if (self.options.diagnostics) |d| {
                                // Skip warning during footnote prepass or when `[^label]` is actually a link or bracketed anchor (`(`, `[`, `{#id}`).
                                const after = pos + fref.consumed;
                                var is_other_construct = after < text.len and (text[after] == '(' or text[after] == '[' or
                                    (self.options.extensions.anchor_attributes and text[after] == '{' and ext_anchors.matchInline(text, after) != null));
                                if (!is_other_construct and (self.tree.link_refs.count() > 0 or (self.parent_parser != null and self.parent_parser.?.tree.link_refs.count() > 0))) {
                                    try uni.normalizeLabel(self.gpa, &self.label_buf, text[pos + 1 .. after - 1]);
                                    if (self.lookupLinkRef(self.label_buf.items) != null) is_other_construct = true;
                                }
                                if (!is_other_construct and self.footnote_phase != .prepass) {
                                    d.add(self.src, .reference, self.mapSpan(pos, after), "Undefined footnote reference '[^{s}]'", .{fref.label});
                                }
                            }
                        }
                    }
                    try self.flushText(text, text_start, pos);
                    const item_idx = try self.appendItem(.{
                        .kind = .open_bracket,
                        .text = "[",
                        .src_span = self.mapSpan(pos, pos + 1),
                    });
                    try self.pushBracket(item_idx, pos + 1, false);
                    pos += 1;
                    text_start = pos;
                },
                '^' => {
                    // Opt-in: Pandoc inline footnotes `^[text]`
                    if (self.options.extensions.footnotes and pos + 1 < text.len and text[pos + 1] == '[') {
                        if (try self.matchInlineFootnoteCached(text, pos)) |inote| {
                            try self.flushText(text, text_start, pos);
                            const sp = self.mapSpan(pos, pos + inote.consumed);
                            const content_start = self.mapSpan(pos + 2, pos + 2).start;
                            const reg_span = if (self.span_segments.len > 0) remapSpan(self.span_segments, sp) else sp;
                            const reg_content_start = if (self.span_segments.len > 0) remapOffset(self.span_segments, content_start) else content_start;
                            const ref_info = try self.rootParser().registerInlineFootnote(inote.content, reg_span, reg_content_start);
                            const fn_ev: ev.Span = .{ .footnote_ref = .{
                                .label = ref_info.label,
                                .index = ref_info.index,
                                .ref_num = 1,
                            } };
                            _ = try self.appendItem(.{ .kind = .open_span, .span_ev = fn_ev, .src_span = sp });
                            _ = try self.appendItem(.{ .kind = .close_span, .span_ev = fn_ev, .src_span = sp });
                            pos += inote.consumed;
                            text_start = pos;
                            continue;
                        }
                    }
                    pos += 1;
                },
                '$' => {
                    // Opt-in: LaTeX math `$...$` and `$$...$$`
                    if (self.options.extensions.math) {
                        if (ext_math.matchInline(text, pos, &self.math_failed_single, &self.math_failed_double)) |m| {
                            try self.flushText(text, text_start, pos);
                            const sp = self.mapSpan(pos, pos + m.consumed);
                            const m_ev: ev.Span = if (m.is_display) .math_display else .math_inline;
                            _ = try self.appendItem(.{ .kind = .open_span, .span_ev = m_ev, .src_span = sp });
                            _ = try self.appendItem(.{ .kind = .math, .text = m.content, .src_span = sp });
                            _ = try self.appendItem(.{ .kind = .close_span, .span_ev = m_ev, .src_span = sp });
                            pos += m.consumed;
                            text_start = pos;
                            continue;
                        }
                        // Skip the entire consecutive `$` run on failure so `$$$x$$` or `$$x$` does not
                        // step by 1 and misparse from the middle of the delimiter run.
                        while (pos < text.len and text[pos] == '$') pos += 1;
                        continue;
                    }
                    pos += 1;
                },
                '{' => {
                    if (self.options.extensions.anchor_attributes) {
                        if (ext_anchors.matchInline(text, pos)) |anc| {
                            try self.flushText(text, text_start, pos);
                            const id_copy = try self.arenaAlloc().dupe(u8, anc.id);
                            _ = try self.appendItem(.{
                                .kind = .anchor,
                                .text = id_copy,
                                .src_span = self.mapSpan(pos, pos + anc.consumed),
                            });
                            self.saw_standalone_anchor = true;
                            pos += anc.consumed;
                            text_start = pos;
                            continue;
                        }
                    }
                    pos += 1;
                },
                ']' => {
                    try self.flushText(text, text_start, pos);
                    pos = try self.handleCloseBracket(text, pos);
                    text_start = pos;
                },
                else => pos += 1,
            }
        }
        try self.flushText(text, text_start, text.len);

        // Process remaining emphasis delimiters across the entire block.
        try self.processEmphasis(0);
    }

    fn extractHeadingAnchorId(self: *InlineParser) []const u8 {
        var p = self.tail;
        while (p != none) {
            const it = self.items.items[p];
            switch (it.kind) {
                .skip => {},
                .delim => if (it.delim_count > 0) break,
                .text => if (it.text.len > 0) break,
                else => break,
            }
            p = it.prev;
        }
        if (p == none or self.items.items[p].kind != .anchor) return "";

        const heading_id = self.items.items[p].text;
        self.items.items[p].kind = .skip;

        var prev = self.items.items[p].prev;
        var trimmed_soft_break = false;
        while (prev != none) {
            const pit = &self.items.items[prev];
            switch (pit.kind) {
                .skip => {},
                .delim => if (pit.delim_count > 0) break,
                .soft_break => {
                    if (!trimmed_soft_break) {
                        pit.kind = .skip;
                        trimmed_soft_break = true;
                    } else break;
                },
                .text => {
                    if (pit.text.len > 0) {
                        trimTrailingHorizWs(pit);
                        if (pit.kind != .skip) break;
                    }
                },
                else => break,
            }
            prev = pit.prev;
        }
        return heading_id;
    }

    fn tidyAnchorWhitespace(self: *InlineParser) void {
        var last_content: u32 = none;
        var cur = self.head;
        while (cur != none) {
            const it = self.items.items[cur];
            if (isInertItem(it)) {
                cur = it.next;
                continue;
            }
            if (it.kind != .anchor) {
                last_content = cur;
                cur = it.next;
                continue;
            }

            var next_content = it.next;
            while (next_content != none) {
                const nit = self.items.items[next_content];
                if (nit.kind == .anchor or isInertItem(nit)) {
                    next_content = nit.next;
                } else break;
            }

            if (last_content == none) {
                if (next_content != none) {
                    const nit = &self.items.items[next_content];
                    if (nit.kind == .soft_break) {
                        nit.kind = .skip;
                    } else if (nit.kind == .text) {
                        trimLeadingHorizWs(nit);
                    }
                }
            } else if (next_content == none) {
                const lit = &self.items.items[last_content];
                if (lit.kind == .soft_break) {
                    lit.kind = .skip;
                } else if (lit.kind == .text) {
                    trimTrailingHorizWs(lit);
                }
            } else {
                const lit = &self.items.items[last_content];
                const nit = &self.items.items[next_content];
                if (lit.kind == .soft_break) {
                    if (nit.kind == .soft_break) {
                        nit.kind = .skip;
                    } else if (nit.kind == .text) {
                        trimLeadingHorizWs(nit);
                    }
                } else if (lit.kind == .hard_break) {
                    if (nit.kind == .soft_break) {
                        nit.kind = .skip;
                    } else if (nit.kind == .text) {
                        trimLeadingHorizWs(nit);
                    }
                } else if (lit.kind == .text and lit.text.len > 0 and
                    (lit.text[lit.text.len - 1] == ' ' or lit.text[lit.text.len - 1] == '\t'))
                {
                    if (nit.kind == .soft_break or nit.kind == .hard_break) {
                        trimTrailingHorizWs(lit);
                    } else if (nit.kind == .text and (nit.text[0] == ' ' or nit.text[0] == '\t')) {
                        trimLeadingHorizWs(nit);
                    }
                }
            }

            cur = next_content;
        }
    }

    fn emitItemList(self: *InlineParser, handler: anytype) !void {
        // Walk doubly-linked list and emit push events!
        var cur_idx = self.head;
        var link_depth: u32 = 0;
        const do_autolinks = self.options.extensions.autolinks;
        while (cur_idx != none) {
            const it = self.items.items[cur_idx];
            if (do_autolinks and link_depth == 0 and isPlainTextItem(it)) {
                // Coalesce consecutive plain-text items (.text, .open_bracket, leftover .delim)
                // so extended autolinks spanning literal '_' or '~' (e.g. `a_b@c.com`, `www._a.b.c`)
                // are matched as a single contiguous run.
                const first_text = plainTextSlice(it);
                const first_span = it.src_span;
                const next_idx = it.next;
                if (next_idx == none or !isPlainTextItem(self.items.items[next_idx])) {
                    if (first_text.len > 0) {
                        try gfm_autolinks.emitWithAutolinks(self.arenaAlloc(), first_text, first_span, handler);
                    }
                    cur_idx = next_idx;
                } else {
                    self.tmp_buf.clearRetainingCapacity();
                    var span = first_span;
                    var p = cur_idx;
                    while (p != none and isPlainTextItem(self.items.items[p])) {
                        const pit = self.items.items[p];
                        const sl = plainTextSlice(pit);
                        if (sl.len > 0) {
                            try self.tmp_buf.appendSlice(self.gpa, sl);
                            span.end = pit.src_span.end;
                        }
                        p = pit.next;
                    }
                    if (self.tmp_buf.items.len > 0) {
                        try gfm_autolinks.emitWithAutolinks(self.arenaAlloc(), self.tmp_buf.items, span, handler);
                    }
                    cur_idx = p;
                }
                continue;
            }
            switch (it.kind) {
                .skip => {},
                .text, .escaped_text, .open_bracket => {
                    if (it.text.len > 0) try handler.text(.normal, it.text, it.src_span);
                },
                .delim => {
                    if (it.delim_count > 0) {
                        try handler.text(.normal, it.text[0..it.delim_count], it.src_span);
                    }
                },
                .code => {
                    try handler.enterSpan(.code, it.src_span);
                    if (it.text.len > 0) try handler.text(.code, it.text, it.src_span);
                    try handler.leaveSpan(.code, it.src_span);
                },
                .html => try handler.text(.html, it.text, it.src_span),
                .math => try handler.text(.math, it.text, it.src_span),
                .entity => try handler.text(.entity, it.text, it.src_span),
                .soft_break => try handler.text(.soft_break, "\n", it.src_span),
                .hard_break => try handler.text(.hard_break, "\n", it.src_span),
                .open_span => {
                    // Track both `.link` and `.wikilink` so GFM autolinks never nest inside `<a>` tags.
                    if (it.span_ev == .link or it.span_ev == .wikilink) link_depth += 1;
                    try handler.enterSpan(it.span_ev, it.src_span);
                },
                .close_span => {
                    if ((it.span_ev == .link or it.span_ev == .wikilink) and link_depth > 0) link_depth -= 1;
                    try handler.leaveSpan(it.span_ev, it.src_span);
                },
                .anchor => {
                    const an_ev: ev.Span = .{ .anchor = .{ .id = it.text, .bracketed = false } };
                    try handler.enterSpan(an_ev, it.src_span);
                    try handler.leaveSpan(an_ev, it.src_span);
                },
            }
            cur_idx = it.next;
        }
    }

    fn registerFootnoteRef(self: *InlineParser, label: []const u8, def_node: u32) !struct { label: []const u8, index: u32, ref_num: u32 } {
        const gop = try self.ref_footnote_map.getOrPut(self.gpa, label);
        if (!gop.found_existing) {
            const idx: u32 = @intCast(self.ref_footnotes.items.len);
            const key = try self.fn_arena.allocator().dupe(u8, label);
            gop.key_ptr.* = key;
            gop.value_ptr.* = idx;
            const emitted: u32 = if (self.footnote_phase == .prepass) 0 else 1;
            try self.ref_footnotes.append(self.gpa, .{
                .label = key,
                .node_idx = def_node,
                .ref_count = 1,
                .emitted_count = emitted,
            });
            return .{ .label = key, .index = idx + 1, .ref_num = 1 };
        }
        const rf = &self.ref_footnotes.items[gop.value_ptr.*];
        switch (self.footnote_phase) {
            .body => {
                rf.ref_count += 1;
                rf.emitted_count += 1;
            },
            .prepass => {
                rf.ref_count += 1;
            },
            .emit_defs => {
                // `ref_count` was already finalized during prepass; only advance `emitted_count` for unique `ref_num`s.
                rf.emitted_count += 1;
            },
        }
        return .{ .label = rf.label, .index = gop.value_ptr.* + 1, .ref_num = rf.emitted_count };
    }

    fn registerInlineFootnote(
        self: *InlineParser,
        content: []const u8,
        span: ev.SourceSpan,
        content_start: u32,
    ) !struct { label: []const u8, index: u32 } {
        self.inline_fn_counter += 1;
        var key_buf: [32]u8 = undefined;
        const key_tmp = std.fmt.bufPrint(&key_buf, "inline-{d}", .{self.inline_fn_counter}) catch unreachable;
        if (self.footnote_phase == .emit_defs) {
            if (self.ref_footnote_map.get(key_tmp)) |existing_idx| {
                const rf = self.ref_footnotes.items[existing_idx];
                return .{ .label = rf.label, .index = existing_idx + 1 };
            }
        }
        const label = try self.fn_arena.allocator().dupe(u8, key_tmp);
        const content_copy = try self.fn_arena.allocator().dupe(u8, content);
        const idx: u32 = @intCast(self.ref_footnotes.items.len);
        try self.ref_footnote_map.put(self.gpa, label, idx);
        try self.ref_footnotes.append(self.gpa, .{
            .label = label,
            .node_idx = none,
            .inline_content = content_copy,
            .inline_span = span,
            .inline_content_start = content_start,
            .ref_count = 1,
            .emitted_count = if (self.footnote_phase == .prepass) 0 else 1,
        });
        return .{ .label = label, .index = idx + 1 };
    }

    /// O(n) wrapper around `ext_fn.matchInlineNote`: on the first unclosed `^[` in a block,
    /// precomputes all unclosed `[` offsets in a single linear pass so repeated `^[` cannot degrade to O(n^2).
    fn matchInlineFootnoteCached(self: *InlineParser, text: []const u8, pos: usize) !?ext_fn.InlineNoteMatch {
        if (self.unclosed_inline_fn_built) {
            const bracket_pos = pos + 1;
            const list = self.unclosed_inline_fn_brackets.items;
            while (self.unclosed_inline_fn_cursor < list.len and list[self.unclosed_inline_fn_cursor] < bracket_pos) {
                self.unclosed_inline_fn_cursor += 1;
            }
            if (self.unclosed_inline_fn_cursor < list.len and list[self.unclosed_inline_fn_cursor] == bracket_pos) {
                return null;
            }
            return ext_fn.matchInlineNote(text, pos);
        }
        if (ext_fn.matchInlineNote(text, pos)) |inote| return inote;
        // Build sorted list of unclosed `[` indices from `pos + 1` to EOF in one pass.
        self.unclosed_inline_fn_brackets.clearRetainingCapacity();
        var i = pos + 1;
        while (i < text.len) : (i += 1) {
            switch (text[i]) {
                '\\' => {
                    if (i + 1 < text.len) i += 1;
                },
                '[' => try self.unclosed_inline_fn_brackets.append(self.gpa, i),
                ']' => {
                    if (self.unclosed_inline_fn_brackets.items.len > 0) {
                        self.unclosed_inline_fn_brackets.items.len -= 1;
                    }
                },
                else => {},
            }
        }
        self.unclosed_inline_fn_cursor = 0;
        self.unclosed_inline_fn_built = true;
        return null;
    }

    fn flushText(self: *InlineParser, text: []const u8, start: usize, end: usize) !void {
        if (end > start) {
            _ = try self.appendItem(.{
                .kind = .text,
                .text = text[start..end],
                .src_span = self.mapSpan(start, end),
            });
        }
    }

    fn appendItem(self: *InlineParser, item: InlineItem) !u32 {
        const idx: u32 = @intCast(self.items.items.len);
        var it = item;
        it.prev = self.tail;
        it.next = none;
        try self.items.append(self.gpa, it);
        if (self.tail != none) {
            self.items.items[self.tail].next = idx;
        } else {
            self.head = idx;
        }
        self.tail = idx;
        return idx;
    }

    fn insertAfter(self: *InlineParser, anchor_idx: u32, item: InlineItem) !u32 {
        const idx: u32 = @intCast(self.items.items.len);
        const old_next = self.items.items[anchor_idx].next;
        var it = item;
        it.prev = anchor_idx;
        it.next = old_next;
        try self.items.append(self.gpa, it);
        self.items.items[anchor_idx].next = idx;
        if (old_next != none) {
            self.items.items[old_next].prev = idx;
        } else {
            self.tail = idx;
        }
        return idx;
    }

    fn insertBefore(self: *InlineParser, anchor_idx: u32, item: InlineItem) !u32 {
        const idx: u32 = @intCast(self.items.items.len);
        const old_prev = self.items.items[anchor_idx].prev;
        var it = item;
        it.prev = old_prev;
        it.next = anchor_idx;
        try self.items.append(self.gpa, it);
        self.items.items[anchor_idx].prev = idx;
        if (old_prev != none) {
            self.items.items[old_prev].next = idx;
        } else {
            self.head = idx;
        }
        return idx;
    }

    fn mapOffset(self: *const InlineParser, bpos: usize) u32 {
        const lm = self.line_map.items;
        if (lm.len == 0) return 0;
        var lo: usize = 0;
        if (lm.len > 1) {
            var hi: usize = lm.len;
            while (lo + 1 < hi) {
                const mid = lo + (hi - lo) / 2;
                if (lm[mid].buf_start <= bpos) lo = mid else hi = mid;
            }
        }
        // Clamp to the line's source end so NUL -> U+FFFD expansion cannot overshoot `self.src.len`.
        const raw = lm[lo].src_start +| @as(u32, @intCast(bpos - lm[lo].buf_start));
        return @min(raw, lm[lo].src_end);
    }

    fn mapSpan(self: *const InlineParser, bstart: usize, bend: usize) ev.SourceSpan {
        if (self.line_map.items.len == 0) return .{};
        // Map both endpoints through `line_map` so multi-line constructs reflect stripped prefixes and never overshoot `src.len`.
        const s = self.mapOffset(bstart);
        const e = self.mapOffset(bend);
        return .{ .start = s, .end = @max(s, e) };
    }

    // -----------------------------------------------------------------------
    // Code spans (§6.1) — O(n) via failure-position memoization
    // -----------------------------------------------------------------------

    fn parseCodeSpan(self: *InlineParser, text: []const u8, start: usize) !usize {
        var i = start;
        while (i < text.len and text[i] == '`') i += 1;
        const tick_len = i - start;

        // O(n) guard: if we already searched past `i` for this exact length and found none, bail immediately.
        const already_failed = if (tick_len < self.backtick_failed.len)
            self.backtick_failed[tick_len] > i
        else
            (self.backtick_long_failed.get(tick_len) orelse 0) > i;

        if (!already_failed) {
            var j = i;
            while (j < text.len) {
                if (text[j] == '`') {
                    const close_start = j;
                    while (j < text.len and text[j] == '`') j += 1;
                    if (j - close_start == tick_len) {
                        // Matched code span!
                        const raw = text[i..close_start];
                        const content = try self.normalizeCodeSpan(raw);
                        _ = try self.appendItem(.{
                            .kind = .code,
                            .text = content,
                            .src_span = self.mapSpan(start, j),
                        });
                        return j;
                    }
                } else {
                    j += 1;
                }
            }
            if (tick_len < self.backtick_failed.len) {
                self.backtick_failed[tick_len] = text.len;
            } else {
                try self.backtick_long_failed.put(self.gpa, tick_len, text.len);
            }
            self.backtick_dirty = true;
        }

        // Unmatched backticks: emit literally.
        _ = try self.appendItem(.{
            .kind = .text,
            .text = text[start..i],
            .src_span = self.mapSpan(start, i),
        });
        return i;
    }

    fn normalizeCodeSpan(self: *InlineParser, raw: []const u8) ![]const u8 {
        if (raw.len == 0) return "";
        const copy = try self.arenaAlloc().dupe(u8, raw);
        // Convert line endings to spaces (§6.1).
        for (copy) |*ch| {
            if (ch.* == '\n') ch.* = ' ';
        }
        // If starts & ends with space and not all spaces, strip one space from each end.
        if (copy.len >= 2 and copy[0] == ' ' and copy[copy.len - 1] == ' ') {
            var all_spaces = true;
            for (copy) |ch| if (ch != ' ') {
                all_spaces = false;
                break;
            };
            if (!all_spaces) return copy[1 .. copy.len - 1];
        }
        return copy;
    }

    // -----------------------------------------------------------------------
    // Raw HTML inline (§6.6) — O(n) via failure-position memoization
    // -----------------------------------------------------------------------

    fn matchRawHtmlCached(self: *InlineParser, text: []const u8, pos: usize) ?usize {
        if (pos + 2 >= text.len) return null;
        const c1 = text[pos + 1];
        const bucket: usize = if (std.ascii.isAlphabetic(c1))
            0
        else if (c1 == '/')
            1
        else if (c1 == '?')
            3
        else if (c1 == '!') blk: {
            if (pos + 3 < text.len and text[pos + 2] == '-' and text[pos + 3] == '-') break :blk 2;
            if (std.mem.startsWith(u8, text[pos + 2 ..], "[CDATA[")) break :blk 5;
            // Only cache declaration failures when `<!` is actually followed by an ASCII letter;
            // otherwise invalid sequences like `<!1` poison `html_failed[4]` for later `<!DOCTYPE ...>`.
            if (std.ascii.isAlphabetic(text[pos + 2])) break :blk 4;
            return null;
        } else return null;

        if (self.html_failed[bucket] > pos) return null;
        if (lex.matchRawHtmlInline(text[pos..])) |hlen| return hlen;
        // For unbounded searches (comment, pi, decl, cdata), no closer exists anywhere ahead!
        if (bucket >= 2) self.html_failed[bucket] = text.len;
        return null;
    }

    // -----------------------------------------------------------------------
    // Delimiter runs & emphasis (§6.2) — O(n) with opener_bottom cache
    // -----------------------------------------------------------------------

    fn parseDelimiterRun(self: *InlineParser, text: []const u8, start: usize, ch: u8) !usize {
        var i = start;
        while (i < text.len and text[i] == ch) i += 1;
        const count: u32 = @intCast(i - start);

        const before_cp: u21 = uni.decodeBackward(text, start);
        const after_cp: u21 = if (i < text.len) uni.decodeForward(text, i).cp else ' ';

        const before_ws = uni.isUnicodeWhitespace(before_cp);
        const after_ws = uni.isUnicodeWhitespace(after_cp);
        const before_punct = uni.isUnicodePunct(before_cp);
        const after_punct = uni.isUnicodePunct(after_cp);

        const left_flanking = !after_ws and (!after_punct or before_ws or before_punct);
        const right_flanking = !before_ws and (!before_punct or after_ws or after_punct);

        const can_open = if (ch == '_')
            left_flanking and (!right_flanking or before_punct)
        else
            left_flanking;
        const can_close = if (ch == '_')
            right_flanking and (!left_flanking or after_punct)
        else
            right_flanking;

        const item_idx = try self.appendItem(.{
            .kind = .delim,
            .text = text[start..i],
            .src_span = self.mapSpan(start, i),
            .delim_count = count,
        });

        if ((can_open or can_close) and (ch != '~' or count <= 2)) {
            try self.delims.append(self.gpa, .{
                .item_idx = item_idx,
                .char = ch,
                .orig_len = count,
                .count = count,
                .can_open = can_open,
                .can_close = can_close,
            });
        }
        return i;
    }

    fn unlinkDelim(self: *InlineParser, idx: u32) void {
        const p = self.delims.items[idx].prev;
        const n = self.delims.items[idx].next;
        if (p != none) self.delims.items[p].next = n;
        if (n != none) self.delims.items[n].prev = p;
    }

    fn processEmphasis(self: *InlineParser, stack_bottom: usize) !void {
        const len = self.delims.items.len;
        if (stack_bottom >= len) return;

        // Link the unprocessed slice `[stack_bottom .. len)` into an intrusive doubly-linked list
        // so matched/intervening delimiters unlink in O(1) instead of rescanning inactive slots (O(n^2)).
        for (stack_bottom..len) |i| {
            self.delims.items[i].prev = if (i > stack_bottom) @intCast(i - 1) else none;
            self.delims.items[i].next = if (i + 1 < len) @intCast(i + 1) else none;
        }

        // opener_bottom[char_idx (0='*', 1='_', 2='~')][closer_len % 3][closer_can_open ? 1 : 0]
        var opener_bottom: [3][3][2]usize = @splat(@splat(@splat(stack_bottom)));

        var closer_i: u32 = @intCast(stack_bottom);
        while (closer_i != none) {
            const closer = self.delims.items[closer_i];
            if (!closer.can_close or closer.count == 0) {
                closer_i = closer.next;
                continue;
            }

            const char_idx: usize = switch (closer.char) {
                '*' => 0,
                '_' => 1,
                else => 2, // '~'
            };
            const mod3: usize = closer.orig_len % 3;
            const c_open_idx: usize = if (closer.can_open) 1 else 0;
            const bottom = opener_bottom[char_idx][mod3][c_open_idx];

            // Search backward along active links only.
            var found_opener: u32 = none;
            var j = closer.prev;
            while (j != none and j >= bottom) : (j = self.delims.items[j].prev) {
                const op = self.delims.items[j];
                if (!op.can_open or op.count == 0 or op.char != closer.char) continue;
                if (closer.char == '~') {
                    // GFM strikethrough: exact length match (1 or 2).
                    if (op.orig_len != closer.orig_len) continue;
                } else {
                    // Rule of 3 (CommonMark §6.2): if either can both open and close,
                    // sum of original lengths cannot be a multiple of 3 unless BOTH are multiples of 3.
                    if ((op.can_close or closer.can_open) and
                        (op.orig_len + closer.orig_len) % 3 == 0 and
                        (op.orig_len % 3 != 0 or closer.orig_len % 3 != 0))
                    {
                        continue;
                    }
                }
                found_opener = j;
                break;
            }

            if (found_opener != none) {
                const op_i = found_opener;
                const use_delims: u32 = if (self.delims.items[closer_i].char == '~')
                    self.delims.items[closer_i].count
                else if (self.delims.items[op_i].count >= 2 and self.delims.items[closer_i].count >= 2)
                    2
                else
                    1;
                const span_ev: ev.Span = if (self.delims.items[closer_i].char == '~')
                    .strikethrough
                else if (use_delims == 2)
                    .strong
                else
                    .emphasis;

                self.delims.items[op_i].count -= use_delims;
                self.delims.items[closer_i].count -= use_delims;
                const op_item = self.delims.items[op_i].item_idx;
                const cl_item = self.delims.items[closer_i].item_idx;
                self.items.items[op_item].delim_count = self.delims.items[op_i].count;
                self.items.items[cl_item].delim_count = self.delims.items[closer_i].count;

                const sp = ev.SourceSpan{
                    .start = self.items.items[op_item].src_span.start,
                    .end = self.items.items[cl_item].src_span.end,
                };
                _ = try self.insertAfter(op_item, .{ .kind = .open_span, .span_ev = span_ev, .src_span = sp });
                _ = try self.insertBefore(cl_item, .{ .kind = .close_span, .span_ev = span_ev, .src_span = sp });

                // Unlink all delimiters strictly between opener and closer in O(1).
                self.delims.items[op_i].next = closer_i;
                self.delims.items[closer_i].prev = op_i;

                if (self.delims.items[op_i].count == 0) self.unlinkDelim(op_i);
                const next_closer = self.delims.items[closer_i].next;
                if (self.delims.items[closer_i].count == 0) {
                    self.unlinkDelim(closer_i);
                    closer_i = next_closer;
                }
            } else {
                // No opener found: update lower bound so future identical closers stop here!
                opener_bottom[char_idx][mod3][c_open_idx] = closer_i;
                const next_closer = self.delims.items[closer_i].next;
                if (!self.delims.items[closer_i].can_open) {
                    self.unlinkDelim(closer_i);
                }
                closer_i = next_closer;
            }
        }

        // Truncate delimiter stack back to stack_bottom.
        self.delims.items.len = stack_bottom;
    }

    // -----------------------------------------------------------------------
    // Links & Images (§6.3–6.4)
    // -----------------------------------------------------------------------

    fn pushBracket(self: *InlineParser, item_idx: u32, content_start: usize, is_image: bool) !void {
        if (self.brackets.items.len > 0) {
            self.brackets.items[self.brackets.items.len - 1].bracket_after = true;
        }
        try self.brackets.append(self.gpa, .{
            .item_idx = item_idx,
            .content_start = content_start,
            .delim_bottom = self.delims.items.len,
            .is_image = is_image,
        });
    }

    fn handleCloseBracket(self: *InlineParser, text: []const u8, close_pos: usize) !usize {
        if (self.brackets.items.len == 0) {
            _ = try self.appendItem(.{ .kind = .text, .text = "]", .src_span = self.mapSpan(close_pos, close_pos + 1) });
            return close_pos + 1;
        }

        const br = self.brackets.pop().?;

        var href: []const u8 = "";
        var title: []const u8 = "";
        var matched = false;
        var after_pos = close_pos + 1;

        if (br.active) {
            // 1. Inline link: `](dest "title")`
            if (after_pos < text.len and text[after_pos] == '(') {
                if (try self.parseInlineLinkTail(text, after_pos)) |inl| {
                    href = inl.href;
                    title = inl.title;
                    after_pos = inl.end_pos;
                    matched = true;
                }
            }

            // 2. Reference link: full `[text][label]`, collapsed `[text][]`, or shortcut `[text]`.
            if (!matched) {
                var ref_label_raw: ?[]const u8 = null;
                var ref_end = after_pos;

                if (after_pos < text.len and text[after_pos] == '[') {
                    if (after_pos + 1 < text.len and text[after_pos + 1] == ']') {
                        // Collapsed reference `[text][]`
                        if (!br.bracket_after) {
                            ref_label_raw = text[br.content_start..close_pos];
                            ref_end = after_pos + 2;
                        }
                    } else if (lex.parseLinkLabel(text[after_pos..])) |lbl| {
                        // Full reference `[text][label]`
                        ref_label_raw = lbl.inner;
                        ref_end = after_pos + lbl.consumed;
                    } else {
                        // Invalid label following `[text]`: shortcut reference still allowed if not followed by `[`?
                        // CommonMark §6.3: shortcut reference CANNOT be followed by `[` + valid label, nor `[]`.
                        // If `[` does not form a valid label, shortcut IS allowed (e.g. `[foo][bar` where `[foo]` is a ref!).
                        if (!br.bracket_after) {
                            ref_label_raw = text[br.content_start..close_pos];
                            ref_end = after_pos;
                        }
                    }
                } else if (!br.bracket_after) {
                    // Shortcut reference `[text]`
                    ref_label_raw = text[br.content_start..close_pos];
                    ref_end = after_pos;
                }

                if (ref_label_raw) |raw_lbl| {
                    if (isValidLabelInner(raw_lbl)) {
                        try uni.normalizeLabel(self.gpa, &self.label_buf, raw_lbl);
                        if (self.lookupLinkRef(self.label_buf.items)) |ref| {
                            href = ref.href;
                            title = ref.title;
                            after_pos = ref_end;
                            matched = true;
                        }
                    }
                }
            }
        }

        // 3. Opt-in: Pandoc bracketed span `[text]{#id}` (never overrides `![image]` or matched links).
        if (!matched and self.options.extensions.anchor_attributes and !br.is_image and
            after_pos < text.len and text[after_pos] == '{')
        {
            if (ext_anchors.matchInline(text, after_pos)) |anc| {
                try self.processEmphasis(br.delim_bottom);
                const id_copy = try self.arenaAlloc().dupe(u8, anc.id);
                after_pos += anc.consumed;
                const sp = ev.SourceSpan{
                    .start = self.items.items[br.item_idx].src_span.start,
                    .end = self.mapSpan(close_pos, after_pos).end,
                };
                const span_ev: ev.Span = .{ .anchor = .{ .id = id_copy, .bracketed = true } };
                self.items.items[br.item_idx].kind = .open_span;
                self.items.items[br.item_idx].span_ev = span_ev;
                self.items.items[br.item_idx].src_span = sp;

                _ = try self.appendItem(.{
                    .kind = .close_span,
                    .span_ev = span_ev,
                    .src_span = sp,
                });
                return after_pos;
            }
        }

        if (!matched) {
            _ = try self.appendItem(.{ .kind = .text, .text = "]", .src_span = self.mapSpan(close_pos, close_pos + 1) });
            return close_pos + 1;
        }

        // Process emphasis inside the link/image content.
        try self.processEmphasis(br.delim_bottom);

        const sp = ev.SourceSpan{
            .start = self.items.items[br.item_idx].src_span.start,
            .end = self.mapSpan(close_pos, after_pos).end,
        };
        const span_ev: ev.Span = if (br.is_image)
            .{ .image = .{ .src = href, .title = title } }
        else
            .{ .link = .{ .href = href, .title = title } };

        self.items.items[br.item_idx].kind = .open_span;
        self.items.items[br.item_idx].span_ev = span_ev;
        self.items.items[br.item_idx].src_span = sp;

        _ = try self.appendItem(.{
            .kind = .close_span,
            .span_ev = span_ev,
            .src_span = sp,
        });

        // CommonMark §6.3: links may not contain other links (images may).
        // Iterate in reverse and stop at the first already-inactive link opener to keep deactivation O(n) total.
        if (!br.is_image) {
            var bi = self.brackets.items.len;
            while (bi > 0) {
                bi -= 1;
                const lower = &self.brackets.items[bi];
                if (!lower.is_image) {
                    if (!lower.active) break;
                    lower.active = false;
                }
            }
        }

        return after_pos;
    }

    fn parseInlineLinkTail(self: *InlineParser, text: []const u8, open_paren: usize) !?struct { href: []const u8, title: []const u8, end_pos: usize } {
        var i = open_paren + 1;
        while (i < text.len and isInlineWs(text[i])) i += 1;
        if (i >= text.len) return null;

        if (text[i] == ')') {
            return .{ .href = "", .title = "", .end_pos = i + 1 };
        }

        const dest = lex.parseLinkDestination(text[i..], true) orelse return null;
        i += dest.consumed;

        const ws_start = i;
        while (i < text.len and isInlineWs(text[i])) i += 1;

        var raw_title: []const u8 = "";
        if (i > ws_start and i < text.len and text[i] != ')') {
            const t = lex.parseLinkTitle(text[i..]) orelse return null;
            raw_title = t.raw;
            i += t.consumed;
            while (i < text.len and isInlineWs(text[i])) i += 1;
        }

        if (i >= text.len or text[i] != ')') return null;

        try lex.unescapeInto(self.gpa, &self.tmp_buf, dest.raw);
        const href = try self.arenaAlloc().dupe(u8, self.tmp_buf.items);
        var title: []const u8 = "";
        if (raw_title.len > 0) {
            try lex.unescapeInto(self.gpa, &self.tmp_buf, raw_title);
            title = try self.arenaAlloc().dupe(u8, self.tmp_buf.items);
        }
        return .{ .href = href, .title = title, .end_pos = i + 1 };
    }
};

inline fn isPlainTextItem(it: InlineItem) bool {
    return switch (it.kind) {
        .text, .open_bracket => true,
        .delim => it.delim_count > 0,
        else => false,
    };
}

inline fn plainTextSlice(it: InlineItem) []const u8 {
    return switch (it.kind) {
        .delim => it.text[0..it.delim_count],
        else => it.text,
    };
}

inline fn isInlineWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

inline fn isTransparentSpan(s: ev.Span) bool {
    return switch (s) {
        .emphasis, .strong, .strikethrough, .link, .wikilink, .anchor => true,
        .code, .image, .math_inline, .math_display, .footnote_ref => false,
    };
}

inline fn isInertItem(it: InlineItem) bool {
    return switch (it.kind) {
        .skip => true,
        .delim => it.delim_count == 0,
        .text => it.text.len == 0,
        .open_span, .close_span => isTransparentSpan(it.span_ev),
        else => false,
    };
}

fn trimLeadingHorizWs(it: *InlineItem) void {
    var s: usize = 0;
    while (s < it.text.len and (it.text[s] == ' ' or it.text[s] == '\t')) s += 1;
    if (s == 0) return;
    it.text = it.text[s..];
    if (it.src_span.start + s <= it.src_span.end) it.src_span.start += @intCast(s);
    if (it.text.len == 0) it.kind = .skip;
}

fn trimTrailingHorizWs(it: *InlineItem) void {
    const before = it.text.len;
    while (it.text.len > 0 and (it.text[it.text.len - 1] == ' ' or it.text[it.text.len - 1] == '\t')) {
        it.text.len -= 1;
    }
    const diff = before - it.text.len;
    if (diff > 0 and it.src_span.end >= it.src_span.start + diff) it.src_span.end -= @intCast(diff);
    if (it.text.len == 0) it.kind = .skip;
}

/// Validates that `inner` (the bytes inside `[...]`) satisfies CommonMark §4.7 label rules:
/// <= 999 bytes, no unescaped `[` or `]`, at least one non-whitespace character.
fn isValidLabelInner(inner: []const u8) bool {
    if (inner.len == 0 or inner.len > 999) return false;
    var i: usize = 0;
    var has_nonspace = false;
    while (i < inner.len) {
        const c = inner[i];
        if (c == '[' or c == ']') return false;
        if (c == '\\' and i + 1 < inner.len and uni.isAsciiPunct(inner[i + 1])) {
            has_nonspace = true;
            i += 2;
            continue;
        }
        if (!isInlineWs(c)) has_nonspace = true;
        i += 1;
    }
    return has_nonspace;
}

const NullHandler = struct {
    pub fn enterBlock(_: *NullHandler, _: ev.Block, _: ev.SourceSpan) !void {}
    pub fn leaveBlock(_: *NullHandler, _: ev.Block, _: ev.SourceSpan) !void {}
    pub fn enterSpan(_: *NullHandler, _: ev.Span, _: ev.SourceSpan) !void {}
    pub fn leaveSpan(_: *NullHandler, _: ev.Span, _: ev.SourceSpan) !void {}
    pub fn text(_: *NullHandler, _: ev.TextKind, _: []const u8, _: ev.SourceSpan) !void {}
};

fn remapOffset(segments: []const SpanSegment, off: u32) u32 {
    if (segments.len == 0) return off;
    var lo: usize = 0;
    var hi: usize = segments.len;
    while (lo + 1 < hi) {
        const mid = lo + (hi - lo) / 2;
        if (segments[mid].body_start <= off) lo = mid else hi = mid;
    }
    const seg = segments[lo];
    if (off <= seg.body_start) return seg.src_start;
    const raw = seg.src_start +| (off - seg.body_start);
    return @min(raw, seg.src_end);
}

fn remapSpan(segments: []const SpanSegment, sp: ev.SourceSpan) ev.SourceSpan {
    const s = remapOffset(segments, sp.start);
    const e = remapOffset(segments, sp.end);
    return .{ .start = s, .end = @max(s, e) };
}

fn RemapSpanHandler(comptime Inner: type) type {
    return struct {
        pub const is_remap_span_handler = true;
        inner: Inner,
        segments: []const SpanSegment,

        pub fn enterBlock(self: *@This(), blk: ev.Block, span: ev.SourceSpan) !void {
            try self.inner.enterBlock(blk, remapSpan(self.segments, span));
        }
        pub fn leaveBlock(self: *@This(), blk: ev.Block, span: ev.SourceSpan) !void {
            try self.inner.leaveBlock(blk, remapSpan(self.segments, span));
        }
        pub fn enterSpan(self: *@This(), sp: ev.Span, span: ev.SourceSpan) !void {
            try self.inner.enterSpan(sp, remapSpan(self.segments, span));
        }
        pub fn leaveSpan(self: *@This(), sp: ev.Span, span: ev.SourceSpan) !void {
            try self.inner.leaveSpan(sp, remapSpan(self.segments, span));
        }
        pub fn text(self: *@This(), kind: ev.TextKind, content: []const u8, span: ev.SourceSpan) !void {
            try self.inner.text(kind, content, remapSpan(self.segments, span));
        }
    };
}

fn UnwrappedRemapType(comptime H: type) type {
    if (@typeInfo(H) == .pointer) {
        const Child = @typeInfo(H).pointer.child;
        if (@typeInfo(Child) == .@"struct" and @hasDecl(Child, "is_remap_span_handler")) {
            return Child;
        }
    }
    return RemapSpanHandler(H);
}

fn makeRemapSpanHandler(handler: anytype, segments: []const SpanSegment) UnwrappedRemapType(@TypeOf(handler)) {
    const H = @TypeOf(handler);
    if (@typeInfo(H) == .pointer) {
        const Child = @typeInfo(H).pointer.child;
        if (@typeInfo(Child) == .@"struct" and @hasDecl(Child, "is_remap_span_handler")) {
            return .{ .inner = handler.inner, .segments = segments };
        }
    }
    return .{ .inner = handler, .segments = segments };
}
