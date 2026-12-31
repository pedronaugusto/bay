//! bay end to end over pins that move: a repository Zig cannot fetch, fetched with git to
//! the hash Zig gives it and again when Zig's copy is gone; a release line followed by update,
//! a new line and a retracted version named; a re-pin making again what the development build
//! makes; upgrade across lines; several URLs pinned and tidied once. Each test works in a
//! directory of its own, as resolution.zig's do.
const std = @import("std");
const Io = std.Io;
const fixture = @import("fixture.zig");
const options = @import("options");
const Fixture = fixture.Fixture;
const refused = fixture.refused;
const succeeded = fixture.succeeded;
const resolution_world = @import("resolution_world.zig");
const gitRepository = resolution_world.gitRepository;
const releaseLib = resolution_world.releaseLib;
const gitUrl = resolution_world.gitUrl;
const tagRelease = resolution_world.tagRelease;
const pair = resolution_world.pair;
const manifestOf = resolution_world.manifestOf;

test "a repository Zig cannot fetch is fetched with git, to the hash Zig gives its tree" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const repository = try gitRepository(&f);
    const pinned = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 16));
    try std.testing.expect(std.mem.find(u8, pinned, repository.expected) != null);
    try std.testing.expect(std.mem.find(u8, pinned, "?ref=v0.1.0#") != null);
    try std.testing.expect(std.mem.find(u8, (try f.bay("app", &.{ "build", "run" })).stderr, "lib 0.1.0") != null);
}

test "an SSH remote as git names it, scp's host:path or ssh://, is fetched over ssh and pinned as git+ssh" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try tagRelease(&f, "lib", "lib", "0.1.0", "");
    try f.package("plain", "lib", "0.1.0", "", &.{}, "");
    const expected = std.mem.trim(u8, (try f.run(".", &.{ options.zig, "fetch", try std.Io.Dir.path.join(f.a, &.{ f.root, "plain" }) })).stdout, "\r\n");
    // The tests' ssh reaches the repository by its path from the root: `/C:/x` on Windows.
    const path = try std.mem.replaceOwned(u8, f.a, try std.Io.Dir.path.join(f.a, &.{ f.root, "lib" }), "\\", "/");
    const rooted = if (path[0] == '/') path else try f.a.print("/{s}", .{path});
    for ([_][]const u8{ "scp", "ssh" }, [_][]const u8{ try f.a.print("git@example.org:{s}", .{rooted}), try f.a.print("ssh://git@example.org{s}", .{rooted}) }) |app, where| {
        try f.application(app, "", &.{"lib"}, "pub fn main() void {}");
        try std.testing.expect(succeeded(try f.bay(app, &.{ "add", where })));
        const pinned = try f.tmp.dir.readFileAlloc(f.io, try f.a.print("{s}/build.zig.zon", .{app}), f.a, .limited(1 << 16));
        try std.testing.expect(std.mem.find(u8, pinned, try f.a.print("\"git+ssh://git@example.org{s}?ref=v0.1.0#", .{rooted})) != null);
        try std.testing.expect(std.mem.find(u8, pinned, expected) != null);
    }
}

