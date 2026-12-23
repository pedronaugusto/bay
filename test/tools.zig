//! bay end to end over tools: a package of `.tools` is built in a graph of its own, so it and the
//! package under development each hold their own line of a library, neither moving the other.
//! Each test works in a directory of its own, as resolution.zig's do.
const std = @import("std");
const Io = std.Io;
const options = @import("options");
const fixture = @import("fixture.zig");
const Fixture = fixture.Fixture;
const refused = fixture.refused;
const succeeded = fixture.succeeded;
const resolution_world = @import("resolution_world.zig");

/// What the package's `dev` calls: a step that runs the tool's program, added by the tool's own
/// build script, as a package of checks adds them.
const gate_build =
    \\const std = @import("std");
    \\pub fn build(b: *std.Build) void {
    \\    const c = b.dependency("c", .{}).module("c");
    \\    const m = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = b.graph.host, .imports = &.{.{ .name = "c", .module = c }} });
    \\    b.installArtifact(b.addExecutable(.{ .name = "gate", .root_module = m }));
    \\}
    \\pub fn addGate(b: *std.Build) *std.Build.Step {
    \\    return &b.addRunArtifact(b.dependencyFromBuildZig(@This(), .{}).artifact("gate")).step;
    \\}
    \\
;

const gate_main = "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"the gate holds c {s}\\n\", .{@import(\"c\").version}); }";

/// The tool `gate` in the fixture's directory `dir`: a program that prints the version of `c` it was
/// compiled with, `pins` its dependencies.
fn gate(f: *Fixture, dir: []const u8, version: []const u8, pins: []const u8) !void {
    try f.package(dir, "gate", version, pins, &.{}, "");
    try f.write(dir, "build.zig", gate_build);
    try f.write(dir, "src/main.zig", gate_main);
}

/// Adds `lists`, fields of a manifest, to the manifest of the package in `dir`, and `dev`, the body
/// of its `dev` function, to its build script.
fn develop(f: *Fixture, dir: []const u8, lists: []const u8, dev: []const u8) !void {
    const manifest = try resolution_world.manifestOf(f, dir);
    const close = std.mem.findLast(u8, manifest, "}").?; // safe: the fixture's manifest ends in a brace
    try f.write(dir, "build.zig.zon", try f.a.print("{s}, {s} }}\n", .{ std.mem.trimEnd(u8, manifest[0..close], " "), lists }));
    const build = try f.tmp.dir.readFileAlloc(f.io, try std.fs.path.join(f.a, &.{ dir, "build.zig" }), f.a, .limited(1 << 20));
    try f.write(dir, "build.zig", try f.a.print("{s}pub fn dev(b: *std.Build, tools: type) void {{\n{s}}}\n", .{ build, dev }));
}

/// The development of the application `app`: `both` runs its program and the gate.
const both =
    \\    const step = b.step("both", "Run the program and the gate");
    \\    step.dependOn(&b.addRunArtifact(b.dependency("app", .{}).artifact("app")).step);
    \\    step.dependOn(tools.gate.addGate(b));
    \\
;

const app_main = "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"the package holds c {s}\\n\", .{@import(\"c\").version}); }";

/// `c` at `version`, in the fixture's directory `dir`.
fn library(f: *Fixture, dir: []const u8, version: []const u8) !void {
    try f.package(dir, "c", version, "", &.{}, try f.a.print("pub const version = \"{s}\"; {s}", .{ version, resolution_world.shared }));
}

fn expectHas(text: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, text, part) == null) std.debug.print("\"{s}\" is not in:\n{s}\n", .{ part, text });
    try std.testing.expect(std.mem.find(u8, text, part) != null);
}

fn expectLacks(text: []const u8, part: []const u8) !void {
    if (std.mem.find(u8, text, part) != null) std.debug.print("\"{s}\" is in:\n{s}\n", .{ part, text });
    try std.testing.expect(std.mem.find(u8, text, part) == null);
}

/// What a build's programs print, and what bay says beside a command's output, is on stderr.
fn expectSaid(result: std.process.RunResult, line: []const u8) !void {
    try expectHas(result.stderr, line);
}

/// The hash `pin`, an entry of a manifest, names.
fn hashOf(pin: []const u8) []const u8 {
    const start = std.mem.find(u8, pin, ".hash = \"").? + ".hash = \"".len; // safe: `Fixture.pin` writes one
    return pin[start..std.mem.findScalarPos(u8, pin, start, '"').?]; // safe: as above
}

