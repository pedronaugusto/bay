//! A package's graph resolved and handed to Zig.
//!
//! Selection runs over everything the package, its development and its
//! workspace pin (Go's module graph, the main module's test dependencies in
//! it). Zig then gets a graph in which every package appears under one hash:
//! the selected revision's, or for a main module the highest one its pins name.
//! The root's own pins must already be those hashes (`bay tidy` writes them, as
//! Go writes go.mod); a fork supplies the content wherever it differs from the
//! hash: a main module's directory, or a revision whose own pins differ, copied
//! with only its manifest's pins rewritten. `zig build --fork=<dir>` substitutes
//! each by name and fingerprint.
const std = @import("std");
const airlock = @import("airlock");
const dirs = @import("dirs.zig");
const intake = @import("intake.zig");
const Io = std.Io;
const manifest = @import("manifest.zig");
const nuget_signature = @import("nuget_signature.zig");
const select = @import("select.zig");
const store = @import("store.zig");
const say = @import("say.zig");
const tree = @import("tree.zig");

/// Where forks are written, under the package.
pub const forks_directory = ".zig-cache/bay/forks";

/// Which build the forks are for: the package's own, or its development root.
pub const Build = enum { package, development };

pub const Input = struct {
    io: Io,
    a: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    zig: []const u8,
    /// The directory bay writes in, absolute: the package it runs in, whose `zig-pkg` and
    /// `.zig-cache/bay` hold what the build takes.
    package: []const u8,
    /// The directory of the root, absolute: the package whose graph is resolved, from which its
    /// path dependencies are read. `package` itself, but where the root is a package the one bay
    /// runs in builds with.
    root: []const u8,
    /// The root's manifest.
    parsed: manifest.Manifest,
    /// Other packages developed with this one (a workspace): absolute directories.
    members: []const []const u8 = &.{},
    /// Whether the root's development takes part.
    development: bool = true,

    /// The input of an install: the root resolved as anything depending on it would build it,
    /// as `cargo install` does. Its dependencies, its `.overrides` and its `.coexist` take part;
    /// its development does not, nor any package developed beside it.
    pub fn installed(input: Input) Input {
        var alone = input;
        alone.members = &.{};
        alone.development = false;
        return alone;
    }
};

pub const Resolution = struct {
    input: Input,
    store: *store.Store,
    graph: select.Graph,
    /// The one place of each package, by selection key.
    places: std.array_hash_map.String(select.Place),
    /// The entries the package's manifest, or a workspace member's, must change
    /// to name the one hash of each package.
    raises: []const manifest.Repin,

    /// The hash the root itself appears under, when something pins it: the
    /// development root pins it so, with a fork to the working tree.
    pub fn packagePin(r: Resolution) ?select.Place.Remote {
        const key = r.graph.keys.get(r.input.root).?; // safe: the root is a main module, read first
        const place = r.places.get(key) orelse return null;
        return if (place == .remote) place.remote else null;
    }

    /// The forks for one build, written under the package bay runs in, as `--fork=` arguments
    /// relative to it. Only packages that build fetches by hash get one: Zig
    /// refuses a fork that matches nothing, and one it reaches only by a path
    /// (a workspace member's own directory) is built from there already.
    /// `from` is the directory Zig runs in, which is the build's root: Zig reads a
    /// fork's path from there.
    /// One bay writes a package's forks at a time, as cargo holds a build directory: another
    /// in the package (preflight runs a package's option builds side by side, each a bay)
    /// waits, then finds each fork made. Two once copied into one staging directory, and the
    /// one that began second deleted it under the other. The lock is let go before Zig runs,
    /// so a step of the build that runs bay in the package takes it in turn.
    pub fn forks(r: Resolution, build: Build) ![]const []const u8 {
        const a = r.input.a;
        const lock = try lockCopies(r.input);
        defer lock.close(r.input.io);
        var arguments: std.ArrayList([]const u8) = .empty;
        for (try r.reachable(build)) |key| {
            const directory = try r.forkFor(key) orelse continue;
            // Absolute: Zig reads a fork against where it runs in one configure pass, and
            // against the build's root in the pass it makes after fetching lazy packages.
            try arguments.append(a, try a.print("--fork={s}", .{try std.Io.Dir.path.resolveAlloc(a, &.{directory})}));
        }
        return arguments.toOwnedSlice(a);
    }

    /// The selection keys a build's graph fetches by hash, from the package's pins
    /// (and, for the development root, its dev pins and the package itself). The
    /// walk goes through every pin; a key only a path reaches is left out.
    fn reachable(r: Resolution, build: Build) ![]const []const u8 {
        const a = r.input.a;
        var seen: std.array_hash_map.String(void) = .empty;
        var fetched: std.array_hash_map.String(void) = .empty;
        var queue: std.ArrayList(select.Pin) = .empty;
        try queue.appendSlice(a, try store.pins(a, r.input.root, r.input.parsed.normal));
        if (build == .development) {
            try queue.appendSlice(a, try store.pins(a, r.input.root, r.input.parsed.dev));
            if (r.packagePin()) |pin| try queue.append(a, .{ .key = r.input.parsed.name, .place = .{ .remote = pin } });
        }
        var next: usize = 0;
        while (next < queue.items.len) : (next += 1) {
            const key = r.graph.keys.get(queue.items[next].place.key()) orelse continue;
            if (queue.items[next].place == .remote) try fetched.put(a, key, {});
            if ((try seen.getOrPut(a, key)).found_existing) continue;
            const revision = r.graph.mains.get(key) orelse r.graph.selected.get(key).?; // safe: a key read is main or selected
            // What Zig builds: a dependency's dev pins are never part of it.
            for (revision.pins) |pin| if (!pin.dev) try queue.append(a, pin);
        }
        return fetched.keys();
    }

    /// The packages one build has Zig unpack into `zig-pkg`: those it fetches by hash (`reachable`),
    /// lazy ones among them, but for each a fork stands for, which Zig reads instead.
    pub fn unpacked(r: Resolution, build: Build) ![]const select.Place.Remote {
        const a = r.input.a;
        var remotes: std.ArrayList(select.Place.Remote) = .empty;
        for (try r.reachable(build)) |key| {
            const place = r.places.get(key) orelse continue;
            if (place != .remote) continue;
            const main = r.graph.mains.get(key);
            if (main) |own| if (own.place == .directory) continue;
            const revision = main orelse r.graph.selected.get(key).?; // safe: a placed key is main or selected
            if ((try r.rewritesOf(revision)).len == 0) try remotes.append(a, place.remote);
        }
        return remotes.toOwnedSlice(a);
    }

    /// The fork of one package, when its content differs from its one hash. A
    /// main module other than the root itself (a workspace member, a
    /// directory override) whose pins disagree with the selection is built from
    /// a copy of its working tree with only those pins rewritten: its manifest
    /// is its own to tidy, and no build needs it tidied first.
    fn forkFor(r: Resolution, key: []const u8) !?[]const u8 {
        const place = r.places.get(key) orelse return null;
        if (place != .remote) return null;
        const revision = r.graph.mains.get(key) orelse r.graph.selected.get(key).?; // safe: a placed key is main or selected
        const rewrites = try r.rewritesOf(revision);
        if (r.graph.mains.contains(key) and revision.place == .directory) {
            // The root's own pins agree, or its build stops before any fork.
            if (rewrites.len == 0 or std.mem.eql(u8, revision.place.directory, r.input.root)) return revision.place.directory;
            return try writeWorkingFork(r.input, r.store, revision, rewrites);
        }
        if (rewrites.len == 0) return null;
        return try writeFork(r.input, r.store, place.remote, rewrites);
    }

    /// The pins of `revision` that name another revision than the selection's.
    fn rewritesOf(r: Resolution, revision: select.Revision) ![]const manifest.Dependency {
        var rewrites: std.ArrayList(manifest.Dependency) = .empty;
        for (revision.pins) |pin| {
            const target = r.wanted(pin) orelse continue;
            // A dev pin is in no manifest Zig reads as a dependency's.
            if (pin.dev or target != .remote or std.mem.eql(u8, target.key(), pin.place.key())) continue;
            try rewrites.append(r.input.a, .{ .name = pin.key, .lazy = pin.lazy, .source = .{ .remote = .{ .url = target.remote.url, .hash = target.remote.hash } } });
        }
        return rewrites.toOwnedSlice(r.input.a);
    }

    /// The one place a pin must name: its package's.
    pub fn wanted(r: Resolution, pin: select.Pin) ?select.Place {
        const key = r.graph.keys.get(pin.place.key()) orelse return null;
        return r.places.get(key);
    }
};

