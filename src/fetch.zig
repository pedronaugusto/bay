//! One package fetched as Zig records it: an archive brought, unpacked, hashed and kept in
//! Zig's store by bay itself (zig_store.zig), never through `zig fetch`, whose entry for an
//! archive under one top directory is named by a hash its content does not have; or by git
//! where Zig cannot reach (`git.zig`).
const std = @import("std");
const Io = std.Io;
const manifest = @import("manifest.zig");
const say = @import("say.zig");
const git = @import("git.zig");
const intake = @import("intake.zig");
const root = @import("root.zig");
const archive = @import("archive.zig");
const download = @import("download.zig");
const toolchain = @import("toolchain.zig");
const zig_store = @import("zig_store.zig");

/// The entry Zig records for `url`, named `name` or by the package's own
/// manifest; null when the fetch failed, which Zig has reported. A URL Zig
/// cannot reach (`git.handles`) is fetched with git, and recorded the same way.
pub fn fetch(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, zig: []const u8, scratch: []const u8, url: []const u8, name: ?[]const u8) !?manifest.Dependency {
    if (git.handles(url)) {
        const fetched = try git.fetch(io, a, environ, zig, scratch, url);
        const given = name orelse (manifest.named(fetched.hash) orelse try say.fail(io, "{s} has no name in its hash {s}; name it with --name", .{ url, fetched.hash })).name;
        return .{ .name = given, .source = .{ .remote = .{ .url = fetched.url, .hash = fetched.hash } } };
    }
    // A git URL Zig reaches is fetched by Zig: a git fetch's tree has no top directory to take
    // away, so Zig keeps what it hashes.
    if (std.mem.startsWith(u8, url, "git+")) return savedByZig(io, a, zig, scratch, url, name);
    const hash = try stored(io, a, environ, zig, scratch, url);
    const given = name orelse (manifest.named(hash) orelse try say.fail(io, "{s} has no name in its hash {s}; name it with --name", .{ url, hash })).name;
    return .{ .name = given, .source = .{ .remote = .{ .url = url, .hash = hash } } };
}

/// The entry `zig fetch --save` records for the git `url`, named `name` or by the package's own
/// manifest; null when the fetch failed, which Zig has reported.
fn savedByZig(io: Io, a: std.mem.Allocator, zig: []const u8, scratch: []const u8, url: []const u8, name: ?[]const u8) !?manifest.Dependency {
    try Io.Dir.cwd().deleteTree(io, scratch);
    try Io.Dir.cwd().createDirPath(io, scratch);
    var dir = try Io.Dir.cwd().openDir(io, scratch, .{});
    defer dir.close(io);
    // zig fetch --save edits the manifest beside the nearest build.zig up from here: this one.
    try dir.writeFile(io, .{ .sub_path = "build.zig", .data = "pub fn build(_: *@import(\"std\").Build) void {}\n" });
    try dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = try root.scratchManifest(a, "bay_add", "") });
    const save = if (name) |given| try a.print("--save={s}", .{given}) else "--save";
    // Stopped at its deadline, as a request is: a fetch whose connection went silent would wait for good.
    const fetched = intake.runWithin(a, io, .{ .argv = &.{ zig, "fetch", save, try asZigReads(a, url) }, .cwd = .{ .path = scratch }, .stdout_limit = .limited(1 << 16), .stderr_limit = .limited(1 << 20) }, intake.remote_deadline) catch |err| switch (err) {
        error.Timeout => try say.fail(io, "{s} fetch {s} did not finish within {f}", .{ zig, url, intake.remote_deadline }),
        else => try say.fail(io, "could not run {s}: {t}", .{ zig, err }),
    };
    if (fetched.term != .exited or fetched.term.exited != 0) {
        try say.relay(io, fetched.stderr.readForParse());
        return null;
    }
    const text = (try intake.readFile(io, dir, "build.zig.zon", a, .fromRaw(1 << 20))).readForParse();
    const parsed = try manifest.parse(a, try a.dupeSentinel(u8, text, 0));
    if (parsed.normal.len != 1) try say.fail(io, "zig fetch saved {d} dependencies; expected one", .{parsed.normal.len});
    return parsed.normal[0];
}

