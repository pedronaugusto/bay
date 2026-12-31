//! `bay release` of one package end to end: the release cut, gated and pushed
//! with its tag at once; every refusal, each leaving the branch and the remote as
//! they were; a red gate; two branches adding lines under one group rebased with
//! no conflict; a release interrupted after its commit and after its push,
//! finished or refused, never a tag on a commit no gate passed; a machine gating
//! beside this one; a release only to the remote's default branch or the
//! maintenance line of its version, its tools at theirs; a dry run's copy at the release; `bay pin`
//! onto a dependency's release, or a tool's; the GitHub Release; and the runs on GitHub of the head a release is cut
//! from, green or not, against a scripted API. A train's run
//! and plan are train.zig's and train_plan.zig's.
const std = @import("std");
const fixture = @import("fixture.zig");
const refused = fixture.refused;
const succeeded = fixture.succeeded;
const release_world = @import("release_world.zig");
const gate_build = release_world.gate_build;
const World = release_world.World;
const contains = release_world.contains;
const expectContains = release_world.expectContains;
const expectLacks = release_world.expectLacks;
const today = release_world.today;
const refusePushes = release_world.refusePushes;
const FakeGitHub = release_world.FakeGitHub;
const dist_build = release_world.dist_build;
const onGitHub = release_world.onGitHub;

test "a release whose git fails to reach its remote twice, as a network briefly not there, is released at the third try" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    // The ssh git reaches the remote through fails as ssh does with no network, twice.
    try w.f.write(".", "unreached", "2\n");
    try w.f.env.put("SSH_UNREACHED", try w.path("unreached"));
    const released = try w.releaseIn("lib", &.{});
    if (!succeeded(released)) {
        std.debug.print("the release refused:\n{s}\n", .{released.stderr});
        return error.TestUnexpectedResult;
    }
    const commit = try w.head("lib");
    try std.testing.expectEqualStrings(commit, try w.remoteAt("lib", "refs/heads/main"));
    try std.testing.expectEqualStrings(commit, try w.remoteAt("lib", "refs/tags/v0.1.1"));
    // Both failures were taken as the network's, each run again: none is left.
    try std.testing.expectEqualStrings("0\n", try w.read(".", "unreached"));
}

test "a release cuts the section, gates that commit, and pushes the branch and its tag at once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    // Its pages install it, and another package, at a release of the same number; a file beside them is no page.
    const pages = [_][]const u8{ "README.md", "docs/manual/start.md" };
    const installs = try w.f.a.print("bay install {s}#v0.1.0\nbay install {s}#v0.1.0\n", .{ try w.installUrl("lib"), try w.installUrl("other") });
    for (pages ++ [_][]const u8{"examples/README.md"}) |page| try w.f.write("lib", page, installs);
    // Nor is a link one: what it leads to is not the page's alone.
    const linked = @import("builtin").target.os.tag != .windows;
    if (linked) try w.f.tmp.dir.symLink(w.f.io, "../examples/README.md", "lib/docs/linked.md", .{});
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    // Released from a branch named other than the one it moves on the remote.
    try w.git("lib", &.{ "branch", "-m", "main", "road" });
    const before = try w.head("lib");
    const released = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(released));
    const commit = try w.head("lib");
    try expectContains(released.stderr, try w.f.a.print("v0.1.1's version commit {s} landed on origin/main", .{commit[0..12]}));
    try expectContains(released.stderr, try w.f.a.print("released lib v0.1.1 at {s}: the tag v0.1.1 on origin", .{commit[0..12]}));
    try std.testing.expect(!std.mem.eql(u8, before, commit));
    try std.testing.expectEqualStrings(before, try w.out("lib", &.{ "rev-parse", "HEAD^" }));
    try std.testing.expectEqualStrings("Release v0.1.1", try w.out("lib", &.{ "log", "-1", "--format=%s" }));
    try expectContains(try w.read("lib", "build.zig.zon"), ".version = \"0.1.1\"");
    // A page's line of its own names the release it is in; the other's stays, and so does what is no page.
    for (pages) |page| try std.testing.expectEqualStrings(try w.f.a.print("bay install {s}#v0.1.1\nbay install {s}#v0.1.0\n", .{ try w.installUrl("lib"), try w.installUrl("other") }), try w.read("lib", page));
    try std.testing.expectEqualStrings(installs, try w.read("lib", "examples/README.md"));
    if (linked) try std.testing.expect(std.mem.startsWith(u8, try w.out("lib", &.{ "ls-tree", "HEAD", "docs/linked.md" }), "120000 "));
    try expectContains(try w.read("lib", "CHANGELOG.md"), try w.f.a.print("## [Unreleased]\n\n## [0.1.1] - {s}\n\n### Fixed\n\n- A fix.\n\n## [0.1.0]", .{try today(w.f.a)}));
    // The gate saw that commit, once; the remote holds it as main and as the tag, and so does the clone.
    try std.testing.expectEqual(1, try w.gated(commit));
    try std.testing.expectEqualStrings(commit, try w.remoteAt("lib", "refs/heads/main"));
    try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/heads/road"));
    try std.testing.expectEqualStrings(commit, try w.remoteAt("lib", "refs/tags/v0.1.1"));
    try std.testing.expectEqualStrings(commit, try w.out("lib", &.{ "rev-parse", "v0.1.1^{commit}" }));
    // The tag is annotated, its message the version; no hosted run passed it, so it names none.
    try std.testing.expectEqualStrings("tag", try w.out("lib", &.{ "cat-file", "-t", "v0.1.1" }));
    try std.testing.expectEqualStrings("v0.1.1", try w.out("lib", &.{ "for-each-ref", "--format=%(contents)", "refs/tags/v0.1.1" }));
    try std.testing.expectEqualStrings("", try w.out("lib", &.{ "for-each-ref", "refs/bay" }));
    // Released, it has nothing more to release.
    const again = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(again));
    try expectContains(again.stderr, "nothing to release");
    try std.testing.expectEqualStrings(commit, try w.head("lib"));
}

test "a package whose releases are tagged with no v goes on from the last one, which is not taken for a release under way" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.git("lib", &.{ "tag", "0.1.0" });
    try w.git("lib", &.{ "tag", "--delete", "v0.1.0" });
    try w.git("lib", &.{ "push", "--quiet", "origin", "0.1.0", ":refs/tags/v0.1.0" });
    // A commit past the release and nothing listed: nothing to release, and no second tag of 0.1.0.
    try w.f.write("lib", "notes.txt", "a note\n");
    try w.git("lib", &.{ "add", "." });
    try w.git("lib", &.{ "commit", "--quiet", "-m", "A note" });
    const nothing = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(nothing));
    try expectContains(nothing.stderr, "nothing to release");
    try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/tags/v0.1.0"));
    // An entry waiting is the next release.
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    const released = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(released));
    try std.testing.expectEqualStrings(try w.head("lib"), try w.remoteAt("lib", "refs/tags/v0.1.1"));
}

test "a release goes only to the remote's default branch, which a branch with no upstream takes as its upstream" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    const remote_main = try w.remoteAt("lib", "refs/heads/main");
    // A line of its own is refused, its dry run too: releases are one line.
    try w.git("lib", &.{ "checkout", "--quiet", "-b", "line-0.1" });
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    const start = try w.head("lib");
    for ([_][]const []const u8{ &.{"--dry-run"}, &.{} }) |args| {
        const off = try w.releaseIn("lib", args);
        try std.testing.expect(refused(off));
        try expectContains(off.stderr, "line-0.1 would go to origin/line-0.1, and a release goes only to origin's default branch, main, or to the maintenance line of the version it is on, line/0.1");
        try std.testing.expectEqualStrings(start, try w.head("lib"));
        try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/heads/line-0.1"));
        try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/tags/v0.1.1"));
        try std.testing.expectEqualStrings(remote_main, try w.remoteAt("lib", "refs/heads/main"));
    }
    // The default branch with no upstream goes to its own name there, which becomes its upstream.
    try w.git("lib", &.{ "checkout", "--quiet", "main" });
    try w.git("lib", &.{ "reset", "--quiet", "--hard", start });
    try w.git("lib", &.{ "branch", "--unset-upstream" });
    const dry = try w.releaseIn("lib", &.{"--dry-run"});
    try std.testing.expect(succeeded(dry));
    try expectContains(dry.stdout, "land it on origin/main");
    try expectContains(dry.stdout, "which becomes the branch's upstream");
    // The dry run set nothing.
    try std.testing.expect(!succeeded(try w.f.run("lib", &.{ "git", "config", "--get", "branch.main.remote" })));
    const released = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(released));
    const commit = try w.head("lib");
    try expectContains(released.stderr, "main has origin/main as its upstream now");
    try std.testing.expectEqualStrings(commit, try w.remoteAt("lib", "refs/heads/main"));
    try std.testing.expectEqualStrings(commit, try w.remoteAt("lib", "refs/tags/v0.1.1"));
    try std.testing.expectEqualStrings("origin/main", try w.out("lib", &.{ "rev-parse", "--abbrev-ref", "main@{upstream}" }));
    // From then on it releases as any branch with an upstream does.
    try w.change("lib", "### Fixed\n\n- Another.\n");
    const again = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(again));
    try std.testing.expect(std.mem.find(u8, again.stderr, "as its upstream now") == null);
    try std.testing.expectEqualStrings(try w.head("lib"), try w.remoteAt("lib", "refs/tags/v0.1.2"));
}

test "a maintenance line releases its patches from its own branch, made from its last tag, and never a new line or onto main" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    // The default branch moves on to a new line, 0.2.
    try w.change("lib", "### Breaking\n\n- A new line.\n");
    try std.testing.expect(succeeded(try w.releaseIn("lib", &.{})));
    const main_at = try w.remoteAt("lib", "refs/heads/main");
    // 0.1's line: its branch, made from its last tag.
    try w.git("lib", &.{ "checkout", "--quiet", "-b", "line/0.1", "v0.1.0" });
    try w.git("lib", &.{ "push", "--quiet", "--set-upstream", "origin", "line/0.1" });
    const line_start = try w.head("lib");
    // A change the line cannot take, a new line's, is refused there, its dry run too.
    try w.change("lib", "### Breaking\n\n- Not a patch.\n");
    for ([_][]const []const u8{ &.{"--dry-run"}, &.{} }) |args| {
        const breaking = try w.releaseIn("lib", args);
        try std.testing.expect(refused(breaking));
        try expectContains(breaking.stderr, "line/0.1 is 0.1's maintenance line, which takes patch releases: [Unreleased] makes 0.2.0, a release of another line, made from origin's default branch, main");
        try std.testing.expectEqualStrings(line_start, try w.remoteAt("lib", "refs/heads/line/0.1"));
    }
    try w.git("lib", &.{ "reset", "--quiet", "--hard", line_start });
    // A fix is the line's next patch: landed and tagged on the line's branch, main untouched.
    try w.change("lib", "### Fixed\n\n- A fix on the old line.\n");
    const dry = try w.releaseIn("lib", &.{"--dry-run"});
    try std.testing.expect(succeeded(dry));
    try expectContains(dry.stdout, "land it on origin/line/0.1");
    const released = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(released));
    const commit = try w.head("lib");
    try std.testing.expectEqualStrings(commit, try w.remoteAt("lib", "refs/heads/line/0.1"));
    try std.testing.expectEqualStrings(commit, try w.out("lib", &.{ "rev-parse", "v0.1.1^{commit}" }));
    try std.testing.expect((try w.remoteAt("lib", "refs/tags/v0.1.1")).len != 0);
    try std.testing.expectEqualStrings(main_at, try w.remoteAt("lib", "refs/heads/main"));
    // A branch named for a line its version is not on is no line of its.
    try w.git("lib", &.{ "checkout", "--quiet", "-b", "line/0.3" });
    try w.git("lib", &.{ "push", "--quiet", "--set-upstream", "origin", "line/0.3" });
    try w.change("lib", "### Fixed\n\n- Another.\n");
    const other = try w.releaseIn("lib", &.{});
    try std.testing.expect(refused(other));
    try expectContains(other.stderr, "line/0.3 would go to origin/line/0.3, and a release goes only to origin's default branch, main, or to the maintenance line of the version it is on, line/0.1");
}

test "the version is the section's largest change, and a dry run changes nothing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.package("stable", "1.2.3", "");
    const Case = struct { dir: []const u8, body: []const u8, version: []const u8 };
    for ([_]Case{
        .{ .dir = "lib", .body = "### Added\n\n- More.\n\n### Fixed\n\n- A fix.\n", .version = "0.1.0 -> 0.1.1 (feature)" },
        .{ .dir = "lib", .body = "### Breaking\n\n- Less.\n", .version = "0.1.0 -> 0.2.0 (breaking)" },
        .{ .dir = "lib", .body = "### Removed\n\n- An option.\n", .version = "0.1.0 -> 0.2.0 (breaking)" },
        .{ .dir = "stable", .body = "### Added\n\n- More.\n", .version = "1.2.3 -> 1.3.0 (feature)" },
        .{ .dir = "stable", .body = "### Security\n\n- A check.\n", .version = "1.2.3 -> 1.2.4 (fix)" },
    }) |case| {
        try w.change(case.dir, case.body);
        const start = try w.head(case.dir);
        const dry = try w.releaseIn(case.dir, &.{"--dry-run"});
        try std.testing.expect(succeeded(dry));
        try expectContains(dry.stdout, case.version);
        try expectContains(dry.stdout, "gate it here");
        try expectContains(dry.stdout, "push the tag v");
        // Nothing moved: the commit, the tree, the tags, the remote.
        try std.testing.expectEqualStrings(start, try w.head(case.dir));
        try std.testing.expectEqualStrings("", try w.out(case.dir, &.{ "status", "--porcelain" }));
        try std.testing.expectEqual(0, try w.gated(start));
        try w.git(case.dir, &.{ "reset", "--quiet", "--hard", "HEAD^" });
    }
}

