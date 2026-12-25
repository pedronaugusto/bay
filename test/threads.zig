//! What the thread check (`test-threads`, under ThreadSanitizer in the nightly) leaves out has no
//! thread: build.zig's `quiet_roots` are out but for their tests that hold one of `thread_words`,
//! read in the test itself. So those roots hold such a word in a test alone, never in a helper a
//! test calls, and take their helpers from files that hold none.
const std = @import("std");
/// `quiet_roots` and `thread_words`, as build.zig has them.
const options = @import("options");

const helpers = [_][]const u8{ "fixture.zig", "resolution_world.zig" };

/// The first line of `text` that starts a thread, or a bay that does, outside a test.
fn unseen(text: []const u8) ?[]const u8 {
    var in_test = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "test \"")) in_test = true;
        if (std.mem.startsWith(u8, line, "}")) in_test = false;
        if (in_test or std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "//")) continue;
        for (options.thread_words) |word| if (std.mem.find(u8, line, word) != null) return line;
    }
    return null;
}

/// The first test file `text` imports that is none of `helpers`.
fn otherHelper(text: []const u8) ?[]const u8 {
    var rest = text;
    while (std.mem.find(u8, rest, "@import(\"")) |at| {
        rest = rest[at + "@import(\"".len ..];
        const name = rest[0 .. std.mem.findScalar(u8, rest, '"') orelse return null];
        if (!std.mem.endsWith(u8, name, ".zig")) continue;
        for (helpers) |helper| {
            if (std.mem.eql(u8, name, helper)) break;
        } else return name;
    }
    return null;
}

test "a root the thread check leaves out starts its threads, and a bay that has some, in the tests it runs" {
    inline for (options.quiet_roots) |root| {
        const text = @embedFile(root["test/".len..]);
        if (unseen(text)) |line| {
            std.log.err("{s}: `{s}` is in no test, so the thread check cannot tell which tests have its threads: write it in them, or take the root from build.zig's quiet_roots", .{ root, std.mem.trim(u8, line, " ") });
            return error.UncheckedThread;
        }
        if (otherHelper(text)) |name| {
            std.log.err("{s}: imports {s}, whose threads the thread check does not read: take the root from build.zig's quiet_roots", .{ root, name });
            return error.UncheckedThread;
        }
    }
    inline for (helpers) |name| if (unseen(@embedFile(name))) |line| {
        std.log.err("{s}: `{s}` starts threads for tests the thread check leaves out: start them in the test", .{ name, std.mem.trim(u8, line, " ") });
        return error.UncheckedThread;
    };
}

test "a thread in a helper, and a helper's file no one reads, are each named" {
    try std.testing.expectEqual(null, unseen("test \"a\" {\n    _ = try f.bay(\".\", &.{\"--workspace\"});\n}\n// --workspace, said\n"));
    try std.testing.expectEqualStrings("    f.bay(\"--workspace\");", unseen("test \"a\" {\n}\nfn all() void {\n    f.bay(\"--workspace\");\n}\n").?);
    try std.testing.expectEqual(null, otherHelper("const std = @import(\"std\");\nconst fixture = @import(\"fixture.zig\");\n"));
    try std.testing.expectEqualStrings("release_world.zig", otherHelper("const w = @import(\"release_world.zig\");\n").?);
}
