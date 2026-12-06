//! Spec-compliant HTML renderer consuming `vellum` push events.
//!
//! Drives the CommonMark 0.31.2 and GFM conformance suites and is also exported for callers
//! that want Markdown -> HTML directly.

const std = @import("std");
const ev = @import("events.zig");

pub const Renderer = struct {
    gpa: std.mem.Allocator,
    out: std.ArrayList(u8) = .empty,
    /// Tight list stack: paragraphs directly inside a tight list item omit `<p>`/`</p>`.
    tight_stack: std.ArrayList(bool) = .empty,
    /// Inside an `<img>` span: render child text/code/entities as alt text only (no HTML tags).
    img_depth: u32 = 0,
    tagfilter: bool = false,
    /// Pending GFM task list checkbox to emit at start of first paragraph (loose) or right after `<li>` (tight).
    pending_task: ?bool = null,
    /// Footnote section open state (`<section class="footnotes" data-footnotes><ol>`).
    footnotes_open: bool = false,

    pub fn init(gpa: std.mem.Allocator, tagfilter: bool) Renderer {
        return .{ .gpa = gpa, .tagfilter = tagfilter };
    }

    pub fn deinit(self: *Renderer) void {
        self.out.deinit(self.gpa);
        self.tight_stack.deinit(self.gpa);
    }

    pub fn toOwnedSlice(self: *Renderer) ![]u8 {
        return self.out.toOwnedSlice(self.gpa);
    }

    fn write(self: *Renderer, s: []const u8) !void {
        try self.out.appendSlice(self.gpa, s);
    }

    fn writeByte(self: *Renderer, b: u8) !void {
        try self.out.append(self.gpa, b);
    }

    fn ensureNewline(self: *Renderer) !void {
        if (self.out.items.len > 0 and self.out.items[self.out.items.len - 1] != '\n')
            try self.writeByte('\n');
    }

    fn inTightList(self: *const Renderer) bool {
        return self.tight_stack.items.len > 0 and self.tight_stack.items[self.tight_stack.items.len - 1];
    }

    pub fn enterBlock(self: *Renderer, block: ev.Block, _: ev.SourceSpan) !void {
        switch (block) {
            .document, .front_matter => {},
            .block_quote => {
                try self.ensureNewline();
                try self.write("<blockquote>\n");
                try self.tight_stack.append(self.gpa, false);
            },
            .callout => |c| {
                try self.ensureNewline();
                try self.write("<blockquote class=\"callout\" data-callout=\"");
                try self.writeEscaped(c.kind_name);
                try self.write("\">\n");
                try self.tight_stack.append(self.gpa, false);
            },
            .callout_title => {
                try self.ensureNewline();
                try self.write("<div class=\"callout-title\">");
            },
            .list => |l| {
                try self.ensureNewline();
                if (l.kind == .bullet) {
                    try self.write("<ul>\n");
                } else if (l.start == 1) {
                    try self.write("<ol>\n");
                } else {
                    var buf: [32]u8 = undefined;
                    const s = std.fmt.bufPrint(&buf, "<ol start=\"{d}\">\n", .{l.start}) catch unreachable;
                    try self.write(s);
                }
                try self.tight_stack.append(self.gpa, l.tight);
            },
            .list_item => |li| {
                try self.ensureNewline();
                try self.write("<li>");
                if (li.is_task) {
                    if (self.inTightList()) {
                        try self.writeTaskCheckbox(li.checked);
                    } else {
                        self.pending_task = li.checked;
                    }
                }
            },
            .thematic_break => {
                try self.ensureNewline();
                try self.write("<hr />\n");
            },
            .heading => |h| {
                try self.ensureNewline();
                var buf: [16]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "<h{d}", .{h.level}) catch unreachable;
                try self.write(s);
                if (h.id.len > 0) {
                    try self.write(" id=\"");
                    try self.writeEscaped(h.id);
                    try self.writeByte('"');
                }
                try self.writeByte('>');
            },
            .code_block => |cb| {
                try self.ensureNewline();
                if (cb.lang.len > 0) {
                    try self.write("<pre><code class=\"language-");
                    try self.writeEscaped(cb.lang);
                    try self.write("\">");
                } else {
                    try self.write("<pre><code>");
                }
            },
            .html_block => try self.ensureNewline(),
            .paragraph => {
                if (!self.inTightList()) {
                    try self.ensureNewline();
                    try self.write("<p>");
                }
                if (self.pending_task) |checked| {
                    self.pending_task = null;
                    try self.writeTaskCheckbox(checked);
                }
            },
            .math_block => {
                try self.ensureNewline();
                try self.write("<div class=\"math-display\">");
            },
            .raw_latex => {
                try self.ensureNewline();
                try self.write("<div class=\"raw-latex\">");
            },
            .table => {
                try self.ensureNewline();
                try self.write("<table>\n");
            },
            .table_head => try self.write("<thead>\n"),
            .table_body => try self.write("<tbody>\n"),
            .table_row => try self.write("<tr>\n"),
            .table_cell => |cell| {
                try self.write(if (cell.header) "<th" else "<td");
                switch (cell.alignment) {
                    .default => {},
                    .left => try self.write(" align=\"left\""),
                    .center => try self.write(" align=\"center\""),
                    .right => try self.write(" align=\"right\""),
                }
                try self.writeByte('>');
            },
            .footnote_def => |fd| {
                if (!self.footnotes_open) {
                    try self.ensureNewline();
                    try self.write("<section class=\"footnotes\" data-footnotes>\n<ol>\n");
                    self.footnotes_open = true;
                }
                try self.ensureNewline();
                try self.write("<li id=\"fn-");
                try self.writeHref(fd.label);
                try self.write("\">\n");
                try self.tight_stack.append(self.gpa, false);
            },
            .anchor => |an| {
                try self.ensureNewline();
                try self.write("<a id=\"");
                try self.writeEscaped(an.id);
                try self.write("\"></a>\n");
            },
        }
    }

    pub fn leaveBlock(self: *Renderer, block: ev.Block, _: ev.SourceSpan) !void {
        switch (block) {
            .document => {
                if (self.footnotes_open) {
                    try self.ensureNewline();
                    try self.write("</ol>\n</section>\n");
                    self.footnotes_open = false;
                }
            },
            .front_matter, .thematic_break, .anchor => {},
            .callout_title => try self.write("</div>\n"),
            .block_quote, .callout => {
                if (self.tight_stack.items.len > 0) _ = self.tight_stack.pop();
                try self.ensureNewline();
                try self.write("</blockquote>\n");
            },
            .list => |l| {
                if (self.tight_stack.items.len > 0) _ = self.tight_stack.pop();
                try self.ensureNewline();
                try self.write(if (l.kind == .bullet) "</ul>\n" else "</ol>\n");
            },
            .list_item => try self.write("</li>\n"),
            .heading => |h| {
                var buf: [8]u8 = undefined;
                const s = std.fmt.bufPrint(&buf, "</h{d}>\n", .{h.level}) catch unreachable;
                try self.write(s);
            },
            .code_block => try self.write("</code></pre>\n"),
            .html_block => try self.ensureNewline(),
            .paragraph => {
                if (!self.inTightList()) try self.write("</p>\n");
            },
            .math_block, .raw_latex => try self.write("</div>\n"),
            .table => try self.write("</table>\n"),
            .table_head => try self.write("</thead>\n"),
            .table_body => try self.write("</tbody>\n"),
            .table_row => try self.write("</tr>\n"),
            .table_cell => |cell| try self.write(if (cell.header) "</th>\n" else "</td>\n"),
            .footnote_def => |fd| {
                if (self.tight_stack.items.len > 0) _ = self.tight_stack.pop();
                // GFM convention: if last emitted block inside footnote was `</p>\n`, place backrefs
                // inside that closing `</p>` preceded by a space; otherwise emit on their own line.
                const ends_p = std.mem.endsWith(u8, self.out.items, "</p>\n");
                if (ends_p) {
                    self.out.items.len -= "</p>\n".len;
                    try self.writeByte(' ');
                } else {
                    try self.ensureNewline();
                }
                var k: u32 = 1;
                while (k <= fd.ref_count) : (k += 1) {
                    if (k > 1) try self.writeByte(' ');
                    try self.write("<a href=\"#fnref-");
                    try self.writeHref(fd.label);
                    if (k > 1) {
                        var kb: [16]u8 = undefined;
                        try self.write(std.fmt.bufPrint(&kb, "-{d}", .{k}) catch unreachable);
                    }
                    try self.write("\" class=\"footnote-backref\" data-footnote-backref data-footnote-backref-idx=\"");
                    var ib: [32]u8 = undefined;
                    const idx_s = if (k > 1)
                        std.fmt.bufPrint(&ib, "{d}-{d}", .{ fd.index, k }) catch unreachable
                    else
                        std.fmt.bufPrint(&ib, "{d}", .{fd.index}) catch unreachable;
                    try self.write(idx_s);
                    try self.write("\" aria-label=\"Back to reference ");
                    try self.write(idx_s);
                    try self.write("\">\u{21A9}");
                    if (k > 1) {
                        var sb: [48]u8 = undefined;
                        try self.write(std.fmt.bufPrint(&sb, "<sup class=\"footnote-ref\">{d}</sup>", .{k}) catch unreachable);
                    }
                    try self.write("</a>");
                }
                if (ends_p) {
                    try self.write("</p>\n");
                } else {
                    try self.writeByte('\n');
                }
                try self.write("</li>\n");
            },
        }
    }

    pub fn enterSpan(self: *Renderer, span: ev.Span, _: ev.SourceSpan) !void {
        if (self.img_depth > 0) {
            if (span == .image) self.img_depth += 1;
            return;
        }
        switch (span) {
            .emphasis => try self.write("<em>"),
            .strong => try self.write("<strong>"),
            .strikethrough => try self.write("<del>"),
            .code => try self.write("<code>"),
            .link => |l| {
                try self.write("<a href=\"");
                try self.writeHref(l.href);
                try self.writeByte('"');
                if (l.title.len > 0) {
                    try self.write(" title=\"");
                    try self.writeEscaped(l.title);
                    try self.writeByte('"');
                }
                try self.writeByte('>');
            },
            .image => |im| {
                try self.write("<img src=\"");
                try self.writeHref(im.src);
                try self.write("\" alt=\"");
                self.img_depth = 1;
            },
            .wikilink => |wl| {
                try self.write("<a class=\"wikilink\" href=\"");
                try self.writeHref(wl.target);
                try self.write("\">");
            },
            .math_inline => try self.write("<span class=\"math-inline\">"),
            .math_display => try self.write("<span class=\"math-display\">"),
            .footnote_ref => |fr| {
                try self.write("<sup class=\"footnote-ref\"><a href=\"#fn-");
                try self.writeHref(fr.label);
                try self.write("\" id=\"fnref-");
                try self.writeHref(fr.label);
                if (fr.ref_num > 1) {
                    var rb: [16]u8 = undefined;
                    try self.write(std.fmt.bufPrint(&rb, "-{d}", .{fr.ref_num}) catch unreachable);
                }
                // Widen buffer so footnote indices >= 100 do not overflow the 32-byte format string.
                var ib: [48]u8 = undefined;
                const s = std.fmt.bufPrint(&ib, "\" data-footnote-ref>{d}</a></sup>", .{fr.index}) catch unreachable;
                try self.write(s);
            },
            .anchor => |an| {
                try self.write(if (an.bracketed) "<span id=\"" else "<a id=\"");
                try self.writeEscaped(an.id);
                try self.write(if (an.bracketed) "\">" else "\"></a>");
            },
        }
    }

    pub fn leaveSpan(self: *Renderer, span: ev.Span, _: ev.SourceSpan) !void {
        if (self.img_depth > 0) {
            if (span == .image) {
                self.img_depth -= 1;
                if (self.img_depth == 0) {
                    const im = span.image;
                    try self.writeByte('"');
                    if (im.title.len > 0) {
                        try self.write(" title=\"");
                        try self.writeEscaped(im.title);
                        try self.writeByte('"');
                    }
                    try self.write(" />");
                }
            }
            return;
        }
        switch (span) {
            .emphasis => try self.write("</em>"),
            .strong => try self.write("</strong>"),
            .strikethrough => try self.write("</del>"),
            .code => try self.write("</code>"),
            .link, .wikilink => try self.write("</a>"),
            .image, .footnote_ref => {},
            .math_inline, .math_display => try self.write("</span>"),
            .anchor => |an| if (an.bracketed) try self.write("</span>"),
        }
    }

    pub fn text(self: *Renderer, kind: ev.TextKind, content: []const u8, _: ev.SourceSpan) !void {
        if (self.img_depth > 0) {
            switch (kind) {
                .soft_break, .hard_break => try self.writeByte('\n'),
                .html => {},
                else => try self.writeEscaped(content),
            }
            return;
        }
        switch (kind) {
            .soft_break => try self.writeByte('\n'),
            .hard_break => try self.write("<br />\n"),
            .html => if (self.tagfilter) try self.writeTagFiltered(content) else try self.write(content),
            .normal, .code, .math, .entity => try self.writeEscaped(content),
        }
    }

    fn writeTaskCheckbox(self: *Renderer, checked: bool) !void {
        try self.write(if (checked)
            "<input type=\"checkbox\" checked=\"\" disabled=\"\" /> "
        else
            "<input type=\"checkbox\" disabled=\"\" /> ");
    }

    fn writeEscaped(self: *Renderer, s: []const u8) !void {
        var start: usize = 0;
        for (s, 0..) |c, i| {
            const rep: ?[]const u8 = switch (c) {
                '&' => "&amp;",
                '<' => "&lt;",
                '>' => "&gt;",
                '"' => "&quot;",
                else => null,
            };
            if (rep) |r| {
                if (i > start) try self.write(s[start..i]);
                try self.write(r);
                start = i + 1;
            }
        }
        if (start < s.len) try self.write(s[start..]);
    }

    /// CommonMark href/src percent-encoding + HTML attribute escaping.
    fn writeHref(self: *Renderer, s: []const u8) !void {
        const hex = "0123456789ABCDEF";
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            const c = s[i];
            if (c == '&') {
                try self.write("&amp;");
            } else if (c == '%') {
                if (i + 2 < s.len and isHex(s[i + 1]) and isHex(s[i + 2])) {
                    try self.write(s[i .. i + 3]);
                    i += 2;
                } else {
                    try self.write("%25");
                }
            } else if (isUrlSafe(c)) {
                try self.writeByte(c);
            } else {
                try self.write(&.{ '%', hex[c >> 4], hex[c & 0xF] });
            }
        }
    }

    /// GFM §6.11 disallowed raw HTML tag filter.
    fn writeTagFiltered(self: *Renderer, s: []const u8) !void {
        const banned = [_][]const u8{
            "title", "textarea", "style", "xmp", "iframe", "noembed", "noframes", "script", "plaintext",
        };
        var i: usize = 0;
        var start: usize = 0;
        while (i < s.len) : (i += 1) {
            if (s[i] != '<') continue;
            var j = i + 1;
            if (j < s.len and s[j] == '/') j += 1;
            const name_start = j;
            while (j < s.len and std.ascii.isAlphabetic(s[j])) j += 1;
            const name = s[name_start..j];
            if (name.len > 0 and (j == s.len or s[j] == '>' or s[j] == '/' or std.ascii.isWhitespace(s[j]))) {
                var hit = false;
                for (banned) |b| if (std.ascii.eqlIgnoreCase(name, b)) {
                    hit = true;
                    break;
                };
                if (hit) {
                    if (i > start) try self.write(s[start..i]);
                    try self.write("&lt;");
                    start = i + 1;
                }
            }
        }
        if (start < s.len) try self.write(s[start..]);
    }
};

fn isHex(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

fn isUrlSafe(c: u8) bool {
    if (std.ascii.isAlphanumeric(c)) return true;
    return switch (c) {
        '-', '_', '.', '~', '!', '*', '\'', '(', ')', ';', ':', '@', '=', '+', '$', ',', '/', '?', '#' => true,
        else => false,
    };
}