test "a GitHub repository added by its SSH remote as git names it is fetched over SSH and pinned by its public https URL, a git+ssh pin as given" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try tagRelease(&f, "lib", "lib", "0.1.0", "");
    try f.package("plain", "lib", "0.1.0", "", &.{}, "");
    const expected = std.mem.trim(u8, (try f.run(".", &.{ options.zig, "fetch", try std.Io.Dir.path.join(f.a, &.{ f.root, "plain" }) })).stdout, "\r\n");
    const commit = std.mem.trim(u8, (try f.run("lib", &.{ "git", "rev-parse", "HEAD" })).stdout, "\r\n");
    // GitHub as the tests' ssh serves it: o/lib under its home.
    const home = try std.Io.Dir.path.join(f.a, &.{ f.root, "ssh-home" });
    try std.testing.expect(succeeded(try f.run(".", &.{ "git", "clone", "--quiet", "--bare", try std.Io.Dir.path.join(f.a, &.{ f.root, "lib" }), try std.Io.Dir.path.join(f.a, &.{ home, "o", "lib" }) })));
    try f.env.put("SSH_HOME", home);
    // At a commit, in scp's form; at its newest release, by ssh://.
    for ([_][]const u8{ "scp", "ssh" }, [_][]const u8{ try f.a.print("git@github.com:o/lib#{s}", .{commit}), "ssh://git@github.com/o/lib" }, [_][]const u8{ try f.a.print("\"git+https://github.com/o/lib#{s}\"", .{commit}), try f.a.print("\"git+https://github.com/o/lib?ref=v0.1.0#{s}\"", .{commit}) }) |app, where, url| {
        try f.application(app, "", &.{"lib"}, "pub fn main() void {}");
        const added = try f.bay(app, &.{ "add", where });
        if (!succeeded(added)) std.debug.print("{s}\n", .{added.stderr});
        try std.testing.expect(succeeded(added));
        const pinned = try f.tmp.dir.readFileAlloc(f.io, try f.a.print("{s}/build.zig.zon", .{app}), f.a, .limited(1 << 16));
        if (std.mem.find(u8, pinned, url) == null) std.debug.print("expected {s} in:\n{s}\n", .{ url, pinned });
        try std.testing.expect(std.mem.find(u8, pinned, url) != null);
        try std.testing.expect(std.mem.find(u8, pinned, "git+ssh") == null);
        try std.testing.expect(std.mem.find(u8, pinned, expected) != null);
    }
    // A git+ssh pin, the manifest's own form, is recorded as given: a private repository's.
    try f.application("private", "", &.{"lib"}, "pub fn main() void {}");
    try std.testing.expect(succeeded(try f.bay("private", &.{ "add", "git+ssh://git@github.com/o/lib" })));
    const private = try f.tmp.dir.readFileAlloc(f.io, "private/build.zig.zon", f.a, .limited(1 << 16));
    try std.testing.expect(std.mem.find(u8, private, try f.a.print("\"git+ssh://git@github.com/o/lib?ref=v0.1.0#{s}\"", .{commit})) != null);
}

test "a repository's release line is followed by update, a new line and a retracted version are named" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const repository = try gitRepository(&f);
    // A release on the line is taken by update, unless the newest release retracts it;
    // a new line is not taken.
    try releaseLib(&f, &.{ "0.1.1", "0.1.2", "0.1.3", "0.2.0" }, "0.1.2 - 0.1.3: loses writes");
    try std.testing.expect(succeeded(try f.bay("app", &.{"update"})));
    try std.testing.expect(std.mem.find(u8, try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 16)), "?ref=v0.1.1#") != null);
    const outdated = try f.bay("app", &.{"outdated"});
    try std.testing.expect(succeeded(outdated));
    try std.testing.expect(std.mem.find(u8, outdated.stdout, "lib 0.1.1 -> 0.2.0 (tag v0.2.0, a new line)") != null);
    const written = try f.bay("app", &.{ "--json", "outdated" });
    try std.testing.expect(succeeded(written));
    try std.testing.expectEqualStrings(
        \\{"form":1,"command":"outdated","package":"app","packages":[{"name":"lib","version":"0.1.1","newest":"0.2.0","tag":"v0.2.0","new_line":true,"upstream":false}],"unchecked":[],"prebuilts":[]}
        \\
    , written.stdout);
    // A version the newest release retracts is said to be, once a build uses it.
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", try f.a.print("{s}#v0.1.2", .{repository.url}) })));
    try std.testing.expect(std.mem.find(u8, (try f.bay("app", &.{"outdated"})).stdout, "lib 0.1.2 is retracted by its release 0.2.0: loses writes\n") != null);
}

