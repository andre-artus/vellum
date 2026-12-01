//! Opt-in extension: `{#id}` anchor attributes (Pandoc heading trailing IDs,
//! Pandoc bracketed spans `[text]{#id}`, inline standalone `{#id}`, and kramdown
//! standalone block-level `{#id}` lines).

const std = @import("std");

pub const Match = struct {
    /// Raw anchor identifier slice (without `{#` and `}`).
    id: []const u8,
    /// Total bytes consumed starting at `{`.
    consumed: usize,
};

/// Valid start byte for an anchor ID: `[A-Za-z0-9_]`.
pub inline fn isIdStart(c: u8) bool {
    return (c >= 'A' and c <= 'Z') or
        (c >= 'a' and c <= 'z') or
        (c >= '0' and c <= '9') or
        c == '_';
}

/// Valid continuation byte for an anchor ID: `[A-Za-z0-9_.:-]`.
pub inline fn isIdCont(c: u8) bool {
    return isIdStart(c) or c == '.' or c == ':' or c == '-';
}

/// Matches `{#id}` starting at `text[start] == '{'`.
/// Grammar: `{#` followed by `[A-Za-z0-9_][A-Za-z0-9_.:-]*`, closed by `}`.
/// Rejects empty `{#}`, whitespace `{#a b}`, non-ID braces `{a, b}`, nested braces,
/// and unclosed `{#foo`. Runs in O(|id|) time; characters matched inside `[A-Za-z0-9_.:-]`
/// cannot contain `{`, so scanning across an entire buffer is strictly O(n).
pub fn matchInline(text: []const u8, start: usize) ?Match {
    if (start + 4 > text.len or text[start] != '{' or text[start + 1] != '#') return null;
    if (!isIdStart(text[start + 2])) return null;
    var i = start + 3;
    while (i < text.len and isIdCont(text[i])) : (i += 1) {}
    if (i >= text.len or text[i] != '}') return null;
    return .{
        .id = text[start + 2 .. i],
        .consumed = (i + 1) - start,
    };
}

/// Matches a line whose content (with optional trailing spaces/tabs) consists solely
/// of a single `{#id}` attribute. `rest` must have leading 0..3 indent already stripped.
pub fn matchStandaloneLine(rest: []const u8) ?Match {
    const trimmed = std.mem.trimEnd(u8, rest, " \t");
    const m = matchInline(trimmed, 0) orelse return null;
    if (m.consumed != trimmed.len) return null;
    return m;
}

test "anchor ID grammar" {
    try std.testing.expectEqualStrings("perpendicular", matchInline("{#perpendicular}", 0).?.id);
    try std.testing.expectEqual(@as(usize, 16), matchInline("{#perpendicular}", 0).?.consumed);
    try std.testing.expectEqualStrings("sec-1.2:a_b", matchInline("x {#sec-1.2:a_b} y", 2).?.id);
    try std.testing.expectEqualStrings("_1", matchInline("{#_1}", 0).?.id);
    try std.testing.expectEqualStrings("1a", matchInline("{#1a}", 0).?.id);

    try std.testing.expect(matchInline("{#}", 0) == null);
    try std.testing.expect(matchInline("{#-bad}", 0) == null);
    try std.testing.expect(matchInline("{#.bad}", 0) == null);
    try std.testing.expect(matchInline("{#:bad}", 0) == null);
    try std.testing.expect(matchInline("{#a b}", 0) == null);
    try std.testing.expect(matchInline("{a, b}", 0) == null);
    try std.testing.expect(matchInline("{.class}", 0) == null);
    try std.testing.expect(matchInline("{#foo", 0) == null);
    try std.testing.expect(matchInline("{#foo{#bar}}", 0) == null);

    try std.testing.expectEqualStrings("ok", matchStandaloneLine("{#ok}  \t ").?.id);
    try std.testing.expect(matchStandaloneLine("{#ok} extra") == null);
    try std.testing.expect(matchStandaloneLine("{#a} {#b}") == null);
}
