//! A tool's graph: a package of `.tools` is resolved as `bay install` resolves it, itself the
//! root, so nothing the package under development pins reaches the tool, and nothing the tool
//! pins reaches the package. A tool developed beside the package, a member of its workspace, is
//! resolved as bay resolves it in its own directory: from its tree, the other members, this
//! package among them, from theirs. In a train it is its pin, as in a release.
//!
//! The development build reaches a tool by path, in copies of every package it is built from.
//! Zig matches a fork by a package's name and the low half of its fingerprint, whatever its
//! hash, so a fork made for the package's graph would replace the tool's package of that name
//! too. In a tool's copies each package is another project to Zig: its manifest takes a low half
//! of its own, and names the other copies by path. Nothing else in a copy differs from its
//! original.
const std = @import("std");
const Io = std.Io;
const manifest = @import("manifest.zig");
const nuget_signature = @import("nuget_signature.zig");
const resolve = @import("resolve.zig");
const root_directory = @import("root.zig").directory;
const say = @import("say.zig");
const select = @import("select.zig");
const store = @import("store.zig");
const workspace = @import("workspace.zig");

/// Where the copies are written, under the package: a directory for each tool and graph, in it
/// one for each package. It is in the development root, which reaches the copies by path.
pub const directory = root_directory ++ "/" ++ from_root;

/// `directory`, relative to the development root.
const from_root = "tools";

/// A tool of the package, its graph resolved.
pub const Tool = struct {
    /// Its entry in `.tools`.
    entry: manifest.Dependency,
    /// Where it is built from: where the entry says, or the workspace member it is.
    place: select.Place,
    /// Its graph: the tool is the root, the package the one bay writes in.
    resolution: resolve.Resolution,

    /// The tool's own revision, at the place it is built from: its graph has it by its directory.
    pub fn revision(tool: Tool) select.Revision {
        const resolution = tool.resolution;
        var own = resolution.graph.read.get(resolution.input.root).?; // safe: the root is a main module, read first
        own.place = tool.place;
        return own;
    }

    /// Writes the copies the development build runs the tool from, those not there yet, and
    /// returns the tool's own, relative to `directory`.
    pub fn write(tool: Tool) ![]const u8 {
        const input = tool.resolution.input;
        const a = input.a;
        const planned = try plan(tool);
        const lock = try resolve.lockCopies(input);
        defer lock.close(input.io);
        for (planned.copies) |copy| {
            const target = try std.Io.Dir.path.join(a, &.{ input.package, directory, planned.name, copy.name });
            try resolve.copyPackage(input, tool.resolution.store, copy.place, target, copy.rewrites);
        }
        return std.Io.Dir.path.join(a, &.{ planned.name, planned.root });
    }
};

/// Resolves every tool the package `input` describes names, in the order of its list; one that
/// cannot be a tool is refused in a sentence. `packages` is the package's store.
pub fn resolveAll(input: resolve.Input, packages: *const store.Store) ![]const Tool {
    const tools = try input.a.alloc(Tool, input.parsed.tools.len);
    for (tools, input.parsed.tools) |*tool, entry| tool.* = resolveOne(input, packages, entry) catch |err| {
        // What stopped it names packages of the tool's graph, which the package may not pin.
        if (err == error.Reported) try say.note(input.io, "that is in the graph of {s}, a tool, which is resolved apart from this package's own", .{entry.name});
        return err;
    };
    return tools;
}

/// `tools` as the development root depends on them, their copies written: each under its name in
/// `.tools`, by the path of its copy from the root, lazy as its entry is.
pub fn reached(a: std.mem.Allocator, tools: []const Tool) ![]const manifest.Dependency {
    const entries = try a.alloc(manifest.Dependency, tools.len);
    for (entries, tools) |*entry, tool| entry.* = .{
        .name = tool.entry.name,
        .lazy = tool.entry.lazy,
        .source = .{ .path = try std.Io.Dir.path.join(a, &.{ from_root, try tool.write() }) },
    };
    return entries;
}