test "a release younger than the policy's release_age is left out of update, outdated and add, and taken where it is named" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.env.put("GIT_COMMITTER_DATE", "1600000000 +0000");
    const repository = try gitRepository(&f);
    try releaseLib(&f, &.{ "0.1.1", "0.1.2" }, null);
    _ = f.env.swapRemove("GIT_COMMITTER_DATE");
    // Of an old commit, and made now: the tag's own date is the release's.
    try std.testing.expect(succeeded(try f.run("lib", &.{ "git", "tag", "--force", "--annotate", "--message", "0.1.2", "v0.1.2" })));
    const text = try manifestOf(&f, "app");
    try f.write("app", "build.zig.zon", try std.mem.replaceOwned(u8, f.a, text, ".paths", ".policy = .{ .release_age = 1 }, .paths"));
    const updated = try f.bay("app", &.{"update"});
    try std.testing.expect(succeeded(updated));
    const waits = "left out until its tag is 1d old, as .policy's .release_age asks: v0.1.2";
    if (std.mem.find(u8, updated.stderr, waits) == null) return std.testing.expectEqualStrings(waits, updated.stderr);
    try std.testing.expect(std.mem.find(u8, try manifestOf(&f, "app"), "?ref=v0.1.1#") != null);
    const outdated = try f.bay("app", &.{"outdated"});
    try std.testing.expect(succeeded(outdated));
    try std.testing.expectEqualStrings("", outdated.stdout);
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", repository.url })));
    try std.testing.expect(std.mem.find(u8, try manifestOf(&f, "app"), "?ref=v0.1.1#") != null);
    // Named by hand it is taken, and then it is where it is: nothing moves it back.
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", try f.a.print("{s}#v0.1.2", .{repository.url}) })));
    try std.testing.expect(succeeded(try f.bay("app", &.{"upgrade"})));
    try std.testing.expect(std.mem.find(u8, try manifestOf(&f, "app"), "?ref=v0.1.2#") != null);
}

test "a package whose repository cannot be read is named as one not checked, and is not taken from its default branch" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const repository = try gitRepository(&f);
    try f.tmp.dir.rename("lib", f.tmp.dir, "moved", f.io);
    const outdated = try f.bay("app", &.{"outdated"});
    try std.testing.expect(succeeded(outdated));
    try std.testing.expect(std.mem.find(u8, outdated.stderr, "not checked: lib (its repository could not be read)") != null);
    try std.testing.expect(std.mem.find(u8, outdated.stderr, "every package checked is at its newest release") != null);
    const added = try f.bay("app", &.{ "add", repository.url });
    try std.testing.expect(refused(added));
    // Refused at its tags: git is not asked again for the default branch.
    try std.testing.expectEqual(1, std.mem.count(u8, added.stderr, "git ls-remote failed"));
}

