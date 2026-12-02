//! `bay release` of a workspace's train end to end: its members released in order, each
//! pinned at the release before it; a development pin the member's origin does not hold
//! refused; each member built on the pins the train moved it to, before anything moves and
//! only again when its inputs changed; a member's maintenance line released from its
//! line's branch; and the version commits landed and proved on GitHub as they land, each
//! tagged as its run is green, and none dispatched once a member it depends on is red.
const std = @import("std");
const fixture = @import("fixture.zig");
const refused = fixture.refused;
const succeeded = fixture.succeeded;
const release_world = @import("release_world.zig");
const World = release_world.World;
const contains = release_world.contains;
const today = release_world.today;
const familyPolicy = release_world.familyPolicy;
const FakeGitHub = release_world.FakeGitHub;
const onGitHub = release_world.onGitHub;
const holdPushes = release_world.holdPushes;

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
    try familyPolicy(&w, "b", "family");
    try w.change("a", "### Breaking\n\n- A new line.\n");
    try std.testing.expect(succeeded(try w.releaseIn("a", &.{})));
    const a_main = try w.remoteAt("a", "refs/heads/main");
    // a's 0.1 line takes a fix on its branch, made from its last tag.
    try w.git("a", &.{ "checkout", "--quiet", "-b", "line/0.1", "v0.1.0" });
    try w.f.tmp.dir.createDirPath(w.f.io, "a/ci");
    try w.f.write("a", "ci/preflight.json", "{\n  \"policy\": \"family\",\n  \"glint\": {}\n}\n");
    try w.git("a", &.{ "add", "." });
    try w.git("a", &.{ "commit", "--quiet", "-m", "Policy" });
    try w.git("a", &.{ "push", "--quiet", "--set-upstream", "origin", "line/0.1" });
    try w.change("a", "### Fixed\n\n- A fix on the old line.\n");
    try w.git("a", &.{ "push", "--quiet" });
    try w.f.write(".", "bay.work", ".{ .members = .{ \"b\", \"a\" } }\n");
    const train = try w.f.bay(".", &.{ "--workspace", "release" });
    if (!succeeded(train)) std.debug.print("{s}\n", .{train.stderr});
    try std.testing.expect(succeeded(train));
    try std.testing.expect(contains(train.stdout, "1. a 0.1.0 -> 0.1.1 (fix): its [Unreleased] section\n"));
    try std.testing.expect(contains(train.stdout, "landed on origin/line/0.1"));
    // a's patch landed and tagged on its line's branch; its default branch is as it was.
    try std.testing.expectEqualStrings(try w.head("a"), try w.remoteAt("a", "refs/heads/line/0.1"));
    try std.testing.expectEqualStrings(try w.head("a"), try w.out("a", &.{ "rev-parse", "v0.1.1^{commit}" }));
    try std.testing.expectEqualStrings(a_main, try w.remoteAt("a", "refs/heads/main"));
    // b pins a at the patch, its own release on its default branch.
    try std.testing.expect(contains(try w.read("b", "build.zig.zon"), "?ref=v0.1.1#"));
    try std.testing.expectEqualStrings(try w.head("b"), try w.remoteAt("b", "refs/heads/main"));
    try std.testing.expectEqualStrings(try w.head("b"), try w.out("b", &.{ "rev-parse", "v0.1.1^{commit}" }));
}

