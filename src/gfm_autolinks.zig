//! GFM §6.9 Extended Autolinks (permissive `www.`, `http://`, `https://`, `mailto:`, `xmpp:`,
//! and bare email autolinks).
//!
//! Runs as a fast O(n) linear scan over emitted `.text` items when `extensions.autolinks` is
//! enabled and we are not already inside a link span.

const std = @import("std");
const ev = @import("events.zig");

/// Emits `s` to `handler`, splitting out any GFM extended autolinks into `.link` spans.
pub fn emitWithAutolinks(
    arena: std.mem.Allocator,
    s: []const u8,
    base_span: ev.SourceSpan,
    handler: anytype,
) !void {
    var pos: usize = 0;
    var text_start: usize = 0;

    while (pos < s.len) {
        if (matchAt(s, pos)) |m| {
            if (pos > text_start) {
                try handler.text(.normal, s[text_start..pos], subSpan(base_span, text_start, pos));
            }
            const raw = s[pos .. pos + m.len];
            const href = switch (m.prefix) {
                .none => raw,
                .http => try std.fmt.allocPrint(arena, "http://{s}", .{raw}),
                .mailto => try std.fmt.allocPrint(arena, "mailto:{s}", .{raw}),
            };
            const sp = subSpan(base_span, pos, pos + m.len);
            const link_ev: ev.Span = .{ .link = .{ .href = href, .autolink = true } };
            try handler.enterSpan(link_ev, sp);
            try handler.text(.normal, raw, sp);
            try handler.leaveSpan(link_ev, sp);
            pos += m.len;
            text_start = pos;
        } else {
            pos += 1;
        }
    }

    if (text_start < s.len) {
        try handler.text(.normal, s[text_start..], subSpan(base_span, text_start, s.len));
    }
}

fn subSpan(base: ev.SourceSpan, start: usize, end: usize) ev.SourceSpan {
    const s = base.start + @as(u32, @intCast(start));
    const e = base.start + @as(u32, @intCast(end));
    return .{ .start = s, .end = @min(e, base.end) };
}

const Prefix = enum { none, http, mailto };
const Match = struct { len: usize, prefix: Prefix };

fn isUrlLeftBoundary(s: []const u8, pos: usize) bool {
    if (pos == 0) return true;
    const prev = s[pos - 1];
    return prev == ' ' or prev == '\t' or prev == '\n' or prev == '\r' or
        prev == '(' or prev == '*' or prev == '_' or prev == '~' or prev == '\'' or prev == '"';
}

fn isEmailLeftBoundary(s: []const u8, pos: usize) bool {
    if (pos == 0) return true;
    const prev = s[pos - 1];
    return !isEmailLocal(prev);
}

fn isSchemeLeftBoundary(s: []const u8, pos: usize) bool {
    if (pos == 0) return true;
    const prev = s[pos - 1];
    return !std.ascii.isAlphanumeric(prev);
}

fn matchAt(s: []const u8, pos: usize) ?Match {
    const c = s[pos];

    // 1. www. autolink
    if ((c == 'w' or c == 'W') and isUrlLeftBoundary(s, pos)) {
        if (pos + 4 < s.len and std.ascii.eqlIgnoreCase(s[pos .. pos + 4], "www.")) {
            if (matchWww(s[pos..])) |len| return .{ .len = len, .prefix = .http };
        }
    }

    // 2. http:// or https://
    if ((c == 'h' or c == 'H') and isUrlLeftBoundary(s, pos)) {
        if (pos + 7 < s.len and std.ascii.eqlIgnoreCase(s[pos .. pos + 7], "http://")) {
            if (matchHttpUrl(s[pos..], 7)) |len| return .{ .len = len, .prefix = .none };
        } else if (pos + 8 < s.len and std.ascii.eqlIgnoreCase(s[pos .. pos + 8], "https://")) {
            if (matchHttpUrl(s[pos..], 8)) |len| return .{ .len = len, .prefix = .none };
        }
    }

    // 3. mailto: or xmpp:
    if ((c == 'm' or c == 'M') and isSchemeLeftBoundary(s, pos)) {
        if (pos + 7 < s.len and std.ascii.eqlIgnoreCase(s[pos .. pos + 7], "mailto:")) {
            if (matchEmailAt(s[pos + 7 ..], false)) |elen| {
                return .{ .len = 7 + elen, .prefix = .none };
            }
        }
    }
    if ((c == 'x' or c == 'X') and isSchemeLeftBoundary(s, pos)) {
        if (pos + 5 < s.len and std.ascii.eqlIgnoreCase(s[pos .. pos + 5], "xmpp:")) {
            if (matchEmailAt(s[pos + 5 ..], true)) |elen| {
                return .{ .len = 5 + elen, .prefix = .none };
            }
        }
    }

    // 4. Bare email address
    if (isEmailLocal(c) and isEmailLeftBoundary(s, pos)) {
        if (matchEmailAt(s[pos..], false)) |elen| {
            return .{ .len = elen, .prefix = .mailto };
        }
    }

    return null;
}

fn matchWww(s: []const u8) ?usize {
    const dom_end = scanDomain(s, 4, true) orelse return null;
    const raw_end = scanUrlPath(s, dom_end);
    const trimmed = trimUrlEnd(s[0..raw_end]);
    if (trimmed <= 4) return null;
    return trimmed;
}

