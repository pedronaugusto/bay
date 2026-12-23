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

fn expectSaid(result: std.process.RunResult, line: []const u8) !void {
    if (std.mem.find(u8, result.stderr, line) == null) std.debug.print("\"{s}\" is not in:\n{s}\n", .{ line, result.stderr });
    try std.testing.expect(std.mem.find(u8, result.stderr, line) != null);
}

/// Takes what `pin`, an entry of a manifest, names out of Zig's cache.
fn uncached(f: *Fixture, pin: []const u8) !void {
    const start = std.mem.find(u8, pin, ".hash = \"").? + ".hash = \"".len; // safe: `Fixture.pin` writes one
    const hash = pin[start..std.mem.findScalarPos(u8, pin, start, '"').?]; // safe: as above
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
    try f.application("app", try f.pin("c", "c2"), &.{"c"}, app_main);
    const pin = try f.pin("gate", "gate");
    try develop(&f, "app", try f.a.print(".tools = .{{ {s} }}", .{pin}), both);
    const ran = try f.bay("app", &.{"both"});
    try std.testing.expect(succeeded(ran));
    try expectSaid(ran, "the package holds c 0.2.0");
    try expectSaid(ran, "the gate holds c 0.1.0");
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
