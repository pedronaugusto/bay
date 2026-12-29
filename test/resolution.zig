//! bay end to end over real packages: the diamond Zig alone cannot build, a
//! tie the root decides, tidy (a nested sample's pins too), the package under
//! development linked by its own tools, and a command run across a workspace in
//! order. Where packages come from (vendoring, archives, lazy pins, overrides) is
//! vendor.zig's; pins that move (git, release lines, update, upgrade) upgrade.zig's.
//! Each test works in a directory of its own, with a Zig cache, HOME and data
//! directory of its own, and the Zig that builds bay, so nothing is downloaded.
const std = @import("std");
const options = @import("options");
const fixture = @import("fixture.zig");
const Fixture = fixture.Fixture;
const fingerprint = fixture.fingerprint;
const refused = fixture.refused;
const succeeded = fixture.succeeded;
const resolution_world = @import("resolution_world.zig");
const shared = resolution_world.shared;
const using_a = resolution_world.using_a;
const main_ab = resolution_world.main_ab;
const diamond = resolution_world.diamond;
const manifestOf = resolution_world.manifestOf;

test "the diamond Zig cannot build builds with one c, the highest pinned" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try diamond(&f);
    try f.application("app", try std.mem.concat(f.a, u8, &.{ try f.pin("a", "a"), try f.pin("b", "b") }), &.{ "a", "b" }, main_ab);
    const plain = try f.run("app", &.{ options.zig, "build", "run" });
    if (std.mem.find(u8, plain.stderr, "expected type") == null) std.debug.print("plain zig build:\n{s}\n", .{plain.stderr});
    try std.testing.expect(std.mem.find(u8, plain.stderr, "expected type") != null);
    const built = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "a sees 0.1.1, b sees 0.1.1, total 3") != null);
    const duplicates = try f.bay("app", &.{ "tree", "--duplicates" });
    try std.testing.expect(succeeded(duplicates));
    try std.testing.expect(std.mem.find(u8, duplicates.stdout, "(built), pinned by b 0.1.0") != null);
}

test "a ZIG that is a path from here builds the package, wherever bay runs it and from any directory of the package" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.package("lib", "lib", "0.1.0", "", &.{}, "pub const x = 7;");
    try f.application("app", try f.pin("lib", "lib"), &.{"lib"}, "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"lib {d}\\n\", .{@import(\"lib\").x}); }");
    const real = try std.Io.Dir.cwd().realPathFileAlloc(f.io, options.zig, f.a);
    try f.folderLink(std.Io.Dir.path.dirname(real).?, "zig-here"); // safe: a file's real path has a folder
    const program = std.Io.Dir.path.basename(real);
    // From the package's directory, then from one below it, where Zig runs above where it is named.
    try f.env.put("ZIG", try std.Io.Dir.path.join(f.a, &.{ "..", "zig-here", program }));
    const built = try f.bay("app", &.{ "build", "run" });
    if (!succeeded(built)) std.debug.print("{s}\n", .{built.stderr});
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "lib 7") != null);
    try f.env.put("ZIG", try std.Io.Dir.path.join(f.a, &.{ "..", "..", "zig-here", program }));
    try std.testing.expect(succeeded(try f.bay("app/src", &.{"build"})));
}

test "two contents at the selected version are refused, and the root's own pin decides" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try diamond(&f);
    try f.package("c3", "c", "0.1.1", "", &.{}, "pub const version = \"0.1.1 again\"; " ++ shared);
    try f.package("d", "d", "0.1.0", try f.pin("c", "c3"), &.{"c"}, "const c = @import(\"c\"); pub const seen = c.version;");
    const pins = try std.mem.concat(f.a, u8, &.{ try f.pin("a", "a"), try f.pin("b", "b"), try f.pin("d", "d") });
    try f.application("app", pins, &.{ "a", "b" }, main_ab);
    const tied = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(refused(tied));
    try std.testing.expect(std.mem.find(u8, tied.stderr, "c 0.1.1 is two contents") != null);
    try f.application("app", try std.mem.concat(f.a, u8, &.{ pins, try f.pin("c", "c3") }), &.{ "a", "b" }, main_ab);
    const decided = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(decided));
    try std.testing.expect(std.mem.find(u8, decided.stderr, "a sees 0.1.1 again") != null);
}

