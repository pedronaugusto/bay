//! The end-to-end tests' scratch world: a directory of their own with a Zig cache,
//! HOME, data and configuration directories of its own, git reading none of the
//! person's configuration, and bay and the Zig that builds it run there.
const std = @import("std");
const Io = std.Io;
const options = @import("options");

/// Where bay reads its configuration in a fixture, as `dirs.config` finds it on this
/// host: `%APPDATA%\bay` on Windows, `$XDG_CONFIG_HOME/bay` elsewhere.
pub const config_dir = if (@import("builtin").target.os.tag == .windows) "appdata/bay" else "config/bay";

/// The Zig the tests run, and so the one their packages name: what a gate builds with is
/// then the tests' Zig that `installZig` links in, never a download of another.
pub const zig_version = @import("builtin").zig_version_string;

/// The directories of Zig's global cache that hold what it compiled: its build tools, the
/// `maker` above all, and the like. Its packages (`p`) stay the tests' own, and its scratch
/// (`tmp`) with them, from which Zig renames into both.
const compiled_dirs = [_][]const u8{ "h", "o", "z", "b" };

/// Links each of the tests' global cache's `compiled_dirs` to the build's own. A cache of
/// their own compiled Zig's `maker` from cold in each job, in whichever test ran Zig first
/// (54 s on a Mac at rest, 80 to 115 s on the hosted runners). Zig renames what it compiles
/// from the tests' scratch into the linked `o`, so the two caches must share a file system:
/// where they do not (a hosted Windows runner's workspace and its profile are two drives),
/// or the system refuses a link, the tests keep their own, as before, and say so once.
/// A directory there already (an earlier run's) is kept.
fn shareCompiled(a: std.mem.Allocator, packages: []const u8) !void {
    const io = std.testing.io;
    var own = try Io.Dir.cwd().createDirPathOpen(io, packages, .{});
    defer own.close(io);
    var global = try Io.Dir.cwd().createDirPathOpen(io, options.global_cache, .{});
    defer global.close(io);
    try own.createDirPath(io, "tmp");
    try global.createDirPath(io, "tmp");
    // A rename from the tests' scratch into the build's cache, as Zig's compile makes one.
    var random: [8]u8 = undefined;
    io.random(&random);
    const probe = try a.print("tmp/bay-test-probe-{x}", .{random});
    try own.writeFile(io, .{ .sub_path = probe, .data = "" });
    if (own.rename(probe, global, probe, io)) {
        try global.deleteFile(io, probe);
    } else |err| switch (err) {
        error.CrossDevice => return apart(own, probe, "the tests' cache and the build's are on two file systems"),
        else => return err,
    }
    const global_path = try global.realPathFileAlloc(io, ".", a);
    for (compiled_dirs) |name| {
        try global.createDirPath(io, name);
        own.symLink(io, try std.Io.Dir.path.join(a, &.{ global_path, name }), name, .{ .is_directory = true }) catch |err| switch (err) {
            // Linked by an earlier fixture, or a directory of an earlier run's.
            error.PathAlreadyExists => {},
            error.AccessDenied, error.PermissionDenied => return apart(own, null, "this system refused a link"),
            else => return err,
        };
    }
}

/// Says once why the tests' Zig compiles its build tools anew, and leaves no probe behind.
fn apart(own: Io.Dir, probe: ?[]const u8, why: []const u8) !void {
    if (probe) |path| try own.deleteFile(std.testing.io, path);
    if (said_apart) return;
    said_apart = true;
    std.debug.print("bay tests: {s}, so the tests' Zig compiles its build tools in a cache of their own, which takes longer\n", .{why});
}
var said_apart = false;

