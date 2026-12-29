//! A NuGet package's author signature, checked by cloak's `cloak-nuget-check` (docs/design.md,
//! Prebuilt pins): bay carries no CMS and no trust store of its own. The pin names its root by the root
//! certificate's URL and SHA-256; the certificate is fetched and kept by its digest, as an
//! archive is. The tool is built from the cloak bay pins, as bay pins Zig, with the Zig bay
//! manages, once, and kept by the cloak it was built from; a project that lists cloak among its
//! own dependencies or tools has its cloak's tool instead (`chosen`).
const std = @import("std");
const builtin = @import("builtin");
const airlock = @import("airlock");
const intake = @import("intake.zig");
const network = @import("network.zig");
const Io = std.Io;
const manifest = @import("manifest.zig");
const archive = @import("archive.zig");
const download = @import("download.zig");
const dirs = @import("dirs.zig");
const say = @import("say.zig");
const toolchain = @import("toolchain.zig");
const git = @import("git.zig");

pub const Context = struct {
    io: Io,
    a: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    /// The Zig the project builds with: the one a project's own cloak is built with.
    zig: []const u8,
    /// The project's own cloak (`chosen`), or null for bay's.
    cloak: ?Cloak = null,
};

/// A cloak the check is built from.
pub const Cloak = union(enum) {
    /// Fetched by Zig, held to its hash, built once and kept by it.
    remote: struct { url: []const u8, hash: []const u8 },
    /// A checkout, built from where it is each time it is wanted.
    path: []const u8,
};

/// The cloak bay pins, as it pins Zig: a release tag.
pub const pinned = .{
    .url = "git+https://github.com/pedronaugusto/cloak?ref=v0.24.0#a0b34b03d526e9b7739894aff194b1af541abf57",
    .hash = "cloak-0.24.0-9onwcVkDgADwDy1z5MhCNzwxv2W0AlBTKU8sT_evuCYs",
    .zig = "0.17.0",
};

/// The project's own cloak, which wins over bay's: the one named `cloak` in its `.tools`, its
/// `.dev_dependencies` or, failing both, its `.dependencies`; a path is resolved from
/// `directory`, the project's. Null: bay's.
pub fn chosen(a: std.mem.Allocator, project: manifest.Manifest, directory: []const u8) !?Cloak {
    for (project.lists(&.{ .tool, .dev, .normal })) |list| for (list) |dependency| {
        if (!std.mem.eql(u8, dependency.name, "cloak")) continue;
        return switch (dependency.source) {
            .remote => |remote| .{ .remote = .{ .url = remote.url, .hash = remote.hash } },
            .path => |path| .{ .path = try std.Io.Dir.path.resolveAlloc(a, &.{ directory, path }) },
        };
    };
    return null;
}

/// The tool's name in cloak's build.
const tool_name = "cloak-nuget-check";

/// How the names of the programs a build installs for `os` on `arch` end: `.exe` on Windows,
/// which runs no other.
fn programEnding(os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch) []const u8 {
    return os.exeFileExt(arch);
}

/// The ending on this host, where the tool is built and run.
const program_ending = programEnding(builtin.target.os.tag, builtin.target.cpu.arch);

/// The largest root certificate fetched.
const largest_root = 64 * 1024;