test "a root pinned below the selection is refused until tidy raises it, and --locked never writes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try diamond(&f);
    try f.application("app", try std.mem.concat(f.a, u8, &.{ try f.pin("a", "a"), try f.pin("b", "b"), try f.pin("c", "c1") }), &.{ "a", "b", "c" }, main_ab);
    const below = try f.bay("app", &.{"build"});
    try std.testing.expect(refused(below));
    try std.testing.expect(std.mem.find(u8, below.stderr, "bay tidy writes it") != null);
    const locked = try f.bay("app", &.{ "--locked", "tidy" });
    try std.testing.expect(refused(locked));
    // A dry run says the move and the generate step, and writes nothing.
    const planned = try f.bay("app", &.{ "tidy", "--dry-run" });
    try std.testing.expect(succeeded(planned));
    try std.testing.expect(std.mem.find(u8, planned.stderr, "c would be raised to") != null);
    try std.testing.expect(std.mem.find(u8, planned.stderr, "no build has a `generate` step") != null);
    try std.testing.expect(std.mem.find(u8, try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 20)), "c-0.1.1-") == null);
    const tidied = try f.bay("app", &.{"tidy"});
    try std.testing.expect(succeeded(tidied));
    const text = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 20));
    try std.testing.expect(std.mem.find(u8, text, "c-0.1.1-") != null);
    try std.testing.expect(std.mem.find(u8, (try f.bay("app", &.{ "tidy", "--dry-run" })).stderr, "no pin would move") != null);
    try std.testing.expect(succeeded(try f.bay("app", &.{ "build", "run" })));
    try std.testing.expect(succeeded(try f.bay("app", &.{ "--locked", "tidy" })));
}

test "a dry run refuses a build that does not configure with the pins tidy would write, saying what Zig said" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try diamond(&f);
    // Pinned below the selection, so tidy would raise c, and the dry run configures the copy
    // with the raise; the build stops as it configures, whatever its pins, as
    // one does on a panic in a tool's build helper.
    try f.application("app", try std.mem.concat(f.a, u8, &.{ try f.pin("a", "a"), try f.pin("b", "b"), try f.pin("c", "c1") }), &.{ "a", "b", "c" }, main_ab);
    const build = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig", f.a, .limited(1 << 20));
    try f.write("app", "build.zig", try std.mem.replaceOwned(u8, f.a, build, "pub fn build(b: *std.Build) void {\n", "pub fn build(b: *std.Build) void {\n    if (b.args == null) @panic(\"the build stops as it configures\");\n"));
    const before = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 20));
    const planned = try f.bay("app", &.{ "tidy", "--dry-run" });
    try std.testing.expect(refused(planned));
    try std.testing.expect(std.mem.find(u8, planned.stderr, "c would be raised to") != null);
    try std.testing.expect(std.mem.find(u8, planned.stderr, "the build stops as it configures") != null);
    try std.testing.expect(std.mem.find(u8, planned.stderr, "the package build does not configure with the pins tidy would write") != null);
    // Nothing written, and the copy it configured is gone.
    try std.testing.expectEqualStrings(before, try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 20)));
    try std.testing.expectError(error.FileNotFound, f.tmp.dir.access(f.io, "app/.zig-cache/bay/tidied", .{}));
}