fn matchHttpUrl(s: []const u8, after_scheme: usize) ?usize {
    const dom_end = scanDomain(s, after_scheme, false) orelse return null;
    const raw_end = scanUrlPath(s, dom_end);
    const trimmed = trimUrlEnd(s[0..raw_end]);
    if (trimmed <= after_scheme) return null;
    return trimmed;
}

/// Scans a GFM extended autolink domain starting at `s[start]`.
/// Enforces: valid domain chars (alnum, '-', '_', '.', UTF-8 >= 0x80), no empty segments,
/// at least one '.' if `require_dot`, and NO '_' in the last two dot-separated segments.
fn scanDomain(s: []const u8, start: usize, require_dot: bool) ?usize {
    var i = start;
    var last_dot: usize = start;
    var prev_dot: usize = start;
    var dots: usize = 0;
    var seg_len: usize = 0;

    while (i < s.len) {
        const c = s[i];
        if (c == '.') {
            if (seg_len == 0) break;
            // Peek ahead: if '.' is NOT followed by a domain char, stop before '.' (trailing period).
            if (i + 1 >= s.len or !isDomainChar(s[i + 1])) break;
            prev_dot = last_dot;
            last_dot = i + 1;
            dots += 1;
            seg_len = 0;
            i += 1;
        } else if (isDomainChar(c)) {
            seg_len += 1;
            i += 1;
        } else {
            break;
        }
    }

    if (i == start or seg_len == 0) return null;
    if (require_dot and dots == 0) return null;

    // Check last two segments for '_':
    // Last segment is s[last_dot..i]. Second-to-last (if dots >= 1) is s[prev_dot..last_dot - 1].
    if (std.mem.indexOfScalar(u8, s[last_dot..i], '_') != null) return null;
    if (dots >= 1) {
        const second_last = s[prev_dot .. last_dot - 1];
        if (std.mem.indexOfScalar(u8, second_last, '_') != null) return null;
    }

    return i;
}

inline fn isDomainChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c >= 0x80;
}

fn scanUrlPath(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len) {
        const c = s[i];
        if (c <= 0x20 or c == 0x7F or c == '<') break;
        i += 1;
    }
    return i;
}

/// GFM §6.9 trailing punctuation, unbalanced `)`, and trailing `&entity;` trimming.
fn trimUrlEnd(s: []const u8) usize {
    var end = s.len;
    while (end > 0) {
        const last = s[end - 1];
        switch (last) {
            '?', '!', '.', ',', ':', '*', '_', '~', '\'', '"' => {
                end -= 1;
                continue;
            },
            ')' => {
                var opens: usize = 0;
                var closes: usize = 0;
                for (s[0..end]) |ch| {
                    if (ch == '(') opens += 1 else if (ch == ')') closes += 1;
                }
                if (closes > opens) {
                    end -= 1;
                    continue;
                }
            },
            ';' => {
                // If preceded by `&` + 1+ ASCII alphanumerics, trim entire entity.
                var k = end - 1;
                while (k > 0 and std.ascii.isAlphanumeric(s[k - 1])) k -= 1;
                if (k > 0 and k < end - 1 and s[k - 1] == '&') {
                    end = k - 1;
                    continue;
                }
            },
            else => {},
        }
        break;
    }
    return end;
}

fn matchEmailAt(s: []const u8, allow_xmpp_resource: bool) ?usize {
    var i: usize = 0;
    while (i < s.len and isEmailLocal(s[i])) i += 1;
    if (i == 0 or i >= s.len or s[i] != '@') return null;
    i += 1;

    // Domain: labels of [A-Za-z0-9_-] separated by '.', at least one '.', last char not '-' or '_'.
    const dom_start = i;
    var dots: usize = 0;
    var seg_len: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '.') {
            if (seg_len == 0) break;
            // Peek ahead: stop before trailing '.' if not followed by domain char.
            if (i + 1 >= s.len or !isEmailDomainChar(s[i + 1])) break;
            dots += 1;
            seg_len = 0;
            i += 1;
        } else if (isEmailDomainChar(c)) {
            seg_len += 1;
            i += 1;
        } else {
            break;
        }
    }
    if (i == dom_start or dots == 0 or seg_len == 0) return null;
    if (s[i - 1] == '-' or s[i - 1] == '_') return null;
    // If followed immediately by '@' (like `a@b.c@`), not a valid email.
    if (i < s.len and s[i] == '@') return null;

    if (allow_xmpp_resource and i < s.len and s[i] == '/') {
        const rstart = i + 1;
        var j = rstart;
        while (j < s.len and (std.ascii.isAlphanumeric(s[j]) or s[j] == '@' or s[j] == '.' or s[j] == '_' or s[j] == '+' or s[j] == '-')) {
            j += 1;
        }
        // Trim trailing '.' from xmpp resource.
        while (j > rstart and s[j - 1] == '.') j -= 1;
        if (j > rstart) i = j;
    }

    return i;
}

inline fn isEmailLocal(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_' or c == '+';
}

inline fn isEmailDomainChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_';
}