fn resolveOne(input: resolve.Input, packages: *const store.Store, entry: manifest.Dependency) !Tool {
    const a = input.a;
    const place = (try store.pins(a, input.root, &.{entry}))[0].place;
    const none = "{s} has no build.zig.zon, so it is no package a build can run: a tool is one";
    if (place == .remote and store.unnamed(place.remote.hash)) try say.fail(input.io, none, .{entry.name});
    const own = switch (place) {
        // The package's own cloak checks what its own manifest pins.
        .remote => |remote| try (try packages.under(packages.cloak)).directoryOf(remote),
        .directory => |path| path,
    };
    const parsed = try store.manifestAt(input.io, a, own) orelse try say.fail(input.io, none, .{entry.name});
    const developed = try memberOf(input, parsed);
    var root = input;
    if (developed) |member| {
        root.root = member.directory;
        root.parsed = member.parsed;
        root.members = member.others;
    } else {
        root.root = own;
        root.parsed = parsed;
        root = root.installed();
    }
    const tool: Tool = .{
        .entry = entry,
        .place = if (developed) |member| .{ .directory = member.directory } else place,
        .resolution = try resolve.resolveFrom(root, try packages.under(try nuget_signature.chosen(a, root.parsed, root.root))),
    };
    // A member's graph takes this package from its tree, as the member's own directory builds it.
    if (developed == null) for ((try builtBy(tool)).values()) |built| {
        if (std.mem.eql(u8, built.directory, input.package)) try say.fail(input.io, "{s} is built from this package's own directory: it shares the package's types, so it is a dev dependency, not a tool", .{entry.name});
    };
    return tool;
}

/// A workspace member a tool is: its directory, its manifest, and the members beside it, the
/// package bay runs in among them.
const Member = struct { directory: []const u8, parsed: manifest.Manifest, others: []const []const u8 };

/// The member of the package's workspace that is the package `named` describes, by its name and
/// fingerprint as a pin of a member is told; null for a package that is no member, and in a train.
fn memberOf(input: resolve.Input, named: manifest.Manifest) !?Member {
    if (workspace.inTrain(input.environ)) return null;
    for (input.members, 0..) |member, index| {
        const parsed = try store.manifestAt(input.io, input.a, member) orelse continue;
        if (parsed.fingerprint != named.fingerprint or !std.mem.eql(u8, parsed.name, named.name)) continue;
        const others = try input.a.dupe([]const u8, input.members);
        others[index] = input.package;
        return .{ .directory = member, .parsed = parsed, .others = others };
    }
    return null;
}

/// A package a tool is built from.
const Built = struct {
    revision: select.Revision,
    /// What it is copied from.
    place: select.Place,
    /// Where its files are, absolute.
    directory: []const u8,
    /// The package whose copy holds it, by its index: itself, or one it is nested in.
    holder: usize = 0,
    /// Where it is in the holder's copy.
    within: []const u8 = "",

    /// Whether it has a manifest; one with none is known by its directory.
    fn named(built: Built) bool {
        return built.revision.place == .remote or !std.mem.eql(u8, built.revision.identity.name, built.revision.place.directory);
    }
};

const BuiltMap = std.array_hash_map.String(Built);

/// The packages `tool` is built from by the key of their place, the tool first. An archive with
/// no manifest is not one: it is no project, so no fork is ever it, and it stays pinned.
fn builtBy(tool: Tool) !BuiltMap {
    const resolution = tool.resolution;
    const a = resolution.input.a;
    var found: BuiltMap = .empty;
    const root = resolution.graph.read.get(resolution.input.root).?; // safe: the root is a main module, read first
    try found.put(a, root.place.key(), .{ .revision = root, .place = tool.place, .directory = resolution.input.root });
    var next: usize = 0;
    while (next < found.count()) : (next += 1) {
        for (found.values()[next].revision.pins) |pin| {
            if (pin.dev) continue;
            const revision = resolution.graph.resolve(pin.place).?; // safe: every pin of a built revision was read
            if (archive(revision.place)) continue;
            const slot = try found.getOrPut(a, revision.place.key());
            if (slot.found_existing) continue;
            slot.value_ptr.* = .{ .revision = revision, .place = revision.place, .directory = switch (revision.place) {
                .remote => |remote| try resolution.store.directoryOf(remote),
                .directory => |path| path,
            } };
        }
    }
    return found;
}

