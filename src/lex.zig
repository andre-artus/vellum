//! Shared lexical helpers for CommonMark 0.31.2:
//! - Backslash & HTML entity unescaping (with NUL -> U+FFFD replacement)
//! - Link destination and link title parsing (§4.7, §6.3)
//! - HTML open/close tags, comments, PI, declarations, CDATA (§4.6, §6.6)
//! - CommonMark §6.5 autolinks (URI & email)

const std = @import("std");
const entities = @import("entities.zig");
const uni = @import("unicode.zig");

/// Appends `s` to `out`, replacing any `\x00` with U+FFFD (CommonMark §2.3).
pub fn appendReplaceNul(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    if (std.mem.indexOfScalar(u8, s, 0) == null) {
        try out.appendSlice(gpa, s);
        return;
    }
    var start: usize = 0;
    for (s, 0..) |c, i| {
        if (c == 0) {
            if (i > start) try out.appendSlice(gpa, s[start..i]);
            try out.appendSlice(gpa, "\u{FFFD}");
            start = i + 1;
        }
    }
    if (start < s.len) try out.appendSlice(gpa, s[start..]);
}

/// Unescapes CommonMark backslash escapes and HTML character references into `out`.
/// Also replaces NUL bytes with U+FFFD.
pub fn unescapeInto(gpa: std.mem.Allocator, out: *std.ArrayList(u8), src: []const u8) !void {
    out.clearRetainingCapacity();
    var i: usize = 0;
    var start: usize = 0;
    while (i < src.len) {
        const c = src[i];
        if (c == '\\' and i + 1 < src.len and uni.isAsciiPunct(src[i + 1])) {
            if (i > start) try out.appendSlice(gpa, src[start..i]);
            try out.append(gpa, src[i + 1]);
            i += 2;
            start = i;
        } else if (c == '&') {
            var ebuf: [8]u8 = undefined;
            if (entities.decode(src[i..], &ebuf)) |dec| {
                if (i > start) try out.appendSlice(gpa, src[start..i]);
                try out.appendSlice(gpa, dec.text);
                i += dec.consumed;
                start = i;
            } else {
                i += 1;
            }
        } else if (c == 0) {
            if (i > start) try out.appendSlice(gpa, src[start..i]);
            try out.appendSlice(gpa, "\u{FFFD}");
            i += 1;
            start = i;
        } else {
            i += 1;
        }
    }
    if (start < src.len) try out.appendSlice(gpa, src[start..]);
}

pub const LinkDestResult = struct {
    /// Raw slice inside `<...>` or bare destination (not yet unescaped).
    raw: []const u8,
    /// Total bytes consumed from `src` (including `<` and `>` if angle-bracketed).
    consumed: usize,
};

/// Parses a CommonMark link destination at the start of `src`.
/// If `allow_empty_bare` is true, an empty bare destination is allowed (used inside `[text]()`);
/// for link reference definitions (§4.7), bare destinations must be non-empty (only `<>` can be empty).
pub fn parseLinkDestination(src: []const u8, allow_empty_bare: bool) ?LinkDestResult {
    if (src.len == 0) {
        return if (allow_empty_bare) .{ .raw = "", .consumed = 0 } else null;
    }
    if (src[0] == '<') {
        var i: usize = 1;
        while (i < src.len) {
            const c = src[i];
            if (c == '\n' or c == '\r' or c == '<') return null;
            if (c == '>') {
                return .{ .raw = src[1..i], .consumed = i + 1 };
            }
            if (c == '\\' and i + 1 < src.len and uni.isAsciiPunct(src[i + 1])) {
                i += 2;
            } else {
                i += 1;
            }
        }
        return null;
    }

    // Bare destination: no ASCII control chars (<= 0x20 or 0x7F), balanced unescaped parens.
    var i: usize = 0;
    var parens: u32 = 0;
    while (i < src.len) {
        const c = src[i];
        if (c <= 0x20 or c == 0x7F) break;
        if (c == '\\' and i + 1 < src.len and uni.isAsciiPunct(src[i + 1])) {
            i += 2;
            continue;
        }
        if (c == '(') {
            parens += 1;
            if (parens > 32) return null; // guard against deeply nested unbalanced parens
            i += 1;
        } else if (c == ')') {
            if (parens == 0) break;
            parens -= 1;
            i += 1;
        } else {
            i += 1;
        }
    }
    if (parens != 0) return null;
    if (i == 0 and !allow_empty_bare) return null;
    return .{ .raw = src[0..i], .consumed = i };
}

pub const LinkTitleResult = struct {
    /// Raw slice inside quotes/parens (not yet unescaped).
    raw: []const u8,
    /// Total bytes consumed from `src` (including delimiters).
    consumed: usize,
};