/// Checks the package at `package` (an archive downloaded and held to its digest) against the
/// author signature it carries and the root `root` names. Fails, saying why, otherwise. When
/// `pinning`, the root is downloaded from its URL whatever bay keeps, so a pin never names a
/// URL that does not serve its root.
pub fn check(c: Context, client: *download.Client, package: []const u8, url: []const u8, root: manifest.NugetRoot, pinning: bool) !void {
    const io = c.io;
    const root_path = try rootFile(c, client, root, pinning);
    const tool = try toolPath(c);
    const hex = std.fmt.bytesToHex(root.sha256, .lower);
    const result = intake.run(c.a, io, .{
        .argv = &.{ tool, "--root", root_path, "--root-sha256", &hex, package },
        .environ_map = try network.withoutTokens(c.a, c.environ),
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch |err| try say.fail(io, "could not run {s}: {t}", .{ tool, err });
    if (result.term == .exited and result.term.exited == 0) return;
    try say.relay(io, result.stderr.readForParse());
    try say.fail(io, "{s}: its author's signature does not hold to the root its pin names ({s})", .{ url, root.url });
}

/// The root certificate, kept by its SHA-256 in bay's data directory: fetched once (and always
/// when `fresh`), held to its digest every time, and written whole and synced under a name of its
/// own before it is given that one, so bays that fetch it at once write no file of each other's.
fn rootFile(c: Context, client: *download.Client, root: manifest.NugetRoot, fresh: bool) ![]const u8 {
    const io = c.io;
    const a = c.a;
    const kept = try std.Io.Dir.path.join(a, &.{ try dirs.data(io, a, c.environ), "prebuilt", "roots" });
    try Io.Dir.cwd().createDirPath(io, kept);
    const path = try std.Io.Dir.path.join(a, &.{ kept, try a.print("{x}.der", .{&root.sha256}) });
    if (!fresh) if (intake.readFile(io, Io.Dir.cwd(), path, a, .fromRaw(largest_root))) |kept_root_read| {
        const kept_root = kept_root_read.readForParse();
        if (holds(kept_root, root.sha256)) return path;
    } else |err| switch (err) {
        // None kept yet: downloaded below.
        error.FileNotFound => {},
        else => try say.note(io, "the kept root {s} could not be read ({t}): downloading it again", .{ path, err }),
    };
    try say.note(io, "downloading {s}", .{root.url});
    const bytes = download.getAlloc(client, a, root.url, .{ .limit = largest_root }) catch |err| try say.fail(io, "could not download the root {s}: {t}", .{ root.url, err });
    if (!holds(bytes, root.sha256)) try say.fail(io, "{s} is not the root its pin names: its SHA-256 differs", .{root.url});
    _ = try airlock.writeFile(io, .cwd(), path, bytes, .{});
    return path;
}

fn holds(bytes: []const u8, sha256: [32]u8) bool {
    var actual: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &actual, .{});
    return std.mem.eql(u8, &actual, &sha256);
}

/// Zig's fetch of the cloak at `url`, where git could not bring it: held to `hash`.
fn fetchedByZig(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, zig: []const u8, url: []const u8, hash: []const u8) !void {
    // Stopped at its deadline and tried again: a fetch whose connection went silent would wait for good.
    const settings: network.Settings = try .read(io, environ);
    try settings.reach(io, url);
    try settings.leave(io, a, url);
    const tries = settings.tries();
    const fetched = intake.runTries(a, io, .{ .argv = &.{ zig, "fetch", url }, .environ_map = try network.withoutTokens(a, environ), .stdout_limit = .limited(1024), .stderr_limit = .limited(16 * 1024) }, &tries) catch |err| switch (err) {
        error.Timeout => try say.fail(io, "{s} fetch {s} did not finish within {f}, the last of {d} tries", .{ zig, url, tries[tries.len - 1], tries.len }),
        else => try say.fail(io, "could not run {s} fetch: {t}", .{ zig, err }),
    };
    if (fetched.term != .exited or fetched.term.exited != 0) {
        try say.relay(io, fetched.stderr.readForParse());
        try say.fail(io, "{s} fetch refused {s}", .{ zig, url });
    }
    if (!std.mem.eql(u8, std.mem.trim(u8, fetched.stdout.readForParse(), " \n"), hash)) try say.fail(io, "{s} is not the cloak pinned as {s}: it hashes to {s}", .{ url, hash, fetched.stdout.readForParse() });
}

/// The tool: from the project's own cloak when it lists one, else from bay's; a fetched one
/// built the first time it is wanted and kept by its hash, a checkout's built each time, from
/// what it holds now, and kept by its path (`checkoutTool`).
fn toolPath(c: Context) ![]const u8 {
    const io = c.io;
    const a = c.a;
    const tools = try std.Io.Dir.path.join(a, &.{ try dirs.data(io, a, c.environ), "tools" });
    try Io.Dir.cwd().createDirPath(io, tools);
    const remote: struct { url: []const u8, hash: []const u8, zig: []const u8 } = switch (c.cloak orelse Cloak{ .remote = .{ .url = pinned.url, .hash = pinned.hash } }) {
        .path => |path| {
            const lock = try alone(io, a, tools);
            defer lock.close(io);
            return build(c, tools, path, c.zig, try checkoutTool(a, tools, path));
        },
        .remote => |r| .{ .url = r.url, .hash = r.hash, .zig = if (c.cloak == null) try toolchain.path(io, a, c.environ, pinned.zig) else c.zig },
    };
    const tool = try std.Io.Dir.path.join(a, &.{ tools, try a.print("{s}-{s}{s}", .{ tool_name, remote.hash, program_ending }) });
    if (try exists(io, tool)) return tool;
    // Another bay building waits here, then finds that build's tool.
    const lock = try alone(io, a, tools);
    defer lock.close(io);
    if (try exists(io, tool)) return tool;
    try say.note(io, "building {s} from cloak {s}, once", .{ tool_name, remote.hash });
    const scratch = try std.Io.Dir.path.join(a, &.{ tools, "fetch" });
    if (try git.bring(io, a, c.environ, try toolchain.globalCache(io, a, remote.zig), scratch, remote.url, remote.hash) != .placed) try fetchedByZig(io, a, c.environ, remote.zig, remote.url, remote.hash);
    // The package as Zig keeps it, unpacked as bay unpacks an archive (its one top directory
    // the tree), and built there.
    const tarball = try std.Io.Dir.path.join(a, &.{ try toolchain.globalCache(io, a, remote.zig), "p", try a.print("{s}.tar.gz", .{remote.hash}) });
    const work = try std.Io.Dir.path.join(a, &.{ tools, "build" });
    try Io.Dir.cwd().deleteTree(io, work);
    return cleared(io, work, unpackAndBuild(c, tools, tarball, work, remote.zig, tool));
}

/// The lock of the one build at a time in `tools`, whose scratch every build there fills.
fn alone(io: Io, a: std.mem.Allocator, tools: []const u8) !Io.File {
    return Io.Dir.cwd().createFile(io, try std.Io.Dir.path.join(a, &.{ tools, "build.lock" }), .{ .lock = .exclusive });
}

/// Where the tool of the cloak checked out at `path` is kept in `tools`: by a digest of the
/// path, so a project's check is of its own checkout, never of another project's.
fn checkoutTool(a: std.mem.Allocator, tools: []const u8, path: []const u8) ![]const u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(path, &digest, .{});
    return std.Io.Dir.path.join(a, &.{ tools, try a.print("{s}-checkout-{x}{s}", .{ tool_name, digest[0..8], program_ending }) });
}

