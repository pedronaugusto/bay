//! bay end to end over a workspace: a member whose pins are behind built from a copy with
//! them rewritten, a member reached by path or by directory, coexisting lines, a member
//! checked out twice, a tool that is a member and one that is not, a train's dependent
//! landed from a scratch checkout, one graph whose tidy settles in one pass, and diamonds
//! on packages nested by path. Each test works in a directory of its own, as
//! resolution.zig's do.
const std = @import("std");
const Io = std.Io;
const fixture = @import("fixture.zig");
const Fixture = fixture.Fixture;
const fingerprint = fixture.fingerprint;
const refused = fixture.refused;
const succeeded = fixture.succeeded;
const resolution_world = @import("resolution_world.zig");
const shared = resolution_world.shared;
const main_ab = resolution_world.main_ab;
const diamond = resolution_world.diamond;
const gitRepository = resolution_world.gitRepository;
const releaseLib = resolution_world.releaseLib;
const manifestOf = resolution_world.manifestOf;

test "with no Zig named and none on the PATH, a new package is made by the Zig bay was built with" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.installZig();
    _ = f.env.swapRemove("ZIG");
    try f.env.put("PATH", "");
    try std.testing.expect(succeeded(try f.bay(".", &.{ "new", "fresh" })));
    const made = try f.tmp.dir.readFileAlloc(f.io, "fresh/build.zig.zon", f.a, .limited(1 << 16));
    try std.testing.expect(std.mem.find(u8, made, ".dev_dependencies") != null);
}

test "a member whose pins are behind builds from a copy with them rewritten, and only its own tidy writes it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try diamond(&f);
    try f.application("app", try std.mem.concat(f.a, u8, &.{ try f.pin("a", "a"), try f.pin("b", "b"), try f.pin("c", "c2") }), &.{ "a", "b" }, main_ab);
    // a is worked on beside the app, and still pins c 0.1.0 where the graph selects 0.1.1.
    try f.write(".", "bay.work", ".{ .members = .{ \"app\", \"a\" } }\n");
    const before = try f.tmp.dir.readFileAlloc(f.io, "a/build.zig.zon", f.a, .limited(1 << 16));
    const built = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "a sees 0.1.1, b sees 0.1.1") != null);
    // a's copy, its pin rewritten: another resolve while a's tree is unchanged leaves the copy's
    // files as they are (a build reading them meanwhile, as a step that runs bay again in the
    // package does, reads the same files), and a changed tree is copied again.
    const copy = copy: {
        const forks = try std.Io.Dir.path.join(f.a, &.{ f.root, "app", ".zig-cache", "bay", "forks" });
        var dir = try Io.Dir.cwd().openDir(f.io, forks, .{ .iterate = true });
        defer dir.close(f.io);
        var entries = dir.iterate();
        while (try entries.next(f.io)) |entry| if (entry.kind == .directory and std.mem.startsWith(u8, entry.name, "a-working-")) break :copy try std.Io.Dir.path.join(f.a, &.{ forks, entry.name, "build.zig" });
        return error.TestUnexpectedResult;
    };
    const first = try Io.Dir.cwd().statFile(f.io, copy, .{});
    try std.testing.expect(succeeded(try f.bay("app", &.{ "build", "run" })));
    try std.testing.expectEqual(first.inode, (try Io.Dir.cwd().statFile(f.io, copy, .{})).inode);
    const script = try f.tmp.dir.readFileAlloc(f.io, "a/build.zig", f.a, .limited(1 << 16));
    try f.write("a", "build.zig", try std.mem.concat(f.a, u8, &.{ script, "// changed\n" }));
    try std.testing.expect(succeeded(try f.bay("app", &.{ "build", "run" })));
    try std.testing.expect(std.mem.endsWith(u8, try Io.Dir.cwd().readFileAlloc(f.io, copy, f.a, .limited(1 << 16)), "// changed\n"));
    try f.write("a", "build.zig", script);
    try std.testing.expect(succeeded(try f.bay("app", &.{"tidy"})));
    try std.testing.expectEqualStrings(before, try f.tmp.dir.readFileAlloc(f.io, "a/build.zig.zon", f.a, .limited(1 << 16)));
    // Each member tidied by itself: a's pin rises to the selection.
    try std.testing.expect(succeeded(try f.bay(".", &.{ "--workspace", "tidy" })));
    const after = try f.tmp.dir.readFileAlloc(f.io, "a/build.zig.zon", f.a, .limited(1 << 16));
    try std.testing.expect(std.mem.find(u8, after, "c-0.1.1-") != null);
}