test "a re-pin makes again what the development build makes from the pins, a tidy after an untidied write too, and --locked makes nothing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const repository = try gitRepository(&f);
    // The app developed with lib, its development build's `generate` writing a file from
    // the pins, as preflight's writes the CI caller naming the preflight pinned.
    try f.write("app", "gen.zig",
        \\const std = @import("std");
        \\pub fn main(init: std.process.Init) !void {
        \\    const pins = try std.Io.Dir.cwd().readFileAlloc(init.io, "build.zig.zon", init.arena.allocator(), .limited(1 << 16));
        \\    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = "pins.txt", .data = pins });
        \\}
        \\
    );
    try f.write("app", "build.zig",
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    _ = b;
        \\}
        \\pub fn dev(b: *std.Build, tools: type) void {
        \\    _ = tools;
        \\    const package = b.dependency("app", .{}).builder;
        \\    const exe = b.addExecutable(.{ .name = "gen", .root_module = b.createModule(.{ .root_source_file = package.path("gen.zig"), .target = b.graph.host }) });
        \\    const run = b.addRunArtifact(exe);
        \\    run.setCwd(package.path("."));
        \\    run.has_side_effects = true;
        \\    b.step("generate", "Make what follows from the pins").dependOn(&run.step);
        \\}
        \\
    );
    try std.testing.expect(succeeded(try f.bay("app", &.{ "remove", "lib" })));
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", "--dev", try f.a.print("{s}#v0.1.0", .{repository.url}) })));
    const generated = struct {
        fn current(fx: *Fixture) !bool {
            const pins = fx.tmp.dir.readFileAlloc(fx.io, "app/pins.txt", fx.a, .limited(1 << 16)) catch |err| switch (err) {
                error.FileNotFound => return false,
                else => return err,
            };
            return std.mem.eql(u8, pins, try fx.tmp.dir.readFileAlloc(fx.io, "app/build.zig.zon", fx.a, .limited(1 << 16)));
        }
    };
    try std.testing.expect(try generated.current(&f));
    // A release on the line, taken by update: the file follows the pin it moved.
    try releaseLib(&f, &.{"0.1.1"}, null);
    try std.testing.expect(succeeded(try f.bay("app", &.{"update"})));
    try std.testing.expect(std.mem.find(u8, try f.tmp.dir.readFileAlloc(f.io, "app/pins.txt", f.a, .limited(1 << 16)), "?ref=v0.1.1#") != null);
    try std.testing.expect(try generated.current(&f));
    // Pinned with no tidy, the file waits; the tidy after makes it, though it moves no pin.
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", "--no-tidy", try f.a.print("{s}#v0.1.0", .{repository.url}) })));
    try std.testing.expect(!try generated.current(&f));
    try std.testing.expect(succeeded(try f.bay("app", &.{"tidy"})));
    try std.testing.expect(try generated.current(&f));
    // --locked writes nothing, the file made from the pins included.
    try f.tmp.dir.deleteFile(f.io, "app/pins.txt");
    try std.testing.expect(succeeded(try f.bay("app", &.{ "--locked", "tidy" })));
    try std.testing.expect(!try generated.current(&f));
}

test "a repository whose newest release cannot be fetched is not added at its default branch" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const repository = try gitRepository(&f);
    try releaseLib(&f, &.{"0.1.1"}, null);
    // The tag v0.1.1 is listed and its files are gone; the default branch, at 0.1.0, is whole.
    const tree = std.mem.trim(u8, (try f.run("lib", &.{ "git", "rev-parse", "v0.1.1^{tree}" })).stdout, "\r\n");
    try std.testing.expect(succeeded(try f.run("lib", &.{ "git", "reset", "--quiet", "--hard", "v0.1.0" })));
    try f.tmp.dir.deleteFile(f.io, try std.Io.Dir.path.join(f.a, &.{ "lib", ".git", "objects", tree[0..2], tree[2..] }));
    const before = try manifestOf(&f, "app");
    const unread = try f.bay("app", &.{ "add", "--name", "again", repository.url });
    try std.testing.expect(refused(unread));
    try std.testing.expect(std.mem.find(u8, unread.stderr, "newest release could not be read") != null);
    try std.testing.expectEqualStrings(before, try manifestOf(&f, "app"));
}

test "--locked refuses each command that is there to write a manifest, before it writes or commits anything" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    _ = try gitRepository(&f);
    try releaseLib(&f, &.{"0.1.1"}, null);
    const before = try manifestOf(&f, "app");
    for ([_][]const []const u8{ &.{ "pin", "lib", "0.1.1" }, &.{"init"}, &.{ "new", "made" }, &.{"release"} }) |args| {
        const locked = try f.bay("app", try std.mem.concat(f.a, []const u8, &.{ &.{"--locked"}, args }));
        try std.testing.expect(refused(locked));
        try std.testing.expect(std.mem.find(u8, locked.stderr, try f.a.print("--locked: bay {s} writes a manifest", .{args[0]})) != null);
    }
    try std.testing.expectEqualStrings(before, try manifestOf(&f, "app"));
    try std.testing.expectError(error.FileNotFound, f.tmp.dir.access(f.io, "app/made", .{}));
}

