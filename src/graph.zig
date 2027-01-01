//! Seeing a resolved graph and keeping it: `bay tree` shows it as Cargo's
//! `cargo tree` and Go's `go mod graph` do, `bay outdated` names newer
//! releases, `bay vendor` keeps every package a build uses in the project.
const std = @import("std");
const intake = @import("intake.zig");
const builtin = @import("builtin");
const Io = std.Io;
const manifest = @import("manifest.zig");
const select = @import("select.zig");
const resolve = @import("resolve.zig");
const store = @import("store.zig");
const remotes = @import("remote.zig");
const say = @import("say.zig");
const root = @import("root.zig");
const tool_graph = @import("tool_graph.zig");
const published = @import("published.zig");
const upstream = @import("upstream.zig");
const document = @import("document.zig");

pub const TreeOptions = struct {
    /// Only the paths from the package to this one: `--why <name>`.
    why: ?[]const u8 = null,
    /// Only the packages pinned at more than one revision, and who pins each: `--duplicates`.
    duplicates: bool = false,
};

/// `bay tree`: what the package builds with, from its own pins down; a package
/// shown before is marked `(*)` and not expanded again. Then a section for each of `tools`,
/// what it is built with: its graph is its own, so what is shown before in another is not.
pub fn tree(r: resolve.Resolution, tools: []const tool_graph.Tool, options: TreeOptions) !void {
    const a = r.input.a;
    if (options.duplicates) {
        var any = try duplicates(r, "");
        for (tools) |tool| if (try duplicates(tool.resolution, try titled(a, tool))) {
            any = true;
        };
        if (!any) try say.note(r.input.io, "every package is pinned at one revision", .{});
        return;
    }
    var shown: std.array_hash_map.String(void) = .empty;
    var path: std.ArrayList([]const u8) = .empty;
    var found = false;
    for (manifest.Kind.graph) |kind| {
        const dependencies = r.input.parsed.list(kind);
        if (dependencies.len == 0) continue;
        if (options.why == null) try say.out(r.input.io, "{s}{s}\n", .{ r.input.parsed.name, if (kind == .dev) " (development)" else "" });
        for (try store.pins(a, r.input.root, dependencies)) |pin| if (try branch(r, r.input.parsed.name, pin, 1, &shown, &path, options.why)) {
            found = true;
        };
    }
    for (tools) |tool| {
        const own = tool.revision();
        const title = try a.print("{s}{s}", .{ r.input.parsed.name, try titled(a, tool) });
        const itself = if (options.why) |name| std.mem.eql(u8, name, own.identity.name) else false;
        if (itself) found = true;
        if (options.why == null or itself) try say.out(r.input.io, "{s}\n", .{title});
        shown.clearRetainingCapacity();
        // A workspace member's own revision holds what it is only developed with too.
        for (own.pins) |pin| if (!pin.dev and try branch(tool.resolution, title, pin, 1, &shown, &path, options.why)) {
            found = true;
        };
    }
    if (options.why) |name| if (!found) try say.note(r.input.io, "{s} builds with no {s}", .{ r.input.parsed.name, name });
}

/// `bay tree --json`: the package's own graph, then each of `tools`' own, every package once in each.
pub fn treeDocument(r: resolve.Resolution, tools: []const tool_graph.Tool) !document.Tree {
    const a = r.input.a;
    var graphs: std.ArrayList(document.Tree.Graph) = .empty;
    var own: Flat = .{ .r = r };
    const needs = try own.ids(try store.pins(a, r.input.root, r.input.parsed.normal));
    const develops = try own.ids(try store.pins(a, r.input.root, r.input.parsed.dev));
    try graphs.append(a, .{ .needs = needs, .develops = develops, .packages = try own.all() });
    for (tools) |tool| {
        var flat: Flat = .{ .r = tool.resolution };
        const itself = try flat.put(.{ .key = tool.entry.name, .place = tool.place }, tool.revision());
        try graphs.append(a, .{ .tool = tool.entry.name, .needs = try a.dupe([]const u8, &.{itself}), .packages = try flat.all() });
    }
    return .{ .package = r.input.parsed.name, .graphs = graphs.items };
}