fn archive(place: select.Place) bool {
    return place == .remote and store.unnamed(place.remote.hash);
}

/// The copies one tool is built from.
const Plan = struct {
    /// Their directory's name: the tool's, and a digest of all that decides what they hold but
    /// the files of a package reached by path.
    name: []const u8,
    copies: []const Copy,
    /// Where the tool is among them.
    root: []const u8,

    const Copy = struct {
        /// `<package>-<version>`.
        name: []const u8,
        place: select.Place,
        rewrites: []const resolve.Rewrite,
    };
};

fn plan(tool: Tool) !Plan {
    const input = tool.resolution.input;
    const a = input.a;
    const map = try builtBy(tool);
    const built = map.values();
    // A package nested in another's directory is in that one's copy already.
    for (built, 0..) |*package, index| {
        package.holder = index;
        if (package.place == .remote) continue;
        for (built, 0..) |other, holder| {
            const within = nested(package.directory, other.directory) orelse continue;
            // The furthest out holds every one between.
            if (within.len <= package.within.len) continue;
            package.holder = holder;
            package.within = within;
        }
    }
    const names = try a.alloc([]const u8, built.len);
    for (names, built, 0..) |*name, package, index| {
        name.* = "";
        if (package.holder != index) continue;
        const wanted = if (package.named()) named: {
            const own = package.revision.identity.name;
            if (!std.zig.isValidId(own)) try say.fail(input.io, "{s}/build.zig.zon: .name \"{f}\" is not one Zig takes", .{ package.directory, std.zig.fmtString(own) });
            break :named try a.print("{s}-{f}", .{ own, package.revision.version });
        } else std.Io.Dir.path.basename(package.directory);
        name.* = try unused(a, names[0..index], wanted);
    }
    const at = try a.alloc([]const u8, built.len);
    for (at, built) |*path, package| path.* = try std.Io.Dir.path.join(a, &.{ names[package.holder], package.within });

    const pins = try a.alloc([]const manifest.Dependency, built.len);
    for (pins, built, at) |*moved, package, here| {
        var list: std.ArrayList(manifest.Dependency) = .empty;
        for (package.revision.pins) |pin| {
            if (pin.dev) continue;
            const place = tool.resolution.graph.resolve(pin.place).?.place; // safe: every pin of a built revision was read
            if (archive(place)) continue;
            const index = map.getIndex(place.key()).?; // safe: what a built package pins is built
            const target = built[index];
            // Two packages in one copy are as far apart as in the original.
            if (target.holder == package.holder and pin.place == .directory and std.mem.eql(u8, pin.place.directory, target.directory)) continue;
            // Both under one directory, so the way between them is the same wherever that is.
            const path = try std.Io.Dir.path.relativeAlloc(a, input.package, input.environ, try std.Io.Dir.path.join(a, &.{ input.package, here }), try std.Io.Dir.path.join(a, &.{ input.package, at[index] }));
            try list.append(a, .{ .name = pin.key, .lazy = pin.lazy, .source = .{ .path = path } });
        }
        moved.* = try list.toOwnedSlice(a);
    }

    var hash = std.hash.Wyhash.init(0);
    for (built, at, pins, 0..) |package, here, moved, index| {
        part(&hash, here);
        if (package.holder == index) part(&hash, package.place.key());
        for (moved) |pin| {
            part(&hash, pin.name);
            part(&hash, pin.source.path);
            part(&hash, if (pin.lazy) "lazy" else "");
        }
        part(&hash, "");
    }
    const digest = hash.final();

    var copies: std.ArrayList(Plan.Copy) = .empty;
    for (built, names, 0..) |held, name, holder| {
        if (held.holder != holder) continue;
        var rewrites: std.ArrayList(resolve.Rewrite) = .empty;
        for (built, pins) |package, moved| {
            if (package.holder != holder or !package.named()) continue;
            const old = package.revision.identity.fingerprint;
            try rewrites.append(a, .{ .within = package.within, .pins = moved, .fingerprint = if (old == 0) null else fingerprintIn(digest, old) });
        }
        try copies.append(a, .{ .name = name, .place = held.place, .rewrites = try rewrites.toOwnedSlice(a) });
    }
    return .{
        .name = try a.print("{s}-{x:0>16}", .{ built[0].revision.identity.name, digest }),
        .copies = try copies.toOwnedSlice(a),
        .root = at[0],
    };
}