/// Takes what `pin`, an entry of a manifest, names out of Zig's cache.
fn uncached(f: *Fixture, pin: []const u8) !void {
    const hash = hashOf(pin);
    const packages = try std.fs.path.join(f.a, &.{ f.env.get("ZIG_GLOBAL_CACHE_DIR").?, "p" }); // safe: the fixture sets it
    try Io.Dir.cwd().deleteTree(f.io, try std.fs.path.join(f.a, &.{ packages, hash }));
    try Io.Dir.cwd().deleteTree(f.io, try std.fs.path.join(f.a, &.{ packages, try f.a.print("{s}.tar.gz", .{hash}) }));
}

test "a package and its tool hold two lines of one library" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try library(&f, "c1", "0.1.0");
    try library(&f, "c2", "0.2.0");
    try gate(&f, "gate", "0.1.0", try f.pin("c", "c1"));
    const pin = try f.pin("gate", "gate");
    // Another line than the tool's, and the tool's own version.
    for ([_][2][]const u8{ .{ "c2", "0.2.0" }, .{ "c1", "0.1.0" } }) |line| {
        try f.application("app", try f.pin("c", line[0]), &.{"c"}, app_main);
        try develop(&f, "app", try f.a.print(".tools = .{{ {s} }}", .{pin}), both);
        const ran = try f.bay("app", &.{"both"});
        try std.testing.expect(succeeded(ran));
        try expectSaid(ran, try f.a.print("the package holds c {s}\n", .{line[1]}));
        try expectSaid(ran, "the gate holds c 0.1.0\n");
    }
    // In one graph the two are refused.
    try f.application("one", try f.pin("c", "c2"), &.{"c"}, app_main);
    try develop(&f, "one", try f.a.print(".dev_dependencies = .{{ {s} }}", .{pin}), both);
    try std.testing.expect(refused(try f.bay("one", &.{"both"})));
}

test "the package's working tree is not its tool's" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try library(&f, "c1", "0.1.0");
    try f.package("a", "a", "0.1.0", try f.pin("c", "c1"), &.{"c"}, resolution_world.using_a);
    try gate(&f, "gate", "0.1.0", try f.pin("c", "c1"));
    // c under development: a, a dev dependency, pins its release, so bay hands Zig the working
    // tree in its place. The tool pins that release too, and keeps it: at the release's own
    // version, and at the next line's.
    for ([_][]const u8{ "0.1.0", "0.2.0" }) |version| {
        try f.package("work", "c", version, "", &.{}, "");
        try develop(&f, "work", try f.a.print(".dev_dependencies = .{{ {s} }}, .tools = .{{ {s} }}", .{ try f.pin("a", "a"), try f.pin("gate", "gate") }),
            \\    const a = b.dependency("a", .{}).module("a");
            \\    const check = b.addWriteFiles().add("check.zig", "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"the dev dependency holds c {s}\\n\", .{@import(\"a\").seen}); }");
            \\    const exe = b.addExecutable(.{ .name = "check", .root_module = b.createModule(.{ .root_source_file = check, .target = b.graph.host, .imports = &.{.{ .name = "a", .module = a }} }) });
            \\    const step = b.step("both", "Run the check and the gate");
            \\    step.dependOn(&b.addRunArtifact(exe).step);
            \\    step.dependOn(tools.gate.addGate(b));
            \\
        );
        for ([_][]const u8{ "as it was", "edited" }) |state| {
            try f.write("work", "src/root.zig", try f.a.print("pub const version = \"{s} {s}\"; {s}", .{ version, state, resolution_world.shared }));
            const ran = try f.bay("work", &.{"both"});
            try std.testing.expect(succeeded(ran));
            try expectSaid(ran, try f.a.print("the dev dependency holds c {s} {s}\n", .{ version, state }));
            try expectSaid(ran, "the gate holds c 0.1.0\n");
        }
    }
}