/// A graph's packages, each once, in the order they are first reached.
const Flat = struct {
    r: resolve.Resolution,
    packages: std.array_hash_map.String(document.Tree.Package) = .empty,
    /// Those put whose own pins are not followed yet.
    pending: std.ArrayList(select.Revision) = .empty,

    /// The ids of what `pins` take, each put among the packages. What is only for a dependency's
    /// own development no build of this package contains.
    fn ids(flat: *Flat, pins: []const select.Pin) ![]const []const u8 {
        var found: std.ArrayList([]const u8) = .empty;
        for (pins) |pin| {
            if (pin.dev) continue;
            const revision = flat.r.graph.resolve(pin.place) orelse continue;
            try found.append(flat.r.input.a, try flat.put(pin, revision));
        }
        return found.items;
    }

    fn put(flat: *Flat, pin: select.Pin, revision: select.Revision) ![]const u8 {
        const a = flat.r.input.a;
        const id = revision.place.key();
        const entry = try flat.packages.getOrPut(a, id);
        if (entry.found_existing) return id;
        const known = try upstream.named(a, pin, revision);
        entry.value_ptr.* = .{ .id = id, .name = known.name, .version = known.version, .tag = known.tag, .url = known.url, .hash = known.hash, .path = known.path, .needs = &.{} };
        try flat.pending.append(a, revision);
        return id;
    }

    /// Every package, once what each takes is followed to its end.
    fn all(flat: *Flat) ![]const document.Tree.Package {
        while (flat.pending.pop()) |revision| {
            const needs = try flat.ids(revision.pins);
            flat.packages.getPtr(revision.place.key()).?.needs = needs; // safe: `put` had it there first
        }
        return flat.packages.values();
    }
};

/// What says a tool's graph is meant, after a name: ` (tool preflight 0.24.1)`.
fn titled(a: std.mem.Allocator, tool: tool_graph.Tool) ![]const u8 {
    const own = tool.revision();
    return a.print(" (tool {s} {f})", .{ own.identity.name, own.version });
}

/// Whether `revision`, had by `pin`, is the package asked for as `name`: by its own name, or, a
/// package with no manifest to name it, by the key pinning it, which is what `tree` shows.
fn called(revision: select.Revision, pin: select.Pin, name: []const u8) bool {
    return switch (revision.place) {
        .remote => |remote| std.mem.eql(u8, if (store.unnamed(remote.hash)) pin.key else revision.identity.name, name),
        .directory => std.mem.eql(u8, revision.identity.name, name),
    };
}

/// One pin of a graph and what is below it; `from` names what the graph is of, where a path
/// starts. Whether it printed anything.
fn branch(r: resolve.Resolution, from: []const u8, pin: select.Pin, depth: usize, shown: *std.array_hash_map.String(void), path: *std.ArrayList([]const u8), why: ?[]const u8) !bool {
    const a = r.input.a;
    const revision = r.graph.resolve(pin.place) orelse return false;
    // A package with no manifest is known by the key pinning it and the tag its URL names.
    const line = switch (revision.place) {
        .remote => |remote| if (store.unnamed(remote.hash)) try a.print("{s} {s}", .{ try upstream.label(a, pin.key, remote.url), remote.hash }) else null,
        .directory => null,
    } orelse try a.print("{s} {f} {s}", .{ revision.identity.name, revision.version, describe(revision) });
    try path.append(a, line);
    defer _ = path.pop();
    if (why) |name| {
        if (called(revision, pin, name)) {
            for (path.items, 0..) |step, i| try say.out(r.input.io, "{s}{s}", .{ if (i == 0) from else "", try a.print(" -> {s}", .{step}) });
            try say.out(r.input.io, "\n", .{});
            return true;
        }
    } else {
        const again = (try shown.getOrPut(a, revision.place.key())).found_existing;
        try say.out(r.input.io, "{s}{s}{s}\n", .{ try indent(a, depth), line, if (again and ships(revision)) " (*)" else "" });
        if (again) return true;
    }
    var printed = why == null;
    // Selection refuses a ring, so every path ends; --why follows only those that reach the package named.
    for (revision.pins) |child| {
        if (child.dev) continue; // a member's own tools, which no build of this package contains
        if (why) |name| if (!try reaches(r, child, name, shown)) continue;
        if (try branch(r, from, child, depth + 1, shown, path, why)) printed = true;
    }
    return printed;
}

