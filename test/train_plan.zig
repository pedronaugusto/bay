//! A train's plan and dry run end to end: the plan is what its run tags and refuses what
//! its run refuses, holds each package at one version under one hash, resolves each member
//! as its run on GitHub does, and moves or pins every member in every tree it reaches, as
//! the run does; the dry run runs each closing re-pin's generate against the trees being
//! released and refuses a member off its remote's default branch.
const std = @import("std");
const fixture = @import("fixture.zig");
const refused = fixture.refused;
const succeeded = fixture.succeeded;
const release_world = @import("release_world.zig");
const World = release_world.World;
const contains = release_world.contains;
const expectContains = release_world.expectContains;
const expectLacks = release_world.expectLacks;
const tool_build = release_world.tool_build;
const toolGenerator = release_world.toolGenerator;

test "a train's plan is what its run tags: a first release the manifest's version, a later one its change's" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    // new has never been released; old has, and has a change since.
    try w.unreleased("new", "0.1.0");
    try w.package("old", "0.1.0", "");
    try w.change("old", "### Added\n\n- More.\n");
    try w.f.write(".", "bay.work", ".{ .members = .{ \"new\", \"old\" } }\n");
    // Four jobs are one build's share, so the two build one after the other: the cores another
    // program was given say nothing of bay's.
    try w.f.env.put("BAY_JOBS", "4");
    try w.f.env.put("HEAVY_CORES", "8");
    const plan = try w.f.bay(".", &.{ "--workspace", "release" });
    try std.testing.expect(succeeded(plan));
    try expectContains(plan.stdout, "the members built at once, 1 at most, 4 jobs each:\n");
    for ([_][]const u8{ "new 0.1.0 -> 0.1.0 (feature, its first release): its [Unreleased] section\n", "old 0.1.0 -> 0.1.1 (feature): its [Unreleased] section\n" }) |line| if (!contains(plan.stdout, line)) {
        std.debug.print("expected the line:\n{s}in the plan:\n{s}\n", .{ line, plan.stdout });
        return error.TestUnexpectedResult;
    };
    // What the plan said is what the run tagged, and no other version.
    try std.testing.expectEqualStrings(try w.head("new"), try w.remoteAt("new", "refs/tags/v0.1.0"));
    try std.testing.expectEqualStrings("", try w.remoteAt("new", "refs/tags/v0.1.1"));
    try std.testing.expectEqualStrings(try w.head("old"), try w.remoteAt("old", "refs/tags/v0.1.1"));
}

test "a train's plan refuses the pins its run refuses: a package no member, pinned at a commit" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    // user ships ext, released and no member of the workspace, pinned at a commit: the train
    // moves no pin of ext.
    try w.package("ext", "0.1.0", "");
    try w.package("user", "0.1.0", "");
    try std.testing.expect(succeeded(try w.f.bay("user", &.{ "add", try w.f.a.print("{s}#{s}", .{ try w.pinUrl("ext"), try w.head("ext") }) })));
    try w.git("user", &.{ "add", "." });
    try w.git("user", &.{ "commit", "--quiet", "-m", "Pin ext at a commit" });
    try w.git("user", &.{ "push", "--quiet", "origin", "main" });
    try w.change("user", "### Fixed\n\n- A fix.\n");
    try w.f.write(".", "bay.work", ".{ .members = .{\"user\"} }\n");
    const head = try w.head("user");
    for ([_][]const []const u8{ &.{ "--workspace", "release", "--dry-run" }, &.{ "--workspace", "release" } }) |args| {
        const refusal = try w.f.bay(".", args);
        try std.testing.expect(refused(refusal));
        try expectContains(refusal.stderr, "ext (a Zig package at ");
        try expectContains(refusal.stderr, ") pinned at no release");
        try std.testing.expectEqualStrings(head, try w.head("user"));
        try std.testing.expectEqualStrings("", try w.remoteAt("user", "refs/tags/v0.1.1"));
    }
    try expectContains((try w.f.bay(".", &.{ "--workspace", "release", "--dry-run" })).stderr, "user: the train would stop at it, at its pins, before it releases");
    // At its release, the plan and the run both go through.
    try std.testing.expect(succeeded(try w.f.bay("user", &.{ "add", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl("ext")}) })));
    try w.git("user", &.{ "add", "." });
    try w.git("user", &.{ "commit", "--quiet", "-m", "Pin ext at its release" });
    try std.testing.expect(succeeded(try w.f.bay(".", &.{ "--workspace", "release" })));
    try std.testing.expectEqualStrings(try w.head("user"), try w.remoteAt("user", "refs/tags/v0.1.1"));
}

