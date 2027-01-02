//! What the thread check (`test-threads`, under ThreadSanitizer in the nightly) leaves out has no
//! thread: build.zig's `quiet_roots` are out but for their tests that hold one of `thread_words`,
//! read in the test itself. So those roots hold such a word in a test alone, never in a helper a
//! test calls, and take their helpers from files that hold none. And bay starts its threads in the
//! places of `starts` alone, whose commands those words name.
const std = @import("std");
/// `quiet_roots` and `thread_words`, as build.zig has them, and where bay's sources are.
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

/// How many of `named`, each `<root>: <test>`, run the test `name` of `root`: a program runs every
/// test whose name holds one it is given.
fn programsOf(named: []const []const u8, root: []const u8, name: []const u8) usize {
    var count: usize = 0;
    for (named) |one| {
        const its = std.mem.cutPrefix(u8, std.mem.cutPrefix(u8, one, root) orelse continue, ": ") orelse continue;
        count += @intFromBool(std.mem.find(u8, name, its) != null);
    }
    return count;
}

test "each test of a root the thread check runs whole is in one of its programs" {
    inline for (options.roots) |root| {
        const quiet = comptime for (options.quiet_roots) |one| {
            if (std.mem.eql(u8, one, root)) break true;
        } else false;
        if (quiet) continue;
        var lines = std.mem.splitScalar(u8, @embedFile(root["test/".len..]), '\n');
        while (lines.next()) |line| {
            const rest = std.mem.cutPrefix(u8, line, "test \"") orelse continue;
            const name = std.mem.cutSuffix(u8, rest, "\" {") orelse {
                std.log.err("{s}: `{s}`: a test's name and its brace stand on one line, by which build.zig finds it", .{ root, line });
                return error.UncheckedThread;
            };
            const count = programsOf(options.thread_names, root, name);
            if (count == 1) continue;
            std.log.err("{s}: {d} programs of the thread check run \"{s}\", where one does (build.zig, threadPrograms)", .{ root, count, name });
            return error.UncheckedThread;
        }
    }
}

test "a test no program runs, and one that two run, are told from one that is in one" {
    const named: []const []const u8 = &.{ "test/a.zig: a stop", "test/a.zig: a stop is heard", "test/b.zig: a push" };
    try std.testing.expectEqual(1, programsOf(named, "test/a.zig", "a stop"));
    try std.testing.expectEqual(2, programsOf(named, "test/a.zig", "a stop is heard"));
    try std.testing.expectEqual(0, programsOf(named, "test/a.zig", "a push"));
}

test "a thread in a helper, and a helper's file no one reads, are each named" {
    try std.testing.expectEqual(null, unseen("test \"a\" {\n    _ = try f.bay(\".\", &.{\"--workspace\"});\n}\n// --workspace, said\n"));
    try std.testing.expectEqualStrings("    f.bay(\"--workspace\");", unseen("test \"a\" {\n}\nfn all() void {\n    f.bay(\"--workspace\");\n}\n").?);
    try std.testing.expectEqual(null, otherHelper("const std = @import(\"std\");\nconst fixture = @import(\"fixture.zig\");\n"));
    try std.testing.expectEqualStrings("release_world.zig", otherHelper("const w = @import(\"release_world.zig\");\n").?);
}

/// Each file of bay's that starts a thread outside its tests, with how many lines do, and what a
/// test of a quiet root holds when its bay comes there (`thread_words`).
const starts = [_]struct { file: []const u8, lines: usize }{
    // The one every bay hears a stop on: test/stop.zig, whose bays the check runs.
    .{ .file = "child.zig", .lines = 1 },
    // A download, given until its deadline and watched for silence: a test's own server, or a `FakeGitHub`, answers it.
    .{ .file = "download.zig", .lines = 4 },
    // A workspace's members, and the builds of a train's plan: `--workspace`.
    .{ .file = "each.zig", .lines = 2 },
    // What is said of a git still waiting on its remote: git.zig's unit tests run gits that reach one.
    .{ .file = "git.zig", .lines = 1 },
    // No thread of bay's: the servers its unit tests ask.
    .{ .file = "github.zig", .lines = 2 },
    // A program watched until its remote is heard: its own unit tests, and git.zig's.
    .{ .file = "intake.zig", .lines = 1 },
    // A gate's streams: `release`.
    .{ .file = "machines.zig", .lines = 2 },
    // A release's gates: `release`.
    .{ .file = "release.zig", .lines = 2 },
    // Packages fetched at once, two or more over http: a test's own server answers them.
    .{ .file = "store.zig", .lines = 1 },
};

/// How many lines of `text` start a thread outside a test.
fn starting(text: []const u8) usize {
    var count: usize = 0;
    var in_test = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "test \"")) in_test = true;
        if (std.mem.startsWith(u8, line, "}")) in_test = false;
        if (in_test or std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "//")) continue;
        count += for ([_][]const u8{ ".concurrent(", ".async(", "Thread.spawn(" }) |start| {
            if (std.mem.find(u8, line, start) != null) break 1;
        } else 0;
    }
    return count;
}

test "bay starts threads where the thread check knows of them, and nowhere else" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sources = try std.Io.Dir.cwd().openDir(io, options.sources, .{ .iterate = true });
    defer sources.close(io);
    var walker = try sources.walk(a);
    defer walker.deinit();
    var known: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const found = starting(try sources.readFileAlloc(io, entry.path, a, .limited(1 << 24)));
        const listed = for (starts) |start| {
            if (std.mem.eql(u8, start.file, entry.path)) break start.lines;
        } else 0;
        known += @intFromBool(listed != 0);
        if (found == listed) continue;
        std.log.err("src/{s}: {d} lines start a thread outside a test, where `starts` (test/threads.zig) has {d}: a test of a command that comes there is in the thread check only by a word of build.zig's thread_words, so name the command there, then the lines in `starts`", .{ entry.path, found, listed });
        return error.UncheckedThread;
    }
    try std.testing.expectEqual(starts.len, known);
}

test "a line that starts a thread counts outside a test alone" {
    try std.testing.expectEqual(2, starting("fn a() void {\n    group.async(io, b, .{});\n    // group.async(io, b, .{});\n    group.concurrent(io, b, .{});\n}\ntest \"c\" {\n    _ = std.Thread.spawn(.{}, b, .{});\n}\n"));
}