/// Whether a revision has pins beside those of its own development.
fn ships(revision: select.Revision) bool {
    for (revision.pins) |pin| if (!pin.dev) return true;
    return false;
}

/// Whether a pin leads to the package `name`; `known` keeps the places found not to.
fn reaches(r: resolve.Resolution, pin: select.Pin, name: []const u8, known: *std.array_hash_map.String(void)) !bool {
    const revision = r.graph.resolve(pin.place) orelse return false;
    if (called(revision, pin, name)) return true;
    if (known.contains(revision.place.key())) return false;
    for (revision.pins) |child| if (!child.dev and try reaches(r, child, name, known)) return true;
    try known.put(r.input.a, revision.place.key(), {});
    return false;
}

/// How a revision is had: a directory, or its hash.
fn describe(revision: select.Revision) []const u8 {
    return switch (revision.place) {
        .directory => |directory| directory,
        .remote => |remote| remote.hash,
    };
}

fn indent(a: std.mem.Allocator, depth: usize) ![]const u8 {
    const text = try a.alloc(u8, depth * 2);
    @memset(text, ' ');
    return text;
}

/// Every package the graph pins at more than one revision: the one built, and
/// which packages pin each other one. `of` follows each package's name, saying whose graph it
/// is; whether there was one.
fn duplicates(r: resolve.Resolution, of: []const u8) !bool {
    const a = r.input.a;
    var pinners: std.array_hash_map.String(std.ArrayList([]const u8)) = .empty;
    for (r.graph.read.values()) |revision| for (revision.pins) |pin| {
        const entry = try pinners.getOrPut(a, pin.place.key());
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(a, try a.print("{s} {f}", .{ revision.identity.name, revision.version }));
    };
    var groups: std.array_hash_map.String(std.ArrayList(select.Revision)) = .empty;
    for (r.graph.read.keys(), r.graph.read.values()) |place, revision| {
        const entry = try groups.getOrPut(a, r.graph.keys.get(place).?); // safe: every place read has its key
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(a, revision);
    }
    var any = false;
    for (groups.keys(), groups.values()) |key, revisions| {
        if (revisions.items.len < 2) continue;
        any = true;
        const built = r.places.get(key);
        try say.out(r.input.io, "{s}{s}\n", .{ revisions.items[0].identity.name, of });
        for (revisions.items) |revision| {
            const chosen = built != null and std.mem.eql(u8, built.?.key(), revision.place.key());
            const by = if (pinners.get(revision.place.key())) |list| try std.mem.join(a, ", ", list.items) else "the package";
            try say.out(r.input.io, "  {f} {s}{s}, pinned by {s}\n", .{ revision.version, revision.place.key(), if (chosen) " (built)" else "", by });
        }
    }
    return any;
}

