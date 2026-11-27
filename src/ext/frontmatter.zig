//! Opt-in extension: YAML (`---`) and TOML (`+++`) front matter extraction at document start.

const std = @import("std");
const ev = @import("../events.zig");

pub const Result = struct {
    kind: ev.FrontMatterKind,
    /// Raw bytes between the opening and closing fence lines (pointing into `src`).
    raw: []const u8,
    /// Source span of the entire front matter block (including fences).
    span: ev.SourceSpan,
    /// Byte offset in `src` where the Markdown body begins.
    body_start: usize,
};

/// Scans `src` for a leading YAML (`---` ... `---`/`...`) or TOML (`+++` ... `+++`)
/// front matter block. Optional UTF-8 BOM at byte 0 is skipped.
/// If an opening fence is found without a matching closing fence, records an `.unclosed`
/// diagnostic (if `diag != null`) and returns `null` so the input parses as normal Markdown.
pub fn scan(src: []const u8, diag: ?*ev.Diagnostics) ?Result {
    var start: usize = 0;
    if (std.mem.startsWith(u8, src, "\xEF\xBB\xBF")) start = 3;
    if (start + 3 > src.len) return null;

    const kind: ev.FrontMatterKind = if (std.mem.startsWith(u8, src[start..], "---"))
        .yaml
    else if (std.mem.startsWith(u8, src[start..], "+++"))
        .toml
    else
        return null;

    const fence = if (kind == .yaml) "---" else "+++";
    const first_nl = std.mem.indexOfScalarPos(u8, src, start, '\n') orelse return null;
    const first_line = std.mem.trimEnd(u8, src[start..first_nl], " \t\r");
    if (!std.mem.eql(u8, first_line, fence)) return null;

    const raw_start = first_nl + 1;
    var pos = raw_start;
    while (pos < src.len) {
        const nl = std.mem.indexOfScalarPos(u8, src, pos, '\n') orelse src.len;
        const line = std.mem.trimEnd(u8, src[pos..nl], " \t\r");
        const is_close = std.mem.eql(u8, line, fence) or
            (kind == .yaml and std.mem.eql(u8, line, "..."));
        if (is_close) {
            const body_start = if (nl < src.len) nl + 1 else src.len;
            return .{
                .kind = kind,
                .raw = src[raw_start..pos],
                .span = .{ .start = @intCast(start), .end = @intCast(body_start) },
                .body_start = body_start,
            };
        }
        if (nl >= src.len) break;
        pos = nl + 1;
    }

    if (diag) |d| {
        d.add(src, .unclosed, .{ .start = @intCast(start), .end = @intCast(first_nl) }, "Unclosed {s} front matter block", .{
            if (kind == .yaml) "YAML" else "TOML",
        });
    }
    return null;
}