test "a release's graph holds each package at a version under one hash, in the plan and the run" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    // dep 0.1.0, and a copy of it published elsewhere whose v0.1.0 is other content: one
    // package, one version, two hashes.
    try w.package("dep", "0.1.0", "");
    try w.git(".", &.{ "clone", "--quiet", try w.path("remotes/dep.git"), "copy" });
    try w.f.write("copy", "lib.zig", "// other content\n");
    try w.git("copy", &.{ "add", "." });
    try w.git("copy", &.{ "commit", "--quiet", "-m", "Other content" });
    try w.git("copy", &.{ "tag", "--force", "v0.1.0" });
    try w.git(".", &.{ "init", "--quiet", "--bare", "--initial-branch=main", try w.path("remotes/copy.git") });
    try w.git("copy", &.{ "push", "--quiet", try w.path("remotes/copy.git"), "main", "--tags" });
    // mid ships dep, released; top ships mid and the copy's dep, each pin a release.
    try w.package("mid", "0.1.0", "");
    try std.testing.expect(succeeded(try w.f.bay("mid", &.{ "add", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl("dep")}) })));
    try w.git("mid", &.{ "add", "." });
    try w.git("mid", &.{ "commit", "--quiet", "-m", "Pin dep" });
    try w.git("mid", &.{ "push", "--quiet", "origin", "main" });
    try w.change("mid", "### Changed\n\n- Pins dep 0.1.0.\n");
    try std.testing.expect(succeeded(try w.releaseIn("mid", &.{})));
    try w.package("top", "0.1.0", "");
    for ([_][]const u8{ try w.f.a.print("{s}#v0.1.1", .{try w.pinUrl("mid")}), try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl("copy")}) }) |pin|
        try std.testing.expect(succeeded(try w.f.bay("top", &.{ "add", pin })));
    try w.git("top", &.{ "add", "." });
    try w.git("top", &.{ "commit", "--quiet", "-m", "Pin mid and the copy" });
    try w.git("top", &.{ "push", "--quiet", "origin", "main" });
    try w.change("top", "### Fixed\n\n- A fix.\n");
    try w.f.write(".", "bay.work", ".{ .members = .{\"top\"} }\n");
    const head = try w.head("top");
    for ([_][]const []const u8{ &.{ "--workspace", "release", "--dry-run" }, &.{ "--workspace", "release" } }) |args| {
        const refusal = try w.f.bay(".", args);
        try std.testing.expect(refused(refusal));
        try expectContains(refusal.stderr, "dep 0.1.0 (fingerprint 0x");
        try expectContains(refusal.stderr, "(pinned by mid)");
        try expectContains(refusal.stderr, "(pinned by top)");
        try expectContains(refusal.stderr, "the graph Zig fetches holds one package at one version under two hashes");
        try std.testing.expectEqualStrings(head, try w.head("top"));
        try std.testing.expectEqualStrings("", try w.remoteAt("top", "refs/tags/v0.1.1"));
    }
    // Pinned where mid pins it, one hash: the plan and the run both go through.
    try std.testing.expect(succeeded(try w.f.bay("top", &.{ "add", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl("dep")}) })));
    try w.git("top", &.{ "add", "." });
    try w.git("top", &.{ "commit", "--quiet", "-m", "Pin dep where mid does" });
    try std.testing.expect(succeeded(try w.f.bay(".", &.{ "--workspace", "release" })));
    try std.testing.expectEqualStrings(try w.head("top"), try w.remoteAt("top", "refs/tags/v0.1.1"));
}