test "a dry run builds the version commit of a package that holds a link" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    w.f.tmp.dir.symLink(w.f.io, "CHANGELOG.md", "lib/NEWS.md", .{}) catch |err| switch (err) {
        // Windows makes a link only with a privilege.
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    const dry = try w.releaseIn("lib", &.{"--dry-run"});
    try std.testing.expect(succeeded(dry));
    try expectContains(dry.stderr, "its release commit, at 0.1.1, builds");
    try std.testing.expectEqualStrings("", try w.out("lib", &.{ "status", "--porcelain" }));
}

test "each refusal names its cause and leaves the branch, the tags and the remote as they were" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    const start = try w.head("lib");
    const remote_main = try w.remoteAt("lib", "refs/heads/main");
    const Expect = struct {
        fn refusal(world: *World, said: []const u8, at: []const u8, main: []const u8) !void {
            const result = try world.releaseIn("lib", &.{});
            try std.testing.expect(refused(result));
            try expectContains(result.stderr, said);
            try std.testing.expectEqualStrings(at, try world.head("lib"));
            try std.testing.expectEqualStrings("v0.1.0", try world.out("lib", &.{ "tag", "--list" }));
            try std.testing.expectEqualStrings(main, try world.remoteAt("lib", "refs/heads/main"));
            try std.testing.expectEqualStrings("", try world.remoteAt("lib", "refs/tags/v0.1.1"));
        }
    };
    // A tree with changes.
    try w.f.write("lib", "stray.txt", "x");
    try Expect.refusal(&w, "the tree has changes", start, remote_main);
    // So it is where the person's own git status leaves out the files git does not hold.
    try w.git("lib", &.{ "config", "status.showUntrackedFiles", "no" });
    try Expect.refusal(&w, "the tree has changes", start, remote_main);
    try std.testing.expectEqualStrings("x", try w.read("lib", "stray.txt"));
    try w.git("lib", &.{ "config", "--unset", "status.showUntrackedFiles" });
    try w.f.tmp.dir.deleteFile(w.f.io, "lib/stray.txt");
    // A remote pushed to by anything but SSH.
    try w.git("lib", &.{ "remote", "set-url", "--push", "origin", try w.path("remotes/lib.git") });
    try Expect.refusal(&w, "which is not SSH", start, remote_main);
    try w.git("lib", &.{ "remote", "set-url", "--push", "origin", try w.sshUrl("lib") });
    // A remote that refuses the connection, which says nothing of its default branch.
    try w.f.write(".", "denied", "now\n");
    try w.f.env.put("SSH_DENIED", try w.path("denied"));
    const denied = try w.releaseIn("lib", &.{});
    try std.testing.expect(refused(denied));
    try expectContains(denied.stderr, "Permission denied (publickey).");
    try expectLacks(denied.stderr, "default branch");
    try std.testing.expectEqualStrings(start, try w.head("lib"));
    _ = w.f.env.swapRemove("SSH_DENIED");
    // HEAD detached, and a branch with no upstream that more than one remote could take.
    try w.git("lib", &.{ "checkout", "--quiet", "--detach" });
    try Expect.refusal(&w, "HEAD is detached", start, remote_main);
    try w.git("lib", &.{ "checkout", "--quiet", "-b", "loose" });
    try w.git("lib", &.{ "remote", "add", "mirror", try w.sshUrl("lib") });
    try Expect.refusal(&w, "loose has no upstream, and more than one remote could take it", start, remote_main);
    try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/heads/loose"));
    try w.git("lib", &.{ "remote", "remove", "mirror" });
    try w.git("lib", &.{ "checkout", "--quiet", "main" });
    // The manifest and the CHANGELOG at different releases.
    try w.f.write("lib", "build.zig.zon", try std.mem.replaceOwned(u8, w.f.a, try w.read("lib", "build.zig.zon"), "\"0.1.0\"", "\"0.1.5\""));
    try w.git("lib", &.{ "commit", "--quiet", "-am", "Hand bump" });
    try Expect.refusal(&w, "build.zig.zon's .version is 0.1.5 and CHANGELOG.md's newest release is 0.1.0", try w.head("lib"), remote_main);
    try w.git("lib", &.{ "reset", "--quiet", "--hard", start });
    // A retraction no bay could read.
    try w.f.write("lib", "build.zig.zon", try std.mem.replaceOwned(u8, w.f.a, try w.read("lib", "build.zig.zon"), "    .dependencies = .{},\n", "    .dependencies = .{},\n    .retracted = .{ \"0.0.1: slow\", \"0.0.3 - 0.0.2\" },\n"));
    try w.git("lib", &.{ "commit", "--quiet", "-am", "Retract" });
    try Expect.refusal(&w, "build.zig.zon's .retracted entry \"0.0.3 - 0.0.2\" is no version", try w.head("lib"), remote_main);
    try w.git("lib", &.{ "reset", "--quiet", "--hard", start });
    // An entry under no group.
    try w.change("lib", "- Loose.\n");
    try Expect.refusal(&w, "CHANGELOG.md:5: an entry under no group", try w.head("lib"), remote_main);
    try w.git("lib", &.{ "reset", "--quiet", "--hard", start });
    // A pin at no release: a Zig package on a branch, and on a version tag that does not name
    // the pinned commit; one at a release whose hash its URL does not hold; an archive that is
    // no package (an `N-V-` hash) on a branch; and a package that says it is none, at an exact
    // commit, which the hash its URL holds gives away.
    try w.package("dep", "0.1.0", "");
    const package_hash = "dep-0.1.0-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    const plain_hash = "N-V-__8AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    const pins = [_]struct { []const u8, []const u8, []const u8, []const u8 }{
        .{ "?ref=main", try w.head("dep"), package_hash, "dep (a Zig package at main: a package is released at a version tag) pinned at no release" },
        .{ "?ref=v0.1.0", start, package_hash, "dep (a Zig package: v0.1.0 is no tag at " },
        // At the tag, by a hash of other content: Zig would take what its cache held under it.
        .{ "?ref=v0.1.0", try w.head("dep"), package_hash, "dep (its .hash is dep-0.1.0-AAAA" },
        .{ "?ref=main", try w.head("dep"), plain_hash, "dep (no Zig package, at main, which moves" },
        .{ "", try w.head("dep"), plain_hash, "dep (its .hash is N-V-__8AAAA" },
    };
    for (pins) |pin| {
        const ref, const commit, const hash, const said = pin;
        const dev = try w.f.a.print("    .dependencies = .{{}},\n    .dev_dependencies = .{{ .dep = .{{ .url = \"{s}{s}#{s}\", .hash = \"{s}\" }} }},\n", .{ try w.pinUrl("dep"), ref, commit, hash });
        try w.f.write("lib", "build.zig.zon", try std.mem.replaceOwned(u8, w.f.a, try w.read("lib", "build.zig.zon"), "    .dependencies = .{},\n", dev));
        try w.git("lib", &.{ "commit", "--quiet", "-am", "Pin dep" });
        try Expect.refusal(&w, said, try w.head("lib"), remote_main);
        try w.git("lib", &.{ "reset", "--quiet", "--hard", start });
    }
    // A development pin at a commit is refused as a runtime pin at it is, whatever the package.
    for ([_][]const u8{ "shakedown", "preflight" }) |tool| {
        try w.package(tool, "0.6.0", "");
        for ([_][2][]const u8{ .{ "dev_dependencies", "dependencies" }, .{ "dependencies", "dev_dependencies" } }) |lists| {
            const pinned = try w.f.a.print("    .{s} = .{{ .{s} = .{{ .url = \"{s}?ref=main#{s}\", .hash = \"{s}-0.6.0-{s}\" }} }},\n    .{s} = .{{}},\n", .{ lists[0], tool, try w.pinUrl(tool), try w.head(tool), tool, &@as([44]u8, @splat('A')), lists[1] });
            try w.f.write("lib", "build.zig.zon", try std.mem.replaceOwned(u8, w.f.a, try w.read("lib", "build.zig.zon"), "    .dependencies = .{},\n", pinned));
            try w.git("lib", &.{ "commit", "--quiet", "-am", "Pin a tool at a commit" });
            try Expect.refusal(&w, try w.f.a.print("{s} (a Zig package at main: a package is released at a version tag) pinned at no release", .{tool}), try w.head("lib"), remote_main);
            try w.git("lib", &.{ "reset", "--quiet", "--hard", start });
        }
    }
    // The version to come tagged already, on the remote.
    try w.git(".", &.{ "clone", "--quiet", try w.path("remotes/lib.git"), "other" });
    try w.git("other", &.{ "tag", "v0.1.1" });
    try w.git("other", &.{ "push", "--quiet", "origin", "v0.1.1" });
    const tagged = try w.releaseIn("lib", &.{});
    try std.testing.expect(refused(tagged));
    try expectContains(tagged.stderr, "v0.1.1 is on origin already");
    try std.testing.expectEqualStrings(start, try w.head("lib"));
    try w.git("other", &.{ "push", "--quiet", "origin", ":refs/tags/v0.1.1" });
    // A branch behind its remote.
    try w.f.write("other", "more.txt", "x");
    try w.git("other", &.{ "add", "." });
    try w.git("other", &.{ "commit", "--quiet", "-m", "Elsewhere" });
    try w.git("other", &.{ "push", "--quiet", "origin", "main" });
    try Expect.refusal(&w, "main is behind origin/main", start, try w.remoteAt("other", "refs/heads/main"));
    // Nothing in [Unreleased] is nothing to release, which is no failure.
    try w.git("lib", &.{ "reset", "--quiet", "--hard", "origin/main" });
    const empty = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(empty));
    try expectContains(empty.stderr, "nothing to release");
}

test "a package whose tool is pinned at no version tag, or by a hash its tag does not hold, is not released, and one whose tool is at its release is" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    try w.package("gate", "0.1.0", "");
    const released = try w.head("gate");
    try w.change("gate", "### Added\n\n- A thing to come.\n");
    try w.git("gate", &.{ "push", "--quiet", "origin", "main" });
    const ahead = try w.head("gate");
    try w.package("lib", "0.1.0", "");
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    const start = try w.head("lib");
    // At a commit no tag names.
    try std.testing.expect(succeeded(try w.f.bay("lib", &.{ "add", "--tool", try a.print("{s}#{s}", .{ try w.pinUrl("gate"), ahead }) })));
    try w.git("lib", &.{ "add", "." });
    try w.git("lib", &.{ "commit", "--quiet", "-m", "Develop with gate at a commit" });
    const at = try w.head("lib");
    for ([_][]const []const u8{ &.{"--dry-run"}, &.{} }) |args| {
        const refusal = try w.releaseIn("lib", args);
        try std.testing.expect(refused(refusal));
        try expectContains(refusal.stderr, "gate (a Zig package at ");
        try expectContains(refusal.stderr, "pinned at no release");
    }
    try std.testing.expectEqualStrings(at, try w.head("lib"));
    try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/tags/v0.1.1"));
    try w.git("lib", &.{ "reset", "--quiet", "--hard", start });
    // At a tag that is not at the commit, and at its tag by another content's hash.
    try std.testing.expect(succeeded(try w.f.bay("lib", &.{ "add", "--tool", try a.print("{s}#v0.1.0", .{try w.pinUrl("gate")}) })));
    const true_pin = try w.read("lib", "build.zig.zon");
    const hash_at = std.mem.find(u8, true_pin, "gate-0.1.0-").? + "gate-0.1.0-".len; // safe: the pin just added
    for ([_]struct { []const u8, []const u8 }{
        .{ try std.mem.replaceOwned(u8, a, true_pin, released, ahead), "gate (a Zig package: v0.1.0 is no tag at " },
        .{ try std.mem.concat(a, u8, &.{ true_pin[0..hash_at], &@as([44]u8, @splat('A')), true_pin[hash_at + 44 ..] }), "gate (its .hash is gate-0.1.0-AAAA" },
    }) |case| {
        try w.f.write("lib", "build.zig.zon", case[0]);
        try w.git("lib", &.{ "add", "." });
        try w.git("lib", &.{ "commit", "--quiet", "-m", "Develop with gate" });
        const refusal = try w.releaseIn("lib", &.{});
        try std.testing.expect(refused(refusal));
        try expectContains(refusal.stderr, case[1]);
        try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/tags/v0.1.1"));
    }
    try w.f.write("lib", "build.zig.zon", true_pin);
    try w.git("lib", &.{ "add", "." });
    try w.git("lib", &.{ "commit", "--quiet", "-m", "Develop with gate 0.1.0" });
    const done = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(done));
    try std.testing.expectEqualStrings(try w.head("lib"), try w.remoteAt("lib", "refs/tags/v0.1.1"));
}

test "bay pin moves a tool onto its release, which the CHANGELOG names as what the package is developed with" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    try w.package("gate", "0.1.0", "");
    try w.package("lib", "0.1.0", "");
    try std.testing.expect(succeeded(try w.f.bay("lib", &.{ "add", "--tool", try a.print("{s}#v0.1.0", .{try w.pinUrl("gate")}) })));
    try w.git("lib", &.{ "add", "." });
    try w.git("lib", &.{ "commit", "--quiet", "-m", "Develop with gate" });
    try w.git("lib", &.{ "push", "--quiet", "origin", "main" });
    try w.change("gate", "### Fixed\n\n- A fix.\n");
    try std.testing.expect(succeeded(try w.releaseIn("gate", &.{})));
    try std.testing.expect(succeeded(try w.f.bay("lib", &.{ "pin", "gate", "0.1.1" })));
    try std.testing.expectEqualStrings("Pin gate 0.1.1", try w.out("lib", &.{ "log", "-1", "--format=%s" }));
    const listed = try w.f.bay("lib", &.{"list"});
    try std.testing.expect(succeeded(listed));
    try expectContains(listed.stdout, ".dev_dependencies: none\n.tools\n  gate  ");
    try expectContains(try w.read("lib", "build.zig.zon"), "?ref=v0.1.1#");
    try expectContains(try w.read("lib", "CHANGELOG.md"), "## [Unreleased]\n\n### Changed\n\n- Developed with gate 0.1.1.\n");
    try std.testing.expectEqualStrings(try w.head("lib"), try w.remoteAt("lib", "refs/heads/main"));
    try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/tags/v0.1.1"));
}