/// Resolves the root's graph; a graph with no selection is refused in a sentence.
pub fn resolve(input: Input) !Resolution {
    return resolveFrom(input, try storeOf(input));
}

/// The store of `input`: the package's, with the root's own cloak.
pub fn storeOf(input: Input) !*store.Store {
    return store.Store.init(input.io, input.a, input.environ, input.zig, input.package, try nuget_signature.chosen(input.a, input.parsed, input.root));
}

/// `resolve`, the revisions read from `packages`.
pub fn resolveFrom(input: Input, packages: *store.Store) !Resolution {
    const a = input.a;
    var mains: std.ArrayList(select.Revision) = .empty;
    // Every package under development takes part with its development, as Go
    // counts each workspace module's tests: every member resolves one graph.
    // The root as `input.parsed` has it, which a writing command resolves before it writes.
    try mains.append(a, try store.revisionOf(input.io, a, input.root, .{ .directory = input.root }, input.parsed, input.development));
    for (input.members) |member| try mains.append(a, try store.developedAt(input.io, a, member));
    for (input.parsed.overrides) |override| try mains.append(a, switch (override.source) {
        .path => |path| main: {
            const directory = try std.Io.Dir.path.resolveAlloc(a, &.{ input.root, path });
            break :main try store.revisionAt(input.io, a, directory, .{ .directory = directory });
        },
        .remote => |remote| try store.revisionAt(input.io, a, try packages.directoryOf(.{ .url = remote.url, .hash = remote.hash }), .{ .remote = .{ .url = remote.url, .hash = remote.hash } }),
    });
    // What the root names itself decides between revisions that claim one version.
    var chosen: std.ArrayList([]const u8) = .empty;
    for (manifest.Kind.graph) |kind| if (kind != .dev or input.development) try appendHashes(a, &chosen, input.parsed.list(kind));
    try appendHashes(a, &chosen, input.parsed.overrides);
    const graph = try select.select(a, packages, &.{}, mains.items, .{ .coexist = try coexisting(input), .chosen = chosen.items });
    if (graph.problem) |problem| try refuse(a, input.io, graph, problem);
    var resolution: Resolution = .{ .input = input, .store = packages, .graph = graph, .places = try places(a, graph, chosen.items), .raises = &.{} };
    try materializable(resolution);
    resolution.raises = try raises(resolution);
    return resolution;
}

/// The package's graph selected as its run on GitHub selects it, refused where that run would
/// refuse it: no workspace (the package alone is a main module, with its overrides), each pin
/// fetched as pinned, a dependency's released development pins and what they pin included, and
/// the members a batch releases before it at their version commits (`unmade`), not made yet:
/// the package's pin on one names it there, as the train re-pins it. A workspace builds those
/// members from their trees, which wins over every pin of them, so a pin elsewhere on a commit
/// of one that its release will not contain never shows there; here it diverges, as there.
pub fn selectAsReleased(input: Input, unmade: []const select.Unmade) !void {
    const a = input.a;
    const packages = try storeOf(input);
    var root = try store.revisionOf(input.io, a, input.root, .{ .directory = input.root }, input.parsed, input.development);
    root.pins = try onto(a, root.pins, unmade);
    var mains: std.ArrayList(select.Revision) = .empty;
    try mains.append(a, root);
    for (input.parsed.overrides) |override| try mains.append(a, switch (override.source) {
        .path => |path| main: {
            const directory = try std.Io.Dir.path.resolveAlloc(a, &.{ input.root, path });
            break :main try store.revisionAt(input.io, a, directory, .{ .directory = directory });
        },
        .remote => |remote| try store.revisionAt(input.io, a, try packages.directoryOf(.{ .url = remote.url, .hash = remote.hash }), .{ .remote = .{ .url = remote.url, .hash = remote.hash } }),
    });
    var chosen: std.ArrayList([]const u8) = .empty;
    for (root.pins) |pin| if (pin.place == .remote) try chosen.append(a, pin.place.remote.hash);
    try appendHashes(a, &chosen, input.parsed.overrides);
    var batched: select.Batched(*store.Store) = .{ .inner = packages, .a = a, .unmade = unmade };
    const graph = try select.select(a, &batched, &.{}, mains.items, .{ .coexist = try coexisting(input), .chosen = chosen.items });
    if (graph.problem) |problem| try refuse(a, input.io, graph, problem);
}

