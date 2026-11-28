//! bay end to end over real packages: the diamond Zig alone cannot build, a
//! tie the root decides, tidy (a nested sample's pins too), the package under
//! development linked by its own tools, a vendored project built with no cache
//! and no network, overrides, and a command run across a workspace in order.
//! Each test works in a directory of its own, with a Zig cache, HOME and data
//! directory of its own, and the Zig that builds bay, so nothing is downloaded.
const std = @import("std");
const Io = std.Io;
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
const writeImage = resolution_world.writeImage;
const imageWithoutLink = resolution_world.imageWithoutLink;
const developedWithImage = resolution_world.developedWithImage;
const overridden = resolution_world.overridden;
const gitRepository = resolution_world.gitRepository;
const releaseLib = resolution_world.releaseLib;
const gitUrl = resolution_world.gitUrl;
const tagRelease = resolution_world.tagRelease;
const pair = resolution_world.pair;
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
    // with the raise; the build stops as it configures, whatever its pins, as glint's did on a
    // panic in preflight's build helper.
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
    try f.write("work", "build.zig.zon", try f.a.print(".{{ .name = .c, .version = \"0.2.0\", .fingerprint = 0x{x}, .minimum_zig_version = \"0.17.0\", .paths = .{{\"\"}}, .dependencies = .{{}}, .dev_dependencies = .{{ {s} }} }}\n", .{ fingerprint("c"), try f.pin("a", "a") }));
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

test "a vendored package resolves and builds with its packages in no cache and no remote" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try diamond(&f);
    // A development tool too: the development build reads the same zig-pkg.
    try f.package("tl", "tl", "0.1.0", "", &.{}, "pub const tool = true;");
    const pins = try std.mem.concat(f.a, u8, &.{ try f.pin("a", "a"), try f.pin("b", "b") });
    try f.application("app", pins, &.{ "a", "b" }, main_ab);
    const manifest = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 20));
    const close = std.mem.findLast(u8, manifest, "}").?; // safe: the fixture's manifest ends in a brace
    try f.write("app", "build.zig.zon", try f.a.print("{s}, .dev_dependencies = .{{ {s} }} }}\n", .{ std.mem.trimEnd(u8, manifest[0..close], " "), try f.pin("tl", "tl") }));
    const build = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig", f.a, .limited(1 << 20));
    try f.write("app", "build.zig", try f.a.print("{s}pub fn dev(b: *std.Build, tools: type) void {{\n    _ = tools;\n    _ = b.step(\"tool\", \"\");\n}}\n", .{build}));
    try std.testing.expect(succeeded(try f.bay("app", &.{"vendor"})));
    try f.tmp.dir.deleteTree(f.io, "app/.zig-cache");
    // The cache keeps what Zig compiled, which is no package: each package vendored
    // is taken out of it, extracted or archived.
    const packages = try std.fs.path.join(f.a, &.{ f.env.get("ZIG_GLOBAL_CACHE_DIR").?, "p" });
    var vendored = try f.tmp.dir.openDir(f.io, "app/zig-pkg", .{ .iterate = true });
    defer vendored.close(f.io);
    var count: usize = 0;
    var entries = vendored.iterate();
    while (try entries.next(f.io)) |entry| {
        count += 1;
        try Io.Dir.cwd().deleteTree(f.io, try std.fs.path.join(f.a, &.{ packages, entry.name }));
        try Io.Dir.cwd().deleteTree(f.io, try std.fs.path.join(f.a, &.{ packages, try f.a.print("{s}.tar.gz", .{entry.name}) }));
    }
    try std.testing.expect(count >= 3);
    // No remote: the fixtures' URLs are files that are no longer there.
    for ([_][]const u8{ "a", "b", "c1", "c2", "tl" }) |dir| try f.tmp.dir.deleteTree(f.io, dir);
    const built = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "total 3") != null);
    // The development build, with its tool, configures from zig-pkg alone.
    try std.testing.expect(succeeded(try f.bay("app", &.{ "dev", "-l" })));
}

