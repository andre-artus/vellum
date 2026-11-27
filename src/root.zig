//! vellum: a fast, pure-Zig Markdown parser (CommonMark 0.31.2 + GFM + opt-in extensions).
//!
//! Streaming push-event API (zero intermediate inline AST allocations):
//!
//!     try vellum.parse(gpa, src, .{ .extensions = .gfm }, &my_handler);
//!
//! Built-in consumers:
//!
//!     const html = try vellum.renderHtml(gpa, src, .{ .extensions = .commonmark });
//!     var doc = try vellum.parseAst(gpa, src, .{ .extensions = .gfm });

const std = @import("std");

pub const events = @import("events.zig");
pub const entities = @import("entities.zig");
pub const html = @import("html.zig");
pub const ast = @import("ast.zig");

pub const SourceSpan = events.SourceSpan;
pub const Extensions = events.Extensions;
pub const Options = events.Options;
pub const Align = events.Align;
pub const ListKind = events.ListKind;
pub const FrontMatterKind = events.FrontMatterKind;
pub const RawLatexKind = events.RawLatexKind;
pub const Block = events.Block;
pub const Span = events.Span;
pub const TextKind = events.TextKind;
pub const Diagnostic = events.Diagnostic;
pub const Diagnostics = events.Diagnostics;

/// Parses `src` and pushes block, span, and text events to `handler`.
/// `handler` must provide:
///   - `enterBlock(self, block: Block, span: SourceSpan) !void`
///   - `leaveBlock(self, block: Block, span: SourceSpan) !void`
///   - `enterSpan(self, span: Span, src_span: SourceSpan) !void`
///   - `leaveSpan(self, span: Span, src_span: SourceSpan) !void`
///   - `text(self, kind: TextKind, content: []const u8, span: SourceSpan) !void`
pub fn parse(gpa: std.mem.Allocator, src: []const u8, options: Options, handler: anytype) !void {
    _ = gpa;
    _ = options;
    const full: SourceSpan = .{ .start = 0, .end = @intCast(src.len) };
    try handler.enterBlock(.document, full);
    // Milestone 1 skeleton: emit non-empty input as a single paragraph until blocks/inlines land.
    const trimmed = std.mem.trim(u8, src, " \t\r\n");
    if (trimmed.len > 0) {
        const s: u32 = @intCast(@intFromPtr(trimmed.ptr) - @intFromPtr(src.ptr));
        const sp: SourceSpan = .{ .start = s, .end = s + @as(u32, @intCast(trimmed.len)) };
        try handler.enterBlock(.paragraph, sp);
        try handler.text(.normal, trimmed, sp);
        try handler.leaveBlock(.paragraph, sp);
    }
    try handler.leaveBlock(.document, full);
}

/// Renders Markdown `src` to HTML (caller owns the returned slice).
pub fn renderHtml(gpa: std.mem.Allocator, src: []const u8, options: Options) ![]u8 {
    var r = html.Renderer.init(gpa, options.extensions.tagfilter);
    errdefer r.deinit();
    try parse(gpa, src, options, &r);
    const out = try r.toOwnedSlice();
    r.deinit();
    return out;
}

/// Parses Markdown `src` into an owned flat-arena AST.
pub fn parseAst(gpa: std.mem.Allocator, src: []const u8, options: Options) !ast.Document {
    var b = ast.Builder.init(gpa);
    errdefer b.deinitOnError();
    try parse(gpa, src, options, &b);
    return b.finish();
}

test {
    _ = events;
    _ = entities;
    _ = html;
    _ = ast;
}

test "skeleton smoke: renderHtml and parseAst" {
    const gpa = std.testing.allocator;
    const out = try renderHtml(gpa, "Hello & <world>", .{});
    defer gpa.free(out);
    try std.testing.expectEqualStrings("<p>Hello &amp; &lt;world&gt;</p>\n", out);

    var doc = try parseAst(gpa, "Hello", .{});
    defer doc.deinit();
    try std.testing.expectEqual(@as(usize, 3), doc.nodes.items.len);
}