/// Adds to `hashes` each hash `dependencies` pins.
fn appendHashes(a: std.mem.Allocator, hashes: *std.ArrayList([]const u8), dependencies: []const manifest.Dependency) !void {
    for (dependencies) |dependency| switch (dependency.source) {
        .remote => |remote| try hashes.append(a, remote.hash),
        .path => {},
    };
}

/// `pins`, each pin of a package `unmade` names moved to its version commit.
pub fn onto(a: std.mem.Allocator, pins: []const select.Pin, unmade: []const select.Unmade) ![]const select.Pin {
    const moved = try a.dupe(select.Pin, pins);
    for (moved) |*pin| for (unmade) |one| {
        if (std.mem.eql(u8, pin.key, one.revision.identity.name)) pin.place = one.revision.place;
    };
    return moved;
}

/// The packages whose lines may coexist: what the package names, and in a
/// workspace what every member names, as the workspace is one graph.
fn coexisting(input: Input) ![]const []const u8 {
    const a = input.a;
    var names: std.ArrayList([]const u8) = .empty;
    try names.appendSlice(a, input.parsed.coexist);
    if (contains(input.parsed.coexist, input.parsed.name)) try say.fail(input.io, "{s} names itself in .coexist; a package builds one line of itself", .{input.parsed.name});
    for (input.members) |member| {
        const path = try std.Io.Dir.path.join(a, &.{ member, "build.zig.zon" });
        const text = (try intake.readFile(input.io, Io.Dir.cwd(), path, a, .fromRaw(1 << 20))).readForParse();
        const parsed = manifest.parse(a, try a.dupeSentinel(u8, text, 0)) catch |err| switch (err) {
            error.InvalidManifest => try say.fail(input.io, "{s} is not a manifest bay can read", .{path}),
            error.AbsolutePath, error.NamedTwice => |refused| try say.fail(input.io, "{s}: {s}", .{ path, manifest.why(refused) }),
            error.OutOfMemory => |e| return e,
        };
        if (contains(parsed.coexist, parsed.name)) try say.fail(input.io, "{s} names itself in .coexist; a package builds one line of itself", .{parsed.name});
        for (parsed.coexist) |name| if (!contains(names.items, name)) try names.append(a, name);
    }
    return names.items;
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |each| if (std.mem.eql(u8, each, item)) return true;
    return false;
}

/// What Zig cannot build as one graph, refused in a sentence: a package that the
/// built graph has as a directory somewhere and at another place elsewhere (Zig
/// makes the directory a package of its own beside the other; `.overrides` makes
/// one of them), a package two of whose lines coexist while one needs a fork
/// (Zig matches a fork by what a package is, not by its line), and a main module
/// reached by its directory that Zig cannot build as selected (below).
fn materializable(r: Resolution) !void {
    const a = r.input.a;
    const io = r.input.io;
    var seen: std.array_hash_map.String(select.Place) = .empty;
    for (try builtPins(a, r.graph)) |pin| {
        const key = r.graph.keys.get(pin.place.key()) orelse continue;
        if (r.graph.mains.contains(key)) continue;
        const entry = try seen.getOrPut(a, key);
        if (!entry.found_existing) {
            entry.value_ptr.* = pin.place;
            continue;
        }
        if (std.mem.eql(u8, entry.value_ptr.key(), pin.place.key())) continue;
        if (pin.place != .directory and entry.value_ptr.* != .directory) continue;
        const name = r.graph.read.get(pin.place.key()).?.identity.name; // safe: every place pinned in the graph was read
        for ([_]select.Place{ entry.value_ptr.*, pin.place }) |each| try say.note(io, "{s} at {s}, pinned by {s}", .{ name, each.key(), try pinners(a, r.graph, each) });
        try say.fail(io, "{s} is a directory in one place and pinned at another elsewhere, which Zig builds as two packages: name the one meant in .overrides", .{name});
    }
    var lines: std.array_hash_map.String(usize) = .empty;
    for (r.graph.selected.values()) |revision| (try lines.getOrPutValue(a, revision.identity.name, 0)).value_ptr.* += 1;
    for (r.graph.selected.values()) |revision| {
        if (lines.get(revision.identity.name).? < 2) continue; // safe: every selected name was counted
        if ((try r.rewritesOf(revision)).len == 0) continue;
        try say.fail(io, "{s} {f} coexists with another line of {s} and needs its pins rewritten, which Zig would apply to every line: pin it where its own pins agree with the selection", .{ revision.identity.name, revision.version, revision.identity.name });
    }
    try reachedByDirectory(r);
}