/// The cloak in `tarball` unpacked under `work` and built into `tool`.
fn unpackAndBuild(c: Context, tools: []const u8, tarball: []const u8, work: []const u8, zig: []const u8, tool: []const u8) ![]const u8 {
    const tree = try std.Io.Dir.path.join(c.a, &.{ work, "tree" });
    var diagnostic: archive.Diagnostic = .{};
    archive.unpack(c.io, c.a, .{ .path = tarball, .format = .tar_gzip }, tree, 1 << 30, &diagnostic) catch |err|
        try say.fail(c.io, "could not unpack cloak ({s}): {t}", .{ tarball, err });
    return build(c, tools, tree, zig, tool);
}

/// `result`, once the scratch at `path` that made it is removed, however it ended: a scratch
/// that cannot be removed is said and left for the next build, which removes it first.
fn cleared(io: Io, path: []const u8, result: anytype) @TypeOf(result) {
    Io.Dir.cwd().deleteTree(io, path) catch |err| try say.note(io, "{s} is left behind: {t}", .{ path, err });
    return result;
}

/// cloak's tool built from the cloak at `source` with `zig`, put at `tool`.
fn build(c: Context, tools: []const u8, source: []const u8, zig: []const u8, tool: []const u8) ![]const u8 {
    const prefix = try std.Io.Dir.path.join(c.a, &.{ tools, "build-out" });
    try Io.Dir.cwd().deleteTree(c.io, prefix);
    return cleared(c.io, prefix, buildInto(c, prefix, source, zig, tool));
}