test "a package builds with its tool's URL unreachable, with zig build and with bay, and its development build names the tool" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try library(&f, "c1", "0.1.0");
    try library(&f, "c2", "0.2.0");
    try gate(&f, "gate", "0.1.0", try f.pin("c", "c1"));
    try f.application("app", try f.pin("c", "c2"), &.{"c"}, app_main);
    const pin = try f.pin("gate", "gate");
    try develop(&f, "app", try f.a.print(".tools = .{{ {s} }}", .{pin}), both);
    try uncached(&f, pin);
    try f.tmp.dir.deleteTree(f.io, "gate");
    const plain = try f.run("app", &.{ options.zig, "build", "run" });
    try std.testing.expect(succeeded(plain));
    try expectSaid(plain, "the package holds c 0.2.0");
    for ([_][]const []const u8{ &.{ "build", "run" }, &.{"run"} }) |command| {
        const built = try f.bay("app", command);
        try std.testing.expect(succeeded(built));
        try expectSaid(built, "the package holds c 0.2.0");
    }
    const developed = try f.bay("app", &.{"both"});
    try std.testing.expect(refused(developed));
    try expectSaid(developed, "that is in the graph of gate, a tool");
}

/// What `dev` does where a test runs no step of it.
const idle = "    _ = b;\n    _ = tools;\n";

test "a tool with newer pins leaves tidy with nothing to write" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try library(&f, "c1", "0.1.0");
    try library(&f, "c2", "0.1.1");
    try gate(&f, "gate", "0.1.0", try f.pin("c", "c2"));
    const pin = try f.pin("gate", "gate");
    try f.application("app", try f.pin("c", "c1"), &.{"c"}, app_main);
    try develop(&f, "app", try f.a.print(".tools = .{{ {s} }}", .{pin}), both);
    const before = try resolution_world.manifestOf(&f, "app");
    try std.testing.expect(succeeded(try f.bay("app", &.{"tidy"})));
    try std.testing.expectEqualStrings(before, try resolution_world.manifestOf(&f, "app"));
    try std.testing.expect(succeeded(try f.bay("app", &.{ "--locked", "tidy" })));
    const ran = try f.bay("app", &.{"both"});
    try std.testing.expect(succeeded(ran));
    try expectSaid(ran, "the package holds c 0.1.0");
    try expectSaid(ran, "the gate holds c 0.1.1");
    // In one graph with the package, its pin raises the package's.
    try f.application("one", try f.pin("c", "c1"), &.{"c"}, app_main);
    try develop(&f, "one", try f.a.print(".dev_dependencies = .{{ {s} }}", .{pin}), both);
    try expectSaid(try f.bay("one", &.{"tidy"}), "c raised to c 0.1.1");
}

test "a tool is added to its own list, moved there from .dev_dependencies, and updated, upgraded and removed by its own pin" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try library(&f, "c1", "0.1.0");
    const c = try f.pin("c", "c1");
    try resolution_world.tagRelease(&f, "gate", "gate", "0.1.0", c);
    const url = try resolution_world.gitUrl(&f, "gate");
    const first = try f.a.print("{s}#v0.1.0", .{url});
    try f.application("app", "", &.{}, "pub fn main() void {}");
    try develop(&f, "app", ".dev_dependencies = .{}", idle);
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", "--dev", "--lazy", first })));
    const moved = try f.bay("app", &.{ "add", "--tool", first });
    try std.testing.expect(succeeded(moved));
    try expectSaid(moved, "gate moved from .dev_dependencies to .tools");
    const listed = try f.bay("app", &.{"list"});
    try std.testing.expect(succeeded(listed));
    try expectHas(listed.stdout, ".dev_dependencies: none\n.tools\n  gate (lazy)  git+file:");
    // Pinned again with no list named, it stays there; and a name the package ships with is no tool.
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", first })));
    try expectHas((try f.bay("app", &.{"list"})).stdout, ".dependencies: none\n.dev_dependencies: none\n.tools\n  gate (lazy)  ");
    try f.application("ships", "", &.{}, "pub fn main() void {}");
    try std.testing.expect(succeeded(try f.bay("ships", &.{ "add", first })));
    const shipped = try resolution_world.manifestOf(&f, "ships");
    const refusal = try f.bay("ships", &.{ "add", "--tool", first });
    try std.testing.expect(refused(refusal));
    try expectSaid(refusal, "gate is in .dependencies: the package ships with it");
    try std.testing.expectEqualStrings(shipped, try resolution_world.manifestOf(&f, "ships"));

    // Its releases: update keeps to the line, upgrade crosses it, and what it pins is not listed.
    try resolution_world.tagRelease(&f, "gate", "gate", "0.1.1", c);
    try resolution_world.tagRelease(&f, "gate", "gate", "0.2.0", c);
    const outdated = try f.bay("app", &.{"outdated"});
    try std.testing.expect(succeeded(outdated));
    try std.testing.expectEqualStrings("gate 0.1.0 -> 0.2.0 (tag v0.2.0, a new line)\n", outdated.stdout);
    try expectLacks(outdated.stderr, "not checked");
    try std.testing.expect(succeeded(try f.bay("app", &.{ "update", "gate" })));
    try expectHas(try resolution_world.manifestOf(&f, "app"), "?ref=v0.1.1#");
    try std.testing.expect(succeeded(try f.bay("app", &.{"upgrade"})));
    const upgraded = try resolution_world.manifestOf(&f, "app");
    try expectHas(upgraded, "?ref=v0.2.0#");
    try expectHas(upgraded, ".lazy = true");
    try expectLacks(upgraded, "c-0.1.0-");

    const elsewhere = try f.bay("app", &.{ "remove", "--dev", "gate" });
    try std.testing.expect(refused(elsewhere));
    try expectSaid(elsewhere, "no gate in .dev_dependencies");
    try std.testing.expect(succeeded(try f.bay("app", &.{ "remove", "--tool", "gate" })));
    try expectHas((try f.bay("app", &.{"list"})).stdout, ".tools: none\n");
    const absent = try f.bay("app", &.{ "remove", "gate" });
    try std.testing.expect(refused(absent));
    try expectSaid(absent, "gate is in none of .dependencies, .dev_dependencies and .tools");
}