test "a red gate tags nothing, pushes nothing, and puts the branch back" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.f.write("lib", "red", "");
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    const start = try w.head("lib");
    const remote_main = try w.remoteAt("lib", "refs/heads/main");
    const result = try w.releaseIn("lib", &.{});
    // Refused is exit 1, never 0: a script reads the code, not the sentence.
    try std.testing.expect(result.term == .exited and result.term.exited == 1);
    try expectContains(result.stderr, "the gate is red here (its output: ");
    try expectContains(result.stderr, "gate-here.log): nothing was tagged or pushed");
    // The log holds the red gate's own output.
    try expectContains(try w.read("lib", ".zig-cache/bay/release/gate-here.log"), "error: Red");
    try std.testing.expectEqualStrings(start, try w.head("lib"));
    try std.testing.expectEqualStrings("", try w.out("lib", &.{ "status", "--porcelain" }));
    try expectContains(try w.read("lib", "CHANGELOG.md"), "## [Unreleased]\n\n### Fixed\n\n- A fix.\n");
    try std.testing.expectEqualStrings("v0.1.0", try w.out("lib", &.{ "tag", "--list" }));
    try std.testing.expectEqualStrings(remote_main, try w.remoteAt("lib", "refs/heads/main"));
    try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/tags/v0.1.1"));
}

test "a package on GitHub with a workflow of its own and no ci/plan.json is gated here, and said to be" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    try w.package("p", "1.0.0", "");
    try w.f.tmp.dir.createDirPath(w.f.io, "p/.github/workflows");
    try w.f.write("p", ".github/workflows/ci.yml", "on:\n  workflow_dispatch:\n    inputs:\n      build:\n        type: choice\n        options: [debug, release]\n");
    try w.f.write("p", "red", "");
    try w.git("p", &.{ "add", "." });
    try w.git("p", &.{ "commit", "--quiet", "-m", "A workflow of its own" });
    const home = try w.path("ssh-home");
    try w.git(".", &.{ "init", "--quiet", "--bare", "--initial-branch=main", try std.Io.Dir.path.join(a, &.{ home, "o", "p.git" }) });
    try w.f.env.put("SSH_HOME", home);
    try w.git("p", &.{ "remote", "set-url", "origin", "git@github.com:o/p.git" });
    try w.git("p", &.{ "push", "--quiet", "--set-upstream", "origin", "main", "--tags" });
    try w.change("p", "### Added\n\n- A step.\n");
    var fake: FakeGitHub = try .init(w.f.io);
    defer fake.server.deinit(w.f.io);
    const result = try fake.release(&w, "p", "t", &.{});
    try std.testing.expect(refused(result));
    try expectContains(result.stderr, "v1.1.0 is gated here: no ci/plan.json with a release tier says which runs on GitHub would prove it");
    try expectContains(result.stderr, "the gate is red here (its output: ");
    try std.testing.expectEqualStrings("v1.0.0", try w.out("p", &.{ "tag", "--list" }));
    try expectLacks(try w.out("p", &.{ "ls-remote", "origin" }), "v1.1.0");
}

test "a release whose version commit cannot be made leaves the tree as it was, and what it wrote in a git tree it names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    const start = try w.head("lib");
    // The commit is refused, as a hook, a signature that fails or a missing identity refuses one.
    const hook = "lib/.git/hooks/pre-commit";
    try w.f.tmp.dir.createDirPath(w.f.io, "lib/.git/hooks");
    try release_world.refusing(&w, hook);
    const stopped = try w.releaseIn("lib", &.{});
    try std.testing.expect(refused(stopped));
    try std.testing.expectEqualStrings(start, try w.head("lib"));
    try std.testing.expectEqualStrings("", try w.out("lib", &.{ "status", "--porcelain" }));
    try expectContains(try w.read("lib", "CHANGELOG.md"), "## [Unreleased]\n\n### Fixed\n\n- A fix.\n");
    const says = "they are kept in the git tree ";
    try expectContains(stopped.stderr, says);
    const tree = stopped.stderr[std.mem.find(u8, stopped.stderr, says).? + says.len ..][0..12];
    try expectContains(try w.out("lib", &.{ "show", try w.f.a.print("{s}:CHANGELOG.md", .{tree}) }), "## [0.1.1] - ");
    // Nothing stands in the way of the next one.
    try w.f.tmp.dir.deleteFile(w.f.io, hook);
    try std.testing.expect(succeeded(try w.releaseIn("lib", &.{})));
    try std.testing.expectEqualStrings(try w.head("lib"), try w.remoteAt("lib", "refs/tags/v0.1.1"));
}

test "two branches adding lines under one group rebase with no conflict, and release as one group" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.change("lib", "### Fixed\n\n- Base.\n");
    try w.git("lib", &.{ "push", "--quiet", "origin", "main" });
    try w.git(".", &.{ "clone", "--quiet", try w.path("remotes/lib.git"), "other" });
    // Each adds its line under Fixed, at the same place.
    for ([_][]const u8{ "lib", "other" }, [_][]const u8{ "- Ours.", "- Theirs." }) |dir, line| {
        try w.f.write(dir, "CHANGELOG.md", try std.mem.replaceOwned(u8, w.f.a, try w.read(dir, "CHANGELOG.md"), "- Base.\n", try w.f.a.print("- Base.\n{s}\n", .{line})));
        try w.git(dir, &.{ "commit", "--quiet", "-am", line });
    }
    try w.git("other", &.{ "push", "--quiet", "origin", "main" });
    try w.git("lib", &.{ "fetch", "--quiet", "origin" });
    try w.git("lib", &.{ "rebase", "--quiet", "origin/main" });
    const merged = try w.read("lib", "CHANGELOG.md");
    try expectContains(merged, "- Ours.");
    try expectContains(merged, "- Theirs.");
    try std.testing.expect(std.mem.find(u8, merged, "<<<<<<<") == null);
    try std.testing.expect(succeeded(try w.releaseIn("lib", &.{})));
    try expectContains(try w.read("lib", "CHANGELOG.md"), "## [0.1.1]");
    const released = try w.read("lib", "CHANGELOG.md");
    try std.testing.expectEqual(1, std.mem.count(u8, released, "### Fixed\n\n- Base.\n"));
    try expectContains(released, "- Theirs.");
    try expectContains(released, "- Ours.");
    // Without the union driver, git leaves the same rebase in conflict.
    try w.package("plain", "0.1.0", "");
    try w.f.write("plain", ".gitattributes", "");
    try w.change("plain", "### Fixed\n\n- Base.\n");
    try w.git("plain", &.{ "push", "--quiet", "origin", "main" });
    try w.git(".", &.{ "clone", "--quiet", try w.path("remotes/plain.git"), "plain-other" });
    for ([_][]const u8{ "plain", "plain-other" }, [_][]const u8{ "- Ours.", "- Theirs." }) |dir, line| {
        try w.f.write(dir, "CHANGELOG.md", try std.mem.replaceOwned(u8, w.f.a, try w.read(dir, "CHANGELOG.md"), "- Base.\n", try w.f.a.print("- Base.\n{s}\n", .{line})));
        try w.git(dir, &.{ "commit", "--quiet", "-am", line });
    }
    try w.git("plain-other", &.{ "push", "--quiet", "origin", "main" });
    try w.git("plain", &.{ "fetch", "--quiet", "origin" });
    try std.testing.expect(refused(try w.f.run("plain", &.{ "git", "rebase", "--quiet", "origin/main" })));
}

test "a release stopped after its commit or its push is finished, and never tags a commit no gate passed" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    const hook = "remotes/lib.git/hooks/pre-receive";
    // A gate that passed and a push the remote refused: the gated commit stays, recorded.
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    try refusePushes(&w, hook);
    const stopped = try w.releaseIn("lib", &.{});
    try std.testing.expect(refused(stopped));
    try expectContains(stopped.stderr, "the push to origin failed, and nothing moved there");
    const commit = try w.head("lib");
    try std.testing.expectEqualStrings("Release v0.1.1", try w.out("lib", &.{ "log", "-1", "--format=%s" }));
    try std.testing.expectEqualStrings(commit, try w.gateRecord("lib", "v0.1.1"));
    try std.testing.expectEqualStrings("", try w.out("lib", &.{ "for-each-ref", "refs/bay" }));
    try std.testing.expectEqualStrings("v0.1.0", try w.out("lib", &.{ "tag", "--list" }));
    try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/tags/v0.1.1"));
    // A run stopped before its gate ended has no record: the next run gates the commit again,
    // and a ref made by hand where bay once kept the record is no gate passed.
    try w.f.tmp.dir.deleteTree(w.f.io, try w.f.dataDir(&.{"gated"}));
    try w.git("lib", &.{ "update-ref", "refs/bay/gated/v0.1.1", commit });
    try w.f.tmp.dir.deleteFile(w.f.io, hook);
    const resumed = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(resumed));
    try expectContains(resumed.stderr, "v0.1.1 is under way");
    try std.testing.expectEqual(2, try w.gated(commit));
    try std.testing.expectEqualStrings("", try w.gateRecord("lib", "v0.1.1"));
    try std.testing.expectEqualStrings(commit, try w.remoteAt("lib", "refs/tags/v0.1.1"));
    // With the record, the next run pushes the gated commit without gating it again.
    try w.change("lib", "### Fixed\n\n- Another fix.\n");
    try refusePushes(&w, hook);
    try std.testing.expect(refused(try w.releaseIn("lib", &.{})));
    const second = try w.head("lib");
    try w.f.tmp.dir.deleteFile(w.f.io, hook);
    const pushed = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(pushed));
    try expectContains(pushed.stderr, "was gated green here; landing it");
    try std.testing.expectEqual(1, try w.gated(second));
    try std.testing.expectEqualStrings(second, try w.remoteAt("lib", "refs/tags/v0.1.2"));
    // Held with --no-push: gated, recorded, nothing on the remote; the next run pushes it ungated.
    try w.change("lib", "### Fixed\n\n- A held fix.\n");
    const held = try w.releaseIn("lib", &.{"--no-push"});
    try std.testing.expect(succeeded(held));
    try expectContains(held.stderr, "v0.1.3 at");
    const third = try w.head("lib");
    try std.testing.expectEqualStrings(third, try w.gateRecord("lib", "v0.1.3"));
    try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/tags/v0.1.3"));
    try std.testing.expect(succeeded(try w.releaseIn("lib", &.{})));
    try std.testing.expectEqual(1, try w.gated(third));
    try std.testing.expectEqualStrings(third, try w.remoteAt("lib", "refs/tags/v0.1.3"));
    // Pushed, with the tag here lost before the read-back: the remote's is taken.
    try w.git("lib", &.{ "tag", "--delete", "v0.1.3" });
    const confirmed = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(confirmed));
    try expectContains(confirmed.stderr, "v0.1.3 is on origin at");
    try std.testing.expectEqualStrings(third, try w.out("lib", &.{ "rev-parse", "v0.1.3^{commit}" }));
    try std.testing.expectEqualStrings("tag", try w.out("lib", &.{ "cat-file", "-t", "v0.1.3" }));
    // A stopped release under a later commit whose entry is under [Unreleased] is refused,
    // naming it; with the entry in the release's own section, the later head is released.
    try w.change("lib", "### Fixed\n\n- A third fix.\n");
    try refusePushes(&w, hook);
    try std.testing.expect(refused(try w.releaseIn("lib", &.{})));
    try w.f.tmp.dir.deleteFile(w.f.io, hook);
    try w.change("lib", "### Fixed\n\n- Later.\n");
    const buried = try w.releaseIn("lib", &.{});
    try std.testing.expect(refused(buried));
    try expectContains(buried.stderr, "CHANGELOG.md releases 0.1.4, which no tag names yet, and its [Unreleased] section lists entries");
    try w.git("lib", &.{ "reset", "--quiet", "--hard", "HEAD~1" });
    const log = try w.read("lib", "CHANGELOG.md");
    try w.f.write("lib", "CHANGELOG.md", try std.mem.replaceOwned(u8, w.f.a, log, "- A third fix.\n", "- A third fix.\n- Later.\n"));
    try w.git("lib", &.{ "commit", "--quiet", "-am", "Later" });
    const later = try w.head("lib");
    const taken = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(taken));
    try expectContains(taken.stderr, "v0.1.4 is under way");
    try std.testing.expectEqualStrings(later, try w.remoteAt("lib", "refs/tags/v0.1.4"));
    // A tag made here and never pushed is refused.
    try w.change("lib", "### Fixed\n\n- A fourth fix.\n");
    try w.git("lib", &.{ "tag", "v0.1.5" });
    const local = try w.releaseIn("lib", &.{});
    try std.testing.expect(refused(local));
    try expectContains(local.stderr, "is tagged here already");
    try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/tags/v0.1.5"));
}

test "the machine that releases runs the jobs any machine runs, whatever its environment says" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    // Inherited, it would have left the source checks to a machine that is not there.
    try w.f.env.put("PREFLIGHT_PORTABLE", "elsewhere");
    const result = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(result));
    const commit = try w.head("lib");
    try std.testing.expect(try w.gatedWith(commit, "unset"));
    try std.testing.expect(!try w.gatedWith(commit, "elsewhere"));
}

test "a release's gate builds with the Zig the manifest names, never the shell's ZIG" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    // A stand-in that passed every build would call the gate green; this one
    // is no program at all, so a gate that took it could not run.
    try w.f.env.put("ZIG", try w.path("no-zig-here"));
    const result = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(result));
    try std.testing.expect(try w.gatedWith(try w.head("lib"), "unset"));
}

