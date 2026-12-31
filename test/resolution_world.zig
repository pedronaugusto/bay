//! What bay's end-to-end resolution, workspace and install tests share: the packages
//! they write (the diamond, a repository and its release lines, an image, a cloak with a
//! fix and a strict release) and the git they commit and pin them with. The tests are
//! three binaries, which a job runs side by side: resolution.zig, workspace.zig and
//! install.zig.
const std = @import("std");
const Io = std.Io;
const options = @import("options");

const fixture = @import("fixture.zig");
const Fixture = fixture.Fixture;
const succeeded = fixture.succeeded;

pub const shared = "pub const T = struct { x: u32 }; pub var count: u32 = 0;";
pub const using_a = "const c = @import(\"c\"); pub fn make() c.T { c.count += 1; return .{ .x = 1 }; } pub const seen = c.version;";
pub const using_b = "const c = @import(\"c\"); pub fn take(t: c.T) u32 { c.count += 1; return t.x + c.count; } pub const seen = c.version;";
pub const main_ab = "const std = @import(\"std\"); const a = @import(\"a\"); const b = @import(\"b\"); pub fn main() void { std.debug.print(\"a sees {s}, b sees {s}, total {d}\\n\", .{ a.seen, b.seen, b.take(a.make()) }); }";

/// c at 0.1.0 and 0.1.1; a pins the first, b the second.
pub fn diamond(f: *Fixture) !void {
    try f.package("c1", "c", "0.1.0", "", &.{}, "pub const version = \"0.1.0\"; " ++ shared);
    try f.package("c2", "c", "0.1.1", "", &.{}, "pub const version = \"0.1.1\"; " ++ shared);
    try f.package("a", "a", "0.1.0", try f.pin("c", "c1"), &.{"c"}, using_a);
    try f.package("b", "b", "0.1.0", try f.pin("c", "c2"), &.{"c"}, using_b);
}

/// As preflight pins Alpine's root file system lazily for its riscv64 machine: an
/// archive with no manifest that holds a symbolic link, which Windows makes only for
/// an account with SeCreateSymbolicLinkPrivilege.
pub fn writeImage(f: *Fixture, path: []const u8) !void {
    var file = try f.tmp.dir.createFile(f.io, path, .{});
    defer file.close(f.io);
    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(f.io, &buffer);
    var archive: std.tar.Writer = .{ .underlying_writer = &file_writer.interface };
    try archive.writeFileBytes("etc/os-release", "NAME=image\n", .{});
    try archive.writeLink("bin/sh", "busybox", .{});
    try archive.finishPedantically();
    try file_writer.interface.flush();
}

/// The image's files without its link, hashed: a pin no fetch can satisfy, failing on
/// the link where links cannot be made and on the hash where they can.
pub fn imageWithoutLink(f: *Fixture) ![]const u8 {
    try f.tmp.dir.createDirPath(f.io, "image/etc");
    try f.write("image", "etc/os-release", "NAME=image\n");
    const hashed = try std.process.run(f.a, f.io, .{ .argv = &.{ options.zig, "fetch", try std.Io.Dir.path.join(f.a, &.{ f.root, "image" }) }, .environ_map = &f.env });
    try std.testing.expect(succeeded(hashed));
    const hash = std.mem.trim(u8, hashed.stdout, "\r\n");
    try std.testing.expect(std.mem.startsWith(u8, hash, "N-V-"));
    return hash;
}

