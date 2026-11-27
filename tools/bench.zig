//! Throughput & O(n) scaling benchmark for `vellum`.
//!
//! Usage:
//!   zig build bench -Doptimize=ReleaseFast
//!   zig build bench -Doptimize=ReleaseFast -- path/to/file.md

const std = @import("std");
const vellum = @import("vellum");

const NullHandler = struct {
    blocks: usize = 0,
    spans: usize = 0,
    text_bytes: usize = 0,

    pub fn enterBlock(self: *NullHandler, _: vellum.Block, _: vellum.SourceSpan) !void {
        self.blocks += 1;
    }
    pub fn leaveBlock(_: *NullHandler, _: vellum.Block, _: vellum.SourceSpan) !void {}
    pub fn enterSpan(self: *NullHandler, _: vellum.Span, _: vellum.SourceSpan) !void {
        self.spans += 1;
    }
    pub fn leaveSpan(_: *NullHandler, _: vellum.Span, _: vellum.SourceSpan) !void {}
    pub fn text(self: *NullHandler, _: vellum.TextKind, content: []const u8, _: vellum.SourceSpan) !void {
        self.text_bytes += content.len;
    }
};

fn nowNs(io: std.Io) i96 {
    return std.Io.Clock.awake.now(io).nanoseconds;
}

fn benchInput(
    gpa: std.mem.Allocator,
    io: std.Io,
    out: anytype,
    name: []const u8,
    src: []const u8,
    ext: vellum.Extensions,
    iters: usize,
) !void {
    // Warmup
    var warm: NullHandler = .{};
    try vellum.parse(gpa, src, .{ .extensions = ext }, &warm);

    var best_ns: i96 = std.math.maxInt(i96);
    var total_ns: i96 = 0;
    for (0..iters) |_| {
        var h: NullHandler = .{};
        const t0 = nowNs(io);
        try vellum.parse(gpa, src, .{ .extensions = ext }, &h);
        const dt = nowNs(io) - t0;
        if (dt < best_ns) best_ns = dt;
        total_ns += dt;
    }
    const avg_ms = @as(f64, @floatFromInt(total_ns)) / @as(f64, @floatFromInt(iters)) / 1e6;
    const best_ms = @as(f64, @floatFromInt(best_ns)) / 1e6;
    const mb_s = (@as(f64, @floatFromInt(src.len)) / (1024.0 * 1024.0)) / (best_ms / 1000.0);
    try out.print("{s:<28} {d:>9} B  best={d:>7.3} ms  avg={d:>7.3} ms  {d:>7.1} MB/s  (blocks={d} spans={d})\n", .{
        name, src.len, best_ms, avg_ms, mb_s, warm.blocks, warm.spans,
    });
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var stdout_buf: [8192]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_writer.interface;

    // 1. Optional user-supplied file(s)
    for (args[1..]) |path| {
        const data = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024 * 1024));
        defer gpa.free(data);
        const iters: usize = if (data.len > 500_000) 10 else 50;
        try benchInput(gpa, io, out, std.fs.path.basename(path), data, .github_mdview, iters);
    }

    // 2. Synthetic mixed Markdown (~1 MB)
    const sample_chunk =
        \\# Section Heading with *emphasis* and `code`
        \\
        \\Here is a paragraph with **bold**, _italic_, ~~strike~~, a [link](https://example.com/a/b "Title"),
        \\an autolink www.github.com, an entity &mdash; &copy;, and inline math $E = mc^2$.
        \\
        \\- [x] First task item with **nested _formatting_**
        \\- [ ] Second task item
        \\  1. Ordered sub-item
        \\  2. Another sub-item
        \\
        \\| Column A | Column B | Column C |
        \\| :--- | :---: | ---: |
        \\| alpha | `beta` | 123 |
        \\| gamma | **delta** | 456 |
        \\
        \\> [!NOTE] Callout Title
        \\> Callout paragraph inside blockquote.
        \\
        \\```zig
        \\pub fn add(a: i32, b: i32) i32 {
        \\    return a + b;
        \\}
        \\```
        \\
        \\
    ;
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(gpa);
    while (big.items.len < 1024 * 1024) try big.appendSlice(gpa, sample_chunk);
    try benchInput(gpa, io, out, "synthetic 1MB (GFM+ext)", big.items, .github_mdview, 15);
    try benchInput(gpa, io, out, "synthetic 1MB (CommonMark)", big.items, .commonmark, 15);

    // 3. Pathological O(n) scaling check (10k vs 40k -> ratio should be ~4x, not 16x!)
    const patho_patterns = [_]struct { label: []const u8, rep: []const u8 }{
        .{ .label = "patho '*a '", .rep = "*a " },
        .{ .label = "patho '[[[['", .rep = "[[[[" },
        .{ .label = "patho '`a '", .rep = "`a " },
    };
    var pbuf: std.ArrayList(u8) = .empty;
    defer pbuf.deinit(gpa);
    for (patho_patterns) |pat| {
        for ([_]usize{ 10_000, 40_000 }) |n| {
            pbuf.clearRetainingCapacity();
            for (0..n) |_| try pbuf.appendSlice(gpa, pat.rep);
            var label_buf: [64]u8 = undefined;
            const lbl = std.fmt.bufPrint(&label_buf, "{s} x{d}", .{ pat.label, n }) catch unreachable;
            try benchInput(gpa, io, out, lbl, pbuf.items, .commonmark, 10);
        }
    }

    try out.flush();
}