test "a package archived under one top directory, with a package nested by path, is fetched as Zig builds it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    // As a forge serves a commit: the package's files under one directory, here `t-1.0`,
    // with a package of its own inside taken by a relative path, as ghostty takes its pkg/.
    try f.package("t-1.0/sub", "sub", "0.1.0", "", &.{}, "pub const n = 1;");
    try f.package("t-1.0", "t", "1.0.0", ".sub = .{ .path = \"sub\" },", &.{"sub"}, "pub const version = \"1.0.0\"; pub const n = @import(\"sub\").n;");
    var archive_file = try f.tmp.dir.createFile(f.io, "t.tar", .{});
    var buffer: [4096]u8 = undefined;
    var file_writer = archive_file.writer(f.io, &buffer);
    var archive: std.tar.Writer = .{ .underlying_writer = &file_writer.interface };
    try archive.setRoot("t-1.0");
    for ([_][]const u8{ "build.zig", "build.zig.zon", "src/root.zig", "sub/build.zig", "sub/build.zig.zon", "sub/src/root.zig" }) |name| {
        try archive.writeFileBytes(name, try f.tmp.dir.readFileAlloc(f.io, try std.fs.path.join(f.a, &.{ "t-1.0", name }), f.a, .limited(1 << 16)), .{});
    }
    try archive.finishPedantically();
    try file_writer.interface.flush();
    archive_file.close(f.io);
    // The hash Zig gives the package is its files', the directory's as the archive's.
    // Taken in the tests' cache, whose build runner is built already (a cache of its
    // own builds it again, past the watchdog on a hosted runner); the package is then
    // taken out of the cache, so bay fetches it.
    const hashed = try std.process.run(f.a, f.io, .{ .argv = &.{ options.zig, "fetch", try std.fs.path.join(f.a, &.{ f.root, "t-1.0" }) }, .environ_map = &f.env });
    try std.testing.expect(succeeded(hashed));
    const hash = std.mem.trim(u8, hashed.stdout, "\r\n");
    const packages = try std.fs.path.join(f.a, &.{ f.env.get("ZIG_GLOBAL_CACHE_DIR").?, "p" });
    try Io.Dir.cwd().deleteTree(f.io, try std.fs.path.join(f.a, &.{ packages, hash }));
    try Io.Dir.cwd().deleteTree(f.io, try std.fs.path.join(f.a, &.{ packages, try f.a.print("{s}.tar.gz", .{hash}) }));
    const pin = try f.a.print(".t = .{{ .url = \"{s}\", .hash = \"{s}\" }},", .{ try Fixture.fileUrl(f.a, try std.fs.path.join(f.a, &.{ f.root, "t.tar" })), hash });
    try f.application("app", pin, &.{"t"}, "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"t {s}\\n\", .{@import(\"t\").version}); }");
    const built = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "t 1.0.0") != null);
}

test "a lazy pin with no manifest is not fetched to resolve, as it pins nothing to select" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    // Files with no build.zig.zon, as a machine image is (preflight pins Alpine's root
    // file system lazily for its riscv64 machine): Zig names such a hash N-V-. Its archive
    // is gone and so is Zig's copy, so a fetch fails; a build that never asks for it must
    // not need it. Before, resolution fetched every pin it reached, so any host that could
    // not unpack such an archive (Windows refuses its symlinks without the privilege)
    // could build nothing that reached it.
    try f.tmp.dir.createDirPath(f.io, "image/etc");
    try f.write("image", "etc/os-release", "NAME=image\n");
    const hashed = try std.process.run(f.a, f.io, .{ .argv = &.{ options.zig, "fetch", try std.fs.path.join(f.a, &.{ f.root, "image" }) }, .environ_map = &f.env });
    try std.testing.expect(succeeded(hashed));
    const hash = std.mem.trim(u8, hashed.stdout, "\r\n");
    try std.testing.expect(std.mem.startsWith(u8, hash, "N-V-"));
    const packages = try std.fs.path.join(f.a, &.{ f.env.get("ZIG_GLOBAL_CACHE_DIR").?, "p" });
    try Io.Dir.cwd().deleteTree(f.io, try std.fs.path.join(f.a, &.{ packages, hash }));
    try Io.Dir.cwd().deleteTree(f.io, try std.fs.path.join(f.a, &.{ packages, try f.a.print("{s}.tar.gz", .{hash}) }));
    const pin = try f.a.print(".image = .{{ .url = \"{s}\", .hash = \"{s}\", .lazy = true }},", .{ try Fixture.fileUrl(f.a, try std.fs.path.join(f.a, &.{ f.root, "image.tar.gz" })), hash });
    try f.application("app", pin, &.{}, "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"built without the image\\n\", .{}); }");
    const built = try f.bay("app", &.{ "build", "run" });
    if (!succeeded(built)) std.debug.print("{s}\n", .{built.stderr});
    try std.testing.expect(succeeded(built));
    try std.testing.expect(std.mem.find(u8, built.stderr, "built without the image") != null);
}