/// An application `app` whose development build takes a package `t`, whose build asks
/// for the image, pinned lazily at `image_hash`, only when told to. Neither `t` nor the
/// image is in Zig's cache, so bay must fetch `t` to read it. Returns `t`'s hash.
pub fn developedWithImage(f: *Fixture, image_hash: []const u8) ![]const u8 {
    // The image ships inside `t`, pinned by a path in it, as a URL a dependency's
    // manifest opens on every host.
    const image_pin = try f.a.print(".image = .{{ .url = \"file:image.tar\", .hash = \"{s}\", .lazy = true }},", .{image_hash});
    try f.package("t", "t", "0.1.0", image_pin, &.{}, "pub const t = true;");
    try writeImage(f, "t/image.tar");
    const t_build = try f.tmp.dir.readFileAlloc(f.io, "t/build.zig", f.a, .limited(1 << 20));
    const t_close = std.mem.findLast(u8, t_build, "}").?; // safe: the fixture's build function ends in a brace
    try f.write("t", "build.zig", try f.a.print("{s}    if (b.option(bool, \"image\", \"Build the machine image\") orelse false) _ = b.lazyDependency(\"image\", .{{}});\n}}\n", .{t_build[0..t_close]}));
    const t_hashed = try std.process.run(f.a, f.io, .{ .argv = &.{ options.zig, "fetch", try std.Io.Dir.path.join(f.a, &.{ f.root, "t" }) }, .environ_map = &f.env });
    try std.testing.expect(succeeded(t_hashed));
    const t_hash = std.mem.trim(u8, t_hashed.stdout, "\r\n");
    // `t` as a forge serves it: its files under one directory, which Zig's hash leaves out.
    var t_file = try f.tmp.dir.createFile(f.io, "t.tar", .{});
    var buffer: [4096]u8 = undefined;
    var t_writer = t_file.writer(f.io, &buffer);
    var t_archive: std.tar.Writer = .{ .underlying_writer = &t_writer.interface };
    try t_archive.setRoot("t");
    for ([_][]const u8{ "build.zig", "build.zig.zon", "src/root.zig", "image.tar" }) |name|
        try t_archive.writeFileBytes(name, try f.tmp.dir.readFileAlloc(f.io, try std.Io.Dir.path.join(f.a, &.{ "t", name }), f.a, .limited(1 << 16)), .{});
    try t_archive.finishPedantically();
    try t_writer.interface.flush();
    t_file.close(f.io);
    const packages = try std.Io.Dir.path.join(f.a, &.{ f.env.get("ZIG_GLOBAL_CACHE_DIR").?, "p" });
    for ([_][]const u8{ image_hash, t_hash }) |hash| {
        try Io.Dir.cwd().deleteTree(f.io, try std.Io.Dir.path.join(f.a, &.{ packages, hash }));
        try Io.Dir.cwd().deleteTree(f.io, try std.Io.Dir.path.join(f.a, &.{ packages, try f.a.print("{s}.tar.gz", .{hash}) }));
    }
    try f.application("app", "", &.{}, "pub fn main() void {}");
    const manifest = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 20));
    const close = std.mem.findLast(u8, manifest, "}").?; // safe: the fixture's manifest ends in a brace
    const t_pin = try f.a.print(".t = .{{ .url = \"{s}\", .hash = \"{s}\" }},", .{ try Fixture.fileUrl(f.a, try std.Io.Dir.path.join(f.a, &.{ f.root, "t.tar" })), t_hash });
    try f.write("app", "build.zig.zon", try f.a.print("{s}, .dev_dependencies = .{{ {s} }} }}\n", .{ std.mem.trimEnd(u8, manifest[0..close], " "), t_pin }));
    const build = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig", f.a, .limited(1 << 20));
    try f.write("app", "build.zig", try f.a.print("{s}pub fn dev(b: *std.Build, tools: type) void {{\n    _ = tools;\n    _ = b.dependency(\"t\", .{{}});\n    _ = b.step(\"tool\", \"\");\n}}\n", .{build}));
    return t_hash;
}

/// An application on the diamond whose manifest, before its last brace, is
/// returned, for a test to add a field to it.
pub fn overridden(f: *Fixture) ![]const u8 {
    try diamond(f);
    try f.application("app", try std.mem.concat(f.a, u8, &.{ try f.pin("a", "a"), try f.pin("b", "b") }), &.{ "a", "b" }, main_ab);
    const manifest = try f.tmp.dir.readFileAlloc(f.io, "app/build.zig.zon", f.a, .limited(1 << 20));
    const close = std.mem.findLast(u8, manifest, "}").?; // safe: the fixture's manifest ends in a brace
    return std.mem.trimEnd(u8, manifest[0..close], " ");
}

/// A git repository `lib` with release v0.1.0 tagged, an application `app` that
/// imports it, and the URL bay fetches it by; `expected` is the hash Zig gives the tree.
pub const Repository = struct { url: []const u8, expected: []const u8 };

pub fn gitRepository(f: *Fixture) !Repository {
    try f.package("lib", "lib", "0.1.0", "", &.{}, "pub const version = \"0.1.0\";");
    for ([_][]const []const u8{ &.{ "git", "init", "--quiet", "--initial-branch=main" }, &.{ "git", "add", "." }, &.{ "git", "commit", "--quiet", "-m", "0.1.0" }, &.{ "git", "tag", "v0.1.0" } }) |argv|
        try std.testing.expect(succeeded(try f.run("lib", argv)));
    // The same tree with no repository: what Zig hashes from a fetch over https.
    try f.package("plain", "lib", "0.1.0", "", &.{}, "pub const version = \"0.1.0\";");
    const expected = std.mem.trim(u8, (try f.run(".", &.{ options.zig, "fetch", try std.Io.Dir.path.join(f.a, &.{ f.root, "plain" }) })).stdout, "\r\n");
    try std.testing.expect(std.mem.startsWith(u8, expected, "lib-0.1.0-"));
    try f.application("app", "", &.{"lib"}, "const std = @import(\"std\"); pub fn main() void { std.debug.print(\"lib {s}\\n\", .{@import(\"lib\").version}); }");
    const url = try f.a.print("git+file://{s}{s}", .{ if (f.root[0] == '/') "" else "/", try std.mem.replaceOwned(u8, f.a, try std.Io.Dir.path.join(f.a, &.{ f.root, "lib" }), "\\", "/") });
    try std.testing.expect(succeeded(try f.bay("app", &.{ "add", try f.a.print("{s}#v0.1.0", .{url}) })));
    return .{ .url = url, .expected = expected };
}

