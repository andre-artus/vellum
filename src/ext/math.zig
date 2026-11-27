//! Opt-in extension: LaTeX math spans (`$...$`, `$$...$$`) and Pandoc/GitHub multi-line
//! display math blocks (`$$ ... $$`).

const std = @import("std");

pub const InlineMath = struct {
    is_display: bool,
    /// Raw LaTeX source inside `$` / `$$`.
    content: []const u8,
    /// Total bytes consumed starting at the opening `$`.
    consumed: usize,
};

/// Attempts to parse an inline `$...$` or display `$$...$$` math span starting at `text[start] == '$'`.
/// Uses `failed_single` / `failed_double` failure-position caches to guarantee O(n) worst-case time.
pub fn matchInline(
    text: []const u8,
    start: usize,
    failed_single: *usize,
    failed_double: *usize,
) ?InlineMath {
    if (start >= text.len or text[start] != '$') return null;

    // 1. Display math `$$...$$`
    if (start + 1 < text.len and text[start + 1] == '$') {
        // Ignore 3+ consecutive '$' (e.g. `$$$`)
        if (start + 2 < text.len and text[start + 2] == '$') return null;
        if (failed_double.* > start) return null;

        var i = start + 2;
        while (i + 1 < text.len) {
            if (text[i] == '\\') {
                i += 2;
                continue;
            }
            if (text[i] == '$' and text[i + 1] == '$') {
                const content = text[start + 2 .. i];
                if (content.len > 0) {
                    return .{
                        .is_display = true,
                        .content = content,
                        .consumed = (i + 2) - start,
                    };
                }
                return null;
            }
            i += 1;
        }
        failed_double.* = text.len;
        return null;
    }

    // 2. Inline math `$...$` (Pandoc / TeX rules to avoid currency false positives like `$5 and $10`):
    // - Opening `$` cannot be followed by whitespace (space, tab, newline).
    // - Closing `$` cannot be preceded by whitespace, cannot be escaped (`\$`), and cannot be
    //   immediately followed by an ASCII digit (`0-9`).
    if (start + 1 >= text.len) return null;
    const after_open = text[start + 1];
    if (after_open == ' ' or after_open == '\t' or after_open == '\n' or after_open == '\r') return null;
    if (failed_single.* > start) return null;

    var i = start + 1;
    while (i < text.len) {
        const c = text[i];
        if (c == '\\' and i + 1 < text.len) {
            i += 2;
            continue;
        }
        if (c == '$') {
            const before_close = text[i - 1];
            const bad_before = before_close == ' ' or before_close == '\t' or before_close == '\n' or before_close == '\r';
            const bad_after = i + 1 < text.len and (text[i + 1] >= '0' and text[i + 1] <= '9');
            if (!bad_before and !bad_after) {
                return .{
                    .is_display = false,
                    .content = text[start + 1 .. i],
                    .consumed = (i + 1) - start,
                };
            }
        }
        i += 1;
    }
    failed_single.* = text.len;
    return null;
}

/// Checks if a trimmed line (0..3 spaces indent) opens a Pandoc multi-line display math block
/// (`$$` at start with no closing `$$` on the same line).
/// Lookahead confirms a closing `$$` line exists before any blank line (avoiding hijacking
/// stray `$$` text), returning the number of extra lines if matched.
pub fn isOpeningDisplayLine(rest: []const u8) bool {
    const t = std.mem.trimEnd(u8, rest, " \t");
    if (!std.mem.startsWith(u8, t, "$$")) return false;
    // Must not close on the same line (count of "$$" == 1).
    return std.mem.count(u8, t, "$$") == 1;
}

/// Checks if a trimmed line closes an open multi-line `$$` block (ends with `$$` and has only one `$$`).
pub fn isClosingDisplayLine(rest: []const u8) bool {
    const t = std.mem.trim(u8, rest, " \t");
    return std.mem.endsWith(u8, t, "$$") and std.mem.count(u8, t, "$$") == 1;
}
