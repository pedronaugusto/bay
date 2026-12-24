//! The development root: a package bay writes under `.zig-cache/bay`, whose
//! dependencies are the package itself, its dependencies, its dev dependencies and its tools,
//! and whose build runs the package's `pub fn dev(b: *std.Build, tools: type) void`.
//! Zig fetches, hashes and caches it like any other package.
const std = @import("std");
const airlock = @import("airlock");
const warp = @import("warp");
const intake = @import("intake.zig");
const manifest = @import("manifest.zig");
const select = @import("select.zig");

/// Where the development root lives, relative to the package.
pub const directory = ".zig-cache/bay";

/// The root's own package name: one no dependency can take, since a dependency
/// key is the package's name and `bay` reserves this one.
const root_name = "bay_development";

/// The root's `build.zig.zon`.
/// The package is a path dependency of the root, or, when something in the graph pins
/// it, that hash (`pinned`), which a fork turns into the working tree: a package
/// appears under one hash only. `tools` are its tools as this root reaches them, each by the
/// path of its copy from `directory` (`tool_graph.reached`).
pub fn manifestText(a: std.mem.Allocator, package: manifest.Manifest, pinned: ?select.Place.Remote, tools: []const manifest.Dependency) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.print(
        \\.{{
        \\    .name = .{s},
        \\    .version = "0.0.0",
        \\    .fingerprint = 0x{x},
        \\
    , .{ root_name, fingerprint(root_name, package.name) });
    if (package.minimum_zig_version) |version| try w.print("    .minimum_zig_version = \"{f}\",\n", .{std.zig.fmtString(version)});
    try w.print(
        \\    .paths = .{{""}},
        \\    .dependencies = .{{
        \\
    , .{});
    if (pinned) |remote|
        try w.print("        .{f} = .{{ .url = \"{f}\", .hash = \"{f}\" }},\n", .{ std.zig.fmtId(package.name), std.zig.fmtString(remote.url), std.zig.fmtString(remote.hash) })
    else
        try w.print("        .{f} = .{{ .path = \"../..\" }},\n", .{std.zig.fmtId(package.name)});
    // The package's own dependencies too, as Cargo gives a crate's tests its
    // dependencies: `dev` reaches a shipped one by name, and Zig shares it with
    // the package by hash. A name in both lists is one dependency, pinned once.
    for (package.normal) |dependency| {
        if (find(package.dev, dependency.name)) |dev| {
            if (!sameSource(dev.source, dependency.source)) return error.PinnedTwiceDifferently;
            continue;
        }
        try entry(w, dependency, package_from_root);
    }
    for ([_][]const manifest.Dependency{ package.dev, tools }, [_][]const u8{ package_from_root, "" }) |dependencies, from_root| for (dependencies) |dependency| {
        if (std.mem.eql(u8, dependency.name, package.name)) return error.NamedAsPackage;
        try entry(w, dependency, from_root);
    };
    try w.writeAll("    },\n}\n");
    return out.toOwnedSlice();
}

/// The way from the root to the package, two directories above it.
const package_from_root = "../../";

/// Writes one entry of the root's dependencies; a path is relative to the directory at
/// `from_root`, itself relative to the root (`manifest.parse` refuses an absolute one, as Zig does).
fn entry(w: *std.Io.Writer, dependency: manifest.Dependency, from_root: []const u8) !void {
    const lazy = if (dependency.lazy) ", .lazy = true" else "";
    switch (dependency.source) {
        .remote => |remote| try w.print("        .{f} = .{{ .url = \"{f}\", .hash = \"{f}\"{s} }},\n", .{ std.zig.fmtId(dependency.name), std.zig.fmtString(remote.url), std.zig.fmtString(remote.hash), lazy }),
        .path => |path| try w.print("        .{f} = .{{ .path = \"{s}{f}\"{s} }},\n", .{ std.zig.fmtId(dependency.name), from_root, manifest.portable(path), lazy }),
    }
}

fn find(dependencies: []const manifest.Dependency, name: []const u8) ?manifest.Dependency {
    for (dependencies) |dependency| if (std.mem.eql(u8, dependency.name, name)) return dependency;
    return null;
}

fn sameSource(x: manifest.Source, y: manifest.Source) bool {
    return switch (x) {
        .remote => |remote| y == .remote and std.mem.eql(u8, remote.hash, y.remote.hash),
        .path => |path| y == .path and std.mem.eql(u8, path, y.path),
    };
}

/// The root's `build.zig`: the build script of each dev dependency and each of `tools` as a
/// declaration of the `tools` it passes (analyzed only where `dev` uses it), then the call.
pub fn buildText(a: std.mem.Allocator, package: manifest.Manifest, tools: []const manifest.Dependency) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.writeAll(
        \\//! Written by bay from build.zig.zon; it is rewritten when the manifest changes.
        \\const std = @import("std");
        \\
    );
    for ([_][]const manifest.Dependency{ package.dev, tools }) |dependencies| for (dependencies) |dependency| {
        try w.print("pub const {f} = @import(\"{f}\");\n", .{ std.zig.fmtId(dependency.name), std.zig.fmtString(dependency.name) });
    };
    try w.print(
        \\const package = @import("{f}");
        \\
        \\pub fn build(b: *std.Build) void {{
        \\    if (!@hasDecl(package, "dev")) @compileError("build.zig has no `pub fn dev(b: *std.Build, tools: type) void`, which bay runs with the dev dependencies and the tools");
        \\    package.dev(b, @This());
        \\}}
        \\
    , .{std.zig.fmtString(package.name)});
    return out.toOwnedSlice();
}

/// A manifest of its own for a scratch package bay has Zig work in, named
/// `name`, with `dependencies` (each `.<key> = .{ ... },`) in it.
pub fn scratchManifest(a: std.mem.Allocator, name: []const u8, dependencies: []const u8) ![]u8 {
    return a.print(".{{ .name = .{s}, .version = \"0.0.0\", .fingerprint = 0x{x}, .paths = .{{\"\"}}, .dependencies = .{{ {s} }} }}\n", .{ name, fingerprint(name, name), dependencies });
}

/// A fingerprint Zig accepts for `name`: the checksum of the name above an id.
/// The id is derived from the package's name, so the root of one package keeps
/// one identity across runs and machines.
fn fingerprint(name: []const u8, package: []const u8) u64 {
    var id = std.hash.XxHash32.hash(0, package);
    if (id == 0 or id == std.math.maxInt(u32)) id = 1;
    return (@as(u64, warp.Crc32.hash(name)) << 32) | id;
}

/// Writes the root under `package_dir`, touching a file only when its text changes,
/// so an unchanged manifest leaves Zig's configure cache warm. Each file is put in place
/// whole, as another bay's Zig may be reading it; the caller holds the package's lock
/// (`resolve.lockCopies`), so two bays never write one from two manifests at once.
pub fn write(io: std.Io, a: std.mem.Allocator, package_dir: std.Io.Dir, package: manifest.Manifest, pinned: ?select.Place.Remote, tools: []const manifest.Dependency) !void {
    try package_dir.createDirPath(io, directory);
    var dir = try package_dir.openDir(io, directory, .{});
    defer dir.close(io);
    try writeIfChanged(io, a, dir, "build.zig.zon", try manifestText(a, package, pinned, tools));
    try writeIfChanged(io, a, dir, "build.zig", try buildText(a, package, tools));
}

fn writeIfChanged(io: std.Io, a: std.mem.Allocator, dir: std.Io.Dir, name: []const u8, text: []const u8) !void {
    if (intake.readFile(io, dir, name, a, .fromRaw(1 << 20))) |old_read| {
        const old = old_read.readForParse();
        if (std.mem.eql(u8, old, text)) return;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
    _ = try airlock.writeFile(io, dir, name, text, .{});
}

test "a development root written again leaves whole what another build has open" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const before: manifest.Manifest = .{ .name = "demo", .minimum_zig_version = "0.17.0", .normal = &.{}, .dev = &.{} };
    var after = before;
    after.dev = &.{.{ .name = "local", .source = .{ .path = "../local" } }};
    try write(io, a, tmp.dir, before, null, &.{});
    const opened = try tmp.dir.openFile(io, directory ++ "/build.zig.zon", .{});
    defer opened.close(io);
    try write(io, a, tmp.dir, after, null, &.{});
    var buffer: [256]u8 = undefined;
    var reader = opened.reader(io, &buffer);
    try std.testing.expectEqualStrings(try manifestText(a, before, null, &.{}), try reader.interface.allocRemaining(a, .limited(1 << 16)));
    try std.testing.expectEqualStrings(try manifestText(a, after, null, &.{}), try tmp.dir.readFileAlloc(io, directory ++ "/build.zig.zon", a, .limited(1 << 16)));
}

test "the root depends on the package and each dev dependency" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const package: manifest.Manifest = .{ .name = "demo", .minimum_zig_version = "0.17.0", .normal = &.{}, .dev = &.{
        .{ .name = "tool", .source = .{ .remote = .{ .url = "git+https://example.org/tool#v1", .hash = "tool-0.1.0-AAAA" } } },
        .{ .name = "local", .source = .{ .path = "../local" } },
    } };
    const text = try manifestText(a, package, null, &.{});
    const parsed = try manifest.parse(a, try a.dupeSentinel(u8, text, 0));
    try std.testing.expectEqualStrings(root_name, parsed.name);
    try std.testing.expect(std.mem.find(u8, text, ".demo = .{ .path = \"../..\" }") != null);
    try std.testing.expect(std.mem.find(u8, text, ".local = .{ .path = \"../../../local\" }") != null);
    try std.testing.expect(std.mem.find(u8, text, ".hash = \"tool-0.1.0-AAAA\"") != null);
    const build = try buildText(a, package, &.{});
    try std.testing.expect(std.mem.find(u8, build, "pub const tool = @import(\"tool\");") != null);
    try std.testing.expect(std.mem.find(u8, build, "const package = @import(\"demo\");") != null);
}

test "the fingerprint carries the checksum Zig checks" {
    const value = fingerprint(root_name, "demo");
    try std.testing.expectEqual(@as(u64, std.hash.Crc32.hash(root_name)), value >> 32);
    try std.testing.expectEqual(value, fingerprint(root_name, "demo"));
    try std.testing.expect(value != fingerprint(root_name, "other"));
}

test "the root reaches each tool by the path of its copy, lazy as it was, and passes its build script" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const package: manifest.Manifest = .{ .name = "demo", .minimum_zig_version = null, .normal = &.{}, .dev = &.{.{ .name = "lib", .source = .{ .path = "../lib" } }} };
    const copy = "tools" ++ std.Io.Dir.path.sep_str ++ "gate-0123456789abcdef" ++ std.Io.Dir.path.sep_str ++ "gate-0.2.0";
    const tools: []const manifest.Dependency = &.{
        .{ .name = "gate", .source = .{ .path = copy } },
        .{ .name = "fix-it", .source = .{ .path = "tools/fix/fix-0.1.0" }, .lazy = true },
    };
    const parsed = try manifest.parse(a, try a.dupeSentinel(u8, try manifestText(a, package, null, tools), 0));
    try std.testing.expectEqual(4, parsed.normal.len);
    try std.testing.expectEqualStrings("../../../lib", parsed.normal[1].source.path);
    try std.testing.expectEqualStrings("gate", parsed.normal[2].name);
    try std.testing.expectEqualStrings("tools/gate-0123456789abcdef/gate-0.2.0", parsed.normal[2].source.path);
    try std.testing.expect(!parsed.normal[2].lazy);
    try std.testing.expectEqualStrings("tools/fix/fix-0.1.0", parsed.normal[3].source.path);
    try std.testing.expect(parsed.normal[3].lazy);
    const build = try buildText(a, package, tools);
    for ([_][]const u8{ "pub const lib = @import(\"lib\");", "pub const gate = @import(\"gate\");", "pub const @\"fix-it\" = @import(\"fix-it\");" }) |line| {
        try std.testing.expect(std.mem.find(u8, build, line) != null);
    }
}