test "a train's plan moves a member it releases in every tree it reaches, as the run does" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    // x 0.1.0, and a commit after it that still says 0.1.0: two contents of one version.
    try w.package("x", "0.1.0", "");
    try w.change("x", "### Fixed\n\n- A fix.\n");
    try w.git("x", &.{ "push", "--quiet", "origin", "main" });
    // y pins that commit and u the release; z pins y and u, and x only through them.
    for ([_][]const u8{ "y", "u" }, [_][]const u8{ try w.head("x"), "v0.1.0" }) |dir, at| {
        try w.package(dir, "0.1.0", "");
        try std.testing.expect(succeeded(try w.f.bay(dir, &.{ "add", try w.f.a.print("{s}#{s}", .{ try w.pinUrl("x"), at }) })));
        try w.git(dir, &.{ "add", "." });
        try w.git(dir, &.{ "commit", "--quiet", "-m", "Pin x" });
        try w.git(dir, &.{ "push", "--quiet", "origin", "main" });
    }
    try w.package("z", "0.1.0", "");
    for ([_][]const u8{ "y", "u" }) |dependency| try std.testing.expect(succeeded(try w.f.bay("z", &.{ "add", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl(dependency)}) })));
    try w.git("z", &.{ "add", "." });
    try w.git("z", &.{ "commit", "--quiet", "-m", "Pin y and u" });
    try w.git("z", &.{ "push", "--quiet", "origin", "main" });
    for ([_][]const u8{ "y", "u", "z" }) |dir| try w.change(dir, "### Fixed\n\n- A fix.\n");
    try w.f.write(".", "bay.work", ".{ .members = .{ \"x\", \"y\", \"u\", \"z\" } }\n");
    // The train releases x first and pins y and u at it: z's graph holds x once, in the plan
    // as in the run.
    const plan = try w.f.bay(".", &.{ "--workspace", "release" });
    if (!succeeded(plan)) {
        std.debug.print("the train refused at its plan:\n{s}\n", .{plan.stderr});
        return error.TestUnexpectedResult;
    }
    try expectContains(plan.stdout, "z 0.1.0 -> 0.1.1 (fix): its [Unreleased] section, and pins ");
    for ([_][]const u8{ "x", "y", "u", "z" }) |dir| try std.testing.expectEqualStrings(try w.head(dir), try w.remoteAt(dir, "refs/tags/v0.1.1"));
}

test "a train's plan pins a member with nothing to release at its release, in every member's tree, as the run does" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    // l before its first release: two commits that both say 0.0.0, a pinning one and b the
    // other. Then l is released as 0.1.0, and has nothing more to release.
    try w.unreleased("l", "0.0.0");
    const first = try w.head("l");
    try w.f.write("l", "lib.zig", "// second\n");
    try w.git("l", &.{ "add", "." });
    try w.git("l", &.{ "commit", "--quiet", "-m", "Second" });
    try w.git("l", &.{ "push", "--quiet", "origin", "main" });
    for ([_][]const u8{ "a", "b" }, [_][]const u8{ first, try w.head("l") }) |dir, at| {
        try w.package(dir, "0.1.0", "");
        try std.testing.expect(succeeded(try w.f.bay(dir, &.{ "add", try w.f.a.print("{s}#{s}", .{ try w.pinUrl("l"), at }) })));
        try w.git(dir, &.{ "add", "." });
        try w.git(dir, &.{ "commit", "--quiet", "-m", "Pin l" });
        try w.git(dir, &.{ "push", "--quiet", "origin", "main" });
    }
    try w.f.write("l", "build.zig.zon", try std.mem.replaceOwned(u8, w.f.a, try w.read("l", "build.zig.zon"), "\"0.0.0\"", "\"0.1.0\""));
    try w.git("l", &.{ "commit", "--quiet", "-am", "Version 0.1.0" });
    try w.git("l", &.{ "push", "--quiet", "origin", "main" });
    try std.testing.expect(succeeded(try w.releaseIn("l", &.{})));
    // z pins a and b, and l only through them.
    try w.package("z", "0.1.0", "");
    for ([_][]const u8{ "a", "b" }) |dependency| try std.testing.expect(succeeded(try w.f.bay("z", &.{ "add", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl(dependency)}) })));
    try w.git("z", &.{ "add", "." });
    try w.git("z", &.{ "commit", "--quiet", "-m", "Pin a and b" });
    try w.git("z", &.{ "push", "--quiet", "origin", "main" });
    for ([_][]const u8{ "a", "b", "z" }) |dir| try w.change(dir, "### Fixed\n\n- A fix.\n");
    try w.f.write(".", "bay.work", ".{ .members = .{ \"l\", \"a\", \"b\", \"z\" } }\n");
    // The train pins a and b at l 0.1.0 before z: z's graph holds l once, in the plan as in
    // the run.
    const plan = try w.f.bay(".", &.{ "--workspace", "release" });
    if (!succeeded(plan)) {
        std.debug.print("the train refused at its plan:\n{s}\n", .{plan.stderr});
        return error.TestUnexpectedResult;
    }
    try expectContains(plan.stdout, "1. l 0.1.0: nothing to release\n");
    for ([_][]const u8{ "a", "b", "z" }) |dir| try std.testing.expectEqualStrings(try w.head(dir), try w.remoteAt(dir, "refs/tags/v0.1.1"));
}

