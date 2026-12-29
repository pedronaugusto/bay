//! `bay release` of a workspace's train end to end: its members released in order, each
//! pinned at the release before it; a development pin the member's origin does not hold
//! refused; each member built on the pins the train moved it to, before anything moves and
//! only again when its inputs changed; a member's maintenance line released from its
//! line's branch; a member's tool built from its pin; each member released on the
//! green runs of the head it is cut from, a pin it moves moved onto a commit cut from the
//! one it pinned; and a train held here with --no-push, landed by the next.
const std = @import("std");
const fixture = @import("fixture.zig");
const refused = fixture.refused;
const succeeded = fixture.succeeded;
const release_world = @import("release_world.zig");
const World = release_world.World;
const contains = release_world.contains;
const expectContains = release_world.expectContains;
const expectLacks = release_world.expectLacks;
const today = release_world.today;
const FakeGitHub = release_world.FakeGitHub;
const onGitHub = release_world.onGitHub;

test "a train releases a member's maintenance line from its line's branch, and pins its dependents at that patch" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    // a; b ships a at 0.1.0. a's default branch moves on to 0.2.0, which b does not take.
    try w.package("a", "0.1.0", "");
    try w.package("b", "0.1.0", "");
    try std.testing.expect(succeeded(try w.f.bay("b", &.{ "add", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl("a")}) })));
    try w.git("b", &.{ "add", "." });
    try w.git("b", &.{ "commit", "--quiet", "-m", "Pin" });
    try w.git("b", &.{ "push", "--quiet", "origin", "main" });
    try w.change("a", "### Breaking\n\n- A new line.\n");
    try std.testing.expect(succeeded(try w.releaseIn("a", &.{})));
    const a_main = try w.remoteAt("a", "refs/heads/main");
    // a's 0.1 line takes a fix on its branch, made from its last tag.
    try w.git("a", &.{ "checkout", "--quiet", "-b", "line/0.1", "v0.1.0" });
    try w.git("a", &.{ "push", "--quiet", "--set-upstream", "origin", "line/0.1" });
    try w.change("a", "### Fixed\n\n- A fix on the old line.\n");
    try w.git("a", &.{ "push", "--quiet" });
    try w.f.write(".", "bay.work", ".{ .members = .{ \"b\", \"a\" } }\n");
    const train = try w.f.bay(".", &.{ "--workspace", "release" });
    if (!succeeded(train)) std.debug.print("{s}\n", .{train.stderr});
    try std.testing.expect(succeeded(train));
    try expectContains(train.stdout, "1. a 0.1.0 -> 0.1.1 (fix): its [Unreleased] section\n");
    try expectContains(train.stdout, "landed on origin/line/0.1");
    // a's patch landed and tagged on its line's branch; its default branch is as it was.
    try std.testing.expectEqualStrings(try w.head("a"), try w.remoteAt("a", "refs/heads/line/0.1"));
    try std.testing.expectEqualStrings(try w.head("a"), try w.out("a", &.{ "rev-parse", "v0.1.1^{commit}" }));
    try std.testing.expectEqualStrings(a_main, try w.remoteAt("a", "refs/heads/main"));
    // b pins a at the patch, its own release on its default branch.
    try expectContains(try w.read("b", "build.zig.zon"), "?ref=v0.1.1#");
    try std.testing.expectEqualStrings(try w.head("b"), try w.remoteAt("b", "refs/heads/main"));
    try std.testing.expectEqualStrings(try w.head("b"), try w.out("b", &.{ "rev-parse", "v0.1.1^{commit}" }));
}

test "a workspace's train releases its members in order, each pinned at the release before it, whatever each says of its own gate" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    // a; b ships a; c ships b. Only a has changed.
    try w.package("a", "0.1.0", "");
    for ([_][]const u8{ "b", "c" }, [_][]const u8{ "a", "b" }) |dir, dependency| {
        try w.package(dir, "0.1.0", "");
        try std.testing.expect(succeeded(try w.f.bay(dir, &.{ "add", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl(dependency)}) })));
        // The pins and what the build makes from them, committed together.
        try w.git(dir, &.{ "add", "." });
        try w.git(dir, &.{ "commit", "--quiet", "-m", "Pin" });
        try w.git(dir, &.{ "push", "--quiet", "origin", "main" });
    }
    // a is developed with c, which ships b, which ships a: that pin would close a ring, so a
    // goes first and pins c's new release once c has one.
    try std.testing.expect(succeeded(try w.f.bay("a", &.{ "add", "--dev", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl("c")}) })));
    try w.git("a", &.{ "add", "." });
    try w.git("a", &.{ "commit", "--quiet", "-m", "Develop with c" });
    try w.git("a", &.{ "push", "--quiet", "origin", "main" });
    try w.f.write(".", "bay.work", ".{ .members = .{ \"c\", \"b\", \"a\" } }\n");
    // Each is proved by its own gate: b and c name different policies in ci/preflight.json, and
    // a has no such file.
    for ([_][]const u8{ "b", "c" }, [_][]const u8{ "one", "another" }) |dir, policy| {
        try w.f.tmp.dir.createDirPath(w.f.io, try w.f.a.print("{s}/ci", .{dir}));
        try w.f.write(dir, "ci/preflight.json", try w.f.a.print("{{\n  \"policy\": \"{s}\"\n}}\n", .{policy}));
        try w.git(dir, &.{ "add", "." });
        try w.git(dir, &.{ "commit", "--quiet", "-m", "Policy" });
        try w.git(dir, &.{ "push", "--quiet", "origin", "main" });
    }
    try w.change("a", "### Fixed\n\n- A fix.\n");
    const heads = [_][]const u8{ try w.head("a"), try w.head("b"), try w.head("c") };
    // One member released alone would gate with the others' trees in place of its pins.
    const alone = try w.releaseIn("a", &.{});
    try std.testing.expect(refused(alone));
    try expectContains(alone.stderr, "bay.work holds this package with c and b: their trees would stand in for the pins");
    try std.testing.expectEqualStrings(heads[0], try w.head("a"));
    try std.testing.expectEqualStrings("", try w.remoteAt("a", "refs/tags/v0.1.1"));
    // The train's first step is its plan: each release, the pins that make it, the closing pass.
    const train = try w.f.bay(".", &.{ "--workspace", "release" });
    try std.testing.expect(succeeded(train));
    const plan = train;
    for ([_][]const u8{
        "1. a 0.1.0 -> 0.1.1 (fix): its [Unreleased] section\n",
        "2. b 0.1.0 -> 0.1.1 (fix): pins a 0.1.1\n",
        "3. c 0.1.0 -> 0.1.1 (fix): pins b 0.1.1\n",
        "then a develops with c 0.1.1, checked here and pushed with no tag\n",
        // Each car's steps, after its tidy run as a dry run.
        "   then: pinned at the version commits of the batch members it depends on; v0.1.1 written from its section and committed; configured and built here (bay fetch, bay check), gated here before it lands, landed on origin/main and tagged\n",
    }) |line| if (!contains(plan.stdout, line)) {
        std.debug.print("expected the line:\n{s}in the plan:\n{s}\n", .{ line, plan.stdout });
        return error.TestUnexpectedResult;
    };
    // Each member's tidy, run as the train runs it, runs the generate step that would follow,
    // and a's again for its closing re-pin.
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, plan.stderr, "then the package build's `generate` step would run, and runs clean with those pins"));
    // In order: a, then b pinning it, then c pinning b; each released and pushed with its tag.
    const said = train.stderr;
    try std.testing.expect(std.mem.find(u8, said, "released a v0.1.1").? < std.mem.find(u8, said, "released b v0.1.1").?);
    try std.testing.expect(std.mem.find(u8, said, "released b v0.1.1").? < std.mem.find(u8, said, "released c v0.1.1").?);
    for ([_][]const u8{ "b", "c" }) |dir| try std.testing.expectEqualStrings(try w.head(dir), try w.remoteAt(dir, "refs/tags/v0.1.1"));
    for ([_][]const u8{ "b", "c" }, [_][]const u8{ "a", "b" }) |dir, dependency| {
        try expectContains(try w.read(dir, "build.zig.zon"), "?ref=v0.1.1#");
        // What follows from the pins made again with them, in the re-pin's commit.
        try std.testing.expectEqualStrings(try w.out(dir, &.{ "show", "HEAD^:build.zig.zon" }), try w.out(dir, &.{ "show", "HEAD^:pins.txt" }));
        try expectContains(try w.read(dir, "CHANGELOG.md"), try w.f.a.print("## [0.1.1] - {s}\n\n### Changed\n\n- Pins {s} 0.1.1.\n", .{ try today(w.f.a), dependency }));
        try std.testing.expectEqualStrings("Release v0.1.1", try w.out(dir, &.{ "log", "-1", "--format=%s" }));
        try std.testing.expectEqualStrings(try w.f.a.print("Pin {s} 0.1.1", .{dependency}), try w.out(dir, &.{ "log", "-1", "--format=%s", "HEAD^" }));
    }
    // Each gated on what its release publishes. a went first, developed with c, which ships b,
    // which ships a: its release was gated with c and b at its pins (c v0.1.0), not their trees.
    const a_release = try w.remoteAt("a", "refs/tags/v0.1.1");
    for ([_][]const u8{ "b", "c" }) |dir| try expectContains(try w.gatedPinned(a_release), try w.real(dir));
    // b ships a, released before it: gated on a's new tag, its tree, and c, not yet released, at its pin.
    const b_pinned = try w.gatedPinned(try w.remoteAt("b", "refs/tags/v0.1.1"));
    try std.testing.expect(std.mem.find(u8, b_pinned, try w.real("a")) == null);
    try expectContains(b_pinned, try w.real("c"));
    // c, last, on both releases.
    try std.testing.expectEqualStrings("", try w.gatedPinned(try w.remoteAt("c", "refs/tags/v0.1.1")));
    // a's development pin moved after c's tag: gated and pushed, a release of nothing.
    try std.testing.expectEqualStrings("Pin c 0.1.1", try w.out("a", &.{ "log", "-1", "--format=%s" }));
    try std.testing.expectEqualStrings(try w.head("a"), try w.remoteAt("a", "refs/heads/main"));
    try std.testing.expectEqualStrings(try w.out("a", &.{ "rev-parse", "HEAD^" }), try w.remoteAt("a", "refs/tags/v0.1.1"));
    try std.testing.expectEqualStrings("", try w.remoteAt("a", "refs/tags/v0.1.2"));
    try std.testing.expectEqual(1, std.mem.count(u8, try w.read("a", "build.zig.zon"), "?ref=v0.1.1#"));
    try std.testing.expectEqual(1, try w.gated(try w.head("a")));
    try std.testing.expectEqualStrings("", try w.gatedPinned(try w.head("a")));
}