/// Where `path` is in `holder`, both absolute, when a copy of `holder` holds it; else null.
pub fn nested(path: []const u8, holder: []const u8) ?[]const u8 {
    if (path.len < holder.len + 2 or !std.mem.startsWith(u8, path, holder) or !std.Io.Dir.path.isSep(path[holder.len])) return null;
    const within = path[holder.len + 1 ..];
    var parts = std.Io.Dir.path.componentIterator(within);
    while (parts.next()) |component| if (resolve.beside(component.name)) return null;
    return within;
}

/// `wanted`, or with a number after it where `taken` has it: two packages of one name and
/// version, told apart by their fingerprints. Letter case tells none apart, as on a disk that
/// ignores it.
fn unused(a: std.mem.Allocator, taken: []const []const u8, wanted: []const u8) ![]const u8 {
    var name = wanted;
    var number: usize = 2;
    while (for (taken) |other| {
        if (std.ascii.eqlIgnoreCase(other, name)) break true;
    } else false) : (number += 1) name = try a.print("{s}-{d}", .{ wanted, number });
    return name;
}

/// Adds `text` to `hash`, ended, so where one text stops and the next starts counts too.
fn part(hash: *std.hash.Wyhash, text: []const u8) void {
    hash.update(text);
    hash.update("\x00");
}

/// The fingerprint a package of fingerprint `old` has in the copies `digest` names: the high
/// half is a checksum of the name, which Zig checks, and stays; the low half, which with the name
/// says what project it is, is another. Zig takes neither 0 nor all ones there.
fn fingerprintIn(digest: u64, old: u64) u64 {
    const id: u32 = @truncate(old);
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, id, .little);
    var new: u32 = @truncate(std.hash.Wyhash.hash(digest, &bytes));
    while (new == 0 or new == std.math.maxInt(u32) or new == id) new +%= 1;
    return ((old >> 32) << 32) | new;
}

test "a copy's fingerprint keeps the name's checksum, and its low half is one Zig takes, not the original's, and another in another graph" {
    for ([_]u64{ 0xd8fa4f9a_00000001, 0xd8fa4f9a_11112222, 0xd8fa4f9a_fffffffe }) |old| {
        for (0..4096) |digest| {
            const new = fingerprintIn(digest, old);
            try std.testing.expectEqual(old >> 32, new >> 32);
            const id: u32 = @truncate(new);
            try std.testing.expect(id != 0 and id != std.math.maxInt(u32) and id != @as(u32, @truncate(old)));
        }
        try std.testing.expect(fingerprintIn(1, old) != fingerprintIn(2, old));
        try std.testing.expectEqual(fingerprintIn(1, old), fingerprintIn(1, old));
    }
}

test "a package is nested in another's copy only where the copy holds it" {
    const sep = std.Io.Dir.path.sep_str;
    const holder = sep ++ "w" ++ sep ++ "gate";
    try std.testing.expectEqualStrings("part", nested(holder ++ sep ++ "part", holder).?);
    try std.testing.expectEqual(null, nested(holder, holder));
    try std.testing.expectEqual(null, nested(holder ++ "way", holder));
    try std.testing.expectEqual(null, nested(holder ++ sep ++ "zig-pkg" ++ sep ++ "part", holder));
}

const Packages = @import("packages_fixture.zig").Packages;

/// The digest a hash the tests write by hand ends in, as `Packages.pinned` writes it for `'A'`.
const a44: [44]u8 = @splat('A');

/// The tools of `app`, in `p`, resolved.
fn toolsOf(p: *Packages) ![]const Tool {
    return resolveAll(try p.input("app"), try p.stored());
}

/// The manifest in the copy `path`, relative to `directory` in `app`.
fn copied(p: *Packages, path: []const u8) !manifest.Manifest {
    return (try store.manifestAt(p.io, p.a, try p.path(try p.a.print("app/{s}/{s}", .{ directory, path })))).?;
}