test "a command runs in the members chosen alone, and a name no member has is refused before any runs" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    for ([_][]const u8{ "one", "two", "three" }) |name| try f.package(name, name, "0.1.0", "", &.{}, "");
    try f.write(".", "bay.work", ".{ .members = .{ \"one\", \"two\", \"three\" } }\n");
    const Case = struct { given: []const []const u8, ran: []const []const u8, left: []const []const u8 };
    for ([_]Case{
        .{ .given = &.{ "-p", "two", "list" }, .ran = &.{"two: ok"}, .left = &.{ "one:", "three:" } },
        .{ .given = &.{ "--package", "one", "--package", "three", "list" }, .ran = &.{ "one: ok", "three: ok" }, .left = &.{"two:"} },
        .{ .given = &.{ "--workspace", "--exclude", "one", "list" }, .ran = &.{ "two: ok", "three: ok", "2 of 2 members ok" }, .left = &.{"one:"} },
    }) |case| {
        // From the workspace's own directory, and from a member that is not among them.
        for ([_][]const u8{ ".", "one" }) |from| {
            const listed = try f.bay(from, case.given);
            try std.testing.expect(succeeded(listed));
            for (case.ran) |said| try std.testing.expect(std.mem.find(u8, listed.stderr, said) != null);
            for (case.left) |said| try std.testing.expect(std.mem.find(u8, listed.stderr, said) == null);
        }
    }
    const unknown = try f.bay(".", &.{ "-p", "one", "-p", "four", "list" });
    try std.testing.expect(refused(unknown));
    try std.testing.expect(std.mem.find(u8, unknown.stderr, "no member of the workspace is named four; it has one, two, three") != null);
    try std.testing.expect(std.mem.find(u8, unknown.stderr, "one: ok") == null);
    const release = try f.bay(".", &.{ "-p", "one", "release", "--dry-run" });
    try std.testing.expect(refused(release));
    try std.testing.expect(std.mem.find(u8, release.stderr, "a release takes no choice of members") != null);
}

