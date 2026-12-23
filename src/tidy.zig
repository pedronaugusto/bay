//! A package's manifest tidied, as Go tidies go.mod: each workspace member pinned at
//! its release and each package at the one hash the selection picks; and each other
//! manifest under the package (a sample, a fixture, a conformance build) pinning what
//! the package pins as the package does. Computed in memory and written by no one
//! here: `bay tidy` writes it, and a train's dry run reads what a tidy would make
//! without changing the package.
const std = @import("std");
const aegis = @import("aegis");
const intake = @import("intake.zig");
const Io = std.Io;
const manifest = @import("manifest.zig");
const nuget_signature = @import("nuget_signature.zig");
const resolve = @import("resolve.zig");
const workspace = @import("workspace.zig");
const published = @import("published.zig");
const say = @import("say.zig");
const store = @import("store.zig");
const root = @import("root.zig");

pub const Input = struct {
    io: Io,
    a: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    /// The Zig the package builds with.
    zig: []const u8,
    /// The package's directory.
    package: []const u8,
};

/// A pin the tidy moves: its name, how it moves and where to, as a person reads it.
pub const Move = struct { name: []const u8, how: How, to: []const u8 };
pub const How = enum {
    /// A workspace member pinned at its release.
    released,
    /// A pin below the selection raised to it.
    raised,
};

/// A manifest under the package, its path relative to the package, and its text with the
/// pins it shares with the package given the package's.
pub const Nested = struct { path: []const u8, text: [:0]const u8, moves: []const Shared };

/// A nested manifest's pin given the package's: its name, and the hash it takes.
pub const Shared = struct { name: []const u8, to: []const u8 };

pub const Tidied = struct { text: [:0]const u8, moves: []const Move, nested: []const Nested };

/// `text`, the package's manifest, tidied; nothing is written, and a graph
/// that does not resolve is refused.
pub fn tidied(input: Input, text: [:0]const u8) !Tidied {
    const a = input.a;
    var out = text;
    var moves: std.ArrayList(Move) = .empty;
    const others = try workspace.members(input.io, a, input.package);
    if (others.len != 0) {
        // Releases first: what they pin is then part of the selection.
        const scratch = try std.Io.Dir.path.join(a, &.{ input.package, root.directory, "add" });
        const owner: published.Owned = .{ .directory = input.package, .parsed = try manifest.parse(a, out) };
        const syncs = try published.syncs(input.io, a, input.zig, try store.Store.init(input.io, a, input.environ, input.zig, input.package, try nuget_signature.chosen(a, owner.parsed, input.package)), scratch, &.{owner}, try std.mem.concat(a, []const u8, &.{ &.{input.package}, others }));
        out = try repin(input, &moves, out, syncs, .released, null);
    }
    const resolution = try resolved(input, try manifest.parse(a, out));
    out = try repin(input, &moves, out, resolution.raises, .raised, resolution);
    return .{ .text = out, .moves = moves.items, .nested = try nested(input, try manifest.parse(a, out)) };
}

/// Every other manifest under the package whose remote pins of a package `own` pins
/// remotely differ from its pin, with them given `own`'s: a sample built on the package
/// develops with what the package does, where a copy of its own would test a revision
/// nothing ships and fall below the selection at the package's next re-pin. A package
/// the package does not pin is the nested manifest's own business, as is one it takes by
/// path. A tool is shared as a dependency is, whichever list either names it in: only the
/// package's own tidy never moves a tool's pin. Hidden directories (`.zig-cache`, `.git`) and Zig's `zig-out` and `zig-pkg` hold
/// no source of the package and are not read.
fn nested(input: Input, own: manifest.Manifest) ![]const Nested {
    const a = input.a;
    var found: std.ArrayList(Nested) = .empty;
    var dir = try Io.Dir.cwd().openDir(input.io, input.package, .{ .iterate = true });
    defer dir.close(input.io);
    var walker = try dir.walkSelectively(a);
    defer walker.deinit();
    while (try walker.next(input.io)) |entry| {
        if (entry.kind == .directory) {
            const generated = entry.basename[0] == '.' or std.mem.eql(u8, entry.basename, "zig-out") or std.mem.eql(u8, entry.basename, "zig-pkg");
            if (!generated) try walker.enter(input.io, entry);
            continue;
        }
        if (entry.kind != .file or !std.mem.eql(u8, entry.basename, "build.zig.zon") or std.mem.eql(u8, entry.path, "build.zig.zon")) continue;
        const path = try a.dupe(u8, entry.path);
        const text = try a.dupeSentinel(u8, (try intake.readFile(input.io, dir, path, a, .fromRaw(1 << 20))).readForParse(), 0);
        // A manifest bay cannot read is a fixture's business, as preflight's lint names it.
        const theirs = manifest.parse(a, text) catch |err| switch (err) {
            error.InvalidManifest, error.AbsolutePath, error.NamedTwice => continue,
            error.OutOfMemory => |e| return e,
        };
        var out = text;
        var moves: std.ArrayList(Shared) = .empty;
        for (manifest.Kind.all) |kind| for (theirs.list(kind)) |pin| {
            if (pin.source != .remote) continue;
            const ours = shared(own, pin.name) orelse continue;
            const to = ours.source.remote; // safe: `shared` returns a remote pin
            if (std.mem.eql(u8, to.url, pin.source.remote.url) and std.mem.eql(u8, to.hash, pin.source.remote.hash)) continue;
            const prebuilt = if (ours.prebuilt) |fields| try prebuiltIn(a, fields, pin, path) orelse {
                try say.note(input.io, "{f}: {s} stays as it is pinned: the key file that build.zig.zon's pin of it names, {f}, is not under {f}; copy it there and bay add the pin with it", .{ manifest.portable(path), pin.name, manifest.portable(fields.publisher.openpgp), manifest.portable(std.Io.Dir.path.dirname(path).?) }); // safe: `path` is below the package, and only an openpgp key has a place
                continue;
            } else null;
            out = try manifest.put(a, out, kind, .{ .name = pin.name, .source = ours.source, .lazy = pin.lazy, .prebuilt = prebuilt });
            try moves.append(a, .{ .name = pin.name, .to = to.hash });
        };
        if (moves.items.len != 0) try found.append(a, .{ .path = path, .text = out, .moves = moves.items });
    }
    return found.items;
}

