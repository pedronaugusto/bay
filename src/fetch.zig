//! One package fetched as Zig records it: an archive brought, unpacked, hashed and kept in
//! Zig's store by bay itself (zig_store.zig), never through `zig fetch`, whose entry for an
//! archive under one top directory is named by a hash its content does not have; or by git
//! (`git.zig`), and by Zig where git cannot.
const std = @import("std");
const Io = std.Io;
const manifest = @import("manifest.zig");
const say = @import("say.zig");
const git = @import("git.zig");
const intake = @import("intake.zig");
const network = @import("network.zig");
const root = @import("root.zig");
const archive = @import("archive.zig");
const download = @import("download.zig");
const toolchain = @import("toolchain.zig");
const zig_store = @import("zig_store.zig");

/// The entry Zig records for `url`, named `name` or by the package's own
/// manifest; null when the fetch failed, which Zig has reported. A URL Zig
/// cannot reach (`git.handles`) is fetched with git, and recorded the same way.
/// `scratch` is this fetch's alone while it runs: another bay's through it waits.
pub fn fetch(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, zig: []const u8, scratch: []const u8, url: []const u8, name: ?[]const u8) !?manifest.Dependency {
    var turn = try hold(io, a, scratch);
    defer turn.close(io);
    if (git.handles(url)) {
        const fetched = try git.fetch(io, a, environ, zig, scratch, url);
        const given = name orelse (manifest.named(fetched.hash) orelse try say.fail(io, "{s} has no name in its hash {s}; name it with --name", .{ url, fetched.hash })).name;
        return .{ .name = given, .source = .{ .remote = .{ .url = fetched.url, .hash = fetched.hash } } };
    }
    // A git URL Zig reaches is fetched by git too, which gives up a connection gone silent, and by
    // Zig where git cannot: a git fetch's tree has no top directory to take away, so Zig keeps
    // what it hashes.
    if (std.mem.startsWith(u8, url, "git+")) {
        const named = try git.bringNamed(io, a, environ, try toolchain.globalCache(io, a, zig), scratch, url);
        switch (named.brought) {
            .placed => |placed| {
                const hash = placed.hash;
                try Io.Dir.cwd().deleteTree(io, scratch);
                const given = name orelse (manifest.named(hash) orelse try say.fail(io, "{s} has no name in its hash {s}; name it with --name", .{ url, hash })).name;
                return .{ .name = given, .source = .{ .remote = .{ .url = named.url, .hash = hash } } };
            },
            .not_here => {},
            .declined => |why| try say.note(io, "{s}: {s}{s}", .{ url, why, try (try network.Settings.read(io, environ)).next(a, url) }),
        }
        return savedByZig(io, a, environ, zig, scratch, url, name);
    }
    const hash = try stored(io, a, environ, zig, scratch, url);
    const given = name orelse (manifest.named(hash) orelse try say.fail(io, "{s} has no name in its hash {s}; name it with --name", .{ url, hash })).name;
    return .{ .name = given, .source = .{ .remote = .{ .url = url, .hash = hash } } };
}

/// The lock on `scratch`, held: a fetch empties it, fills it and reads it back by name, and two
/// bays in one package share it, so each would take what the other brought. A file beside it,
/// which the system lets go when the process ends, however it ends.
fn hold(io: Io, a: std.mem.Allocator, scratch: []const u8) !Io.File {
    if (std.Io.Dir.path.dirname(scratch)) |parent| try Io.Dir.cwd().createDirPath(io, parent);
    return Io.Dir.cwd().createFile(io, try a.print("{s}.lock", .{scratch}), .{ .lock = .exclusive, .truncate = false });
}

test "a fetch holds its scratch from before it brings anything until it ends" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const scratch = try std.Io.Dir.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "bay", "add" });
    // Asked for the archive, the server tries the lock as another bay would, then has no archive.
    const Server = struct {
        loopback: download.Loopback,
        lock: []const u8,
        shut: bool = false,

        fn run(s: *@This(), on: Io) void {
            const stream = s.loopback.server.borrowMut().accept(on) catch return;
            defer stream.close(on);
            var in: [4096]u8 = undefined;
            var reader = stream.reader(on, &in);
            var last: [4]u8 = @splat(0);
            while (!std.mem.eql(u8, &last, "\r\n\r\n")) {
                @memmove(last[0..3], last[1..4]);
                last[3] = reader.interface.takeByte() catch return;
            }
            if (Io.Dir.cwd().createFile(on, s.lock, .{ .lock = .exclusive, .lock_nonblocking = true, .truncate = false })) |taken| taken.close(on) else |err| s.shut = err == error.WouldBlock;
            var out: [128]u8 = undefined;
            var writer = stream.writer(on, &out);
            writer.interface.writeAll("HTTP/1.1 404 Not Found\r\ncontent-length: 0\r\nconnection: close\r\n\r\n") catch return;
            writer.interface.flush() catch return;
        }
    };
    var server: Server = .{ .loopback = try .init(io), .lock = try a.print("{s}.lock", .{scratch}) };
    defer server.loopback.deinit(io);
    var environ: std.process.Environ.Map = .init(a);
    const thread = try std.Thread.spawn(.{}, Server.run, .{ &server, io });
    const fetched = fetch(io, a, &environ, "zig", scratch, try a.print("{s}/lib.tar.gz", .{try server.loopback.url(a)}), null);
    thread.join();
    try std.testing.expectError(error.Reported, fetched);
    try std.testing.expect(server.shut);
    // Ended, it leaves the scratch to the next.
    const next = try Io.Dir.cwd().createFile(io, server.lock, .{ .lock = .exclusive, .lock_nonblocking = true, .truncate = false });
    next.close(io);
}