test "a machine gates the release beside this one, and its red stops it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    try w.f.tmp.dir.createDirPath(w.f.io, fixture.config_dir);
    const machine = try std.mem.replaceOwned(u8, w.f.a, try w.path("machine"), "\\", "/");
    try w.f.write(fixture.config_dir, "machines.zon", try w.f.a.print(".{{ .{{ .name = \"elsewhere\", .bay = .{{\"{s}\"}}, .directory = \"{s}\" }} }}\n", .{ try std.mem.replaceOwned(u8, w.f.a, w.f.bay_path, "\\", "\\\\"), machine }));
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    const result = try w.releaseIn("lib", &.{});
    try std.testing.expect(succeeded(result));
    const commit = try w.head("lib");
    // Gated here and there, the machine's lines named.
    try expectContains(result.stderr, "elsewhere: bay: gating");
    try expectContains(result.stderr, "gate on elsewhere: green");
    try std.testing.expectEqualStrings(commit, try w.out("machine/lib", &.{ "rev-parse", "HEAD" }));
    if (try w.gated(commit) != 2) {
        std.debug.print("{s} gated {d} times; bay said:\n{s}\n", .{ commit, try w.gated(commit), result.stderr });
        return error.TestUnexpectedResult;
    }
    // The source checks run once: here, where the release is made, and not on the machine beside it.
    try std.testing.expect(try w.gatedWith(commit, "unset"));
    try std.testing.expect(try w.gatedWith(commit, "elsewhere"));
    // Its directory named from where bay runs there, as over ssh from the login's home: the same copy.
    try w.f.write(fixture.config_dir, "machines.zon", try w.f.a.print(".{{ .{{ .name = \"elsewhere\", .bay = .{{\"{s}\"}}, .directory = \"../machine\" }} }}\n", .{try std.mem.replaceOwned(u8, w.f.a, w.f.bay_path, "\\", "\\\\")}));
    try w.change("lib", "### Fixed\n\n- A second fix.\n");
    const from_there = try w.releaseIn("lib", &.{});
    if (!succeeded(from_there)) std.debug.print("{s}\n", .{from_there.stderr});
    try std.testing.expect(succeeded(from_there));
    try expectContains(from_there.stderr, "gate on elsewhere: green");
    try std.testing.expectEqualStrings(try w.head("lib"), try w.out("machine/lib", &.{ "rev-parse", "HEAD" }));
    // A machine whose gate is red: nothing is tagged.
    try w.f.write(fixture.config_dir, "machines.zon", ".{ .{ .name = \"broken\", .bay = .{ \"git\", \"no-such-command\" }, .directory = \"/nowhere\" } }\n");
    try w.change("lib", "### Fixed\n\n- Another fix.\n");
    const start = try w.head("lib");
    const red = try w.releaseIn("lib", &.{});
    try std.testing.expect(refused(red));
    try std.testing.expect(red.term == .exited and red.term.exited == 1);
    try expectContains(red.stderr, "the gate is red on broken (its output: ");
    try expectContains(red.stderr, "gate-broken.log)");
    try std.testing.expectEqualStrings(start, try w.head("lib"));
    try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/tags/v0.1.3"));
}

test "a release on GitHub is published with its section as notes and the dist step's programs; one left without a token is finished at its tag" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    try w.package("p", "1.0.0", "");
    try w.f.write("p", "build.zig", dist_build);
    try w.git("p", &.{ "commit", "--quiet", "-am", "A dist step" });
    // Its remote named as GitHub names it; the ssh stand-in reaches it under its home.
    const home = try w.path("ssh-home");
    try w.git(".", &.{ "init", "--quiet", "--bare", "--initial-branch=main", try std.Io.Dir.path.join(a, &.{ home, "o", "p.git" }) });
    try w.f.env.put("SSH_HOME", home);
    try w.git("p", &.{ "remote", "set-url", "origin", "git@github.com:o/p.git" });
    try w.git("p", &.{ "push", "--quiet", "--set-upstream", "origin", "main", "--tags" });
    var fake: FakeGitHub = try .init(w.f.io);
    defer fake.server.deinit(w.f.io);
    const api = try fake.url(a);

    // Released with a token: GitHub holds no release for the tag, so one is made with the
    // section as its notes, and the program and its SHA256SUMS are uploaded.
    try w.change("p", "### Added\n\n- A step.\n");
    const program = try w.read("p", "lib.zig");
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(program, &digest, .{});
    const sums = try a.print("{s}  p-program\n", .{&std.fmt.bytesToHex(digest, .lower)});
    const made = try a.print("{{\"id\":7,\"upload_url\":\"{s}/upload{{?name,label}}\",\"html_url\":\"https://github.com/o/p/releases/tag/v1.1.0\"}}", .{api});
    const published = try fake.release(&w, "p", "t", &.{
        .{ .status = .not_found, .body = "{\"message\":\"Not Found\"}" },
        .{ .status = .created, .body = made },
        .{ .status = .created, .body = "{}" },
        .{ .status = .created, .body = "{}" },
    });
    try std.testing.expect(succeeded(published));
    try expectContains(published.stderr, "v1.1.0 on GitHub: https://github.com/o/p/releases/tag/v1.1.0, with 2 files");
    const seen = fake.seen.items;
    try std.testing.expectEqual(4, seen.len);
    try std.testing.expectEqualStrings("/repos/o/p/releases/tags/v1.1.0", seen[0].target);
    try std.testing.expectEqualStrings("Bearer t", seen[0].authorization);
    try std.testing.expectEqual(std.http.Method.POST, seen[1].method);
    try std.testing.expectEqualStrings("/repos/o/p/releases", seen[1].target);
    try std.testing.expectEqualStrings("{\"tag_name\":\"v1.1.0\",\"name\":\"v1.1.0\",\"body\":\"### Added\\n\\n- A step.\",\"make_latest\":\"true\"}", seen[1].body);
    try std.testing.expectEqualStrings("/upload?name=p-program", seen[2].target);
    try std.testing.expectEqualStrings(program, seen[2].body);
    try std.testing.expectEqualStrings("/upload?name=SHA256SUMS", seen[3].target);
    try std.testing.expectEqualStrings(sums, seen[3].body);

    // Released with no token: tagged and pushed, its GitHub Release left for a later run.
    try w.change("p", "### Fixed\n\n- A bug.\n");
    const later = try w.read("p", "lib.zig");
    const tokenless = try fake.release(&w, "p", "", &.{});
    try std.testing.expect(succeeded(tokenless));
    try expectContains(tokenless.stderr, "v1.1.1 has no GitHub Release: GITHUB_TOKEN is not set");
    try std.testing.expectEqual(0, fake.seen.items.len);
    try std.testing.expectEqualStrings(try w.head("p"), try w.remoteAt("p", "refs/tags/v1.1.1"));
    // Run again at the tag with one, it finishes the release a run that stopped part way left:
    // only the file GitHub does not hold yet is uploaded.
    std.crypto.hash.sha2.Sha256.hash(later, &digest, .{});
    const held = try a.print("{{\"id\":8,\"upload_url\":\"{s}/upload{{?name,label}}\",\"html_url\":\"https://github.com/o/p/releases/tag/v1.1.1\",\"assets\":[{{\"name\":\"p-program\"}}]}}", .{try fake.url(a)});
    const finished = try fake.release(&w, "p", "t", &.{
        .{ .status = .ok, .body = held },
        .{ .status = .created, .body = "{}" },
    });
    try std.testing.expect(succeeded(finished));
    try expectContains(finished.stderr, "nothing to release");
    try std.testing.expectEqual(2, fake.seen.items.len);
    try std.testing.expectEqualStrings("/repos/o/p/releases/tags/v1.1.1", fake.seen.items[0].target);
    try std.testing.expectEqualStrings("/upload?name=SHA256SUMS", fake.seen.items[1].target);
    try std.testing.expectEqualStrings(try a.print("{s}  p-program\n", .{&std.fmt.bytesToHex(digest, .lower)}), fake.seen.items[1].body);
}

test "a release's GitHub Release is finished at its tag wherever the default branch stands, the latest only where no later version is tagged" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    try w.package("p", "1.0.0", "");
    try w.f.write("p", "build.zig", dist_build);
    try w.git("p", &.{ "commit", "--quiet", "-am", "A dist step" });
    const home = try w.path("ssh-home");
    try w.git(".", &.{ "init", "--quiet", "--bare", "--initial-branch=main", try std.Io.Dir.path.join(a, &.{ home, "o", "p.git" }) });
    try w.f.env.put("SSH_HOME", home);
    try w.git("p", &.{ "remote", "set-url", "origin", "git@github.com:o/p.git" });
    try w.git("p", &.{ "push", "--quiet", "--set-upstream", "origin", "main", "--tags" });
    var fake: FakeGitHub = try .init(w.f.io);
    defer fake.server.deinit(w.f.io);

    // Released with no token: tagged and pushed, its GitHub Release left for later.
    try w.change("p", "### Added\n\n- A step.\n");
    const program = try w.read("p", "lib.zig");
    const tokenless = try fake.release(&w, "p", "", &.{});
    try std.testing.expect(succeeded(tokenless));
    const tagged = try w.remoteAt("p", "refs/tags/v1.1.0");
    // The default branch moves on past the tag, as beside a maintenance line: a change
    // landed and not released, so no branch's head is the tag.
    try w.change("p", "### Fixed\n\n- A bug.\n");
    try w.git("p", &.{ "push", "--quiet", "origin", "main" });

    // At the tag, detached, the release is finished from the tag alone: its section as notes, the
    // dist step's program built from the tag and its SHA256SUMS, and the repository's latest.
    try w.git("p", &.{ "checkout", "--quiet", "--detach", "v1.1.0" });
    const made = try a.print("{{\"id\":7,\"upload_url\":\"{s}/upload{{?name,label}}\",\"html_url\":\"https://github.com/o/p/releases/tag/v1.1.0\"}}", .{try fake.url(a)});
    const absent: FakeGitHub.Reply = .{ .status = .not_found, .body = "{\"message\":\"Not Found\"}" };
    const finished = try fake.release(&w, "p", "t", &.{ absent, .{ .status = .created, .body = made }, .{ .status = .created, .body = "{}" }, .{ .status = .created, .body = "{}" } });
    if (!succeeded(finished)) std.debug.print("{s}\n", .{finished.stderr});
    try std.testing.expect(succeeded(finished));
    try expectContains(finished.stderr, "v1.1.0 on GitHub: https://github.com/o/p/releases/tag/v1.1.0, with 2 files");
    try std.testing.expectEqual(4, fake.seen.items.len);
    try std.testing.expectEqualStrings("/repos/o/p/releases/tags/v1.1.0", fake.seen.items[0].target);
    try std.testing.expectEqualStrings("{\"tag_name\":\"v1.1.0\",\"name\":\"v1.1.0\",\"body\":\"### Added\\n\\n- A step.\",\"make_latest\":\"true\"}", fake.seen.items[1].body);
    try std.testing.expectEqualStrings("/upload?name=p-program", fake.seen.items[2].target);
    try std.testing.expectEqualStrings(program, fake.seen.items[2].body);
    // Nothing is pushed or moved: the tag and the default branch stand where they were.
    try std.testing.expectEqualStrings(tagged, try w.head("p"));
    try std.testing.expectEqualStrings(tagged, try w.remoteAt("p", "refs/tags/v1.1.0"));
    try std.testing.expect(!std.mem.eql(u8, tagged, try w.remoteAt("p", "refs/heads/main")));

    // A later version tagged on the remote: the older tag's release is not made the latest.
    try w.git("p", &.{ "push", "--quiet", "origin", "main:refs/tags/v1.2.0" });
    // The fake answers on a new port each run: the release it makes names that run's.
    const remade = try a.print("{{\"id\":7,\"upload_url\":\"{s}/upload{{?name,label}}\",\"html_url\":\"https://github.com/o/p/releases/tag/v1.1.0\"}}", .{try fake.url(a)});
    const older = try fake.release(&w, "p", "t", &.{ absent, .{ .status = .created, .body = remade }, .{ .status = .created, .body = "{}" }, .{ .status = .created, .body = "{}" } });
    if (!succeeded(older)) std.debug.print("{s}\n", .{older.stderr});
    try std.testing.expect(succeeded(older));
    try std.testing.expectEqualStrings("{\"tag_name\":\"v1.1.0\",\"name\":\"v1.1.0\",\"body\":\"### Added\\n\\n- A step.\",\"make_latest\":\"false\"}", fake.seen.items[1].body);

    // Detached at any other commit, refused as before, nothing asked of GitHub.
    try w.git("p", &.{ "checkout", "--quiet", "--detach", "v1.1.0~1" });
    const elsewhere = try fake.release(&w, "p", "t", &.{});
    try std.testing.expect(refused(elsewhere));
    try expectContains(elsewhere.stderr, "HEAD is detached: check out the branch to release");
    try std.testing.expectEqual(0, fake.seen.items.len);
}

