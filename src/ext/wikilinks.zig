//! Opt-in extension: Obsidian / Wikipedia-style wiki links (`[[target]]` and `[[target|label]]`).

const std = @import("std");

pub const WikiLink = struct {
    target: []const u8,
    label: []const u8,
    consumed: usize,
};

/// Matches `[[target]]` or `[[target|label]]` starting at `text[start] == '['`.
/// Uses `failed_pos` to guarantee O(n) worst-case time on unmatched `[[[[...`.
pub fn match(text: []const u8, start: usize, failed_pos: *usize) ?WikiLink {
    if (start + 4 > text.len or text[start] != '[' or text[start + 1] != '[') return null;
    if (failed_pos.* > start) return null;

    var i = start + 2;
    var pipe: ?usize = null;
    while (i + 1 < text.len) : (i += 1) {
        const c = text[i];
        if (c == '\n' or c == '\r' or c == '[') return null;
        if (c == '\\' and i + 1 < text.len) {
            i += 1;
            continue;
        }
        if (c == '|' and pipe == null) {
            pipe = i;
        } else if (c == ']' and text[i + 1] == ']') {
            const inner_start = start + 2;
            const inner_end = i;
            if (inner_end == inner_start) return null;
            if (pipe) |p| {
                const target = std.mem.trim(u8, text[inner_start..p], " \t");
                const label = std.mem.trim(u8, text[p + 1 .. inner_end], " \t");
                if (target.len == 0) return null;
                return .{
                    .target = target,
                    .label = if (label.len > 0) label else target,
                    .consumed = (i + 2) - start,
                };
            }
            const target = std.mem.trim(u8, text[inner_start..inner_end], " \t");
            if (target.len == 0) return null;
            return .{
                .target = target,
                .label = target,
                .consumed = (i + 2) - start,
            };
        }
    }
    failed_pos.* = text.len;
    return null;
}