/// The entry `zig fetch --save` records for the git `url`, named `name` or by the package's own
/// manifest; null when the fetch failed, which Zig has reported.
fn savedByZig(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, zig: []const u8, scratch: []const u8, url: []const u8, name: ?[]const u8) !?manifest.Dependency {
    try Io.Dir.cwd().deleteTree(io, scratch);
    try Io.Dir.cwd().createDirPath(io, scratch);
    var dir = try Io.Dir.cwd().openDir(io, scratch, .{});
    defer dir.close(io);
    // zig fetch --save edits the manifest beside the nearest build.zig up from here: this one.
    try dir.writeFile(io, .{ .sub_path = "build.zig", .data = "pub fn build(_: *@import(\"std\").Build) void {}\n" });
    try dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = try root.scratchManifest(a, "bay_add", "") });
    const save = if (name) |given| try a.print("--save={s}", .{given}) else "--save";
    // Stopped at its deadline and tried again: a fetch whose connection went silent would wait for good.
    const settings: network.Settings = try .read(io, environ);
    try settings.reach(io, url);
    try settings.leave(io, a, url);
    const tries = settings.tries();
    const fetched = intake.runTries(a, io, .{ .argv = &.{ zig, "fetch", save, try asZigReads(a, url) }, .cwd = .{ .path = scratch }, .environ_map = try network.withoutTokens(a, environ), .stdout_limit = .limited(1 << 16), .stderr_limit = .limited(1 << 20) }, &tries) catch |err| switch (err) {
        error.Timeout => try say.fail(io, "{s} fetch {s} did not finish within {f}, the last of {d} tries", .{ zig, url, tries[tries.len - 1], tries.len }),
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

/// The archive at `url` (`https:` or `http:`), pinned as `hash`, brought and kept in Zig's store
/// (`stored`): the package's directory, in `scratch`; null where bay cannot read it or it holds
/// something else, said, which Zig's own fetch judges.
pub fn archived(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, global: []const u8, scratch: []const u8, url: []const u8, hash: []const u8) !?[]const u8 {
    const path = try brought(io, a, environ, scratch, url, hash);
    const kept = keep(io, a, global, scratch, url, path) catch |err| switch (err) {
        error.Reported => return null,
        else => |e| return e,
    };
    if (std.mem.eql(u8, kept.hash, hash)) return kept.tree;
    try say.note(io, "{s} hashes to {s}, and it is pinned as {s}{s}", .{ url, kept.hash, hash, try (try network.Settings.read(io, environ)).next(a, url) });
    return null;
}

/// The hash of the package archived at `url` (`https:`, `http:`, `file:` or a path), kept in
/// Zig's store as Zig's build keeps it: brought into `scratch`, unpacked, its one top
/// directory taken away where it has one, hashed and placed by zig_store.zig.
fn stored(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, zig: []const u8, scratch: []const u8, url: []const u8) ![]const u8 {
    const path = try brought(io, a, environ, scratch, url, null);
    const kept = try keep(io, a, try toolchain.globalCache(io, a, zig), scratch, url, path);
    try Io.Dir.cwd().deleteTree(io, scratch);
    return kept.hash;
}

/// The path of the archive at `url`, pinned as `hash` where it is pinned: where it is, or brought
/// into `scratch`, emptied first.
fn brought(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, scratch: []const u8, url: []const u8, hash: ?[]const u8) ![]const u8 {
    try Io.Dir.cwd().deleteTree(io, scratch);
    try Io.Dir.cwd().createDirPath(io, scratch);
    if (localPath(url)) |local| return local;
    const into = try std.Io.Dir.path.join(a, &.{ scratch, "archive" });
    var file = try Io.Dir.cwd().createFile(io, into, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var writer = file.writer(io, &buffer);
    var client: download.Client = try .init(a, io, environ);
    defer client.deinit();
    _ = download.get(&client, url, .{ .file = &writer }, .{ .limit = 1 << 34, .retry = download.package_retry, .package = hash }) catch |err| switch (err) {
        error.WriteFailed => return writer.err orelse err,
        else => |e| return e,
    };
    try writer.interface.flush();
    return into;
}

/// The archive at `path`, brought from `url`, unpacked in `scratch`, hashed and kept in Zig's
/// store: its hash, and its directory there.
fn keep(io: Io, a: std.mem.Allocator, global: []const u8, scratch: []const u8, url: []const u8, path: []const u8) !struct { hash: []const u8, tree: []const u8 } {
    const tree = try std.Io.Dir.path.join(a, &.{ scratch, "tree" });
    {
        var out = try Io.Dir.cwd().createDirPathOpen(io, tree, .{});
        defer out.close(io);
        archive.extractPackage(io, a, path, out) catch |err| try say.fail(io, "{s} did not unpack as a package's archive: {t}", .{ url, err });
    }
    const package = if (try zig_store.onlyDirectory(io, a, tree)) |top| try std.Io.Dir.path.join(a, &.{ tree, top }) else tree;
    const named = zig_store.hashTree(io, a, package) catch |err| try say.fail(io, "{s} is not a package Zig can hash: {t}", .{ url, err });
    try zig_store.place(io, a, global, package, named.hash);
    return .{ .hash = named.hash, .tree = package };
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