test "a train builds a member's tool from its pin, a member released before it as well, and moves the pin of none" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    // tool is released with a declaration its tree has dropped, and user's development needs it.
    try w.package("tool", "0.1.0", "");
    const released = "pub const released = true;\n";
    try w.f.write("tool", "build.zig", release_world.gate_build ++ released);
    try w.change("tool", "### Added\n\n- A declaration.\n");
    try std.testing.expect(succeeded(try w.releaseIn("tool", &.{})));
    try w.package("user", "0.1.0", "");
    try std.testing.expect(succeeded(try w.f.bay("user", &.{ "add", "--tool", try a.print("{s}#v0.1.1", .{try w.pinUrl("tool")}) })));
    const dev = "_: type) void {\n";
    try w.f.write("user", "build.zig", try std.mem.replaceOwned(u8, a, release_world.gate_build, dev, "tools: type) void {\n    if (!@hasDecl(tools.tool, \"released\")) @compileError(\"the tool is its tree\");\n"));
    try w.git("user", &.{ "add", "." });
    try w.git("user", &.{ "commit", "--quiet", "-m", "Develop with tool" });
    try w.git("user", &.{ "push", "--quiet", "origin", "main" });
    try w.f.write("tool", "build.zig", release_world.gate_build);
    for ([_][]const u8{ "tool", "user" }) |dir| try w.change(dir, "### Fixed\n\n- A fix.\n");
    try w.f.write(".", "bay.work", ".{ .members = .{ \"tool\", \"user\" } }\n");
    // Outside a train the member is its tree.
    const built = try w.f.bay("user", &.{"check"});
    try std.testing.expect(refused(built));
    try expectContains(built.stderr, "the tool is its tree");
    const train = try w.f.bay(".", &.{ "--workspace", "release" });
    if (!succeeded(train)) {
        std.debug.print("the train refused:\n{s}\n", .{train.stderr});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqualStrings(try w.head("tool"), try w.remoteAt("tool", "refs/tags/v0.1.2"));
    try std.testing.expectEqualStrings(try w.head("user"), try w.remoteAt("user", "refs/tags/v0.1.1"));
    // tool went first, so user was planned and built with its tree at a release, and kept its pin.
    try std.testing.expect(std.mem.find(u8, train.stderr, "released tool v0.1.2").? < std.mem.find(u8, train.stderr, "released user v0.1.1").?);
    const zon = try w.read("user", "build.zig.zon");
    try expectContains(zon, "?ref=v0.1.1#");
    try expectLacks(zon, "?ref=v0.1.2#");
    try expectLacks(try w.read("user", "CHANGELOG.md"), "tool");
}

test "a train's member whose version commit the remote took keeps it where the remote cannot be read back, and the next train takes it up" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    try w.f.write(".", "bay.work", ".{ .members = .{\"lib\"} }\n");
    const start = try w.head("lib");
    // The remote takes the push, and refuses every connection after it.
    try w.f.write(".", "denied", "after a push\n");
    try w.f.env.put("SSH_DENIED", try w.path("denied"));
    const stopped = try w.f.bay(".", &.{ "--workspace", "release" });
    try std.testing.expect(refused(stopped));
    const commit = try w.head("lib");
    // Its turn made two commits: what the build makes from the pins, then the version commit.
    try std.testing.expectEqualStrings(start, try w.out("lib", &.{ "rev-parse", "HEAD~2" }));
    try std.testing.expectEqualStrings("Release v0.1.1", try w.out("lib", &.{ "log", "-1", "--format=%s" }));
    try expectContains(stopped.stderr, "Permission denied (publickey).");
    try expectContains(stopped.stderr, try w.f.a.print("lib: {s} is on origin/main and stays here", .{commit[0..12]}));
    try expectLacks(stopped.stderr, "nothing of it landed");
    // Read again, the remote holds that commit; the next train tags it, never cutting it again.
    try w.f.write(".", "denied", "no\n");
    try std.testing.expectEqualStrings(commit, try w.remoteAt("lib", "refs/heads/main"));
    const train = try w.f.bay(".", &.{ "--workspace", "release" });
    try std.testing.expect(succeeded(train));
    try std.testing.expectEqualStrings(commit, try w.head("lib"));
    try std.testing.expectEqualStrings(commit, try w.remoteAt("lib", "refs/tags/v0.1.1"));
    // So it is of a version commit made before the train, which only pushes it.
    try w.change("lib", "### Fixed\n\n- Another fix.\n");
    try std.testing.expect(succeeded(try w.releaseIn("lib", &.{"--no-push"})));
    const held = try w.head("lib");
    try w.f.write(".", "denied", "after a push\n");
    const unread = try w.f.bay(".", &.{ "--workspace", "release" });
    try std.testing.expect(refused(unread));
    try std.testing.expectEqualStrings(held, try w.head("lib"));
    try expectContains(unread.stderr, try w.f.a.print("lib: {s} is on origin/main and stays here", .{held[0..12]}));
    try expectLacks(unread.stderr, "nothing of it landed");
}

test "a train refuses a development pin on a member it builds at the pin, at a commit the member's origin does not hold" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    // tool releases nothing in the train, so user's gate builds it at user's pin: a commit pushed
    // once to a branch since deleted, which the hosted gate could not fetch.
    try w.package("tool", "0.1.0", "");
    try w.git("tool", &.{ "checkout", "--quiet", "-b", "aside" });
    try w.f.write("tool", "aside.txt", "aside\n");
    try w.git("tool", &.{ "add", "aside.txt" });
    try w.git("tool", &.{ "commit", "--quiet", "-m", "Aside" });
    const aside = try w.head("tool");
    try w.git("tool", &.{ "push", "--quiet", "origin", "aside" });
    try w.git("tool", &.{ "checkout", "--quiet", "main" });
    try w.package("user", "0.1.0", "");
    try std.testing.expect(succeeded(try w.f.bay("user", &.{ "add", "--dev", try w.f.a.print("{s}#{s}", .{ try w.pinUrl("tool"), aside }) })));
    try w.git("tool", &.{ "push", "--quiet", "origin", "--delete", "aside" });
    try w.git("user", &.{ "add", "." });
    try w.git("user", &.{ "commit", "--quiet", "-m", "Develop with tool aside" });
    try w.git("user", &.{ "push", "--quiet", "origin", "main" });
    try w.change("user", "### Fixed\n\n- A fix.\n");
    try w.f.write(".", "bay.work", ".{ .members = .{ \"tool\", \"user\" } }\n");
    const head = try w.head("user");
    for ([_][]const []const u8{ &.{ "--workspace", "release", "--dry-run" }, &.{ "--workspace", "release" } }) |args| {
        const refusal = try w.f.bay(".", args);
        try std.testing.expect(refused(refusal));
        try expectContains(refusal.stderr, try w.f.a.print("user develops with tool at {s}, which no branch or tag of {s}'s origin holds", .{ aside[0..12], try w.real("tool") }));
        try std.testing.expectEqualStrings(head, try w.head("user"));
        try std.testing.expectEqualStrings("", try w.remoteAt("user", "refs/tags/v0.1.1"));
    }
}