test "an upstream with no manifest is known by its key and tag: outdated compares its tags, licenses and tree name it, audit says what it cannot read" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    // Headers in a repository with no build.zig.zon, released by tag, as a C library is.
    // Before, Zig's hash alone named it (`N-V-…`), and outdated said every package was at
    // its newest release.
    try f.tmp.dir.createDirPath(f.io, "headers/include");
    try f.write("headers", "include/h.h", "#define H 1\n");
    try f.write("headers", "LICENSE", "MIT License\n\nPermission is hereby granted, free of charge, to any person obtaining a copy\nof this software\n");
    for ([_][]const []const u8{ &.{ "git", "init", "--quiet", "--initial-branch=main" }, &.{ "git", "add", "." }, &.{ "git", "commit", "--quiet", "-m", "1.0.0" }, &.{ "git", "tag", "v1.0.0" } }) |argv|
        try std.testing.expect(succeeded(try f.run("headers", argv)));
    // Files whose URL names no tag: what bay cannot compare it names.
    try f.tmp.dir.createDirPath(f.io, "blob");
    try f.write("blob", "data.txt", "blob\n");
    try f.application("app", try f.pin("blob", "blob"), &.{}, "pub fn main() void {}");
    const url = try f.a.print("git+file://{s}{s}", .{ if (f.root[0] == '/') "" else "/", try std.mem.replaceOwned(u8, f.a, try std.fs.path.join(f.a, &.{ f.root, "headers" }), "\\", "/") });
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", "--name", "headers", try f.a.print("{s}#v1.0.0", .{url}) })));
    // A release after it, and a pre-release, which is none.
    for ([_][]const u8{ "v1.1.0", "v1.2.0-rc1" }) |tag| {
        try f.write("headers", "include/h.h", try f.a.print("#define H \"{s}\"\n", .{tag}));
        for ([_][]const []const u8{ &.{ "git", "commit", "--quiet", "-am", tag }, &.{ "git", "tag", tag } }) |argv|
            try std.testing.expect(succeeded(try f.run("headers", argv)));
    }
    const outdated = try f.bay("app", &.{"outdated"});
    try std.testing.expect(succeeded(outdated));
    try std.testing.expect(std.mem.find(u8, outdated.stdout, "headers v1.0.0 -> v1.1.0 (an upstream with no manifest)") != null);
    // A series retrofit applies over it, kept in patches/<key>: outdated counts it.
    try f.tmp.dir.createDirPath(f.io, "app/patches/headers");
    for ([_][]const u8{ "0001-a.patch", "0002-b.patch" }) |name| try f.write("app/patches/headers", name, "--- a/include/h.h\n+++ b/include/h.h\n");
    try std.testing.expect(std.mem.find(u8, (try f.bay("app", &.{"outdated"})).stdout, "headers v1.0.0 + 2 patches -> v1.1.0 (an upstream with no manifest; retrofit applies its patches to the new tag only if each still applies exactly)") != null);
    try std.testing.expect(std.mem.find(u8, outdated.stderr, "not checked: blob (its URL names no tag)") != null);
    try std.testing.expect(std.mem.find(u8, outdated.stderr, "every package is at its newest release") == null);
    const licenses = try f.bay("app", &.{"licenses"});
    try std.testing.expect(succeeded(licenses));
    try std.testing.expect(std.mem.find(u8, licenses.stdout, "headers v1.0.0  MIT\n") != null);
    try std.testing.expect(std.mem.find(u8, licenses.stdout, "blob  no license found\n") != null);
    try std.testing.expect(std.mem.find(u8, licenses.stdout, "N-V-") == null);
    const tree = try f.bay("app", &.{"tree"});
    try std.testing.expect(succeeded(tree));
    try std.testing.expect(std.mem.find(u8, tree.stdout, "  headers v1.0.0 N-V-") != null);
    // Neither is on GitHub, whose advisories bay reads, and one has no version to match.
    const audit = try f.bay("app", &.{"audit"});
    try std.testing.expect(succeeded(audit));
    try std.testing.expect(std.mem.find(u8, audit.stderr, "not read for headers") != null);
    try std.testing.expect(std.mem.find(u8, audit.stderr, "no version to match advisories against: blob (its URL names no tag)") != null);
}