test "neither a dev dependency nor a tool can take the package's own name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const named: []const manifest.Dependency = &.{.{ .name = "demo", .source = .{ .path = "x" } }};
    const developed: manifest.Manifest = .{ .name = "demo", .minimum_zig_version = null, .normal = &.{}, .dev = named };
    try std.testing.expectError(error.NamedAsPackage, manifestText(arena.allocator(), developed, null, &.{}));
    const alone: manifest.Manifest = .{ .name = "demo", .minimum_zig_version = null, .normal = &.{}, .dev = &.{} };
    try std.testing.expectError(error.NamedAsPackage, manifestText(arena.allocator(), alone, null, named));
}

test "the root carries the package's own dependencies, a name in both lists once" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const shipped: manifest.Dependency = .{ .name = "fault", .source = .{ .remote = .{ .url = "git+https://example.org/fault#v1", .hash = "fault-0.1.0-AAAA" } }, .lazy = true };
    const package: manifest.Manifest = .{ .name = "demo", .minimum_zig_version = null, .normal = &.{ shipped, .{ .name = "core", .source = .{ .path = "../core" } } }, .dev = &.{shipped} };
    const text = try manifestText(a, package, null, &.{});
    try std.testing.expectEqual(1, std.mem.count(u8, text, ".fault = "));
    try std.testing.expect(std.mem.find(u8, text, ".hash = \"fault-0.1.0-AAAA\", .lazy = true") != null);
    try std.testing.expect(std.mem.find(u8, text, ".core = .{ .path = \"../../../core\" }") != null);
    const parsed = try manifest.parse(a, try a.dupeSentinel(u8, text, 0));
    try std.testing.expectEqual(3, parsed.normal.len);
    // One name pinned two ways is two dependencies under one name: refused.
    const other: manifest.Dependency = .{ .name = "fault", .source = .{ .remote = .{ .url = "git+https://example.org/fault#v2", .hash = "fault-0.2.0-BBBB" } } };
    const split: manifest.Manifest = .{ .name = "demo", .minimum_zig_version = null, .normal = &.{shipped}, .dev = &.{other} };
    try std.testing.expectError(error.PinnedTwiceDifferently, manifestText(a, split, null, &.{}));
}

test "a lazy dev dependency stays lazy in the root, so Zig fetches it only when a build asks" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const emulator: manifest.Dependency = .{ .name = "emulator", .source = .{ .remote = .{ .url = "git+https://example.org/emulator#v1", .hash = "emulator-1.0.0-AAAA" } }, .lazy = true };
    const package: manifest.Manifest = .{ .name = "demo", .minimum_zig_version = null, .normal = &.{}, .dev = &.{emulator} };
    const parsed = try manifest.parse(a, try a.dupeSentinel(u8, try manifestText(a, package, null, &.{}), 0));
    for (parsed.normal) |dependency| if (std.mem.eql(u8, dependency.name, "emulator")) return std.testing.expect(dependency.lazy);
    return error.TestExpectedEqual;
}
