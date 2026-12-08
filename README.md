# vellum

A fast, pure-Zig Markdown parser with zero C or OS dependencies and guaranteed $O(n)$ worst-case time.

Design principles (spec conformance, $O(n)$ safety, core vs. extensions, streaming API): [docs/principles.md](docs/principles.md).

- **Core (`src/`)**: Full **CommonMark 0.31.2** (652/652 spec tests) + **GitHub Flavored Markdown** (tables, strikethrough, task lists, extended autolinks, tagfilter — 30/30 `cmark-gfm` extension tests) + all 2,125 WHATWG HTML5 named character references + Unicode `P`/`S` punctuation and full Unicode case folding.
- **Opt-in extensions (`src/ext/`)**:
  - `front_matter`: YAML (`---`) / TOML (`+++`) extraction at document start (with unclosed-block diagnostics)
  - `math`: inline `$...$`, display `$$...$$`, and Pandoc multi-line `$$ ... $$` blocks
  - `footnotes`: multi-block `[^label]: ...`, `[^label]` references, and Pandoc inline `^[text]` footnotes (with undefined-reference diagnostics)
  - `wikilinks`: Obsidian `[[target]]` and `[[target|label]]`
  - `callouts`: GitHub alerts (`> [!NOTE]`) and Obsidian callouts (`> [!tip]- Custom *title*`) with inline-parsed `callout_title`
  - `raw_latex`: Pandoc raw LaTeX blocks (`\begin{align}`, `\begin{tcolorbox}`, `\begin{tikzpicture}`, `\newpage`, etc.)
  - `anchor_attributes`: native `{#id}` anchor attributes (Pandoc heading trailing IDs `## Title {#id}`, Pandoc bracketed spans `[text]{#id}`, inline `{#id}`, and kramdown standalone `{#id}` lines)
- **Zero-overhead comptime push-event API**: `vellum.parse(gpa, src, options, handler)` streams block, span, and text events with exact UTF-8 byte `SourceSpan`s directly to your handler without allocating an intermediate inline AST (`Block.list_item` also exposes `task_mark_offset` for in-place GFM checkbox toggling).
- **Built-in consumers**: `vellum.renderHtml(...)` and `vellum.parseAst(...)` (optional flat-arena AST).

## Using `vellum`

```zig
// build.zig.zon
.dependencies = .{
    .vellum = .{ .path = "../vellum" },
},

// build.zig
const vellum = b.dependency("vellum", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("vellum", vellum.module("vellum"));
```

```zig
const vellum = @import("vellum");

// Render HTML directly:
const html = try vellum.renderHtml(gpa, markdown_src, .{ .extensions = .gfm });
defer gpa.free(html);

// Or stream push events with zero intermediate inline AST allocations:
var diags = vellum.Diagnostics.init(gpa);
defer diags.deinit();
try vellum.parse(gpa, markdown_src, .{
    .extensions = .obsidian,
    .diagnostics = &diags,
}, &my_handler);
```

## Layout

| Path | Contents |
|---|---|
| `src/root.zig` | Public API (`parse`, `renderHtml`, `parseAst`) and unit/stress tests |
| `src/events.zig` | `Block`, `Span`, `TextKind`, `SourceSpan`, `Extensions`, `Options`, `Diagnostics` |
| `src/blocks.zig` | Phase 1 $O(n)$ block tree, virtual tab expansion, link ref defs, GFM tables & task lists |
| `src/inlines.zig` | Phase 2 $O(n)$ inline parser (delimiter stack + Rule of 3, bracket stack, failure caches) |
| `src/gfm_autolinks.zig` | GFM §6.9 extended autolinks with SIMD trigger scan |
| `src/lex.zig` | Shared backslash/entity unescaping, link dest/title/label, raw HTML, CommonMark autolinks |
| `src/entities.zig`, `src/entities_data.zig` | Binary-search table of all 2,125 WHATWG HTML5 named entities + numeric refs |
| `src/unicode.zig`, `src/unicode_data.zig` | Unicode `P`+`S` punctuation ranges and full case-folding table |
| `src/html.zig` | Spec-compliant HTML renderer (with GFM tagfilter and footnotes) |
| `src/ast.zig` | Optional flat-arena AST consumer |
| `src/ext/` | Opt-in extensions: `frontmatter.zig`, `math.zig`, `footnotes.zig`, `wikilinks.zig`, `callouts.zig`, `raw_latex.zig`, `anchors.zig` |

## Building

Prerequisites:
- [Zig 0.17.1](https://ziglang.org/download/) — no external dependencies and no `libc`

```powershell
git clone https://github.com/andre-artus/vellum.git
cd vellum

zig build test                          # unit tests + pathological O(n) stress tests
zig build spec                          # CommonMark 0.31.2 (652/652) + GFM extensions (30/30)
zig build bench -Doptimize=ReleaseFast  # throughput and O(n) scaling benchmarks
```

Licence: MIT.
