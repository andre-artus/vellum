//! Opt-in extension: Pandoc raw LaTeX blocks (`\begin{env}...\end{env}`, `tcolorbox`,
//! `tikzpicture`, and standalone page-break commands like `\newpage`).

const std = @import("std");
const ev = @import("../events.zig");

const math_envs = [_][]const u8{
    "equation", "align", "gather", "multline", "eqnarray", "displaymath", "math", "flalign", "alignat",
};

const page_commands = [_][]const u8{
    "newpage", "clearpage", "cleardoublepage", "pagebreak",
};

/// Returns the environment name if `rest` starts with `\begin{name}` (alphanumeric + `*`).
pub fn matchEnvStart(rest: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, rest, "\\begin{")) return null;
    const close = std.mem.indexOfScalarPos(u8, rest, 7, '}') orelse return null;
    const name = rest[7..close];
    if (name.len == 0 or name.len > 64) return null;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '*') return null;
    }
    return name;
}

pub fn classifyEnv(name: []const u8) ev.RawLatexKind {
    if (std.mem.eql(u8, name, "tcolorbox")) return .tcolorbox;
    if (std.mem.eql(u8, name, "tikzpicture")) return .tikz;
    const base = std.mem.trimEnd(u8, name, "*");
    for (math_envs) |m| {
        if (std.mem.eql(u8, base, m)) return .math_env;
    }
    return .other;
}

/// True when `rest` is a lone page command (`\newpage`, `\clearpage`, `\cleardoublepage`,
/// `\pagebreak`, optionally followed by `[...]`).
pub fn isPageCommandLine(rest: []const u8) bool {
    const s = std.mem.trimEnd(u8, rest, " \t\r");
    if (s.len < 2 or s[0] != '\\') return false;
    for (page_commands) |cmd| {
        if (std.mem.startsWith(u8, s[1..], cmd)) {
            const tail = s[1 + cmd.len ..];
            // Require a closed `[...]` optional argument so malformed text like `\pagebreak[foo` is not consumed.
            if (tail.len == 0 or (tail.len >= 2 and tail[0] == '[' and tail[tail.len - 1] == ']')) return true;
        }
    }
    return false;
}

/// Scans `src[start..]` to verify that a matching `\end{env}` exists (accounting for nesting).
pub fn hasMatchingEnvEnd(src: []const u8, start: usize, name: []const u8) bool {
    var begin_buf: [80]u8 = undefined;
    var end_buf: [80]u8 = undefined;
    const begin_tag = std.fmt.bufPrint(&begin_buf, "\\begin{{{s}}}", .{name}) catch return false;
    const end_tag = std.fmt.bufPrint(&end_buf, "\\end{{{s}}}", .{name}) catch return false;

    var depth: usize = 0;
    var pos = start;
    while (pos < src.len) {
        // Support LF, CRLF, and lone CR line endings consistently with blocks.zig.
        const nl = std.mem.indexOfAnyPos(u8, src, pos, "\n\r") orelse src.len;
        const line = src[pos..nl];
        depth += std.mem.count(u8, line, begin_tag);
        const ends = std.mem.count(u8, line, end_tag);
        if (ends >= depth and depth > 0) return true;
        depth -= ends;
        if (nl >= src.len) break;
        pos = if (src[nl] == '\r' and nl + 1 < src.len and src[nl + 1] == '\n') nl + 2 else nl + 1;
    }
    return false;
}

/// Counts net nesting delta (`+count(\begin{env}) - count(\end{env})`) on a single line.
pub fn envLineDelta(line: []const u8, name: []const u8) struct { begins: usize, ends: usize } {
    var begin_buf: [80]u8 = undefined;
    var end_buf: [80]u8 = undefined;
    const begin_tag = std.fmt.bufPrint(&begin_buf, "\\begin{{{s}}}", .{name}) catch return .{ .begins = 0, .ends = 0 };
    const end_tag = std.fmt.bufPrint(&end_buf, "\\end{{{s}}}", .{name}) catch return .{ .begins = 0, .ends = 0 };
    return .{
        .begins = std.mem.count(u8, line, begin_tag),
        .ends = std.mem.count(u8, line, end_tag),
    };
}

pub const TcolorboxHeader = struct {
    title: []const u8 = "",
    colback: []const u8 = "",
    colframe: []const u8 = "",
    /// Text remaining on the opening line after `\begin{tcolorbox}[...]`.
    rest: []const u8 = "",
};

/// Parses `\begin{tcolorbox}[title=..., colback=..., colframe=...] rest`.
pub fn parseTcolorboxHeader(first_line: []const u8) TcolorboxHeader {
    var out: TcolorboxHeader = .{};
    const prefix = "\\begin{tcolorbox}";
    const start = std.mem.indexOf(u8, first_line, prefix) orelse return out;
    var rest = first_line[start + prefix.len ..];
    if (rest.len > 0 and rest[0] == '[') {
        // Clamp unclosed `[` to `rest.len` (not `rest.len - 1`, which panics on "[" and drops the last byte).
        const close = findClosingBracket(rest) orelse rest.len;
        var it = OptionIterator{ .s = rest[1..close] };
        while (it.next()) |kv| {
            if (std.mem.eql(u8, kv.key, "title")) out.title = kv.value;
            if (std.mem.eql(u8, kv.key, "colback")) out.colback = kv.value;
            if (std.mem.eql(u8, kv.key, "colframe")) out.colframe = kv.value;
        }
        rest = if (close < rest.len) rest[close + 1 ..] else "";
    }
    out.rest = std.mem.trim(u8, rest, " \t\r");
    return out;
}

fn findClosingBracket(s: []const u8) ?usize {
    var brace_depth: usize = 0;
    for (s[1..], 1..) |c, i| {
        switch (c) {
            '{' => brace_depth += 1,
            '}' => brace_depth -|= 1,
            ']' => if (brace_depth == 0) return i,
            else => {},
        }
    }
    return null;
}

const OptionIterator = struct {
    s: []const u8,
    pos: usize = 0,

    fn next(it: *OptionIterator) ?struct { key: []const u8, value: []const u8 } {
        while (it.pos < it.s.len) {
            var depth: usize = 0;
            const start = it.pos;
            while (it.pos < it.s.len) : (it.pos += 1) {
                switch (it.s[it.pos]) {
                    '{' => depth += 1,
                    '}' => depth -|= 1,
                    ',' => if (depth == 0) break,
                    else => {},
                }
            }
            const item = std.mem.trim(u8, it.s[start..it.pos], " \t");
            if (it.pos < it.s.len) it.pos += 1;
            const eq = std.mem.indexOfScalar(u8, item, '=') orelse continue;
            var v = std.mem.trim(u8, item[eq + 1 ..], " \t");
            if (v.len >= 2 and v[0] == '{' and v[v.len - 1] == '}') v = v[1 .. v.len - 1];
            return .{ .key = std.mem.trim(u8, item[0..eq], " \t"), .value = v };
        }
        return null;
    }
};