test "a train's plan takes up a release under way as its run does: its version, and the members after it moved onto it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    // l released 0.1.0, which d pins; then l's 0.2.0 cut and landed, and no tag on it: a
    // release under way, as a red run leaves one. 0.2.0 is a new line, which no tidy moves d
    // onto: only the train's re-pin does.
    try w.package("l", "0.1.0", "");
    try w.package("d", "0.1.0", "");
    try std.testing.expect(succeeded(try w.f.bay("d", &.{ "add", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl("l")}) })));
    try w.git("d", &.{ "add", "." });
    try w.git("d", &.{ "commit", "--quiet", "-m", "Pin l" });
    try w.git("d", &.{ "push", "--quiet", "origin", "main" });
    try w.f.write("l", "build.zig.zon", try std.mem.replaceOwned(u8, w.f.a, try w.read("l", "build.zig.zon"), "\"0.1.0\"", "\"0.2.0\""));
    try w.f.write("l", "CHANGELOG.md", try std.mem.replaceOwned(u8, w.f.a, try w.read("l", "CHANGELOG.md"), "## [Unreleased]\n\n", "## [Unreleased]\n\n## [0.2.0] - 2026-02-01\n\n### Changed\n\n- A new line.\n\n"));
    try w.f.write("l", "lib.zig", "// 0.2.0\n");
    try w.git("l", &.{ "add", "." });
    try w.git("l", &.{ "commit", "--quiet", "-m", "Release v0.2.0" });
    try w.git("l", &.{ "push", "--quiet", "origin", "main" });
    const under_way = try w.head("l");
    try w.change("d", "### Fixed\n\n- A fix.\n");
    try w.f.write(".", "bay.work", ".{ .members = .{ \"l\", \"d\" } }\n");
    const plan = try w.f.bay(".", &.{ "--workspace", "release" });
    if (!succeeded(plan)) {
        std.debug.print("the train refused at its plan:\n{s}\n", .{plan.stderr});
        return error.TestUnexpectedResult;
    }
    for ([_][]const u8{ "1. l 0.2.0: under way at HEAD, its version commit made\n", "v0.2.0 taken up at HEAD, never cut again", "2. d 0.1.0 -> 0.1.1 (fix): its [Unreleased] section, and pins l 0.2.0" }) |line| if (!contains(plan.stdout, line)) {
        std.debug.print("expected:\n{s}\nin the plan:\n{s}\n", .{ line, plan.stdout });
        return error.TestUnexpectedResult;
    };
    // What the plan said is what the run did: l tagged at its head, on the version commit it
    // was under way at, never cut again, and d released on it.
    try std.testing.expectEqualStrings(try w.head("l"), try w.remoteAt("l", "refs/tags/v0.2.0"));
    try w.git("l", &.{ "merge-base", "--is-ancestor", under_way, "v0.2.0" });
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try w.read("l", "CHANGELOG.md"), "## [0.2.0]"));
    try std.testing.expectEqualStrings(try w.head("d"), try w.remoteAt("d", "refs/tags/v0.1.1"));
    try expectContains(try w.read("d", "build.zig.zon"), "?ref=v0.2.0#");
}

