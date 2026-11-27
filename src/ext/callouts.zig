//! Opt-in extension: GitHub alerts (`> [!NOTE]`) and Obsidian callouts (`> [!tip]+ Title`).

const std = @import("std");

pub const Header = struct {
    /// Type name (e.g. "NOTE", "warning", "tcolorbox").
    kind_name: []const u8,
    /// Optional `|key=val|...` suffix after type name (excluding leading `|`).
    attrs: []const u8 = "",
    /// Fold marker immediately after `]`: '+' (open), '-' (closed), or 0 (not foldable).
    foldable: u8 = 0,
    /// Byte offset inside the line where the optional custom title begins.
    title_start: usize,
    /// Byte offset inside the line where the optional custom title ends.
    title_end: usize,
};

/// Parses a callout header line `[!type|attrs][+-] optional title` from the first line
/// of a blockquote's first paragraph. Returns `null` if not a valid callout header.
pub fn parseHeader(line: []const u8) ?Header {
    if (line.len < 4 or line[0] != '[' or line[1] != '!') return null;
    const close = std.mem.indexOfScalar(u8, line, ']') orelse return null;
    if (close < 3) return null;

    const inner = line[2..close];
    const pipe = std.mem.indexOfScalar(u8, inner, '|');
    const name = if (pipe) |p| inner[0..p] else inner;
    const attrs = if (pipe) |p| inner[p + 1 ..] else "";
    if (name.len == 0) return null;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return null;
    }

    var rest_start = close + 1;
    var foldable: u8 = 0;
    if (rest_start < line.len and (line[rest_start] == '+' or line[rest_start] == '-')) {
        foldable = line[rest_start];
        rest_start += 1;
    }
    // Must be followed by EOL or whitespace before custom title.
    if (rest_start < line.len and line[rest_start] != ' ' and line[rest_start] != '\t') {
        return null;
    }
    var ts = rest_start;
    while (ts < line.len and (line[ts] == ' ' or line[ts] == '\t')) ts += 1;
    var te = line.len;
    while (te > ts and (line[te - 1] == ' ' or line[te - 1] == '\t')) te -= 1;

    return .{
        .kind_name = name,
        .attrs = attrs,
        .foldable = foldable,
        .title_start = ts,
        .title_end = te,
    };
}
