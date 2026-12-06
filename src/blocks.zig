//! Phase 1: CommonMark 0.31.2 block structure parser.
//!
//! Builds a compact flat-array block tree (`BlockNode`) and a normalized link-reference
//! definition map (`LinkRefMap`) in a single O(n) pass over the input lines, storing
//! zero-copy `LineSlice` references back into the original UTF-8 source.

const std = @import("std");
const ev = @import("events.zig");
const lex = @import("lex.zig");
const uni = @import("unicode.zig");
const ext_fm = @import("ext/frontmatter.zig");
const ext_math = @import("ext/math.zig");
const ext_callouts = @import("ext/callouts.zig");
const ext_latex = @import("ext/raw_latex.zig");
const ext_fn = @import("ext/footnotes.zig");
const ext_anchors = @import("ext/anchors.zig");

pub const none: u32 = std.math.maxInt(u32);

pub const BlockKind = enum(u8) {
    document,
    block_quote,
    callout,
    callout_title,
    list,
    list_item,
    thematic_break,
    atx_heading,
    setext_heading,
    indented_code,
    fenced_code,
    html_block,
    paragraph,
    table,
    math_block,
    raw_latex,
    footnote_def,
    anchor,
};

/// A single line slice belonging to a leaf block, preserving exact source offsets plus
/// any virtual leading spaces produced by partially consuming a tab (CommonMark §2.2).
pub const LineSlice = struct {
    start: u32,
    end: u32,
    prefix_spaces: u8 = 0,
    has_nl: bool = false,
};

pub const LinkRef = struct {
    href: []const u8,
    title: []const u8,
};

pub const BlockNode = struct {
    kind: BlockKind,
    open: bool = true,
    last_line_blank: bool = false,
    parent: u32 = none,
    first_child: u32 = none,
    last_child: u32 = none,
    // Intrusive previous-sibling link so unlinkLastChild runs in O(1) instead of O(n).
    prev_sibling: u32 = none,
    next_sibling: u32 = none,
    source: ev.SourceSpan = .{},
    start_line: u32 = 0,
    end_line: u32 = 0,

    // Leaf line range in `Tree.lines` (contiguous while leaf is open; may be adjusted on link-ref strip).
    line_first: u32 = 0,
    line_len: u32 = 0,

    // Kind-specific metadata (kept compact to keep BlockNode cache-friendly).
    // List / list_item:
    list_kind: ev.ListKind = .bullet,
    list_marker: u8 = '-',
    list_tight: bool = true,
    list_start: u32 = 1,
    list_req_indent: u16 = 0,
    is_task: bool = false,
    task_checked: bool = false,
    task_mark_offset: u32 = 0,

    // Heading:
    heading_level: u8 = 0,

    // Fenced code:
    fence_char: u8 = 0,
    fence_len: u16 = 0,
    fence_indent: u8 = 0,
    info_start: u32 = 0,
    info_end: u32 = 0,

    // HTML block (1..7):
    html_type: u8 = 0,

    // GFM Table (u32 avoids u16 overflow on wide tables >= 65536 columns):
    table_align_first: u32 = 0,
    table_cols: u32 = 0,

    // Opt-in extensions (`src/ext/`):
    callout_kind_name: []const u8 = "",
    callout_attrs: []const u8 = "",
    callout_foldable: u8 = 0,
    raw_latex_kind: ev.RawLatexKind = .other,
    raw_latex_env: []const u8 = "",
    // u32 avoids u16 overflow on deeply nested `\begin{env}` blocks.
    raw_latex_depth: u32 = 0,
    footnote_label: []const u8 = "",
    footnote_saw_blank: bool = false,
    anchor_id: []const u8 = "",
    anchor_blank_before: bool = true,
    anchor_prev_kind: BlockKind = .document,
    anchor_attach_prev: bool = false,
};