test "bays run at once in one package each build, the forks made once between them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try diamond(&f);
    try f.application("app", try std.mem.concat(f.a, u8, &.{ try f.pin("a", "a"), try f.pin("b", "b"), try f.pin("c", "c2") }), &.{ "a", "b" }, main_ab);
    // a's pins are behind, so each build needs a's working tree copied with them rewritten.
    try f.write(".", "bay.work", ".{ .members = .{ \"app\", \"a\" } }\n");
    const script = try f.tmp.dir.readFileAlloc(f.io, "a/build.zig", f.a, .limited(1 << 16));
    const app = try std.Io.Dir.path.join(f.a, &.{ f.root, "app" });
    // preflight's option builds run side by side in one package, each a bay: a changed tree
    // (a fork to copy again) each round, met by every bay at once.
    for (0..4) |round| {
        try f.write("a", "build.zig", try f.a.print("{s}// round {d}\n", .{ script, round }));
        var children: [6]std.process.Child = undefined;
        for (&children) |*child| child.* = try std.process.spawn(f.io, .{ .argv = &.{ f.bay_path, "build", "-l" }, .cwd = .{ .path = app }, .environ_map = &f.env, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
        var failed: usize = 0;
        for (&children) |*child| {
            const term = try child.wait(f.io);
            if (!(term == .exited and term.exited == 0)) failed += 1;
        }
        try std.testing.expectEqual(0, failed);
    }
    // And the fork the last round left is that round's tree, whole.
    try std.testing.expect(succeeded(try f.bay("app", &.{ "build", "run" })));
}

test "a member a build reaches by path is built from that path, with no fork Zig would refuse" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.package("c", "c", "0.1.0", "", &.{}, "pub const version = \"0.1.0\"; " ++ shared);
    // a is developed with c pinned by hash, so the workspace selects c at a pin...
    try f.package("a", "a", "0.1.0", "", &.{}, "");
    try f.write("a", "build.zig.zon", try f.a.print(".{{ .name = .a, .version = \"0.1.0\", .fingerprint = 0x{x}, .minimum_zig_version = \"" ++ fixture.zig_version ++ "\", .paths = .{{\"\"}}, .dependencies = .{{}}, .dev_dependencies = .{{ {s} }} }}\n", .{ fingerprint("a"), try f.pin("c", "c") }));
    // ...while the app takes c by path, from the member's own directory.
    try f.application("app", ".c = .{ .path = \"../c\" },", &.{"c"}, "const std = @import(\"std\"); const c = @import(\"c\"); pub fn main() void { std.debug.print(\"c {s}\\n\", .{c.version}); }");
    try f.write(".", "bay.work", ".{ .members = .{ \"app\", \"a\", \"c\" } }\n");
    const built = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "c 0.1.0") != null);
}

test "a member reached by its directory with pins behind the selection is refused, and builds once tidied" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try diamond(&f);
    // a pins c 0.1.0 and is taken by path, where Zig reads its own pin; b selects c 0.1.1.
    try f.application("app", try std.mem.concat(f.a, u8, &.{ ".a = .{ .path = \"../a\" },", try f.pin("b", "b") }), &.{ "a", "b" }, main_ab);
    try f.write(".", "bay.work", ".{ .members = .{ \"app\", \"a\" } }\n");
    const refusal = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(refused(refusal));
    try std.testing.expect(std.mem.find(u8, refusal.stderr, "a is reached by its directory, where Zig reads its own pins, and they are behind the selection") != null);
    try std.testing.expect(succeeded(try f.bay(".", &.{ "--workspace", "tidy" })));
    const built = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "a sees 0.1.1, b sees 0.1.1") != null);
}

test "a member reached by its directory and pinned by hash in one build is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.package("c", "c", "0.1.0", "", &.{}, "pub const version = \"0.1.0\"; " ++ shared);
    try f.package("d", "d", "0.1.0", try f.pin("c", "c"), &.{"c"}, "pub const seen = @import(\"c\").version;");
    try f.application("app", try std.mem.concat(f.a, u8, &.{ ".c = .{ .path = \"../c\" },", try f.pin("d", "d") }), &.{ "c", "d" }, "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"{s} {s}\\n\", .{ @import(\"c\").version, @import(\"d\").seen }); }");
    try f.write(".", "bay.work", ".{ .members = .{ \"app\", \"c\" } }\n");
    const refusal = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(refused(refusal));
    try std.testing.expect(std.mem.find(u8, refusal.stderr, "c is reached by its directory and pinned by hash, which Zig builds as two packages") != null);
}