/// A main module other than the root (a workspace member) that the built
/// graph reaches by its directory is built from that directory with its own
/// manifest's pins: Zig forks only what it fetches by hash. So its pins must be
/// the selection's, and no pin may reach it by hash as well, which Zig would
/// build as a second package.
fn reachedByDirectory(r: Resolution) !void {
    const a = r.input.a;
    const io = r.input.io;
    // The pins Zig reads: every built revision's own, and the root's development ones.
    var read: std.ArrayList(select.Pin) = .empty;
    for (try builtPins(a, r.graph)) |pin| if (!pin.dev) try read.append(a, pin);
    try read.appendSlice(a, try store.pins(a, r.input.root, r.input.parsed.dev));
    for (r.graph.mains.keys(), r.graph.mains.values()) |key, main| {
        if (main.place != .directory or std.mem.eql(u8, main.place.directory, r.input.root)) continue;
        var by_directory = false;
        var by_hash = false;
        for (read.items) |pin| {
            const reached = r.graph.keys.get(pin.place.key()) orelse continue;
            if (!std.mem.eql(u8, reached, key)) continue;
            switch (pin.place) {
                .directory => by_directory = true,
                .remote => by_hash = true,
            }
        }
        if (!by_directory) continue;
        const name = main.identity.name;
        if (by_hash) try say.fail(io, "{s} is reached by its directory and pinned by hash, which Zig builds as two packages: reach it one way", .{name});
        if ((try r.rewritesOf(main)).len != 0) try say.fail(io, "{s} is reached by its directory, where Zig reads its own pins, and they are behind the selection: tidy it (bay --workspace tidy), or pin it at its release", .{name});
    }
    // A path dependency that is no member is built the same way: from its
    // directory, with its own manifest's pins, which no fork can rewrite.
    for (r.graph.selected.values()) |revision| {
        if (revision.place != .directory) continue;
        if ((try r.rewritesOf(revision)).len == 0) continue;
        try say.fail(io, "{s} is a path dependency, which Zig builds with its own manifest's pins, and they are behind the selection: raise them in {s}, or name it in bay.work, where bay --workspace tidy does", .{ revision.identity.name, revision.place.directory });
    }
}

/// Every pin of what is built: the main modules' and the selected revisions'.
fn builtPins(a: std.mem.Allocator, graph: select.Graph) ![]const select.Pin {
    var list: std.ArrayList(select.Pin) = .empty;
    for ([_][]const select.Revision{ graph.mains.values(), graph.selected.values() }) |revisions| for (revisions) |revision| try list.appendSlice(a, revision.pins);
    return list.items;
}

/// The one place of each package: the selected revision's, or the highest hash pinned for a main module.
/// Between equal versions of a main module, the hash the root names stands for it.
fn places(a: std.mem.Allocator, graph: select.Graph, chosen: []const []const u8) !std.array_hash_map.String(select.Place) {
    var result: std.array_hash_map.String(select.Place) = .empty;
    for (graph.selected.keys(), graph.selected.values()) |key, revision| try result.put(a, key, revision.place);
    var best: std.array_hash_map.String(select.Revision) = .empty;
    // A main module's one hash: the highest revision of it the built graph pins.
    for (try builtPins(a, graph)) |pin| {
        if (pin.place != .remote) continue;
        const revision = graph.read.get(pin.place.key()) orelse continue;
        const key = graph.keys.get(pin.place.key()).?; // safe: every place read has its key
        if (!graph.mains.contains(key)) continue;
        const entry = try best.getOrPut(a, key);
        const replace = !entry.found_existing or switch (revision.version.order(entry.value_ptr.version)) {
            .gt => true,
            .eq => named(chosen, revision.place.key()) and !named(chosen, entry.value_ptr.place.key()),
            .lt => false,
        };
        if (replace) entry.value_ptr.* = revision;
    }
    for (best.keys(), best.values()) |key, revision| try result.put(a, key, revision.place);
    // A main module that is a revision (an override by hash) is its own one hash.
    for (graph.mains.keys(), graph.mains.values()) |key, main| if (main.place == .remote) try result.put(a, key, main.place);
    return result;
}

fn named(chosen: []const []const u8, key: []const u8) bool {
    for (chosen) |place| if (std.mem.eql(u8, place, key)) return true;
    return false;
}

/// The root's own pins that name another revision than the selection's:
/// its manifest is the one its build reads, so each must name the one hash.
/// A member's pins are its own to tidy; its build reads a rewritten copy.
fn raises(r: Resolution) ![]const manifest.Repin {
    var list: std.ArrayList(manifest.Repin) = .empty;
    try raisesOf(r, &list, r.input.root, r.input.parsed);
    return list.toOwnedSlice(r.input.a);
}

fn raisesOf(r: Resolution, list: *std.ArrayList(manifest.Repin), directory: []const u8, parsed: manifest.Manifest) !void {
    for (manifest.Kind.graph) |kind| {
        const dependencies = parsed.list(kind);
        for (dependencies, try store.pins(r.input.a, directory, dependencies)) |dependency, pin| {
            if (pin.place != .remote) continue; // a path dependency names a directory, not a version
            const target = r.wanted(pin) orelse continue;
            if (target != .remote or std.mem.eql(u8, target.remote.hash, pin.place.remote.hash)) continue;
            // Selection never goes below a pin it counted: a lower one means the
            // graph read is not the one this manifest makes, so nothing is written.
            // Among commit pins the selection contains every commit pinned, whatever the versions say.
            const by_history = if (r.graph.keys.get(pin.place.key())) |key| r.graph.by_history.contains(key) else false;
            if (!by_history) if (r.graph.read.get(pin.place.key())) |pinned| if (r.graph.read.get(target.key())) |selected| {
                if (selected.version.order(pinned.version) == .lt) try say.fail(r.input.io, "{s}: {s} would go from {f} down to {f}, below what the manifest pins; the workspace holds another copy of a package, or its graph is stale", .{ directory, dependency.name, pinned.version, selected.version });
            };
            try list.append(r.input.a, .{ .directory = directory, .kind = kind, .from = dependency, .to = .{ .name = dependency.name, .lazy = dependency.lazy, .source = .{ .remote = .{ .url = target.remote.url, .hash = target.remote.hash } } } });
        }
    }
}

/// A copy of the package at `remote` with `rewrites` in its manifest, named by
/// its hash and the rewrites, so an unchanged selection reuses it.
fn writeFork(input: Input, packages: *store.Store, remote: select.Place.Remote, rewrites: []const manifest.Dependency) ![]const u8 {
    const directory = try std.Io.Dir.path.join(input.a, &.{ input.package, forks_directory, try input.a.print("{s}-{x}", .{ remote.hash, digestOf(rewrites) }) });
    try copyPackage(input, packages, .{ .remote = remote }, directory, &.{.{ .pins = rewrites }});
    return directory;
}