test "a tidy gives a nested manifest the package's pins of what both pin, and leaves the rest as it is" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try diamond(&f);
    const c1 = try f.pin("c", "c1");
    try f.application("app", try std.mem.concat(f.a, u8, &.{ try f.pin("a", "a"), try f.pin("b", "b"), c1 }), &.{ "a", "b", "c" }, main_ab);
    // A sample built on app: c, which app pins (below the selection, as app does); a package
    // app does not pin, under a name of the sample's own; and app by its directory.
    const other = try f.pin("other", "c1");
    const sample = try f.a.print(".{{ .name = .sample, .version = \"0.0.0\", .fingerprint = 0x{x}, .paths = .{{\"\"}}, .dependencies = .{{ .app = .{{ .path = \"..\" }}, {s} {s} }} }}\n", .{ fingerprint("sample"), c1, other });
    try f.tmp.dir.createDirPath(f.io, "app/sample");
    try f.write("app", "sample/build.zig.zon", sample);
    // A build's output is no source of the package.
    try f.tmp.dir.createDirPath(f.io, "app/zig-out/old");
    try f.write("app", "zig-out/old/build.zig.zon", sample);
    const tidied = try f.bay("app", &.{"tidy"});
    try std.testing.expect(succeeded(tidied));
    try std.testing.expect(std.mem.find(u8, tidied.stderr, "sample/build.zig.zon: c pinned as build.zig.zon pins it, c-0.1.1-") != null);
    const own = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 20));
    const moved = try f.tmp.dir.readFileAlloc(f.io, "app/sample/build.zig.zon", f.a, .limited(1 << 20));
    const c2 = try f.pin("c", "c2");
    const at = std.mem.find(u8, c2, ".hash = \"").? + ".hash = \"".len;
    const hash = c2[at..][0..std.mem.findScalar(u8, c2[at..], '"').?];
    try std.testing.expect(std.mem.find(u8, own, hash) != null);
    try std.testing.expect(std.mem.find(u8, moved, hash) != null);
    try std.testing.expect(std.mem.find(u8, moved, other) != null);
    try std.testing.expect(std.mem.find(u8, moved, ".app = .{ .path = \"..\" }") != null);
    try std.testing.expectEqualStrings(sample, try f.tmp.dir.readFileAlloc(f.io, "app/zig-out/old/build.zig.zon", f.a, .limited(1 << 20)));
    try std.testing.expect(succeeded(try f.bay("app", &.{ "--locked", "tidy" })));
    // A sample behind on its own is moved on its own, and --locked refuses to.
    try f.write("app", "sample/build.zig.zon", sample);
    const locked = try f.bay("app", &.{ "--locked", "tidy" });
    try std.testing.expect(refused(locked));
    try std.testing.expect(std.mem.find(u8, locked.stderr, "--locked: sample/build.zig.zon would change") != null);
    try std.testing.expectEqualStrings(sample, try f.tmp.dir.readFileAlloc(f.io, "app/sample/build.zig.zon", f.a, .limited(1 << 20)));
    try std.testing.expect(succeeded(try f.bay("app", &.{"tidy"})));
    try std.testing.expectEqualStrings(moved, try f.tmp.dir.readFileAlloc(f.io, "app/sample/build.zig.zon", f.a, .limited(1 << 20)));
    try std.testing.expectEqualStrings(own, try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 20)));
}

test "a dev tool built on the package links the package under development" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try diamond(&f);
    // c under development: the tool `a` pins c 0.1.0, yet links this working tree.
    try f.package("work", "c", "0.2.0", "", &.{}, "pub const version = \"0.2.0 working\"; " ++ shared);
    try f.write("work", "build.zig.zon", try f.a.print(".{{ .name = .c, .version = \"0.2.0\", .fingerprint = 0x{x}, .minimum_zig_version = \"" ++ fixture.zig_version ++ "\", .paths = .{{\"\"}}, .dependencies = .{{}}, .dev_dependencies = .{{ {s} }} }}\n", .{ fingerprint("c"), try f.pin("a", "a") }));
    try f.write("work", "build.zig",
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    _ = b.addModule("c", .{ .root_source_file = b.path("src/root.zig"), .target = b.standardTargetOptions(.{}), .optimize = b.standardOptimizeOption(.{}) });
        \\}
        \\pub fn dev(b: *std.Build, tools: type) void {
        \\    _ = tools;
        \\    const target = b.standardTargetOptions(.{});
        \\    const optimize = b.standardOptimizeOption(.{});
        \\    const c = b.dependency("c", .{ .target = target, .optimize = optimize }).module("c");
        \\    const a = b.dependency("a", .{ .target = target, .optimize = optimize }).module("a");
        \\    const check = b.addWriteFiles().add("check.zig", "const std = @import(\"std\"); const c = @import(\"c\"); const a = @import(\"a\"); pub fn main() void { const t: c.T = a.make(); std.debug.print(\"under test {s}, the tool sees {s}, {d}\\n\", .{ c.version, a.seen, t.x }); }");
        \\    const exe = b.addExecutable(.{ .name = "check", .root_module = b.createModule(.{ .root_source_file = check, .target = target, .optimize = optimize, .imports = &.{ .{ .name = "c", .module = c }, .{ .name = "a", .module = a } } }) });
        \\    b.step("check", "Run the tool against the package").dependOn(&b.addRunArtifact(exe).step);
        \\}
        \\
    );
    const checked = try f.bay("work", &.{"check"});
    try std.testing.expect(succeeded(checked));
    try std.testing.expect(std.mem.find(u8, checked.stderr, "under test 0.2.0 working, the tool sees 0.2.0 working, 1") != null);
}