test "a workspace's members may each name packages whose lines coexist, and a package naming itself is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.package("c1", "c", "0.1.0", "", &.{}, "pub const version = \"0.1.0\";");
    try f.package("c3", "c", "0.2.0", "", &.{}, "pub const version = \"0.2.0\";");
    try f.package("a", "a", "0.1.0", try f.pin("c", "c1"), &.{"c"}, "pub const seen = @import(\"c\").version;");
    // lib moves to c 0.2.0 and says the old line may stay beside it.
    try f.package("lib", "lib", "0.1.0", "", &.{"c"}, "pub const seen = @import(\"c\").version;");
    try f.write("lib", "build.zig.zon", try f.a.print(".{{ .name = .lib, .version = \"0.1.0\", .fingerprint = 0x{x}, .minimum_zig_version = \"" ++ fixture.zig_version ++ "\", .paths = .{{\"\"}}, .dependencies = .{{ {s} }}, .coexist = .{{ .c }} }}\n", .{ fingerprint("lib"), try f.pin("c", "c3") }));
    try f.application("app", try f.pin("a", "a"), &.{"a"}, "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"a sees {s}\\n\", .{@import(\"a\").seen}); }");
    try f.write(".", "bay.work", ".{ .members = .{ \"app\", \"lib\" } }\n");
    const built = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "a sees 0.1.0") != null);
    // A package has one line of itself.
    try f.write("lib", "build.zig.zon", try f.a.print(".{{ .name = .lib, .version = \"0.1.0\", .fingerprint = 0x{x}, .minimum_zig_version = \"" ++ fixture.zig_version ++ "\", .paths = .{{\"\"}}, .dependencies = .{{ {s} }}, .coexist = .{{ .c, .lib }} }}\n", .{ fingerprint("lib"), try f.pin("c", "c3") }));
    const refusal = try f.bay("lib", &.{"build"});
    try std.testing.expect(refused(refusal));
    try std.testing.expect(std.mem.find(u8, refusal.stderr, "lib names itself in .coexist") != null);
}

test "a path dependency with pins behind the selection is refused, as Zig would build them as written" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try diamond(&f);
    // a pins c 0.1.0 and is no member, taken by path; b selects c 0.1.1.
    try f.application("app", try std.mem.concat(f.a, u8, &.{ ".a = .{ .path = \"../a\" },", try f.pin("b", "b") }), &.{ "a", "b" }, main_ab);
    const refusal = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(refused(refusal));
    try std.testing.expect(std.mem.find(u8, refusal.stderr, "a is a path dependency, which Zig builds with its own manifest's pins, and they are behind the selection") != null);
    // Developed in the workspace, its pins are tidied with the rest.
    try f.write(".", "bay.work", ".{ .members = .{ \"app\", \"a\" } }\n");
    try std.testing.expect(succeeded(try f.bay(".", &.{ "--workspace", "tidy" })));
    const built = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "a sees 0.1.1, b sees 0.1.1") != null);
}

test "a dependency added where the graph is refused leaves the manifest as it was" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try diamond(&f);
    // a pins c 0.1.0; taken by path beside b, which selects c 0.1.1, it is refused.
    try f.application("app", try f.pin("b", "b"), &.{"b"}, "pub fn main() void {}");
    const before = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 20));
    const refusal = try f.bay("app", &.{ "add", "../a" });
    try std.testing.expect(refused(refusal));
    try std.testing.expect(std.mem.find(u8, refusal.stderr, "a is a path dependency, which Zig builds with its own manifest's pins, and they are behind the selection") != null);
    try std.testing.expectEqualStrings(before, try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 20)));
}

test "a member checked out a second time is that member, and tidy there keeps its own pins" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.package("c1", "c", "0.1.0", "", &.{}, "pub const version = \"0.1.0\";");
    try f.package("c2", "c", "0.1.1", "", &.{}, "pub const version = \"0.1.1\";");
    // c is developed beside them. lib is a member at c 0.1.0; a landing's scratch
    // checkout of lib has moved it to 0.1.1, which a stale copy must not undo.
    try f.package("lib", "lib", "0.1.0", try f.pin("c", "c1"), &.{"c"}, "pub const seen = @import(\"c\").version;");
    try f.package("work/lib-copy", "lib", "0.1.0", try f.pin("c", "c2"), &.{"c"}, "pub const seen = @import(\"c\").version;");
    try f.write(".", "bay.work", ".{ .members = .{ \"lib\", \"c2\" } }\n");
    try std.testing.expect(succeeded(try f.bay("work/lib-copy", &.{"tidy"})));
    const after = try f.tmp.dir.readFileAlloc(f.io, "work/lib-copy/build.zig.zon", f.a, .limited(1 << 16));
    try std.testing.expect(std.mem.find(u8, after, "c-0.1.1-") != null);
}