/// The package's remote pin of `name`, in whichever list it is.
fn shared(own: manifest.Manifest, name: []const u8) ?manifest.Dependency {
    for (own.lists(&manifest.Kind.all)) |list| for (list) |dependency| {
        if (dependency.source == .remote and std.mem.eql(u8, dependency.name, name)) return dependency;
    };
    return null;
}

/// The prebuilt `ours`, the package's, as the nested manifest at `path` pins it in place of its
/// `pin`. All of it holds there but an OpenPGP key's file, which a manifest names below itself:
/// the nested pin keeps the key file it names already, else names the package's where that is
/// below the nested manifest too. Null where it is not: no pin there could name it.
fn prebuiltIn(a: std.mem.Allocator, ours: manifest.Prebuilt, pin: manifest.Dependency, path: []const u8) !?manifest.Prebuilt {
    var fields = ours;
    switch (ours.publisher) {
        .minisign, .nuget, .none => {},
        .openpgp => |file| {
            const named: ?[]const u8 = if (pin.prebuilt) |theirs| switch (theirs.publisher) {
                .openpgp => |key| key,
                .minisign, .nuget, .none => null,
            } else null;
            fields.publisher = .{ .openpgp = named orelse try below(a, file, std.Io.Dir.path.dirname(path).?) orelse return null }; // safe: a nested manifest is in a directory of the package
        },
    }
    return fields;
}

/// `file` relative to `directory`, both relative to the package; null where it is not in it.
fn below(a: std.mem.Allocator, file: []const u8, directory: []const u8) !?[]const u8 {
    var rest = std.mem.tokenizeAny(u8, file, "/\\");
    var into = std.mem.tokenizeAny(u8, directory, std.Io.Dir.path.sep_str);
    while (into.next()) |part| if (!std.mem.eql(u8, part, rest.next() orelse return null)) return null;
    return if (rest.rest().len == 0) null else try a.dupe(u8, rest.rest());
}

test "a nested manifest pins the package's prebuilt whole: what its archive is held to, its publisher and its licence, its key file named from there" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const zon = struct {
        fn of(al: std.mem.Allocator, version: []const u8, digit: u8, key: []const u8) ![:0]const u8 {
            const digest: [64]u8 = @splat(digit);
            const pin = ".hash = \"N-V-{s}\", .sha256 = \"{s}\", .size = 1{s}, .license = \"LICENSE\"";
            const held = try al.print(pin, .{ version, &digest, version });
            return al.dupeSentinel(u8, try al.print(".{{ .name = .x, .version = \"0.1.0\", .dependencies = .{{ .layers = .{{ .url = \"bay+https://example.org/layers-{s}.zip\", {s}, .publisher = .{{ .minisign = \"RW{s}\" }} }}, .signed = .{{ .url = \"bay+https://example.org/signed-{s}.zip\", {s}, .publisher = .{{ .openpgp = \"{s}\" }} }} }} }}\n", .{ version, held, version, version, held, key }), 0);
        }
    }.of;
    try tmp.dir.createDirPath(io, "sample");
    try tmp.dir.writeFile(io, .{ .sub_path = "sample/build.zig.zon", .data = try zon(a, "1", '1', "own.asc") });
    const own = try manifest.parse(a, try zon(a, "2", '2', "keys/k.asc"));
    const input: Input = .{ .io = io, .a = a, .environ = undefined, .zig = "", .package = try tmp.dir.realPathFileAlloc(io, ".", a) };
    const files = try nested(input, own);
    try std.testing.expectEqual(1, files.len);
    try std.testing.expectEqual(2, files[0].moves.len);
    const now = try manifest.parse(a, files[0].text);
    for (own.normal, now.normal) |want, got| {
        try std.testing.expectEqualStrings(want.source.remote.url, got.source.remote.url);
        try std.testing.expectEqualStrings(want.source.remote.hash, got.source.remote.hash);
        try std.testing.expectEqualSlices(u8, &want.prebuilt.?.sha256, &got.prebuilt.?.sha256);
        try std.testing.expectEqual(want.prebuilt.?.size, got.prebuilt.?.size);
        try std.testing.expectEqualStrings(want.prebuilt.?.license, got.prebuilt.?.license);
    }
    try std.testing.expectEqualStrings("RW2", now.normal[0].prebuilt.?.publisher.minisign);
    // The sample's own copy of the key, where its manifest can name it.
    try std.testing.expectEqualStrings("own.asc", now.normal[1].prebuilt.?.publisher.openpgp);
    // Given the package's pins, nothing moves again.
    try tmp.dir.writeFile(io, .{ .sub_path = "sample/build.zig.zon", .data = files[0].text });
    try std.testing.expectEqual(0, (try nested(input, own)).len);
    // One that names no key of its own names the package's where that is below it, and none otherwise.
    const plain: manifest.Dependency = .{ .name = "signed", .source = .{ .remote = .{ .url = "https://example.org/signed.zip", .hash = "N-V-0" } } };
    const nested_path = "samples" ++ std.Io.Dir.path.sep_str ++ "x" ++ std.Io.Dir.path.sep_str ++ "build.zig.zon";
    var fields = own.normal[1].prebuilt.?;
    try std.testing.expect(try prebuiltIn(a, fields, plain, nested_path) == null);
    fields.publisher = .{ .openpgp = "samples/x/keys/k.asc" };
    try std.testing.expectEqualStrings("keys/k.asc", (try prebuiltIn(a, fields, plain, nested_path)).?.publisher.openpgp);
}

