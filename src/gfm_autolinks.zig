//! GFM §6.9 Extended Autolinks (permissive `www.`, `http://`, `https://`, `mailto:`, `xmpp:`,
//! and bare email autolinks).
//!
//! Uses a fast trigger scan (only inspecting `'@'`, `':'`, and `'.'` candidates) so normal
//! prose without URLs or emails incurs near-zero overhead.

const std = @import("std");
const ev = @import("events.zig");

/// Emits `s` to `handler`, splitting out any GFM extended autolinks into `.link` spans.
pub fn emitWithAutolinks(
    arena: std.mem.Allocator,
    s: []const u8,
    base_span: ev.SourceSpan,
    handler: anytype,
) !void {
    // Fast path: an extended autolink MUST contain '.', ':', or '@'.
    // Scan straight to the next trigger byte; if none exist, emit the whole slice in one call.
    var pos: usize = 0;
    var text_start: usize = 0;
    // Memoize the end of the last failed `www.` domain run so repeated `_www.` runs stay O(n).
    var www_failed_end: usize = 0;

    while (pos < s.len) {
        pos = std.mem.indexOfAnyPos(u8, s, pos, "@:.") orelse break;
        const c = s[pos];

        // Candidate anchor found at `pos`! Determine candidate start offset `cand_start >= text_start`.
        var matched: ?struct { start: usize, len: usize, prefix: Prefix } = null;

        if (c == '.') {
            // Check `www.` ending at `pos` (`pos >= 3` and `s[pos-3..pos+1]` is "www.")
            if (pos >= www_failed_end and
                pos >= text_start + 3 and
                (s[pos - 3] == 'w' or s[pos - 3] == 'W') and
                (s[pos - 2] == 'w' or s[pos - 2] == 'W') and
                (s[pos - 1] == 'w' or s[pos - 1] == 'W') and
                isUrlLeftBoundary(s, pos - 3))
            {
                const st = pos - 3;
                switch (matchWww(s[st..])) {
                    .ok => |len| matched = .{ .start = st, .len = len, .prefix = .http },
                    .fail => |fail_end| www_failed_end = @max(www_failed_end, st + fail_end),
                }
            }
        } else if (c == ':') {
            // Check `http://`, `https://`, `mailto:`, `xmpp:`
            if (pos + 2 < s.len and s[pos + 1] == '/' and s[pos + 2] == '/') {
                if (pos >= text_start + 4 and std.ascii.eqlIgnoreCase(s[pos - 4 .. pos], "http") and isUrlLeftBoundary(s, pos - 4)) {
                    const st = pos - 4;
                    if (matchHttpUrl(s[st..], 7)) |len| {
                        matched = .{ .start = st, .len = len, .prefix = .none };
                    }
                } else if (pos >= text_start + 5 and std.ascii.eqlIgnoreCase(s[pos - 5 .. pos], "https") and isUrlLeftBoundary(s, pos - 5)) {
                    const st = pos - 5;
                    if (matchHttpUrl(s[st..], 8)) |len| {
                        matched = .{ .start = st, .len = len, .prefix = .none };
                    }
                }
            } else if (pos >= text_start + 6 and std.ascii.eqlIgnoreCase(s[pos - 6 .. pos], "mailto") and isSchemeLeftBoundary(s, pos - 6)) {
                const st = pos - 6;
                if (matchEmailAt(s[pos + 1 ..], false)) |elen| {
                    matched = .{ .start = st, .len = 7 + elen, .prefix = .none };
                }
            } else if (pos >= text_start + 4 and std.ascii.eqlIgnoreCase(s[pos - 4 .. pos], "xmpp") and isSchemeLeftBoundary(s, pos - 4)) {
                const st = pos - 4;
                if (matchEmailAt(s[pos + 1 ..], true)) |elen| {
                    matched = .{ .start = st, .len = 5 + elen, .prefix = .none };
                }
            }
        } else if (c == '@') {
            // Bare email: scan backward from '@' over valid local-part chars (bounded by `text_start`).
            var st = pos;
            while (st > text_start and isEmailLocal(s[st - 1])) st -= 1;
            if (st < pos and isEmailLeftBoundary(s, st)) {
                if (matchEmailAt(s[st..], false)) |elen| {
                    matched = .{ .start = st, .len = elen, .prefix = .mailto };
                }
            }
        }

        if (matched) |m| {
            if (m.start > text_start) {
                try handler.text(.normal, s[text_start..m.start], subSpan(base_span, text_start, m.start));
            }
            const raw = s[m.start .. m.start + m.len];
            const href = switch (m.prefix) {
                .none => raw,
                .http => try std.fmt.allocPrint(arena, "http://{s}", .{raw}),
                .mailto => try std.fmt.allocPrint(arena, "mailto:{s}", .{raw}),
            };
            const sp = subSpan(base_span, m.start, m.start + m.len);
            const link_ev: ev.Span = .{ .link = .{ .href = href, .autolink = true } };
            try handler.enterSpan(link_ev, sp);
            try handler.text(.normal, raw, sp);
            try handler.leaveSpan(link_ev, sp);
            pos = m.start + m.len;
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

const DomainResult = union(enum) {
    ok: usize,
    fail: usize,
};

fn matchWww(s: []const u8) DomainResult {
    const dom_end = switch (scanDomain(s, 4, true)) {
        .ok => |e| e,
        .fail => |e| return .{ .fail = e },
    };
    const raw_end = scanUrlPath(s, dom_end);
    const trimmed = trimUrlEnd(s[0..raw_end]);
    if (trimmed <= 4) return .{ .fail = dom_end };
    return .{ .ok = trimmed };
}

fn matchHttpUrl(s: []const u8, after_scheme: usize) ?usize {
    const dom_end = switch (scanDomain(s, after_scheme, false)) {
        .ok => |e| e,
        .fail => return null,
    };
    const raw_end = scanUrlPath(s, dom_end);
    const trimmed = trimUrlEnd(s[0..raw_end]);
    if (trimmed <= after_scheme) return null;
    return trimmed;
}

/// Scans a GFM extended autolink domain starting at `s[start]`.
/// Enforces: valid domain chars (alnum, '-', '_', '.', UTF-8 >= 0x80), no empty segments,
/// at least one '.' if `require_dot`, and NO '_' in the last two dot-separated segments.
fn scanDomain(s: []const u8, start: usize, require_dot: bool) DomainResult {
    var i = start;
    var last_dot: usize = start;
    var prev_dot: usize = start;
    var dots: usize = 0;
    var seg_len: usize = 0;

    while (i < s.len) {
        const c = s[i];
        if (c == '.') {
            if (seg_len == 0) break;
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

    if (i == start or seg_len == 0) return .{ .fail = i };
    if (require_dot and dots == 0) return .{ .fail = i };

    if (std.mem.indexOfScalar(u8, s[last_dot..i], '_') != null) return .{ .fail = i };
    if (dots >= 1) {
        const second_last = s[prev_dot .. last_dot - 1];
        if (std.mem.indexOfScalar(u8, second_last, '_') != null) return .{ .fail = i };
    }

    return .{ .ok = i };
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
    // Count parentheses lazily once so stripping many trailing `)` stays O(n) instead of O(n^2).
    var parens_counted = false;
    var opens: usize = 0;
    var closes: usize = 0;
    while (end > 0) {
        const last = s[end - 1];
        switch (last) {
            '?', '!', '.', ',', ':', '*', '_', '~', '\'', '"' => {
                end -= 1;
                continue;
            },
            ')' => {
                if (!parens_counted) {
                    for (s[0..end]) |ch| {
                        if (ch == '(') opens += 1 else if (ch == ')') closes += 1;
                    }
                    parens_counted = true;
                }
                if (closes > opens) {
                    closes -= 1;
                    end -= 1;
                    continue;
                }
            },
            ';' => {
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

    const dom_start = i;
    var dots: usize = 0;
    var seg_len: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == '.') {
            if (seg_len == 0) break;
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
    if (i < s.len and s[i] == '@') return null;

    if (allow_xmpp_resource and i < s.len and s[i] == '/') {
        const rstart = i + 1;
        var j = rstart;
        while (j < s.len and (std.ascii.isAlphanumeric(s[j]) or s[j] == '@' or s[j] == '.' or s[j] == '_' or s[j] == '+' or s[j] == '-')) {
            j += 1;
        }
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