/// A copy of a main module's working tree with `rewrites` in its manifest.
fn writeWorkingFork(input: Input, packages: *store.Store, main: select.Revision, rewrites: []const manifest.Dependency) ![]const u8 {
    const directory = try std.Io.Dir.path.join(input.a, &.{ input.package, forks_directory, try input.a.print("{s}-working-{x}", .{ main.identity.name, digestOf(rewrites) }) });
    try copyPackage(input, packages, main.place, directory, &.{.{ .pins = rewrites }});
    return directory;
}

/// What a copy says in a manifest where its original says something else.
pub const Rewrite = struct {
    /// The manifest's directory in the package: its own, or that of a package nested in it.
    within: []const u8 = "",
    /// The entries of `.dependencies` that change.
    pins: []const manifest.Dependency,
    fingerprint: ?u64 = null,
};

/// The lock one bay holds in the package `input` names while it writes copies there, a build's
/// forks or a tool's packages; closing it lets it go.
pub fn lockCopies(input: Input) !Io.File {
    const held = try std.Io.Dir.path.join(input.a, &.{ input.package, forks_directory });
    try Io.Dir.cwd().createDirPath(input.io, held);
    return Io.Dir.cwd().createFile(input.io, try std.Io.Dir.path.join(input.a, &.{ held, "write.lock" }), .{ .lock = .exclusive, .truncate = false });
}

/// Makes `directory` a copy of the package at `place` with `rewrites` in its manifests. What a
/// hash names never changes, so its copy is made once. A working tree's is made again only
/// when the tree has changed since: the digest of what it was made from is kept beside it
/// (`<copy>.digest`), and a copy whose digest is the tree's is left as it is. A build reads
/// the copy while it compiles, and another resolve in the package (a step of the build that
/// runs bay) would otherwise replace its files under it ("file contents changed during
/// update").
pub fn copyPackage(input: Input, packages: *store.Store, place: select.Place, directory: []const u8, rewrites: []const Rewrite) !void {
    const a = input.a;
    const source = switch (place) {
        .remote => |remote| {
            if (try exists(input.io, directory)) return;
            return materialize(input, try packages.directoryOf(remote), directory, rewrites);
        },
        .directory => |source| source,
    };
    const marker = try a.print("{s}.digest", .{directory});
    const digest = try a.print("{x}", .{try treeDigest(input.io, a, source)});
    const made = if (intake.readFile(input.io, Io.Dir.cwd(), marker, a, .fromRaw(64))) |kept| std.mem.eql(u8, kept.readForParse(), digest) else |err| switch (err) {
        error.FileNotFound => false,
        else => |e| return e,
    };
    if (made and try exists(input.io, directory)) return;
    Io.Dir.cwd().deleteFile(input.io, marker) catch |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    };
    try materialize(input, source, directory, rewrites);
    try Io.Dir.cwd().writeFile(input.io, .{ .sub_path = marker, .data = digest });
}

fn exists(io: Io, path: []const u8) !bool {
    if (Io.Dir.cwd().access(io, path, .{})) |_| return true else |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    }
}