test "a release on GitHub is proved by every job of its release tier green on the head it is cut from, in any run, refused before anything is made naming each job no green run holds, and refused unlanded where it is not that head cut" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    try w.package("h", "1.0.0", "");
    const bare = try onGitHub(&w, "h");
    const main_ref = try std.Io.Dir.path.join(a, &.{ bare, "refs", "heads", "main" });
    var fake: FakeGitHub = try .init(w.f.io);
    defer fake.server.deinit(w.f.io);
    // The change landed on main, as every change lands before a release: its runs are there.
    for ([_][]const u8{ "README.md", "docs/start.md" }) |path| try w.f.write("h", path, "bay install git+https://github.com/o/h#v1.0.0\n");
    try w.change("h", "### Added\n\n- A step.\n");
    try w.git("h", &.{ "push", "--quiet", "origin", "main" });
    var base = try w.head("h");

    // With no login to read its runs, refused before anything is made.
    const logged_out = try fake.release(&w, "h", "", &.{});
    try std.testing.expect(refused(logged_out));
    try expectContains(logged_out.stderr, "o/h is released on the green runs of the head it is cut from, read on GitHub: log in with gh auth login, or set GITHUB_TOKEN");
    try std.testing.expectEqualStrings(base, try w.head("h"));
    try std.testing.expectEqual(0, fake.seen.items.len);

    // Its ci run green, no release run, its nightly red: the release tier's jobs beyond the ci
    // tier's ran green in no run, refused before anything is made, each named, with the tiers
    // that run them and how to dispatch those on main. The ci tier's source checks are not the
    // release tier's, whose work is another.
    const short = try fake.routed(&w, "h", &.{"release"}, "t", try release_world.baseRuns(a, "o/h", 11, .{ .{ .ended = "success" }, .none, .{ .ended = "failure" } }, main_ref, &.{}));
    try std.testing.expect(refused(short));
    try expectContains(short.stderr, try a.print("v1.1.0 would be cut from origin/main at {s}, and 2 jobs of its release tier ran green in no run there: source checks, test (macos-latest, ReleaseSafe); its nightly run https://github.com/o/h/actions/runs/13 ended failure. A release is proved by every job of its release tier green on the head it is cut from, in any run, so run release or nightly green there (gh workflow run ci.yml --ref main -f tier=release, or -f tier=nightly) and release again; nothing was made", .{base[0..12]}));
    try std.testing.expectEqualStrings(base, try w.head("h"));
    try std.testing.expectEqualStrings("", try w.out("h", &.{ "status", "--porcelain" }));
    // Each tier's proof looked up at the base, by the name its plan gives it.
    try std.testing.expectEqualStrings(try a.print("/repos/o/h/actions/artifacts?name=preflight-ci-{s}&per_page=100", .{base}), fake.seen.items[0].target);
    try std.testing.expectEqualStrings("Bearer t", fake.seen.items[0].authorization);

    // A run still going is not green either.
    const going = try fake.routed(&w, "h", &.{"release"}, "t", try release_world.baseRuns(a, "o/h", 11, .{ .{ .ended = "success" }, .going, .none }, main_ref, &.{}));
    try std.testing.expect(refused(going));
    try expectContains(going.stderr, "its release run https://github.com/o/h/actions/runs/12 has not ended");
    try expectLacks(going.stderr, "gh workflow run");
    try std.testing.expectEqualStrings(base, try w.head("h"));

    // A nightly that runs not every release-only job: its ci and nightly runs green, the job
    // neither runs is named, and only the release tier runs it.
    try w.f.write("h", "ci/plan.json", try std.mem.replaceOwned(u8, a, release_world.hosted_plan, release_world.nightly_safe_job, ""));
    try w.git("h", &.{ "commit", "--quiet", "-am", "The nightly runs no ReleaseSafe test" });
    try w.git("h", &.{ "push", "--quiet", "origin", "main" });
    const thin = try fake.routed(&w, "h", &.{"release"}, "t", try release_world.baseRuns(a, "o/h", 11, .{ .{ .ended = "success" }, .none, .{ .ended = "success" } }, main_ref, &.{}));
    try std.testing.expect(refused(thin));
    try expectContains(thin.stderr, try a.print("at {s}, and a job of its release tier ran green in no run there: test (macos-latest, ReleaseSafe). A release is proved by every job of its release tier green on the head it is cut from, in any run, so run release green there (gh workflow run ci.yml --ref main -f tier=release) and release", .{(try w.head("h"))[0..12]}));

    // A plan of a version bay does not read: said, and no run asked for.
    try w.f.write("h", "ci/plan.json", try std.mem.replaceOwned(u8, a, release_world.hosted_plan, "\"schema_version\": 1", "\"schema_version\": 2"));
    try w.git("h", &.{ "commit", "--quiet", "-am", "Another version of the plan" });
    try w.git("h", &.{ "push", "--quiet", "origin", "main" });
    const unread = try fake.routed(&w, "h", &.{"release"}, "t", &.{});
    try std.testing.expect(refused(unread));
    try expectContains(unread.stderr, "ci/plan.json is not as bay reads it: its schema_version is 2, and this bay reads 1; generate it again (bay generate)");
    try std.testing.expectEqual(0, fake.seen.items.len);

    // The plan is the base's, never the tree's: a landed head without one proves nothing, whatever
    // a commit not landed says.
    try w.git("h", &.{ "rm", "--quiet", "ci/plan.json" });
    try w.git("h", &.{ "commit", "--quiet", "-m", "No plan" });
    try w.git("h", &.{ "push", "--quiet", "origin", "main" });
    const planless = try w.head("h");
    try w.f.tmp.dir.createDirPath(w.f.io, "h/ci");
    try w.f.write("h", "ci/plan.json", release_world.hosted_plan);
    try w.git("h", &.{ "add", "." });
    try w.git("h", &.{ "commit", "--quiet", "-m", "The nightly runs the ReleaseSafe test" });
    const unplanned = try fake.routed(&w, "h", &.{"release"}, "t", &.{});
    try std.testing.expect(refused(unplanned));
    try expectContains(unplanned.stderr, try a.print("origin/main at {s} holds no ci/plan.json, which names the jobs that prove a release and the runs that ran them: write it (bay generate), land it, and release once its runs there are green; nothing was made", .{planless[0..12]}));
    try std.testing.expectEqual(0, fake.seen.items.len);
    try w.git("h", &.{ "push", "--quiet", "origin", "main" });
    base = try w.head("h");

    // Green: its ci and nightly runs hold every job of its release tier between them, so no
    // release run is needed. The version commit made, that head cut, built here, landed with its
    // annotated tag naming those runs, and its GitHub Release naming them too. No run is
    // dispatched.
    const page = "https://github.com/o/h/releases/tag/v1.1.0";
    const green = try fake.routed(&w, "h", &.{"release"}, "t", try release_world.baseRuns(a, "o/h", 11, .{ .{ .ended = "success" }, .none, .{ .ended = "success" } }, main_ref, try release_world.published(a, "o/h", page)));
    try std.testing.expect(succeeded(green));
    const commit = try w.head("h");
    try std.testing.expectEqualStrings(base, try w.out("h", &.{ "rev-parse", "HEAD~1" }));
    try std.testing.expectEqualStrings("Release v1.1.0", try w.out("h", &.{ "log", "-1", "--format=%s" }));
    // Its pages' install lines name it, and are part of the cut.
    for ([_][]const u8{ "v1.1.0:README.md", "v1.1.0:docs/start.md" }) |path| try std.testing.expectEqualStrings("bay install git+https://github.com/o/h#v1.1.0", try w.out("h", &.{ "show", path }));
    try std.testing.expectEqualStrings(commit, try w.remoteAt("h", "refs/heads/main"));
    try std.testing.expectEqualStrings(commit, try w.remoteAt("h", "refs/tags/v1.1.0"));
    try std.testing.expectEqualStrings("v1.1.0\n\nProved-by: https://github.com/o/h/actions/runs/11\nProved-by: https://github.com/o/h/actions/runs/13", try w.out("h", &.{ "for-each-ref", "--format=%(contents)", "refs/tags/v1.1.0" }));
    for (fake.seen.items) |seen| try std.testing.expect(!std.mem.endsWith(u8, seen.target, "/dispatches"));
    const notes = fake.seen.items[fake.seen.items.len - 1].body;
    try expectContains(notes, "Proved by the runs on GitHub of the head it is cut from: https://github.com/o/h/actions/runs/11, https://github.com/o/h/actions/runs/13");
    try expectContains(green.stderr, try a.print("v1.1.0: its nightly run at {s} is green, https://github.com/o/h/actions/runs/13", .{base[0..12]}));
    // Built here as any landing is; never gated, the runs on GitHub its proof.
    try std.testing.expectEqual(0, try w.gated(commit));

    // A change not landed, released with it: the runs at main ran none of it, so refused, the
    // branch put back where it was, nothing landed.
    try w.change("h", "### Fixed\n\n- A bug.\n");
    const unlanded = try w.head("h");
    const not_cut = try fake.routed(&w, "h", &.{"release"}, "t", try release_world.baseRuns(a, "o/h", 21, .{ .{ .ended = "success" }, .{ .ended = "success" }, .{ .ended = "success" } }, main_ref, &.{}));
    try std.testing.expect(refused(not_cut));
    try expectContains(not_cut.stderr, "is not origin/main's head cut: lib.zig changes more than nothing. Its runs there ran none of it: land it on origin/main first, its runs green there, then release; nothing was landed or tagged");
    try std.testing.expectEqualStrings(unlanded, try w.head("h"));
    try std.testing.expectEqualStrings(commit, try w.remoteAt("h", "refs/heads/main"));
    try std.testing.expectEqualStrings("", try w.remoteAt("h", "refs/tags/v1.1.1"));
    try std.testing.expectEqualStrings("", try w.out("h", &.{ "status", "--porcelain" }));
}

test "a fake GitHub's route answers its own path, its queries and an open name at its end, never a path below it nor a longer name" {
    // The release tests' routes stand for GitHub's: one answering a path below its own handed a
    // run to a read of the run's artifacts, which read it as none, so a test that lacked the
    // artifacts' route passed.
    const reaches = FakeGitHub.reaches;
    try std.testing.expect(reaches("/repos/o/h/actions/runs/11", "/repos/o/h/actions/runs/11"));
    try std.testing.expect(reaches("/repos/o/h/actions/runs/11", "/repos/o/h/actions/runs/11?per_page=100"));
    try std.testing.expect(!reaches("/repos/o/h/actions/runs/11", "/repos/o/h/actions/runs/11/artifacts?per_page=100"));
    try std.testing.expect(!reaches("/repos/o/h/actions/runs/1", "/repos/o/h/actions/runs/11"));
    try std.testing.expect(!reaches("/repos/o/h/releases", "/repos/o/h/releases/7/assets"));
    try std.testing.expect(reaches("/repos/o/h/releases/tags/", "/repos/o/h/releases/tags/v1.1.0"));
    try std.testing.expect(!reaches("/repos/o/h/releases/tags/", "/repos/o/h/releases/tags/v1.1.0/assets"));
    try std.testing.expect(reaches("/repos/o/h/actions/artifacts?name=preflight-ci-", "/repos/o/h/actions/artifacts?name=preflight-ci-0a1b&per_page=100"));
    try std.testing.expect(reaches("/repos/o/h/actions/runs?", "/repos/o/h/actions/runs?branch=main"));
}

test "a release on GitHub carries each release-<file> its proving runs offer, as <file>, fetched from where GitHub sends it without the token; an expired one or another artifact is not offered" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    try w.package("h", "1.0.0", "");
    const bare = try onGitHub(&w, "h");
    const main_ref = try std.Io.Dir.path.join(a, &.{ bare, "refs", "heads", "main" });
    var fake: FakeGitHub = try .init(w.f.io);
    defer fake.server.deinit(w.f.io);
    try w.change("h", "### Added\n\n- A step.\n");
    try w.git("h", &.{ "push", "--quiet", "origin", "main" });

    // Its ci run (11) and nightly run (13) prove it. The nightly offers two files, one more it
    // let expire, and keeps its proof beside them; the ci run offers none. GitHub sends each
    // download to storage, which takes no token.
    const api = try fake.url(a);
    const linux = "linux's toolchain\x00\x01\xff";
    const macos = "macos's toolchain";
    const page = "https://github.com/o/h/releases/tag/v1.1.0";
    const offers: []const release_world.Kept = &.{
        .{ .id = 501, .name = "release-toolchain-linux.tar.gz" },
        .{ .id = 502, .name = "release-toolchain-macos.tar.gz" },
        .{ .id = 503, .name = "release-gone", .expired = true },
        .{ .id = 504, .name = "preflight-nightly-x" },
    };
    const offered: []const FakeGitHub.Route = &.{
        .{ .target = "/repos/o/h/actions/artifacts/501/zip", .replies = &.{.{ .status = .found, .body = "", .location = try a.print("{s}/storage/501", .{try fake.storage(a)}) }} },
        .{ .target = "/repos/o/h/actions/artifacts/502/zip", .replies = &.{.{ .status = .found, .body = "", .location = try a.print("{s}/storage/502", .{try fake.storage(a)}) }} },
        .{ .target = "/storage/501", .replies = &.{.{ .status = .ok, .body = try release_world.zipOfOne(a, "toolchain-linux.tar.gz", linux) }} },
        .{ .target = "/storage/502", .replies = &.{.{ .status = .ok, .body = try release_world.zipOfOne(a, "toolchain-macos.tar.gz", macos) }} },
        .{ .target = "/repos/o/h/releases/tags/", .replies = &.{.{ .status = .not_found, .body = "{\"message\":\"Not Found\"}" }} },
        .{ .target = "/repos/o/h/releases", .replies = &.{.{ .status = .created, .body = try a.print("{{\"id\":7,\"upload_url\":\"{s}/upload{{?name,label}}\",\"html_url\":\"{s}\"}}", .{ api, page }) }} },
        .{ .target = "/upload", .replies = &.{.{ .status = .created, .body = "{}" }} },
    };
    const released = try fake.routed(&w, "h", &.{"release"}, "t", try std.mem.concat(a, FakeGitHub.Route, &.{ offered, try release_world.baseRunsKeeping(a, "o/h", 11, .{ .{ .ended = "success" }, .none, .{ .ended = "success" } }, .{ &.{}, &.{}, offers }, main_ref, &.{}) }));
    try std.testing.expect(succeeded(released));
    try expectContains(released.stderr, try a.print("v1.1.0 on GitHub: {s}, with 2 files", .{page}));
    var uploads: usize = 0;
    var fetched: usize = 0;
    for (fake.seen.items) |seen| {
        if (std.mem.startsWith(u8, seen.target, "/upload")) {
            uploads += 1;
            if (std.mem.eql(u8, seen.target, "/upload?name=toolchain-linux.tar.gz")) {
                try std.testing.expectEqualStrings(linux, seen.body);
            } else {
                try std.testing.expectEqualStrings("/upload?name=toolchain-macos.tar.gz", seen.target);
                try std.testing.expectEqualStrings(macos, seen.body);
            }
        }
        // The token goes to the API alone, never to the storage GitHub sends a download to.
        if (std.mem.startsWith(u8, seen.target, "/storage/")) try std.testing.expectEqualStrings("", seen.authorization);
        if (std.mem.endsWith(u8, seen.target, "/zip")) try std.testing.expectEqualStrings("Bearer t", seen.authorization);
        // Only the offered files are fetched: never the expired one (503) nor another artifact
        // (504). A route is named whole: a query by an artifact's name holds a commit, whose hex
        // may hold "503" as well.
        if (std.mem.startsWith(u8, seen.target, "/repos/o/h/actions/artifacts/")) {
            fetched += 1;
            try std.testing.expect(std.mem.eql(u8, seen.target, "/repos/o/h/actions/artifacts/501/zip") or std.mem.eql(u8, seen.target, "/repos/o/h/actions/artifacts/502/zip"));
        }
    }
    try std.testing.expectEqual(2, uploads);
    try std.testing.expectEqual(2, fetched);

    // Finished again at its tag, with the file a run of another repository's code made: refused by
    // its name, neither fetched nor attached.
    try w.git("h", &.{ "checkout", "--quiet", "--detach", "v1.1.0" });
    const elsewhere = try fake.routed(&w, "h", &.{"release"}, "t", try std.mem.concat(a, FakeGitHub.Route, &.{ try release_world.runArtifacts(a, "o/h", 11, &.{}), try release_world.runArtifacts(a, "o/h", 13, &.{.{ .id = 501, .name = "release-toolchain-linux.tar.gz", .elsewhere = true }}) }));
    try std.testing.expect(refused(elsewhere));
    try expectContains(elsewhere.stderr, "release-toolchain-linux.tar.gz of run https://github.com/o/h/actions/runs/13 was not made by o/h's own code, so it is no file of its release");
    for (fake.seen.items) |seen| try std.testing.expect(std.mem.startsWith(u8, seen.target, "/repos/o/h/actions/runs/"));
}