/// `bay outdated`: each package the builds use whose remote has a newer
/// release, and each built at a version its newest release retracts. A package with
/// no manifest is compared by the tag its URL names against its repository's tags
/// (`upstream.zig`). A prebuilt is not listed, as no version protocol is common to
/// its sources, and bay says so; any other package bay cannot check is named. A tool is
/// compared itself; what is inside one moves with its next release, so none of it is listed.
/// Each is said as it is found, or all as one document.
pub fn outdated(r: resolve.Resolution, how: document.How) !void {
    const a = r.input.a;
    const io = r.input.io;
    var behind: Behind = .{ .io = io, .a = a, .how = how };
    const scratch = try std.Io.Dir.path.join(a, &.{ r.input.package, ".zig-cache", "bay", "add" });
    var roots: std.array_hash_map.String([]const u8) = .empty;
    var prebuilts: std.array_hash_map.String(void) = .empty;
    for ([_][]const select.Revision{ r.graph.mains.values(), r.graph.selected.values() }) |revisions| for (revisions) |revision| for (revision.pins) |pin| {
        if (pin.place == .remote and pin.place.remote.prebuilt != null) {
            try prebuilts.put(a, pin.key, {});
            // A NuGet pin's root is a pin too: listed with it, by the URL and digest it names.
            switch (pin.place.remote.prebuilt.?.publisher) {
                .nuget => |given| if (given) |signed| try roots.put(a, pin.key, try a.print("{s} (sha256 {x})", .{ signed.url, &signed.sha256 })),
                else => {},
            }
        }
    };
    var compared: std.array_hash_map.String(select.Revision) = .empty;
    for (r.graph.selected.values()) |selected| try compared.put(a, selected.place.key(), selected);
    for (try store.pins(a, r.input.root, r.input.parsed.tools)) |pin| {
        if (pin.place != .remote) continue;
        if (pin.place.remote.prebuilt != null) try prebuilts.put(a, pin.key, {}) else try compared.put(a, pin.place.key(), try r.store.load(pin.place));
    }
    const named = try upstream.keys(a, r.graph);
    for (compared.values()) |selected| {
        const remote = switch (selected.place) {
            .remote => |remote| remote,
            .directory => continue,
        };
        if (remote.prebuilt != null) continue;
        if (store.unnamed(remote.hash)) {
            try upstreamOutdated(r, named.get(remote.hash) orelse remote.hash, remote.url, &behind);
            continue;
        }
        // A package pinned by a GitHub archive has its releases in the repository the archive comes from.
        const url = if (std.mem.startsWith(u8, remote.url, "git+")) remote.url else (try upstream.of(a, remote.url)).tags orelse {
            try behind.unchecked.append(a, .{ .name = selected.identity.name, .why = "pinned by a URL that names no repository bay lists" });
            continue;
        };
        const latest = switch (try published.newest(io, a, r.input.zig, r.store, scratch, url, .offered)) {
            .release => |found| found,
            .none, .young => continue,
            .unread => |what| {
                try behind.unchecked.append(a, .{ .name = selected.identity.name, .why = switch (what) {
                    .remote => "its repository could not be read",
                    .release => "its newest release could not be read",
                } });
                continue;
            },
        };
        const retraction = remotes.retractionOf(latest.retracted, selected.version);
        const newer = latest.version.order(selected.version) == .gt;
        if (retraction == null and !newer) continue;
        const version = try a.print("{f}", .{latest.version});
        try behind.add(.{
            .name = selected.identity.name,
            .version = try a.print("{f}", .{selected.version}),
            .newest = if (newer) version else null,
            .tag = if (newer) latest.tag else null,
            .new_line = newer and !select.sameLine(latest.version, selected.version),
            .retracted_by = if (retraction != null) version else null,
            .reason = if (retraction) |why| why.reason else null,
        });
    }
    const all = behind.unchecked.items.len == 0 and prebuilts.count() == 0;
    if (behind.found.items.len == 0) try say.note(io, "every package {s}is at its newest release, and none is retracted", .{if (all) "" else "checked "});
    if (behind.unchecked.items.len != 0) {
        const names = try a.alloc([]const u8, behind.unchecked.items.len);
        for (names, behind.unchecked.items) |*name, one| name.* = try a.print("{s} ({s})", .{ one.name, one.why });
        try say.note(io, "not checked: {s}", .{try std.mem.join(a, "; ", names)});
    }
    if (prebuilts.count() != 0) try say.note(io, "not listed, as prebuilts follow no version bay can read: {s}; bay update <name> <bay+https://…> moves one", .{try std.mem.join(a, ", ", prebuilts.keys())});
    for (roots.keys(), roots.values()) |key, held| try say.note(io, "{s}'s signature is held to the root {s}; a new root is pinned by bay add again, with --nuget-root", .{ key, held });
    if (how == .json) try document.write(io, a, document.Outdated{ .package = r.input.parsed.name, .packages = behind.found.items, .unchecked = behind.unchecked.items, .prebuilts = prebuilts.keys() });
}