test "a train builds a member pinned below a released member at the pins it writes, before anything moves" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    // lib pins core 0.1.0; core is released as 0.1.1 after it, and mid pins that. In the
    // workspace core is 0.1.1, its tree that release: lib's pin is below it until the train
    // re-pins lib, so lib built where it stands would hold core twice.
    try w.package("core", "0.1.0", "");
    try w.package("lib", "0.1.0", "");
    try std.testing.expect(succeeded(try w.f.bay("lib", &.{ "add", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl("core")}) })));
    try w.git("lib", &.{ "add", "." });
    try w.git("lib", &.{ "commit", "--quiet", "-m", "Pin core" });
    try w.git("lib", &.{ "push", "--quiet", "origin", "main" });
    try w.change("core", "### Added\n\n- More.\n");
    try std.testing.expect(succeeded(try w.releaseIn("core", &.{})));
    try w.package("mid", "0.1.0", "");
    try std.testing.expect(succeeded(try w.f.bay("mid", &.{ "add", try w.f.a.print("{s}#v0.1.1", .{try w.pinUrl("core")}) })));
    try w.git("mid", &.{ "add", "." });
    try w.git("mid", &.{ "commit", "--quiet", "-m", "Pin core" });
    try w.git("mid", &.{ "push", "--quiet", "origin", "main" });
    for ([_][]const u8{ "mid", "lib" }) |dir| try w.change(dir, "### Fixed\n\n- A fix.\n");
    try w.f.write(".", "bay.work", ".{ .members = .{ \"core\", \"mid\", \"lib\" } }\n");
    const train = try w.f.bay(".", &.{ "--workspace", "release" });
    if (!succeeded(train)) {
        std.debug.print("the train refused:\n{s}\n", .{train.stderr});
        return error.TestUnexpectedResult;
    }
    try expectContains(train.stderr, "its release commit, at 0.1.1, builds (made in a copy: bay fetch, bay check)");
    for ([_][]const u8{ "mid", "lib" }) |dir| try std.testing.expectEqualStrings(try w.head(dir), try w.remoteAt(dir, "refs/tags/v0.1.1"));
    try expectContains(try w.read("lib", "build.zig.zon"), "?ref=v0.1.1#");
}

test "a train builds each member on the pins it moved it to, and one that does not build goes no further" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    // y ships x 0.1.0, and does not compile against x 0.1.1, the release the train makes.
    try w.package("x", "0.1.0", "");
    try w.package("y", "0.1.0", "");
    try std.testing.expect(succeeded(try w.f.bay("y", &.{ "add", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl("x")}) })));
    try w.f.write("y", "check.zig", "comptime {\n    if (@import(\"std\").mem.find(u8, @embedFile(\"build.zig.zon\"), \"?ref=v0.1.1#\") != null) @compileError(\"x 0.1.1 changed what y calls\");\n}\n");
    try w.git("y", &.{ "add", "." });
    try w.git("y", &.{ "commit", "--quiet", "-m", "Pin x" });
    try w.git("y", &.{ "push", "--quiet", "origin", "main" });
    for ([_][]const u8{ "x", "y" }) |dir| try w.change(dir, "### Fixed\n\n- A fix.\n");
    try w.f.write(".", "bay.work", ".{ .members = .{ \"x\", \"y\" } }\n");
    const head = try w.head("y");
    const remote_main = try w.remoteAt("y", "refs/heads/main");
    const train = try w.f.bay(".", &.{ "--workspace", "release" });
    try std.testing.expect(refused(train));
    try expectContains(train.stderr, "does not build here (bay fetch, bay check): nothing was landed or tagged");
    try expectContains(train.stderr, try w.f.a.print("y: nothing of it landed, and it is back at {s}", .{head[0..12]}));
    try expectContains(train.stderr, "x 0.1.1 changed what y calls");
    // x went out; y is as it was, here and on its remote, and was never gated: it failed
    // its build here, before it could land.
    try std.testing.expectEqualStrings(try w.head("x"), try w.remoteAt("x", "refs/tags/v0.1.1"));
    try std.testing.expectEqualStrings(head, try w.head("y"));
    try std.testing.expectEqualStrings("", try w.out("y", &.{ "status", "--porcelain" }));
    try std.testing.expectEqualStrings(remote_main, try w.remoteAt("y", "refs/heads/main"));
    try std.testing.expectEqualStrings("", try w.remoteAt("y", "refs/tags/v0.1.1"));
    try std.testing.expectEqual(0, try w.gated(head));
}

/// A gate that saves a new file, `notes.txt`, and an edit of `check.zig` in the directory the
/// variable `EDITED` names, or where that is not set in its own package and then fails: a
/// person who goes on working while a train runs.
const editing_gate =
    \\const std = @import("std");
    \\pub fn main(init: std.process.Init) !void {
    \\    const io = init.io;
    \\    const own = OWN;
    \\    var dir = try std.Io.Dir.cwd().openDir(io, if (own) "." else init.environ_map.get("EDITED").?, .{});
    \\    defer dir.close(io);
    \\    try dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "notes\n" });
    \\    try dir.writeFile(io, .{ .sub_path = "check.zig", .data = "comptime {}\n// edited\n" });
    \\    if (own) return error.Red;
    \\}
    \\
;

test "what a person changes in a member's tree while a train runs stays there, whether the train refuses the member for it or puts it back" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    // x's gate changes y's tree before y's turn; z's changes its own tree in its turn, and is red.
    for ([_][]const u8{ "x", "y", "z" }, [_][]const u8{ "false", "", "true" }) |dir, own| {
        try w.package(dir, "0.1.0", "");
        if (own.len != 0) try w.f.write(dir, "gate.zig", try std.mem.replaceOwned(u8, a, editing_gate, "OWN", own));
        try w.change(dir, "### Fixed\n\n- A fix.\n");
    }
    try w.f.env.put("EDITED", try w.path("y"));
    try w.f.write(".", "bay.work", ".{ .members = .{ \"x\", \"y\", \"z\" } }\n");
    const heads = [_][]const u8{ try w.head("y"), try w.head("z") };
    const train = try w.f.bay(".", &.{ "--workspace", "release" });
    try std.testing.expect(refused(train));
    try std.testing.expectEqualStrings(try w.head("x"), try w.remoteAt("x", "refs/tags/v0.1.1"));
    try expectContains(train.stderr, "the tree has changes");
    try expectContains(train.stderr, "y: nothing of it landed, and its tree is left as it is");
    try expectContains(train.stderr, try a.print("z: nothing of it landed, and it is back at {s}", .{heads[1][0..12]}));
    for ([_][]const u8{ "y", "z" }, heads) |dir, head| {
        try std.testing.expectEqualStrings(head, try w.head(dir));
        try std.testing.expectEqualStrings("", try w.remoteAt(dir, "refs/tags/v0.1.1"));
        try std.testing.expectEqualStrings("notes\n", try w.read(dir, "notes.txt"));
        try std.testing.expectEqualStrings("comptime {}\n// edited\n", try w.read(dir, "check.zig"));
        try expectContains(try w.read(dir, "CHANGELOG.md"), "## [Unreleased]\n\n### Fixed\n\n- A fix.\n");
    }
}