/// The package's graph, resolved: a workspace's members are main modules beside it.
pub fn resolved(input: Input, parsed: manifest.Manifest) !resolve.Resolution {
    return resolve.resolve(try resolving(input, parsed));
}

/// What `resolved` resolves: the package with the manifest `parsed`, and a workspace's members.
pub fn resolving(input: Input, parsed: manifest.Manifest) !resolve.Input {
    return .{ .io = input.io, .a = input.a, .environ = input.environ, .zig = input.zig, .package = input.package, .root = input.package, .parsed = parsed, .members = try workspace.building(input.io, input.a, input.environ, input.package) };
}

test "a nested manifest takes the package's pin of a tool, whichever list it has it in" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pin = ".gate = .{{ .url = \"git+https://example.org/gate?ref=v0.{s}.0#{s}\", .hash = \"gate-0.{s}.0-x\" }}";
    const lists = [_][]const u8{ "tools", "dev_dependencies" };
    for (lists) |list| {
        try tmp.dir.createDirPath(io, list);
        try tmp.dir.writeFile(io, .{ .sub_path = try a.print("{s}/build.zig.zon", .{list}), .data = try a.print(".{{ .name = .x, .{s} = .{{ " ++ pin ++ " }} }}\n", .{ list, "1", "11", "1" }) });
    }
    const own = try manifest.parse(a, try a.dupeSentinel(u8, try a.print(".{{ .name = .x, .tools = .{{ " ++ pin ++ " }} }}\n", .{ "2", "22", "2" }), 0));
    const input: Input = .{ .io = io, .a = a, .environ = undefined, .zig = "", .package = try tmp.dir.realPathFileAlloc(io, ".", a) };
    const files = try nested(input, own);
    try std.testing.expectEqual(lists.len, files.len);
    for (files) |file| {
        const now = try manifest.parse(a, file.text);
        const kind: manifest.Kind = if (std.mem.startsWith(u8, file.path, "tools")) .tool else .dev;
        try std.testing.expectEqual(1, now.list(kind).len);
        try std.testing.expectEqualStrings("gate-0.2.0-x", now.list(kind)[0].source.remote.hash);
    }
}

/// A dependency's selected revision as a person reads it: name, version, hash.
pub fn describe(resolution: resolve.Resolution, dependency: manifest.Dependency) ![]const u8 {
    const a = resolution.input.a;
    const hash = dependency.source.remote.hash;
    const revision = resolution.graph.read.get(hash) orelse return a.print("{s} {s}", .{ dependency.name, hash });
    return a.print("{s} {f} ({s})", .{ revision.identity.name, revision.version, hash });
}

/// `text` with each entry put in, each recorded in `moves`.
fn repin(input: Input, moves: *std.ArrayList(Move), text: [:0]const u8, pins: []const manifest.Repin, how: How, resolution: ?resolve.Resolution) ![:0]const u8 {
    var out = text;
    for (pins) |pin| {
        aegis.assert.invariant(std.mem.eql(u8, pin.directory, input.package), "a tidy writes only the package's manifest");
        const to = if (resolution) |r| try describe(r, pin.to) else pin.to.source.remote.hash;
        try moves.append(input.a, .{ .name = pin.from.name, .how = how, .to = to });
        out = try manifest.put(input.a, out, pin.kind, pin.to);
    }
    return out;
}