test "a tool's copies name each other by path, lazy as they were, and an archive with no manifest stays pinned" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Packages = try .init(a);
    defer p.deinit();
    const c = try p.pinned("c", "0.1.0", 'A', "");
    const data = "N-V-" ++ a44;
    const gate = try p.pinned("gate", "0.2.0", 'A', try a.print(
        \\.dependencies = .{{ {s}.data = .{{ .url = "https://example.invalid/data.tar.gz", .hash = "{s}", .lazy = true }} }}
    , .{ try std.mem.replaceOwned(u8, a, c, "\" }", "\", .lazy = true }"), data }));
    try p.write("app", "app", "0.1.0", try a.print(".tools = .{{ {s} }}", .{gate}));
    const tools = try toolsOf(&p);
    try std.testing.expectEqual(1, tools.len);
    const path = try tools[0].write();
    try std.testing.expectEqualStrings("gate-0.2.0", std.Io.Dir.path.basename(path));
    const parsed = try copied(&p, path);
    try std.testing.expectEqual(2, parsed.normal.len);
    for (parsed.normal) |dependency| {
        try std.testing.expect(dependency.lazy);
        if (std.mem.eql(u8, dependency.name, "c")) {
            try std.testing.expectEqualStrings("../c-0.1.0", dependency.source.path);
        } else {
            try std.testing.expectEqualStrings(data, dependency.source.remote.hash);
            try std.testing.expectEqualStrings("https://example.invalid/data.tar.gz", dependency.source.remote.url);
        }
    }
}

test "the development root is given each tool by its name in the list, at its copy, lazy as its entry is" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Packages = try .init(a);
    defer p.deinit();
    const gate = try p.pinned("gate", "0.2.0", 'A', "");
    try p.write("app/own", "own", "0.1.0", "");
    // Under a name of the package's choosing.
    const checker = try std.mem.replaceOwned(u8, a, gate, ".gate = ", ".checker = ");
    try p.write("app", "app", "0.1.0", try a.print(".tools = .{{ {s}.own = .{{ .path = \"own\", .lazy = true }} }}", .{checker}));
    const entries = try reached(a, try toolsOf(&p));
    try std.testing.expectEqual(2, entries.len);
    try std.testing.expectEqualStrings("checker", entries[0].name);
    try std.testing.expect(!entries[0].lazy);
    try std.testing.expectEqualStrings("own", entries[1].name);
    try std.testing.expect(entries[1].lazy);
    for (entries, [_][]const u8{ "gate", "own" }) |entry, name| {
        const copy = (try store.manifestAt(p.io, a, try p.path(try a.print("app/{s}/{s}", .{ root_directory, entry.source.path })))).?;
        try std.testing.expectEqualStrings(name, copy.name);
    }
}

test "a copy differs from its original only in the manifest" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Packages = try .init(a);
    defer p.deinit();
    const c = try p.pinned("c", "0.1.0", 'A', "");
    try p.write("app/gate", "gate", "0.2.0", try a.print(".dependencies = .{{ {s} }}", .{c}));
    try p.write("app", "app", "0.1.0", ".tools = .{ .gate = .{ .path = \"gate\" } }");
    const path = try (try toolsOf(&p))[0].write();
    const copy = try p.path(try a.print("app/{s}/{s}", .{ directory, path }));
    const original = try p.path("app/gate");
    try std.testing.expect(try resolve.treeDigest(p.io, a, original) != try resolve.treeDigest(p.io, a, copy));
    for ([_][]const u8{ original, copy }) |tree| try Io.Dir.cwd().deleteFile(p.io, try std.Io.Dir.path.join(a, &.{ tree, "build.zig.zon" }));
    try std.testing.expectEqual(try resolve.treeDigest(p.io, a, original), try resolve.treeDigest(p.io, a, copy));
}

