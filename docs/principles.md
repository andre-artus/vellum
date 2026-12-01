# vellum principles: spec conformance, O(n) safety, clean separation, zero-overhead streaming

`vellum` is a pure-Zig Markdown parser designed to be both strictly spec-compliant and fast enough for
interactive viewers, linters, and converters. This page states the design principles behind `vellum`.

## 1. Pure Zig, zero external or OS dependencies

- **Standard library only:** no `libc`, no C/C++ code, no Windows/POSIX-specific APIs. `vellum` compiles and
  runs identically on any Zig target.
- **Self-contained tables:** all 2,125 WHATWG HTML5 named character references and CommonMark 0.31.2 Unicode
  `P`/`S` punctuation and case-folding tables are compiled into compact flat byte arrays with zero runtime
  initialization or pointer relocations.

## 2. Correctness first — speed never compromises functionality

- **100% conformance baseline:** core CommonMark 0.31.2 (652/652 official spec tests) and core GFM extensions
  (30/30 `cmark-gfm` extension tests) are non-negotiable. Every optimization must preserve 100% spec pass rate.
- **Guaranteed $O(n)$ worst-case time and bounded depth:** adversarial inputs (thousands of unclosed `*`, `_`,
  `~`, `[`, `` ` ``, `$`, `<!--`, or deeply nested blockquotes/lists) must never trigger quadratic backtracking
  or call-stack overflow. Opener-bottom caches, failure-position memoization, and `Options.max_depth` enforce
  linear time and bounded recursion.

## 3. Clean core vs. opt-in extensions

- **Core (`src/`)** focuses strictly on standard Markdown: CommonMark 0.31.2 + GFM (tables, strikethrough,
  task lists, extended autolinks, tagfilter) + HTML5 entities.
- **Extras (`src/ext/`)** are isolated, opt-in modules (`front_matter`, `math`, `footnotes`, `wikilinks`,
  `callouts`, `raw_latex`, `anchor_attributes`) toggled via `Extensions` flags. Disabled extensions impose zero
  runtime cost and never alter CommonMark semantics.
- **Host applications wire them together:** `vellum` parses syntax and emits structured events; presentation
  policy (HTML rendering, DirectWrite runs, callout styling, link resolution) belongs to the consumer.

## 4. Zero-overhead streaming API with exact source spans

- **Two-phase comptime push-event engine:** `vellum.parse(gpa, src, options, handler)` builds a compact flat
  block tree and link-reference map in Phase 1, then streams inline events directly into the caller's generic
  `handler` in Phase 2 — zero C ABI indirection and zero intermediate inline AST allocations.
- **Exact UTF-8 byte spans:** every block, span, and text callback carries a `SourceSpan` pointing directly
  into the original UTF-8 source, enabling accurate diagnostics, jump-to-source, and tooling without
  reparsing.
- **Optional higher-level consumers:** `renderHtml` and flat-arena `parseAst` are built cleanly on top of
  `parse()` so streaming callers pay nothing for features they don't use.

## 5. Explicit diagnostics over silent swallowing

- Standard CommonMark intentionally treats unrecognized syntax as literal text; `vellum` preserves that
  behaviour so documents always remain readable.
- Where opt-in extensions encounter malformed constructs (unclosed front matter, unclosed raw LaTeX
  environments, undefined footnote references), `vellum` falls back cleanly to literal text **and** records
  a structured `Diagnostic` (kind, byte span, 1-based line/column, message) when the caller supplies a
  `Diagnostics` sink.