test "a release leaves off the site.json that names the version before, naming both, and carries the one that names its own" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { names: []const u8, carried: bool }{ .{ .names = "1.0.0", .carried = false }, .{ .names = "1.1.0", .carried = true } }) |case| {
        var w: World = try .init(a);
        defer w.deinit();
        try w.package("h", "1.0.0", "");
        const bare = try onGitHub(&w, "h");
        const main_ref = try std.Io.Dir.path.join(a, &.{ bare, "refs", "heads", "main" });
        var fake: FakeGitHub = try .init(w.f.io);
        defer fake.server.deinit(w.f.io);
        try w.change("h", "### Added\n\n- A step.\n");
        try w.git("h", &.{ "push", "--quiet", "origin", "main" });
        // Said before anything is made: a version cut here is none the head its runs ran on names.
        const planned = try w.releaseIn("h", &.{"--dry-run"});
        try std.testing.expect(succeeded(planned));
        try expectContains(planned.stdout, "a site.json among them is left off: it is of 1.0.0, the version the head they run on names, not 1.1.0");
        // Its ci run (11) offers its docs' archive and its site.json.
        const api = try fake.url(a);
        const storage = try fake.storage(a);
        const page = "https://github.com/o/h/releases/tag/v1.1.0";
        const site = try a.print("{{\"schema_version\":1,\"name\":\"h\",\"version\":\"{s}\"}}\n", .{case.names});
        const offered: []const FakeGitHub.Route = &.{
            .{ .target = "/repos/o/h/actions/artifacts/501/zip", .replies = &.{.{ .status = .found, .body = "", .location = try a.print("{s}/storage/501", .{storage}) }} },
            .{ .target = "/repos/o/h/actions/artifacts/502/zip", .replies = &.{.{ .status = .found, .body = "", .location = try a.print("{s}/storage/502", .{storage}) }} },
            .{ .target = "/storage/501", .replies = &.{.{ .status = .ok, .body = try release_world.zipOfOne(a, "site.json", site) }} },
            .{ .target = "/storage/502", .replies = &.{.{ .status = .ok, .body = try release_world.zipOfOne(a, "api-docs.tar.gz", "docs") }} },
            .{ .target = "/repos/o/h/releases/tags/", .replies = &.{.{ .status = .not_found, .body = "{\"message\":\"Not Found\"}" }} },
            .{ .target = "/repos/o/h/releases", .replies = &.{.{ .status = .created, .body = try a.print("{{\"id\":7,\"upload_url\":\"{s}/upload{{?name,label}}\",\"html_url\":\"{s}\"}}", .{ api, page }) }} },
            .{ .target = "/upload", .replies = &.{.{ .status = .created, .body = "{}" }} },
        };
        const offers: []const release_world.Kept = &.{ .{ .id = 501, .name = "release-site.json" }, .{ .id = 502, .name = "release-api-docs.tar.gz" } };
        const released = try fake.routed(&w, "h", &.{"release"}, "t", try std.mem.concat(a, FakeGitHub.Route, &.{ offered, try release_world.baseRunsKeeping(a, "o/h", 11, .{ .{ .ended = "success" }, .none, .{ .ended = "success" } }, .{ offers, &.{}, &.{} }, main_ref, &.{}) }));
        // Left off or carried, the release is made and its other file attached.
        try std.testing.expect(succeeded(released));
        try expectContains(released.stderr, try a.print("v1.1.0 on GitHub: {s}, with {s}", .{ page, if (case.carried) "2 files" else "1 file" }));
        // Left off, its last line says so, naming both.
        const said = "v1.1.0 went out without site.json: the one run https://github.com/o/h/actions/runs/11 offers is of 1.0.0, the version the head it ran on names";
        try std.testing.expectEqual(!case.carried, contains(released.stderr, said));
        if (!case.carried) try std.testing.expect(std.mem.findLast(u8, released.stderr, "v1.1.0 went out without").? > std.mem.findLast(u8, released.stderr, "bay: v1.1.0 on GitHub").?);
        var sites: usize = 0;
        var docs: usize = 0;
        for (fake.seen.items) |seen| {
            if (std.mem.eql(u8, seen.target, "/upload?name=api-docs.tar.gz")) docs += 1;
            if (!std.mem.eql(u8, seen.target, "/upload?name=site.json")) continue;
            sites += 1;
            try std.testing.expectEqualStrings(site, seen.body);
        }
        try std.testing.expectEqual(@intFromBool(case.carried), sites);
        try std.testing.expectEqual(1, docs);
    }
}

test "a release on GitHub carries a release-<file> its proving run lists past the first page of its artifacts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    try w.package("h", "1.0.0", "");
    const bare = try onGitHub(&w, "h");
    const main_ref = try std.Io.Dir.path.join(a, &.{ bare, "refs", "heads", "main" });
    var fake: FakeGitHub = try .init(w.f.io);
    defer fake.server.deinit(w.f.io);
    try w.change("h", "### Added\n\n- A step.\n");
    try w.git("h", &.{ "push", "--quiet", "origin", "main" });

    // The nightly (13) keeps 150 artifacts, GitHub's first page a hundred of them; the file it
    // offers is the 131st, on the second page.
    const api = try fake.url(a);
    const linux = "linux's toolchain";
    const page = "https://github.com/o/h/releases/tag/v1.1.0";
    var offers: std.ArrayList(release_world.Kept) = .empty;
    for (0..150) |n| try offers.append(a, if (n == 130)
        .{ .id = 501, .name = "release-toolchain-linux.tar.gz" }
    else
        .{ .id = 1000 + n, .name = try a.print("preflight-part-{d}", .{n}) });
    const offered: []const FakeGitHub.Route = &.{
        .{ .target = "/repos/o/h/actions/artifacts/501/zip", .replies = &.{.{ .status = .found, .body = "", .location = try a.print("{s}/storage/501", .{try fake.storage(a)}) }} },
        .{ .target = "/storage/501", .replies = &.{.{ .status = .ok, .body = try release_world.zipOfOne(a, "toolchain-linux.tar.gz", linux) }} },
        .{ .target = "/repos/o/h/releases/tags/", .replies = &.{.{ .status = .not_found, .body = "{\"message\":\"Not Found\"}" }} },
        .{ .target = "/repos/o/h/releases", .replies = &.{.{ .status = .created, .body = try a.print("{{\"id\":7,\"upload_url\":\"{s}/upload{{?name,label}}\",\"html_url\":\"{s}\"}}", .{ api, page }) }} },
        .{ .target = "/upload", .replies = &.{.{ .status = .created, .body = "{}" }} },
    };
    const released = try fake.routed(&w, "h", &.{"release"}, "t", try std.mem.concat(a, FakeGitHub.Route, &.{ offered, try release_world.baseRunsKeeping(a, "o/h", 11, .{ .{ .ended = "success" }, .none, .{ .ended = "success" } }, .{ &.{}, &.{}, offers.items }, main_ref, &.{}) }));
    try std.testing.expect(succeeded(released));
    try expectContains(released.stderr, try a.print("v1.1.0 on GitHub: {s}, with 1 file", .{page}));
    var uploaded = false;
    var second_page = false;
    for (fake.seen.items) |seen| {
        if (std.mem.eql(u8, seen.target, "/upload?name=toolchain-linux.tar.gz")) {
            try std.testing.expectEqualStrings(linux, seen.body);
            uploaded = true;
        }
        if (std.mem.eql(u8, seen.target, "/repos/o/h/actions/runs/13/artifacts?per_page=100&page=2")) second_page = true;
        // A page whose Link names no next is the last: no third is asked.
        try std.testing.expect(!std.mem.eql(u8, seen.target, "/repos/o/h/actions/runs/13/artifacts?per_page=100&page=3"));
    }
    try std.testing.expect(uploaded);
    try std.testing.expect(second_page);
}

