//! What a build of Zig's takes that Zig is not to fetch itself (docs/design.md, Reaching a
//! network): prebuilts, which it cannot, a package with no manifest, which no selection reads and
//! so nothing brought yet, and every other where bay reaches a network as Zig would not. What a
//! build always takes is brought before it is configured; a lazy one once its configuration asks.
const std = @import("std");
const Io = std.Io;
const intake = @import("intake.zig");
const network = @import("network.zig");
const resolve = @import("resolve.zig");
const say = @import("say.zig");
const select = @import("select.zig");
const store = @import("store.zig");

/// What Zig logs, configuring a build, for each lazy package the configuration asks for,
/// before it fetches any (Zig 0.17, `Maker.zig`). Zig's text, not an interface: should a
/// Zig change it, the probe finds nothing and the build stops at the pin's own line,
/// never running without it.
const asks_lazy = "info: fetching lazy dependency ";

/// The lazy packages a build may ask for that Zig does not have and is not to fetch, by hash, each
/// with the store that brings it: a tool's checks its NuGet pins with that tool's own cloak.
pub const Lazy = std.array_hash_map.String(struct { remote: select.Place.Remote, packages: *store.Store });

/// Brings what a build of `resolution` always takes, its development's pins among them where
/// `developed`; what it finds lazy goes in `lazy`, for `configure` to bring as the build asks.
pub fn bring(resolution: resolve.Resolution, developed: bool, lazy: *Lazy) !void {
    const a = resolution.input.a;
    const packages = resolution.store;
    var unread: std.ArrayList(select.Place.Remote) = .empty;
    for ([_][]const select.Revision{ resolution.graph.mains.values(), resolution.graph.selected.values() }) |revisions| for (revisions) |revision| for (revision.pins) |pin| {
        const remote = switch (pin.place) {
            .remote => |remote| remote,
            .directory => continue,
        };
        // The package's build takes none of what only its development pins.
        if (!developed and pin.dev) continue;
        if (remote.prebuilt == null) {
            const unnamed = store.unnamed(remote.hash);
            // What is on a disk is Zig's to take wherever bay reaches a network.
            const apart = packages.network.apart() and !network.onDisk(remote.url);
            // Zig takes a named package at the revision selected, whichever a manifest pins.
            if (!unnamed and !(apart and selected(resolution, remote.hash))) continue;
            // One with no manifest is read by no selection, so nothing brought it yet: brought
            // here, a connection gone silent is given up, where Zig's own fetch waits for good.
            if (!pin.lazy) {
                try unread.append(a, remote);
            } else if (apart and !try packages.withZig(remote.hash)) try lazy.put(a, remote.hash, .{ .remote = remote, .packages = packages });
            continue;
        }
        if (!pin.lazy) {
            _ = try packages.directoryOf(remote);
        } else if (!try packages.withZig(remote.hash)) try lazy.put(a, remote.hash, .{ .remote = remote, .packages = packages });
    };
    try packages.bringToZig(unread.items);
}

/// Whether `hash` is a revision `resolution` selected.
fn selected(resolution: resolve.Resolution, hash: []const u8) bool {
    for (resolution.graph.selected.values()) |revision| switch (revision.place) {
        .remote => |remote| if (std.mem.eql(u8, remote.hash, hash)) return true,
        .directory => {},
    };
    return false;
}

/// Runs `argv`, a build Zig only configures (`-l`), in `directory`. Zig names the lazy packages
/// the configuration asks for, then stops at one it cannot fetch: each of `lazy` is brought and
/// the build configured again, since a configuration may ask for another once it has the first.
/// One nothing asks for is never fetched: another host's, or another option's.
pub fn configure(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, argv: []const []const u8, directory: []const u8, lazy: *Lazy) !intake.Ran {
    const given = try (try network.Settings.read(io, environ)).forZig(a, environ);
    while (true) {
        const listed = intake.run(a, io, .{ .argv = argv, .cwd = .{ .path = directory }, .environ_map = given, .stdout_limit = .limited(1 << 20), .stderr_limit = .limited(1 << 20) }) catch |err|
            try say.fail(io, "could not run {s}: {t}", .{ argv[0], err });
        // Each turn takes one from `lazy` or is the last.
        if (!try bringAsked(lazy, listed.stderr.readForParse())) return listed;
    }
}

/// Brings the packages of `lazy` that a build's `stderr` says it asked for, and takes them out
/// of it; whether there was one.
fn bringAsked(lazy: *Lazy, stderr: []const u8) !bool {
    var brought = false;
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |line| {
        const at = std.mem.find(u8, line, asks_lazy) orelse continue;
        const hash = std.mem.trim(u8, line[at + asks_lazy.len ..], " \r");
        const asked = lazy.fetchSwapRemove(hash) orelse continue;
        const packages = asked.value.packages;
        if (asked.value.remote.prebuilt == null) try packages.bringToZig(&.{asked.value.remote}) else _ = try packages.directoryOf(asked.value.remote);
        try packages.fill(&.{asked.value.remote});
        brought = true;
    }
    return brought;
}