/// Releases `versions` of `lib` in order, each tagged; `retracting` is what
/// the last of them retracts, an entry of its `.retracted`.
pub fn releaseLib(f: *Fixture, versions: []const []const u8, retracting: ?[]const u8) !void {
    var previous: []const u8 = "0.1.0";
    for (versions, 0..) |version, i| {
        try f.write("lib", "src/root.zig", try f.a.print("pub const version = \"{s}\";", .{version}));
        var text = try std.mem.replaceOwned(u8, f.a, try f.tmp.dir.readFileAlloc(f.io, "lib/build.zig.zon", f.a, .limited(1 << 16)), try f.a.print("\"{s}\"", .{previous}), try f.a.print("\"{s}\"", .{version}));
        if (i + 1 == versions.len) if (retracting) |withdrawn| {
            text = try std.mem.replaceOwned(u8, f.a, text, ".paths", try f.a.print(".retracted = .{{\"{s}\"}}, .paths", .{withdrawn}));
        };
        try f.write("lib", "build.zig.zon", text);
        for ([_][]const []const u8{ &.{ "git", "commit", "--quiet", "-am", version }, &.{ "git", "tag", try f.a.print("v{s}", .{version}) } }) |argv|
            try std.testing.expect(succeeded(try f.run("lib", argv)));
        previous = version;
    }
}

pub fn gitUrl(f: *Fixture, dir: []const u8) ![]const u8 {
    return f.a.print("git+file://{s}{s}", .{ if (f.root[0] == '/') "" else "/", try std.mem.replaceOwned(u8, f.a, try std.Io.Dir.path.join(f.a, &.{ f.root, dir }), "\\", "/") });
}

/// `version` of the package `name` committed and tagged in the git repository `dir`.
pub fn tagRelease(f: *Fixture, dir: []const u8, name: []const u8, version: []const u8, dependencies: []const u8) !void {
    try f.package(dir, name, version, dependencies, &.{}, "");
    for ([_][]const []const u8{ &.{ "git", "init", "--quiet", "--initial-branch=main" }, &.{ "git", "add", "." }, &.{ "git", "commit", "--quiet", "-m", version }, &.{ "git", "tag", try f.a.print("v{s}", .{version}) } }) |argv|
        try std.testing.expect(succeeded(try f.run(dir, argv)));
}

/// x and y, each released as 0.1.0 and 0.2.0, y pinning the x of its own version
/// (the same trees as plain directories, whose hashes y's manifests record).
pub fn pair(f: *Fixture) !void {
    for ([_][]const u8{ "0.1.0", "0.2.0" }) |version| {
        const plain = try f.a.print("x{s}", .{version});
        try f.package(plain, "x", version, "", &.{}, "");
        try tagRelease(f, "x", "x", version, "");
        try tagRelease(f, "y", "y", version, try f.pin("x", plain));
    }
}

pub fn manifestOf(f: *Fixture, dir: []const u8) ![]const u8 {
    return f.tmp.dir.readFileAlloc(f.io, try std.Io.Dir.path.join(f.a, &.{ dir, "build.zig.zon" }), f.a, .limited(1 << 16));
}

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
pub fn gate(f: *Fixture, dir: []const u8, version: []const u8, pins: []const u8) !void {
    try f.package(dir, "gate", version, pins, &.{}, "");
    try f.write(dir, "build.zig", gate_build);
    try f.write(dir, "src/main.zig", gate_main);
}

/// Adds `lists`, fields of a manifest, to the manifest of the package in `dir`, and `dev`, the body
/// of its `dev` function, to its build script.
pub fn develop(f: *Fixture, dir: []const u8, lists: []const u8, dev: []const u8) !void {
    const manifest = try manifestOf(f, dir);
    const close = std.mem.findLast(u8, manifest, "}").?; // safe: the fixture's manifest ends in a brace
    try f.write(dir, "build.zig.zon", try f.a.print("{s}, {s} }}\n", .{ std.mem.trimEnd(u8, manifest[0..close], " "), lists }));
    const build = try f.tmp.dir.readFileAlloc(f.io, try std.Io.Dir.path.join(f.a, &.{ dir, "build.zig" }), f.a, .limited(1 << 20));
    try f.write(dir, "build.zig", try f.a.print("{s}pub fn dev(b: *std.Build, tools: type) void {{\n{s}}}\n", .{ build, dev }));
}