/// A development `check` that compiles a program of the package's own, `probe.zig`: each
/// compile Zig makes of it, rather than finds in its cache, is a directory of its own there.
const probed_build =
    \\const std = @import("std");
    \\pub fn dev(b: *std.Build, _: type) void {
    \\    const p = b.dependencyFromBuildZig(@This(), .{}).builder;
    \\    const probe = b.addExecutable(.{ .name = "probe", .root_module = b.createModule(.{ .root_source_file = p.path("probe.zig"), .target = b.graph.host }) });
    \\    // The program made, not only analysed: Zig emits a binary only where something takes it.
    \\    _ = probe.getEmittedBin();
    \\    b.step("check", "Compile the package").dependOn(&probe.step);
    \\}
    \\pub fn build(b: *std.Build) void {
    \\    const exe = b.addExecutable(.{ .name = "gate", .root_module = b.createModule(.{ .root_source_file = b.path("gate.zig"), .target = b.graph.host }) });
    \\    const run = b.addRunArtifact(exe);
    \\    run.setCwd(b.path("."));
    \\    run.has_side_effects = true;
    \\    b.step("gate", "Gate the package").dependOn(&run.step);
    \\    const generated = b.addUpdateSourceFiles();
    \\    generated.addCopyFileToSource(b.path("build.zig.zon"), "pins.txt");
    \\    b.step("generate", "Make what follows from the pins").dependOn(&generated.step);
    \\}
    \\
;

test "a train lands each release commit built where its plan built it, so its landing compiles nothing its plan compiled" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    // A cache of this test's own, so the compiles counted in it are this train's.
    try w.f.env.put("ZIG_LOCAL_CACHE_DIR", try w.path("cache"));
    // x, and y shipping it: y's landing pins x at its version commit, where its plan could not.
    try w.package("x", "0.1.0", "");
    try w.package("y", "0.1.0", "");
    try std.testing.expect(succeeded(try w.f.bay("y", &.{ "add", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl("x")}) })));
    for ([_][]const u8{ "x", "y" }) |dir| {
        try w.f.write(dir, "build.zig", probed_build);
        try w.f.write(dir, "probe.zig", try w.f.a.print("pub fn main() void {{}}\n// {s}\n", .{dir}));
        try w.git(dir, &.{ "add", "." });
        try w.git(dir, &.{ "commit", "--quiet", "-m", "Probe the check" });
        try w.git(dir, &.{ "push", "--quiet", "origin", "main" });
        try w.change(dir, "### Fixed\n\n- A fix.\n");
    }
    try w.f.write(".", "bay.work", ".{ .members = .{ \"x\", \"y\" } }\n");
    const train = try w.f.bay(".", &.{ "--workspace", "release" });
    if (!succeeded(train)) {
        std.debug.print("the train refused:\n{s}\n", .{train.stderr});
        return error.TestUnexpectedResult;
    }
    for ([_][]const u8{ "x", "y" }) |dir| try std.testing.expectEqualStrings(try w.head(dir), try w.remoteAt(dir, "refs/tags/v0.1.1"));
    // Each member's program compiled once, in its plan: its landing found it in the cache.
    var outputs = try w.f.tmp.dir.openDir(w.f.io, "cache/o", .{ .iterate = true });
    defer outputs.close(w.f.io);
    var compiles: usize = 0;
    var entries = outputs.iterate();
    while (try entries.next(w.f.io)) |entry| {
        var output = try outputs.openDir(w.f.io, entry.name, .{});
        defer output.close(w.f.io);
        // The program as the host names it: `probe.exe` on Windows.
        output.access(w.f.io, "probe" ++ comptime @import("builtin").target.exeFileExt(), .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        compiles += 1;
    }
    if (compiles != 2) {
        std.debug.print("the members' programs compiled {d} times, where each compiles once, in its plan:\n{s}\n", .{ compiles, train.stderr });
        return error.TestUnexpectedResult;
    }
}

test "a train run again builds only the release commits whose inputs changed since its plan built them, and forgets them once it releases everything" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    // app ships core and does not build until it is fixed; core builds from the start.
    try w.package("core", "0.1.0", "");
    try w.package("app", "0.1.0", "");
    try std.testing.expect(succeeded(try w.f.bay("app", &.{ "add", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl("core")}) })));
    try w.f.write("app", "check.zig", "comptime {\n    @compileError(\"app is not fixed yet\");\n}\n");
    try w.git("app", &.{ "add", "." });
    try w.git("app", &.{ "commit", "--quiet", "-m", "Pin core" });
    try w.git("app", &.{ "push", "--quiet", "origin", "main" });
    for ([_][]const u8{ "core", "app" }) |dir| try w.change(dir, "### Fixed\n\n- A fix.\n");
    try w.f.write(".", "bay.work", ".{ .members = .{ \"core\", \"app\" } }\n");
    const stopped = try w.f.bay(".", &.{ "--workspace", "release" });
    try std.testing.expect(refused(stopped));
    try expectContains(stopped.stderr, "app is not fixed yet");
    try expectContains(stopped.stderr, "the plan stops above: nothing moved");
    try std.testing.expectEqual(1, std.mem.count(u8, stopped.stderr, "builds (made in a copy"));
    try std.testing.expectEqualStrings("", try w.remoteAt("core", "refs/tags/v0.1.1"));
    // app fixed: core's release commit, its inputs as they were, is not built again.
    try w.f.write("app", "check.zig", "comptime {}\n");
    try w.git("app", &.{ "add", "." });
    try w.git("app", &.{ "commit", "--quiet", "-m", "Fix app" });
    const train = try w.f.bay(".", &.{ "--workspace", "release" });
    if (!succeeded(train)) {
        std.debug.print("the train refused:\n{s}\n", .{train.stderr});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(1, std.mem.count(u8, train.stderr, "its release commit, at 0.1.1, built before at these inputs"));
    try std.testing.expectEqual(1, std.mem.count(u8, train.stderr, "its release commit, at 0.1.1, builds (made in a copy"));
    for ([_][]const u8{ "core", "app" }) |dir| try std.testing.expectEqualStrings(try w.head(dir), try w.remoteAt(dir, "refs/tags/v0.1.1"));
    try std.testing.expectError(error.FileNotFound, w.f.tmp.dir.access(w.f.io, ".zig-cache/bay/train-proven", .{}));
}

/// A workspace of core and app, app shipping core and not building, whose train stopped at
/// app once, core's release commit built: the start of a train run again.
fn stoppedAtApp(w: *World) !void {
    try w.package("core", "0.1.0", "");
    try w.package("app", "0.1.0", "");
    try std.testing.expect(succeeded(try w.f.bay("app", &.{ "add", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl("core")}) })));
    try w.f.write("app", "check.zig", "comptime {\n    @compileError(\"app is not fixed yet\");\n}\n");
    try w.git("app", &.{ "add", "." });
    try w.git("app", &.{ "commit", "--quiet", "-m", "Pin core" });
    try w.git("app", &.{ "push", "--quiet", "origin", "main" });
    for ([_][]const u8{ "core", "app" }) |dir| try w.change(dir, "### Fixed\n\n- A fix.\n");
    try w.f.write(".", "bay.work", ".{ .members = .{ \"core\", \"app\" } }\n");
    const first = try w.f.bay(".", &.{ "--workspace", "release" });
    try std.testing.expect(refused(first));
    try std.testing.expectEqual(1, std.mem.count(u8, first.stderr, "its release commit, at 0.1.1, builds (made in a copy"));
}

test "a train run again with another value of a variable its build reads builds its release commits again" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try stoppedAtApp(&w);
    try w.f.env.put("BAY_TEST_FLAVOUR", "another");
    const again = try w.f.bay(".", &.{ "--workspace", "release" });
    try std.testing.expect(refused(again));
    if (std.mem.count(u8, again.stderr, "its release commit, at 0.1.1, builds (made in a copy") != 1 or contains(again.stderr, "built before at these inputs")) {
        std.debug.print("core's release commit was not built again with another BAY_TEST_FLAVOUR:\n{s}\n", .{again.stderr});
        return error.TestUnexpectedResult;
    }
}

test "a train run again from another shell, its TERM another, builds no release commit its plan built" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try stoppedAtApp(&w);
    try w.f.env.put("TERM", "another-terminal");
    try w.f.env.put("SHLVL", "7");
    const again = try w.f.bay(".", &.{ "--workspace", "release" });
    try std.testing.expect(refused(again));
    if (std.mem.count(u8, again.stderr, "its release commit, at 0.1.1, built before at these inputs") != 1 or contains(again.stderr, "builds (made in a copy")) {
        std.debug.print("core's release commit was built again from another shell:\n{s}\n", .{again.stderr});
        return error.TestUnexpectedResult;
    }
}