/// Parses a CommonMark link title (`"..."`, `'...'`, or `(...)`) at the start of `src`.
/// Titles may span multiple lines, but cannot contain a blank line.
pub fn parseLinkTitle(src: []const u8) ?LinkTitleResult {
    if (src.len < 2) return null;
    const open = src[0];
    const close: u8 = switch (open) {
        '"' => '"',
        '\'' => '\'',
        '(' => ')',
        else => return null,
    };
    var i: usize = 1;
    while (i < src.len) {
        const c = src[i];
        if (c == close) {
            return .{ .raw = src[1..i], .consumed = i + 1 };
        }
        if (open == '(' and c == '(') return null; // unescaped '(' forbidden inside (...) title
        if (c == '\\' and i + 1 < src.len and uni.isAsciiPunct(src[i + 1])) {
            i += 2;
            continue;
        }
        if (c == '\n') {
            // Disallow blank lines inside title.
            var j = i + 1;
            while (j < src.len and (src[j] == ' ' or src[j] == '\t')) j += 1;
            if (j < src.len and (src[j] == '\n' or src[j] == '\r')) return null;
        }
        i += 1;
    }
    return null;
}

/// Parses a CommonMark §4.7 link label `[...]` starting at `src[0] == '['`.
/// Returns raw inner slice and total bytes consumed (including `[` and `]`), or null.
/// Rules: at most 999 chars inside `[...]`, no unescaped `[` or `]`, at least one non-whitespace char.
pub fn parseLinkLabel(src: []const u8) ?struct { inner: []const u8, consumed: usize } {
    if (src.len < 3 or src[0] != '[') return null;
    var i: usize = 1;
    var has_nonspace = false;
    while (i < src.len) {
        if (i - 1 > 999) return null;
        const c = src[i];
        if (c == ']') {
            if (!has_nonspace) return null;
            return .{ .inner = src[1..i], .consumed = i + 1 };
        }
        if (c == '[') return null;
        if (c == '\\' and i + 1 < src.len and uni.isAsciiPunct(src[i + 1])) {
            has_nonspace = true;
            i += 2;
            continue;
        }
        if (c != ' ' and c != '\t' and c != '\n' and c != '\r') {
            has_nonspace = true;
        }
        i += 1;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Raw HTML grammar (CommonMark §6.6 and §4.6 Type 7)
// ---------------------------------------------------------------------------

inline fn isHtmlWs(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

/// Parses a CommonMark §6.6 HTML open tag starting at `src[0] == '<'`.
/// Returns byte length of the tag, or null.
pub fn matchHtmlOpenTag(src: []const u8) ?usize {
    if (src.len < 3 or src[0] != '<' or !std.ascii.isAlphabetic(src[1])) return null;
    var i: usize = 2;
    while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '-')) i += 1;

    // Attributes: (ws+ attr_name (ws* '=' ws* attr_value)?)*
    while (i < src.len) {
        const ws_start = i;
        var nl_count: u32 = 0;
        while (i < src.len and isHtmlWs(src[i])) {
            if (src[i] == '\n') nl_count += 1;
            i += 1;
        }
        if (nl_count > 1) return null; // blank line inside tag? Actually let's check: single newline allowed, not blank line? Spec says spaces/tabs + up to one line ending per whitespace run.
        if (i >= src.len) return null;
        if (src[i] == '>') return i + 1;
        if (src[i] == '/' and i + 1 < src.len and src[i + 1] == '>') return i + 2;

        // Must have had whitespace before attribute name.
        if (i == ws_start) return null;

        // Attribute name: [A-Za-z_:][A-Za-z0-9_.:-]*
        const c0 = src[i];
        if (!(std.ascii.isAlphabetic(c0) or c0 == '_' or c0 == ':')) return null;
        i += 1;
        while (i < src.len) {
            const c = src[i];
            if (std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == ':' or c == '-') {
                i += 1;
            } else break;
        }

        // Optional attribute value specification: ws* '=' ws* value
        const save = i;
        var eq_nl: u32 = 0;
        while (i < src.len and isHtmlWs(src[i])) {
            if (src[i] == '\n') eq_nl += 1;
            i += 1;
        }
        if (eq_nl <= 1 and i < src.len and src[i] == '=') {
            i += 1;
            var val_nl: u32 = 0;
            while (i < src.len and isHtmlWs(src[i])) {
                if (src[i] == '\n') val_nl += 1;
                i += 1;
            }
            if (val_nl > 1 or i >= src.len) return null;
            if (src[i] == '"' or src[i] == '\'') {
                const q = src[i];
                i += 1;
                while (i < src.len and src[i] != q) i += 1;
                if (i >= src.len) return null;
                i += 1;
            } else {
                // Unquoted attribute value: 1+ chars excluding ws, ", ', =, <, >, `
                const vstart = i;
                while (i < src.len) {
                    const vc = src[i];
                    if (isHtmlWs(vc) or vc == '"' or vc == '\'' or vc == '=' or vc == '<' or vc == '>' or vc == '`') break;
                    i += 1;
                }
                if (i == vstart) return null;
            }
        } else {
            i = save;
        }
    }
    return null;
}

/// Parses a CommonMark §6.6 HTML closing tag `</tagname ws*>` starting at `src[0] == '<'`.
pub fn matchHtmlCloseTag(src: []const u8) ?usize {
    if (src.len < 4 or src[0] != '<' or src[1] != '/' or !std.ascii.isAlphabetic(src[2])) return null;
    var i: usize = 3;
    while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '-')) i += 1;
    var nl_count: u32 = 0;
    while (i < src.len and isHtmlWs(src[i])) {
        if (src[i] == '\n') nl_count += 1;
        i += 1;
    }
    if (nl_count > 1 or i >= src.len or src[i] != '>') return null;
    return i + 1;
}