test "a tool whose own graph is refused is not pinned, and the manifest stays as it was" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try library(&f, "c1", "0.1.0");
    try library(&f, "c2", "0.2.0");
    try f.package("a", "a", "0.1.0", try f.pin("c", "c1"), &.{}, "");
    try f.package("gate", "gate", "0.1.0", try std.mem.concat(f.a, u8, &.{ try f.pin("a", "a"), try f.pin("c", "c2") }), &.{}, "");
    try f.application("app", "", &.{}, "pub fn main() void {}");
    const before = try resolution_world.manifestOf(&f, "app");
    const refusal = try f.bay("app", &.{ "add", "--tool", "../gate" });
    try std.testing.expect(refused(refusal));
    try expectSaid(refusal, "that is in the graph of gate, a tool");
    try std.testing.expectEqualStrings(before, try resolution_world.manifestOf(&f, "app"));
}

test "bay tree shows each tool's graph apart, its --why and --duplicates answered in each; bay licenses lists a tool's packages with --dev alone, and bay fetch keeps their originals" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try resolution_world.diamond(&f);
    try library(&f, "c3", "0.2.0");
    try f.package("gate", "gate", "0.1.0", try std.mem.concat(f.a, u8, &.{ try f.pin("a", "a"), try f.pin("b", "b") }), &.{}, "");
    try f.application("app", try f.pin("c", "c3"), &.{"c"}, app_main);
    const pin = try f.pin("gate", "gate");
    try develop(&f, "app", try f.a.print(".tools = .{{ {s} }}", .{pin}), idle);

    const shown = try f.bay("app", &.{"tree"});
    try std.testing.expect(succeeded(shown));
    try std.testing.expect(std.mem.startsWith(u8, shown.stdout, "app\n  c 0.2.0 c-0.2.0-"));
    try expectHas(shown.stdout, "\napp (tool gate 0.1.0)\n  a 0.1.0 a-0.1.0-");
    const tools_part = shown.stdout[std.mem.find(u8, shown.stdout, "app (tool gate").?..]; // safe: expected above
    try std.testing.expectEqual(2, std.mem.count(u8, tools_part, "\n    c 0.1.1 c-0.1.1-"));
    try expectLacks(tools_part, "c 0.2.0");

    const why = try f.bay("app", &.{ "tree", "--why", "c" });
    try std.testing.expect(succeeded(why));
    try expectHas(why.stdout, "app -> c 0.2.0 ");
    try expectHas(why.stdout, "app (tool gate 0.1.0) -> a 0.1.0 ");
    try expectHas(why.stdout, " -> c 0.1.1 ");
    try std.testing.expectEqualStrings("app (tool gate 0.1.0)\n", (try f.bay("app", &.{ "tree", "--why", "gate" })).stdout);

    const duplicates = try f.bay("app", &.{ "tree", "--duplicates" });
    try std.testing.expect(succeeded(duplicates));
    try std.testing.expect(std.mem.startsWith(u8, duplicates.stdout, "c (tool gate 0.1.0)\n"));
    try expectHas(duplicates.stdout, "(built), pinned by b 0.1.0");
    try expectLacks(duplicates.stdout, "c-0.2.0-");
    try expectLacks(duplicates.stderr, "every package is pinned at one revision");

    const shipped = try f.bay("app", &.{"licenses"});
    try std.testing.expect(succeeded(shipped));
    try std.testing.expectEqual(1, std.mem.countScalar(u8, shipped.stdout, '\n'));
    try expectHas(shipped.stdout, "c 0.2.0  ");
    const developed = try f.bay("app", &.{ "licenses", "--dev" });
    try std.testing.expect(succeeded(developed));
    for ([_][]const u8{ "a 0.1.0  ", "b 0.1.0  ", "c 0.1.1  ", "c 0.2.0  ", "gate 0.1.0  " }) |line| try expectHas(developed.stdout, line);
    try std.testing.expectEqual(5, std.mem.countScalar(u8, developed.stdout, '\n'));

    try std.testing.expect(succeeded(try f.bay("app", &.{"fetch"})));
    for ([_][]const u8{ pin, try f.pin("a", "a"), try f.pin("b", "b"), try f.pin("c", "c2") }) |entry| {
        try f.tmp.dir.access(f.io, try std.fs.path.join(f.a, &.{ "app", "zig-pkg", hashOf(entry) }), .{});
    }
}