/// The routes a train's member `repository` takes on GitHub: its base's runs read (`ran`, made
/// by runs `first` on at the commit `base` names, a ref file of its remote), its GitHub Release
/// published, and its caches warmed once the train is done: the account's other runs read, its
/// ci run dispatched on main and found there.
fn trainRoutes(a: std.mem.Allocator, repository: []const u8, first: u64, ran: [3]release_world.Ran, base: []const u8) ![]const FakeGitHub.Route {
    const at = try a.print("/repos/o/{s}", .{repository});
    const listed = try a.print("{{\"workflow_runs\":[{{\"id\":{d},\"head_sha\":\"{{head}}\",\"status\":\"queued\",\"created_at\":\"2999-01-01T00:00:00Z\",\"html_url\":\"https://github.com/o/{s}/actions/runs/{d}\"}}]}}", .{ first + 10, repository, first + 10 });
    const main = try std.Io.Dir.path.join(a, &.{ std.Io.Dir.path.dirname(std.Io.Dir.path.dirname(std.Io.Dir.path.dirname(base).?).?).?, "refs", "heads", "main" });
    const Reply = FakeGitHub.Reply;
    const warming = try a.dupe(FakeGitHub.Route, &.{
        // The account's other runs, read before a run with macOS jobs goes where the account's
        // runners are named: no repository of its own holds any.
        .{ .target = "/user/repos", .replies = try a.dupe(Reply, &.{.{ .status = .ok, .body = "[]" }}) },
        .{ .target = "/users/o/repos", .replies = try a.dupe(Reply, &.{.{ .status = .ok, .body = "[]" }}) },
        .{ .target = try a.print("{s}/actions/workflows/ci.yml/dispatches", .{at}), .replies = try a.dupe(Reply, &.{.{ .status = .no_content, .body = "" }}) },
        .{ .target = try a.print("{s}/actions/runs?", .{at}), .replies = try a.dupe(Reply, &.{.{ .status = .ok, .body = listed, .head = main }}) },
    });
    return release_world.baseRuns(a, try a.print("o/{s}", .{repository}), first, ran, base, try std.mem.concat(a, FakeGitHub.Route, &.{ warming, try release_world.published(a, try a.print("o/{s}", .{repository}), try a.print("https://github.com/o/{s}/releases/tag/v0.1.1", .{repository})) }));
}

/// Whether `fake` was asked to dispatch `repository`'s ci run on main, as a train warms the
/// caches of a member it moved there.
fn warmed(fake: *const FakeGitHub, a: std.mem.Allocator, repository: []const u8) !bool {
    const target = try a.print("/repos/o/{s}/actions/workflows/ci.yml/dispatches", .{repository});
    for (fake.seen.items) |seen| if (seen.method == .POST and std.mem.eql(u8, seen.target, target) and std.mem.eql(u8, seen.body, "{\"ref\":\"main\",\"inputs\":{\"tier\":\"ci\"}}")) return true;
    return false;
}

/// A member's base whose ci and nightly runs ended green, holding every job of its release tier
/// between them: no release run.
const green: [3]release_world.Ran = .{ .{ .ended = "success" }, .none, .{ .ended = "success" } };

test "a train releases each member on the green runs of the head it is cut from; one whose runs are not green is refused with nothing of it made, and a member not depending on it is released still" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    // core and b, both on GitHub, neither pinning the other, each change landed.
    for ([_][]const u8{ "core", "b" }) |dir| {
        try w.package(dir, "0.1.0", "");
        _ = try onGitHub(&w, dir);
        try w.change(dir, "### Fixed\n\n- A fix.\n");
        try w.git(dir, &.{ "push", "--quiet", "origin", "main" });
    }
    try w.f.write(".", "bay.work", ".{ .members = .{ \"core\", \"b\" } }\n");
    const home = try w.path("ssh-home");
    const core_base = try w.head("core");
    // The account's runners in a file bay cannot read: refused, dry or not, before anything moves.
    const config = fixture.config_dir;
    try w.f.tmp.dir.createDirPath(w.f.io, config);
    try w.f.write(config, "runners.zon", ".{ .jobs = 20, .macos = 5, .keep = .{ .jobs = 20 } }\n");
    for ([_][]const []const u8{ &.{ "--workspace", "release", "--dry-run" }, &.{ "--workspace", "release" } }) |train| {
        const unread = try w.f.bay(".", train);
        try std.testing.expect(refused(unread));
        try expectContains(unread.stderr, "runners.zon: it keeps 20 of 20 runners, which leaves a batch none");
    }
    try std.testing.expectEqualStrings(core_base, try w.head("core"));
    try w.f.write(config, "runners.zon", ".{ .jobs = 20, .macos = 5, .keep = .{ .jobs = 6, .macos = 2 } }\n");
    var fake: FakeGitHub = try .init(w.f.io);
    defer fake.server.deinit(w.f.io);
    const routes = try std.mem.concat(a, FakeGitHub.Route, &.{
        try trainRoutes(a, "core", 11, .{ .{ .ended = "success" }, .{ .ended = "failure" }, .{ .ended = "failure" } }, try std.Io.Dir.path.join(a, &.{ home, "o", "core.git", "refs", "heads", "main" })),
        try trainRoutes(a, "b", 21, green, try std.Io.Dir.path.join(a, &.{ home, "o", "b.git", "refs", "heads", "main" })),
    });
    // The dry run refuses core as the run does, and dispatches and releases nothing.
    const dry = try fake.routed(&w, ".", &.{ "--workspace", "release", "--dry-run" }, "t", routes);
    try std.testing.expect(refused(dry));
    try expectContains(dry.stderr, "its release run https://github.com/o/core/actions/runs/12 ended failure");
    try expectContains(dry.stderr, "core: the train would refuse it in its turn");
    for (fake.seen.items) |seen| try std.testing.expectEqual(.GET, seen.method);
    const run = try fake.routed(&w, ".", &.{ "--workspace", "release" }, "t", routes);
    try std.testing.expect(refused(run));
    // core: refused before its version commit was made, its main and tags as they were.
    try std.testing.expectEqualStrings(core_base, try w.head("core"));
    try std.testing.expectEqualStrings(core_base, try w.remoteAt("core", "refs/heads/main"));
    try std.testing.expectEqualStrings("", try w.remoteAt("core", "refs/tags/v0.1.1"));
    try expectContains(run.stderr, "its release run https://github.com/o/core/actions/runs/12 ended failure");
    try expectContains(run.stderr, "core: failed");
    // b: released on its base's runs, its tag naming them.
    try std.testing.expectEqualStrings(try w.head("b"), try w.remoteAt("b", "refs/tags/v0.1.1"));
    try std.testing.expectEqualStrings("v0.1.1\n\nProved-by: https://github.com/o/b/actions/runs/21\nProved-by: https://github.com/o/b/actions/runs/23", try w.out("b", &.{ "for-each-ref", "--format=%(contents)", "refs/tags/v0.1.1" }));
    try expectContains(run.stderr, "b: released v0.1.1");
    // No run is dispatched for a release: b, released, has its caches on main warmed by a ci run
    // there, the one dispatch; core, refused, none.
    for (fake.seen.items) |seen| if (std.mem.endsWith(u8, seen.target, "/dispatches")) try std.testing.expectEqualStrings("{\"ref\":\"main\",\"inputs\":{\"tier\":\"ci\"}}", seen.body);
    try std.testing.expect(try warmed(&fake, a, "b"));
    try std.testing.expect(!try warmed(&fake, a, "core"));
    // As its plan holds, three jobs at once, one of them on macOS, and one more: the account's other
    // runs were read for that one, whose runners are named.
    try expectContains(run.stderr, "b on main: its ci run (ci tier, 4 jobs, 1 on macOS) dispatched at ");
    var read_account = false;
    for (fake.seen.items) |seen| if (std.mem.startsWith(u8, seen.target, "/user/repos?")) {
        read_account = true;
    };
    try std.testing.expect(read_account);
}

