# vellum

A fast, pure-Zig Markdown parser with zero C dependencies and guaranteed $O(n)$ worst-case time.

- **Core**: CommonMark 0.31.2 + GitHub Flavored Markdown (tables, strikethrough, task lists, permissive autolinks) + full WHATWG HTML5 named character references.
- **Opt-in extensions (`src/ext/`)**: LaTeX math (`$...$`, `$$...$$`, Pandoc display blocks), footnotes (`[^label]`, `[^label]: ...`, Pandoc inline `^[...]`), Obsidian wiki links (`[[target|label]]`), callouts / GitHub alerts (`> [!NOTE]`), YAML/TOML front matter, and Pandoc raw LaTeX blocks.
- **Zero-overhead comptime push-event API**: `vellum.parse(gpa, src, options, handler)` streams events with exact UTF-8 byte spans (`SourceSpan`) directly into your handler with no intermediate inline AST allocations.
- **Built-in consumers**: `vellum.renderHtml(...)` (drives the CommonMark & GFM conformance suites) and `vellum.parseAst(...)` (optional flat-arena AST).

## Build & Test

```powershell
zig build test                       # unit tests (including pathological O(n) stress tests)
zig build spec                       # CommonMark 0.31.2 (652/652) + GFM extensions (30/30)
zig build bench -Doptimize=ReleaseFast  # throughput and O(n) scaling benchmarks
```
