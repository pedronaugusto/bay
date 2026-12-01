//! One package fetched as Zig records it: by Zig itself, `zig fetch --save`
//! into a scratch manifest, or by git where Zig cannot reach (`git.zig`).
const std = @import("std");
const intake = @import("intake.zig");
const Io = std.Io;
const manifest = @import("manifest.zig");
const root = @import("root.zig");
const say = @import("say.zig");
const git = @import("git.zig");

/// The entry Zig records for `url`, named `name` or by the package's own
/// manifest; null when the fetch failed, which Zig has reported. A URL Zig
/// cannot reach (`git.handles`) is fetched with git, and recorded the same way.
pub fn fetch(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, zig: []const u8, scratch: []const u8, url: []const u8, name: ?[]const u8) !?manifest.Dependency {
    if (git.handles(url)) {
        const fetched = try git.fetch(io, a, environ, zig, scratch, url);
        const given = name orelse (manifest.named(fetched.hash) orelse try say.fail(io, "{s} has no name in its hash {s}; name it with --name", .{ url, fetched.hash })).name;
        return .{ .name = given, .source = .{ .remote = .{ .url = fetched.url, .hash = fetched.hash } } };
    }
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