pub const BlockTree = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    nodes: std.ArrayList(BlockNode) = .empty,
    lines: std.ArrayList(LineSlice) = .empty,
    link_refs: std.StringHashMapUnmanaged(LinkRef) = .empty,
    table_alignments: std.ArrayList(ev.Align) = .empty,
    front_matter: ?ext_fm.Result = null,
    footnote_defs: std.StringHashMapUnmanaged(u32) = .empty,

    pub fn init(gpa: std.mem.Allocator) BlockTree {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(self: *BlockTree) void {
        self.nodes.deinit(self.gpa);
        self.lines.deinit(self.gpa);
        self.link_refs.deinit(self.gpa);
        self.table_alignments.deinit(self.gpa);
        self.footnote_defs.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn nodeLines(self: *const BlockTree, idx: u32) []const LineSlice {
        const n = self.nodes.items[idx];
        return self.lines.items[n.line_first .. n.line_first + n.line_len];
    }

    pub fn nodeTableAlignments(self: *const BlockTree, idx: u32) []const ev.Align {
        const n = self.nodes.items[idx];
        return self.table_alignments.items[n.table_align_first .. n.table_align_first + n.table_cols];
    }
};

const LineCursor = struct {
    line: []const u8,
    line_start: u32,
    line_end: u32,
    has_nl: bool,
    pos: usize = 0,
    col: usize = 0,
    partially_consumed_tab: bool = false,
    tab_spaces_left: u8 = 0,

    // Computed by findNextNonspace():
    first_nonspace: usize = 0,
    first_nonspace_col: usize = 0,
    indent: usize = 0,
    blank: bool = true,

    fn findNextNonspace(self: *LineCursor) void {
        var p = self.pos;
        var c = self.col;
        if (self.partially_consumed_tab) {
            c += self.tab_spaces_left;
        }
        while (p < self.line.len) {
            const ch = self.line[p];
            if (ch == ' ') {
                p += 1;
                c += 1;
            } else if (ch == '\t') {
                p += 1;
                c += 4 - (c % 4);
            } else {
                break;
            }
        }
        self.first_nonspace = p;
        self.first_nonspace_col = c;
        self.indent = c - self.col;
        self.blank = (p == self.line.len);
    }

    fn advanceNextNonspace(self: *LineCursor) void {
        self.pos = self.first_nonspace;
        self.col = self.first_nonspace_col;
        self.partially_consumed_tab = false;
        self.tab_spaces_left = 0;
    }

    /// Advances by `count` virtual columns, splitting tabs when `count` lands mid-tab.
    fn advanceColumns(self: *LineCursor, count: usize) void {
        var rem = count;
        if (self.partially_consumed_tab) {
            if (rem < self.tab_spaces_left) {
                self.tab_spaces_left -= @intCast(rem);
                self.col += rem;
                return;
            }
            rem -= self.tab_spaces_left;
            self.col += self.tab_spaces_left;
            self.tab_spaces_left = 0;
            self.partially_consumed_tab = false;
        }
        while (rem > 0 and self.pos < self.line.len) {
            const ch = self.line[self.pos];
            if (ch == '\t') {
                const tab_w = 4 - (self.col % 4);
                self.pos += 1;
                if (rem < tab_w) {
                    self.col += rem;
                    self.partially_consumed_tab = true;
                    self.tab_spaces_left = @intCast(tab_w - rem);
                    return;
                }
                self.col += tab_w;
                rem -= tab_w;
            } else {
                self.pos += 1;
                self.col += 1;
                rem -= 1;
            }
        }
    }

    /// Advances past `bytes` non-tab ASCII characters (e.g. `>`, `-`, `1.`).
    fn advanceBytes(self: *LineCursor, bytes: usize) void {
        self.partially_consumed_tab = false;
        self.tab_spaces_left = 0;
        self.pos += bytes;
        self.col += bytes;
    }

    /// Consumes at most 1 column of space or tab immediately after `>`.
    fn consumeOptionalSpaceOrTabCol(self: *LineCursor) void {
        if (self.partially_consumed_tab) {
            self.advanceColumns(1);
        } else if (self.pos < self.line.len and (self.line[self.pos] == ' ' or self.line[self.pos] == '\t')) {
            self.advanceColumns(1);
        }
    }
};

pub fn parseBlocks(gpa: std.mem.Allocator, src: []const u8, options: ev.Options) !BlockTree {
    var p = Parser{
        .gpa = gpa,
        .src = src,
        .options = options,
        .tree = BlockTree.init(gpa),
    };
    errdefer p.tree.deinit();
    defer p.scratch.deinit(gpa);
    defer p.label_buf.deinit(gpa);
    defer p.unesc_buf.deinit(gpa);
    defer p.tmp_aligns.deinit(gpa);
    defer p.unclosed_latex_starts.deinit(gpa);

    // Pre-reserve flat arrays proportional to input size to avoid repeated reallocations.
    try p.tree.nodes.ensureTotalCapacity(gpa, @max(64, src.len / 48));
    try p.tree.lines.ensureTotalCapacity(gpa, @max(64, src.len / 24));

    // Node 0: document root
    p.tree.nodes.appendAssumeCapacity(.{
        .kind = .document,
        .source = .{ .start = 0, .end = @intCast(src.len) },
    });
    p.tip = 0;

    var pos: usize = 0;
    var line_num: u32 = 1;
    if (options.extensions.front_matter) {
        if (ext_fm.scan(src, options.diagnostics)) |fm| {
            p.tree.front_matter = fm;
            // Count LF, CRLF, and lone CR line breaks in front matter so body line numbers stay aligned.
            var fi: usize = 0;
            while (fi < fm.body_start) {
                if (src[fi] == '\n') {
                    line_num += 1;
                    fi += 1;
                } else if (src[fi] == '\r') {
                    line_num += 1;
                    fi += if (fi + 1 < fm.body_start and src[fi + 1] == '\n') 2 else 1;
                } else {
                    fi += 1;
                }
            }
            pos = fm.body_start;
        }
    }
    while (pos < src.len) : (line_num += 1) {
        const line_start = pos;
        var i = std.mem.indexOfAnyPos(u8, src, pos, "\n\r") orelse src.len;
        const line_content_end = i;
        var has_nl = false;
        if (i < src.len) {
            has_nl = true;
            if (src[i] == '\r' and i + 1 < src.len and src[i + 1] == '\n') {
                i += 2;
            } else {
                i += 1;
            }
        }
        pos = i;

        var cur = LineCursor{
            .line = src[line_start..line_content_end],
            .line_start = @intCast(line_start),
            .line_end = @intCast(pos),
            .has_nl = has_nl,
        };
        try p.processLine(&cur, line_num);
    }

    // Close all remaining open blocks up to root.
    while (p.tip != 0) {
        try p.finalize(p.tip, @intCast(src.len), line_num);
        p.tip = p.tree.nodes.items[p.tip].parent;
    }
    p.tree.nodes.items[0].open = false;

    // Determine tight vs loose for all list nodes.
    p.computeListTightness();
    if (options.extensions.task_lists) p.detectTaskListItems();
    if (options.extensions.callouts) try p.detectCallouts();
    if (options.extensions.anchor_attributes) p.resolveBlockAnchors();

    return p.tree;
}

const Parser = struct {
    gpa: std.mem.Allocator,
    src: []const u8,
    options: ev.Options,
    tree: BlockTree,
    tip: u32 = 0,
    depth: u32 = 0,
    scratch: std.ArrayList(u8) = .empty,
    label_buf: std.ArrayList(u8) = .empty,
    unesc_buf: std.ArrayList(u8) = .empty,
    tmp_aligns: std.ArrayList(ev.Align) = .empty,
    // Lazily precomputed set of unclosed `\begin{env}` line starts (built once on first failure to keep parsing O(n)).
    latex_unclosed_built: bool = false,
    unclosed_latex_starts: std.AutoHashMapUnmanaged(u32, void) = .empty,

    fn node(self: *Parser, idx: u32) *BlockNode {
        return &self.tree.nodes.items[idx];
    }

    fn canContain(parent: BlockKind, child: BlockKind) bool {
        return switch (parent) {
            .document, .block_quote, .callout, .list_item, .footnote_def => child != .list_item,
            .list => child == .list_item,
            else => false,
        };
    }

    fn appendChild(self: *Parser, parent_idx: u32, child: BlockNode, end_off: u32, line_num: u32) !u32 {
        var target = parent_idx;
        while (!canContain(self.node(target).kind, child.kind) and target != 0) {
            try self.finalize(target, end_off, line_num);
            target = self.node(target).parent;
            self.tip = target;
        }
        const idx: u32 = @intCast(self.tree.nodes.items.len);
        var c = child;
        c.parent = target;
        const prev_last = self.node(target).last_child;
        c.prev_sibling = prev_last;
        try self.tree.nodes.append(self.gpa, c);
        const p = self.node(target);
        if (p.first_child == none) {
            p.first_child = idx;
            p.last_child = idx;
        } else {
            self.node(prev_last).next_sibling = idx;
            p.last_child = idx;
        }
        self.tip = idx;
        self.depth += 1;
        return idx;
    }

    fn unlinkLastChild(self: *Parser, parent_idx: u32, child_idx: u32) void {
        // Use O(1) prev_sibling link rather than walking from first_child (prevents O(n^2) on many link-ref paragraphs).
        const p = self.node(parent_idx);
        const prev = self.node(child_idx).prev_sibling;
        if (prev == none) {
            if (p.first_child == child_idx) {
                p.first_child = none;
                p.last_child = none;
            }
        } else {
            self.node(prev).next_sibling = none;
            p.last_child = prev;
        }
    }

    /// O(n) wrapper around `ext_latex.hasMatchingEnvEnd`: on the first unclosed environment in a
    /// document, precomputes all remaining unclosed `\begin{env}` line offsets in one linear pass.
    fn hasMatchingLatexEnv(self: *Parser, line_start: u32, env_name: []const u8) !bool {
        if (self.latex_unclosed_built) {
            return !self.unclosed_latex_starts.contains(line_start);
        }
        if (ext_latex.hasMatchingEnvEnd(self.src, line_start, env_name)) return true;
        try self.buildUnclosedLatexStarts(line_start);
        self.latex_unclosed_built = true;
        return false;
    }

    fn buildUnclosedLatexStarts(self: *Parser, start_pos: usize) !void {
        var stacks: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty;
        defer {
            var it = stacks.valueIterator();
            while (it.next()) |list| list.deinit(self.gpa);
            stacks.deinit(self.gpa);
        }

        var pos = start_pos;
        while (pos < self.src.len) {
            const lstart: u32 = @intCast(pos);
            const nl = std.mem.indexOfAnyPos(u8, self.src, pos, "\n\r") orelse self.src.len;
            const line = self.src[pos..nl];

            if (std.mem.indexOfScalar(u8, line, '\\') != null) {
                // Match `hasMatchingEnvEnd` line semantics: apply all `\begin{env}` on a line before `\end{env}`.
                var bi: usize = 0;
                while (std.mem.indexOfPos(u8, line, bi, "\\begin{")) |found| {
                    if (ext_latex.matchEnvStart(line[found..])) |name| {
                        const gop = try stacks.getOrPut(self.gpa, name);
                        if (!gop.found_existing) gop.value_ptr.* = .empty;
                        try gop.value_ptr.append(self.gpa, lstart);
                        bi = found + 7 + name.len + 1;
                    } else {
                        bi = found + 7;
                    }
                }
                var ei: usize = 0;
                while (std.mem.indexOfPos(u8, line, ei, "\\end{")) |found| {
                    const close = std.mem.indexOfScalarPos(u8, line, found + 5, '}') orelse break;
                    const name = line[found + 5 .. close];
                    if (stacks.getPtr(name)) |list| {
                        if (list.items.len > 0) list.items.len -= 1;
                    }
                    ei = close + 1;
                }
            }

            if (nl >= self.src.len) break;
            pos = if (self.src[nl] == '\r' and nl + 1 < self.src.len and self.src[nl + 1] == '\n') nl + 2 else nl + 1;
        }

        var it = stacks.valueIterator();
        while (it.next()) |list| {
            for (list.items) |off| {
                try self.unclosed_latex_starts.put(self.gpa, off, {});
            }
        }
    }

    fn addLineToLeaf(self: *Parser, leaf_idx: u32, slice: LineSlice) !void {
        const n = self.node(leaf_idx);
        const idx: u32 = @intCast(self.tree.lines.items.len);
        if (n.line_len == 0) n.line_first = idx;
        try self.tree.lines.append(self.gpa, slice);
        n.line_len += 1;
        n.source.end = slice.end;
    }

    fn closeUnmatchedBlocks(self: *Parser, last_matched: u32, end_off: u32, line_num: u32) !void {
        while (self.tip != last_matched and self.tip != 0) {
            const cur = self.tip;
            const parent = self.node(cur).parent;
            try self.finalize(cur, end_off, line_num);
            self.tip = parent;
        }
    }

    fn finalize(self: *Parser, idx: u32, end_off: u32, line_num: u32) !void {
        const n = self.node(idx);
        if (!n.open) return;
        n.open = false;
        n.end_line = line_num;
        if (n.source.end < end_off and n.kind != .paragraph and n.kind != .indented_code and n.kind != .anchor) {
            n.source.end = end_off;
        }
        if (self.depth > 0) self.depth -= 1;

        switch (n.kind) {
            .paragraph => {
                // Strip leading link reference definitions (§4.7).
                const had_content = try self.stripLinkRefDefs(idx);
                if (!had_content) {
                    const parent = self.node(idx).parent;
                    self.unlinkLastChild(parent, idx);
                }
            },
            .indented_code => {
                // Strip trailing blank lines from indented code blocks (§4.4).
                var len = n.line_len;
                while (len > 0) {
                    const ls = self.tree.lines.items[n.line_first + len - 1];
                    if (ls.prefix_spaces == 0 and isBlankSlice(self.src[ls.start..ls.end])) {
                        len -= 1;
                    } else break;
                }
                self.node(idx).line_len = len;
            },
            else => {},
        }
    }

    fn processLine(self: *Parser, cur: *LineCursor, line_num: u32) !void {
        // -----------------------------------------------------------------
        // Step 1: Match existing open containers from root downward.
        // -----------------------------------------------------------------
        var container: u32 = 0;
        var all_matched = true;

        while (true) {
            const last_child = self.node(container).last_child;
            if (last_child == none or !self.node(last_child).open) break;
            const child = self.node(last_child);
            cur.findNextNonspace();

            switch (child.kind) {
                .block_quote => {
                    if (cur.indent <= 3 and !cur.blank and cur.line[cur.first_nonspace] == '>') {
                        cur.advanceNextNonspace();
                        cur.advanceBytes(1);
                        cur.consumeOptionalSpaceOrTabCol();
                    } else {
                        all_matched = false;
                        break;
                    }
                },
                .list_item => {
                    if (cur.blank) {
                        if (child.first_child == none) {
                            // Blank line after empty list item closes it (CommonMark §5.2).
                            all_matched = false;
                            break;
                        }
                        cur.advanceNextNonspace();
                    } else if (cur.indent >= child.list_req_indent) {
                        cur.advanceColumns(child.list_req_indent);
                    } else {
                        all_matched = false;
                        break;
                    }
                },
                .footnote_def => {
                    if (cur.blank) {
                        child.footnote_saw_blank = true;
                        cur.advanceNextNonspace();
                    } else if (cur.indent >= 4) {
                        child.footnote_saw_blank = false;
                        cur.advanceColumns(4);
                    } else {
                        all_matched = false;
                        break;
                    }
                },
                .math_block => {
                    const rest = cur.line[cur.pos..];
                    if (ext_math.isClosingDisplayLine(rest)) {
                        const t = std.mem.trimEnd(u8, rest, " \t");
                        const before = std.mem.trimEnd(u8, t[0 .. t.len - 2], " \t");
                        if (before.len > 0) {
                            const base = cur.line_start + @as(u32, @intCast(cur.pos));
                            try self.addLineToLeaf(last_child, .{
                                .start = base,
                                .end = base + @as(u32, @intCast(before.len)),
                                .has_nl = true,
                            });
                        }
                        try self.finalize(last_child, cur.line_end, line_num);
                        self.tip = self.node(last_child).parent;
                        return;
                    }
                },
                .raw_latex => {},
                .indented_code => {
                    if (cur.indent >= 4) {
                        cur.advanceColumns(4);
                    } else if (cur.blank) {
                        cur.advanceNextNonspace();
                    } else {
                        all_matched = false;
                        break;
                    }
                },
                .fenced_code => {
                    if (!cur.blank and cur.indent <= 3 and cur.line[cur.first_nonspace] == child.fence_char) {
                        const rest = cur.line[cur.first_nonspace..];
                        var k: usize = 0;
                        while (k < rest.len and rest[k] == child.fence_char) k += 1;
                        if (k >= child.fence_len and isOnlySpacesOrTabs(rest[k..])) {
                            // Closing fence found: finalize fenced code block and consume line.
                            try self.finalize(last_child, cur.line_end, line_num);
                            self.tip = self.node(last_child).parent;
                            return;
                        }
                    }
                    // Strip up to opening fence indentation.
                    const strip = @min(cur.indent, child.fence_indent);
                    if (strip > 0) cur.advanceColumns(strip);
                },
                .html_block => {
                    if ((child.html_type == 6 or child.html_type == 7) and cur.blank) {
                        all_matched = false;
                        break;
                    }
                },
                .paragraph => {
                    if (cur.blank) {
                        all_matched = false;
                        break;
                    }
                },
                .table => {
                    if (cur.blank) {
                        all_matched = false;
                        break;
                    }
                    if (cur.indent <= 3) {
                        const rest = cur.line[cur.first_nonspace..];
                        const ch = rest[0];
                        // Allow opt-in block extensions (footnote defs, display math, raw LaTeX) to interrupt tables too.
                        const ext_interrupts =
                            (self.options.extensions.anchor_attributes and ch == '{' and ext_anchors.matchStandaloneLine(rest) != null) or
                            (self.options.extensions.footnotes and ch == '[' and child.parent == 0 and ext_fn.matchDefStart(rest) != null) or
                            (self.options.extensions.math and ch == '$' and ext_math.isOpeningDisplayLine(rest) and hasClosingDisplayMath(self.src, cur.line_end)) or
                            (self.options.extensions.raw_latex and ch == '\\' and (ext_latex.isPageCommandLine(rest) or
                            (if (ext_latex.matchEnvStart(rest)) |env_name| try self.hasMatchingLatexEnv(cur.line_start, env_name) else false)));
                        if (ch == '>' or
                            (ch == '#' and matchAtxHeading(rest) != null) or
                            ((ch == '`' or ch == '~') and matchOpeningFence(rest) != null) or
                            (ch == '<' and matchHtmlBlockStart(rest, false) != null) or
                            ((ch == '*' or ch == '-' or ch == '_') and matchThematicBreak(rest)) or
                            matchListMarker(cur, true) != null or
                            ext_interrupts)
                        {
                            all_matched = false;
                            break;
                        }
                    }
                },
                .list => {},
                else => break,
            }
            container = last_child;
        }

        var last_matched_container = container;
        var current_tip = self.tip;
        var unmatched_closed = false;

        // -----------------------------------------------------------------
        // Step 2: Check for new block starts inside `container`.
        // -----------------------------------------------------------------
        while (self.node(container).kind != .indented_code and
            self.node(container).kind != .fenced_code and
            self.node(container).kind != .html_block and
            self.node(container).kind != .table and
            self.node(container).kind != .math_block and
            self.node(container).kind != .raw_latex)
        {
            cur.findNextNonspace();
            const indented = cur.indent >= 4;

            if (!indented and !cur.blank) {
                const rest = cur.line[cur.first_nonspace..];
                const ch = rest[0];

                // 0. Opt-in: Footnote definition `[^label]: ...`
                const at_doc_top = container == 0 or
                    (self.node(container).kind == .paragraph and self.node(container).parent == 0);
                if (self.options.extensions.footnotes and ch == '[' and at_doc_top) {
                    if (ext_fn.matchDefStart(rest)) |def| {
                        if (!unmatched_closed) {
                            try self.closeUnmatchedBlocks(last_matched_container, cur.line_start, line_num);
                            unmatched_closed = true;
                        }
                        cur.advanceNextNonspace();
                        cur.advanceBytes(def.marker_len);
                        cur.findNextNonspace();
                        cur.advanceNextNonspace();
                        const fn_idx = try self.appendChild(container, .{
                            .kind = .footnote_def,
                            .footnote_label = def.label,
                            .source = .{ .start = cur.line_start, .end = cur.line_end },
                            .start_line = line_num,
                        }, cur.line_start, line_num);
                        const gop = try self.tree.footnote_defs.getOrPut(self.gpa, def.label);
                        if (!gop.found_existing) gop.value_ptr.* = fn_idx;
                        container = fn_idx;
                        continue;
                    }
                }

                // 0b. Opt-in: Pandoc multi-line display math `$$ ... $$`
                if (self.options.extensions.math and ch == '$' and ext_math.isOpeningDisplayLine(rest)) {
                    if (hasClosingDisplayMath(self.src, cur.line_end)) {
                        if (!unmatched_closed) {
                            try self.closeUnmatchedBlocks(last_matched_container, cur.line_start, line_num);
                            unmatched_closed = true;
                        }
                        const base = cur.line_start + @as(u32, @intCast(cur.first_nonspace));
                        const mb = try self.appendChild(container, .{
                            .kind = .math_block,
                            .source = .{ .start = base, .end = cur.line_end },
                            .start_line = line_num,
                        }, cur.line_start, line_num);
                        const after = std.mem.trim(u8, rest[2..], " \t");
                        if (after.len > 0) {
                            const off = @intFromPtr(after.ptr) - @intFromPtr(self.src.ptr);
                            try self.addLineToLeaf(mb, .{
                                .start = @intCast(off),
                                .end = @intCast(off + after.len),
                                .has_nl = true,
                            });
                        }
                        self.updateBlankTracking(mb, last_matched_container, false, line_num);
                        return;
                    }
                }

                // 0c. Opt-in: Pandoc raw LaTeX (`\begin{env}...\end{env}` or `\newpage`)
                if (self.options.extensions.raw_latex and ch == '\\') {
                    if (ext_latex.matchEnvStart(rest)) |env_name| {
                        if (try self.hasMatchingLatexEnv(cur.line_start, env_name)) {
                            if (!unmatched_closed) {
                                try self.closeUnmatchedBlocks(last_matched_container, cur.line_start, line_num);
                                unmatched_closed = true;
                            }
                            container = try self.appendChild(container, .{
                                .kind = .raw_latex,
                                .raw_latex_kind = ext_latex.classifyEnv(env_name),
                                .raw_latex_env = env_name,
                                .raw_latex_depth = 0,
                                .source = .{ .start = cur.line_start + @as(u32, @intCast(cur.pos)), .end = cur.line_end },
                                .start_line = line_num,
                            }, cur.line_start, line_num);
                            break;
                        } else if (self.options.diagnostics) |d| {
                            d.add(self.src, .unclosed, .{ .start = cur.line_start, .end = cur.line_end }, "Unclosed LaTeX environment '\\begin{{{s}}}'", .{env_name});
                        }
                    } else if (ext_latex.isPageCommandLine(rest)) {
                        if (!unmatched_closed) {
                            try self.closeUnmatchedBlocks(last_matched_container, cur.line_start, line_num);
                            unmatched_closed = true;
                        }
                        const rl = try self.appendChild(container, .{
                            .kind = .raw_latex,
                            .raw_latex_kind = .page_break,
                            .source = .{ .start = cur.line_start + @as(u32, @intCast(cur.first_nonspace)), .end = cur.line_end },
                            .start_line = line_num,
                        }, cur.line_start, line_num);
                        try self.addLineToLeaf(rl, .{
                            .start = cur.line_start + @as(u32, @intCast(cur.first_nonspace)),
                            .end = cur.line_start + @as(u32, @intCast(cur.line.len)),
                            .has_nl = cur.has_nl,
                        });
                        try self.finalize(rl, cur.line_end, line_num);
                        self.tip = self.node(rl).parent;
                        self.updateBlankTracking(rl, last_matched_container, false, line_num);
                        return;
                    }
                }

                // 1. Block quote
                if (ch == '>' and self.depth < self.options.max_depth) {
                    if (!unmatched_closed) {
                        try self.closeUnmatchedBlocks(last_matched_container, cur.line_start, line_num);
                        unmatched_closed = true;
                    }
                    cur.advanceNextNonspace();
                    cur.advanceBytes(1);
                    cur.consumeOptionalSpaceOrTabCol();
                    container = try self.appendChild(container, .{
                        .kind = .block_quote,
                        .source = .{ .start = cur.line_start, .end = cur.line_end },
                        .start_line = line_num,
                    }, cur.line_start, line_num);
                    continue;
                }

                // 2. ATX heading
                if (ch == '#') {
                    if (matchAtxHeading(rest)) |atx| {
                        if (!unmatched_closed) {
                            try self.closeUnmatchedBlocks(last_matched_container, cur.line_start, line_num);
                            unmatched_closed = true;
                        }
                        const h_idx = try self.appendChild(container, .{
                            .kind = .atx_heading,
                            .heading_level = atx.level,
                            .source = .{ .start = cur.line_start + @as(u32, @intCast(cur.first_nonspace)), .end = cur.line_end },
                            .start_line = line_num,
                        }, cur.line_start, line_num);
                        if (atx.content_end > atx.content_start) {
                            const base = cur.line_start + @as(u32, @intCast(cur.first_nonspace));
                            try self.addLineToLeaf(h_idx, .{
                                .start = base + @as(u32, @intCast(atx.content_start)),
                                .end = base + @as(u32, @intCast(atx.content_end)),
                                .has_nl = false,
                            });
                        }
                        try self.finalize(h_idx, cur.line_end, line_num);
                        self.tip = self.node(h_idx).parent;
                        self.updateBlankTracking(h_idx, last_matched_container, false, line_num);
                        return;
                    }
                }

                // 3. Fenced code block
                if (ch == '`' or ch == '~') {
                    if (matchOpeningFence(rest)) |f| {
                        if (!unmatched_closed) {
                            try self.closeUnmatchedBlocks(last_matched_container, cur.line_start, line_num);
                            unmatched_closed = true;
                        }
                        const base = cur.line_start + @as(u32, @intCast(cur.first_nonspace));
                        const fc = try self.appendChild(container, .{
                            .kind = .fenced_code,
                            .fence_char = f.char,
                            .fence_len = f.len,
                            .fence_indent = @intCast(cur.indent),
                            .info_start = base + @as(u32, @intCast(f.info_start)),
                            .info_end = base + @as(u32, @intCast(f.info_end)),
                            .source = .{ .start = base, .end = cur.line_end },
                            .start_line = line_num,
                        }, cur.line_start, line_num);
                        self.updateBlankTracking(fc, last_matched_container, false, line_num);
                        return;
                    }
                }

                // 4. HTML block (Types 1..7)
                if (ch == '<') {
                    const allow_type7 = self.node(container).kind != .paragraph and
                        !(self.node(self.tip).kind == .paragraph and !all_matched);
                    if (matchHtmlBlockStart(rest, allow_type7)) |htype| {
                        if (!unmatched_closed) {
                            try self.closeUnmatchedBlocks(last_matched_container, cur.line_start, line_num);
                            unmatched_closed = true;
                        }
                        container = try self.appendChild(container, .{
                            .kind = .html_block,
                            .html_type = htype,
                            .source = .{ .start = cur.line_start + @as(u32, @intCast(cur.pos)), .end = cur.line_end },
                            .start_line = line_num,
                        }, cur.line_start, line_num);
                        break;
                    }
                }

                // 4b. Opt-in: Standalone block-level `{#id}` anchor line (cannot interrupt
                // an open paragraph, matching CommonMark Type 7 HTML block rules).
                if (self.options.extensions.anchor_attributes and ch == '{') {
                    const allow_block_anchor = self.node(container).kind != .paragraph and
                        !(self.node(self.tip).kind == .paragraph and !all_matched);
                    if (allow_block_anchor) {
                        if (ext_anchors.matchStandaloneLine(rest)) |anc| {
                            if (!unmatched_closed) {
                                try self.closeUnmatchedBlocks(last_matched_container, cur.line_start, line_num);
                                unmatched_closed = true;
                            }
                            const lc = self.node(container).last_child;
                            const blank_before = (lc == none) or self.node(lc).last_line_blank;
                            const prev_kind: BlockKind = if (lc != none) self.node(lc).kind else .document;
                            const base = cur.line_start + @as(u32, @intCast(cur.first_nonspace));
                            const a_idx = try self.appendChild(container, .{
                                .kind = .anchor,
                                .anchor_id = anc.id,
                                .anchor_blank_before = blank_before,
                                .anchor_prev_kind = prev_kind,
                                .source = .{ .start = base, .end = base + @as(u32, @intCast(anc.consumed)) },
                                .start_line = line_num,
                            }, cur.line_start, line_num);
                            try self.finalize(a_idx, cur.line_end, line_num);
                            self.tip = self.node(a_idx).parent;
                            self.updateBlankTracking(a_idx, last_matched_container, false, line_num);
                            return;
                        }
                    }
                }

                // 5. Setext heading underline (only if matched paragraph directly, not lazy)
                if (self.node(container).kind == .paragraph and (ch == '=' or ch == '-')) {
                    if (matchSetextUnderline(rest)) |level| {
                        // First strip leading link reference definitions (§4.7 / §4.3).
                        const has_text = try self.stripLinkRefDefs(container);
                        if (has_text) {
                            if (!unmatched_closed) {
                                try self.closeUnmatchedBlocks(last_matched_container, cur.line_start, line_num);
                                unmatched_closed = true;
                            }
                            self.node(container).kind = .setext_heading;
                            self.node(container).heading_level = level;
                            self.node(container).source.end = cur.line_end;
                            try self.finalize(container, cur.line_end, line_num);
                            self.tip = self.node(container).parent;
                            self.updateBlankTracking(container, last_matched_container, false, line_num);
                            return;
                        } else {
                            // Paragraph contained only link ref defs — discard it and re-evaluate this line!
                            const parent = self.node(container).parent;
                            self.node(container).open = false;
                            if (self.depth > 0) self.depth -= 1;
                            self.unlinkLastChild(parent, container);
                            container = parent;
                            last_matched_container = parent;
                            self.tip = parent;
                            current_tip = parent;
                            continue;
                        }
                    }
                }

                // 5b. GFM Table delimiter row (immediately following a paragraph header line)
                if (self.options.extensions.tables and self.node(container).kind == .paragraph and
                    (ch == '|' or ch == '-' or ch == ':'))
                {
                    if (try parseTableDelimiterRow(self.gpa, rest, &self.tmp_aligns)) |delim_info| {
                        const para = self.node(container);
                        if (para.line_len > 0) {
                            const hdr_ls = self.tree.lines.items[para.line_first + para.line_len - 1];
                            const hdr_text = self.src[hdr_ls.start..hdr_ls.end];
                            const hdr_info = countTableCells(hdr_text);
                            if (hdr_info.count == delim_info.cols and (delim_info.has_pipe or hdr_info.has_pipe)) {
                                if (!unmatched_closed) {
                                    try self.closeUnmatchedBlocks(last_matched_container, cur.line_start, line_num);
                                    unmatched_closed = true;
                                }
                                const align_first: u32 = @intCast(self.tree.table_alignments.items.len);
                                try self.tree.table_alignments.appendSlice(self.gpa, self.tmp_aligns.items);

                                if (self.node(container).line_len == 1) {
                                    // Convert the entire 1-line paragraph into the table.
                                    self.node(container).kind = .table;
                                    self.node(container).table_align_first = align_first;
                                    self.node(container).table_cols = @intCast(delim_info.cols);
                                    self.node(container).source.end = cur.line_end;
                                    self.updateBlankTracking(container, last_matched_container, false, line_num);
                                    return;
                                } else {
                                    // Split last line off the paragraph as the table header!
                                    self.node(container).line_len -= 1;
                                    const parent = self.node(container).parent;
                                    try self.finalize(container, hdr_ls.start, line_num);
                                    self.tip = parent;
                                    const tbl = try self.appendChild(parent, .{
                                        .kind = .table,
                                        .table_align_first = align_first,
                                        .table_cols = @intCast(delim_info.cols),
                                        .source = .{ .start = hdr_ls.start, .end = cur.line_end },
                                        .start_line = line_num,
                                    }, hdr_ls.start, line_num);
                                    try self.addLineToLeaf(tbl, hdr_ls);
                                    self.updateBlankTracking(tbl, last_matched_container, false, line_num);
                                    return;
                                }
                            }
                        }
                    }
                }

                // 6. Thematic break
                if ((ch == '*' or ch == '-' or ch == '_') and matchThematicBreak(rest)) {
                    if (!unmatched_closed) {
                        try self.closeUnmatchedBlocks(last_matched_container, cur.line_start, line_num);
                        unmatched_closed = true;
                    }
                    const tb = try self.appendChild(container, .{
                        .kind = .thematic_break,
                        .source = .{ .start = cur.line_start + @as(u32, @intCast(cur.first_nonspace)), .end = cur.line_end },
                        .start_line = line_num,
                    }, cur.line_start, line_num);
                    try self.finalize(tb, cur.line_end, line_num);
                    self.tip = self.node(tb).parent;
                    self.updateBlankTracking(tb, last_matched_container, false, line_num);
                    return;
                }

                // 7. List item
                if (self.depth + 2 <= self.options.max_depth) {
                    const interrupting_para = self.node(container).kind == .paragraph;
                    if (matchListMarker(cur, interrupting_para)) |lm| {
                        if (!unmatched_closed) {
                            try self.closeUnmatchedBlocks(last_matched_container, cur.line_start, line_num);
                            unmatched_closed = true;
                        }
                        // Advance cursor past leading indent, marker, and padding spaces.
                        cur.advanceNextNonspace();
                        cur.advanceBytes(lm.marker_len);
                        cur.advanceColumns(lm.spaces_after_marker);

                        // Reuse open matching list or start a new one.
                        if (self.node(container).kind != .list or !listsMatch(self.node(container), lm)) {
                            container = try self.appendChild(container, .{
                                .kind = .list,
                                .list_kind = lm.kind,
                                .list_marker = lm.marker,
                                .list_start = lm.start,
                                .list_tight = true,
                                .source = .{ .start = cur.line_start, .end = cur.line_end },
                                .start_line = line_num,
                            }, cur.line_start, line_num);
                        }

                        container = try self.appendChild(container, .{
                            .kind = .list_item,
                            .list_kind = lm.kind,
                            .list_marker = lm.marker,
                            .list_req_indent = @intCast(lm.req_indent),
                            .source = .{ .start = cur.line_start, .end = cur.line_end },
                            .start_line = line_num,
                        }, cur.line_start, line_num);
                        continue;
                    }
                }

                break;
            } else if (indented and self.node(self.tip).kind != .paragraph and !cur.blank) {
                // Indented code block
                cur.advanceColumns(4);
                if (!unmatched_closed) {
                    try self.closeUnmatchedBlocks(last_matched_container, cur.line_start, line_num);
                    unmatched_closed = true;
                }
                container = try self.appendChild(container, .{
                    .kind = .indented_code,
                    .source = .{ .start = cur.line_start + @as(u32, @intCast(cur.pos)), .end = cur.line_end },
                    .start_line = line_num,
                }, cur.line_start, line_num);
                break;
            } else {
                break;
            }
        }

        // -----------------------------------------------------------------
        // Step 3: Add remaining text on line to leaf block (or lazy continuation).
        // -----------------------------------------------------------------
        cur.findNextNonspace();

        if (!unmatched_closed and !all_matched and !cur.blank and self.node(current_tip).kind == .paragraph) {
            // Lazy paragraph continuation!
            cur.advanceNextNonspace();
            try self.addLineToLeaf(current_tip, .{
                .start = cur.line_start + @as(u32, @intCast(cur.pos)),
                .end = cur.line_start + @as(u32, @intCast(cur.line.len)),
                .has_nl = cur.has_nl,
            });
            self.updateBlankTracking(current_tip, last_matched_container, false, line_num);
            return;
        }

        if (!unmatched_closed) {
            try self.closeUnmatchedBlocks(last_matched_container, cur.line_start, line_num);
        }

        // Handle blank line marking on last_matched_container's last child
        if (cur.blank and self.node(container).last_child != none) {
            self.node(self.node(container).last_child).last_line_blank = true;
        }

        switch (self.node(container).kind) {
            .indented_code, .fenced_code, .math_block => {
                try self.addLineToLeaf(container, .{
                    .start = cur.line_start + @as(u32, @intCast(cur.pos)),
                    .end = cur.line_start + @as(u32, @intCast(cur.line.len)),
                    .prefix_spaces = if (cur.partially_consumed_tab) cur.tab_spaces_left else 0,
                    .has_nl = cur.has_nl,
                });
                self.updateBlankTracking(container, last_matched_container, cur.blank, line_num);
            },
            .raw_latex => {
                const rest = cur.line[cur.pos..];
                try self.addLineToLeaf(container, .{
                    .start = cur.line_start + @as(u32, @intCast(cur.pos)),
                    .end = cur.line_start + @as(u32, @intCast(cur.line.len)),
                    .prefix_spaces = if (cur.partially_consumed_tab) cur.tab_spaces_left else 0,
                    .has_nl = cur.has_nl,
                });
                const delta = ext_latex.envLineDelta(rest, self.node(container).raw_latex_env);
                // Saturating u32 arithmetic avoids integer overflow on deeply nested environments.
                const new_depth = self.node(container).raw_latex_depth +| @as(u32, @intCast(delta.begins));
                if (delta.ends >= new_depth) {
                    self.node(container).raw_latex_depth = 0;
                    try self.finalize(container, cur.line_end, line_num);
                    self.tip = self.node(container).parent;
                } else {
                    self.node(container).raw_latex_depth = new_depth -| @as(u32, @intCast(delta.ends));
                }
                self.updateBlankTracking(container, last_matched_container, false, line_num);
            },
            .html_block => {
                const rest = cur.line[cur.pos..];
                try self.addLineToLeaf(container, .{
                    .start = cur.line_start + @as(u32, @intCast(cur.pos)),
                    .end = cur.line_start + @as(u32, @intCast(cur.line.len)),
                    .prefix_spaces = if (cur.partially_consumed_tab) cur.tab_spaces_left else 0,
                    .has_nl = cur.has_nl,
                });
                const htype = self.node(container).html_type;
                if (htype <= 5 and matchHtmlBlockEnd(htype, rest)) {
                    try self.finalize(container, cur.line_end, line_num);
                    self.tip = self.node(container).parent;
                }
                self.updateBlankTracking(container, last_matched_container, false, line_num);
            },
            .paragraph, .table => {
                if (!cur.blank) {
                    cur.advanceNextNonspace();
                    try self.addLineToLeaf(container, .{
                        .start = cur.line_start + @as(u32, @intCast(cur.pos)),
                        .end = cur.line_start + @as(u32, @intCast(cur.line.len)),
                        .has_nl = cur.has_nl,
                    });
                }
                self.updateBlankTracking(container, last_matched_container, cur.blank, line_num);
            },
            else => {
                if (!cur.blank) {
                    cur.advanceNextNonspace();
                    const p_idx = try self.appendChild(container, .{
                        .kind = .paragraph,
                        .source = .{ .start = cur.line_start + @as(u32, @intCast(cur.pos)), .end = cur.line_end },
                        .start_line = line_num,
                    }, cur.line_start, line_num);
                    try self.addLineToLeaf(p_idx, .{
                        .start = cur.line_start + @as(u32, @intCast(cur.pos)),
                        .end = cur.line_start + @as(u32, @intCast(cur.line.len)),
                        .has_nl = cur.has_nl,
                    });
                    self.updateBlankTracking(p_idx, last_matched_container, false, line_num);
                } else {
                    self.updateBlankTracking(container, last_matched_container, true, line_num);
                }
            },
        }
    }

    fn updateBlankTracking(self: *Parser, leaf_or_container: u32, last_matched: u32, is_blank_line: bool, line_num: u32) void {
        if (is_blank_line and self.node(last_matched).last_child != none) {
            const lc = self.node(last_matched).last_child;
            if (lc != leaf_or_container) {
                self.node(lc).last_line_blank = true;
            }
        }
        const n = self.node(leaf_or_container);
        const last_blank = is_blank_line and
            n.kind != .block_quote and
            n.kind != .fenced_code and
            n.kind != .thematic_break and
            !(n.kind == .list_item and n.first_child == none and n.start_line == line_num);

        var cur: u32 = leaf_or_container;
        while (cur != none) {
            self.node(cur).last_line_blank = last_blank;
            cur = self.node(cur).parent;
        }
    }

    /// Strips zero or more CommonMark §4.7 link reference definitions from the beginning of
    /// paragraph `para_idx`. Returns true if any non-empty paragraph content remains.
    fn stripLinkRefDefs(self: *Parser, para_idx: u32) !bool {
        const n = self.node(para_idx);
        if (n.line_len == 0) return false;
        const line_first = n.line_first;
        const line_len = n.line_len;

        // Fast check: a link ref def MUST start with '['.
        const first_ls = self.tree.lines.items[line_first];
        if (first_ls.start >= first_ls.end or self.src[first_ls.start] != '[') return true;

        // Assemble paragraph lines joined by '\n' into scratch, tracking each line's start byte.
        self.scratch.clearRetainingCapacity();
        var line_offsets: std.ArrayList(usize) = .empty;
        defer line_offsets.deinit(self.gpa);

        for (0..line_len) |li| {
            try line_offsets.append(self.gpa, self.scratch.items.len);
            const ls = self.tree.lines.items[line_first + li];
            try self.scratch.appendSlice(self.gpa, self.src[ls.start..ls.end]);
            if (li + 1 < line_len) try self.scratch.append(self.gpa, '\n');
        }

        const buf = self.scratch.items;
        var pos: usize = 0;
        var consumed_any = false;

        while (pos < buf.len) {
            // Skip up to 3 spaces? Leading spaces on each paragraph line were already stripped!
            const rem = buf[pos..];
            if (rem.len == 0 or rem[0] != '[') break;
            const parsed = parseLinkRefDef(rem) orelse break;

            // Normalize label and insert if not already defined (first definition wins).
            try uni.normalizeLabel(self.gpa, &self.label_buf, parsed.label);
            if (self.label_buf.items.len > 0) {
                const gop = try self.tree.link_refs.getOrPut(self.gpa, self.label_buf.items);
                if (!gop.found_existing) {
                    const key = try self.tree.arena.allocator().dupe(u8, self.label_buf.items);
                    try lex.unescapeInto(self.gpa, &self.unesc_buf, parsed.dest);
                    const href = try self.tree.arena.allocator().dupe(u8, self.unesc_buf.items);
                    var title: []const u8 = "";
                    if (parsed.title.len > 0) {
                        try lex.unescapeInto(self.gpa, &self.unesc_buf, parsed.title);
                        title = try self.tree.arena.allocator().dupe(u8, self.unesc_buf.items);
                    }
                    gop.key_ptr.* = key;
                    gop.value_ptr.* = .{ .href = href, .title = title };
                }
            }
            pos += parsed.consumed;
            consumed_any = true;
        }

        if (!consumed_any) return true;
        if (pos >= buf.len) {
            self.node(para_idx).line_len = 0;
            return false;
        }

        // Advance `line_first` / `line_len` to match the line starting at `pos`.
        // Since parseLinkRefDef always ends at a line boundary (after '\n' or EOF),
        // `pos` matches one of `line_offsets`.
        var new_start_li: u32 = 0;
        for (line_offsets.items, 0..) |off, li| {
            if (off >= pos) {
                new_start_li = @intCast(li);
                break;
            }
        }
        self.node(para_idx).line_first = line_first + new_start_li;
        self.node(para_idx).line_len = line_len - new_start_li;
        return self.node(para_idx).line_len > 0;
    }

    fn computeListTightness(self: *Parser) void {
        for (self.tree.nodes.items, 0..) |*n, idx| {
            if (n.kind != .list) continue;
            var tight = true;
            var item = n.first_child;
            while (item != none and tight) : (item = self.tree.nodes.items[item].next_sibling) {
                if (self.tree.nodes.items[item].next_sibling != none and self.endsWithBlankLine(item)) {
                    tight = false;
                    break;
                }
                var sub = self.tree.nodes.items[item].first_child;
                while (sub != none) : (sub = self.tree.nodes.items[sub].next_sibling) {
                    if (self.tree.nodes.items[sub].next_sibling != none and self.endsWithBlankLine(sub)) {
                        tight = false;
                        break;
                    }
                }
            }
            self.tree.nodes.items[idx].list_tight = tight;
        }
    }

    fn detectCallouts(self: *Parser) !void {
        const count = self.tree.nodes.items.len;
        for (0..count) |idx| {
            if (self.tree.nodes.items[idx].kind != .block_quote) continue;
            const first_child = self.tree.nodes.items[idx].first_child;
            if (first_child == none or self.tree.nodes.items[first_child].kind != .paragraph) continue;
            const para = &self.tree.nodes.items[first_child];
            if (para.line_len == 0) continue;
            const first_ls = self.tree.lines.items[para.line_first];
            const first_line = self.src[first_ls.start..first_ls.end];
            const hdr = ext_callouts.parseHeader(first_line) orelse continue;

            self.tree.nodes.items[idx].kind = .callout;
            self.tree.nodes.items[idx].callout_kind_name = hdr.kind_name;
            self.tree.nodes.items[idx].callout_attrs = hdr.attrs;
            self.tree.nodes.items[idx].callout_foldable = hdr.foldable;

            // Remove the header line from the paragraph.
            para.line_first += 1;
            para.line_len -= 1;
            const para_next = para.next_sibling;
            const drop_para = (para.line_len == 0);

            if (drop_para) {
                self.tree.nodes.items[idx].first_child = para_next;
                if (para_next == none) {
                    self.tree.nodes.items[idx].last_child = none;
                } else {
                    self.tree.nodes.items[para_next].prev_sibling = none;
                }
            }

            if (hdr.title_end > hdr.title_start) {
                const title_line_idx: u32 = @intCast(self.tree.lines.items.len);
                const t_start = first_ls.start + @as(u32, @intCast(hdr.title_start));
                const t_end = first_ls.start + @as(u32, @intCast(hdr.title_end));
                try self.tree.lines.append(self.gpa, .{
                    .start = t_start,
                    .end = t_end,
                    .has_nl = false,
                });
                const title_idx: u32 = @intCast(self.tree.nodes.items.len);
                const old_first = self.tree.nodes.items[idx].first_child;
                try self.tree.nodes.append(self.gpa, .{
                    .kind = .callout_title,
                    .open = false,
                    .parent = @intCast(idx),
                    .prev_sibling = none,
                    .next_sibling = old_first,
                    .source = .{ .start = t_start, .end = t_end },
                    .line_first = title_line_idx,
                    .line_len = 1,
                });
                self.tree.nodes.items[idx].first_child = title_idx;
                if (old_first == none) {
                    self.tree.nodes.items[idx].last_child = title_idx;
                } else {
                    self.tree.nodes.items[old_first].prev_sibling = title_idx;
                }
            }
        }
    }

    fn detectTaskListItems(self: *Parser) void {
        for (self.tree.nodes.items) |*n| {
            if (n.kind != .list_item or n.first_child == none) continue;
            const first = &self.tree.nodes.items[n.first_child];
            if (first.kind != .paragraph or first.line_len == 0) continue;
            const ls = &self.tree.lines.items[first.line_first];
            const s = self.src[ls.start..ls.end];
            if (s.len >= 4 and s[0] == '[' and (s[1] == ' ' or s[1] == 'x' or s[1] == 'X') and
                s[2] == ']' and (s[3] == ' ' or s[3] == '\t'))
            {
                n.is_task = true;
                n.task_checked = (s[1] != ' ');
                n.task_mark_offset = ls.start + 1;
                ls.start += 4;
            }
        }
    }

    fn endsWithBlankLine(self: *const Parser, idx: u32) bool {
        var cur = idx;
        while (cur != none) {
            const n = self.tree.nodes.items[cur];
            if (n.last_line_blank) return true;
            if (n.kind == .list or n.kind == .list_item) {
                cur = n.last_child;
            } else {
                return false;
            }
        }
        return false;
    }

    /// Resolves whether standalone block-level `{#id}` lines attach to the preceding block
    /// (kramdown style: immediately below a block with no blank line before it) or the
    /// upcoming block (preceded by a blank line/BOF, or immediately above a block after a heading).
    fn resolveBlockAnchors(self: *Parser) void {
        for (self.tree.nodes.items) |*parent| {
            var cur = parent.first_child;
            while (cur != none) {
                const n = self.tree.nodes.items[cur];
                if (n.kind == .anchor) {
                    var chain_end = cur;
                    while (self.tree.nodes.items[chain_end].next_sibling != none) {
                        const nxt_idx = self.tree.nodes.items[chain_end].next_sibling;
                        const nxt = self.tree.nodes.items[nxt_idx];
                        if (nxt.kind != .anchor or nxt.anchor_blank_before) break;
                        chain_end = nxt_idx;
                    }
                    const head_node = self.tree.nodes.items[cur];
                    const tail_node = self.tree.nodes.items[chain_end];
                    const attach_prev = blk: {
                        if (head_node.anchor_blank_before) break :blk false;
                        if (tail_node.next_sibling == none or tail_node.last_line_blank) break :blk true;
                        if (head_node.anchor_prev_kind == .atx_heading or
                            head_node.anchor_prev_kind == .setext_heading or
                            head_node.anchor_prev_kind == .thematic_break)
                        {
                            break :blk false;
                        }
                        break :blk true;
                    };
                    var p = cur;
                    while (true) {
                        self.tree.nodes.items[p].anchor_attach_prev = attach_prev;
                        if (p == chain_end) break;
                        p = self.tree.nodes.items[p].next_sibling;
                    }
                    cur = tail_node.next_sibling;
                } else {
                    cur = n.next_sibling;
                }
            }
        }
    }
};

// ---------------------------------------------------------------------------
// Block-start matchers
// ---------------------------------------------------------------------------

fn hasClosingDisplayMath(src: []const u8, start: usize) bool {
    var pos = start;
    while (pos < src.len) {
        // Support LF, CRLF, and lone CR line endings consistently with parseBlocks.
        const nl = std.mem.indexOfAnyPos(u8, src, pos, "\n\r") orelse src.len;
        var line = std.mem.trim(u8, src[pos..nl], " \t\r");
        while (line.len > 0 and line[0] == '>') line = std.mem.trimStart(u8, line[1..], " \t");
        if (line.len == 0) return false; // blank line terminates paragraph
        if (ext_math.isClosingDisplayLine(line)) return true;
        if (std.mem.indexOf(u8, line, "$$") != null) return false;
        if (nl >= src.len) break;
        pos = if (src[nl] == '\r' and nl + 1 < src.len and src[nl + 1] == '\n') nl + 2 else nl + 1;
    }
    return false;
}

fn isBlankSlice(s: []const u8) bool {
    for (s) |c| if (c != ' ' and c != '\t') return false;
    return true;
}

fn isOnlySpacesOrTabs(s: []const u8) bool {
    return isBlankSlice(s);
}

fn matchAtxHeading(rest: []const u8) ?struct { level: u8, content_start: usize, content_end: usize } {
    var hashes: usize = 0;
    while (hashes < rest.len and rest[hashes] == '#') hashes += 1;
    if (hashes == 0 or hashes > 6) return null;
    if (hashes < rest.len and rest[hashes] != ' ' and rest[hashes] != '\t') return null;

    var start = hashes;
    while (start < rest.len and (rest[start] == ' ' or rest[start] == '\t')) start += 1;
    var end = rest.len;
    while (end > start and (rest[end - 1] == ' ' or rest[end - 1] == '\t')) end -= 1;

    // Optional closing sequence of `#` preceded by space/tab (or at start of content).
    var hash_end = end;
    while (hash_end > start and rest[hash_end - 1] == '#') hash_end -= 1;
    if (hash_end < end) {
        if (hash_end == start) {
            end = start;
        } else if (rest[hash_end - 1] == ' ' or rest[hash_end - 1] == '\t') {
            end = hash_end;
            while (end > start and (rest[end - 1] == ' ' or rest[end - 1] == '\t')) end -= 1;
        }
    }
    return .{ .level = @intCast(hashes), .content_start = start, .content_end = end };
}

fn matchOpeningFence(rest: []const u8) ?struct { char: u8, len: u16, info_start: usize, info_end: usize } {
    const ch = rest[0];
    var n: usize = 0;
    while (n < rest.len and rest[n] == ch) n += 1;
    if (n < 3) return null;
    if (ch == '`') {
        if (std.mem.indexOfScalar(u8, rest[n..], '`') != null) return null;
    }
    var istart = n;
    while (istart < rest.len and (rest[istart] == ' ' or rest[istart] == '\t')) istart += 1;
    var iend = rest.len;
    while (iend > istart and (rest[iend - 1] == ' ' or rest[iend - 1] == '\t')) iend -= 1;
    return .{ .char = ch, .len = @intCast(@min(n, std.math.maxInt(u16))), .info_start = istart, .info_end = iend };
}

fn matchSetextUnderline(rest: []const u8) ?u8 {
    const ch = rest[0];
    if (ch != '=' and ch != '-') return null;
    var i: usize = 0;
    while (i < rest.len and rest[i] == ch) i += 1;
    if (i == 0 or !isOnlySpacesOrTabs(rest[i..])) return null;
    return if (ch == '=') 1 else 2;
}

fn matchThematicBreak(rest: []const u8) bool {
    const ch = rest[0];
    if (ch != '*' and ch != '-' and ch != '_') return false;
    var count: usize = 0;
    for (rest) |c| {
        if (c == ch) {
            count += 1;
        } else if (c != ' ' and c != '\t') {
            return false;
        }
    }
    return count >= 3;
}

const ListMarker = struct {
    kind: ev.ListKind,
    marker: u8,
    start: u32,
    marker_len: usize,
    spaces_after_marker: usize,
    req_indent: usize,
};

fn listsMatch(list_node: *const BlockNode, lm: ListMarker) bool {
    return list_node.list_kind == lm.kind and list_node.list_marker == lm.marker;
}

fn matchListMarker(cur: *const LineCursor, interrupting_para: bool) ?ListMarker {
    const rest = cur.line[cur.first_nonspace..];
    if (rest.len == 0) return null;

    var kind: ev.ListKind = .bullet;
    var marker: u8 = 0;
    var start: u32 = 1;
    var mlen: usize = 0;

    if (rest[0] == '-' or rest[0] == '+' or rest[0] == '*') {
        kind = .bullet;
        marker = rest[0];
        mlen = 1;
    } else if (rest[0] >= '0' and rest[0] <= '9') {
        var digits: usize = 0;
        var val: u32 = 0;
        while (digits < rest.len and digits < 9 and rest[digits] >= '0' and rest[digits] <= '9') : (digits += 1) {
            val = val * 10 + (rest[digits] - '0');
        }
        if (digits == 0 or digits >= rest.len) return null;
        if (rest[digits] != '.' and rest[digits] != ')') return null;
        kind = .ordered;
        marker = rest[digits];
        start = val;
        mlen = digits + 1;
    } else {
        return null;
    }

    // Must be followed by space, tab, or EOL.
    const after_pos = cur.first_nonspace + mlen;
    if (after_pos < cur.line.len and cur.line[after_pos] != ' ' and cur.line[after_pos] != '\t') {
        return null;
    }

    // Count virtual spaces after marker up to first non-space.
    const col_after_marker = cur.first_nonspace_col + mlen;
    var p = after_pos;
    var c = col_after_marker;
    while (p < cur.line.len) {
        if (cur.line[p] == ' ') {
            p += 1;
            c += 1;
        } else if (cur.line[p] == '\t') {
            p += 1;
            c += 4 - (c % 4);
        } else break;
    }
    const blank_after = (p == cur.line.len);
    const spaces_total = c - col_after_marker;

    if (interrupting_para) {
        if (blank_after) return null;
        if (kind == .ordered and start != 1) return null;
    }

    // CommonMark §5.2 padding rule:
    // If blank after marker OR spaces >= 5 (indented code on first line), consume 1 space (or 0 if EOL).
    const spaces_consumed: usize = if (blank_after or spaces_total >= 5)
        (if (spaces_total > 0) 1 else 0)
    else
        spaces_total;
    const padding = mlen + (if (blank_after or spaces_total >= 5) @as(usize, 1) else spaces_total);

    return .{
        .kind = kind,
        .marker = marker,
        .start = start,
        .marker_len = mlen,
        .spaces_after_marker = spaces_consumed,
        .req_indent = cur.indent + padding,
    };
}

// ---------------------------------------------------------------------------
// CommonMark §4.6 HTML block start / end matchers (Types 1..7)
// ---------------------------------------------------------------------------

const html_type1_tags = [_][]const u8{ "pre", "script", "style", "textarea" };

const html_type6_tags = [_][]const u8{
    "address",  "article",  "aside",    "base",     "basefont", "blockquote", "body",
    "caption",  "center",   "col",      "colgroup", "dd",       "details",    "dialog",
    "dir",      "div",      "dl",       "dt",       "fieldset", "figcaption", "figure",
    "footer",   "form",     "frame",    "frameset", "h1",       "h2",         "h3",
    "h4",       "h5",       "h6",       "head",     "header",   "hr",         "html",
    "iframe",   "legend",   "li",       "link",     "main",     "menu",       "menuitem",
    "nav",      "noframes", "ol",       "optgroup", "option",   "p",          "param",
    "search",   "section",  "summary",  "table",    "tbody",    "td",         "tfoot",
    "th",       "thead",    "title",    "tr",       "track",    "ul",
};

fn matchHtmlBlockStart(rest: []const u8, allow_type7: bool) ?u8 {
    if (rest.len < 2 or rest[0] != '<') return null;

    // Type 2: <!--
    if (std.mem.startsWith(u8, rest, "<!--")) return 2;
    // Type 3: <?
    if (rest[1] == '?') return 3;
    // Type 5: <![CDATA[
    if (std.mem.startsWith(u8, rest, "<![CDATA[")) return 5;
    // Type 4: <! followed by ASCII letter
    if (rest[1] == '!' and rest.len >= 3 and std.ascii.isAlphabetic(rest[2])) return 4;

    // Type 1: <pre, <script, <style, <textarea (case-insensitive) followed by space, tab, EOL, or '>'
    if (std.ascii.isAlphabetic(rest[1])) {
        var i: usize = 1;
        while (i < rest.len and std.ascii.isAlphanumeric(rest[i])) i += 1;
        const tag = rest[1..i];
        if (i == rest.len or rest[i] == ' ' or rest[i] == '\t' or rest[i] == '>') {
            for (html_type1_tags) |t| {
                if (std.ascii.eqlIgnoreCase(tag, t)) return 1;
            }
        }
    }

    // Type 6: < or </ + one of 62 block tags + (space, tab, EOL, '>', or '/>')
    {
        var i: usize = 1;
        if (i < rest.len and rest[i] == '/') i += 1;
        const tstart = i;
        while (i < rest.len and std.ascii.isAlphanumeric(rest[i])) i += 1;
        const tag = rest[tstart..i];
        const valid_after = (i == rest.len) or rest[i] == ' ' or rest[i] == '\t' or rest[i] == '>' or
            (rest[i] == '/' and i + 1 < rest.len and rest[i + 1] == '>');
        if (tag.len > 0 and valid_after) {
            for (html_type6_tags) |t| {
                if (std.ascii.eqlIgnoreCase(tag, t)) return 6;
            }
        }
    }

    // Type 7: complete open tag (not type 1) or closing tag followed only by spaces/tabs to EOL.
    if (allow_type7) {
        if (lex.matchHtmlOpenTag(rest)) |n| {
            if (isOnlySpacesOrTabs(rest[n..])) {
                // Exclude pre/script/style/textarea open tags (though Type 1 already caught them unless `<pre/>`).
                var i: usize = 1;
                while (i < rest.len and (std.ascii.isAlphanumeric(rest[i]) or rest[i] == '-')) i += 1;
                const tag = rest[1..i];
                for (html_type1_tags) |t| {
                    if (std.ascii.eqlIgnoreCase(tag, t)) return null;
                }
                return 7;
            }
        }
        if (lex.matchHtmlCloseTag(rest)) |n| {
            if (isOnlySpacesOrTabs(rest[n..])) return 7;
        }
    }

    return null;
}

fn matchHtmlBlockEnd(htype: u8, line: []const u8) bool {
    return switch (htype) {
        1 => containsTagCloseIgnoreCase(line, "</pre>") or
            containsTagCloseIgnoreCase(line, "</script>") or
            containsTagCloseIgnoreCase(line, "</style>") or
            containsTagCloseIgnoreCase(line, "</textarea>"),
        2 => std.mem.indexOf(u8, line, "-->") != null,
        3 => std.mem.indexOf(u8, line, "?>") != null,
        4 => std.mem.indexOfScalar(u8, line, '>') != null,
        5 => std.mem.indexOf(u8, line, "]]>") != null,
        else => false,
    };
}

fn containsTagCloseIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// CommonMark §4.7 Link reference definition parser
// ---------------------------------------------------------------------------

const LinkRefDef = struct {
    label: []const u8,
    dest: []const u8,
    title: []const u8,
    consumed: usize,
};

fn parseLinkRefDef(src: []const u8) ?LinkRefDef {
    const lbl = lex.parseLinkLabel(src) orelse return null;
    var i = lbl.consumed;
    if (i >= src.len or src[i] != ':') return null;
    i += 1;

    // Optional spaces/tabs and up to one newline.
    var nl_seen = false;
    while (i < src.len) {
        if (src[i] == ' ' or src[i] == '\t') {
            i += 1;
        } else if (src[i] == '\n' and !nl_seen) {
            nl_seen = true;
            i += 1;
        } else break;
    }

    // Destination (bare destination cannot be empty in a link ref def).
    const dest = lex.parseLinkDestination(src[i..], false) orelse return null;
    i += dest.consumed;

    // Remember position right after destination in case optional title fails on a new line.
    const after_dest = i;
    var ws_before_title: usize = 0;
    var title_on_new_line = false;
    while (i < src.len) {
        if (src[i] == ' ' or src[i] == '\t') {
            ws_before_title += 1;
            i += 1;
        } else if (src[i] == '\n' and !title_on_new_line) {
            title_on_new_line = true;
            ws_before_title += 1;
            i += 1;
        } else break;
    }

    // Try optional title if there was separating whitespace.
    if (ws_before_title > 0 and i < src.len) {
        if (lex.parseLinkTitle(src[i..])) |t| {
            var j = i + t.consumed;
            while (j < src.len and (src[j] == ' ' or src[j] == '\t')) j += 1;
            if (j == src.len or src[j] == '\n') {
                const consumed = if (j < src.len) j + 1 else j;
                return .{ .label = lbl.inner, .dest = dest.raw, .title = t.raw, .consumed = consumed };
            }
            // Trailing non-whitespace after title:
            // If title was on the SAME line as destination, entire definition fails!
            if (!title_on_new_line) return null;
        }
    }

    // No valid title: check that destination is followed only by spaces/tabs to EOL/EOF.
    var k = after_dest;
    while (k < src.len and (src[k] == ' ' or src[k] == '\t')) k += 1;
    if (k == src.len or src[k] == '\n') {
        const consumed = if (k < src.len) k + 1 else k;
        return .{ .label = lbl.inner, .dest = dest.raw, .title = "", .consumed = consumed };
    }
    return null;
}

// ---------------------------------------------------------------------------
// GFM §4.10 Table delimiter row & pipe row splitting
// ---------------------------------------------------------------------------

pub const TableCellSlice = struct {
    start: usize,
    end: usize,
};

fn trimTableRowOuter(row: []const u8) struct { slice: []const u8, offset: usize, has_pipe: bool, leading_pipe: bool, trailing_pipe: bool } {
    var start: usize = 0;
    var end = row.len;
    while (start < end and (row[start] == ' ' or row[start] == '\t')) start += 1;
    while (end > start and (row[end - 1] == ' ' or row[end - 1] == '\t')) end -= 1;

    var leading_pipe = false;
    var trailing_pipe = false;
    if (start < end and row[start] == '|') {
        start += 1;
        leading_pipe = true;
    }
    if (end > start and row[end - 1] == '|') {
        // Count preceding backslashes to see if trailing '|' is escaped.
        var bs: usize = 0;
        var k = end - 1;
        while (k > start and row[k - 1] == '\\') {
            bs += 1;
            k -= 1;
        }
        if ((bs % 2) == 0) {
            end -= 1;
            trailing_pipe = true;
        }
    }
    return .{
        .slice = row[start..end],
        .offset = start,
        .has_pipe = leading_pipe or trailing_pipe,
        .leading_pipe = leading_pipe,
        .trailing_pipe = trailing_pipe,
    };
}

fn countTableCells(row: []const u8) struct { count: usize, has_pipe: bool } {
    const t = trimTableRowOuter(row);
    var has_pipe = t.has_pipe;
    // `||` (both leading and trailing outer pipes) denotes 1 empty cell; a lone `|` has 0 cells.
    if (t.slice.len == 0) return .{ .count = if (t.leading_pipe and t.trailing_pipe) 1 else 0, .has_pipe = has_pipe };
    var count: usize = 1;
    var i: usize = 0;
    while (i < t.slice.len) {
        if (t.slice[i] == '\\' and i + 1 < t.slice.len) {
            i += 2;
        } else if (t.slice[i] == '|') {
            count += 1;
            has_pipe = true;
            i += 1;
        } else {
            i += 1;
        }
    }
    return .{ .count = count, .has_pipe = has_pipe };
}

/// Splits a GFM table row into raw cell slices (trimmed of leading/trailing spaces/tabs).
/// Offsets are relative to `row`.
pub fn splitTableRow(gpa: std.mem.Allocator, row: []const u8, out: *std.ArrayList(TableCellSlice)) !void {
    out.clearRetainingCapacity();
    const t = trimTableRowOuter(row);
    if (t.slice.len == 0) {
        // Preserve the single empty cell for `||` rows so cell count matches `countTableCells`.
        if (t.leading_pipe and t.trailing_pipe) {
            try out.append(gpa, .{ .start = t.offset, .end = t.offset });
        }
        return;
    }

    var cell_start: usize = 0;
    var i: usize = 0;
    while (i <= t.slice.len) {
        if (i < t.slice.len and t.slice[i] == '\\' and i + 1 < t.slice.len) {
            i += 2;
            continue;
        }
        if (i == t.slice.len or t.slice[i] == '|') {
            var s = cell_start;
            var e = i;
            while (s < e and (t.slice[s] == ' ' or t.slice[s] == '\t')) s += 1;
            while (e > s and (t.slice[e - 1] == ' ' or t.slice[e - 1] == '\t')) e -= 1;
            try out.append(gpa, .{ .start = t.offset + s, .end = t.offset + e });
            cell_start = i + 1;
        }
        i += 1;
    }
}

/// Unescapes ONLY `\|` -> `|` into `out` per GFM §4.10, preserving all other backslash sequences.
pub fn unescapeTablePipes(gpa: std.mem.Allocator, out: *std.ArrayList(u8), cell: []const u8) !void {
    out.clearRetainingCapacity();
    var i: usize = 0;
    while (i < cell.len) {
        if (cell[i] == '\\' and i + 1 < cell.len) {
            if (cell[i + 1] == '|') {
                try out.append(gpa, '|');
            } else {
                try out.appendSlice(gpa, cell[i .. i + 2]);
            }
            i += 2;
        } else {
            try out.append(gpa, cell[i]);
            i += 1;
        }
    }
}

fn parseTableDelimiterRow(gpa: std.mem.Allocator, row: []const u8, out: *std.ArrayList(ev.Align)) !?struct { cols: usize, has_pipe: bool } {
    out.clearRetainingCapacity();
    const t = trimTableRowOuter(row);
    var has_pipe = t.has_pipe;
    if (t.slice.len == 0) return null;

    var cell_start: usize = 0;
    var i: usize = 0;
    while (i <= t.slice.len) : (i += 1) {
        if (i == t.slice.len or t.slice[i] == '|') {
            if (i < t.slice.len) has_pipe = true;
            var s = cell_start;
            var e = i;
            while (s < e and (t.slice[s] == ' ' or t.slice[s] == '\t')) s += 1;
            while (e > s and (t.slice[e - 1] == ' ' or t.slice[e - 1] == '\t')) e -= 1;
            if (s >= e) return null;

            var left_colon = false;
            var right_colon = false;
            if (t.slice[s] == ':') {
                left_colon = true;
                s += 1;
            }
            if (e > s and t.slice[e - 1] == ':') {
                right_colon = true;
                e -= 1;
            }
            if (s >= e) return null; // must have at least one '-'
            for (t.slice[s..e]) |c| {
                if (c != '-') return null;
            }
            const al: ev.Align = if (left_colon and right_colon)
                .center
            else if (left_colon)
                .left
            else if (right_colon)
                .right
            else
                .default;
            try out.append(gpa, al);
            cell_start = i + 1;
        }
    }
    if (out.items.len == 0) return null;
    return .{ .cols = out.items.len, .has_pipe = has_pipe };
}