/// What `bay outdated` finds: said at once where a person reads it, and kept for the document.
const Behind = struct {
    io: Io,
    a: std.mem.Allocator,
    how: document.How,
    found: std.ArrayList(document.Outdated.Behind) = .empty,
    unchecked: std.ArrayList(document.Unchecked) = .empty,

    fn add(behind: *Behind, one: document.Outdated.Behind) !void {
        try behind.found.append(behind.a, one);
        if (behind.how == .json) return;
        const io = behind.io;
        if (one.retracted_by) |by| try say.out(io, "{s} {s} is retracted by its release {s}{s}{s}\n", .{ one.name, one.version, by, if (one.reason == null) "" else ": ", one.reason orelse "" });
        const newest = one.newest orelse return;
        if (one.patches) |patches|
            try say.out(io, "{s} {s} + {d} patch{s} -> {s} (an upstream with no manifest; retrofit applies its patches to the new tag only if each still applies exactly)\n", .{ one.name, one.version, patches, if (patches == 1) "" else "es", newest })
        else if (one.upstream)
            try say.out(io, "{s} {s} -> {s} (an upstream with no manifest)\n", .{ one.name, one.version, newest })
        else
            try say.out(io, "{s} {s} -> {s} (tag {s}{s})\n", .{ one.name, one.version, newest, one.tag orelse newest, if (one.new_line) ", a new line" else "" });
    }
};

/// Finds whether the upstream pinned as `key` at `url` has a newer tag; what keeps bay from
/// knowing goes in `behind.unchecked`.
fn upstreamOutdated(r: resolve.Resolution, key: []const u8, url: []const u8, behind: *Behind) !void {
    const a = r.input.a;
    const from = try upstream.of(a, url);
    const reason: []const u8 = reason: {
        const tag = from.tag orelse break :reason "its URL names no tag";
        const tags = from.tags orelse break :reason "its URL names no repository bay lists";
        if (upstream.numbered(tag) == null) break :reason try a.print("its tag {s} is not a version", .{tag});
        // A remote that cannot be read has said why.
        const listed = published.offered(r.input.io, a, r.store, tags) catch |err| switch (err) {
            error.Reported => break :reason "its repository's tags could not be read",
            else => |e| return e,
        };
        const newest = upstream.newer(tag, listed.aged) orelse return;
        const patches = try patchesOf(r, key);
        return behind.add(.{ .name = key, .version = tag, .newest = newest, .tag = newest, .upstream = true, .patches = if (patches == 0) null else patches });
    };
    try behind.unchecked.append(a, .{ .name = key, .why = reason });
}

/// How many patches the root keeps over the upstream it pins as `key`: the `.patch` files
/// in `patches/<key>`, where a package keeps the series retrofit applies in its build.
fn patchesOf(r: resolve.Resolution, key: []const u8) !usize {
    const io = r.input.io;
    var dir = Io.Dir.cwd().openDir(io, try std.Io.Dir.path.join(r.input.a, &.{ r.input.root, "patches", key }), .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return 0,
        else => |e| return e,
    };
    defer dir.close(io);
    var count: usize = 0;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".patch")) count += 1;
    }
    return count;
}

/// The hosts a vendored `zig-pkg` builds on.
pub const Hosts = enum {
    /// What the builds take besides the revisions selection reads, a package with no
    /// manifest or a lazy one, their configuration on this host brings (`main.zig`'s vendor).
    this_host,
    /// Every package below every revision, lazy ones included: what a build on any host
    /// may ask for. One revision is fetched at a time, so a failure names its package.
    all_hosts,
};

