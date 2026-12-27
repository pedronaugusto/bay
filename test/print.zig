//! What bay prints, end to end, where its standard output is a file.
const std = @import("std");
const fixture = @import("fixture.zig");
const Fixture = fixture.Fixture;
const succeeded = fixture.succeeded;
const is_windows = @import("builtin").target.os.tag == .windows;

test "what bay prints goes behind what a file holds already: completions, a man page, help and the version" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    // The system's own shell hands each bay the file where the last write ended, in one line that
    // sh and cmd read alike. std gives a child on Windows its file opened anew, from the start,
    // where POSIX gives it the file as it stands: a spawn from here would test that. And a
    // group's `>`, not each one's `>>`: Linux puts even a write at an offset at the end of a file
    // opened to append.
    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(f.a, "(echo export EDITOR=vi");
    var expected: std.ArrayList(u8) = .empty;
    try expected.appendSlice(f.a, "export EDITOR=vi" ++ if (is_windows) "\r\n" else "\n");
    for ([_][]const []const u8{ &.{ "completions", "zsh" }, &.{ "man", "add" }, &.{}, &.{"--help"}, &.{"version"} }) |args| {
        const piped = try f.bay(".", args);
        try std.testing.expect(succeeded(piped));
        try std.testing.expect(piped.stdout.len != 0);
        try expected.appendSlice(f.a, piped.stdout);
        try line.print(f.a, "&& \"{s}\"", .{f.bay_path});
        for (args) |arg| try line.print(f.a, " {s}", .{arg});
    }
    try line.appendSlice(f.a, ") > rc\n");
    try f.write(".", "print.cmd", line.items);
    const shell: []const []const u8 = if (is_windows) &.{ "cmd.exe", "/d", "/q", "/c", ".\\print.cmd" } else &.{ "sh", "print.cmd" };
    try std.testing.expect(succeeded(try f.run(".", shell)));
    try std.testing.expectEqualStrings(expected.items, try f.tmp.dir.readFileAlloc(f.io, "rc", f.a, .limited(1 << 20)));
}