pub const Fixture = struct {
    a: std.mem.Allocator,
    io: Io,
    /// bay, by its absolute path: the tests run it from the fixture's directories.
    bay_path: []const u8,
    tmp: std.testing.TmpDir,
    root: []const u8,
    env: std.process.Environ.Map,

    pub fn init(a: std.mem.Allocator) !Fixture {
        var tmp = std.testing.tmpDir(.{});
        const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
        var env = try std.testing.environ.createMap(a);
        try env.put("ZIG", options.zig);
        // The tests may run in a train's gate, which is not the train a test runs.
        _ = env.swapRemove("BAY_TRAIN_PINNED");
        // How the person's machine reaches a network is no test's.
        for ([_][]const u8{ "BAY_NETWORK_TIMEOUT", "BAY_OFFLINE", "BAY_MIRROR" }) |name| _ = env.swapRemove(name);
        // Nor is a token the person's machine has.
        var at: usize = 0;
        while (at < env.count()) if (std.ascii.startsWithIgnoreCase(env.keys()[at], "BAY_TOKEN_")) {
            _ = env.swapRemove(env.keys()[at]);
        } else {
            at += 1;
        };
        // A cache of the fixture's own, apart from the person's and from every other test's:
        // tests take packages out of it (a vendored build's, Zig's copy of a git package), and
        // the test binaries run side by side, so a cache they shared lost a package one test
        // had fetched to another that took the same content out (resolution's vendored build
        // beside workspace's member pinned by hash). What Zig compiles there is the build's
        // own cache's, which every fixture shares.
        const packages = try std.Io.Dir.path.join(a, &.{ root, "zig-global" });
        try shareCompiled(a, packages);
        try env.put("ZIG_GLOBAL_CACHE_DIR", packages);
        // And one for what Zig compiles: a fixture's package cloned, checked out to gate or
        // copied to a machine builds once, not once per directory, as do the build runners
        // fixtures share. Zig keys it by content and locks it, so runs share it safely.
        try env.put("ZIG_LOCAL_CACHE_DIR", try std.Io.Dir.path.join(a, &.{ try Io.Dir.cwd().realPathFileAlloc(std.testing.io, ".", a), ".zig-cache", "bay-test-builds" }));
        try env.put("HOME", try std.Io.Dir.path.join(a, &.{ root, "home" }));
        try env.put("XDG_DATA_HOME", try std.Io.Dir.path.join(a, &.{ root, "data" }));
        // bay's configuration (the machines a release is gated on) is the fixture's: none unless a test writes one.
        try env.put("XDG_CONFIG_HOME", try std.Io.Dir.path.join(a, &.{ root, "config" }));
        try env.put("APPDATA", try std.Io.Dir.path.join(a, &.{ root, "appdata" }));
        // Nothing a test runs reaches the network: each proxy is one that is not there, which bay
        // goes around only to the loopback, where the tests serve what they serve. A download
        // a test did not mean (a Zig its packages name that `installZig` did not link in) is
        // refused at once and named, never fetched from the world for minutes.
        for ([_][]const u8{ "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "ALL_PROXY", "all_proxy" }) |name| try env.put(name, "http://127.0.0.1:9");
        for ([_][]const u8{ "NO_PROXY", "no_proxy" }) |name| _ = env.swapRemove(name);
        // An SSH remote is reached through the tests' stand-in for ssh, never the person's keys or agent.
        try env.put("GIT_SSH", try Io.Dir.cwd().realPathFileAlloc(std.testing.io, options.ssh, a));
        try env.put("GIT_SSH_VARIANT", "simple");
        _ = env.swapRemove("SSH_AUTH_SOCK");
        // A release on a remote named as GitHub's reaches only the API a test serves.
        _ = env.swapRemove("GITHUB_TOKEN");
        // gh's login is the person's, never a test's: gh reads its configuration from here, empty.
        _ = env.swapRemove("GH_TOKEN");
        try env.put("GH_CONFIG_DIR", try std.Io.Dir.path.join(a, &.{ root, "gh" }));
        _ = env.swapRemove("GITHUB_API_URL");
        // Windows keeps bay's data under LOCALAPPDATA: the fixture's too.
        try env.put("LOCALAPPDATA", try std.Io.Dir.path.join(a, &.{ root, "local" }));
        // git reads no configuration of the person's: none of the system's, an empty global one.
        try env.put("GIT_CONFIG_NOSYSTEM", "1");
        try env.put("GIT_CONFIG_GLOBAL", try std.Io.Dir.path.join(a, &.{ root, "gitconfig" }));
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "gitconfig", .data = "" });
        for ([_][]const u8{ "GIT_AUTHOR_NAME", "GIT_COMMITTER_NAME" }) |name| try env.put(name, "bay test");
        for ([_][]const u8{ "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL" }) |name| try env.put(name, "test@example.org");
        // Each bay under ThreadSanitizer, one another bay starts too, writes its reports here (`raced`).
        if (@import("builtin").sanitize_thread) try env.put("TSAN_OPTIONS", try a.print("log_path={s}/" ++ race_report, .{root}));
        return .{ .a = a, .io = std.testing.io, .bay_path = try Io.Dir.cwd().realPathFileAlloc(std.testing.io, options.bay, a), .tmp = tmp, .root = root, .env = env };
    }

    pub fn deinit(f: *Fixture) void {
        if (@import("builtin").sanitize_thread) f.raced() catch |err| std.debug.panic("ThreadSanitizer's reports could not be read: {t}", .{err});
        f.tmp.cleanup();
    }

    const race_report = "race-report";

    /// Fails the test where ThreadSanitizer reported a race in a bay it started, whatever that bay's
    /// command was to end as: a race ends it as a refusal does, and a gate's output is in a log.
    fn raced(f: *Fixture) !void {
        var root = try Io.Dir.cwd().openDir(f.io, f.root, .{ .iterate = true });
        defer root.close(f.io);
        var entries = root.iterate();
        while (try entries.next(f.io)) |entry| if (std.mem.startsWith(u8, entry.name, race_report ++ ".")) {
            const text = try root.readFileAlloc(f.io, entry.name, f.a, .unlimited);
            // Each report names ThreadSanitizer. A bay run with no PATH leaves a line that says it
            // found no program to name addresses with, race or none.
            if (std.mem.find(u8, text, "ThreadSanitizer") != null) std.debug.panic("a race in bay:\n{s}", .{text});
        };
    }

    /// A package with one module, `name`, whose root is `source`, importing each dependency's module.
    pub fn package(f: *Fixture, dir: []const u8, name: []const u8, version: []const u8, dependencies: []const u8, imports: []const []const u8, source: []const u8) !void {
        try f.tmp.dir.createDirPath(f.io, try std.Io.Dir.path.join(f.a, &.{ dir, "src" }));
        try f.write(dir, "build.zig.zon", try f.a.print(".{{ .name = .{s}, .version = \"{s}\", .fingerprint = 0x{x}, .minimum_zig_version = \"" ++ zig_version ++ "\", .paths = .{{\"\"}}, .dependencies = .{{ {s} }} }}\n", .{ name, version, fingerprint(name), dependencies }));
        var build: Io.Writer.Allocating = .init(f.a);
        try build.writer.print("const std = @import(\"std\");\npub fn build(b: *std.Build) void {{\n    const target = b.standardTargetOptions(.{{}});\n    const optimize = b.standardOptimizeOption(.{{}});\n    {s} = b.addModule(\"{s}\", .{{ .root_source_file = b.path(\"src/root.zig\"), .target = target, .optimize = optimize }});\n", .{ if (imports.len == 0) "_" else "const m", name });
        for (imports) |import| try build.writer.print("    m.addImport(\"{s}\", b.dependency(\"{s}\", .{{ .target = target, .optimize = optimize }}).module(\"{s}\"));\n", .{ import, import, import });
        try build.writer.writeAll("}\n");
        try f.write(dir, "build.zig", build.written());
        try f.write(dir, "src/root.zig", source);
    }

    /// An application that runs `main`, importing each dependency's module.
    pub fn application(f: *Fixture, dir: []const u8, dependencies: []const u8, imports: []const []const u8, main: []const u8) !void {
        try f.package(dir, "app", "0.1.0", dependencies, &.{}, "");
        var build: Io.Writer.Allocating = .init(f.a);
        try build.writer.writeAll("const std = @import(\"std\");\npub fn build(b: *std.Build) void {\n    const target = b.standardTargetOptions(.{});\n    const optimize = b.standardOptimizeOption(.{});\n    const m = b.createModule(.{ .root_source_file = b.path(\"src/main.zig\"), .target = target, .optimize = optimize });\n");
        for (imports) |import| try build.writer.print("    m.addImport(\"{s}\", b.dependency(\"{s}\", .{{ .target = target, .optimize = optimize }}).module(\"{s}\"));\n", .{ import, import, import });
        try build.writer.writeAll("    const exe = b.addExecutable(.{ .name = \"app\", .root_module = m });\n    b.installArtifact(exe);\n    b.step(\"run\", \"Run\").dependOn(&b.addRunArtifact(exe).step);\n}\n");
        try f.write(dir, "build.zig", build.written());
        try f.write(dir, "src/main.zig", main);
    }

    /// The tests' Zig installed where bay keeps toolchains, as the version bay was built with,
    /// so that what builds with the Zig a manifest names downloads nothing: its folder linked
    /// there whole, Zig's lib beside it.
    pub fn installZig(f: *Fixture) !void {
        const toolchains = try f.dataDir(&.{"zig"});
        try f.tmp.dir.createDirPath(f.io, toolchains);
        const installed = std.Io.Dir.path.dirname(try Io.Dir.cwd().realPathFileAlloc(f.io, options.zig, f.a)).?; // safe: a file's real path has a folder
        try f.folderLink(installed, try std.Io.Dir.path.join(f.a, &.{ toolchains, @import("builtin").zig_version_string }));
    }

    /// Where bay keeps `rest` of its data, from the fixture's root: under `LOCALAPPDATA` on
    /// Windows, `XDG_DATA_HOME` elsewhere, as the fixture sets them (`dirs.data`).
    pub fn dataDir(f: *Fixture, rest: []const []const u8) ![]const u8 {
        const base: []const []const u8 = if (@import("builtin").target.os.tag == .windows) &.{ "local", "bay", "data" } else &.{ "data", "bay" };
        return std.Io.Dir.path.join(f.a, try std.mem.concat(f.a, []const u8, &.{ base, rest }));
    }

    /// `dataDir`, as an absolute path.
    pub fn dataDirPath(f: *Fixture, rest: []const []const u8) ![]const u8 {
        return std.Io.Dir.path.join(f.a, &.{ f.root, try f.dataDir(rest) });
    }

    /// A link at `link`, under the fixture, to the folder `target`, absolute, which any
    /// account makes (`link.folder`).
    pub fn folderLink(f: *Fixture, target: []const u8, link: []const u8) !void {
        try @import("link").folder(f.io, target, try std.Io.Dir.path.join(f.a, &.{ f.root, link }));
    }

    /// The file `name` under the folder `dir` of the fixture, with the folders `name` goes through.
    pub fn write(f: *Fixture, dir: []const u8, name: []const u8, data: []const u8) !void {
        if (std.Io.Dir.path.dirname(name)) |folder| try f.tmp.dir.createDirPath(f.io, try std.Io.Dir.path.join(f.a, &.{ dir, folder }));
        try f.tmp.dir.writeFile(f.io, .{ .sub_path = try std.Io.Dir.path.join(f.a, &.{ dir, name }), .data = data });
    }

    /// A dependency entry pinning the package in `dir` by the hash Zig gives it.
    pub fn pin(f: *Fixture, key: []const u8, dir: []const u8) ![]const u8 {
        const absolute = try std.Io.Dir.path.join(f.a, &.{ f.root, dir });
        const fetched = try std.process.run(f.a, f.io, .{ .argv = &.{ options.zig, "fetch", absolute }, .environ_map = &f.env });
        try std.testing.expect(succeeded(fetched));
        return f.a.print(".{s} = .{{ .url = \"{s}\", .hash = \"{s}\" }},", .{ key, try fileUrl(f.a, absolute), std.mem.trim(u8, fetched.stdout, "\r\n") });
    }

    /// A URL for the file at `absolute` that Zig's fetch opens: it opens a file URL's
    /// path as written, so a Windows path keeps its drive first (`file:D:/a/t.tar`, the
    /// DOS form RFC 8089 allows), where `file:///D:/a` would be opened as `/D:/a`.
    pub fn fileUrl(a: std.mem.Allocator, absolute: []const u8) ![]const u8 {
        const path = try a.dupe(u8, absolute);
        std.mem.replaceScalar(u8, path, '\\', '/');
        return a.print("file:{s}{s}", .{ if (path[0] == '/') "//" else "", path });
    }

    /// Whether `file` of the package `hash` in the folder `packages`, from the fixture's root, is a
    /// clone of the machine's one copy of the package: on macOS a clone is as old as its original to
    /// the nanosecond, and a file unpacked again is not.
    pub fn cloned(f: *Fixture, packages: []const u8, hash: []const u8, file: []const u8) !bool {
        const copy = try f.tmp.dir.statFile(f.io, try std.Io.Dir.path.join(f.a, &.{ try f.dataDir(&.{"packages"}), hash, file }), .{});
        const there = try f.tmp.dir.statFile(f.io, try std.Io.Dir.path.join(f.a, &.{ packages, hash, file }), .{});
        return there.mtime.nanoseconds == copy.mtime.nanoseconds;
    }

    pub fn run(f: *Fixture, dir: []const u8, argv: []const []const u8) !std.process.RunResult {
        return std.process.run(f.a, f.io, .{ .argv = argv, .cwd = .{ .path = try std.Io.Dir.path.join(f.a, &.{ f.root, dir }) }, .environ_map = &f.env });
    }

    pub fn bay(f: *Fixture, dir: []const u8, args: []const []const u8) !std.process.RunResult {
        return f.run(dir, try std.mem.concat(f.a, []const u8, &.{ &.{f.bay_path}, args }));
    }
};

/// A fingerprint Zig accepts for `name`: its checksum above an id.
pub fn fingerprint(name: []const u8) u64 {
    var id = std.hash.XxHash32.hash(0, name);
    if (id == 0 or id == std.math.maxInt(u32)) id = 1;
    return (@as(u64, std.hash.Crc32.hash(name)) << 32) | id;
}

/// A command expected to fail: its output is the point, not a finding.
pub fn refused(result: std.process.RunResult) bool {
    return !(result.term == .exited and result.term.exited == 0);
}

pub fn succeeded(result: std.process.RunResult) bool {
    if (result.term == .exited and result.term.exited == 0) return true;
    std.debug.print("{s}{s}", .{ result.stdout, result.stderr });
    return false;
}
