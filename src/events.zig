//! Core event, option, source-span, and diagnostic types for `vellum`.
//!
//! Every block, span, and text callback receives a `SourceSpan` pointing directly into the
//! original UTF-8 input slice so hosts can report exact line/column locations without
//! building an intermediate AST.

const std = @import("std");

/// Half-open byte range `[start, end)` in the input UTF-8 document.
pub const SourceSpan = struct {
    start: u32 = 0,
    end: u32 = 0,

    pub fn slice(self: SourceSpan, src: []const u8) []const u8 {
        if (self.start >= self.end or self.end > src.len) return "";
        return src[self.start..self.end];
    }

    pub fn isEmpty(self: SourceSpan) bool {
        return self.start >= self.end;
    }
};

/// Composable feature flags. Core CommonMark 0.31.2 is always active; GFM features and
/// `src/ext/` extras are opt-in.
pub const Extensions = packed struct(u16) {
    // --- Core GFM extensions ---
    tables: bool = false,
    strikethrough: bool = false,
    task_lists: bool = false,
    autolinks: bool = false, // permissive www./http(s):/email autolinks
    tagfilter: bool = false, // GFM disallowed raw HTML tag filter

    // --- Opt-in extras (`src/ext/`) ---
    front_matter: bool = false, // YAML (---) / TOML (+++)
    math: bool = false, // $...$ inline, $$...$$ display + Pandoc multi-line display
    footnotes: bool = false, // [^label], [^label]: ..., Pandoc inline ^[text]
    wikilinks: bool = false, // [[target]] / [[target|label]]
    callouts: bool = false, // > [!NOTE] / Obsidian callouts
    raw_latex: bool = false, // Pandoc raw LaTeX blocks (align/tcolorbox/tikzpicture/\newpage)
    anchor_attributes: bool = false, // {#id} anchor attributes (headings, bracketed spans, inline, standalone)

    _pad: u4 = 0,

    pub const commonmark: Extensions = .{};
    pub const gfm: Extensions = .{
        .tables = true,
        .strikethrough = true,
        .task_lists = true,
        .autolinks = true,
        .tagfilter = true,
    };
    pub const github_mdview: Extensions = .{
        .tables = true,
        .strikethrough = true,
        .task_lists = true,
        .autolinks = true,
        .front_matter = true,
        .math = true,
        .footnotes = true,
        .callouts = true,
        .raw_latex = true,
        .anchor_attributes = true,
    };
    pub const obsidian: Extensions = .{
        .tables = true,
        .strikethrough = true,
        .task_lists = true,
        .autolinks = true,
        .front_matter = true,
        .math = true,
        .footnotes = true,
        .wikilinks = true,
        .callouts = true,
        .raw_latex = true,
        .anchor_attributes = true,
    };
};

pub const Options = struct {
    extensions: Extensions = .commonmark,
    /// Optional diagnostics sink for warnings (malformed front matter, unclosed fences/math,
    /// undefined footnote refs, etc.).
    diagnostics: ?*Diagnostics = null,
    /// Hard cap on container nesting depth (guards against stack overflow on adversarial input).
    max_depth: u32 = 128,
};

pub const Align = enum(u8) { default, left, center, right };

pub const ListKind = enum(u8) { bullet, ordered };

pub const FrontMatterKind = enum(u8) { yaml, toml };

pub const RawLatexKind = enum(u8) { math_env, tcolorbox, tikz, page_break, other };

