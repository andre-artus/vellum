//! Unicode helpers for CommonMark 0.31.2:
//! - ASCII & Unicode punctuation (§2.1, General Categories P and S)
//! - ASCII & Unicode whitespace (§2.1, Zs + TAB/LF/FF/CR)
//! - Full Unicode case folding for link reference label normalization (§4.7)
//! - Fast UTF-8 forward/backward codepoint decoding

const std = @import("std");
const data = @import("unicode_data.zig");

/// CommonMark §2.1 ASCII punctuation character (32 characters, escapable with `\`).
pub inline fn isAsciiPunct(c: u8) bool {
    return (c >= '!' and c <= '/') or
        (c >= ':' and c <= '@') or
        (c >= '[' and c <= '`') or
        (c >= '{' and c <= '~');
}

/// CommonMark §2.1 Unicode punctuation character (ASCII punct + Unicode P and S categories).
pub fn isUnicodePunct(cp: u21) bool {
    if (cp < 0x80) return isAsciiPunct(@intCast(cp));
    var lo: usize = 0;
    var hi: usize = data.punct_ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const r = data.punct_ranges[mid];
        if (cp < r.lo) {
            hi = mid;
        } else if (cp > r.hi) {
            lo = mid + 1;
        } else {
            return true;
        }
    }
    return false;
}

/// CommonMark §2.1 Unicode whitespace character (Zs category + TAB, LF, FF, CR).
pub inline fn isUnicodeWhitespace(cp: u21) bool {
    return switch (cp) {
        ' ', '\t', '\n', 0x0C, '\r', 0x00A0, 0x1680, 0x2000...0x200A, 0x202F, 0x205F, 0x3000 => true,
        else => false,
    };
}

/// CommonMark §2.1 ASCII whitespace (space, tab, LF, VT, FF, CR).
pub inline fn isAsciiWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == 0x0B or c == 0x0C or c == '\r';
}

/// Decodes the UTF-8 codepoint starting at `s[pos]`. Returns U+FFFD on invalid UTF-8.
pub fn decodeForward(s: []const u8, pos: usize) struct { cp: u21, len: usize } {
    if (pos >= s.len) return .{ .cp = 0, .len = 0 };
    const b0 = s[pos];
    if (b0 < 0x80) return .{ .cp = b0, .len = 1 };
    const seq_len = std.unicode.utf8ByteSequenceLength(b0) catch return .{ .cp = 0xFFFD, .len = 1 };
    if (pos + seq_len > s.len) return .{ .cp = 0xFFFD, .len = 1 };
    const cp = std.unicode.utf8Decode(s[pos .. pos + seq_len]) catch return .{ .cp = 0xFFFD, .len = 1 };
    return .{ .cp = cp, .len = seq_len };
}

/// Decodes the UTF-8 codepoint ending immediately before `s[pos]`.
pub fn decodeBackward(s: []const u8, pos: usize) u21 {
    if (pos == 0) return ' '; // beginning of line acts as whitespace for flanking rules
    const prev = s[pos - 1];
    if (prev < 0x80) return prev;
    var start = pos - 1;
    var steps: usize = 0;
    while (start > 0 and (s[start] & 0xC0) == 0x80 and steps < 3) {
        start -= 1;
        steps += 1;
    }
    return std.unicode.utf8Decode(s[start..pos]) catch 0xFFFD;
}

/// Appends the Unicode case-folded UTF-8 representation of `cp` to `out`.
pub fn appendCaseFold(gpa: std.mem.Allocator, out: *std.ArrayList(u8), cp: u21) !void {
    if (cp < 0x80) {
        try out.append(gpa, std.ascii.toLower(@intCast(cp)));
        return;
    }
    var lo: usize = 0;
    var hi: usize = data.casefold_entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const e = data.casefold_entries[mid];
        if (cp < e.cp) {
            hi = mid;
        } else if (cp > e.cp) {
            lo = mid + 1;
        } else {
            try out.appendSlice(gpa, data.casefold_bytes[e.off..][0..e.len]);
            return;
        }
    }
    var buf: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
    try out.appendSlice(gpa, buf[0..n]);
}

/// Normalizes a CommonMark §4.7 link label:
/// strip leading/trailing whitespace, collapse internal whitespace runs to single `' '`,
/// and perform full Unicode case folding.
pub fn normalizeLabel(gpa: std.mem.Allocator, out: *std.ArrayList(u8), raw: []const u8) !void {
    out.clearRetainingCapacity();
    var i: usize = 0;
    // Skip leading ASCII whitespace (spaces, tabs, line endings).
    while (i < raw.len and (raw[i] == ' ' or raw[i] == '\t' or raw[i] == '\n' or raw[i] == '\r')) i += 1;
    var end = raw.len;
    while (end > i and (raw[end - 1] == ' ' or raw[end - 1] == '\t' or raw[end - 1] == '\n' or raw[end - 1] == '\r')) end -= 1;

    var in_ws = false;
    while (i < end) {
        const c = raw[i];
        if (c == ' ' or c == '\t' or c == '\n' or c == '\r') {
            if (!in_ws) {
                try out.append(gpa, ' ');
                in_ws = true;
            }
            i += 1;
        } else {
            in_ws = false;
            const dec = decodeForward(raw, i);
            try appendCaseFold(gpa, out, dec.cp);
            i += dec.len;
        }
    }
}

test "unicode punct and casefold" {
    try std.testing.expect(isUnicodePunct('!'));
    try std.testing.expect(isUnicodePunct(0x2014)); // em dash (Pd)
    try std.testing.expect(isUnicodePunct(0x00A2)); // cent sign (Sc)
    try std.testing.expect(!isUnicodePunct('a'));
    try std.testing.expect(!isUnicodePunct(0x00E9)); // é

    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try normalizeLabel(gpa, &buf, "  Foo\t\n  Bar  ");
    try std.testing.expectEqualStrings("foo bar", buf.items);
    try normalizeLabel(gpa, &buf, "ẞ");
    try std.testing.expectEqualStrings("ss", buf.items);
    try normalizeLabel(gpa, &buf, "ß");
    try std.testing.expectEqualStrings("ss", buf.items);
}