/// `bay vendor`'s first half: every revision selection reads to choose the graph and the graph
/// of each of `tools`, unpacked into the project's `zig-pkg`, which both its builds use and Zig
/// reads before any network, so the project resolves with no remote reachable.
pub fn vendor(r: resolve.Resolution, tools: []const tool_graph.Tool, hosts: Hosts) !void {
    var unpacked: std.array_hash_map.String(void) = .empty;
    try unpackGraph(r, r.graph.read.values(), hosts, &unpacked);
    try unpackTools(tools, hosts, &unpacked);
    try say.note(r.input.io, "{d} packages vendored into {s}", .{ unpacked.count(), try std.Io.Dir.path.join(r.input.a, &.{ r.input.package, "zig-pkg" }) });
}

/// `bay fetch`'s half of it: what each of `tools` is copied from, in the project's `zig-pkg`,
/// where the development build's copies are made from it. No build of Zig's takes the originals,
/// so none would put them there.
pub fn fetchTools(tools: []const tool_graph.Tool) !void {
    if (tools.len == 0) return;
    var unpacked: std.array_hash_map.String(void) = .empty;
    try unpackTools(tools, .this_host, &unpacked);
}

/// Each tool and the revisions its graph reads, unpacked graph by graph: two of them may pin one
/// version of a package at two hashes, which one build of Zig's may refuse.
fn unpackTools(tools: []const tool_graph.Tool, hosts: Hosts, unpacked: *std.array_hash_map.String(void)) !void {
    for (tools) |tool| {
        const revisions = try std.mem.concat(tool.resolution.input.a, select.Revision, &.{ &.{tool.revision()}, tool.resolution.graph.read.values() });
        try unpackGraph(tool.resolution, revisions, hosts, unpacked);
    }
}

/// The packages of `revisions`, of the graph `r`, that are not in `unpacked`, unpacked into
/// `zig-pkg` and put in it: what Zig would unpack from its cache is filled from the machine's own
/// copies where it can be (`Store.fill`), the packages with no manifest they pin among it; Zig then
/// runs over them all and brings the rest.
fn unpackGraph(r: resolve.Resolution, revisions: []const select.Revision, hosts: Hosts, unpacked: *std.array_hash_map.String(void)) !void {
    const a = r.input.a;
    const Listed = struct { entry: []const u8, name: []const u8 };
    var listed: std.ArrayList(Listed) = .empty;
    var fillable: std.ArrayList(select.Place.Remote) = .empty;
    // A package with no manifest is read by no selection, so nothing brought it yet: what the
    // builds below take of them is brought by bay, which gives up a connection gone silent.
    var unread: std.ArrayList(select.Place.Remote) = .empty;
    for (revisions) |revision| for (revision.pins) |pin| switch (pin.place) {
        .remote => |remote| if (store.unnamed(remote.hash) and store.Store.own(remote) and (hosts == .all_hosts or !pin.lazy)) try unread.append(a, remote),
        .directory => {},
    };
    try r.store.bringToZig(unread.items);
    for (revisions) |revision| {
        const remote = switch (revision.place) {
            .remote => |remote| remote,
            .directory => continue,
        };
        // A package with no manifest is read by no selection, and a build that takes it fetches
        // it. Zig fetches no prebuilt: bay brings one into Zig's cache, from which Zig unpacks it
        // with the rest, by its hash, never reaching its URL.
        const unnamed = store.unnamed(remote.hash);
        if (unnamed and remote.prebuilt == null and hosts == .this_host) continue;
        if ((try unpacked.getOrPut(a, remote.hash)).found_existing) continue;
        // Zig fetches what only git reaches from its cache, where resolution put it.
        if (!unnamed or remote.prebuilt != null) _ = try r.store.directoryOf(remote);
        try fillable.append(a, remote);
        for (revision.pins) |pin| if (pin.place == .remote and store.unnamed(pin.place.remote.hash)) try fillable.append(a, pin.place.remote);
        try listed.append(a, .{
            .entry = try a.print(".p{d} = .{{ .url = \"{f}\", .hash = \"{f}\" }}, ", .{ unpacked.count(), std.zig.fmtString(remote.url), std.zig.fmtString(remote.hash) }),
            .name = revision.identity.name,
        });
    }
    if (listed.items.len == 0) return;
    try r.store.fill(fillable.items);
    switch (hosts) {
        .this_host => {
            var dependencies: Io.Writer.Allocating = .init(a);
            for (listed.items) |one| try dependencies.writer.writeAll(one.entry);
            try unpack(r, dependencies.written(), "--fetch", null);
        },
        .all_hosts => for (listed.items) |one| try unpack(r, one.entry, "--fetch=all", one.name),
    }
}