test "a command runs in every workspace member after what it ships with, and a failure skips its dependents" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.package("c", "c", "0.1.0", "", &.{}, shared);
    try f.package("a", "a", "0.1.0", ".c = .{ .path = \"../c\" },", &.{"c"}, using_a);
    try f.package("side", "side", "0.1.0", ".c = .{ .path = \"../c\" },", &.{"c"}, "pub const c = @import(\"c\");");
    try f.package("top", "top", "0.1.0", ".a = .{ .path = \"../a\" },", &.{"a"}, "pub const a = @import(\"a\");");
    // a's build no longer configures: top, which ships with a, is never run.
    try f.write("a", "build.zig", "pub fn build(b: *@import(\"std\").Build) void { _ = b; @compileError(\"a is broken\"); }\n");
    try f.write(".", "bay.work", ".{ .members = .{ \"top\", \"side\", \"a\", \"c\" } }\n");
    const result = try f.bay(".", &.{ "--workspace", "--jobs", "2", "build" });
    try std.testing.expect(refused(result));
    try std.testing.expect(std.mem.find(u8, result.stderr, "bay: c: ok") != null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "bay: side: ok") != null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "bay: a: failed") != null);
    try std.testing.expect(std.mem.find(u8, result.stderr, "bay: top: skipped, since a failed") != null);
    // c went before a and side, which ship with it.
    try std.testing.expect(std.mem.find(u8, result.stderr, "bay: c: ok").? < std.mem.find(u8, result.stderr, "bay: side: ok").?);
    try std.testing.expect(std.mem.find(u8, result.stderr, "bay: 2 of 4 members ok") != null);
    // A count of jobs that is none is refused by its variable's name, no member run.
    try f.env.put("BAY_JOBS", "all");
    const uncounted = try f.bay(".", &.{ "--workspace", "build" });
    try std.testing.expect(refused(uncounted));
    try std.testing.expect(std.mem.find(u8, uncounted.stderr, "BAY_JOBS is \"all\", which is no count") != null);
    try std.testing.expect(std.mem.find(u8, uncounted.stderr, "bay: c: ok") == null);
    try f.env.put("BAY_JOBS", "2");
    // A ring of members that ship with each other cannot be ordered.
    try f.package("a", "a", "0.1.0", ".top = .{ .path = \"../top\" },", &.{}, "");
    try std.testing.expect(std.mem.find(u8, (try f.bay(".", &.{ "--workspace", "build" })).stderr, "depend on each other") != null);
}

test "a package's policy refuses a pin from another source and a license it does not name, a dependency's too" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.package("deep/c", "c", "0.1.0", "", &.{}, "");
    try f.package("a", "a", "0.1.0", try f.pin("c", "deep/c"), &.{}, "");
    try f.write("a", "LICENSE", "SPDX-License-Identifier: MIT OR GPL-3.0-only\n");
    try f.package("app", "app", "0.1.0", try f.pin("a", "a"), &.{}, "");
    const bare = try manifestOf(&f, "app");
    const close = std.mem.findLast(u8, bare, "}").?; // safe: the fixture's manifest ends in a brace
    const there = try Fixture.fileUrl(f.a, f.root);
    const Case = struct { policy: []const u8, command: []const u8, ok: bool, says: []const u8 = "" };
    // The same graph as a bill of materials: one line, whatever is allowed.
    const bill = try f.bay("app", &.{"sbom"});
    try std.testing.expect(succeeded(bill));
    try std.testing.expect(std.mem.startsWith(u8, bill.stdout, "{\"bomFormat\":\"CycloneDX\",\"specVersion\":\"1.6\",\"version\":1,"));
    try std.testing.expect(std.mem.find(u8, bill.stdout, "\"licenses\":[{\"expression\":\"MIT OR GPL-3.0-only\"}]") != null);
    try std.testing.expect(std.mem.find(u8, bill.stdout, "{\"ref\":\".\",\"dependsOn\":[\"a-0.1.0-") != null);
    try std.testing.expectEqualStrings(bill.stdout, (try f.bay("app", &.{ "--json", "sbom" })).stdout);
    for ([_]Case{
        .{ .policy = try f.a.print(".sources = .{{ \"{s}\" }}", .{there}), .command = "tree", .ok = true },
        // c is a's alone, and refused all the same, though Zig has it here.
        .{ .policy = try f.a.print(".sources = .{{ \"{s}/a\" }}", .{there}), .command = "tree", .ok = false, .says = "/deep/c is from none of .policy's .sources" },
        .{ .policy = ".sources = .{ \"https://github.com/owner\" }", .command = "tidy", .ok = false, .says = "/a is from none of .policy's .sources" },
        .{ .policy = ".licenses = .{ \"MIT\" }", .command = "licenses", .ok = false, .says = "c is not allowed: no license found" },
        .{ .policy = ".licenses = .{ \"ISC\" }", .command = "licenses", .ok = false, .says = "a is not allowed: MIT OR GPL-3.0-only is not among" },
        .{ .policy = ".licenses = .{ \"MIT\" }, .unlicensed = .{ .{ .package = \"c\", .reason = \"ours\" } }", .command = "licenses", .ok = true },
        .{ .policy = ".license = .{ \"MIT\" }", .command = "licenses", .ok = false, .says = ".policy: bay knows no .license" },
    }) |case| {
        try f.write("app", "build.zig.zon", try f.a.print("{s}, .policy = .{{ {s} }} }}\n", .{ std.mem.trimEnd(u8, bare[0..close], " ,\n"), case.policy }));
        const ran = try f.bay("app", &.{case.command});
        if (succeeded(ran) != case.ok or std.mem.find(u8, ran.stderr, case.says) == null) std.debug.print("bay {s} under {s} said:\n{s}\n", .{ case.command, case.policy, ran.stderr });
        try std.testing.expectEqual(case.ok, succeeded(ran));
        try std.testing.expect(std.mem.find(u8, ran.stderr, case.says) != null);
    }
}