/// Parses any CommonMark §6.6 inline raw HTML construct starting at `src[0] == '<'`.
/// Returns byte length or null.
pub fn matchRawHtmlInline(src: []const u8) ?usize {
    if (src.len < 3 or src[0] != '<') return null;
    const c1 = src[1];
    if (std.ascii.isAlphabetic(c1)) return matchHtmlOpenTag(src);
    if (c1 == '/') return matchHtmlCloseTag(src);
    if (c1 == '?') {
        // Processing instruction: <? ... ?>
        if (std.mem.indexOfPos(u8, src, 2, "?>")) |end| return end + 2;
        return null;
    }
    if (c1 == '!') {
        // HTML comment (CommonMark 0.31.2 §6.6):
        // <!--> or <!---> or <!-- (not starting with > or ->, not containing -->) -->
        if (src.len >= 4 and src[2] == '-' and src[3] == '-') {
            if (src.len >= 5 and src[4] == '>') return 5;
            if (src.len >= 6 and src[4] == '-' and src[5] == '>') return 6;
            if (std.mem.indexOfPos(u8, src, 4, "-->")) |end| {
                // CommonMark 0.31.2: body cannot contain `<!--`? No, 0.30+ only forbids starting with `>` or `->`
                // and ending with `-->` (actually check: `<!-->` and `<!--->` are valid; `<!-- -- -->` is valid in 0.31.2!).
                return end + 3;
            }
            return null;
        }
        // CDATA: <![CDATA[ ... ]]>
        if (src.len >= 12 and std.mem.startsWith(u8, src[2..], "[CDATA[")) {
            if (std.mem.indexOfPos(u8, src, 9, "]]>")) |end| return end + 3;
            return null;
        }
        // Declaration: <![A-Za-z]+ [^>]* >
        if (src.len >= 4 and std.ascii.isAlphabetic(src[2])) {
            var i: usize = 3;
            while (i < src.len and std.ascii.isAlphabetic(src[i])) i += 1;
            if (i < src.len and isHtmlWs(src[i])) {
                if (std.mem.indexOfScalarPos(u8, src, i + 1, '>')) |end| return end + 1;
            }
            return null;
        }
    }
    return null;
}

// ---------------------------------------------------------------------------
// CommonMark §6.5 Autolinks (<scheme:...> and <email>)
// ---------------------------------------------------------------------------

pub const AutolinkResult = struct {
    is_email: bool,
    inner: []const u8,
    consumed: usize,
};

pub fn matchAutolink(src: []const u8) ?AutolinkResult {
    if (src.len < 4 or src[0] != '<') return null;

    // 1. Try URI autolink: <scheme:rest>
    if (std.ascii.isAlphabetic(src[1])) {
        var i: usize = 2;
        while (i < src.len and i <= 33) : (i += 1) {
            const c = src[i];
            if (c == ':') {
                const scheme_len = i - 1;
                if (scheme_len >= 2 and scheme_len <= 32) {
                    var j = i + 1;
                    while (j < src.len) : (j += 1) {
                        const ch = src[j];
                        if (ch == '>') {
                            return .{ .is_email = false, .inner = src[1..j], .consumed = j + 1 };
                        }
                        if (ch <= 0x20 or ch == 0x7F or ch == '<') break;
                    }
                }
                break;
            }
            if (!(std.ascii.isAlphanumeric(c) or c == '+' or c == '.' or c == '-')) break;
        }
    }

    // 2. Try Email autolink (CommonMark §6.5 HTML5 regex):
    // [a-zA-Z0-9.!#$%&'*+/=?^_`{|}~-]+@[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*
    var i: usize = 1;
    while (i < src.len and isEmailLocalChar(src[i])) i += 1;
    if (i > 1 and i < src.len and src[i] == '@') {
        i += 1;
        // Domain labels separated by '.'
        var labels: u32 = 0;
        while (i < src.len) {
            const lstart = i;
            if (!std.ascii.isAlphanumeric(src[i])) return null;
            i += 1;
            while (i < src.len and (std.ascii.isAlphanumeric(src[i]) or src[i] == '-')) i += 1;
            const llen = i - lstart;
            if (llen > 63 or src[i - 1] == '-') return null;
            labels += 1;
            if (i < src.len and src[i] == '.') {
                i += 1;
                if (i >= src.len) return null;
                continue;
            }
            break;
        }
        if (labels >= 1 and i < src.len and src[i] == '>') {
            return .{ .is_email = true, .inner = src[1..i], .consumed = i + 1 };
        }
    }
    return null;
}

inline fn isEmailLocalChar(c: u8) bool {
    if (std.ascii.isAlphanumeric(c)) return true;
    return switch (c) {
        '.', '!', '#', '$', '%', '&', '\'', '*', '+', '/', '=', '?', '^', '_', '`', '{', '|', '}', '~', '-' => true,
        else => false,
    };
}