/// The development of the application `app`: `both` runs its program and the gate.
pub const both =
    \\    const step = b.step("both", "Run the program and the gate");
    \\    step.dependOn(&b.addRunArtifact(b.dependency("app", .{}).artifact("app")).step);
    \\    step.dependOn(tools.gate.addGate(b));
    \\
;

/// Runs git in `dir`, which must succeed; its output trimmed.
pub fn git(f: *Fixture, dir: []const u8, args: []const []const u8) ![]const u8 {
    const result = try f.run(dir, try std.mem.concat(f.a, []const u8, &.{ &.{"git"}, args }));
    try std.testing.expect(succeeded(result));
    return std.mem.trim(u8, result.stdout, "\r\n");
}

/// Commits what `dir` holds now, tagged `tag` when given; its commit.
pub fn commitAll(f: *Fixture, dir: []const u8, message: []const u8, tag: ?[]const u8) ![]const u8 {
    _ = try git(f, dir, &.{ "add", "." });
    _ = try git(f, dir, &.{ "commit", "--quiet", "-m", message });
    if (tag) |name| _ = try git(f, dir, &.{ "tag", name });
    return git(f, dir, &.{ "rev-parse", "HEAD" });
}

/// The pin `bay add <url>` writes for `key`, made in a package of its own and given as one
/// dependency entry: `.key = .{ .url = ..., .hash = ... },`.
pub fn gitPin(f: *Fixture, key: []const u8, url: []const u8) ![]const u8 {
    const probe = try f.a.print("probe-{x}", .{std.hash.Wyhash.hash(0, url)});
    try f.application(probe, "", &.{}, "pub fn main() void {}");
    try std.testing.expect(succeeded(try f.bay(probe, &.{ "add", url })));
    const text = try manifestOf(f, probe);
    const entry = text[std.mem.find(u8, text, try f.a.print(".{s} = .{{", .{key})).?..];
    const field = struct {
        fn of(in: []const u8, name: []const u8) []const u8 {
            const start = std.mem.find(u8, in, name).? + name.len;
            return in[start..std.mem.findScalarPos(u8, in, start, '"').?];
        }
    }.of;
    return f.a.print(".{s} = .{{ .url = \"{s}\", .hash = \"{s}\" }},", .{ key, field(entry, ".url = \""), field(entry, ".hash = \"") });
}

/// cloak's history as it was: v0.22.2; a fix on a branch of it whose manifest
/// still says 0.22.2; v0.23.0 on main; and strict, v0.23.0 with the fix merged, whose
/// manifest says 0.23.0 as the tag's does. Its source says which version and whether the fix is in.
pub const Cloak = struct { url: []const u8, fix: []const u8, strict: []const u8 };

pub fn cloak(f: *Fixture) !Cloak {
    try f.package("cloak", "cloak", "0.22.2", "", &.{}, "pub const version = @import(\"version.zig\").text; pub const fix = @import(\"fix.zig\").text;");
    try f.write("cloak", "src/version.zig", "pub const text = \"0.22.2\";");
    try f.write("cloak", "src/fix.zig", "pub const text = \"without the fix\";");
    _ = try git(f, "cloak", &.{ "init", "--quiet", "--initial-branch=main" });
    _ = try commitAll(f, "cloak", "0.22.2", "v0.22.2");
    _ = try git(f, "cloak", &.{ "checkout", "--quiet", "-b", "fix" });
    try f.write("cloak", "src/fix.zig", "pub const text = \"with the fix\";");
    const fix = try commitAll(f, "cloak", "The fix", null);
    _ = try git(f, "cloak", &.{ "checkout", "--quiet", "main" });
    try f.write("cloak", "build.zig.zon", try std.mem.replaceOwned(u8, f.a, try manifestOf(f, "cloak"), "\"0.22.2\"", "\"0.23.0\""));
    try f.write("cloak", "src/version.zig", "pub const text = \"0.23.0\";");
    _ = try commitAll(f, "cloak", "0.23.0", "v0.23.0");
    _ = try git(f, "cloak", &.{ "checkout", "--quiet", "-b", "strict" });
    _ = try git(f, "cloak", &.{ "merge", "--quiet", "--no-edit", "fix" });
    const strict = try git(f, "cloak", &.{ "rev-parse", "HEAD" });
    return .{ .url = try gitUrl(f, "cloak"), .fix = fix, .strict = strict };
}