test "a workspace's train releases its members in order, each pinned at the release before it" {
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
    // Each member says it is the family's, in its own ci/preflight.json; one that does not, or
    // names another policy, refuses the train before anything moves, its dry run too.
    for ([_][]const u8{ "b", "c" }) |dir| try familyPolicy(&w, dir, "family");
    for ([_]struct { []const u8, []const u8 }{
        .{ "", "the train releases the family's packages, and a has no \"policy\": \"family\" in ci/preflight.json: add it to each, so preflight gates it as the family's" },
        .{ "famliy", "the train releases the family's packages, and the one policy is \"family\": a (\"famliy\") names another in ci/preflight.json" },
    }) |case| {
        const policy, const said = case;
        if (policy.len != 0) try familyPolicy(&w, "a", policy);
        for ([_][]const []const u8{ &.{ "--workspace", "release", "--dry-run" }, &.{ "--workspace", "release" } }) |args| {
            const off = try w.f.bay(".", args);
            try std.testing.expect(refused(off));
            try std.testing.expect(contains(off.stderr, said));
        }
    }
    try familyPolicy(&w, "a", "family");
    try w.change("a", "### Fixed\n\n- A fix.\n");
    const heads = [_][]const u8{ try w.head("a"), try w.head("b"), try w.head("c") };
    // One member released alone would gate with the others' trees in place of its pins.
    const alone = try w.releaseIn("a", &.{});
    try std.testing.expect(refused(alone));
    try std.testing.expect(contains(alone.stderr, "bay.work holds this package with c and b: their trees would stand in for the pins"));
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
        "   then: pinned at the version commits of the batch members it depends on; v0.1.1 written from its section and committed; configured and built here (bay fetch, bay check) and landed on origin/main; gated here before it lands, and tagged, after the batch members it pins are tagged\n",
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
        try std.testing.expect(contains(try w.read(dir, "build.zig.zon"), "?ref=v0.1.1#"));
        // What follows from the pins made again with them, in the re-pin's commit.
        try std.testing.expectEqualStrings(try w.out(dir, &.{ "show", "HEAD^:build.zig.zon" }), try w.out(dir, &.{ "show", "HEAD^:pins.txt" }));
        try std.testing.expect(contains(try w.read(dir, "CHANGELOG.md"), try w.f.a.print("## [0.1.1] - {s}\n\n### Changed\n\n- Pins {s} 0.1.1.\n", .{ try today(w.f.a), dependency })));
        try std.testing.expectEqualStrings("Release v0.1.1", try w.out(dir, &.{ "log", "-1", "--format=%s" }));
        try std.testing.expectEqualStrings(try w.f.a.print("Pin {s} 0.1.1", .{dependency}), try w.out(dir, &.{ "log", "-1", "--format=%s", "HEAD^" }));
    }
    // Each gated on what its release publishes. a went first, developed with c, which ships b,
    // which ships a: its release was gated with c and b at its pins (c v0.1.0), not their trees.
    const a_release = try w.remoteAt("a", "refs/tags/v0.1.1");
    for ([_][]const u8{ "b", "c" }) |dir| try std.testing.expect(contains(try w.gatedPinned(a_release), try w.real(dir)));
    // b ships a, released before it: gated on a's new tag, its tree, and c, not yet released, at its pin.
    const b_pinned = try w.gatedPinned(try w.remoteAt("b", "refs/tags/v0.1.1"));
    try std.testing.expect(std.mem.find(u8, b_pinned, try w.real("a")) == null);
    try std.testing.expect(contains(b_pinned, try w.real("c")));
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
    for ([_][]const u8{ "tool", "user" }) |dir| try familyPolicy(&w, dir, "family");
    try w.change("user", "### Fixed\n\n- A fix.\n");
    try w.f.write(".", "bay.work", ".{ .members = .{ \"tool\", \"user\" } }\n");
    const head = try w.head("user");
    for ([_][]const []const u8{ &.{ "--workspace", "release", "--dry-run" }, &.{ "--workspace", "release" } }) |args| {
        const refusal = try w.f.bay(".", args);
        try std.testing.expect(refused(refusal));
        try std.testing.expect(contains(refusal.stderr, try w.f.a.print("user develops with tool at {s}, which no branch or tag of {s}'s origin holds", .{ aside[0..12], try w.real("tool") })));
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
    for ([_][]const u8{ "core", "mid", "lib" }) |dir| try familyPolicy(&w, dir, "family");
    try w.f.write(".", "bay.work", ".{ .members = .{ \"core\", \"mid\", \"lib\" } }\n");
    const train = try w.f.bay(".", &.{ "--workspace", "release" });
    if (!succeeded(train)) {
        std.debug.print("the train refused:\n{s}\n", .{train.stderr});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(contains(train.stderr, "its release commit, at 0.1.1, builds (made in a copy: bay fetch, bay check)"));
    for ([_][]const u8{ "mid", "lib" }) |dir| try std.testing.expectEqualStrings(try w.head(dir), try w.remoteAt(dir, "refs/tags/v0.1.1"));
    try std.testing.expect(contains(try w.read("lib", "build.zig.zon"), "?ref=v0.1.1#"));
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
    for ([_][]const u8{ "x", "y" }) |dir| {
        try w.change(dir, "### Fixed\n\n- A fix.\n");
        try familyPolicy(&w, dir, "family");
    }
    try w.f.write(".", "bay.work", ".{ .members = .{ \"x\", \"y\" } }\n");
    const head = try w.head("y");
    const remote_main = try w.remoteAt("y", "refs/heads/main");
    const train = try w.f.bay(".", &.{ "--workspace", "release" });
    try std.testing.expect(refused(train));
    try std.testing.expect(contains(train.stderr, "does not build here (bay fetch, bay check): nothing was landed or tagged"));
    try std.testing.expect(contains(train.stderr, try w.f.a.print("y: nothing of it landed, and it is back at {s}", .{head[0..12]})));
    try std.testing.expect(contains(train.stderr, "x 0.1.1 changed what y calls"));
    // x went out; y is as it was, here and on its remote, and was never gated: it failed
    // its build here, before it could land.
    try std.testing.expectEqualStrings(try w.head("x"), try w.remoteAt("x", "refs/tags/v0.1.1"));
    try std.testing.expectEqualStrings(head, try w.head("y"));
    try std.testing.expectEqualStrings("", try w.out("y", &.{ "status", "--porcelain" }));
    try std.testing.expectEqualStrings(remote_main, try w.remoteAt("y", "refs/heads/main"));
    try std.testing.expectEqualStrings("", try w.remoteAt("y", "refs/tags/v0.1.1"));
    try std.testing.expectEqual(0, try w.gated(head));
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
        try familyPolicy(&w, dir, "family");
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
    for ([_][]const u8{ "core", "app" }) |dir| {
        try w.change(dir, "### Fixed\n\n- A fix.\n");
        try familyPolicy(&w, dir, "family");
    }
    try w.f.write(".", "bay.work", ".{ .members = .{ \"core\", \"app\" } }\n");
    const stopped = try w.f.bay(".", &.{ "--workspace", "release" });
    try std.testing.expect(refused(stopped));
    try std.testing.expect(contains(stopped.stderr, "app is not fixed yet"));
    try std.testing.expect(contains(stopped.stderr, "the plan stops above: nothing moved"));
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
    for ([_][]const u8{ "core", "app" }) |dir| {
        try w.change(dir, "### Fixed\n\n- A fix.\n");
        try familyPolicy(w, dir, "family");
    }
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

/// What GitHub answers of `repository`'s full run `id` on the candidate ref whose file is
/// `head`: its dispatch, its run listed and ended `end` ("success" or "failure"), its jobs (the
/// last look at it, which writes `mark` where given), and its GitHub Release, made.
fn runRoutes(a: std.mem.Allocator, repository: []const u8, id: u64, end: []const u8, head: []const u8, mark: []const u8) ![]const FakeGitHub.Route {
    const at = try a.print("/repos/o/{s}", .{repository});
    const page = try a.print("https://github.com/o/{s}/actions/runs/{d}", .{ repository, id });
    const listed = try a.print("{{\"workflow_runs\":[{{\"id\":{d},\"head_sha\":\"{{head}}\",\"status\":\"queued\",\"created_at\":\"2999-01-01T00:00:00Z\",\"html_url\":\"{s}\"}}]}}", .{ id, page });
    const ended = try a.print("{{\"id\":{d},\"head_sha\":\"{{head}}\",\"status\":\"completed\",\"conclusion\":\"{s}\",\"html_url\":\"{s}\"}}", .{ id, end, page });
    const jobs = try a.print("{{\"jobs\":[{{\"name\":\"linux\",\"status\":\"completed\",\"conclusion\":\"{s}\"}}]}}", .{end});
    const made = try a.print("{{\"id\":{d},\"upload_url\":\"x\",\"html_url\":\"https://github.com/o/{s}/releases/tag/v0.1.1\"}}", .{ id, repository });
    const Reply = FakeGitHub.Reply;
    return a.dupe(FakeGitHub.Route, &.{
        // The account's other runs, read before a run with macOS jobs goes: no repository of its
        // own holds any.
        .{ .target = "/user/repos", .replies = try a.dupe(Reply, &.{.{ .status = .ok, .body = "[]" }}) },
        .{ .target = "/users/o/repos", .replies = try a.dupe(Reply, &.{.{ .status = .ok, .body = "[]" }}) },
        .{ .target = try a.print("{s}/actions/workflows/ci.yml/dispatches", .{at}), .replies = try a.dupe(Reply, &.{.{ .status = .no_content, .body = "" }}) },
        .{ .target = try a.print("{s}/actions/runs?", .{at}), .replies = try a.dupe(Reply, &.{.{ .status = .ok, .body = listed, .head = head }}) },
        .{ .target = try a.print("{s}/actions/runs/{d}/jobs", .{ at, id }), .replies = try a.dupe(Reply, &.{.{ .status = .ok, .body = jobs, .mark = mark }}) },
        .{ .target = try a.print("{s}/actions/runs/{d}", .{ at, id }), .replies = try a.dupe(Reply, &.{.{ .status = .ok, .body = ended, .head = head }}) },
        .{ .target = try a.print("{s}/releases/tags/", .{at}), .replies = try a.dupe(Reply, &.{.{ .status = .not_found, .body = "{\"message\":\"Not Found\"}" }}) },
        .{ .target = try a.print("{s}/releases", .{at}), .replies = try a.dupe(Reply, &.{.{ .status = .created, .body = made }}) },
    });
}

/// Whether `fake` was asked to dispatch `repository`'s ci run on main, as a train warms the
/// caches of a member it moved there.
fn warmed(fake: *const FakeGitHub, a: std.mem.Allocator, repository: []const u8) !bool {
    const target = try a.print("/repos/o/{s}/actions/workflows/ci.yml/dispatches", .{repository});
    for (fake.seen.items) |seen| if (seen.method == .POST and std.mem.eql(u8, seen.target, target) and std.mem.eql(u8, seen.body, "{\"ref\":\"main\",\"inputs\":{\"tier\":\"ci\"}}")) return true;
    return false;
}

/// Where in what `fake` was asked the first request whose target starts with `target` is.
fn askedAt(fake: *const FakeGitHub, target: []const u8) ?usize {
    for (fake.seen.items, 0..) |seen, index| if (std.mem.startsWith(u8, seen.target, target)) return index;
    return null;
}

test "a train dispatches a member's run as it lands after a red run, where it does not depend on the red member, and tags it once green" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    // core and b, both on GitHub and the family's, neither pinning the other.
    for ([_][]const u8{ "core", "b" }) |dir| {
        try w.package(dir, "0.1.0", "");
        _ = try onGitHub(&w, dir);
        try familyPolicy(&w, dir, "family");
        try w.change(dir, "### Fixed\n\n- A fix.\n");
    }
    try w.f.write(".", "bay.work", ".{ .members = .{ \"core\", \"b\" } }\n");
    // b lands once core's run is red: its pushes wait for core's last look.
    const red_seen = try w.path("core-red");
    try holdPushes(&w, "ssh-home/o/b.git/hooks/pre-receive", red_seen);
    const home = try w.path("ssh-home");
    const core_head = try std.fs.path.join(a, &.{ home, "o", "core.git", "refs", "heads", "release", "v0.1.1" });
    const b_head = try std.fs.path.join(a, &.{ home, "o", "b.git", "refs", "heads", "release", "v0.1.1" });
    var fake: FakeGitHub = try .init(w.f.io);
    defer fake.server.deinit(w.f.io);
    const run = try fake.routed(&w, ".", &.{ "--workspace", "release" }, "t", try std.mem.concat(a, FakeGitHub.Route, &.{
        try runRoutes(a, "core", 11, "failure", core_head, red_seen),
        try runRoutes(a, "b", 12, "success", b_head, ""),
    }));
    try std.testing.expect(refused(run));
    for (fake.seen.items) |seen| try std.testing.expect(!std.mem.startsWith(u8, seen.target, "/repos/o/core/releases"));
    // b's run dispatched after core's red, and b tagged on its green run.
    try std.testing.expect(askedAt(&fake, "/repos/o/core/actions/runs/11/jobs").? < askedAt(&fake, "/repos/o/b/actions/workflows/ci.yml/dispatches").?);
    try std.testing.expectEqualStrings(try w.head("b"), try w.remoteAt("b", "refs/tags/v0.1.1"));
    try std.testing.expectEqualStrings("v0.1.1\n\nProved-by: https://github.com/o/b/actions/runs/12", try w.out("b", &.{ "for-each-ref", "--format=%(contents)", "refs/tags/v0.1.1" }));
    try std.testing.expectEqualStrings("", try w.remoteAt("core", "refs/tags/v0.1.1"));
    try std.testing.expectEqualStrings(try w.head("core"), try w.remoteAt("core", "refs/heads/main"));
    for ([_][]const u8{ "core", "b" }) |dir| try std.testing.expectEqualStrings("", try w.remoteAt(dir, "refs/heads/release/v0.1.1"));
    try std.testing.expect(contains(run.stderr, "core: red"));
    try std.testing.expect(contains(run.stderr, "b: released v0.1.1"));
    // b, released, has its caches on main warmed by a ci run there; core, red, none.
    try std.testing.expect(try warmed(&fake, a, "b"));
    try std.testing.expect(!try warmed(&fake, a, "core"));
    try std.testing.expect(contains(run.stderr, "b on main: its ci run (ci tier"));
}

test "a train lands each version commit pinned at those before it, proves the heads on GitHub as they land, and tags each as its run is green once the members it pins are tagged; a red run leaves its dependents undispatched until its fix" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    // b ships core; both on GitHub, both the family's.
    try w.package("core", "0.1.0", "");
    const bare_core = try onGitHub(&w, "core");
    try w.package("b", "0.1.0", "");
    const bare_b = try onGitHub(&w, "b");
    // b's workflow offers no ci tier: no ci run warms its caches.
    try w.f.write("b", ".github/workflows/ci.yml", try std.mem.replaceOwned(u8, a, release_world.hosted_workflow, "options: [ci, release, fuzz]", "options: [release, fuzz]"));
    try w.git("b", &.{ "commit", "--quiet", "-am", "No ci tier" });
    try w.git("b", &.{ "push", "--quiet", "origin", "main" });
    const core_url = try std.mem.replaceOwned(u8, a, bare_core, "\\", "/");
    try std.testing.expect(succeeded(try w.f.bay("b", &.{ "add", try a.print("git+file://{s}{s}#v0.1.0", .{ if (core_url[0] == '/') "" else "/", core_url }) })));
    try w.git("b", &.{ "add", "." });
    try w.git("b", &.{ "commit", "--quiet", "-m", "Pin core" });
    try w.git("b", &.{ "push", "--quiet", "origin", "main" });
    for ([_][]const u8{ "core", "b" }) |dir| {
        try familyPolicy(&w, dir, "family");
        try w.change(dir, "### Fixed\n\n- A fix.\n");
    }
    try w.f.write(".", "bay.work", ".{ .members = .{ \"core\", \"b\" } }\n");
    var fake: FakeGitHub = try .init(w.f.io);
    defer fake.server.deinit(w.f.io);
    const core_head = try std.fs.path.join(a, &.{ bare_core, "refs", "heads", "release", "v0.1.1" });
    const b_head = try std.fs.path.join(a, &.{ bare_b, "refs", "heads", "release", "v0.1.1" });
    // b lands once core's run is red: its pushes wait for core's last look.
    const red_seen = try w.path("core-red");
    try holdPushes(&w, "ssh-home/o/b.git/hooks/pre-receive", red_seen);

    // core's run red: core's version commit landed and untagged, and b, which pins it, landed
    // and never dispatched, as it could not be tagged; named waiting on core's red run.
    const first = try fake.routed(&w, ".", &.{ "--workspace", "release" }, "t", try runRoutes(a, "core", 11, "failure", core_head, red_seen));
    try std.testing.expect(refused(first));
    for (fake.seen.items) |seen| try std.testing.expect(std.mem.startsWith(u8, seen.target, "/repos/o/core/actions/") or std.mem.startsWith(u8, seen.target, "/user/repos") or std.mem.startsWith(u8, seen.target, "/users/o/repos"));
    try std.testing.expect(askedAt(&fake, "/repos/o/core/actions/runs/11/jobs") != null);
    const core_landed = try w.head("core");
    const b_landed = try w.head("b");
    // b's version commit pins core's, as core's tag will name it.
    try std.testing.expect(contains(try w.read("b", "build.zig.zon"), try a.print("?ref=v0.1.1#{s}\"", .{core_landed})));
    try std.testing.expect(contains(try w.read("b", "CHANGELOG.md"), try a.print("## [0.1.1] - {s}\n\n### Changed\n\n- Pins core 0.1.1.\n", .{try today(a)})));
    for ([_][]const u8{ "core", "b" }, [_][]const u8{ core_landed, b_landed }) |dir, landed| {
        try std.testing.expectEqualStrings("Release v0.1.1", try w.out(dir, &.{ "log", "-1", "--format=%s" }));
        try std.testing.expectEqualStrings(landed, try w.remoteAt(dir, "refs/heads/main"));
        try std.testing.expectEqualStrings("", try w.remoteAt(dir, "refs/tags/v0.1.1"));
        try std.testing.expectEqualStrings("", try w.remoteAt(dir, "refs/heads/release/v0.1.1"));
    }
    try std.testing.expect(contains(first.stderr, "b v0.1.1: not dispatched, as it waits on core v0.1.1's red run"));
    try std.testing.expect(contains(first.stderr, "b: its full run was not dispatched, as it depends on core, whose run is red"));
    try std.testing.expect(contains(first.stderr, "core: red"));
    try std.testing.expect(contains(first.stderr, "b: waits on core's red run"));
    try std.testing.expect(std.mem.find(u8, first.stderr, "unproved") == null);

    // core's fix lands on it, its line in its own section; the train takes both releases up: b
    // pinned at core's new head, the same version, named once in its CHANGELOG; each tagged as
    // its run is green and the members it pins are: core, then b.
    const log = try w.read("core", "CHANGELOG.md");
    try w.f.write("core", "CHANGELOG.md", try std.mem.replaceOwned(u8, a, log, "- A fix.\n", "- A fix.\n- Its fix.\n"));
    try w.git("core", &.{ "commit", "--quiet", "-am", "Its fix" });
    const second = try fake.routed(&w, ".", &.{ "--workspace", "release" }, "t", try std.mem.concat(a, FakeGitHub.Route, &.{
        try runRoutes(a, "core", 21, "success", core_head, ""),
        try runRoutes(a, "b", 22, "success", b_head, ""),
    }));
    if (!succeeded(second)) std.debug.print("{s}\n", .{second.stderr});
    try std.testing.expect(succeeded(second));
    // Both runs dispatched, each as its member landed.
    try std.testing.expect(askedAt(&fake, "/repos/o/b/actions/workflows/ci.yml/dispatches") != null);
    const core_tagged = try w.head("core");
    try std.testing.expectEqualStrings("Its fix", try w.out("core", &.{ "log", "-1", "--format=%s" }));
    try std.testing.expectEqualStrings(core_tagged, try w.remoteAt("core", "refs/tags/v0.1.1"));
    try std.testing.expectEqualStrings("Pin core 0.1.1", try w.out("b", &.{ "log", "-1", "--format=%s" }));
    try std.testing.expectEqualStrings(try w.head("b"), try w.remoteAt("b", "refs/tags/v0.1.1"));
    try std.testing.expect(contains(try w.read("b", "build.zig.zon"), try a.print("?ref=v0.1.1#{s}\"", .{core_tagged})));
    try std.testing.expectEqual(1, std.mem.count(u8, try w.read("b", "CHANGELOG.md"), "Pins core 0.1.1."));
    try std.testing.expect(std.mem.find(u8, second.stderr, "released core v0.1.1").? < std.mem.find(u8, second.stderr, "released b v0.1.1").?);
    try std.testing.expectEqualStrings(try a.print("v0.1.1\n\nProved-by: https://github.com/o/b/actions/runs/22", .{}), try w.out("b", &.{ "for-each-ref", "--format=%(contents)", "refs/tags/v0.1.1" }));
    // core, released, has its caches on main warmed by a ci run there; b, whose workflow offers no
    // ci tier, none.
    try std.testing.expect(try warmed(&fake, a, "core"));
    try std.testing.expect(!try warmed(&fake, a, "b"));
}