test "bay licenses lists each line of a package whose lines coexist, and what each ships with" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.package("d", "d", "0.1.0", "", &.{}, "");
    try f.package("c1", "c", "1.0.0", "", &.{}, "");
    try f.write("c1", "LICENSE", "SPDX-License-Identifier: MIT\n");
    try f.package("c2", "c", "2.0.0", try f.pin("d", "d"), &.{}, "");
    try f.write("c2", "LICENSE", "SPDX-License-Identifier: Apache-2.0\n");
    // Each line is reached last in one of the two: neither hides the other, nor d.
    for ([_][2][]const u8{ .{ "c1", "c2" }, .{ "c2", "c1" } }, [_][]const u8{ "first", "second" }) |lines, app| {
        const under = try f.a.print("under_{s}", .{lines[1]});
        try f.package(under, under, "0.1.0", try f.pin("c", lines[1]), &.{}, "");
        try f.package(app, "app", "0.1.0", "", &.{}, "");
        try f.write(app, "build.zig.zon", try f.a.print(".{{ .name = .app, .version = \"0.1.0\", .fingerprint = 0x{x}, .minimum_zig_version = \"" ++ fixture.zig_version ++ "\", .paths = .{{\"\"}}, .dependencies = .{{ {s} {s} }}, .coexist = .{{ .c }} }}\n", .{ fingerprint("app"), try f.pin("c", lines[0]), try f.pin(under, under) }));
        const listed = try f.bay(app, &.{"licenses"});
        if (!succeeded(listed)) std.debug.print("bay said:\n{s}\n", .{listed.stderr});
        try std.testing.expect(succeeded(listed));
        try std.testing.expect(std.mem.find(u8, listed.stdout, "c 1.0.0  MIT\nc 2.0.0  Apache-2.0\nd 0.1.0  ") != null);
        // The document has what the lines say, in their order.
        const written = try f.bay(app, &.{ "licenses", "--json" });
        try std.testing.expect(succeeded(written));
        try std.testing.expect(std.mem.startsWith(u8, written.stdout, "{\"form\":1,\"command\":\"licenses\",\"package\":\"app\",\"packages\":[{\"name\":\"c\",\"version\":\"1.0.0\",\"prebuilt\":false,\"license\":\"MIT\","));
        try std.testing.expect(std.mem.find(u8, written.stdout, "{\"name\":\"c\",\"version\":\"2.0.0\",\"prebuilt\":false,\"license\":\"Apache-2.0\",") != null);
        try std.testing.expectEqual(1, std.mem.count(u8, written.stdout, "\n"));
    }
}