test "one graph has one directory, made once, and another graph has its own, each package another project in it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Packages = try .init(a);
    defer p.deinit();
    const c = try p.pinned("c", "0.1.0", 'A', "");
    const newer = try p.pinned("c", "0.1.1", 'A', "");
    const gate = try p.pinned("gate", "0.2.0", 'A', try a.print(".dependencies = .{{ {s} }}", .{c}));
    const next = try p.pinned("gate", "0.2.0", 'B', try a.print(".dependencies = .{{ {s} }}", .{newer}));
    try p.write("app", "app", "0.1.0", try a.print(".tools = .{{ {s} }}", .{gate}));
    const first = try (try toolsOf(&p))[0].write();
    const kept = try a.print("app/{s}/{s}/kept", .{ directory, first });
    try p.dir().writeFile(p.io, .{ .sub_path = kept, .data = "" });
    try std.testing.expectEqualStrings(first, try (try toolsOf(&p))[0].write());
    try p.dir().access(p.io, kept, .{});
    try p.write("app", "app", "0.1.0", try a.print(".tools = .{{ {s} }}", .{next}));
    const second = try (try toolsOf(&p))[0].write();
    try std.testing.expect(!std.mem.eql(u8, first, second));
    const original = @import("packages_fixture.zig").fingerprint("gate");
    const one = (try copied(&p, first)).fingerprint;
    const other = (try copied(&p, second)).fingerprint;
    try std.testing.expect(one != original and other != original and one != other);
    try std.testing.expectEqual(original >> 32, one >> 32);
}

test "a tool's graph takes nothing of the package's pins, and raises none of them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Packages = try .init(a);
    defer p.deinit();
    const old = try p.pinned("c", "0.1.0", 'A', "");
    const new = try p.pinned("c", "0.2.0", 'A', "");
    const newest = try p.pinned("c", "0.2.1", 'A', "");
    const older = try p.pinned("gate", "0.1.0", 'A', try a.print(".dependencies = .{{ {s} }}", .{old}));
    const newer = try p.pinned("other", "0.1.0", 'A', try a.print(".dependencies = .{{ {s} }}", .{newest}));
    try p.write("app", "app", "0.1.0", try a.print(".dependencies = .{{ {s} }}, .overrides = .{{ {s} }}, .tools = .{{ {s}{s} }}", .{ new, new, older, newer }));
    const own = try resolve.resolveFrom(try p.input("app"), try p.stored());
    try std.testing.expectEqual(0, own.raises.len);
    for (try toolsOf(&p), [_][]const u8{ "../c-0.1.0", "../c-0.2.1" }) |tool, wanted| {
        const parsed = try copied(&p, try tool.write());
        try std.testing.expectEqualStrings(wanted, parsed.normal[0].source.path);
    }
}

test "a tool's graph is the one its install selects, its overrides in it and its development not" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Packages = try .init(a);
    defer p.deinit();
    const c = try p.pinned("c", "0.1.0", 'A', "");
    const override = try p.pinned("c", "0.1.1", 'A', "");
    const developed = try p.pinned("c", "0.1.2", 'A', "");
    try p.write("app/gate", "gate", "0.1.0", try a.print(".dependencies = .{{ {s} }}, .dev_dependencies = .{{ {s} }}, .overrides = .{{ {s} }}", .{ c, developed, override }));
    try p.write("app", "app", "0.1.0", ".tools = .{ .gate = .{ .path = \"gate\" } }");
    const tool = (try toolsOf(&p))[0];
    const installed = try resolve.resolveFrom((try p.input("app/gate")).installed(), try p.stored());
    try std.testing.expectEqual(installed.graph.read.count(), tool.resolution.graph.read.count());
    for (installed.graph.read.keys()) |key| try std.testing.expect(tool.resolution.graph.read.contains(key));
    try std.testing.expectEqualStrings("../c-0.1.1", (try copied(&p, try tool.write())).normal[0].source.path);
}