test "a train's member moves its pin of a batch member from the head that member was cut from onto its version commit, and is released on its own base's runs; a pin of another commit of it is refused, the member put back" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    // b ships core; both on GitHub.
    try w.package("core", "0.1.0", "");
    const bare_core = try onGitHub(&w, "core");
    try w.package("b", "0.1.0", "");
    const bare_b = try onGitHub(&w, "b");
    // b's workflow runs its ci tier on no dispatch: no ci run warms its caches.
    try w.f.write("b", "ci/plan.json", try std.mem.replaceOwned(u8, a, release_world.hosted_plan, "\"name\": \"ci\", \"dispatch\": true", "\"name\": \"ci\", \"dispatch\": false"));
    try w.git("b", &.{ "commit", "--quiet", "-am", "No ci run by hand" });
    try w.change("core", "### Fixed\n\n- A fix.\n");
    try w.git("core", &.{ "push", "--quiet", "origin", "main" });
    const core_url = try std.mem.replaceOwned(u8, a, bare_core, "\\", "/");
    const core_repository = try a.print("git+file://{s}{s}", .{ if (core_url[0] == '/') "" else "/", core_url });
    // b developed with core's landed head, the head core's release is cut from; then an older one.
    const core_base = try w.head("core");
    const core_older = try w.out("core", &.{ "rev-parse", "HEAD~1" });
    try std.testing.expect(succeeded(try w.f.bay("b", &.{ "add", try a.print("{s}#{s}", .{ core_repository, core_older }) })));
    try w.git("b", &.{ "add", "." });
    try w.git("b", &.{ "commit", "--quiet", "-m", "Develop with core" });
    try w.change("b", "### Fixed\n\n- A fix.\n");
    try w.git("b", &.{ "push", "--quiet", "origin", "main" });
    try w.f.write(".", "bay.work", ".{ .members = .{ \"core\", \"b\" } }\n");
    var fake: FakeGitHub = try .init(w.f.io);
    defer fake.server.deinit(w.f.io);
    const core_main = try std.Io.Dir.path.join(a, &.{ bare_core, "refs", "heads", "main" });
    const b_main = try std.Io.Dir.path.join(a, &.{ bare_b, "refs", "heads", "main" });

    // b pins core at a commit before core's base: b's runs ran with other code of core than its
    // release. The dry run says so, moving nothing.
    const b_start = try w.head("b");
    const dry = try fake.routed(&w, ".", &.{ "--workspace", "release", "--dry-run" }, "t", try std.mem.concat(a, FakeGitHub.Route, &.{
        try trainRoutes(a, "core", 11, green, core_main),
        try trainRoutes(a, "b", 21, green, b_main),
    }));
    try std.testing.expect(refused(dry));
    try expectContains(dry.stderr, try a.print("v0.1.1 would move core's pin from {s} onto {s} cut, and is proved by runs that ran with the first: it adds lib.zig", .{ core_older[0..12], core_base[0..12] }));
    try expectContains(dry.stderr, "b: the train would refuse it in its turn");
    try expectLacks(dry.stderr, "core: the train would refuse it");
    try std.testing.expectEqualStrings(core_base, try w.head("core"));
    try std.testing.expectEqualStrings("", try w.remoteAt("core", "refs/tags/v0.1.1"));
    // Its run refuses b at its version commit, put back, nothing of it landed; core is released.
    const first = try fake.routed(&w, ".", &.{ "--workspace", "release" }, "t", try std.mem.concat(a, FakeGitHub.Route, &.{
        try trainRoutes(a, "core", 11, green, core_main),
        try trainRoutes(a, "b", 21, green, b_main),
    }));
    try std.testing.expect(refused(first));
    const core_released = try w.head("core");
    try std.testing.expectEqualStrings(core_base, try w.out("core", &.{ "rev-parse", "HEAD~1" }));
    try std.testing.expectEqualStrings(core_released, try w.remoteAt("core", "refs/tags/v0.1.1"));
    // Warmed with no runners named: there is no count for its macOS job to fit in, and none is read.
    try std.testing.expect(try warmed(&fake, a, "core"));
    for (fake.seen.items) |seen| try std.testing.expect(!std.mem.startsWith(u8, seen.target, "/user"));
    try expectContains(first.stderr, try a.print("it moves core's pin from {s} onto {s}, which is not that commit cut: it adds lib.zig", .{ core_older[0..12], core_released[0..12] }));
    try std.testing.expectEqualStrings(b_start, try w.head("b"));
    try std.testing.expectEqualStrings(b_start, try w.remoteAt("b", "refs/heads/main"));
    try std.testing.expectEqualStrings("", try w.remoteAt("b", "refs/tags/v0.1.1"));
    try expectContains(first.stderr, "b: failed");

    // b develops with core's base, landed, its runs green there: the train releases b, its pin
    // moved from core's base onto core's version commit as core's tag names it.
    // Developed outside the workspace, whose tidy would pin core at its release.
    try w.f.tmp.dir.deleteFile(w.f.io, "bay.work");
    try std.testing.expect(succeeded(try w.f.bay("b", &.{ "add", try a.print("{s}#{s}", .{ core_repository, core_base }) })));
    try w.git("b", &.{ "add", "." });
    try w.git("b", &.{ "commit", "--quiet", "-m", "Develop with core's base" });
    try w.git("b", &.{ "push", "--quiet", "origin", "main" });
    const b_base = try w.head("b");
    // core's own: released already, its GitHub Release read as finished; b alone moves.
    try w.f.write(".", "bay.work", ".{ .members = .{ \"core\", \"b\" } }\n");
    const core_release = try release_world.finished(a, "o/core", "v0.1.1", "https://github.com/o/core/releases/tag/v0.1.1", &.{ 11, 13 });
    const second = try fake.routed(&w, ".", &.{ "--workspace", "release" }, "t", try std.mem.concat(a, FakeGitHub.Route, &.{ core_release, try trainRoutes(a, "b", 31, green, b_main) }));
    if (!succeeded(second)) std.debug.print("the train refused:\n{s}\n", .{second.stderr});
    try std.testing.expect(succeeded(second));
    try std.testing.expectEqualStrings(b_base, try w.out("b", &.{ "rev-parse", "HEAD~2" }));
    try std.testing.expectEqualStrings("Pin core 0.1.1", try w.out("b", &.{ "log", "-1", "--skip=1", "--format=%s" }));
    try std.testing.expectEqualStrings(try w.head("b"), try w.remoteAt("b", "refs/tags/v0.1.1"));
    try expectContains(try w.read("b", "build.zig.zon"), try a.print("?ref=v0.1.1#{s}\"", .{core_released}));
    try expectContains(try w.read("b", "CHANGELOG.md"), try a.print("## [0.1.1] - {s}\n\n### Changed\n\n- Pins core 0.1.1.\n", .{try today(a)}));
    try std.testing.expectEqualStrings("v0.1.1\n\nProved-by: https://github.com/o/b/actions/runs/31\nProved-by: https://github.com/o/b/actions/runs/33", try w.out("b", &.{ "for-each-ref", "--format=%(contents)", "refs/tags/v0.1.1" }));
    // b, whose ci tier no dispatch runs, is not warmed.
    try std.testing.expect(!try warmed(&fake, a, "b"));
}

/// a; b ships a; c ships b, each released at 0.1.0 and in one workspace, a with a change.
fn chain(w: *World) !void {
    try w.package("a", "0.1.0", "");
    for ([_][]const u8{ "b", "c" }, [_][]const u8{ "a", "b" }) |dir, dependency| {
        try w.package(dir, "0.1.0", "");
        try std.testing.expect(succeeded(try w.f.bay(dir, &.{ "add", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl(dependency)}) })));
        try w.git(dir, &.{ "add", "." });
        try w.git(dir, &.{ "commit", "--quiet", "-m", "Pin" });
        try w.git(dir, &.{ "push", "--quiet", "origin", "main" });
    }
    try w.change("a", "### Fixed\n\n- A fix.\n");
    try w.f.write(".", "bay.work", chain_work);
}

const chain_work = ".{ .members = .{ \"c\", \"b\", \"a\" } }\n";
const chain_members = [_][]const u8{ "a", "b", "c" };

/// The train's `args`, which must succeed.
fn trainIn(w: *World, args: []const []const u8) !std.process.RunResult {
    const ran = try w.f.bay(".", try std.mem.concat(w.f.a, []const u8, &.{ &.{ "--workspace", "release" }, args }));
    if (succeeded(ran)) return ran;
    std.debug.print("the train refused:\n{s}\n", .{ran.stderr});
    return error.TestUnexpectedResult;
}

/// Every package the caches hold taken away: Zig's own, and each member's unpacked copies.
fn clearPackages(w: *World) !void {
    try w.f.tmp.dir.deleteTree(w.f.io, "zig-global/p");
    for (chain_members) |dir| for ([_][]const u8{ "zig-pkg", ".zig-cache" }) |held| try w.f.tmp.dir.deleteTree(w.f.io, try w.f.a.print("{s}/{s}", .{ dir, held }));
}

/// Fails unless each member's remote is at `mains` and has no tag of `version`.
fn expectNothingOut(w: *World, mains: [3][]const u8, version: []const u8) !void {
    for (chain_members, mains) |dir, main| {
        try std.testing.expectEqualStrings(main, try w.remoteAt(dir, "refs/heads/main"));
        try std.testing.expectEqualStrings("", try w.remoteAt(dir, try w.f.a.print("refs/tags/{s}", .{version})));
    }
}