test "a train names a release under way's re-pins in its own section, in its plan and its run, and tags it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    // u pins l 0.1.0 and is under way at 0.1.1; l releases 0.2.0 in the batch, a new line, so
    // the train moves u onto it: named under u's own [0.1.1], never in [Unreleased], which a
    // release under way refuses.
    try w.package("l", "0.1.0", "");
    try w.package("u", "0.1.0", "");
    try std.testing.expect(succeeded(try w.f.bay("u", &.{ "add", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl("l")}) })));
    try w.git("u", &.{ "add", "." });
    try w.git("u", &.{ "commit", "--quiet", "-m", "Pin l" });
    try w.f.write("u", "build.zig.zon", try std.mem.replaceOwned(u8, w.f.a, try w.read("u", "build.zig.zon"), "\"0.1.0\"", "\"0.1.1\""));
    try w.f.write("u", "CHANGELOG.md", try std.mem.replaceOwned(u8, w.f.a, try w.read("u", "CHANGELOG.md"), "## [Unreleased]\n\n", "## [Unreleased]\n\n## [0.1.1] - 2026-02-01\n\n### Fixed\n\n- A fix.\n\n"));
    try w.git("u", &.{ "commit", "--quiet", "-am", "Release v0.1.1" });
    try w.git("u", &.{ "push", "--quiet", "origin", "main" });
    try w.change("l", "### Breaking\n\n- A new line.\n");
    try w.f.write(".", "bay.work", ".{ .members = .{ \"l\", \"u\" } }\n");
    const plan = try w.f.bay(".", &.{ "--workspace", "release" });
    if (!succeeded(plan)) {
        std.debug.print("the train refused:\n{s}\n", .{plan.stderr});
        return error.TestUnexpectedResult;
    }
    try expectContains(plan.stdout, "2. u 0.1.1: under way at HEAD, its version commit made, and pins l 0.2.0 in its section\n");
    try std.testing.expectEqualStrings(try w.head("u"), try w.remoteAt("u", "refs/tags/v0.1.1"));
    const log = try w.read("u", "CHANGELOG.md");
    const own = std.mem.find(u8, log, "## [0.1.1]").?;
    try std.testing.expect(std.mem.find(u8, log, "- Pins l 0.2.0.").? > own);
    try expectContains(try w.read("u", "build.zig.zon"), "?ref=v0.2.0#");
}

test "a train's plan refuses a release under way where its run does: entries waiting in its [Unreleased] section" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("l", "0.1.0", "");
    try w.f.write("l", "build.zig.zon", try std.mem.replaceOwned(u8, w.f.a, try w.read("l", "build.zig.zon"), "\"0.1.0\"", "\"0.1.1\""));
    try w.f.write("l", "CHANGELOG.md", try std.mem.replaceOwned(u8, w.f.a, try w.read("l", "CHANGELOG.md"), "## [Unreleased]\n\n", "## [Unreleased]\n\n## [0.1.1] - 2026-02-01\n\n### Fixed\n\n- A fix.\n\n"));
    try w.git("l", &.{ "commit", "--quiet", "-am", "Release v0.1.1" });
    try w.git("l", &.{ "push", "--quiet", "origin", "main" });
    try w.change("l", "### Fixed\n\n- Another, in the wrong section.\n");
    try w.f.write(".", "bay.work", ".{ .members = .{ \"l\" } }\n");
    const plan = try w.f.bay(".", &.{ "--workspace", "release", "--dry-run" });
    try std.testing.expect(refused(plan));
    try expectContains(plan.stderr, "l: CHANGELOG.md releases 0.1.1, which no tag names yet, and its [Unreleased] section lists entries, so the train would stop at it");
    try std.testing.expectEqualStrings("", try w.remoteAt("l", "refs/tags/v0.1.1"));
}