test "a workspace's train: a dependent landed from a scratch checkout pins its dependency's new release" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    // lib is released at v0.1.0 and app pins it; both are developed in one workspace.
    _ = try gitRepository(&f);
    for ([_][]const []const u8{ &.{ "git", "init", "--quiet", "--initial-branch=main" }, &.{ "git", "add", "." }, &.{ "git", "commit", "--quiet", "-m", "app" } }) |argv|
        try std.testing.expect(succeeded(try f.run("app", argv)));
    try f.write(".", "bay.work", ".{ .members = .{ \"lib\", \"app\" } }\n");
    // lib lands first and is tagged.
    try releaseLib(&f, &.{"0.1.1"}, null);
    // app lands next, from a checkout of its own inside its git directory, as preflight's land makes one.
    try std.testing.expect(succeeded(try f.run("app", &.{ "git", "worktree", "add", "--quiet", "--detach", ".git/landing", "HEAD" })));
    try std.testing.expect(succeeded(try f.bay("app/.git/landing", &.{"tidy"})));
    try std.testing.expect(std.mem.find(u8, try manifestOf(&f, "app/.git/landing"), "?ref=v0.1.1#") != null);
    // And it builds against the release it now pins.
    try std.testing.expect(std.mem.find(u8, (try f.bay("app/.git/landing", &.{ "build", "run" })).stderr, "lib 0.1.1") != null);
}

test "a tool that is a member of the workspace is built from its tree, on the members' trees, and one that is no member as it was released" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.package("c", "c", "0.1.0", "", &.{}, "pub const version = \"0.1.0\"; " ++ shared);
    const c = try f.pin("c", "c");
    try resolution_world.gate(&f, "gate", "0.1.0", c);
    const pin = try f.pin("gate", "gate");
    // The application and the library c are each developed with the gate, which ships c.
    try f.application("app", c, &.{"c"}, "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"the package holds c {s}\\n\", .{@import(\"c\").version}); }");
    const tools = try f.a.print(".tools = .{{ {s} }}", .{pin});
    try resolution_world.develop(&f, "app", tools, resolution_world.both);
    try resolution_world.develop(&f, "c", tools, "    b.step(\"both\", \"Run the gate\").dependOn(tools.gate.addGate(b));\n");
    // Both trees changed since their releases.
    try f.write("c", "src/root.zig", "pub const version = \"0.1.0 edited\"; " ++ shared);
    try f.write("gate", "src/main.zig", "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"the edited gate holds c {s}\\n\", .{@import(\"c\").version}); }");
    for ([_][2][]const u8{
        .{ ".{ .members = .{ \"app\", \"c\", \"gate\" } }\n", "the edited gate holds c 0.1.0 edited\n" },
        .{ ".{ .members = .{ \"app\", \"c\" } }\n", "the gate holds c 0.1.0\n" },
    }) |case| {
        try f.write(".", "bay.work", case[0]);
        for ([_][]const u8{ "app", "c" }) |dir| {
            const ran = try f.bay(dir, &.{"both"});
            try std.testing.expect(succeeded(ran));
            if (std.mem.find(u8, ran.stderr, case[1]) == null) {
                std.debug.print("{s}: \"{s}\" is not in:\n{s}\n", .{ dir, case[1], ran.stderr });
                return error.TestUnexpectedResult;
            }
            // The package itself is on the member's tree either way.
            if (std.mem.eql(u8, dir, "app")) try std.testing.expect(std.mem.find(u8, ran.stderr, "the package holds c 0.1.0 edited\n") != null);
        }
    }
}