test "one train releases a member and another whose landed head pins it at the commit it is cut from, each on its own base's runs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    // b's change needs core's, which is in no release: b's landed head pins core's landed head.
    try w.package("core", "0.1.0", "");
    const bare_core = try onGitHub(&w, "core");
    try w.package("b", "0.1.0", "");
    const bare_b = try onGitHub(&w, "b");
    try w.change("core", "### Fixed\n\n- A fix.\n");
    try w.git("core", &.{ "push", "--quiet", "origin", "main" });
    const core_base = try w.head("core");
    const core_url = try std.mem.replaceOwned(u8, a, bare_core, "\\", "/");
    try std.testing.expect(succeeded(try w.f.bay("b", &.{ "add", try a.print("git+file://{s}{s}#{s}", .{ if (core_url[0] == '/') "" else "/", core_url, core_base }) })));
    try w.git("b", &.{ "add", "." });
    try w.git("b", &.{ "commit", "--quiet", "-m", "Develop with core's base" });
    try w.change("b", "### Fixed\n\n- A fix.\n");
    try w.git("b", &.{ "push", "--quiet", "origin", "main" });
    const b_base = try w.head("b");
    try w.f.write(".", "bay.work", ".{ .members = .{ \"core\", \"b\" } }\n");
    var fake: FakeGitHub = try .init(w.f.io);
    defer fake.server.deinit(w.f.io);
    const routes = try std.mem.concat(a, FakeGitHub.Route, &.{
        try trainRoutes(a, "core", 11, green, try std.Io.Dir.path.join(a, &.{ bare_core, "refs", "heads", "main" })),
        try trainRoutes(a, "b", 21, green, try std.Io.Dir.path.join(a, &.{ bare_b, "refs", "heads", "main" })),
    });
    // The plan takes the pin as the train moves it; the run releases both.
    const dry = try fake.routed(&w, ".", &.{ "--workspace", "release", "--dry-run" }, "t", routes);
    if (!succeeded(dry)) std.debug.print("the plan refused:\n{s}\n", .{dry.stderr});
    try std.testing.expect(succeeded(dry));
    try std.testing.expectEqualStrings(b_base, try w.head("b"));
    const train = try fake.routed(&w, ".", &.{ "--workspace", "release" }, "t", routes);
    if (!succeeded(train)) std.debug.print("the train refused:\n{s}\n", .{train.stderr});
    try std.testing.expect(succeeded(train));
    const core_released = try w.head("core");
    try std.testing.expectEqualStrings(core_base, try w.out("core", &.{ "rev-parse", "HEAD~1" }));
    try std.testing.expectEqualStrings(core_released, try w.remoteAt("core", "refs/tags/v0.1.1"));
    try std.testing.expectEqualStrings(try w.head("b"), try w.remoteAt("b", "refs/tags/v0.1.1"));
    try w.git("b", &.{ "merge-base", "--is-ancestor", b_base, "v0.1.1" });
    try expectContains(try w.read("b", "build.zig.zon"), try a.print("?ref=v0.1.1#{s}\"", .{core_released}));
    try std.testing.expectEqualStrings("v0.1.1\n\nProved-by: https://github.com/o/b/actions/runs/21\nProved-by: https://github.com/o/b/actions/runs/23", try w.out("b", &.{ "for-each-ref", "--format=%(contents)", "refs/tags/v0.1.1" }));
}

test "a train held with --no-push puts nothing on a remote, each member pinned at the one held before it, and the next train lands and tags them and checks none again" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    try chain(&w);
    var mains: [3][]const u8 = undefined;
    for (&mains, chain_members) |*main, dir| main.* = try w.remoteAt(dir, "refs/heads/main");
    const start = try w.head("a");
    // A machine that gates b as well would fetch a's held version, which no remote has.
    try w.f.tmp.dir.createDirPath(w.f.io, fixture.config_dir);
    try w.f.write(fixture.config_dir, "machines.zon", ".{ .{ .name = \"elsewhere\", .bay = .{\"bay\"}, .directory = \"/nowhere\" } }\n");
    const there = try w.f.bay(".", &.{ "--workspace", "release", "--no-push" });
    try std.testing.expect(refused(there));
    try expectContains(there.stderr, "b: it is gated on elsewhere (machines.zon) as well, which could not fetch its pin of a 0.1.1, held here and on no remote: nothing moved. Land a 0.1.1 first, then hold b");
    try std.testing.expectEqualStrings(start, try w.head("a"));
    try w.f.tmp.dir.deleteFile(w.f.io, fixture.config_dir ++ "/machines.zon");

    const held = try trainIn(&w, &.{"--no-push"});
    try expectNothingOut(&w, mains, "v0.1.1");
    var heads: [3][]const u8 = undefined;
    for (&heads, chain_members) |*head, dir| {
        head.* = try w.head(dir);
        try std.testing.expectEqualStrings("Release v0.1.1", try w.out(dir, &.{ "log", "-1", "--format=%s" }));
        try std.testing.expectEqual(1, try w.gated(head.*));
        try expectContains(held.stderr, try a.print("{s}: held v0.1.1 at {s}", .{ dir, head.*[0..12] }));
        // Recorded with the hash Zig gives its package.
        try std.testing.expect(std.mem.startsWith(u8, try w.gateRecord(dir, "v0.1.1"), try a.print("{s}\n{s}-0.1.1-", .{ head.*, dir })));
    }
    // Each pinned as the tag will pin it.
    try expectContains(try w.read("b", "build.zig.zon"), try a.print("?ref=v0.1.1#{s}\"", .{heads[0]}));
    try expectContains(try w.read("c", "build.zig.zon"), try a.print("?ref=v0.1.1#{s}\"", .{heads[1]}));

    // Outside its workspace b pins a tag that is not there, held or not.
    try w.f.tmp.dir.deleteFile(w.f.io, "bay.work");
    for ([_][]const []const u8{ &.{}, &.{"--no-push"} }) |args| {
        const alone = try w.releaseIn("b", args);
        try std.testing.expect(refused(alone));
        try expectContains(alone.stderr, "a (a Zig package: v0.1.1 is no tag at ");
    }
    try w.f.write(".", "bay.work", chain_work);
    // Another clone of the three holds nothing: refused before anything of the first is out.
    try w.f.tmp.dir.createDirPath(w.f.io, "other");
    for (chain_members) |dir| {
        const clone = try a.print("other/{s}", .{dir});
        try w.git(".", &.{ "clone", "--quiet", dir, clone });
        try w.git(clone, &.{ "remote", "set-url", "origin", try w.sshUrl(dir) });
    }
    try w.f.write("other", "bay.work", chain_work);
    const elsewhere = try w.f.bay("other", &.{ "--workspace", "release" });
    try std.testing.expect(refused(elsewhere));
    try expectContains(elsewhere.stderr, try a.print("b pins a 0.1.1 at {s}, which no tag names and which is not what is held of it here", .{heads[0][0..12]}));
    try expectNothingOut(&w, mains, "v0.1.1");

    // The caches cleared meanwhile: each held package is put there again from its own clone, by a
    // dry run as well, and as it was recorded.
    try clearPackages(&w);
    const dry = try trainIn(&w, &.{"--dry-run"});
    for (chain_members) |dir| {
        const hash = std.mem.trimEnd(u8, (try w.gateRecord(dir, "v0.1.1"))[heads[0].len + 1 ..], "\n");
        try w.f.tmp.dir.access(w.f.io, try a.print("zig-global/p/{s}.tar.gz", .{hash}), .{});
    }
    try expectContains(dry.stdout, "2. b 0.1.1: held here at HEAD, checked already\n   then: landed on origin/main and tagged, with no check again\n");
    try expectNothingOut(&w, mains, "v0.1.1");
    try clearPackages(&w);
    // a landed and its tag refused: still held, as b pins it so, and the next train takes it up.
    const hook = "remotes/a.git/hooks/update";
    try release_world.refusing(&w, hook);
    try w.f.write(".", hook, "#!/bin/sh\ncase \"$1\" in refs/tags/*) exit 1 ;; esac\n");
    const untagged = try w.f.bay(".", &.{ "--workspace", "release" });
    try std.testing.expect(refused(untagged));
    try std.testing.expectEqualStrings(heads[0], try w.remoteAt("a", "refs/heads/main"));
    try std.testing.expectEqualStrings("", try w.remoteAt("a", "refs/tags/v0.1.1"));
    try std.testing.expectEqualStrings(mains[1], try w.remoteAt("b", "refs/heads/main"));
    try w.f.tmp.dir.deleteFile(w.f.io, hook);
    const landed = try trainIn(&w, &.{});
    try expectLacks(landed.stderr, "its release commit, at 0.1.1, builds");
    try expectLacks(landed.stderr, "is dated");
    for (heads, chain_members) |head, dir| {
        try std.testing.expectEqualStrings(head, try w.head(dir));
        try std.testing.expectEqualStrings(head, try w.remoteAt(dir, "refs/heads/main"));
        try std.testing.expectEqualStrings(head, try w.remoteAt(dir, "refs/tags/v0.1.1"));
        try std.testing.expectEqual(1, try w.gated(head));
        try std.testing.expectEqualStrings("", try w.gateRecord(dir, "v0.1.1"));
    }
    try std.testing.expect(std.mem.find(u8, landed.stderr, "released a v0.1.1").? < std.mem.find(u8, landed.stderr, "released b v0.1.1").?);
    try std.testing.expect(std.mem.find(u8, landed.stderr, "released b v0.1.1").? < std.mem.find(u8, landed.stderr, "released c v0.1.1").?);
}