test "upgrade takes the newest release that its newest release does not retract" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    _ = try gitRepository(&f);
    // 0.3.0 retracts itself: across lines, upgrade stops at 0.2.0.
    try releaseLib(&f, &.{ "0.1.1", "0.2.0", "0.3.0" }, "0.3.0");
    try std.testing.expect(succeeded(try f.bay("app", &.{"upgrade"})));
    try std.testing.expect(std.mem.find(u8, try manifestOf(&f, "app"), "?ref=v0.2.0#") != null);
}

test "an annotated tag given as its whole ref is pinned at the commit it names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const repository = try gitRepository(&f);
    try std.testing.expect(succeeded(try f.run("lib", &.{ "git", "tag", "-a", "-m", "Annotated", "v0.1.1" })));
    const commit = std.mem.trim(u8, (try f.run("lib", &.{ "git", "rev-parse", "v0.1.1^{commit}" })).stdout, "\r\n");
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", try f.a.print("{s}#refs/tags/v0.1.1", .{repository.url}) })));
    try std.testing.expect(std.mem.find(u8, try manifestOf(&f, "app"), try f.a.print("?ref=refs/tags/v0.1.1#{s}\"", .{commit})) != null);
}

test "a dependency pinned again stays in the list it is in" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const repository = try gitRepository(&f);
    const tag = try f.a.print("{s}#v0.1.0", .{repository.url});
    try std.testing.expect(succeeded(try f.bay("app", &.{ "remove", "lib" })));
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", "--dev", tag })));
    // Without --dev, lib is still only a dev dependency.
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", tag })));
    const listed = try f.bay("app", &.{"list"});
    try std.testing.expect(succeeded(listed));
    try std.testing.expect(std.mem.startsWith(u8, listed.stdout, ".dependencies: none\n"));
    try std.testing.expect(std.mem.find(u8, listed.stdout, ".dev_dependencies\n  lib  ") != null);
}

test "several urls are pinned, then tidied once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try pair(&f);
    const x = try gitUrl(&f, "x");
    const y = try gitUrl(&f, "y");
    try f.application("app", "", &.{}, "pub fn main() void {}");
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", try f.a.print("{s}#v0.1.0", .{x}), try f.a.print("{s}#v0.1.0", .{y}) })));
    // Moved one at a time, x leaves y behind on the line below it: two lines of x.
    const old = try manifestOf(&f, "app");
    const one = try f.bay("app", &.{ "add", try f.a.print("{s}#v0.2.0", .{x}) });
    try std.testing.expect(refused(one));
    try f.write("app", "build.zig.zon", old);
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", try f.a.print("{s}#v0.2.0", .{x}), try f.a.print("{s}#v0.2.0", .{y}) })));
    const pinned = try manifestOf(&f, "app");
    try std.testing.expect(std.mem.count(u8, pinned, "?ref=v0.2.0#") == 2);
}

test "a dependency named to a workspace's upgrade moves in the members that pin it, and one none pins is refused before any runs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const repository = try gitRepository(&f);
    try releaseLib(&f, &.{"0.1.1"}, null);
    // core, which pins nothing, goes before app, which ships it and pins lib.
    try f.package("core", "core", "0.1.0", "", &.{}, "");
    try f.application("app", ".core = .{ .path = \"../core\" },", &.{}, "pub fn main() void {}");
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", try f.a.print("{s}#v0.1.0", .{repository.url}) })));
    try f.write(".", "bay.work", ".{ .members = .{ \"core\", \"app\" } }\n");
    const before = try manifestOf(&f, "app");
    const unknown = try f.bay(".", &.{ "--workspace", "upgrade", "lib", "nothing" });
    try std.testing.expect(refused(unknown));
    try std.testing.expect(std.mem.find(u8, unknown.stderr, "nothing is a dependency of no member") != null);
    try std.testing.expectEqualStrings(before, try manifestOf(&f, "app"));
    for ([_][]const u8{ "upgrade", "update" }) |command| {
        try f.write("app", "build.zig.zon", before);
        try std.testing.expect(succeeded(try f.bay(".", &.{ "--workspace", command, "lib" })));
        try std.testing.expect(std.mem.find(u8, try manifestOf(&f, "app"), "?ref=v0.1.1#") != null);
    }
    try std.testing.expect(succeeded(try f.bay(".", &.{ "--workspace", "remove", "lib" })));
    try std.testing.expect(std.mem.find(u8, try manifestOf(&f, "app"), ".lib = ") == null);
}