test "a tool that is a member of the workspace is its tree, on the members' trees and the package's own, and in a train it is its pin" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Packages = try .init(a);
    defer p.deinit();
    const c = try p.pinned("c", "0.1.0", 'A', "");
    const app = try p.pinned("app", "0.1.0", 'A', "");
    const developed = try p.pinned("d", "0.1.0", 'A', "");
    const shipped = try a.print(".dependencies = .{{ {s}{s} }}", .{ c, app });
    const gate = try p.pinned("gate", "0.1.0", 'A', shipped);
    try p.write("app", "app", "0.1.0", try a.print(".tools = .{{ {s} }}", .{gate}));
    try p.write("c", "c", "0.1.0", "");
    try p.write("gate", "gate", "0.2.0", try a.print("{s}, .dev_dependencies = .{{ {s} }}", .{ shipped, developed }));
    for ([_][]const u8{ "app", "c", "gate" }) |member| try p.dir().writeFile(p.io, .{ .sub_path = try a.print("{s}/src/root.zig", .{member}), .data = "// the tree's\n" });
    var input = try p.input("app");
    input.members = &.{ try p.path("c"), try p.path("gate") };

    const tool = (try resolveAll(input, try p.stored()))[0];
    try std.testing.expectEqualStrings(try p.path("gate"), tool.place.directory);
    // Its graph is the one its own directory has in the workspace, its development in it.
    var own = try p.input("gate");
    own.members = &.{ try p.path("c"), try p.path("app") };
    const there = try resolve.resolveFrom(own, try p.stored());
    try std.testing.expectEqual(there.graph.read.count(), tool.resolution.graph.read.count());
    for (there.graph.read.keys()) |key| try std.testing.expect(tool.resolution.graph.read.contains(key));
    const path = try tool.write();
    try std.testing.expectEqualStrings("gate-0.2.0", std.Io.Dir.path.basename(path));
    const copies = std.Io.Dir.path.dirname(path).?; // safe: a tool's copy is in its graph's directory
    for ([_][]const u8{ "gate-0.2.0", "c-0.1.0", "app-0.1.0" }) |name| {
        try std.testing.expectEqualStrings("// the tree's\n", try p.dir().readFileAlloc(p.io, try a.print("app/{s}/{s}/{s}/src/root.zig", .{ directory, copies, name }), a, .limited(1 << 16)));
    }
    // What it is only developed with it is not built from.
    try std.testing.expectError(error.FileNotFound, p.dir().access(p.io, try a.print("app/{s}/{s}/d-0.1.0", .{ directory, copies }), .{}));

    // A train that builds every member from its tree names none, and the tool is its pin still.
    try p.environ.put(workspace.pinned_variable, "");
    const released = try (try resolveAll(input, try p.stored()))[0].write();
    try std.testing.expectEqualStrings("gate-0.1.0", std.Io.Dir.path.basename(released));
    for ([_][]const u8{ "gate", "c", "app" }) |name| {
        const root_file = try a.print("app/{s}/{s}/{s}-0.1.0/src/root.zig", .{ directory, std.Io.Dir.path.dirname(released).?, name }); // safe: as above
        try std.testing.expectEqualStrings("pub const version = \"0.1.0\";\n", try p.dir().readFileAlloc(p.io, root_file, a, .limited(1 << 16)));
    }
}

test "a tool that is no member is as it was released, whatever members its graph names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Packages = try .init(a);
    defer p.deinit();
    const c = try p.pinned("c", "0.1.0", 'A', "");
    const gate = try p.pinned("gate", "0.1.0", 'A', try a.print(".dependencies = .{{ {s} }}", .{c}));
    try p.write("app", "app", "0.1.0", try a.print(".tools = .{{ {s} }}", .{gate}));
    try p.write("c", "c", "0.1.1", "");
    var input = try p.input("app");
    input.members = &.{try p.path("c")};
    const path = try (try resolveAll(input, try p.stored()))[0].write();
    try std.testing.expectEqualStrings("../c-0.1.0", (try copied(&p, path)).normal[0].source.path);
}

test "a package nested in a tool stays where it is in the tool's copy, its manifest naming the copies" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Packages = try .init(a);
    defer p.deinit();
    const c = try p.pinned("c", "0.1.0", 'A', "");
    const gate = try p.pinned("gate", "0.1.0", 'A', ".dependencies = .{ .part = .{ .path = \"lib/part\" } }");
    const hash = (try p.input("app/zig-pkg/gate-0.1.0-" ++ a44)).root;
    try p.write(try a.print("app/zig-pkg/{s}/lib/part", .{std.Io.Dir.path.basename(hash)}), "part", "0.1.0", try a.print(".dependencies = .{{ {s} }}", .{c}));
    try p.write("app", "app", "0.1.0", try a.print(".tools = .{{ {s} }}", .{gate}));
    const path = try (try toolsOf(&p))[0].write();
    try std.testing.expectEqualStrings("lib/part", (try copied(&p, path)).normal[0].source.path);
    const part_copy = try copied(&p, try a.print("{s}/lib/part", .{path}));
    try std.testing.expectEqualStrings("../../../c-0.1.0", part_copy.normal[0].source.path);
    try std.testing.expect(part_copy.fingerprint != @import("packages_fixture.zig").fingerprint("part"));
}