test "a member of a held train changed since is checked again and the members after it re-pinned onto it; one cut again stops the train before anything is out, until the batch is held again" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    try chain(&w);
    var mains: [3][]const u8 = undefined;
    for (&mains, chain_members) |*main, dir| main.* = try w.remoteAt(dir, "refs/heads/main");
    _ = try trainIn(&w, &.{"--no-push"});
    const first = [_][]const u8{ try w.head("a"), try w.head("b"), try w.head("c") };
    // b's version commit made again, dated another day.
    const day = try today(a);
    try w.f.write("b", "lib.zig", "// cut again\n");
    try w.f.write("b", "CHANGELOG.md", try std.mem.replaceOwned(u8, a, try w.read("b", "CHANGELOG.md"), day, "2026-01-02"));
    try w.git("b", &.{ "add", "." });
    try w.git("b", &.{ "commit", "--quiet", "--amend", "--no-edit" });
    const again = try w.head("b");
    // a is as it was held, and would go first: nothing of it is out.
    for ([_][]const []const u8{ &.{ "--workspace", "release", "--dry-run" }, &.{ "--workspace", "release" } }) |args| {
        const stopped = try w.f.bay(".", args);
        try std.testing.expect(refused(stopped));
        try expectContains(stopped.stderr, try a.print("b's v0.1.1 was held at {s}, which its branch no longer has", .{first[1][0..12]}));
        try expectNothingOut(&w, mains, "v0.1.1");
    }
    // Held again: a as it is, b checked, c moved onto it, on top of its version commit.
    _ = try trainIn(&w, &.{"--no-push"});
    try expectNothingOut(&w, mains, "v0.1.1");
    try std.testing.expectEqualStrings(first[0], try w.head("a"));
    try std.testing.expectEqual(1, try w.gated(first[0]));
    try std.testing.expectEqualStrings(again, try w.head("b"));
    try std.testing.expectEqual(1, try w.gated(again));
    try std.testing.expect(std.mem.startsWith(u8, try w.gateRecord("b", "v0.1.1"), try a.print("{s}\nb-0.1.1-", .{again})));
    const moved = try w.head("c");
    try std.testing.expectEqualStrings(first[2], try w.out("c", &.{ "rev-parse", "HEAD~1" }));
    try expectContains(try w.read("c", "build.zig.zon"), try a.print("?ref=v0.1.1#{s}\"", .{again}));
    try std.testing.expectEqual(1, std.mem.count(u8, try w.read("c", "CHANGELOG.md"), "- Pins b 0.1.1."));
    // Its other day is said before anything is out, and left to whoever releases.
    const landed = try trainIn(&w, &.{});
    const dated = std.mem.find(u8, landed.stderr, try a.print("b 0.1.1 is dated 2026-01-02, the day it was held, and today is {s}", .{day})) orelse {
        std.debug.print("no word of b's day in:\n{s}\n", .{landed.stderr});
        return error.TestUnexpectedResult;
    };
    try std.testing.expect(dated < std.mem.find(u8, landed.stderr, "'s version commit").?);
    for ([_][]const u8{ first[0], again, moved }, chain_members) |head, dir| {
        try std.testing.expectEqualStrings(head, try w.remoteAt(dir, "refs/tags/v0.1.1"));
        try std.testing.expectEqual(1, try w.gated(head));
    }

    // Held, then a fix of b on top of its version commit, in the version's own section: the train
    // that lands them checks b there and moves c onto it.
    try w.change("a", "### Fixed\n\n- Another fix.\n");
    _ = try trainIn(&w, &.{"--no-push"});
    const second = [_][]const u8{ try w.head("a"), try w.head("b"), try w.head("c") };
    try w.f.write("b", "CHANGELOG.md", try std.mem.replaceOwned(u8, a, try w.read("b", "CHANGELOG.md"), "- Pins a 0.1.2.\n", "- Pins a 0.1.2.\n- A late fix.\n"));
    try w.git("b", &.{ "commit", "--quiet", "-am", "A late fix" });
    const fixed = try w.head("b");
    _ = try trainIn(&w, &.{});
    try std.testing.expectEqualStrings(second[0], try w.remoteAt("a", "refs/tags/v0.1.2"));
    try std.testing.expectEqual(1, try w.gated(second[0]));
    try std.testing.expectEqualStrings(fixed, try w.remoteAt("b", "refs/tags/v0.1.2"));
    try std.testing.expectEqual(1, try w.gated(fixed));
    try std.testing.expectEqualStrings(try w.head("c"), try w.remoteAt("c", "refs/tags/v0.1.2"));
    try std.testing.expectEqualStrings(second[2], try w.out("c", &.{ "rev-parse", "HEAD~1" }));
    try expectContains(try w.read("c", "build.zig.zon"), try a.print("?ref=v0.1.2#{s}\"", .{fixed}));
}

test "a train held with --no-push asks GitHub nothing, and the train that lands it reads each member's runs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    // b ships core, pinned at the head core's release is cut from; both on GitHub.
    try w.package("core", "0.1.0", "");
    const bare_core = try onGitHub(&w, "core");
    try w.package("b", "0.1.0", "");
    const bare_b = try onGitHub(&w, "b");
    try w.change("core", "### Fixed\n\n- A fix.\n");
    try w.git("core", &.{ "push", "--quiet", "origin", "main" });
    const core_url = try std.mem.replaceOwned(u8, a, bare_core, "\\", "/");
    const core_base = try w.head("core");
    try std.testing.expect(succeeded(try w.f.bay("b", &.{ "add", try a.print("git+file://{s}{s}#{s}", .{ if (core_url[0] == '/') "" else "/", core_url, core_base }) })));
    try w.git("b", &.{ "add", "." });
    try w.git("b", &.{ "commit", "--quiet", "-m", "Ship core" });
    try w.git("b", &.{ "push", "--quiet", "origin", "main" });
    const b_base = try w.head("b");
    try w.f.write(".", "bay.work", ".{ .members = .{ \"core\", \"b\" } }\n");
    // No GitHub answers here.
    _ = try trainIn(&w, &.{"--no-push"});
    const heads = [_][]const u8{ try w.head("core"), try w.head("b") };
    try std.testing.expectEqualStrings(core_base, try w.remoteAt("core", "refs/heads/main"));
    try std.testing.expectEqualStrings(b_base, try w.remoteAt("b", "refs/heads/main"));
    var fake: FakeGitHub = try .init(w.f.io);
    defer fake.server.deinit(w.f.io);
    const landed = try fake.routed(&w, ".", &.{ "--workspace", "release" }, "t", try std.mem.concat(a, FakeGitHub.Route, &.{
        try trainRoutes(a, "core", 11, green, try std.Io.Dir.path.join(a, &.{ bare_core, "refs", "heads", "main" })),
        try trainRoutes(a, "b", 21, green, try std.Io.Dir.path.join(a, &.{ bare_b, "refs", "heads", "main" })),
    }));
    if (!succeeded(landed)) std.debug.print("the train refused:\n{s}\n", .{landed.stderr});
    try std.testing.expect(succeeded(landed));
    for (heads, [_][]const u8{ "core", "b" }, [_]usize{ 11, 21 }) |head, dir, run| {
        try std.testing.expectEqualStrings(head, try w.remoteAt(dir, "refs/tags/v0.1.1"));
        try expectContains(landed.stderr, "was checked green here; landing it");
        try expectContains(try w.out(dir, &.{ "for-each-ref", "--format=%(contents)", "refs/tags/v0.1.1" }), try a.print("Proved-by: https://github.com/o/{s}/actions/runs/{d}\n", .{ dir, run }));
    }
}