test "two commands that write pins in one package at once take turns, and both pins are written" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try pair(&f);
    try tagRelease(&f, "z", "z", "0.1.0", "");
    try f.application("app", "", &.{}, "pub fn main() void {}");
    const app = try std.Io.Dir.path.join(f.a, &.{ f.root, "app" });
    var added: [2]std.process.Child = undefined;
    for (&added, [_][]const u8{ "x", "z" }) |*child, name| child.* = try std.process.spawn(f.io, .{
        .argv = &.{ f.bay_path, "add", try f.a.print("{s}#v0.1.0", .{try gitUrl(&f, name)}) },
        .cwd = .{ .path = app },
        .environ_map = &f.env,
        // The test's own stdout is how it tells the build what it did.
        .stdout = .ignore,
    });
    for (&added) |*child| try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try child.wait(f.io));
    const pinned = try manifestOf(&f, "app");
    for ([_][]const u8{ "x", "z" }) |name| try std.testing.expect(std.mem.find(u8, pinned, try f.a.print(".{s} = .{{", .{name})) != null);
}

test "upgrade pins every git dependency at its newest release, across lines, together" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try pair(&f);
    const x = try gitUrl(&f, "x");
    const y = try gitUrl(&f, "y");
    // x at the commit of its first release, y at its tag, both lazy.
    const commit = std.mem.trim(u8, (try f.run("x", &.{ "git", "rev-parse", "v0.1.0^{commit}" })).stdout, "\r\n");
    try f.application("app", "", &.{}, "pub fn main() void {}");
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", try f.a.print("{s}#{s}", .{ x, commit }), "--lazy", try f.a.print("{s}#v0.1.0", .{y}) })));
    // A repository with no release tag stays as it is, and is said to.
    try tagRelease(&f, "bare", "bare", "0.1.0", "");
    try std.testing.expect(succeeded(try f.run("bare", &.{ "git", "tag", "-d", "v0.1.0" })));
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", "--dev", try f.a.print("{s}#main", .{try gitUrl(&f, "bare")}) })));
    const before = try manifestOf(&f, "app");
    const upgraded = try f.bay("app", &.{"upgrade"});
    try std.testing.expect(succeeded(upgraded));
    try std.testing.expect(std.mem.find(u8, upgraded.stderr, "bare has no release tag") != null);
    const pinned = try manifestOf(&f, "app");
    try std.testing.expect(std.mem.count(u8, pinned, "?ref=v0.2.0#") == 2);
    try std.testing.expect(std.mem.find(u8, pinned, "?ref=main#") != null);
    try std.testing.expect(std.mem.find(u8, before, "?ref=v0.2.0#") == null);
    const listed = try f.bay("app", &.{"list"});
    try std.testing.expect(std.mem.find(u8, listed.stdout, "y (lazy)") != null);
    try std.testing.expect(std.mem.find(u8, listed.stdout, "x (lazy)") != null);
    // A name that is no dependency is refused.
    try std.testing.expect(refused(try f.bay("app", &.{ "upgrade", "nothing" })));
}