test "a train's dry run runs each closing re-pin's generate against the trees being released, and refuses with what it says" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    // tool ships rider; rider develops with tool, as preflight ships aegis and aegis develops
    // with preflight: that pin closes a ring, so rider goes first and re-pins tool's release
    // in the closing pass.
    try w.package("rider", "0.1.0", "");
    try w.package("tool", "0.1.0", "");
    // The tool's generator at the release rider develops with knows "compile_once".
    try w.f.write("tool", "build.zig", tool_build);
    try w.f.write("tool", "generate.zig", try toolGenerator(w.f.a, "\"glint\", \"compile_once\""));
    try w.git("tool", &.{ "add", "." });
    try w.git("tool", &.{ "commit", "--quiet", "-m", "Generate" });
    // Its release, v0.1.0, is that commit: the fixture's first tag moves to it.
    try w.git("tool", &.{ "tag", "--force", "v0.1.0" });
    try w.git("tool", &.{ "push", "--quiet", "--force", "origin", "main", "v0.1.0" });
    try std.testing.expect(succeeded(try w.f.bay("tool", &.{ "add", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl("rider")}) })));
    try w.git("tool", &.{ "add", "." });
    try w.git("tool", &.{ "commit", "--quiet", "-m", "Pin rider" });
    try w.git("tool", &.{ "push", "--quiet", "origin", "main" });
    // rider's development build generates through the tool, its config carrying the key.
    try w.f.write("rider", "build.zig",
        \\const std = @import("std");
        \\pub fn dev(b: *std.Build, tools: type) void {
        \\    tools.tool.addGenerate(b, b.dependency("rider", .{}).builder);
        \\}
        \\pub fn build(b: *std.Build) void {
        \\    const exe = b.addExecutable(.{ .name = "gate", .root_module = b.createModule(.{ .root_source_file = b.path("gate.zig"), .target = b.graph.host }) });
        \\    const run = b.addRunArtifact(exe);
        \\    run.setCwd(b.path("."));
        \\    run.has_side_effects = true;
        \\    b.step("gate", "Gate the package").dependOn(&run.step);
        \\}
        \\
    );
    try w.f.tmp.dir.createDirPath(w.f.io, "rider/ci");
    try w.f.write("rider", "ci/preflight.json", "{\n  \"glint\": {},\n  \"compile_once\": true\n}\n");
    try std.testing.expect(succeeded(try w.f.bay("rider", &.{ "add", "--dev", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl("tool")}) })));
    try w.git("rider", &.{ "add", "." });
    try w.git("rider", &.{ "commit", "--quiet", "-m", "Develop with tool" });
    try w.git("rider", &.{ "push", "--quiet", "origin", "main" });
    // The tool's tree, which its next release is made from, no longer knows the key.
    try w.f.write("tool", "generate.zig", try toolGenerator(w.f.a, "\"glint\""));
    try w.git("tool", &.{ "add", "." });
    try w.git("tool", &.{ "commit", "--quiet", "-m", "Refuse compile_once" });
    try w.git("tool", &.{ "push", "--quiet", "origin", "main" });
    try w.f.write(".", "bay.work", ".{ .members = .{ \"tool\", \"rider\" } }\n");
    try w.change("rider", "### Fixed\n\n- A fix.\n");
    const heads = [_][]const u8{ try w.head("rider"), try w.head("tool") };

    // rider's own turn generates with the tool at its pin, and passes; the closing pass, with
    // the tool's tree, is refused before anything moves, with the generator's own words.
    const plan = try w.f.bay(".", &.{ "--workspace", "release", "--dry-run" });
    try std.testing.expect(refused(plan));
    try expectContains(plan.stdout, "then rider develops with tool 0.1.1, checked here and pushed with no tag\n");
    try expectContains(plan.stderr, "generate: unknown key \"compile_once\" in ci/preflight.json");
    try expectContains(plan.stderr, "rider: its closing re-pin would stop the train there, once the releases before it are tagged and pushed");
    for ([_][]const u8{ "rider", "tool" }, heads) |dir, head| {
        try std.testing.expectEqualStrings(head, try w.head(dir));
        try std.testing.expectEqualStrings("", try w.out(dir, &.{ "status", "--porcelain" }));
    }

    // Without the key, the plan passes, the closing pass's generate among it.
    try w.f.write("rider", "ci/preflight.json", "{\n  \"glint\": {}\n}\n");
    try w.git("rider", &.{ "commit", "--quiet", "-am", "Without compile_once" });
    try w.git("rider", &.{ "push", "--quiet", "origin", "main" });
    const clean = try w.f.bay(".", &.{ "--workspace", "release", "--dry-run" });
    if (!succeeded(clean)) std.debug.print("{s}\n{s}\n", .{ clean.stdout, clean.stderr });
    try std.testing.expect(succeeded(clean));
}