test "a tool's coexisting lines each have a copy" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Packages = try .init(a);
    defer p.deinit();
    const one = try p.pinned("c", "0.1.0", 'A', "");
    const two = try p.pinned("c", "0.2.0", 'A', "");
    const behind = try p.pinned("behind", "0.1.0", 'A', try a.print(".dependencies = .{{ {s} }}", .{one}));
    const gate = try p.pinned("gate", "0.1.0", 'A', try a.print(".dependencies = .{{ {s}{s} }}, .coexist = .{{ .c }}", .{ behind, two }));
    try p.write("app", "app", "0.1.0", try a.print(".tools = .{{ {s} }}", .{gate}));
    const path = try (try toolsOf(&p))[0].write();
    const graph = std.Io.Dir.path.dirname(path).?;
    for ((try copied(&p, path)).normal) |dependency| {
        if (std.mem.eql(u8, dependency.name, "c")) try std.testing.expectEqualStrings("../c-0.2.0", dependency.source.path);
    }
    try std.testing.expectEqualStrings("../c-0.1.0", (try copied(&p, try a.print("{s}/behind-0.1.0", .{graph}))).normal[0].source.path);
    for ([_][]const u8{ "c-0.1.0", "c-0.2.0" }) |line| _ = try copied(&p, try a.print("{s}/{s}", .{ graph, line }));
}

test "two packages of one name and version have a copy each, whatever the case of their names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("c-0.1.0", try unused(a, &.{ "", "gate-0.1.0" }, "c-0.1.0"));
    try std.testing.expectEqualStrings("c-0.1.0-3", try unused(a, &.{ "C-0.1.0", "c-0.1.0-2" }, "c-0.1.0"));
}

test "a tool by path is copied again when its files change, and not before" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Packages = try .init(a);
    defer p.deinit();
    try p.write("app/gate", "gate", "0.1.0", "");
    try p.write("app", "app", "0.1.0", ".tools = .{ .gate = .{ .path = \"gate\" } }");
    const path = try (try toolsOf(&p))[0].write();
    const source = try a.print("app/{s}/{s}/src/root.zig", .{ directory, path });
    const kept = try a.print("app/{s}/{s}/kept", .{ directory, path });
    try p.dir().writeFile(p.io, .{ .sub_path = kept, .data = "" });
    _ = try (try toolsOf(&p))[0].write();
    try p.dir().access(p.io, kept, .{});
    try p.dir().writeFile(p.io, .{ .sub_path = "app/gate/src/root.zig", .data = "// edited\n" });
    try std.testing.expectEqualStrings(path, try (try toolsOf(&p))[0].write());
    try std.testing.expectEqualStrings("// edited\n", try p.dir().readFileAlloc(p.io, source, a, .limited(1 << 16)));
    // A file made one its build can run, its contents as they were.
    if (!std.Io.File.Permissions.has_executable_bit) return;
    try p.dir().setFilePermissions(p.io, "app/gate/src/root.zig", .executable_file, .{});
    _ = try (try toolsOf(&p))[0].write();
    try std.testing.expect((try p.dir().statFile(p.io, source, .{})).permissions.toMode() & 0o100 != 0);
}

test "a tool built from the package's own directory is refused, and so is one with no manifest" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Packages = try .init(a);
    defer p.deinit();
    try p.write("app/gate", "gate", "0.1.0", ".dependencies = .{ .app = .{ .path = \"..\" } }");
    try p.dir().createDirPath(p.io, "app/files");
    for ([_][]const u8{
        ".gate = .{ .path = \"gate\" }",
        ".files = .{ .path = \"files\" }",
        ".data = .{ .url = \"https://example.invalid/data.tar.gz\", .hash = \"N-V-" ++ a44 ++ "\" }",
    }) |entry| {
        try p.write("app", "app", "0.1.0", try a.print(".tools = .{{ {s} }}", .{entry}));
        try std.testing.expectError(error.Reported, toolsOf(&p));
    }
}