test "upgrade moves no pin back: an upstream's two-part tags are compared as numbers, a commit past the newest release stays" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    // A C library whose oldest tag has three parts and whose later ones have two.
    try f.tmp.dir.createDirPath(f.io, "mesh");
    _ = try resolution_world.git(&f, "mesh", &.{ "init", "--quiet", "--initial-branch=main" });
    var middle: []const u8 = "";
    for ([_][]const u8{ "v1.1.1", "v1.15", "v1.16" }) |tag| {
        try f.write("mesh", "mesh.h", tag);
        const commit = try resolution_world.commitAll(&f, "mesh", tag, tag);
        if (std.mem.eql(u8, tag, "v1.15")) middle = commit;
    }
    const url = try gitUrl(&f, "mesh");
    // Pinned at v1.15 by its tag, by the tag's whole ref and by its commit: each to v1.16.
    for ([_][]const u8{ "v1.15", "refs/tags/v1.15", middle }) |ref| {
        try f.application("app", "", &.{}, "pub fn main() void {}");
        try std.testing.expect(succeeded(try f.bay("app", &.{ "add", "--name", "mesh", try f.a.print("{s}#{s}", .{ url, ref }) })));
        if (!std.mem.eql(u8, ref, middle)) try std.testing.expect(std.mem.find(u8, (try f.bay("app", &.{"outdated"})).stdout, "mesh v1.15 -> v1.16 (an upstream with no manifest)") != null);
        try std.testing.expect(succeeded(try f.bay("app", &.{"upgrade"})));
        try std.testing.expect(std.mem.find(u8, try manifestOf(&f, "app"), "?ref=v1.16#") != null);
    }
    // A package at a commit made after its newest release, which holds it.
    const repository = try gitRepository(&f);
    try f.write("lib", "src/root.zig", "pub const version = \"after 0.1.0\";");
    const after = try resolution_world.commitAll(&f, "lib", "After", null);
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", try f.a.print("{s}#{s}", .{ repository.url, after }) })));
    const pinned = try manifestOf(&f, "app");
    const stays = try f.bay("app", &.{"upgrade"});
    try std.testing.expect(succeeded(stays));
    try std.testing.expect(std.mem.find(u8, stays.stderr, try f.a.print("lib is at {s}, which holds its newest release, v0.1.0; it stays as it is", .{after[0..12]})) != null);
    try std.testing.expectEqualStrings(pinned, try manifestOf(&f, "app"));
}

test "a package fetched with git is fetched again when Zig's copy of it is gone" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const repository = try gitRepository(&f);
    const hash = repository.expected;
    const packages = try std.Io.Dir.path.join(f.a, &.{ f.env.get("ZIG_GLOBAL_CACHE_DIR").?, "p" });
    // With the package gone from Zig's cache, a step fetches it with git again:
    // bay resolves and fetches before Zig lists the steps.
    try Io.Dir.cwd().deleteTree(f.io, try std.Io.Dir.path.join(f.a, &.{ packages, hash }));
    try Io.Dir.cwd().deleteTree(f.io, try std.Io.Dir.path.join(f.a, &.{ packages, try f.a.print("{s}.tar.gz", .{hash}) }));
    try f.tmp.dir.deleteTree(f.io, "app/.zig-cache");
    try f.tmp.dir.deleteTree(f.io, "app/zig-pkg");
    try std.testing.expect(std.mem.find(u8, (try f.bay("app", &.{"run"})).stderr, "lib 0.1.0") != null);
    // Zig's copies gone and bay's own kept, as a CI that caches only .zig-cache has it:
    // bay puts the package back where Zig looks.
    try Io.Dir.cwd().deleteTree(f.io, try std.Io.Dir.path.join(f.a, &.{ packages, hash }));
    try Io.Dir.cwd().deleteTree(f.io, try std.Io.Dir.path.join(f.a, &.{ packages, try f.a.print("{s}.tar.gz", .{hash}) }));
    try f.tmp.dir.deleteTree(f.io, "app/zig-pkg");
    try std.testing.expect(std.mem.find(u8, (try f.bay("app", &.{ "build", "run" })).stderr, "lib 0.1.0") != null);
}