/// Block-level enter/leave payload.
pub const Block = union(enum) {
    document,
    front_matter: struct { kind: FrontMatterKind, raw: []const u8 },
    block_quote,
    callout: struct { kind_name: []const u8, foldable: u8 = 0, attrs: []const u8 = "" }, // 0=none, '+'=open, '-'=closed
    callout_title,
    list: struct {
        kind: ListKind,
        tight: bool,
        start: u32 = 1,
        marker: u8 = '-', // '-', '+', '*', '.', ')'
    },
    list_item: struct {
        is_task: bool = false,
        checked: bool = false,
        /// Exact UTF-8 byte offset of `' '` / `'x'` / `'X'` inside `[ ]` / `[x]` when `is_task` is true.
        task_mark_offset: u32 = 0,
    },
    thematic_break,
    heading: struct { level: u8, id: []const u8 = "" }, // 1..6
    code_block: struct {
        fenced: bool,
        fence_char: u8 = 0, // '`' or '~'
        info: []const u8 = "", // raw info string (unescaped on demand)
        lang: []const u8 = "", // first word of info string
    },
    html_block,
    paragraph,
    math_block, // Pandoc/block $$...$$
    raw_latex: struct { kind: RawLatexKind, env_name: []const u8 = "" },
    table: struct {
        alignments: []const Align,
    },
    table_head,
    table_body,
    table_row,
    table_cell: struct {
        header: bool,
        alignment: Align,
    },
    footnote_def: struct {
        label: []const u8,
        index: u32, // 1-based reference order
        ref_count: u32 = 1,
    },
    anchor: struct {
        id: []const u8,
        attach_prev: bool = false,
    },
};

/// Inline span enter/leave payload.
pub const Span = union(enum) {
    emphasis,
    strong,
    strikethrough,
    code,
    link: struct {
        href: []const u8,
        title: []const u8 = "",
        autolink: bool = false,
    },
    image: struct {
        src: []const u8,
        title: []const u8 = "",
    },
    wikilink: struct {
        target: []const u8,
    },
    math_inline,
    math_display,
    footnote_ref: struct {
        label: []const u8,
        index: u32, // 1-based reference order
        ref_num: u32 = 1, // 1-based occurrence count of this footnote
    },
    anchor: struct {
        id: []const u8,
        bracketed: bool = false,
    },
};

pub const TextKind = enum(u8) {
    normal,
    code,
    html,
    math,
    soft_break,
    hard_break,
    entity, // decoded UTF-8 bytes of a named/numeric HTML character reference
};

pub const DiagKind = enum(u8) {
    syntax,
    unclosed,
    reference,
    limit,
};

pub const Diagnostic = struct {
    kind: DiagKind,
    span: SourceSpan,
    line: u32,
    column: u32,
    message: []const u8,
};

pub const Diagnostics = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    items: std.ArrayList(Diagnostic) = .empty,
    dropped: u32 = 0,
    max: u32 = 1000,

    pub fn init(gpa: std.mem.Allocator) Diagnostics {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(self: *Diagnostics) void {
        self.items.deinit(self.gpa);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn clear(self: *Diagnostics) void {
        self.items.clearRetainingCapacity();
        _ = self.arena.reset(.retain_capacity);
        self.dropped = 0;
    }

    pub fn add(self: *Diagnostics, src: []const u8, kind: DiagKind, span: SourceSpan, comptime fmt: []const u8, args: anytype) void {
        if (self.items.items.len >= self.max) {
            self.dropped +|= 1;
            return;
        }
        const lc = lineCol(src, span.start);
        const msg = std.fmt.allocPrint(self.arena.allocator(), fmt, args) catch {
            self.dropped +|= 1;
            return;
        };
        self.items.append(self.gpa, .{
            .kind = kind,
            .span = span,
            .line = lc.line,
            .column = lc.col,
            .message = msg,
        }) catch {
            self.dropped +|= 1;
        };
    }
};

pub fn lineCol(src: []const u8, byte_offset: u32) struct { line: u32, col: u32 } {
    const end = @min(@as(usize, byte_offset), src.len);
    var line: u32 = 1;
    var last_nl: usize = 0;
    // Handle CR, LF, and CRLF consistently with the block parser so lone '\r' line endings report accurate lines.
    var i: usize = 0;
    while (i < end) {
        if (src[i] == '\n') {
            line += 1;
            last_nl = i + 1;
            i += 1;
        } else if (src[i] == '\r') {
            if (i + 1 < src.len and src[i + 1] == '\n') {
                if (i + 1 < end) {
                    line += 1;
                    last_nl = i + 2;
                    i += 2;
                } else {
                    // Offset points inside CRLF (between '\r' and '\n'); stay on the ending line.
                    i += 1;
                }
            } else {
                line += 1;
                last_nl = i + 1;
                i += 1;
            }
        } else {
            i += 1;
        }
    }
    return .{ .line = line, .col = @intCast(end - last_nl + 1) };
}
