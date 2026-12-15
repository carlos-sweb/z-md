//! Official CommonMark 0.31.2 Conformance Suite Runner (652 cases).
const std = @import("std");
const zmd = @import("zmd");

const SpecCase = struct {
    markdown: []const u8,
    html: []const u8,
    example: usize,
    section: []const u8,
};

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;

    var stdout_buf: [8192]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buf);
    const stdout = &stdout_writer.interface;

    const raw_json = try std.Io.Dir.cwd().readFileAlloc(io, "tests/commonmark-spec/spec.json", gpa, .limited(16 * 1024 * 1024));
    defer gpa.free(raw_json);

    const parsed = try std.json.parseFromSlice([]SpecCase, gpa, raw_json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    var total: usize = 0;
    var passed: usize = 0;
    var failed: usize = 0;
    var printed: usize = 0;

    for (parsed.value) |tc| {
        total += 1;
        const actual = zmd.toHtml(gpa, tc.markdown, .{}) catch |err| {
            failed += 1;
            if (printed < 25) {
                printed += 1;
                try stdout.print("  FAIL #{d} [{s}]: error {t}\n", .{ tc.example, tc.section, err });
            }
            continue;
        };
        defer gpa.free(actual);

        if (std.mem.eql(u8, actual, tc.html)) {
            passed += 1;
        } else {
            failed += 1;
            if (printed < 25) {
                printed += 1;
                try stdout.print("  FAIL #{d} [{s}]\n    MD : {f}\n    EXP: {f}\n    ACT: {f}\n", .{
                    tc.example,
                    tc.section,
                    std.zig.fmtString(tc.markdown[0..@min(tc.markdown.len, 90)]),
                    std.zig.fmtString(tc.html[0..@min(tc.html.len, 110)]),
                    std.zig.fmtString(actual[0..@min(actual.len, 110)]),
                });
            }
        }
    }

    const pct: f64 = if (total > 0) @as(f64, @floatFromInt(passed)) * 100.0 / @as(f64, @floatFromInt(total)) else 0.0;
    try stdout.print("\n=== CommonMark 0.31.2 Conformance ===\n", .{});
    try stdout.print("  TOTAL  {d} / {d}  ({d:.1}%)\n", .{ passed, total, pct });
    try stdout.flush();

    return if (failed == 0) 0 else 1;
}