test "a dependency's lazy pin with no manifest is never fetched: the development build configures, fetches and vendors without it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    // A host whose builds never ask for the image must never unpack it; its pin fails
    // every fetch, so one would show.
    const image_hash = try imageWithoutLink(&f);
    const t_hash = try developedWithImage(&f, image_hash);
    try std.testing.expect(succeeded(try f.bay("app", &.{ "dev", "-l" })));
    try std.testing.expect(succeeded(try f.bay("app", &.{"fetch"})));
    try std.testing.expect(succeeded(try f.bay("app", &.{"vendor"})));
    // What the builds take is vendored, `t` among it; the image they never ask for is not.
    try f.tmp.dir.access(f.io, try std.fs.path.join(f.a, &.{ "app", "zig-pkg", t_hash }), .{});
    try std.testing.expectError(error.FileNotFound, f.tmp.dir.access(f.io, try std.fs.path.join(f.a, &.{ "app", "zig-pkg", image_hash }), .{}));
}

test "bay vendor --all-hosts vendors what a build on any host may ask for, or refuses by name a link this account may not make" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    // Where this account can make the image's link, Zig hashes it and every host's bundle
    // holds it; where it cannot, nothing can unpack the image here, and its pin is one
    // no fetch satisfies.
    try writeImage(&f, "image.tar");
    const probed = try std.process.run(f.a, f.io, .{ .argv = &.{ options.zig, "fetch", try std.fs.path.join(f.a, &.{ f.root, "image.tar" }) }, .environ_map = &f.env });
    const links = succeeded(probed);
    if (!links) try std.testing.expect(std.mem.find(u8, probed.stderr, "unable to create symlink from 'bin/sh' to 'busybox': PermissionDenied") != null);
    const image_hash = if (links) std.mem.trim(u8, probed.stdout, "\r\n") else try imageWithoutLink(&f);
    const t_hash = try developedWithImage(&f, image_hash);
    // This host's packages: `t`, and not the image its builds never ask for.
    const this_host = try f.bay("app", &.{"vendor"});
    if (!succeeded(this_host)) std.debug.print("{s}\n", .{this_host.stderr});
    try std.testing.expect(succeeded(this_host));
    try f.tmp.dir.access(f.io, try std.fs.path.join(f.a, &.{ "app", "zig-pkg", t_hash }), .{});
    try std.testing.expectError(error.FileNotFound, f.tmp.dir.access(f.io, try std.fs.path.join(f.a, &.{ "app", "zig-pkg", image_hash }), .{}));
    const all_hosts = try f.bay("app", &.{ "vendor", "--all-hosts" });
    if (links) {
        if (!succeeded(all_hosts)) std.debug.print("{s}\n", .{all_hosts.stderr});
        try std.testing.expect(succeeded(all_hosts));
        try f.tmp.dir.access(f.io, try std.fs.path.join(f.a, &.{ "app", "zig-pkg", image_hash }), .{});
    } else {
        // Refused by the package's name and the link's, with the right it needs, and not
        // buried under Zig's note for every link.
        try std.testing.expect(!succeeded(all_hosts));
        try std.testing.expect(std.mem.find(u8, all_hosts.stderr, "t, with every package below it, lazy ones included, holds a link this account may not make, from 'bin/sh' to 'busybox'") != null);
        try std.testing.expect(std.mem.find(u8, all_hosts.stderr, "SeCreateSymbolicLinkPrivilege") != null);
        try std.testing.expect(std.mem.find(u8, all_hosts.stderr, "unable to create symlink") == null);
    }
}