test "a package that is a directory in one place and pinned in another is refused, and an override makes it one" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try diamond(&f);
    // The app works on c beside it, by path, while a pins c 0.1.0 by hash.
    try f.application("app", try std.mem.concat(f.a, u8, &.{ try f.pin("a", "a"), ".c = .{ .path = \"../c2\" }," }), &.{ "a", "c" }, "const std = @import(\"std\"); const a = @import(\"a\"); const c = @import(\"c\"); pub fn main() void { const t: c.T = a.make(); std.debug.print(\"{s} {d}\\n\", .{ a.seen, t.x }); }");
    const refusal = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(refused(refusal));
    try std.testing.expect(std.mem.find(u8, refusal.stderr, "c is a directory in one place and pinned at another elsewhere") != null);
    // Pinned as a, and replaced for the whole graph by the directory: one c.
    const manifest = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 20));
    const close = std.mem.findLast(u8, manifest, "}").?; // safe: the fixture's manifest ends in a brace
    const pinned = try std.mem.replaceOwned(u8, f.a, std.mem.trimEnd(u8, manifest[0..close], " "), ".c = .{ .path = \"../c2\" },", try f.pin("c", "c1"));
    try f.write("app", "build.zig.zon", try f.a.print("{s}, .overrides = .{{ .c = .{{ .path = \"../c2\" }} }} }}\n", .{pinned}));
    const built = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "0.1.1 1") != null);
}

test "a coexisting line that needs its pins rewritten is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.package("d1", "d", "0.1.0", "", &.{}, "pub const v = 1;");
    try f.package("d2", "d", "0.1.1", "", &.{}, "pub const v = 2;");
    try f.package("c04", "c", "0.4.0", try f.pin("d", "d1"), &.{"d"}, "pub const d = @import(\"d\");");
    try f.package("c10", "c", "1.0.0", "", &.{}, "pub const v = 10;");
    try f.package("old", "old", "0.1.0", try f.pin("c", "c04"), &.{"c"}, "pub const c = @import(\"c\");");
    // c 0.4.0 pins d 0.1.0, but d 0.1.1 is selected: its copy would be a fork Zig gives every c.
    try f.application("app", try std.mem.concat(f.a, u8, &.{ try f.pin("c", "c10"), try f.pin("old", "old"), try f.pin("d", "d2") }), &.{ "c", "old", "d" }, "pub fn main() void {}");
    const manifest = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 20));
    const close = std.mem.findLast(u8, manifest, "}").?; // safe: the fixture's manifest ends in a brace
    try f.write("app", "build.zig.zon", try f.a.print("{s}, .coexist = .{{ .c }} }}\n", .{std.mem.trimEnd(u8, manifest[0..close], " ")}));
    const refusal = try f.bay("app", &.{"build"});
    try std.testing.expect(refused(refusal));
    try std.testing.expect(std.mem.find(u8, refusal.stderr, "c 0.4.0 coexists with another line of c and needs its pins rewritten") != null);
}

test "a workspace is one graph: its tidy settles in one pass, development pins included" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try diamond(&f);
    // The app develops with c 0.1.1; a, beside it, pins c 0.1.0.
    try f.application("app", try f.pin("a", "a"), &.{"a"}, "pub fn main() void {}");
    const manifest = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 20));
    const close = std.mem.findLast(u8, manifest, "}").?; // safe: the fixture's manifest ends in a brace
    try f.write("app", "build.zig.zon", try f.a.print("{s}, .dev_dependencies = .{{ {s} }} }}\n", .{ std.mem.trimEnd(u8, manifest[0..close], " "), try f.pin("c", "c2") }));
    try f.write(".", "bay.work", ".{ .members = .{ \"app\", \"a\" } }\n");
    try std.testing.expect(succeeded(try f.bay(".", &.{ "--workspace", "--jobs", "2", "tidy" })));
    // a's pin rose to what the app's development asks for, in the same pass.
    try std.testing.expect(std.mem.find(u8, try f.tmp.dir.readFileAlloc(f.io, "a/build.zig.zon", f.a, .limited(1 << 16)), "c-0.1.1-") != null);
    const settled = try f.bay(".", &.{ "--locked", "--workspace", "tidy" });
    try std.testing.expect(succeeded(settled));
}