test "an audit reads each tool's graph and names the tool that brings what it finds, and holds a tool's pin to the tag it names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const repository = try resolution_world.gitRepository(&f);
    const old = try resolution_world.gitPin(&f, "lib", try f.a.print("{s}#v0.1.0", .{repository.url}));
    try resolution_world.releaseLib(&f, &.{"0.1.1"}, "0.1.0");
    try f.package("gate", "gate", "0.1.0", old, &.{}, "");
    const new = try resolution_world.gitPin(&f, "lib", try f.a.print("{s}#v0.1.1", .{repository.url}));
    try f.application("app", new, &.{}, "pub fn main() void {}");
    try develop(&f, "app", try f.a.print(".tools = .{{ {s} }}", .{try f.pin("gate", "gate")}), idle);
    const audited = try f.bay("app", &.{"audit"});
    try std.testing.expect(refused(audited));
    try std.testing.expectEqualStrings("lib 0.1.0 (tool gate): retracted by its release 0.1.1\n", audited.stdout);
    // A tool's pin names a tag its repository has not.
    try f.application("claims", "", &.{}, "pub fn main() void {}");
    try develop(&f, "claims", try f.a.print(".tools = .{{ {s} }}", .{try std.mem.replaceOwned(u8, f.a, new, "?ref=v0.1.1#", "?ref=v0.9.0#")}), idle);
    const claimed = try f.bay("claims", &.{"audit"});
    try std.testing.expect(refused(claimed));
    try expectHas(claimed.stdout, "lib (a Zig package: v0.9.0 is no tag at ");
}

test "vendored, a tool builds with its packages in no cache and no remote" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try library(&f, "c1", "0.1.0");
    try library(&f, "c2", "0.2.0");
    const old = try f.pin("c", "c1");
    const new = try f.pin("c", "c2");
    try gate(&f, "gate", "0.1.0", old);
    const pin = try f.pin("gate", "gate");
    try f.application("app", new, &.{"c"}, app_main);
    try develop(&f, "app", try f.a.print(".tools = .{{ {s} }}", .{pin}), both);
    const vendored = try f.bay("app", &.{"vendor"});
    try std.testing.expect(succeeded(vendored));
    try expectSaid(vendored, "3 packages vendored into ");
    // Only zig-pkg is left: the copies made as the build configured, Zig's cache and the files
    // the pins' URLs name are gone.
    try f.tmp.dir.deleteTree(f.io, "app/.zig-cache");
    for ([_][]const u8{ old, new, pin }) |entry| try uncached(&f, entry);
    for ([_][]const u8{ "c1", "c2", "gate" }) |dir| try f.tmp.dir.deleteTree(f.io, dir);
    const ran = try f.bay("app", &.{"both"});
    try std.testing.expect(succeeded(ran));
    try expectSaid(ran, "the package holds c 0.2.0");
    try expectSaid(ran, "the gate holds c 0.1.0");
}