test "a train's dry run refuses a member not on its remote's default branch, as its run does" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.f.write(".", "bay.work", ".{ .members = .{ \"lib\" } }\n");
    // A clone on a line of its own: the run refuses it at its turn, so the plan does too.
    try w.git("lib", &.{ "checkout", "--quiet", "-b", "line" });
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    const start = try w.head("lib");
    const remote_main = try w.remoteAt("lib", "refs/heads/main");
    for ([_][]const []const u8{ &.{ "--workspace", "release", "--dry-run" }, &.{ "--workspace", "release" } }) |args| {
        const off = try w.f.bay(".", args);
        try std.testing.expect(refused(off));
        try expectContains(off.stderr, "line would go to origin/line, and a release goes only to origin's default branch, main");
        try std.testing.expectEqualStrings(start, try w.head("lib"));
        try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/tags/v0.1.1"));
        try std.testing.expectEqualStrings(remote_main, try w.remoteAt("lib", "refs/heads/main"));
    }
    const plan = try w.f.bay(".", &.{ "--workspace", "release", "--dry-run" });
    try expectContains(plan.stderr, "lib: the train would stop at it before anything of it moves");
    // On the default branch, the plan passes.
    try w.git("lib", &.{ "checkout", "--quiet", "main" });
    try w.git("lib", &.{ "merge", "--quiet", "--ff-only", "line" });
    const clean = try w.f.bay(".", &.{ "--workspace", "release", "--dry-run" });
    if (!succeeded(clean)) std.debug.print("{s}\n{s}\n", .{ clean.stdout, clean.stderr });
    try std.testing.expect(succeeded(clean));
    try expectContains(clean.stdout, "1. lib 0.1.0 -> 0.1.1 (fix): its [Unreleased] section\n");
}

test "a train's dry run is refused while a train runs in the workspace, whose copies it would build in" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    try w.f.write(".", "bay.work", ".{ .members = .{ \"lib\" } }\n");
    const dry: []const []const u8 = &.{ "--workspace", "release", "--dry-run" };
    {
        // The lock a running train holds (`src/lock.zig`): named by its workspace file.
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(try std.fs.path.join(w.f.a, &.{ w.f.root, "bay.work" }), &digest, .{});
        const locks = try w.f.dataDir(&.{"locks"});
        try w.f.tmp.dir.createDirPath(w.f.io, locks);
        const running = try w.f.tmp.dir.createFile(w.f.io, try std.fs.path.join(w.f.a, &.{ locks, try w.f.a.print("train-{x}.lock", .{digest[0..12]}) }), .{ .lock = .exclusive });
        defer running.close(w.f.io);
        const second = try w.f.bay(".", dry);
        try std.testing.expect(refused(second));
        try expectContains(second.stderr, "a train holds ");
    }
    try std.testing.expect(succeeded(try w.f.bay(".", dry)));
}