test "bay audit releases names each tag since the first proved release that bay release did not make, and the ones before it once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    // v1.0.0, a plain tag from before the rule; v1.1.0 as bay release makes it, its ci and
    // nightly runs green on its very commit, holding every job of its release tier between them;
    // v1.2.0 pushed by hand; v1.3.0 annotated with its ci run alone, which runs not every release
    // job, and a GitHub Release made by hand; v1.4.0 naming four runs, cut from v1.3.0's commit,
    // which fall short, one a nightly of another repository's code; v1.5.0 as bay release makes
    // it, one of its runs let go by GitHub since, as it let the proofs of v1.1.0's expire.
    try w.package("h", "1.0.0", "");
    try w.f.tmp.dir.createDirPath(w.f.io, "h/ci");
    try w.f.write("h", "ci/plan.json", release_world.hosted_plan);
    try w.git("h", &.{ "add", "." });
    try w.git("h", &.{ "commit", "--quiet", "-m", "Run preflight's tiers" });
    const home = try w.path("ssh-home");
    try w.git(".", &.{ "init", "--quiet", "--bare", "--initial-branch=main", try std.Io.Dir.path.join(a, &.{ home, "o", "h.git" }) });
    try w.f.env.put("SSH_HOME", home);
    try w.git("h", &.{ "remote", "set-url", "origin", "git@github.com:o/h.git" });
    const runs = "https://github.com/o/h/actions/runs/";
    var commits: [5][]const u8 = undefined;
    const proved = [_][]const []const u8{ &.{ "11", "13" }, &.{}, &.{"21"}, &.{ "31", "32", "33", "34" }, &.{ "41", "43" } };
    for ([_][]const u8{ "v1.1.0", "v1.2.0", "v1.3.0", "v1.4.0", "v1.5.0" }, proved, &commits) |tag, ids, *commit| {
        try w.change("h", "### Fixed\n\n- A fix.\n");
        commit.* = try w.head("h");
        if (ids.len == 0) {
            try w.git("h", &.{ "tag", tag });
            continue;
        }
        var message: std.ArrayList(u8) = .empty;
        try message.print(a, "{s}\n\n", .{tag});
        for (ids) |id| try message.print(a, "Proved-by: {s}{s}\n", .{ runs, id });
        try w.git("h", &.{ "tag", "--annotate", tag, "--message", message.items });
    }
    try w.git("h", &.{ "push", "--quiet", "--set-upstream", "origin", "main", "--tags" });
    // Audited from a clone that holds no tag: their messages are fetched, no ref made.
    try w.git(".", &.{ "clone", "--quiet", "--no-tags", "git@github.com:o/h.git", "fresh" });
    var fake: FakeGitHub = try .init(w.f.io);
    defer fake.server.deinit(w.f.io);
    const Run = struct { id: []const u8, tier: []const u8, on: []const u8, conclusion: []const u8, proof: bool = true, expired: bool = false, elsewhere: bool = false };
    const listed = [_]Run{
        .{ .id = "11", .tier = "ci", .on = commits[0], .conclusion = "success", .expired = true },
        .{ .id = "13", .tier = "nightly", .on = commits[0], .conclusion = "success", .expired = true },
        .{ .id = "21", .tier = "ci", .on = commits[2], .conclusion = "success" },
        .{ .id = "31", .tier = "ci", .on = commits[2], .conclusion = "success" },
        .{ .id = "32", .tier = "release", .on = commits[3], .conclusion = "failure" },
        .{ .id = "33", .tier = "nightly", .on = commits[2], .conclusion = "success", .proof = false },
        .{ .id = "34", .tier = "nightly", .on = commits[2], .conclusion = "success", .elsewhere = true },
        .{ .id = "43", .tier = "nightly", .on = commits[4], .conclusion = "success" },
    };
    var routes: std.ArrayList(FakeGitHub.Route) = .empty;
    for (listed) |run| {
        const artifacts = if (run.proof) try a.print("{{\"artifacts\":[{{\"name\":\"preflight-{s}-{s}\",\"expired\":{},\"workflow_run\":{{\"id\":{s},\"head_sha\":\"{s}\"}}}}]}}", .{ run.tier, run.on, run.expired, run.id, run.on }) else "{\"artifacts\":[{\"name\":\"toolchain-linux\"}]}";
        try routes.append(a, .{ .target = try a.print("/repos/o/h/actions/runs/{s}/artifacts", .{run.id}), .replies = try a.dupe(FakeGitHub.Reply, &.{.{ .status = .ok, .body = artifacts }}) });
        try routes.append(a, .{ .target = try a.print("/repos/o/h/actions/runs/{s}", .{run.id}), .replies = try a.dupe(FakeGitHub.Reply, &.{.{ .status = .ok, .body = try a.print("{{\"id\":{s},\"head_sha\":\"{s}\",\"status\":\"completed\",\"conclusion\":\"{s}\",\"repository\":{{\"id\":1}},\"head_repository\":{{\"id\":{s}}}}}", .{ run.id, run.on, run.conclusion, if (run.elsewhere) "2" else "1" }) }}) });
    }
    const notes = [_][2][]const u8{
        .{ "v1.1.0", "{\"body\":\"- A fix.\\n\\nProved by the runs on GitHub of the head it is cut from: https://github.com/o/h/actions/runs/11, https://github.com/o/h/actions/runs/13\"}" },
        .{ "v1.3.0", "{\"body\":\"By hand.\"}" },
        .{ "v1.4.0", "{\"body\":\"https://github.com/o/h/actions/runs/31, https://github.com/o/h/actions/runs/32, https://github.com/o/h/actions/runs/33, https://github.com/o/h/actions/runs/34\"}" },
        .{ "v1.5.0", "{\"body\":\"https://github.com/o/h/actions/runs/41, https://github.com/o/h/actions/runs/43\"}" },
    };
    for (notes) |note| try routes.append(a, .{ .target = try a.print("/repos/o/h/releases/tags/{s}", .{note[0]}), .replies = try a.dupe(FakeGitHub.Reply, &.{.{ .status = .ok, .body = note[1] }}) });
    try routes.append(a, .{ .target = "/repos/o/h/actions/runs/41", .replies = &.{.{ .status = .not_found, .body = "{\"message\":\"Not Found\"}" }} });
    try routes.append(a, .{ .target = "/repos/o/h/releases/tags/v1.2.0", .replies = &.{.{ .status = .not_found, .body = "{\"message\":\"Not Found\"}" }} });
    const audited = try fake.routed(&w, "fresh", &.{ "audit", "releases" }, "t", routes.items);
    try std.testing.expect(refused(audited));
    const said = audited.stdout;
    try expectContains(said, "history: v1.0.0 came before the first release proved on GitHub, v1.1.0\n");
    try std.testing.expect(std.mem.find(u8, said, "v1.1.0:") == null);
    try expectContains(said, "v1.2.0: a lightweight tag, which names no run; no GitHub Release\n");
    const unrun = "source checks, test (macos-latest, ReleaseSafe) in none of them";
    try expectContains(said, try a.print("v1.3.0: its runs ran not every job of the release tier at {s}: {s}; a GitHub Release whose notes name not the runs its tag names, which bay release did not make\n", .{ commits[2][0..12], unrun }));
    try expectContains(said, try a.print("v1.4.0: its run {s}32 ended failure, not green; its run {s}32 ran on {s}, not on {s} as the runs before it; its run {s}33 holds no preflight-<tier>-{s}: no tier's gate passed in it; its run {s}34 is not of o/h's own code, so it proves nothing; its runs ran not every job of the release tier at {s}: {s}\n", .{ runs, runs, commits[3][0..12], commits[2][0..12], runs, commits[2][0..12], runs, commits[2][0..12], unrun }));
    try expectContains(said, "v1.5.0: GitHub no longer holds every run named, so the jobs they ran are not read\n");
    try std.testing.expect(std.mem.find(u8, said, "v1.5.0: its") == null);
    try expectContains(said, "o/h: 3 of 5 releases since are not as bay release makes them\n");
    try std.testing.expectEqualStrings("", try w.out("fresh", &.{ "tag", "--list" }));
    // No route went unanswered: every request was one the audit makes.
    for (fake.seen.items) |seen| try std.testing.expect(std.mem.startsWith(u8, seen.target, "/repos/o/h/"));

    // A repository whose tags all came before the rule passes, with nothing asked of GitHub.
    try w.package("old", "0.1.0", "");
    try w.git(".", &.{ "init", "--quiet", "--bare", "--initial-branch=main", try std.Io.Dir.path.join(a, &.{ home, "o", "old.git" }) });
    try w.git("old", &.{ "remote", "set-url", "origin", "git@github.com:o/old.git" });
    try w.git("old", &.{ "push", "--quiet", "origin", "main", "--tags" });
    const before = try fake.bay(&w, "old", &.{ "audit", "releases" }, "t", &.{});
    try std.testing.expect(succeeded(before));
    try expectContains(before.stdout, "o/old: no release proved on GitHub yet, so its 1 release tag is history\n");
    try std.testing.expectEqual(0, fake.seen.items.len);
    // A remote off github.com is refused: the audit reads what GitHub holds for its tags.
    try w.package("elsewhere", "0.1.0", "");
    const off = try w.f.bay("elsewhere", &.{ "audit", "releases" });
    try std.testing.expect(refused(off));
    try expectContains(off.stderr, "no repository on github.com");
}

test "bay audit releases in a shallow clone that lacks the head a release is cut from says so, and passes once its history is there" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    try w.package("h", "1.0.0", "");
    _ = try onGitHub(&w, "h");
    try w.change("h", "### Fixed\n\n- A fix.\n");
    // v1.1.0 cut from the head its runs ran on, as bay release cuts it.
    const base = try w.head("h");
    try w.f.write("h", "notes.txt", "released\n");
    try w.git("h", &.{ "add", "." });
    try w.git("h", &.{ "commit", "--quiet", "-m", "Release v1.1.0" });
    const page = "https://github.com/o/h/actions/runs/";
    try w.git("h", &.{ "tag", "--annotate", "v1.1.0", "--message", "v1.1.0\n\nProved-by: " ++ page ++ "11\nProved-by: " ++ page ++ "13\n" });
    try w.git("h", &.{ "push", "--quiet", "origin", "main", "--tags" });
    try w.git(".", &.{ "clone", "--quiet", "--depth", "1", "git@github.com:o/h.git", "shallow" });
    var routes: std.ArrayList(FakeGitHub.Route) = .empty;
    for ([_][2][]const u8{ .{ "11", "ci" }, .{ "13", "nightly" } }) |run| {
        try routes.append(a, .{ .target = try a.print("/repos/o/h/actions/runs/{s}/artifacts", .{run[0]}), .replies = try a.dupe(FakeGitHub.Reply, &.{.{ .status = .ok, .body = try a.print("{{\"artifacts\":[{{\"name\":\"preflight-{s}-{s}\",\"workflow_run\":{{\"id\":{s},\"repository_id\":1,\"head_repository_id\":1}}}}]}}", .{ run[1], base, run[0] }) }}) });
        try routes.append(a, .{ .target = try a.print("/repos/o/h/actions/runs/{s}", .{run[0]}), .replies = try a.dupe(FakeGitHub.Reply, &.{.{ .status = .ok, .body = try a.print("{{\"id\":{s},\"head_sha\":\"{s}\",\"status\":\"completed\",\"conclusion\":\"success\",\"repository\":{{\"id\":1}},\"head_repository\":{{\"id\":1}}}}", .{ run[0], base }) }}) });
    }
    try routes.append(a, .{ .target = "/repos/o/h/releases/tags/v1.1.0", .replies = &.{.{ .status = .ok, .body = "{\"body\":\"" ++ page ++ "11, " ++ page ++ "13\"}" }} });
    var fake: FakeGitHub = try .init(w.f.io);
    defer fake.server.deinit(w.f.io);
    const short = try fake.routed(&w, "shallow", &.{ "audit", "releases" }, "t", routes.items);
    try std.testing.expect(refused(short));
    try expectContains(short.stderr, try a.print("v1.1.0: its runs ran on {s}, which this clone, a shallow one, does not hold", .{base[0..12]}));
    try expectLacks(short.stdout, "holds no ci/plan.json");
    try w.git("shallow", &.{ "fetch", "--quiet", "--unshallow" });
    try std.testing.expect(succeeded(try fake.routed(&w, "shallow", &.{ "audit", "releases" }, "t", routes.items)));
}

test "bay audit releases names once the tags cut from a head that holds no ci/plan.json, whose jobs it does not read, and holds them to the rest" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    try w.package("h", "1.0.0", "");
    const home = try w.path("ssh-home");
    try w.git(".", &.{ "init", "--quiet", "--bare", "--initial-branch=main", try std.Io.Dir.path.join(a, &.{ home, "o", "h.git" }) });
    try w.f.env.put("SSH_HOME", home);
    try w.git("h", &.{ "remote", "set-url", "origin", "git@github.com:o/h.git" });
    // v1.1.0 and v1.2.0, each cut from a head with no plan, v1.2.0 naming a red run and one of
    // another repository's code; then the plan, and v1.3.0, its ci and nightly runs green.
    const page = "https://github.com/o/h/actions/runs/";
    var commits: [3][]const u8 = undefined;
    const proved = [_][]const []const u8{ &.{"11"}, &.{ "21", "22" }, &.{ "31", "33" } };
    for ([_][]const u8{ "v1.1.0", "v1.2.0", "v1.3.0" }, proved, &commits, 0..) |tag, ids, *commit, n| {
        try w.change("h", "### Fixed\n\n- A fix.\n");
        if (n == 2) {
            try w.f.tmp.dir.createDirPath(w.f.io, "h/ci");
            try w.f.write("h", "ci/plan.json", release_world.hosted_plan);
            try w.git("h", &.{ "add", "." });
            try w.git("h", &.{ "commit", "--quiet", "-m", "Plan the runs on GitHub" });
        }
        commit.* = try w.head("h");
        var message: std.ArrayList(u8) = .empty;
        try message.print(a, "{s}\n\n", .{tag});
        for (ids) |id| try message.print(a, "Proved-by: {s}{s}\n", .{ page, id });
        try w.git("h", &.{ "tag", "--annotate", tag, "--message", message.items });
    }
    try w.git("h", &.{ "push", "--quiet", "--set-upstream", "origin", "main", "--tags" });
    var fake: FakeGitHub = try .init(w.f.io);
    defer fake.server.deinit(w.f.io);
    var routes: std.ArrayList(FakeGitHub.Route) = .empty;
    for ([_]struct { id: []const u8, on: []const u8, conclusion: []const u8, elsewhere: bool = false }{
        .{ .id = "11", .on = commits[0], .conclusion = "success" },
        .{ .id = "21", .on = commits[1], .conclusion = "failure" },
        .{ .id = "22", .on = commits[1], .conclusion = "success", .elsewhere = true },
        .{ .id = "31", .on = commits[2], .conclusion = "success" },
        .{ .id = "33", .on = commits[2], .conclusion = "success" },
    }) |run| try routes.append(a, .{ .target = try a.print("/repos/o/h/actions/runs/{s}", .{run.id}), .replies = try a.dupe(FakeGitHub.Reply, &.{.{ .status = .ok, .body = try a.print("{{\"id\":{s},\"head_sha\":\"{s}\",\"status\":\"completed\",\"conclusion\":\"{s}\",\"repository\":{{\"id\":1}},\"head_repository\":{{\"id\":{s}}}}}", .{ run.id, run.on, run.conclusion, if (run.elsewhere) "2" else "1" }) }}) });
    for ([_][2][]const u8{ .{ "31", "ci" }, .{ "33", "nightly" } }) |made| try routes.append(a, .{ .target = try a.print("/repos/o/h/actions/runs/{s}/artifacts", .{made[0]}), .replies = try a.dupe(FakeGitHub.Reply, &.{.{ .status = .ok, .body = try a.print("{{\"artifacts\":[{{\"name\":\"preflight-{s}-{s}\",\"workflow_run\":{{\"id\":{s},\"repository_id\":1,\"head_repository_id\":1}}}}]}}", .{ made[1], commits[2], made[0] }) }}) });
    for ([_][2][]const u8{ .{ "v1.1.0", page ++ "11" }, .{ "v1.2.0", page ++ "21, " ++ page ++ "22" }, .{ "v1.3.0", page ++ "31, " ++ page ++ "33" } }) |note|
        try routes.append(a, .{ .target = try a.print("/repos/o/h/releases/tags/{s}", .{note[0]}), .replies = try a.dupe(FakeGitHub.Reply, &.{.{ .status = .ok, .body = try a.print("{{\"body\":\"{s}\"}}", .{note[1]}) }}) });
    const audited = try fake.routed(&w, "h", &.{ "audit", "releases" }, "t", routes.items);
    try std.testing.expect(refused(audited));
    // The red run and the other's fall short as any do; the jobs of neither are read, and no artifact is asked for.
    try std.testing.expectEqualStrings("history: v1.0.0 came before the first release proved on GitHub, v1.1.0\n" ++
        "v1.2.0: its run " ++ page ++ "21 ended failure, not green; its run " ++ page ++ "22 is not of o/h's own code, so it proves nothing\n" ++
        "v1.1.0 and v1.2.0: cut from a head that holds no ci/plan.json, so the jobs its runs ran are not read\n" ++
        "o/h: 1 of 3 releases since are not as bay release makes them\n", audited.stdout);
    for (fake.seen.items) |seen| {
        try expectLacks(seen.target, "/runs/11/artifacts");
        try expectLacks(seen.target, "/runs/21/artifacts");
        try expectLacks(seen.target, "/runs/22/artifacts");
    }
}

