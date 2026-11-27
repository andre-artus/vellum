//! HTML5 named character references (all 2,125 semicolon-terminated entities from WHATWG)
//! and CommonMark numeric character references (`&#123;`, `&#x1F600;`).
//!
//! Pure Zig, zero C dependencies, binary search over a flat comptime byte table (~36 KB).

const std = @import("std");
const data = @import("entities_data.zig");

/// Looks up an HTML5 named entity without the leading `&` or trailing `;`.
/// Returns its UTF-8 replacement slice, or null if not a valid HTML5 entity.
pub fn lookupNamed(name: []const u8) ?[]const u8 {
    if (name.len < 2 or name.len > 31) return null;
    var lo: usize = 0;
    var hi: usize = data.entries.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const e = data.entries[mid];
        const ename = data.names[e.name_off..][0..e.name_len];
        switch (std.mem.order(u8, name, ename)) {
            .lt => hi = mid,
            .gt => lo = mid + 1,
            .eq => return data.values[e.val_off..][0..e.val_len],
        }
    }
    return null;
}

pub const Decoded = struct {
    /// Bytes consumed from the input starting at `&` (inclusive of trailing `;`).
    consumed: usize,
    /// Decoded UTF-8 bytes stored in the caller-supplied buffer.
    text: []const u8,
};

/// Decodes a CommonMark §2.5 entity or numeric character reference at the start of `src`
/// (which must begin with `'&'`). Writes UTF-8 output into `out` (at least 8 bytes) and
/// returns the slice and number of source bytes consumed, or null if not a valid reference.
pub fn decode(src: []const u8, out: *[8]u8) ?Decoded {
    if (src.len < 4 or src[0] != '&') return null;

    if (src[1] == '#') {
        if (src.len < 4) return null;
        if (src[2] == 'x' or src[2] == 'X') {
            // Hexadecimal: 1..6 hex digits followed by `;` (CommonMark 0.31.2 §2.5)
            var i: usize = 3;
            var val: u32 = 0;
            while (i < src.len and i < 9) : (i += 1) {
                const c = src[i];
                if (c == ';') break;
                const d = hexDigit(c) orelse return null;
                val = val * 16 + d;
            }
            const digits = i - 3;
            if (digits == 0 or digits > 6 or i >= src.len or src[i] != ';') return null;
            return encodeCodepoint(val, i + 1, out);
        } else {
            // Decimal: 1..7 digits followed by `;` (CommonMark 0.31.2 §2.5)
            var i: usize = 2;
            var val: u32 = 0;
            while (i < src.len and i < 9) : (i += 1) {
                const c = src[i];
                if (c == ';') break;
                if (c < '0' or c > '9') return null;
                val = val * 10 + (c - '0');
            }
            const digits = i - 2;
            if (digits == 0 or digits > 7 or i >= src.len or src[i] != ';') return null;
            return encodeCodepoint(val, i + 1, out);
        }
    }

    // Named entity: `&` + ASCII alphanumeric (2..31 chars) + `;`
    var i: usize = 1;
    while (i < src.len and i <= 32) : (i += 1) {
        const c = src[i];
        if (c == ';') break;
        if (!std.ascii.isAlphanumeric(c)) return null;
    }
    if (i >= src.len or src[i] != ';') return null;
    const val = lookupNamed(src[1..i]) orelse return null;
    @memcpy(out[0..val.len], val);
    return .{ .consumed = i + 1, .text = out[0..val.len] };
}

fn hexDigit(c: u8) ?u32 {
    if (c >= '0' and c <= '9') return c - '0';
    if (c >= 'a' and c <= 'f') return c - 'a' + 10;
    if (c >= 'A' and c <= 'F') return c - 'A' + 10;
    return null;
}

fn encodeCodepoint(raw: u32, consumed: usize, out: *[8]u8) Decoded {
    // CommonMark §2.5: 0, surrogates, and > U+10FFFF become U+FFFD.
    const cp: u21 = if (raw == 0 or raw > 0x10FFFF or (raw >= 0xD800 and raw <= 0xDFFF))
        0xFFFD
    else
        @intCast(raw);
    const n = std.unicode.utf8Encode(cp, out[0..4]) catch unreachable;
    return .{ .consumed = consumed, .text = out[0..n] };
}

test "named HTML5 entities (single and multi-codepoint)" {
    try std.testing.expectEqualStrings("&", lookupNamed("amp").?);
    try std.testing.expectEqualStrings("<", lookupNamed("lt").?);
    try std.testing.expectEqualStrings("\u{00A0}", lookupNamed("nbsp").?);
    try std.testing.expectEqualStrings("\u{00A9}", lookupNamed("copy").?);
    try std.testing.expectEqualStrings("\u{2260}", lookupNamed("ne").?);
    // Multi-codepoint entity: &NotEqualTilde; = U+2242 U+0338
    try std.testing.expectEqualStrings("\u{2242}\u{0338}", lookupNamed("NotEqualTilde").?);
    try std.testing.expectEqual(@as(?[]const u8, null), lookupNamed("notanentity"));
}

test "CommonMark numeric character references and edge cases" {
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("#", decode("&#35;", &buf).?.text);
    try std.testing.expectEqualStrings("\u{00E4}", decode("&#228;", &buf).?.text);
    try std.testing.expectEqualStrings("\u{1F600}", decode("&#x1F600;", &buf).?.text);
    try std.testing.expectEqualStrings("\u{FFFD}", decode("&#0;", &buf).?.text);
    try std.testing.expectEqualStrings("\u{FFFD}", decode("&#xD800;", &buf).?.text);
    try std.testing.expectEqualStrings("\u{FFFD}", decode("&#9999999;", &buf).?.text);
    // Too many digits (8 decimal, 7 hex) are rejected per CommonMark 0.31.2 §2.5
    try std.testing.expectEqual(@as(?Decoded, null), decode("&#12345678;", &buf));
    try std.testing.expectEqual(@as(?Decoded, null), decode("&#x1234567;", &buf));
    try std.testing.expectEqual(@as(?Decoded, null), decode("&amp", &buf));
}