test "an override with a directory builds the local checkout wherever the graph pins the package" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const manifest = try overridden(&f);
    try f.package("local", "c", "0.1.1", "", &.{}, "pub const version = \"local\"; " ++ shared);
    try f.write("app", "build.zig.zon", try f.a.print("{s}, .overrides = .{{ .c = .{{ .path = \"../local\" }} }} }}\n", .{manifest}));
    const local = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(local));
    try std.testing.expect(std.mem.find(u8, local.stderr, "a sees local, b sees local") != null);
}

test "an override with a revision builds it, below what the graph pins, because the package says so" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const manifest = try overridden(&f);
    try f.write("app", "build.zig.zon", try f.a.print("{s}, .overrides = .{{ {s} }} }}\n", .{ manifest, try f.pin("c", "c1") }));
    const older = try f.bay("app", &.{ "build", "run" });
    try std.testing.expect(succeeded(older));
    try std.testing.expect(std.mem.find(u8, older.stderr, "a sees 0.1.0, b sees 0.1.0") != null);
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
    // A ring of members that ship with each other cannot be ordered.
    try f.package("a", "a", "0.1.0", ".top = .{ .path = \"../top\" },", &.{}, "");
    try std.testing.expect(std.mem.find(u8, (try f.bay(".", &.{ "--workspace", "build" })).stderr, "depend on each other") != null);
}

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

test "a repository's release line is followed by update, a new line and a retracted version are named" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const repository = try gitRepository(&f);
    // A release on the line is taken by update, unless the newest release retracts it;
    // a new line is not taken.
    try releaseLib(&f, &.{ "0.1.1", "0.1.2", "0.2.0" }, "0.1.2");
    try std.testing.expect(succeeded(try f.bay("app", &.{"update"})));
    try std.testing.expect(std.mem.find(u8, try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 16)), "?ref=v0.1.1#") != null);
    const outdated = try f.bay("app", &.{"outdated"});
    try std.testing.expect(succeeded(outdated));
    try std.testing.expect(std.mem.find(u8, outdated.stdout, "lib 0.1.1 -> 0.2.0 (tag v0.2.0, a new line)") != null);
    // A version the newest release retracts is said to be, once a build uses it.
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", try f.a.print("{s}#v0.1.2", .{repository.url}) })));
    try std.testing.expect(std.mem.find(u8, (try f.bay("app", &.{"outdated"})).stdout, "lib 0.1.2 is retracted by its release 0.2.0") != null);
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

test "a package fetched with git is fetched again when Zig's copy of it is gone" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    const repository = try gitRepository(&f);
    const hash = repository.expected;
    const packages = try std.fs.path.join(f.a, &.{ f.env.get("ZIG_GLOBAL_CACHE_DIR").?, "p" });
    // With the package gone from Zig's cache, a step fetches it with git again:
    // bay resolves and fetches before Zig lists the steps.
    try Io.Dir.cwd().deleteTree(f.io, try std.fs.path.join(f.a, &.{ packages, hash }));
    try Io.Dir.cwd().deleteTree(f.io, try std.fs.path.join(f.a, &.{ packages, try f.a.print("{s}.tar.gz", .{hash}) }));
    try f.tmp.dir.deleteTree(f.io, "app/.zig-cache");
    try f.tmp.dir.deleteTree(f.io, "app/zig-pkg");
    try std.testing.expect(std.mem.find(u8, (try f.bay("app", &.{"run"})).stderr, "lib 0.1.0") != null);
    // Zig's copies gone and bay's own kept, as a CI that caches only .zig-cache has it:
    // bay puts the package back where Zig looks.
    try Io.Dir.cwd().deleteTree(f.io, try std.fs.path.join(f.a, &.{ packages, hash }));
    try Io.Dir.cwd().deleteTree(f.io, try std.fs.path.join(f.a, &.{ packages, try f.a.print("{s}.tar.gz", .{hash}) }));
    try f.tmp.dir.deleteTree(f.io, "app/zig-pkg");
    try std.testing.expect(std.mem.find(u8, (try f.bay("app", &.{ "build", "run" })).stderr, "lib 0.1.0") != null);
}