test "bay tree --why finds a package with no manifest by the name it shows, and says when nothing is called that" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.tmp.dir.createDir(f.io, "upstream", .default_dir);
    try f.write("upstream", "api.h", "#define ANSWER 42\n");
    try f.package("lib", "lib", "0.1.0", try f.pin("headers", "upstream"), &.{}, "");
    try f.package("app", "app", "0.1.0", try f.pin("lib", "lib"), &.{}, "");
    const why = try f.bay("app", &.{ "tree", "--why", "headers" });
    try std.testing.expect(succeeded(why));
    try std.testing.expect(std.mem.startsWith(u8, why.stdout, "app -> lib 0.1.0 "));
    try std.testing.expect(std.mem.find(u8, why.stdout, " -> headers N-V-") != null);
    // As a document: each package once, what it takes by its id, and the name its pin gives one with
    // no manifest. The paths to one package are no document.
    const Tree = struct {
        form: u32,
        command: []const u8,
        package: []const u8,
        graphs: []const struct { needs: []const []const u8, develops: []const []const u8, packages: []const struct { id: []const u8, name: []const u8, version: ?[]const u8 = null, needs: []const []const u8 } },
    };
    const written = try f.bay("app", &.{ "tree", "--json" });
    try std.testing.expect(succeeded(written));
    const shown = try std.json.parseFromSliceLeaky(Tree, f.a, written.stdout, .{ .ignore_unknown_fields = true });
    try std.testing.expectEqual(1, shown.form);
    try std.testing.expectEqualStrings("tree", shown.command);
    try std.testing.expectEqualStrings("app", shown.package);
    try std.testing.expectEqual(1, shown.graphs.len);
    const packages = shown.graphs[0].packages;
    try std.testing.expectEqual(2, packages.len);
    try std.testing.expectEqual(1, shown.graphs[0].needs.len);
    try std.testing.expectEqualStrings(packages[0].id, shown.graphs[0].needs[0]);
    try std.testing.expectEqualStrings("lib", packages[0].name);
    try std.testing.expectEqualStrings("0.1.0", packages[0].version.?);
    try std.testing.expectEqual(1, packages[0].needs.len);
    try std.testing.expectEqualStrings(packages[1].id, packages[0].needs[0]);
    try std.testing.expectEqualStrings("headers", packages[1].name);
    try std.testing.expectEqual(null, packages[1].version);
    const refusal = try f.bay("app", &.{ "tree", "--why", "headers", "--json" });
    try std.testing.expect(!succeeded(refusal));
    try std.testing.expectEqualStrings("", refusal.stdout);
    try std.testing.expect(std.mem.find(u8, refusal.stderr, "bay tree --why has no result to write as JSON") != null);
    const none = try f.bay("app", &.{ "tree", "--why", "nosuch" });
    try std.testing.expect(succeeded(none));
    try std.testing.expectEqualStrings("", none.stdout);
    try std.testing.expect(std.mem.find(u8, none.stderr, "app builds with no nosuch") != null);
}

test "what a workspace's member is only developed with is no part of a package that ships with the member" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.package("checker", "checker", "0.1.0", "", &.{}, "");
    try f.package("lib", "lib", "0.1.0", "", &.{}, "");
    try f.write("lib", "build.zig.zon", try f.a.print(".{{ .name = .lib, .version = \"0.1.0\", .fingerprint = 0x{x}, .minimum_zig_version = \"" ++ fixture.zig_version ++ "\", .paths = .{{\"\"}}, .dependencies = .{{}}, .dev_dependencies = .{{ {s} }} }}\n", .{ fingerprint("lib"), try f.pin("checker", "checker") }));
    try f.package("app", "app", "0.1.0", ".lib = .{ .path = \"../lib\" },", &.{}, "");
    try f.write(".", "bay.work", ".{ .members = .{ \"app\", \"lib\" } }\n");
    for ([_][]const []const u8{ &.{"licenses"}, &.{"tree"} }) |command| {
        const said = try f.bay("app", command);
        try std.testing.expect(succeeded(said));
        try std.testing.expect(std.mem.find(u8, said.stdout, "lib 0.1.0") != null);
        try std.testing.expect(std.mem.find(u8, said.stdout, "checker") == null);
    }
    const why = try f.bay("app", &.{ "tree", "--why", "checker" });
    try std.testing.expect(std.mem.find(u8, why.stdout, "checker") == null);
    // In lib itself, its own tool is listed as its development's.
    const own = try f.bay("lib", &.{"tree"});
    try std.testing.expect(std.mem.find(u8, own.stdout, "lib (development)\n  checker 0.1.0") != null);
}