test "a package naming a Zig older than bay builds with is refused in a sentence" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.package("old", "old", "0.1.0", "", &.{}, "");
    const manifest = try f.tmp.dir.readFileAlloc(f.io, "old/build.zig.zon", f.a, .limited(1 << 16));
    try f.write("old", "build.zig.zon", try std.mem.replaceOwned(u8, f.a, manifest, "\"" ++ fixture.zig_version ++ "\"", "\"0.16.0\""));
    _ = f.env.swapRemove("ZIG");
    const refusal = try f.bay("old", &.{"build"});
    try std.testing.expect(refused(refusal));
    try std.testing.expect(std.mem.find(u8, refusal.stderr, "names Zig 0.16.0; bay builds with Zig 0.17.0 or newer") != null);
}

test "a diamond on a package with a package nested by path builds one of each" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    // m keeps sub inside it, by path; its two releases each carry their own sub.
    for ([_][2][]const u8{ .{ "m1", "0.1.0" }, .{ "m2", "0.1.1" } }) |release| {
        try f.package(try f.a.print("{s}/sub", .{release[0]}), "sub", release[1], "", &.{}, try f.a.print("pub const n = \"{s}\";", .{release[1]}));
        try f.package(release[0], "m", release[1], ".sub = .{ .path = \"sub\" },", &.{"sub"}, "pub const sub = @import(\"sub\");");
    }
    try f.package("a", "a", "0.1.0", try f.pin("m", "m1"), &.{"m"}, "pub const m = @import(\"m\");");
    try f.package("b", "b", "0.1.0", try f.pin("m", "m2"), &.{"m"}, "pub const m = @import(\"m\");");
    try f.application("app", try std.mem.concat(f.a, u8, &.{ try f.pin("a", "a"), try f.pin("b", "b") }), &.{ "a", "b" }, "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"a sub {s} b sub {s}\\n\", .{ @import(\"a\").m.sub.n, @import(\"b\").m.sub.n }); }");
    const built = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "a sub 0.1.1 b sub 0.1.1") != null);
}

test "a diamond on a package whose nested package keeps its version builds the selected one's" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    // n bumps; the sub it holds by path does not: one version, a copy in each release.
    for ([_][2][]const u8{ .{ "n1", "0.1.0" }, .{ "n2", "0.1.1" } }) |release| {
        try f.package(try f.a.print("{s}/sub", .{release[0]}), "sub", "0.1.0", "", &.{}, "pub const n = \"same\";");
        try f.package(release[0], "n", release[1], ".sub = .{ .path = \"sub\" },", &.{"sub"}, try f.a.print("pub const sub = @import(\"sub\"); pub const v = \"{s}\";", .{release[1]}));
    }
    try f.package("na", "na", "0.1.0", try f.pin("n", "n1"), &.{"n"}, "pub const n = @import(\"n\");");
    try f.package("nb", "nb", "0.1.0", try f.pin("n", "n2"), &.{"n"}, "pub const n = @import(\"n\");");
    try f.application("app", try std.mem.concat(f.a, u8, &.{ try f.pin("na", "na"), try f.pin("nb", "nb") }), &.{ "na", "nb" }, "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"{s} {s} {s}\\n\", .{ @import(\"na\").n.v, @import(\"nb\").n.v, @import(\"na\").n.sub.n }); }");
    const built = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "0.1.1 0.1.1 same") != null);
}