/// A digest of the files `copyTree` copies from `root`: each one's path, kind and contents (a
/// link's target), and whether it can be run where the system says so, in path order, so the
/// same tree digests the same whatever order its directory lists it in.
pub fn treeDigest(io: Io, a: std.mem.Allocator, root: []const u8) !u64 {
    var dir = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    const Entry = struct { path: []const u8, digest: u64 };
    var entries: std.ArrayList(Entry) = .empty;
    while (try walker.next(io)) |entry| {
        if (beside(entry.basename)) {
            if (entry.kind == .directory) walker.leave(io);
            continue;
        }
        var one = std.hash.Wyhash.init(@backingInt(entry.kind));
        switch (entry.kind) {
            .file => {
                try digestFile(io, dir, entry.path, &one);
                if (Io.File.Permissions.has_executable_bit)
                    one.update(&.{@intFromBool((try dir.statFile(io, entry.path, .{})).permissions.toMode() & 0o100 != 0)});
            },
            .sym_link => {
                var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
                one.update(buffer[0..try intake.readLink(dir, io, entry.path, &buffer)]);
            },
            else => {},
        }
        try entries.append(a, .{ .path = try a.dupe(u8, entry.path), .digest = one.final() });
    }
    std.mem.sortUnstable(Entry, entries.items, {}, struct {
        fn less(_: void, x: Entry, y: Entry) bool {
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.less);
    var digest = std.hash.Wyhash.init(0);
    for (entries.items) |entry| {
        digest.update(entry.path);
        digest.update(std.mem.asBytes(&entry.digest));
    }
    return digest.final();
}

/// The contents of the file at `path` in `dir`, read a buffer at a time into `digest`.
pub fn digestFile(io: Io, dir: Io.Dir, path: []const u8, digest: *std.hash.Wyhash) !void {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    var buffer: [64 * 1024]u8 = undefined;
    var reader = intake.readerStreaming(file, io, &.{});
    while (true) {
        const n = reader.interface.readSliceShort(&buffer) catch return reader.err orelse error.ReadFailed;
        digest.update(buffer[0..n]);
        if (n < buffer.len) break;
    }
}

fn digestOf(rewrites: []const manifest.Dependency) u64 {
    var digest = std.hash.Wyhash.init(0);
    for (rewrites) |rewrite| {
        digest.update(rewrite.name);
        digest.update(rewrite.source.remote.hash);
    }
    return digest.final();
}

/// Copies `source` to `directory` with `rewrites` in its manifests: written
/// beside and then renamed over any older copy, so a copy is never seen half made.
fn materialize(input: Input, source: []const u8, directory: []const u8, rewrites: []const Rewrite) !void {
    const a = input.a;
    const partial = try a.print("{s}.partial", .{directory});
    try Io.Dir.cwd().deleteTree(input.io, partial);
    try copyTree(input.io, a, source, partial);
    for (rewrites) |rewrite| {
        const manifest_path = try std.Io.Dir.path.join(a, &.{ partial, rewrite.within, "build.zig.zon" });
        var text = try a.dupeSentinel(u8, (try intake.readFile(input.io, Io.Dir.cwd(), manifest_path, a, .fromRaw(1 << 20))).readForParse(), 0);
        for (rewrite.pins) |pin| text = try manifest.put(a, text, .normal, pin);
        if (rewrite.fingerprint) |fingerprint| text = try manifest.setFingerprint(a, text, fingerprint);
        try Io.Dir.cwd().writeFile(input.io, .{ .sub_path = manifest_path, .data = text });
    }
    try Io.Dir.cwd().deleteTree(input.io, directory);
    try dirs.settle(input.io, partial, directory);
}

/// Copies a package's files from `from` to `to`, leaving out what building and
/// version control keep beside them: `.git`, `.zig-cache`, `zig-out`, `zig-pkg`.
pub fn copyTree(io: Io, a: std.mem.Allocator, from: []const u8, to: []const u8) !void {
    try Io.Dir.cwd().createDirPath(io, to);
    var source = try Io.Dir.cwd().openDir(io, from, .{ .iterate = true });
    defer source.close(io);
    var walker = try source.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (beside(entry.basename)) {
            if (entry.kind == .directory) walker.leave(io);
            continue;
        }
        const target = try std.Io.Dir.path.join(a, &.{ to, entry.path });
        switch (entry.kind) {
            .directory => try Io.Dir.cwd().createDirPath(io, target),
            .file, .sym_link => try copyEntry(io, source, entry.path, entry.kind, target),
            else => {},
        }
    }
}

/// Copies the file or the link at `path` in `source`, of `kind`, to `target`, whose folder is
/// there: a link as a link, to what it names.
fn copyEntry(io: Io, source: Io.Dir, path: []const u8, kind: Io.File.Kind, target: []const u8) !void {
    if (kind != .sym_link) return source.copyFile(path, Io.Dir.cwd(), target, io, .{});
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const link = try intake.readLink(source, io, path, &buffer);
    if (tree.units(buffer[0..link]) > tree.longest_target) try say.fail(io, "{s} is a link whose target is longer than the {d} units a link may have", .{ path, tree.longest_target });
    // Windows makes a link to a directory apart from one to a file: what it reaches says which.
    const to_directory = try tree.leadsToDirectory(io, source, path);
    // the copy's path is one found inside the directory it is copied from
    try Io.Dir.cwd().symLink(io, buffer[0..link], target, .{ .is_directory = to_directory });
}

/// Copies from `from` to `to` those of `paths` (each once, relative to `from`) that are there,
/// as git lists a tree: one deleted since is passed over, a folder it names (a submodule, a
/// repository of its own) is copied whole, and what `copyTree` leaves out is left out.
pub fn copyPaths(io: Io, a: std.mem.Allocator, from: []const u8, to: []const u8, paths: []const []const u8) !void {
    try Io.Dir.cwd().createDirPath(io, to);
    var source = try Io.Dir.cwd().openDir(io, from, .{});
    defer source.close(io);
    for (paths) |listed| {
        const path = std.mem.trimEnd(u8, listed, "/");
        var names = std.mem.splitScalar(u8, path, '/');
        const left_out = while (names.next()) |name| {
            if (beside(name)) break true;
        } else false;
        if (left_out) continue;
        const stat = airlock.stat(io, source, path, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.NameTooLong => continue,
            else => |e| return e,
        };
        const target = try std.Io.Dir.path.join(a, &.{ to, path });
        switch (stat.kind) {
            .directory => {
                // A file git still tracks may be a folder now, whose own files are listed.
                const inside = try a.print("{s}/", .{path});
                const listed_inside = for (paths) |other| {
                    if (other.len > inside.len and std.mem.startsWith(u8, other, inside)) break true;
                } else false;
                if (!listed_inside) try copyTree(io, a, try std.Io.Dir.path.join(a, &.{ from, path }), target);
            },
            .file, .sym_link => {
                if (std.Io.Dir.path.dirname(target)) |folder| try Io.Dir.cwd().createDirPath(io, folder);
                try copyEntry(io, source, path, stat.kind, target);
            },
            else => {},
        }
    }
}

test "a link to a name longer than any, or to nothing, is copied as the link it is" {
    // Not every account may make a link on Windows.
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "from/folder");
    const past: [256]u8 = @splat('n');
    const links = [_][2][]const u8{ .{ "long", &past }, .{ "under", "folder/" ++ &past ++ "/x" }, .{ "none", "missing" }, .{ "there", "folder" } };
    for (links) |link| try tmp.dir.symLink(io, link[1], try a.print("from/{s}", .{link[0]}), .{});
    const where = try tmp.dir.realPathFileAlloc(io, ".", a);
    try copyTree(io, a, try std.Io.Dir.path.join(a, &.{ where, "from" }), try std.Io.Dir.path.join(a, &.{ where, "to" }));
    var copy = try tmp.dir.openDir(io, "to", .{});
    defer copy.close(io);
    for (links) |link| {
        var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
        try std.testing.expectEqualStrings(link[1], buffer[0..try intake.readLink(copy, io, link[0], &buffer)]);
        try std.testing.expectEqual(std.mem.eql(u8, link[0], "there"), try tree.leadsToDirectory(io, copy, link[0]));
    }
}

test "a copy of the paths git lists holds those that are there, a folder it lists whole, and nothing else" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "from/src", "from/part/deep", "from/was", "from/zig-out" }) |path| try tmp.dir.createDirPath(io, path);
    for ([_][]const u8{ "from/src/a", "from/part/deep/b", "from/was/c", "from/was/unlisted", "from/unlisted", "from/zig-out/d" }) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = path });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try copyPaths(io, a, try std.Io.Dir.path.join(a, &.{ root, "from" }), try std.Io.Dir.path.join(a, &.{ root, "to" }), &.{ "src/a", "gone", "src/a/gone", "part/", "was", "was/c", "zig-out/d" });
    for ([_][]const u8{ "src/a", "part/deep/b", "was/c" }) |path| {
        const written = try tmp.dir.readFileAlloc(io, try a.print("to/{s}", .{path}), a, .limited(64));
        try std.testing.expectEqualStrings(try a.print("from/{s}", .{path}), written);
    }
    for ([_][]const u8{ "to/unlisted", "to/was/unlisted", "to/gone", "to/zig-out" }) |path| try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, path, .{}));
}