/// Zig unpacks the packages `dependencies` lists, fetched by `mode`, into the project's
/// `zig-pkg`, as the dependencies of a scratch build. `name`, when the list is one
/// package, is the package a failure names.
fn unpack(r: resolve.Resolution, dependencies: []const u8, mode: []const u8, name: ?[]const u8) !void {
    const a = r.input.a;
    const io = r.input.io;
    const scratch = try std.Io.Dir.path.join(a, &.{ r.input.package, ".zig-cache", "bay", "vendor" });
    try Io.Dir.cwd().deleteTree(io, scratch);
    try Io.Dir.cwd().createDirPath(io, scratch);
    var dir = try Io.Dir.cwd().openDir(io, scratch, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "build.zig", .data = "pub fn build(_: *@import(\"std\").Build) void {}\n" });
    try dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = try root.scratchManifest(a, "bay_vendor", dependencies) });
    const destination = try std.Io.Dir.path.join(a, &.{ r.input.package, "zig-pkg" });
    // Relative to the scratch build, as the store's fetch passes it: Zig 0.17 refuses the
    // path dependencies of a package unpacked under an absolute --pkg-dir.
    const relative = try std.Io.Dir.path.join(a, &.{ "..", "..", "..", "zig-pkg" });
    const result = intake.run(a, io, .{ .argv = &.{ r.input.zig, "build", mode, "--pkg-dir", relative }, .cwd = .{ .path = scratch }, .environ_map = try r.store.network.forZig(a, r.input.environ), .stderr_limit = .limited(1 << 20) }) catch |err|
        try say.fail(io, "could not run {s}: {t}", .{ r.input.zig, err });
    if (result.term != .exited or result.term.exited != 0) {
        // Windows makes a symbolic link only for an account holding the privilege. Zig
        // notes every link it could not make; bay names the first, and what to do.
        if (builtin.target.os.tag == .windows) if (linkRefused(result.stderr.readForParse())) |link|
            try say.fail(io, "{s}, with every package below it, lazy ones included, holds a link this account may not make, {s}: Windows makes one only for an account with SeCreateSymbolicLinkPrivilege, the \"Create symbolic links\" right; `bay vendor` without --all-hosts vendors what this host's builds take", .{ name orelse "the graph", link });
        try say.relay(io, result.stderr.readForParse());
        try say.fail(io, "Zig could not unpack the packages into {s}", .{destination});
    }
}

/// The first link Zig's output says it was not permitted to make, `from 'a' to 'b'`,
/// from its note `unable to create symlink from 'a' to 'b': PermissionDenied`.
fn linkRefused(stderr: []const u8) ?[]const u8 {
    const note = "unable to create symlink ";
    const denied = ": PermissionDenied";
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |line| {
        const start = std.mem.find(u8, line, note) orelse continue;
        const text = std.mem.trimEnd(u8, line[start + note.len ..], "\r");
        if (std.mem.endsWith(u8, text, denied)) return text[0 .. text.len - denied.len];
    }
    return null;
}

test linkRefused {
    try std.testing.expectEqualStrings("from 'bin/sh' to 'busybox'", linkRefused("error: unable to unpack\r\nnote: unable to create symlink from 'bin/sh' to 'busybox': PermissionDenied\r\n").?);
    try std.testing.expectEqual(null, linkRefused("note: unable to create symlink from 'a' to 'b': NameTooLong\n"));
    try std.testing.expectEqual(null, linkRefused("error: hash mismatch\n"));
}
