//! Opt-in extension: GFM/Pandoc footnotes (`[^label]`, `[^label]: ...`) and Pandoc
//! inline footnotes (`^[note text]`).

const std = @import("std");

pub const DefMarker = struct {
    label: []const u8,
    /// Bytes consumed from `rest` through `]:`.
    marker_len: usize,
};

/// Matches `[^label]:` at the start of `rest` (after 0..3 spaces of indentation).
/// Label must be 1..999 bytes and contain no ASCII whitespace or `]`.
pub fn matchDefStart(rest: []const u8) ?DefMarker {
    if (rest.len < 4 or rest[0] != '[' or rest[1] != '^') return null;
    var i: usize = 2;
    while (i < rest.len) : (i += 1) {
        const c = rest[i];
        if (c == ']') break;
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '[') return null;
        if (i - 2 >= 999) return null;
    }
    if (i <= 2 or i + 1 >= rest.len or rest[i] != ']' or rest[i + 1] != ':') return null;
    return .{
        .label = rest[2..i],
        .marker_len = i + 2,
    };
}

pub const RefMatch = struct {
    label: []const u8,
    consumed: usize,
};

/// Matches `[^label]` at `text[start] == '['`.
pub fn matchRef(text: []const u8, start: usize) ?RefMatch {
    if (start + 4 > text.len or text[start] != '[' or text[start + 1] != '^') return null;
    var i = start + 2;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == ']') {
            if (i == start + 2) return null;
            return .{
                .label = text[start + 2 .. i],
                .consumed = (i + 1) - start,
            };
        }
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == '[') return null;
        if (i - (start + 2) >= 999) return null;
    }
    return null;
}

pub const InlineNoteMatch = struct {
    content: []const u8,
    consumed: usize,
};

/// Matches Pandoc inline footnote `^[content]` starting at `text[start] == '^'`,
/// handling nested `[...]` and backslash escapes.
pub fn matchInlineNote(text: []const u8, start: usize) ?InlineNoteMatch {
    if (start + 3 > text.len or text[start] != '^' or text[start + 1] != '[') return null;
    var depth: usize = 0;
    var i = start + 1;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '\\' => {
                if (i + 1 < text.len) i += 1;
            },
            '[' => depth += 1,
            ']' => {
                depth -= 1;
                if (depth == 0) {
                    const content = text[start + 2 .. i];
                    if (content.len == 0) return null;
                    return .{
                        .content = content,
                        .consumed = (i + 1) - start,
                    };
                }
            },
            else => {},
        }
    }
    return null;
}