/// Deletes from `root` what `copyTree` would copy from it, each file and link and each folder
/// left empty, so a copy made over it holds what it was made from and no more. Where there is no
/// `root` yet (the clone of a repository that has not committed the package), nothing.
pub fn clearTree(io: Io, a: std.mem.Allocator, root: []const u8) !void {
    var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |e| return e,
    };
    defer dir.close(io);
    var files: std.ArrayList([]const u8) = .empty;
    var folders: std.ArrayList([]const u8) = .empty;
    {
        var walker = try dir.walk(a);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (beside(entry.basename)) {
                if (entry.kind == .directory) walker.leave(io);
                continue;
            }
            try (if (entry.kind == .directory) &folders else &files).append(a, try a.dupe(u8, entry.path));
        }
    }
    // A link goes and what it names stays (`deleteTree` follows none).
    for (files.items) |path| try dir.deleteTree(io, path);
    // A folder comes before what is in it, so the deepest goes first.
    while (folders.pop()) |path| dir.deleteDir(io, path) catch |err| switch (err) {
        error.DirNotEmpty => {},
        else => |e| return e,
    };
}

test "a root outside the package is resolved from its own directory, and what bay writes for it is in the package" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: @import("packages_fixture.zig").Packages = try .init(a);
    defer p.deinit();
    try p.write("app", "app", "0.1.0", "");
    const old = try p.pinned("c", "0.1.0", 'A', "");
    const new = try p.pinned("c", "0.1.1", 'A', "");
    const behind = try p.pinned("behind", "0.1.0", 'A', try a.print(".dependencies = .{{ {s} }}", .{old}));
    try p.write("elsewhere/part", "part", "0.1.0", "");
    try p.write("elsewhere/gate", "gate", "0.1.0", try a.print(".dependencies = .{{ {s}{s}.part = .{{ .path = \"../part\" }} }}", .{ behind, new }));
    const r = try resolveFrom(try p.input("elsewhere/gate"), try p.stored());
    // Its path dependency is read beside it, and its pins from the package's store.
    try std.testing.expect(r.graph.read.contains(try p.path("elsewhere/part")));
    try std.testing.expectEqual(0, r.raises.len);
    const forked = try r.forks(.package);
    try std.testing.expectEqual(1, forked.len);
    try std.testing.expect(std.mem.startsWith(u8, forked[0], try a.print("--fork={s}", .{try p.path("app/" ++ forks_directory)})));
    try std.testing.expectError(error.FileNotFound, p.dir().access(p.io, "elsewhere/gate/.zig-cache", .{}));
}

test "what a build has Zig unpack is what it takes by hash, lazy or not, less what a fork stands for" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: @import("packages_fixture.zig").Packages = try .init(a);
    defer p.deinit();
    const old = try p.pinned("c", "0.1.0", 'A', "");
    const new = try p.pinned("c", "0.1.1", 'A', "");
    const developed = try p.pinned("d", "0.1.0", 'A', "");
    const nameless = "N-V-__8AAIMAbQDh5mA2AUF0Pyrm-UxpzkldsIiukdrGCem4";
    // Behind the selection, so Zig reads a fork of it.
    const behind = try p.pinned("behind", "0.1.0", 'A', try a.print(".dependencies = .{{ {s} .image = .{{ .url = \"https://example.invalid/image.tar.gz\", .hash = \"{s}\", .lazy = true }} }}", .{ old, nameless }));
    try p.write("app", "app", "0.1.0", try a.print(".dependencies = .{{ {s}{s} }}, .dev_dependencies = .{{ {s} }}", .{ behind, new, developed }));
    const r = try resolveFrom(try p.input("app"), try p.stored());
    for ([_]Build{ .package, .development }) |build| {
        const taken = try r.unpacked(build);
        try std.testing.expectEqual(@as(usize, if (build == .development) 3 else 2), taken.len);
        for (taken) |remote| {
            const expected = std.mem.startsWith(u8, remote.hash, "c-0.1.1-") or std.mem.eql(u8, remote.hash, nameless) or
                (build == .development and std.mem.startsWith(u8, remote.hash, "d-0.1.0-"));
            try std.testing.expect(expected);
        }
    }
}

test "what a root only develops with decides nothing of an install of it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: @import("packages_fixture.zig").Packages = try .init(a);
    defer p.deinit();
    // Two contents of c 0.1.0, one of them named by the root's development pin.
    const one = try p.pinned("c", "0.1.0", 'A', "");
    const x = try p.pinned("x", "0.1.0", 'A', try a.print(".dependencies = .{{ {s} }}", .{one}));
    const y = try p.pinned("y", "0.1.0", 'A', try a.print(".dependencies = .{{ {s} }}", .{try p.pinned("c", "0.1.0", 'B', "")}));
    try p.write("app", "app", "0.1.0", try a.print(".dependencies = .{{ {s}{s} }}, .dev_dependencies = .{{ {s} }}", .{ x, y, one }));
    const input = try p.input("app");
    const developed = try resolveFrom(input, try p.stored());
    try std.testing.expectEqual(null, developed.graph.problem);
    try std.testing.expectError(error.Reported, resolveFrom(input.installed(), try p.stored()));
}

test "a tree laid over another holds its own files and links, and none of the other's but what copying leaves out" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "from/now", "to/.git", "to/now", "to/gone", "to/kept/zig-pkg" }) |path| try tmp.dir.createDirPath(io, path);
    try tmp.dir.writeFile(io, .{ .sub_path = "from/now/file", .data = "new" });
    for ([_][]const u8{ "to/now/file", "to/gone/file", "to/.git/HEAD", "to/kept/zig-pkg/file" }) |path| try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "old" });
    for ([_][]const u8{ "from/link", "to/link", "to/other" }) |path| tmp.dir.symLink(io, "now/file", path, .{}) catch |err| switch (err) {
        // Windows makes a link only with a privilege.
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const to = try std.Io.Dir.path.join(a, &.{ root, "to" });
    try clearTree(io, a, to);
    try copyTree(io, a, try std.Io.Dir.path.join(a, &.{ root, "from" }), to);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const target = buffer[0..try tmp.dir.readLink(io, "to/link", &buffer)];
    // Windows keeps a link's target with its own separators.
    std.mem.replaceScalar(u8, target, '\\', '/');
    try std.testing.expectEqualStrings("now/file", target);
    try std.testing.expectEqualStrings("new", try tmp.dir.readFileAlloc(io, "to/now/file", a, .limited(16)));
    for ([_][]const u8{ "to/gone", "to/other" }) |path| try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, path, .{}));
    for ([_][]const u8{ "to/.git/HEAD", "to/kept/zig-pkg/file" }) |path| try tmp.dir.access(io, path, .{});
    // One that is not there yet holds nothing to clear.
    try clearTree(io, a, try std.Io.Dir.path.join(a, &.{ root, "none" }));
}