/// `build`, its output under `prefix`.
fn buildInto(c: Context, prefix: []const u8, source: []const u8, zig: []const u8, tool: []const u8) ![]const u8 {
    const io = c.io;
    const a = c.a;
    const built = intake.run(a, io, .{
        .argv = &.{ zig, "build", "--prefix", prefix, "-Doptimize=ReleaseSafe" },
        .cwd = .{ .path = source },
        .environ_map = try network.withoutTokens(a, c.environ),
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch |err| try say.fail(io, "could not run {s} build in {s}: {t}", .{ zig, source, err });
    if (built.term != .exited or built.term.exited != 0) {
        try say.relay(io, built.stderr.readForParse());
        try say.fail(io, "cloak's {s} did not build in {s}", .{ tool_name, source });
    }
    try Io.Dir.rename(.cwd(), try std.Io.Dir.path.join(a, &.{ prefix, "bin", tool_name ++ program_ending }), .cwd(), tool, io);
    return tool;
}

fn exists(io: Io, path: []const u8) !bool {
    Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return true;
}

const testing = std.testing;

test "a root is kept by its digest once its bytes are on the disk, and one that could not be synced is not kept" {
    const seam = @import("airlock.testing");
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    var environ: std.process.Environ.Map = .init(a);
    // bay's data directory, as each system names it.
    for ([_][]const u8{ "XDG_DATA_HOME", "LOCALAPPDATA" }) |name| try environ.put(name, top);
    const certificate = "a root certificate";
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(certificate, &digest, .{});
    // The first file's sync fails, and no later one does: on Darwin a barrier, the flush being
    // its directory's.
    const file_sync: seam.Call = if (builtin.target.os.tag.isDarwin()) .sync_barrier else seam.data_sync;
    const disk = try seam.Seam.create(std.testing.allocator, io, .{ .plan = &.{seam.fail(file_sync, 1, seam.io_error)} });
    defer disk.destroy();
    const c: Context = .{ .io = disk.io(), .a = a, .environ = &environ, .zig = "zig" };
    var client: download.Client = try .init(a, io, &environ);
    defer client.deinit();
    var publisher: download.Loopback = try .init(io);
    defer publisher.deinit(io);
    const root: manifest.NugetRoot = .{ .url = try a.print("{s}/root.der", .{try publisher.url(a)}), .sha256 = digest };
    const answer = try a.print("HTTP/1.1 200 OK\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}", .{ certificate.len, certificate });
    const roots = try std.Io.Dir.path.join(a, &.{ try dirs.data(io, a, &environ), "prebuilt", "roots" });
    for ([_]bool{ false, true }) |synced| {
        const thread = try std.Thread.spawn(.{}, download.Loopback.answer, .{ &publisher, io, answer });
        const got = rootFile(c, &client, root, false);
        thread.join();
        if (synced) {
            try std.testing.expectEqualStrings(certificate, try Io.Dir.cwd().readFileAlloc(io, try got, a, .limited(1024)));
        } else try std.testing.expectError(error.InputOutput, got);
        // What is there is the root, or nothing: no part of one under any name.
        var dir = try Io.Dir.cwd().openDir(io, roots, .{ .iterate = true });
        defer dir.close(io);
        var entries = dir.iterate();
        var held: usize = 0;
        while (try entries.next(io)) |_| held += 1;
        try std.testing.expectEqual(@intFromBool(synced), held);
    }
}

test "the check's program is taken by the name Zig installs it under, on each system bay runs on" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Host = struct { os: std.Target.Os.Tag, arch: std.Target.Cpu.Arch, format: std.Target.ObjectFormat };
    for ([_]Host{ .{ .os = .windows, .arch = .x86_64, .format = .coff }, .{ .os = .linux, .arch = .x86_64, .format = .elf }, .{ .os = .macos, .arch = .aarch64, .format = .macho } }) |host| {
        const installed = try std.zig.binNameAlloc(a, .{ .root_name = tool_name, .cpu_arch = host.arch, .os_tag = host.os, .ofmt = host.format, .abi = .none, .output_mode = .Exe });
        try testing.expectEqualStrings(installed, try a.print("{s}{s}", .{ tool_name, programEnding(host.os, host.arch) }));
    }
    try testing.expectEqualStrings("cloak-nuget-check.exe", tool_name ++ comptime programEnding(.windows, .x86_64));
}

test "each checkout of cloak has a tool of its own, the same one each time" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try checkoutTool(a, "tools", "/one/cloak");
    try testing.expectEqualStrings(one, try checkoutTool(a, "tools", "/one/cloak"));
    try testing.expect(!std.mem.eql(u8, one, try checkoutTool(a, "tools", "/two/cloak")));
}

fn projectWith(a: std.mem.Allocator, deps: []const u8) !manifest.Manifest {
    return manifest.parse(a, try a.dupeSentinel(u8, try a.print(".{{ .name = .p, .version = \"0.0.0\", .fingerprint = 0x1, .dependencies = .{{}}, .dev_dependencies = .{{ {s} }} }}", .{deps}), 0));
}

test "a cloak in .tools is the project's own, read from the project's directory" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pinned_tool = try manifest.parse(a, ".{ .name = .p, .tools = .{ .cloak = .{ .url = \"git+https://example.org/cloak#1\", .hash = \"cloak-0.24.0-BBBB\" } } }");
    try testing.expectEqualStrings("cloak-0.24.0-BBBB", (try chosen(a, pinned_tool, "/p")).?.remote.hash);
    const checkout = try manifest.parse(a, ".{ .name = .p, .tools = .{ .cloak = .{ .path = \"../cloak\" } } }");
    try testing.expectEqualStrings(std.Io.Dir.path.sep_str ++ "cloak", (try chosen(a, checkout, "/p")).?.path);
}

test "a project with cloak among its dev dependencies has its own cloak's check, and one without has bay's" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const own = try projectWith(a, ".cloak = .{ .url = \"git+https://github.com/pedronaugusto/cloak#0123456789abcdef0123456789abcdef01234567\", .hash = \"cloak-0.24.0-AAAA\" }");
    const remote = (try chosen(a, own, "/p")).?.remote;
    try testing.expectEqualStrings("cloak-0.24.0-AAAA", remote.hash);
    const checkout = try projectWith(a, ".cloak = .{ .path = \"../cloak\" }");
    // Resolved as the system writes paths: `\cloak` on Windows.
    try testing.expectEqualStrings(std.Io.Dir.path.sep_str ++ "cloak", (try chosen(a, checkout, "/p")).?.path);
    const none = try projectWith(a, ".other = .{ .path = \"../cloak\" }");
    try testing.expectEqual(@as(?Cloak, null), try chosen(a, none, "/p"));
}