test "bay pin moves a package onto a dependency's release: pushed with no tag alone, released with the entries before it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("dep", "0.1.0", "");
    try w.package("lib", "0.1.0", "");
    try std.testing.expect(succeeded(try w.f.bay("lib", &.{ "add", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl("dep")}) })));
    try w.git("lib", &.{ "add", "." });
    try w.git("lib", &.{ "commit", "--quiet", "-m", "Pin" });
    try w.git("lib", &.{ "push", "--quiet", "origin", "main" });
    for ([_][]const u8{ "0.1.1", "0.1.2" }) |_| {
        try w.change("dep", "### Fixed\n\n- A fix.\n");
        try std.testing.expect(succeeded(try w.releaseIn("dep", &.{})));
    }
    const start = try w.head("lib");
    // Refused before anything is written: a name it does not pin, no version, a version with no tag.
    for ([_]struct { []const []const u8, []const u8 }{
        .{ &.{ "pin", "nope", "0.1.1" }, "nope is not a dependency of lib" },
        .{ &.{ "pin", "dep", "one" }, "one is no version" },
        .{ &.{ "pin", "dep", "0.9.0" }, "bay add failed in " },
    }) |case| {
        const args, const said = case;
        const off = try w.f.bay("lib", args);
        try std.testing.expect(refused(off));
        try expectContains(off.stderr, said);
        try std.testing.expectEqualStrings(start, try w.head("lib"));
        try std.testing.expectEqualStrings("", try w.out("lib", &.{ "status", "--porcelain" }));
    }
    // A re-pin alone: named, committed, gated, pushed with no tag.
    const dry = try w.f.bay("lib", &.{ "pin", "--dry-run", "dep", "v0.1.1" });
    try std.testing.expect(succeeded(dry));
    try expectContains(dry.stdout, "pin dep at v0.1.1 and tidy; name the re-pin under ### Changed and commit it; then gate it and push it with no tag");
    try std.testing.expectEqualStrings(start, try w.head("lib"));
    const alone = try w.f.bay("lib", &.{ "pin", "dep", "0.1.1" });
    try std.testing.expect(succeeded(alone));
    const pinned = try w.head("lib");
    try std.testing.expectEqualStrings("Pin dep 0.1.1", try w.out("lib", &.{ "log", "-1", "--format=%s" }));
    try expectContains(try w.read("lib", "build.zig.zon"), "?ref=v0.1.1#");
    try expectContains(try w.read("lib", "CHANGELOG.md"), "## [Unreleased]\n\n### Changed\n\n- Pins dep 0.1.1.\n");
    try std.testing.expectEqual(1, try w.gated(pinned));
    try std.testing.expectEqualStrings(pinned, try w.remoteAt("lib", "refs/heads/main"));
    try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/tags/v0.1.1"));
    // Pinned there already: nothing moves.
    const again = try w.f.bay("lib", &.{ "pin", "dep", "0.1.1" });
    try std.testing.expect(succeeded(again));
    try expectContains(again.stderr, "dep is pinned at v0.1.1 already: nothing moved");
    try std.testing.expectEqualStrings(pinned, try w.head("lib"));
    // With entries of its own waiting, the re-pin is released with them.
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    const released = try w.f.bay("lib", &.{ "pin", "dep", "0.1.2" });
    try std.testing.expect(succeeded(released));
    const commit = try w.head("lib");
    try std.testing.expectEqualStrings("Release v0.1.1", try w.out("lib", &.{ "log", "-1", "--format=%s" }));
    try std.testing.expectEqualStrings("Pin dep 0.1.2", try w.out("lib", &.{ "log", "-1", "--format=%s", "HEAD^" }));
    try std.testing.expectEqualStrings(commit, try w.remoteAt("lib", "refs/tags/v0.1.1"));
    const log = try w.read("lib", "CHANGELOG.md");
    try expectContains(log, "- Pins dep 0.1.2.\n");
    try expectContains(log, "### Fixed\n\n- A fix.\n");
}

test "bay pin pushes a re-pin of a package GitHub's runs prove with no tag, its entries released once that head's runs are green" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("dep", "0.1.0", "");
    try w.package("h", "1.0.0", "");
    _ = try release_world.onGitHub(&w, "h");
    try std.testing.expect(succeeded(try w.f.bay("h", &.{ "add", try w.f.a.print("{s}#v0.1.0", .{try w.pinUrl("dep")}) })));
    try w.git("h", &.{ "add", "." });
    try w.git("h", &.{ "commit", "--quiet", "-m", "Pin" });
    try w.git("h", &.{ "push", "--quiet", "origin", "main" });
    try w.change("dep", "### Fixed\n\n- A fix.\n");
    try std.testing.expect(succeeded(try w.releaseIn("dep", &.{})));
    try w.change("h", "### Fixed\n\n- A fix.\n");
    const dry = try w.f.bay("h", &.{ "pin", "--dry-run", "dep", "0.1.1" });
    try std.testing.expect(succeeded(dry));
    try expectContains(dry.stdout, "then check it and push it with no tag, its release to follow once its runs on GitHub are green");
    const pinned = try w.f.bay("h", &.{ "pin", "dep", "0.1.1" });
    try std.testing.expect(succeeded(pinned));
    try expectContains(pinned.stderr, "the entries of [Unreleased] are released by bay release, once origin/main's runs on GitHub are green");
    // Its commit is on the remote, gated by no one here, and nothing is cut or tagged.
    const head = try w.head("h");
    try std.testing.expectEqualStrings("Pin dep 0.1.1", try w.out("h", &.{ "log", "-1", "--format=%s" }));
    try std.testing.expectEqualStrings(head, try w.remoteAt("h", "refs/heads/main"));
    try std.testing.expectEqual(0, try w.gated(head));
    try std.testing.expectEqualStrings("", try w.remoteAt("h", "refs/tags/v1.0.1"));
    try expectContains(try w.read("h", "CHANGELOG.md"), "- Pins dep 0.1.1.\n");
}

test "a dry run makes the release commit in a copy at its version and builds it, refusing one that does not build there" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var w: World = try .init(arena.allocator());
    defer w.deinit();
    try w.package("lib", "0.1.0", "");
    // A build that refuses a manifest whose version differs from a file of its own: the
    // release sets the manifest's alone, so its commit does not configure.
    try w.f.write("lib", "version.zig", "pub const version = \"0.1.0\";\n");
    try w.f.write("lib", "build.zig", gate_build ++
        \\comptime {
        \\    const zon = @import("build.zig.zon").version;
        \\    const own = @import("version.zig").version;
        \\    if (!std.mem.eql(u8, zon, own)) @compileError("version.zig names " ++ own ++ "; build.zig.zon names " ++ zon);
        \\}
        \\
    );
    try w.git("lib", &.{ "add", "." });
    try w.git("lib", &.{ "commit", "--quiet", "-m", "A version of its own" });
    try w.git("lib", &.{ "push", "--quiet", "origin", "main" });
    try w.change("lib", "### Fixed\n\n- A fix.\n");
    const start = try w.head("lib");
    const candidate = try std.Io.Dir.path.join(w.f.a, &.{ "lib", ".zig-cache", "bay", "release-candidate" });

    // Alone, and as a train's car: refused in the plan, before any commit, with Zig's words.
    const alone = try w.releaseIn("lib", &.{"--dry-run"});
    try std.testing.expect(refused(alone));
    try expectContains(alone.stderr, "version.zig names 0.1.0; build.zig.zon names 0.1.1");
    try expectContains(alone.stderr, "the version commit, at 0.1.1, does not build here, so it would not land");
    try w.f.write(".", "bay.work", ".{ .members = .{ \"lib\" } }\n");
    const plan = try w.f.bay(".", &.{ "--workspace", "release", "--dry-run" });
    try std.testing.expect(refused(plan));
    try expectContains(plan.stderr, "version.zig names 0.1.0; build.zig.zon names 0.1.1");
    try expectContains(plan.stderr, "lib: its release commit, at 0.1.1, does not build here, so the train would stop at it");
    try std.testing.expectEqualStrings(start, try w.head("lib"));
    try std.testing.expectEqualStrings("", try w.out("lib", &.{ "status", "--porcelain" }));
    try std.testing.expectEqualStrings("", try w.remoteAt("lib", "refs/tags/v0.1.1"));

    // A build that reads the manifest's version alone configures at any: the plan passes, and
    // the copy goes. Its `generate` asks git where it stands, as preflight's does, and is
    // refused anywhere but at its repository's top: each copy is a repository of its own.
    // It holds its pages' install lines to the manifest's version, as a lint does.
    const page_check =
        \\comptime {
        \\    const version = @import("build.zig.zon").version;
        \\    for (.{ "README.md", "docs/start.md" }) |page| if (std.mem.find(u8, @embedFile(page), "#v" ++ version) == null) @compileError(page ++ " installs a release other than " ++ version);
        \\}
        \\
    ;
    const generate_line = "    b.step(\"generate\", \"Make what follows from the pins\").dependOn(&generated.step);\n";
    try w.f.write("lib", "build.zig", try std.mem.replaceOwned(u8, w.f.a, gate_build ++ page_check, generate_line,
        \\    const where = b.addSystemCommand(&.{ "git", "rev-parse", "--show-prefix" });
        \\    where.setCwd(b.path("."));
        \\    where.has_side_effects = true;
        \\    where.expectStdOutEqual("\n");
        \\    generated.step.dependOn(&where.step);
        \\
    ++ generate_line));
    for ([_][]const u8{ "README.md", "docs/start.md" }) |path| try w.f.write("lib", path, try w.f.a.print("bay install {s}#v0.1.0\n", .{try w.installUrl("lib")}));
    try w.git("lib", &.{ "rm", "--quiet", "version.zig" });
    try w.git("lib", &.{ "add", "." });
    try w.git("lib", &.{ "commit", "--quiet", "-m", "The manifest's version alone" });
    const clean = try w.f.bay(".", &.{ "--workspace", "release", "--dry-run" });
    if (!succeeded(clean)) std.debug.print("{s}\n{s}\n", .{ clean.stdout, clean.stderr });
    try std.testing.expect(succeeded(clean));
    try expectContains(clean.stderr, "its release commit, at 0.1.1, builds (made in a copy: bay fetch, bay check)");
    try std.testing.expectError(error.FileNotFound, w.f.tmp.dir.access(w.f.io, candidate, .{}));
    try std.testing.expectEqualStrings("", try w.out("lib", &.{ "status", "--porcelain" }));
}

test "a dry run's tidy resolves the package itself in its copy, with tidy's pins: a member pinned at an older release builds once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: World = try .init(a);
    defer w.deinit();
    // lib pins core 0.1.0, core is a member at its release 0.1.1, and lib develops with tool,
    // which depends on lib: tool's lib is the package itself, and its core the member's tree.
    const loads = struct {
        fn one(comptime name: []const u8) []const u8 {
            return "pub fn build(b: *std.Build) void {\n    _ = b.dependency(\"" ++ name ++ "\", .{});\n";
        }
    };
    // No build has a `generate` step: the dry run
    // configures both builds, the development build among them.
    const no_generate = try std.mem.replaceOwned(u8, a, gate_build, "    b.step(\"generate\", \"Make what follows from the pins\").dependOn(&generated.step);\n", "");
    try w.package("core", "0.1.0", "");
    // Its next release, a commit of its own at 0.1.1: another hash than 0.1.0's.
    try w.f.write("core", "build.zig.zon", try std.mem.replaceOwned(u8, a, try w.read("core", "build.zig.zon"), "\"0.1.0\"", "\"0.1.1\""));
    try w.git("core", &.{ "commit", "--quiet", "-am", "0.1.1" });
    try w.git("core", &.{ "push", "--quiet", "origin", "main" });
    try w.git("core", &.{ "tag", "v0.1.1" });
    try w.git("core", &.{ "push", "--quiet", "origin", "v0.1.1" });
    // lib 0.1.0 pins core 0.1.0, and tool 0.1.0 depends on lib 0.1.0.
    for ([_][]const u8{ "lib", "tool" }, [_][]const u8{ "core", "lib" }, [_][]const u8{ loads.one("core"), loads.one("lib") }) |dir, on, header| {
        try w.package(dir, "0.1.0", "");
        try std.testing.expect(succeeded(try w.f.bay(dir, &.{ "add", try a.print("{s}#v0.1.0", .{try w.pinUrl(on)}) })));
        try w.f.write(dir, "build.zig", try std.mem.replaceOwned(u8, a, no_generate, "pub fn build(b: *std.Build) void {\n", header));
        try w.git(dir, &.{ "add", "." });
        try w.git(dir, &.{ "commit", "--quiet", "-m", try a.print("Depend on {s}", .{on}) });
        try w.git(dir, &.{ "push", "--quiet", "origin", "main" });
        try w.git(dir, &.{ "tag", "--force", "v0.1.0" });
        try w.git(dir, &.{ "push", "--quiet", "--force", "origin", "v0.1.0" });
    }
    try std.testing.expect(succeeded(try w.f.bay("lib", &.{ "add", "--dev", try a.print("{s}#v0.1.0", .{try w.pinUrl("tool")}) })));
    try w.f.write("lib", "build.zig", try std.mem.replaceOwned(u8, a, try w.read("lib", "build.zig"), "pub fn dev(b: *std.Build, _: type) void {\n", "pub fn dev(b: *std.Build, _: type) void {\n    _ = b.dependency(\"tool\", .{});\n"));
    try w.git("lib", &.{ "add", "." });
    try w.git("lib", &.{ "commit", "--quiet", "-m", "Develop with tool" });
    try w.git("lib", &.{ "push", "--quiet", "origin", "main" });
    try w.f.write(".", "bay.work", ".{ .members = .{ \"core\", \"lib\" } }\n");
    const head = try w.head("lib");

    const plan = try w.f.bay("lib", &.{ "tidy", "--dry-run" });
    if (!succeeded(plan)) std.debug.print("{s}\n{s}\n", .{ plan.stdout, plan.stderr });
    try std.testing.expect(succeeded(plan));
    try expectContains(plan.stderr, "core would be pinned at its release");
    try std.testing.expect(std.mem.find(u8, plan.stderr, "file exists in modules") == null);
    try std.testing.expectEqualStrings(head, try w.head("lib"));
    try std.testing.expectEqualStrings("", try w.out("lib", &.{ "status", "--porcelain" }));
}