/// Whether a copy leaves out what is named `name`: what building and version control keep
/// beside a package's files.
pub fn beside(name: []const u8) bool {
    for ([_][]const u8{ ".git", ".zig-cache", "zig-out", "zig-pkg" }) |kept| if (std.mem.eql(u8, name, kept)) return true;
    return false;
}

/// The revisions that pin `place`, as a person reads them.
fn pinners(a: std.mem.Allocator, graph: select.Graph, place: select.Place) ![]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (graph.read.values()) |revision| for (revision.pins) |pin| if (std.mem.eql(u8, pin.place.key(), place.key())) {
        try names.append(a, try a.print("{s} {f}", .{ revision.identity.name, revision.version }));
    };
    return if (names.items.len == 0) "the package" else std.mem.join(a, ", ", names.items);
}

/// A revision as a path names it: its name and version, and its directory where it is
/// read from one (a workspace member, a path pin), which no URL or commit names.
fn label(a: std.mem.Allocator, revision: select.Revision) ![]const u8 {
    return switch (revision.place) {
        .directory => |directory| a.print("{s} {f} (at {s})", .{ revision.identity.name, revision.version, directory }),
        .remote => a.print("{s} {f}", .{ revision.identity.name, revision.version }),
    };
}

/// The shortest chain of pins from a main module to `place`, each revision named, as
/// selection reads it: every pin of a main module, a dependency's own pins only (never
/// its development ones). Empty where no chain reaches it.
fn pathTo(a: std.mem.Allocator, graph: select.Graph, place: select.Place) ![]const u8 {
    const Step = struct { revision: select.Revision, path: []const u8, main: bool };
    var queue: std.ArrayList(Step) = .empty;
    var seen: std.array_hash_map.String(void) = .empty;
    for (graph.mains.values()) |main| {
        try queue.append(a, .{ .revision = main, .path = try label(a, main), .main = true });
        try seen.put(a, main.place.key(), {});
    }
    var at: usize = 0;
    while (at < queue.items.len) : (at += 1) {
        const step = queue.items[at];
        for (step.revision.pins) |pin| {
            if (pin.dev and !step.main) continue;
            if (std.mem.eql(u8, pin.place.key(), place.key())) return step.path;
            if (seen.contains(pin.place.key())) continue;
            try seen.put(a, pin.place.key(), {});
            const next = graph.read.get(pin.place.key()) orelse continue;
            try queue.append(a, .{ .revision = next, .path = try a.print("{s} > {s}", .{ step.path, try label(a, next) }), .main = false });
        }
    }
    return "";
}

/// Where a refusal says a place is pinned: by whom, and the chain that reaches it.
fn pinnedBy(a: std.mem.Allocator, graph: select.Graph, place: select.Place) ![]const u8 {
    const path = try pathTo(a, graph, place);
    const by = try pinners(a, graph, place);
    if (path.len == 0) return by;
    return a.print("{s}; reached by {s}", .{ by, path });
}

/// A revision as a refusal names it: its commit and its URL, or its URL alone.
fn described(a: std.mem.Allocator, revision: select.Revision) ![]const u8 {
    const url = switch (revision.place) {
        .remote => |remote| remote.url,
        .directory => |directory| directory,
    };
    const commit = revision.commit orelse return url;
    const tag = if (revision.release) " (a release)" else "";
    return a.print("{s}{s} ({s})", .{ commit.id[0..@min(12, commit.id.len)], tag, url });
}

/// Why there is no selection, in a sentence, ending the command.
fn refuse(a: std.mem.Allocator, io: Io, graph: select.Graph, problem: select.Problem) !noreturn {
    switch (problem) {
        .same_version => |p| {
            for ([_]select.Place{ p.first, p.second }) |place| try say.note(io, "{s} {f} at {s}, pinned by {s}", .{ p.name, p.version, place.key(), try pinnedBy(a, graph, place) });
            try say.fail(io, "{s} {f} is two contents: a version names one, so the one meant is not known. Pin the one meant in .dependencies or .overrides, develop {s} in a workspace, or give each change its own version", .{ p.name, p.version, p.name });
        },
        .incompatible => |p| try say.fail(io, "{s} asks for {s} {f}, but {s} {f} is selected, a different line (below 1.0, a new minor is a new line): move {s} to {s} {f}, or name {s} in .coexist", .{ p.by, p.name, p.wanted, p.name, p.selected, p.by, p.name, p.selected, p.name }),
        .cycle => |p| try say.fail(io, "{s} and what it depends on depend on each other: a ring of dependencies cannot be built", .{p.name}),
        .diverged => |p| {
            for (p.heads) |head| try say.note(io, "{s} at {s}, pinned by {s}", .{ p.name, try described(a, head), try pinnedBy(a, graph, head.place) });
            try say.fail(io, "{s} is pinned at commits that diverge: none contains the others, so none is the newest. Pin a commit that contains both, or name the one meant in .overrides", .{p.name});
        },
        .unordered => |p| {
            for ([_]select.Revision{ p.commit, p.other }) |revision| try say.note(io, "{s} at {s}, pinned by {s}", .{ p.name, try described(a, revision), try pinnedBy(a, graph, revision.place) });
            try say.fail(io, "{s} is pinned at a commit and by a URL that names no commit, which its history cannot order: pin it by git at both, or name the one meant in .overrides", .{p.name});
        },
    }
}