test "a train's plan resolves each member as its run on GitHub does: a released tool's pin its batch's version commit does not contain is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    // lib released 0.1.0, then a commit on a line of its own, which lib's main never takes.
    try w.package("lib", "0.1.0", "");
    try w.git("lib", &.{ "checkout", "--quiet", "-b", "line" });
    try w.f.write("lib", "line.txt", "line\n");
    try w.git("lib", &.{ "add", "line.txt" });
    try w.git("lib", &.{ "commit", "--quiet", "-m", "On the line" });
    const aside = try w.head("lib");
    try w.git("lib", &.{ "push", "--quiet", "origin", "line" });
    try w.git("lib", &.{ "checkout", "--quiet", "main" });
    // tool, no member, released at a commit pinning lib on that line, as preflight 0.19.0 pins
    // glint at line/0.8's 348f70.
    try w.package("tool", "0.1.0", "");
    try std.testing.expect(succeeded(try w.f.bay("tool", &.{ "add", try w.f.a.print("{s}#{s}", .{ try w.pinUrl("lib"), aside }) })));
    try w.git("tool", &.{ "add", "." });
    try w.git("tool", &.{ "commit", "--quiet", "-m", "Pin lib on its line" });
    try w.git("tool", &.{ "tag", "--force", "v0.1.0" });
    try w.git("tool", &.{ "push", "--quiet", "--force", "origin", "main", "v0.1.0" });
    // user ships lib and develops with tool, as gantry ships glint and develops with preflight.
    try w.package("user", "0.1.0", "");
    for ([_][]const []const u8{ &.{ "add", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl("lib")}) }, &.{ "add", "--dev", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl("tool")}) } }) |args|
        try std.testing.expect(succeeded(try w.f.bay("user", args)));
    try w.git("user", &.{ "add", "." });
    try w.git("user", &.{ "commit", "--quiet", "-m", "Pin lib, develop with tool" });
    try w.git("user", &.{ "push", "--quiet", "origin", "main" });
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    try w.change("user", "### Fixed\n\n- A fix.\n");
    try w.f.write(".", "bay.work", ".{ .members = .{ \"lib\", \"user\" } }\n");
    // In the workspace, lib's tree wins over every pin of it; on GitHub, user's run takes lib
    // 0.1.1's version commit, made on lib's main, and tool's pin on the line beside it.
    const plan = try w.f.bay(".", &.{ "--workspace", "release", "--dry-run" });
    if (!refused(plan)) std.debug.print("the plan passed:\n{s}\n{s}\n", .{ plan.stdout, plan.stderr });
    try std.testing.expect(refused(plan));
    try expectContains(plan.stderr, "lib is pinned at commits that diverge");
    try expectContains(plan.stderr, aside[0..12]);
    try expectContains(plan.stderr, "user: its run on GitHub resolves it with its own pins, no workspace, and the batch members before it at their version commits");
    // tool on a commit lib's main holds: lib's version commit contains it, and the plan passes.
    try w.git("tool", &.{ "fetch", "--quiet", "origin" });
    try w.git("lib", &.{ "fetch", "--quiet", "origin" });
    const held = try w.out("lib", &.{ "rev-parse", "v0.1.0^{commit}" });
    try std.testing.expect(succeeded(try w.f.bay("tool", &.{ "add", try w.f.a.print("{s}#{s}", .{ try w.pinUrl("lib"), held }) })));
    try w.git("tool", &.{ "add", "." });
    try w.git("tool", &.{ "commit", "--quiet", "-m", "Pin lib on main" });
    try w.git("tool", &.{ "tag", "--force", "v0.1.0" });
    try w.git("tool", &.{ "push", "--quiet", "--force", "origin", "main", "v0.1.0" });
    try std.testing.expect(succeeded(try w.f.bay("user", &.{ "add", "--dev", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl("tool")}) })));
    try w.git("user", &.{ "add", "." });
    try w.git("user", &.{ "commit", "--quiet", "-m", "Develop with tool on lib's main" });
    try w.git("user", &.{ "push", "--quiet", "origin", "main" });
    const clean = try w.f.bay(".", &.{ "--workspace", "release", "--dry-run" });
    if (!succeeded(clean)) std.debug.print("the plan refused:\n{s}\n{s}\n", .{ clean.stdout, clean.stderr });
    try std.testing.expect(succeeded(clean));
    try expectContains(clean.stdout, "2. user 0.1.0 -> 0.1.1 (fix): its [Unreleased] section, and pins lib 0.1.1");
}