/// The hash of the package archived at `url` (`https:`, `http:`, `file:` or a path), kept in
/// Zig's store as Zig's build keeps it: brought into `scratch`, unpacked, its one top
/// directory taken away where it has one, hashed and placed by zig_store.zig.
pub fn stored(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, zig: []const u8, scratch: []const u8, url: []const u8) ![]const u8 {
    try Io.Dir.cwd().deleteTree(io, scratch);
    try Io.Dir.cwd().createDirPath(io, scratch);
    const path = if (localPath(url)) |local| local else brought: {
        const into = try std.Io.Dir.path.join(a, &.{ scratch, "archive" });
        var file = try Io.Dir.cwd().createFile(io, into, .{});
        defer file.close(io);
        var buffer: [64 * 1024]u8 = undefined;
        var writer = file.writer(io, &buffer);
        var client: download.Client = try .init(a, io, environ);
        defer client.deinit();
        _ = try download.get(&client, url, &writer.interface, .{ .limit = 1 << 34 });
        try writer.interface.flush();
        break :brought into;
    };
    const tree = try std.Io.Dir.path.join(a, &.{ scratch, "tree" });
    {
        var out = try Io.Dir.cwd().createDirPathOpen(io, tree, .{});
        defer out.close(io);
        archive.extractPackage(io, a, path, out) catch |err| try say.fail(io, "{s} did not unpack as a package's archive: {t}", .{ url, err });
    }
    const package = if (try zig_store.onlyDirectory(io, a, tree)) |top| try std.Io.Dir.path.join(a, &.{ tree, top }) else tree;
    const named = zig_store.hashTree(io, a, package) catch |err| try say.fail(io, "{s} is not a package Zig can hash: {t}", .{ url, err });
    try zig_store.place(io, a, try toolchain.globalCache(io, a, zig), package, named.hash);
    try Io.Dir.cwd().deleteTree(io, scratch);
    return named.hash;
}

/// The file a `file:` URL or a bare path names, or null for a URL bay brings.
fn localPath(url: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, url, "file://")) return url["file://".len..];
    if (std.mem.startsWith(u8, url, "file:")) return url["file:".len..];
    if (std.mem.find(u8, url, "://") == null) return url;
    return null;
}

/// `url` as Zig reads a ref: from the fragment. Zig takes no `?ref=`, and
/// fetches HEAD for a git URL without a fragment, so a `?ref=` with no commit
/// beside it becomes the fragment, as `following` turns a pin into the URL to
/// follow; a URL that names a commit is fetched at it.
fn asZigReads(a: std.mem.Allocator, url: []const u8) ![]const u8 {
    if (!std.mem.startsWith(u8, url, "git+")) return url;
    const p = git.parts(url);
    if (p.fragment) |fragment| if (git.isCommit(fragment) or p.ref == null) return url;
    return try manifest.following(a, url) orelse url;
}

test "a ref given as ?ref= is fetched as the fragment Zig reads, and a commit as it is" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const commit = "5d2a92141f0298d76dc5fd602526d55a62b4e11a";
    try std.testing.expectEqualStrings("git+https://example.org/x#v1.2.0", try asZigReads(a, "git+https://example.org/x?ref=v1.2.0"));
    try std.testing.expectEqualStrings("git+https://example.org/x#v1.2.0", try asZigReads(a, "git+https://example.org/x#v1.2.0"));
    try std.testing.expectEqualStrings("git+https://example.org/x?ref=v1.2.0#" ++ commit, try asZigReads(a, "git+https://example.org/x?ref=v1.2.0#" ++ commit));
    try std.testing.expectEqualStrings("git+https://example.org/x", try asZigReads(a, "git+https://example.org/x"));
    try std.testing.expectEqualStrings("https://example.org/x.tar.gz", try asZigReads(a, "https://example.org/x.tar.gz"));
}
