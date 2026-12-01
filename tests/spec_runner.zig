//! Runs the official CommonMark 0.31.2 JSON spec suite (652 cases) and GFM extensions
//! test suite (`extensions.txt`), reporting per-section pass/fail counts.
//!
//! Usage:
//!   zig build spec
//!   zig build spec -- --section "Emphasis" --verbose
//!   zig build spec -- --example 42

const std = @import("std");
const vellum = @import("vellum");

const CmCase = struct {
    markdown: []const u8,
    html: []const u8,
    example: u32,
    section: []const u8,
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) {
        std.debug.print("usage: vellum-spec <commonmark.json> <gfm-extensions.txt> [--section NAME] [--example N] [--verbose] [--gfm-only]\n", .{});
        return;
    }

    const cm_path = args[1];
    const gfm_path = args[2];
    var filter_section: ?[]const u8 = null;
    var filter_example: ?u32 = null;
    var verbose = false;
    var gfm_only = false;
    var max_fail_print: usize = 15;

    var ai: usize = 3;
    while (ai < args.len) : (ai += 1) {
        if (std.mem.eql(u8, args[ai], "--section") and ai + 1 < args.len) {
            ai += 1;
            filter_section = args[ai];
        } else if (std.mem.eql(u8, args[ai], "--example") and ai + 1 < args.len) {
            ai += 1;
            filter_example = try std.fmt.parseInt(u32, args[ai], 10);
        } else if (std.mem.eql(u8, args[ai], "--verbose") or std.mem.eql(u8, args[ai], "-v")) {
            verbose = true;
            max_fail_print = 1000;
        } else if (std.mem.eql(u8, args[ai], "--gfm-only")) {
            gfm_only = true;
        }
    }

    var stdout_buf: [8192]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_writer.interface;

    if (!gfm_only) {
        const cm_bytes = try std.Io.Dir.cwd().readFileAlloc(io, cm_path, gpa, .limited(8 * 1024 * 1024));
        defer gpa.free(cm_bytes);

        const parsed = try std.json.parseFromSlice([]CmCase, gpa, cm_bytes, .{ .ignore_unknown_fields = true });
        defer parsed.deinit();

        var total: u32 = 0;
        var passed: u32 = 0;
        var printed_fails: usize = 0;

        var sec_stats: std.StringArrayHashMapUnmanaged([2]u32) = .empty;
        defer sec_stats.deinit(gpa);

        for (parsed.value) |c| {
            if (filter_example) |ex| if (c.example != ex) continue;
            if (filter_section) |fs| if (!containsIgnoreCase(c.section, fs)) continue;

            total += 1;
            const got = try vellum.renderHtml(gpa, c.markdown, .{ .extensions = .commonmark });
            defer gpa.free(got);

            const ok = std.mem.eql(u8, got, c.html);
            const gop = try sec_stats.getOrPut(gpa, c.section);
            if (!gop.found_existing) gop.value_ptr.* = .{ 0, 0 };
            gop.value_ptr.*[1] += 1;
            if (ok) {
                passed += 1;
                gop.value_ptr.*[0] += 1;
            } else if (printed_fails < max_fail_print and (verbose or filter_section != null or filter_example != null)) {
                printed_fails += 1;
                try out.print("FAIL #{d} [{s}]\n  md  : {f}\n  want: {f}\n  got : {f}\n", .{
                    c.example,
                    c.section,
                    std.zig.fmtString(c.markdown),
                    std.zig.fmtString(c.html),
                    std.zig.fmtString(got),
                });
            }
        }

        try out.print("CommonMark 0.31.2: {d}/{d} passed ({d} failed)\n", .{ passed, total, total - passed });
        if (filter_example == null) {
            var it = sec_stats.iterator();
            while (it.next()) |e| {
                const p = e.value_ptr.*[0];
                const t = e.value_ptr.*[1];
                if (p < t or verbose or filter_section != null) {
                    try out.print("  {d:>3}/{d:<3} {s}\n", .{ p, t, e.key_ptr.* });
                }
            }
        }
    }

    // Parse GFM extensions.txt (cmark-gfm format: ```````````````````````````````` example [ext...])
    if (filter_example == null) {
        const gfm_bytes_raw = try std.Io.Dir.cwd().readFileAlloc(io, gfm_path, gpa, .limited(4 * 1024 * 1024));
        defer gpa.free(gfm_bytes_raw);
        const gfm_bytes = try stripCr(gpa, gfm_bytes_raw);
        defer gpa.free(gfm_bytes);
        var g_total: u32 = 0;
        var g_pass: u32 = 0;
        var g_printed: usize = 0;

        var pos: usize = 0;
        var ex_no: u32 = 0;
        const fence = "```````````````````````````````` example";
        while (std.mem.indexOfPos(u8, gfm_bytes, pos, fence)) |start| {
            ex_no += 1;
            const header_end = std.mem.indexOfScalarPos(u8, gfm_bytes, start, '\n') orelse break;
            const header = std.mem.trim(u8, gfm_bytes[start + fence.len .. header_end], " \t\r");
            const body_start = header_end + 1;
            const sep = std.mem.indexOfPos(u8, gfm_bytes, body_start, "\n.\n") orelse break;
            const end_fence = std.mem.indexOfPos(u8, gfm_bytes, sep + 3, "````````````````````````````````") orelse break;
            const md_raw = gfm_bytes[body_start .. sep + 1];
            const html_raw = gfm_bytes[sep + 3 .. end_fence];
            pos = end_fence + 32;

            if (filter_section) |fs| if (!containsIgnoreCase(header, fs)) continue;

            // Replace → (U+2192) with literal tab per CommonMark spec test convention.
            const md_in = try replaceArrowTabs(gpa, md_raw);
            defer gpa.free(md_in);
            const html_want = try replaceArrowTabs(gpa, html_raw);
            defer gpa.free(html_want);

            var ext: vellum.Extensions = .{};
            if (std.mem.indexOf(u8, header, "table") != null) ext.tables = true;
            if (std.mem.indexOf(u8, header, "strikethrough") != null) ext.strikethrough = true;
            if (std.mem.indexOf(u8, header, "autolink") != null) ext.autolinks = true;
            if (std.mem.indexOf(u8, header, "tagfilter") != null) ext.tagfilter = true;
            if (std.mem.indexOf(u8, header, "tasklist") != null) ext.task_lists = true;
            if (header.len == 0) {
                ext = .gfm;
                ext.footnotes = true;
            }

            g_total += 1;
            const got = try vellum.renderHtml(gpa, md_in, .{ .extensions = ext });
            defer gpa.free(got);
            const ok = std.mem.eql(u8, std.mem.trim(u8, html_want, " \t\r\n"), "<IGNORE>") or
                std.mem.eql(u8, got, html_want);
            if (ok) {
                g_pass += 1;
            } else if (g_printed < max_fail_print and (verbose or gfm_only or filter_section != null)) {
                g_printed += 1;
                try out.print("GFM FAIL #{d} [{s}]\n  md  : {f}\n  want: {f}\n  got : {f}\n", .{
                    ex_no,
                    header,
                    std.zig.fmtString(md_in),
                    std.zig.fmtString(html_want),
                    std.zig.fmtString(got),
                });
            }
        }
        try out.print("GFM extensions:    {d}/{d} passed ({d} failed)\n", .{ g_pass, g_total, g_total - g_pass });
    }
    try out.flush();
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn stripCr(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        if (c != '\r') try out.append(gpa, c);
    }
    return out.toOwnedSlice(gpa);
}

fn replaceArrowTabs(gpa: std.mem.Allocator, s: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (i + 3 <= s.len and s[i] == 0xE2 and s[i + 1] == 0x86 and s[i + 2] == 0x92) {
            try out.append(gpa, '\t');
            i += 3;
        } else {
            try out.append(gpa, s[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(gpa);
}
