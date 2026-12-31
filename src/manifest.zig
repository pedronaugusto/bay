//! A package's `build.zig.zon`, read and edited through Zig's own parser.
//! `.dev_dependencies` and `.tools` sit beside `.dependencies` with the same entries;
//! Zig ignores both fields, so a package that depends on this one never sees them.
const std = @import("std");
const builtin = @import("builtin");
const Ast = std.zig.Ast;
const Tree = @import("zon.zig").Tree;
const tree_names = @import("tree.zig");

/// Which list a dependency belongs to: what the package ships, what its tests and
/// benchmarks compile against, or a program or build helper its development build runs.
pub const Kind = enum {
    normal,
    dev,
    tool,

    /// Every list.
    pub const all = [_]Kind{ .normal, .dev, .tool };
    /// The lists that make one graph with the package; each tool has a graph of its own.
    pub const graph = [_]Kind{ .normal, .dev };

    pub fn field(kind: Kind) []const u8 {
        return switch (kind) {
            .normal => "dependencies",
            .dev => "dev_dependencies",
            .tool => "tools",
        };
    }
};

/// Where a dependency comes from: fetched and pinned by hash, or a directory
/// relative to the manifest.
pub const Source = union(enum) {
    remote: struct { url: []const u8, hash: []const u8 },
    path: []const u8,
};

pub const Dependency = struct {
    name: []const u8,
    source: Source,
    lazy: bool = false,
    /// bay's fields of a pin whose URL is `bay+`: an archive bay fetches and checks.
    prebuilt: ?Prebuilt = null,
};

/// A prebuilt pin's fields beside Zig's (docs/design.md, Prebuilt pins): what bay checks of the
/// archive before it unpacks a byte, and where its licence is stated.
pub const Prebuilt = struct {
    /// The archive's SHA-256.
    sha256: [32]u8,
    /// The archive's length: the download stops past it.
    size: u64,
    publisher: Publisher,
    /// The path, in the unpacked tree, of the file that states the licence.
    license: []const u8,
};

/// Who vouches for a prebuilt's archive besides its pin.
pub const Publisher = union(enum) {
    /// A minisign public key (`RW…`); the signature is at the URL plus `.minisig`.
    minisign: []const u8,
    /// An OpenPGP key file in the package; the signature is at the URL plus `.sig`.
    openpgp: []const u8,
    /// nuget.org's catalog: the package's SHA-512 as nuget.org holds it; with a root, the
    /// package's author signature too, chained to that root (cloak's `cloak-nuget-check`).
    nuget: ?NugetRoot,
    /// No one, written by hand so the choice is seen.
    none,
};

/// The root a NuGet package's author signature must chain to: a certificate at `url`, held
/// to its SHA-256.
pub const NugetRoot = struct { url: []const u8, sha256: [32]u8 };

/// One entry of the manifest in `directory` that must change: `from`, in the
/// list `kind`, becomes `to`.
pub const Repin = struct { directory: []const u8, kind: Kind, from: Dependency, to: Dependency };

/// What a Zig package hash names: `<name>-<version>-<44 characters>`.
pub const Named = struct { name: []const u8, version: std.SemanticVersion };

pub fn named(hash: []const u8) ?Named {
    const suffix = 44;
    const dash = std.mem.findScalar(u8, hash, '-') orelse return null;
    if (hash.len < dash + 1 + 1 + suffix or hash[hash.len - suffix - 1] != '-') return null;
    const version = std.SemanticVersion.parse(hash[dash + 1 .. hash.len - suffix - 1]) catch return null;
    return .{ .name = hash[0..dash], .version = version };
}

pub const Manifest = struct {
    name: []const u8,
    /// The package's `.version`; a manifest without one is 0.0.0.
    version: []const u8 = "0.0.0",
    /// With the name, what the package is whatever its revision; 0 when absent.
    fingerprint: u64 = 0,
    minimum_zig_version: ?[]const u8,
    normal: []const Dependency,
    dev: []const Dependency,
    /// bay's: what the development build runs, each resolved in a graph of its own.
    tools: []const Dependency = &.{},
    /// bay's: packages replaced for the whole graph when this package is the root.
    overrides: []const Dependency = &.{},
    /// bay's: packages whose incompatible lines may be selected side by side.
    coexist: []const []const u8 = &.{},
    /// bay's: the exact Zig this package builds with; else `minimum_zig_version`.
    zig_version: ?[]const u8 = null,
    /// bay's: versions of this package no selection may pick, read from its newest manifest, each
    /// entry as `remote.Retraction` reads it.
    retracted: []const []const u8 = &.{},

    /// The dependencies of the list `kind`.
    pub fn list(m: Manifest, kind: Kind) []const Dependency {
        return switch (kind) {
            .normal => m.normal,
            .dev => m.dev,
            .tool => m.tools,
        };
    }

    /// The lists `kinds` names, in that order.
    pub fn lists(m: Manifest, comptime kinds: []const Kind) [kinds.len][]const Dependency {
        var found: [kinds.len][]const Dependency = undefined;
        for (&found, kinds) |*dependencies_of, kind| dependencies_of.* = m.list(kind);
        return found;
    }

    /// Whether the package has a development build of its own to run: a dev dependency or a tool.
    pub fn developed(m: Manifest) bool {
        return m.dev.len + m.tools.len != 0;
    }

    /// Where the list `kind` is kept.
    fn slot(m: *Manifest, kind: Kind) *[]const Dependency {
        return switch (kind) {
            .normal => &m.normal,
            .dev => &m.dev,
            .tool => &m.tools,
        };
    }
};

/// What a manifest bay can read is refused for.
pub const Refused = error{ AbsolutePath, NamedTwice };

pub const ParseError = Refused || error{ InvalidManifest, OutOfMemory };

/// Why a manifest is refused, after the path to it.
pub fn why(refused: Refused) []const u8 {
    return switch (refused) {
        error.AbsolutePath => "a dependency's .path is absolute; Zig takes only a path relative to the package",
        error.NamedTwice => "a name in .tools is in .dependencies or .dev_dependencies too; the development build reaches each by its name, so a name is in .tools or in the package's own graph, never both",
    };
}

/// Reads the fields bay needs. Strings are owned by `arena`. The manifest is read from Zig's syntax
/// tree, as Zig reads it: a field read here is refused where it is given twice, names and strings
/// are read by `std.zig.string_literal`, text that is not UTF-8 or nests past 128 is refused before
/// the parse, and a field not read here is parsed and no more. A dependency's fields are all read:
/// one bay does not know is refused.
pub fn parse(arena: std.mem.Allocator, source: [:0]const u8) ParseError!Manifest {
    const tree: Tree = try .init(arena, source);
    const root = try tree.fields(tree.root()) orelse return error.InvalidManifest;
    const own = try Tree.field(root, "name") orelse return error.InvalidManifest;
    var manifest: Manifest = .{ .name = try enumLiteral(&tree, own), .minimum_zig_version = null, .normal = &.{}, .dev = &.{} };
    // It names directories bay makes, so it is one name, and leaves room for what is put after it.
    if (std.mem.findScalar(u8, manifest.name, '/') != null or !tree_names.contained(manifest.name) or tree_names.units(manifest.name) > longest_package_name) return error.InvalidManifest;
    if (try Tree.field(root, "minimum_zig_version")) |value| manifest.minimum_zig_version = try string(&tree, value);
    if (try Tree.field(root, "version")) |value| manifest.version = try string(&tree, value);
    if (try Tree.field(root, "zig_version")) |value| manifest.zig_version = try string(&tree, value);
    if (try Tree.field(root, "fingerprint")) |value| manifest.fingerprint = try unsigned(&tree, value);
    if (try Tree.field(root, "overrides")) |value| manifest.overrides = try dependencies(&tree, value);
    if (try Tree.field(root, "coexist")) |value| manifest.coexist = try each([]const u8, &tree, value, enumLiteral);
    if (try Tree.field(root, "retracted")) |value| manifest.retracted = try each([]const u8, &tree, value, string);
    for (Kind.all) |kind| {
        if (try Tree.field(root, kind.field())) |value| manifest.slot(kind).* = try dependencies(&tree, value);
    }
    for (manifest.tools) |tool| for (manifest.lists(&Kind.graph)) |others| for (others) |other| {
        if (std.mem.eql(u8, tool.name, other.name)) return error.NamedTwice;
    };
    return manifest;
}

fn string(tree: *const Tree, node: Tree.Node) ParseError![]const u8 {
    return try tree.string(node) orelse error.InvalidManifest;
}

/// A package's name: `.aegis`.
fn enumLiteral(tree: *const Tree, node: Tree.Node) ParseError![]const u8 {
    return try tree.enumLiteral(node) orelse error.InvalidManifest;
}

/// A whole number that fits a u64.
fn unsigned(tree: *const Tree, node: Tree.Node) ParseError!u64 {
    return tree.unsigned(node) orelse error.InvalidManifest;
}

/// A path in a prebuilt's tree or its package, as a pin names it: one that stays inside
/// (`tree.Inside`), as a dependency's manifest is another's word.
fn inside(tree: *const Tree, node: Tree.Node) ParseError![]const u8 {
    const kept = @import("aegis").input.Untrusted([]const u8).init(try string(tree, node)).parse({}, tree_names.Inside.parse) catch return error.InvalidManifest;
    return kept.path;
}

/// A list, each item as `one` reads it: `.{ "0.2.1", "0.3.0" }`, `.{ .aegis, .glint }`.
fn each(comptime T: type, tree: *const Tree, node: Tree.Node, comptime one: fn (*const Tree, Tree.Node) ParseError!T) ParseError![]const T {
    const items = try tree.items(node) orelse return error.InvalidManifest;
    const list = try tree.a.alloc(T, items.len);
    for (items, list) |item, *slot| slot.* = try one(tree, item);
    return list;
}

fn dependencies(tree: *const Tree, node: Tree.Node) ParseError![]const Dependency {
    const all = try tree.entries(node) orelse return error.InvalidManifest;
    const list = try tree.a.alloc(Dependency, all.len);
    for (all, list) |entry, *dependency| dependency.* = try dependencyOf(tree, entry);
    return list;
}

fn dependencyOf(tree: *const Tree, entry: Tree.Field) ParseError!Dependency {
    var url: ?[]const u8 = null;
    var hash: ?[]const u8 = null;
    var path: ?[]const u8 = null;
    var lazy = false;
    // A prebuilt's fields.
    var sha256: ?[32]u8 = null;
    var size: ?u64 = null;
    var publisher: ?Publisher = null;
    var license: ?[]const u8 = null;
    for (try tree.entries(entry.value) orelse return error.InvalidManifest) |pair| {
        const field = std.meta.stringToEnum(enum { url, hash, path, lazy, sha256, size, publisher, license }, pair.name) orelse return error.InvalidManifest;
        switch (field) {
            .url => url = try string(tree, pair.value),
            .hash => hash = try string(tree, pair.value),
            .path => path = try string(tree, pair.value),
            .lazy => lazy = tree.boolean(pair.value) orelse return error.InvalidManifest,
            .sha256 => sha256 = try digest(tree, pair.value),
            .size => size = try unsigned(tree, pair.value),
            .publisher => publisher = try publisherOf(tree, pair.value),
            .license => license = try inside(tree, pair.value),
        }
    }
    // A name is a folder of patches', a hash and a path what is looked for on disk.
    if (tree_names.units(entry.name) > tree_names.longest_name) return error.InvalidManifest;
    if (hash) |h| if (!isHash(h)) return error.InvalidManifest;
    if (path) |p| if (!tree_names.nameable(p)) return error.InvalidManifest;
    // Zig refuses an absolute path ("expected path relative to build root"), and bay
    // writes each path again below the root it builds, so it refuses one here, where read.
    if (path) |p| if (std.Io.Dir.path.isAbsolute(p)) return error.AbsolutePath;
    const source: Source = if (path) |p| .{ .path = p } else .{ .remote = .{ .url = url orelse return error.InvalidManifest, .hash = hash orelse return error.InvalidManifest } };
    // A `bay+` URL is a prebuilt and has every one of its fields; no other pin has any.
    const prebuilt: ?Prebuilt = if (source == .remote and std.mem.startsWith(u8, source.remote.url, prebuilt_prefix)) .{
        .sha256 = sha256 orelse return error.InvalidManifest,
        .size = size orelse return error.InvalidManifest,
        .publisher = publisher orelse return error.InvalidManifest,
        .license = license orelse return error.InvalidManifest,
    } else if (sha256 != null or size != null or publisher != null or license != null) return error.InvalidManifest else null;
    return .{ .name = entry.name, .source = source, .lazy = lazy, .prebuilt = prebuilt };
}

/// The longest name a package may have here: past Zig's own 32, which its build holds it to, and
/// short of a file's by what bay puts after one.
const longest_package_name = 128;

/// The longest hash Zig gives a package (`Package.Hash.max_len`, lib/compiler/Maker/Package.zig):
/// a name and a version of at most 32 bytes, and 44 characters of an id, a size and a digest.
const longest_hash = 32 + 1 + 32 + 1 + 44;

/// Whether `text` is written as Zig writes a package's hash: an identifier, a version and
/// URL-safe base64 joined by `-`, or an older one's hexadecimal digits, and no longer than one is.
fn isHash(text: []const u8) bool {
    if (text.len == 0 or text.len > longest_hash) return false;
    for (text) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '+', '.' => {},
        else => return false,
    };
    // Characters of a version, and never a name of their own.
    return std.mem.trim(u8, text, ".").len != 0;
}

test "a dependency's hash is written as Zig writes one, and its name and path are ones a system can hold" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = ".{ .name = .demo, .dependencies = .{ ";
    const zigs: [longest_hash]u8 = @splat('h');
    for ([_][]const u8{ "aegis-0.6.0-rsxoust4DwC5gBPg1qqWW-is6aWpc-_QkzGY11xwzsU3", "N-V-__8AAGVbtgC1hJ0Cm64qW3BbGIMGb--Sg6Rb7t8GVPbY", "a-1.0.0-rc.1+b.2-x", &zigs }) |hash| {
        const parsed = try parse(a, try a.printSentinel("{s}.x = .{{ .url = \"https://example.org/x.tar.gz\", .hash = \"{s}\" }} }} }}", .{ head, hash }, 0));
        try std.testing.expectEqualStrings(hash, parsed.normal[0].source.remote.hash);
    }
    for ([_][]const u8{ "", ".", "..", "a/b", "a?b", "a b", &zigs ++ "h" }) |hash|
        try std.testing.expectError(error.InvalidManifest, parse(a, try a.printSentinel("{s}.x = .{{ .url = \"https://example.org/x.tar.gz\", .hash = \"{s}\" }} }} }}", .{ head, hash }, 0)));
    const name: [tree_names.longest_name]u8 = @splat('n');
    for ([_][]const u8{ "../x", &name }) |path|
        try std.testing.expectEqualStrings(path, (try parse(a, try a.printSentinel("{s}.x = .{{ .path = \"{s}\" }} }} }}", .{ head, path }, 0))).normal[0].source.path);
    try std.testing.expectError(error.InvalidManifest, parse(a, try a.printSentinel("{s}.x = .{{ .path = \"../{s}n\" }} }} }}", .{ head, &name }, 0)));
    try std.testing.expectError(error.InvalidManifest, parse(a, try a.printSentinel("{s}.{s}n = .{{ .path = \"../x\" }} }} }}", .{ head, &name }, 0)));
    // The package's own is one name.
    for ([_][]const u8{ "@\"a/b\"", "@\"..\"", &@as([longest_package_name + 1]u8, @splat('n')) }) |own|
        try std.testing.expectError(error.InvalidManifest, parse(a, try a.printSentinel(".{{ .name = .{s} }}", .{own}, 0)));
}

/// What a prebuilt's URL starts with: the publisher's URL behind bay's prefix.
pub const prebuilt_prefix = "bay+";

/// A SHA-256 written as 64 hexadecimal digits.
fn digest(tree: *const Tree, node: Tree.Node) ParseError![32]u8 {
    const hex = try string(tree, node);
    if (hex.len != 64) return error.InvalidManifest;
    var bytes: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, hex) catch return error.InvalidManifest;
    return bytes;
}

/// `.nuget`, `.none`, or `.{ .minisign = "<key>" }`, `.{ .openpgp = "<key file>" }`.
fn publisherOf(tree: *const Tree, node: Tree.Node) ParseError!Publisher {
    if (try tree.enumLiteral(node)) |text| {
        if (std.mem.eql(u8, text, "nuget")) return .{ .nuget = null };
        if (std.mem.eql(u8, text, "none")) return .none;
        return error.InvalidManifest;
    }
    const all = try tree.entries(node) orelse return error.InvalidManifest;
    if (all.len != 1) return error.InvalidManifest;
    const only = all[0]; // safe: there is one
    if (std.mem.eql(u8, only.name, "nuget")) return .{ .nuget = try nugetRootOf(tree, only.value) };
    if (std.mem.eql(u8, only.name, "minisign")) return .{ .minisign = try string(tree, only.value) };
    if (std.mem.eql(u8, only.name, "openpgp")) return .{ .openpgp = try inside(tree, only.value) };
    return error.InvalidManifest;
}

/// `.{ .root = "<https url>", .root_sha256 = "<64 hex digits>" }`.
fn nugetRootOf(tree: *const Tree, node: Tree.Node) ParseError!NugetRoot {
    const all = try tree.entries(node) orelse return error.InvalidManifest;
    if (all.len != 2) return error.InvalidManifest;
    const url = try string(tree, try Tree.field(all, "root") orelse return error.InvalidManifest);
    if (!std.mem.startsWith(u8, url, "https://")) return error.InvalidManifest;
    return .{ .url = url, .sha256 = try digest(tree, try Tree.field(all, "root_sha256") orelse return error.InvalidManifest) };
}

/// `source` with `dependency` in the `kind` list, added or replaced in place,
/// formatted as `zig fmt` formats a manifest. A pin that only moves to another URL and hash
/// has those two strings replaced and nothing else, so the file keeps its layout and comments.
pub fn put(gpa: std.mem.Allocator, source: [:0]const u8, kind: Kind, dependency: Dependency) ![:0]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try a.print(".{f} = {f},\n", .{ std.zig.fmtId(dependency.name), entryText(dependency) });
    const located = try locate(a, source, kind, dependency.name);
    if (located.pin) |pin| if (dependency.source == .remote and dependency.prebuilt == null and dependency.lazy == pin.lazy) return movePin(gpa, source, pin, dependency.source.remote);
    const edited = if (located.entry) |range|
        // The entry's own line ending stays after it.
        try splice(a, source, range, text[0 .. text.len - 1])
    else if (located.list) |list|
        try splice(a, source, .{ .start = list.close, .end = list.close }, try a.print("{s}{s}", .{ if (list.needs_comma) "," else "", text }))
    else
        try splice(a, source, .{ .start = located.root_close, .end = located.root_close }, try a.print("{s}.{s} = .{{\n{s}}},\n", .{ if (located.root_needs_comma) "," else "", kind.field(), text }));
    return format(gpa, edited);
}

/// `source` with an empty `kind` list when it has none, else `null`: nothing to change.
pub fn ensureList(gpa: std.mem.Allocator, source: [:0]const u8, kind: Kind) !?[:0]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const located = try locate(a, source, kind, "");
    if (located.list != null) return null;
    const text = try a.print("{s}.{s} = .{{}},\n", .{ if (located.root_needs_comma) "," else "", kind.field() });
    return try format(gpa, try splice(a, source, .{ .start = located.root_close, .end = located.root_close }, text));
}

/// `source` without the dependency `name` in the `kind` list; `error.NotFound` when there is none.
pub fn remove(gpa: std.mem.Allocator, source: [:0]const u8, kind: Kind, name: []const u8) ![:0]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const range = (try locate(a, source, kind, name)).entry orelse return error.NotFound;
    return format(gpa, try splice(a, source, range, ""));
}

/// `source` with the package's `.version` set to `version`, nothing else moved:
/// only the string is replaced, so the file keeps its layout and comments.
pub fn setVersion(gpa: std.mem.Allocator, source: [:0]const u8, version: std.SemanticVersion) ![:0]u8 {
    const text = try gpa.print("\"{f}\"", .{version});
    defer gpa.free(text);
    return setToken(gpa, source, "version", .string_literal, text);
}

/// `source` with the package's `.fingerprint` set to `fingerprint`, nothing else moved.
pub fn setFingerprint(gpa: std.mem.Allocator, source: [:0]const u8, fingerprint: u64) ![:0]u8 {
    const text = try gpa.print("0x{x}", .{fingerprint});
    defer gpa.free(text);
    return setToken(gpa, source, "fingerprint", .number_literal, text);
}

/// `source` with the value of its field `name`, one token of kind `tag`, written `text`.
fn setToken(gpa: std.mem.Allocator, source: [:0]const u8, name: []const u8, tag: std.zig.Token.Tag, text: []const u8) ![:0]u8 {
    var tree = try Ast.parse(gpa, source, .{ .mode = .zon });
    defer tree.deinit(gpa);
    if (tree.errors.len != 0) return error.InvalidManifest;
    var buffer: [2]Ast.Node.Index = undefined;
    const root = tree.fullStructInit(&buffer, tree.nodeData(.root).node) orelse return error.InvalidManifest;
    for (root.ast.fields) |field| {
        if (!std.mem.eql(u8, fieldName(tree, field), name)) continue;
        const token = tree.firstToken(field);
        if (tree.tokenTag(token) != tag or tree.lastToken(field) != token) return error.InvalidManifest;
        const start = tree.tokenStart(token);
        return splice(gpa, source, .{ .start = start, .end = start + tree.tokenSlice(token).len }, text);
    }
    return error.InvalidManifest;
}

test "a manifest's fingerprint is set and nothing else moves" {
    const a = std.testing.allocator;
    const text = try setFingerprint(a, ".{\n    .name = .x,\n    .fingerprint = 0xd8fa4f9a_00000001, // the package\n    .dependencies = .{},\n}\n", 0xd8fa4f9a00000002);
    defer a.free(text);
    try std.testing.expectEqualStrings(".{\n    .name = .x,\n    .fingerprint = 0xd8fa4f9a00000002, // the package\n    .dependencies = .{},\n}\n", text);
    try std.testing.expectError(error.InvalidManifest, setFingerprint(a, ".{ .name = .x }", 1));
}

test "a manifest's version is set and nothing else moves" {
    const a = std.testing.allocator;
    const text = try setVersion(a, ".{\n    .name = .x, // the name\n    .version = \"0.1.0\",\n    .dependencies = .{ .d = .{ .url = \"u\", .hash = \"d-0.1.0-x\" } },\n}\n", .{ .major = 0, .minor = 2, .patch = 0 });
    defer a.free(text);
    try std.testing.expectEqualStrings(".{\n    .name = .x, // the name\n    .version = \"0.2.0\",\n    .dependencies = .{ .d = .{ .url = \"u\", .hash = \"d-0.1.0-x\" } },\n}\n", text);
    try std.testing.expectError(error.InvalidManifest, setVersion(a, ".{ .name = .x }", .{ .major = 0, .minor = 1, .patch = 0 }));
}

/// A path as a manifest holds it: escaped as a ZON string, with `/` between its
/// parts on every host, so a manifest written on Windows reads the same elsewhere.
pub fn portable(path: []const u8) std.fmt.Alt([]const u8, writePortable) {
    return .{ .data = path };
}

fn writePortable(path: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
    var parts = std.mem.splitScalar(u8, path, '\\');
    var first = true;
    while (parts.next()) |part| : (first = false) {
        if (!first) try w.writeByte('/');
        try w.print("{f}", .{std.zig.fmtString(part)});
    }
}

fn entryText(dependency: Dependency) std.fmt.Alt(Dependency, writeEntry) {
    return .{ .data = dependency };
}

fn writeEntry(dependency: Dependency, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll(".{\n");
    switch (dependency.source) {
        .remote => |remote| try w.print(".url = \"{f}\",\n.hash = \"{f}\",\n", .{ std.zig.fmtString(remote.url), std.zig.fmtString(remote.hash) }),
        .path => |path| try w.print(".path = \"{f}\",\n", .{portable(path)}),
    }
    if (dependency.lazy) try w.writeAll(".lazy = true,\n");
    if (dependency.prebuilt) |prebuilt| {
        try w.print(".sha256 = \"{x}\",\n.size = {d},\n", .{ &prebuilt.sha256, prebuilt.size });
        switch (prebuilt.publisher) {
            .minisign => |key| try w.print(".publisher = .{{ .minisign = \"{f}\" }},\n", .{std.zig.fmtString(key)}),
            .openpgp => |file| try w.print(".publisher = .{{ .openpgp = \"{f}\" }},\n", .{portable(file)}),
            .nuget => |given| if (given) |root|
                try w.print(".publisher = .{{ .nuget = .{{ .root = \"{f}\", .root_sha256 = \"{x}\" }} }},\n", .{ std.zig.fmtString(root.url), &root.sha256 })
            else
                try w.writeAll(".publisher = .nuget,\n"),
            .none => try w.writeAll(".publisher = .none,\n"),
        }
        try w.print(".license = \"{f}\",\n", .{portable(prebuilt.license)});
    }
    try w.writeAll("}");
}

const Range = struct { start: usize, end: usize };

const Located = struct {
    /// The whole `.name = .{...},` of an existing entry, trailing comma included.
    entry: ?Range = null,
    /// That entry's strings, where it is a pin with no field but Zig's own.
    pin: ?Pin = null,
    /// The list's literal: where an entry is inserted.
    list: ?struct { close: usize, needs_comma: bool } = null,
    /// The manifest's closing brace: where a missing list is inserted.
    root_close: usize,
    root_needs_comma: bool,
};

/// The URL and hash of a remote pin as they stand in the source, quotes included, and whether
/// it is lazy.
const Pin = struct { url: Range, hash: Range, lazy: bool };

/// `entry`'s pin; null for a path, a prebuilt, or a string written over several lines.
fn pinOf(tree: Ast, entry: Ast.Node.Index) ?Pin {
    var buffer: [2]Ast.Node.Index = undefined;
    const literal = tree.fullStructInit(&buffer, entry) orelse return null;
    var url: ?Range = null;
    var hash: ?Range = null;
    var lazy = false;
    for (literal.ast.fields) |field| {
        const name = fieldName(tree, field);
        const token = tree.firstToken(field);
        if (tree.lastToken(field) != token) return null;
        const start: usize = tree.tokenStart(token);
        const range: Range = .{ .start = start, .end = start + tree.tokenSlice(token).len };
        if (std.mem.eql(u8, name, "lazy")) {
            lazy = std.mem.eql(u8, tree.tokenSlice(token), "true");
        } else if (tree.tokenTag(token) != .string_literal) {
            return null;
        } else if (std.mem.eql(u8, name, "url")) {
            url = range;
        } else if (std.mem.eql(u8, name, "hash")) {
            hash = range;
        } else return null;
    }
    return .{ .url = url orelse return null, .hash = hash orelse return null, .lazy = lazy };
}

/// `source` with the strings of `pin` naming `remote`, nothing else moved.
fn movePin(gpa: std.mem.Allocator, source: []const u8, pin: Pin, remote: @FieldType(Source, "remote")) ![:0]u8 {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // The later of the two first, so the other's place still holds.
    const url_last = pin.url.start > pin.hash.start;
    const url = try a.print("\"{f}\"", .{std.zig.fmtString(remote.url)});
    const hash = try a.print("\"{f}\"", .{std.zig.fmtString(remote.hash)});
    const once = try splice(a, source, if (url_last) pin.url else pin.hash, if (url_last) url else hash);
    return splice(gpa, once, if (url_last) pin.hash else pin.url, if (url_last) hash else url);
}

fn locate(a: std.mem.Allocator, source: [:0]const u8, kind: Kind, name: []const u8) !Located {
    const tree = try Ast.parse(a, source, .{ .mode = .zon });
    if (tree.errors.len != 0) return error.InvalidManifest;
    var buffer: [2]Ast.Node.Index = undefined;
    const root_node = tree.nodeData(.root).node;
    const root = tree.fullStructInit(&buffer, root_node) orelse return error.InvalidManifest;
    var located: Located = .{ .root_close = tree.tokenStart(tree.lastToken(root_node)), .root_needs_comma = needsComma(tree, root_node, root.ast.fields) };
    for (root.ast.fields) |field| {
        if (!std.mem.eql(u8, fieldName(tree, field), kind.field())) continue;
        var list_buffer: [2]Ast.Node.Index = undefined;
        const list = tree.fullStructInit(&list_buffer, field) orelse return error.InvalidManifest;
        located.list = .{ .close = tree.tokenStart(tree.lastToken(field)), .needs_comma = needsComma(tree, field, list.ast.fields) };
        for (list.ast.fields) |entry| {
            if (!std.mem.eql(u8, fieldName(tree, entry), name)) continue;
            // `.name = value`: the dot is three tokens before the value.
            const start = tree.tokenStart(tree.firstToken(entry) - 3);
            var last = tree.lastToken(entry);
            if (tree.tokenTag(last + 1) == .comma) last += 1;
            located.entry = .{ .start = start, .end = tree.tokenStart(last) + tree.tokenSlice(last).len };
            located.pin = pinOf(tree, entry);
        }
    }
    return located;
}

/// The field name of a struct literal's value node, `@"..."` quoting removed.
fn fieldName(tree: Ast, value: Ast.Node.Index) []const u8 {
    const slice = tree.tokenSlice(tree.firstToken(value) - 2);
    return if (std.mem.startsWith(u8, slice, "@\"")) slice[2 .. slice.len - 1] else slice;
}

/// Whether a field inserted before the literal's closing brace needs a comma first.
fn needsComma(tree: Ast, literal: Ast.Node.Index, fields: []const Ast.Node.Index) bool {
    if (fields.len == 0) return false;
    return tree.tokenTag(tree.lastToken(literal) - 1) != .comma;
}

fn splice(a: std.mem.Allocator, source: []const u8, range: Range, text: []const u8) ![:0]u8 {
    return std.mem.concatWithSentinel(a, u8, &.{ source[0..range.start], text, source[range.end..] }, 0);
}

fn format(gpa: std.mem.Allocator, source: [:0]const u8) ![:0]u8 {
    var tree = try Ast.parse(gpa, source, .{ .mode = .zon });
    defer tree.deinit(gpa);
    if (tree.errors.len != 0) return error.InvalidManifest;
    const rendered = try tree.renderAlloc(gpa);
    defer gpa.free(rendered);
    return gpa.dupeSentinel(u8, rendered, 0);
}

/// The URL to fetch to follow a pin: a git URL's recorded `?ref=` as its
/// fragment, or the URL as it is for an archive. Null when a git URL names
/// only a commit.
pub fn following(a: std.mem.Allocator, url: []const u8) !?[]const u8 {
    if (!std.mem.startsWith(u8, url, "git+")) return url;
    const without_commit = url[0 .. std.mem.findScalar(u8, url, '#') orelse url.len];
    const query = std.mem.find(u8, without_commit, "?ref=") orelse return null;
    return try a.print("{s}#{s}", .{ without_commit[0..query], without_commit[query + "?ref=".len ..] });
}

const sample =
    \\.{
    \\    .name = .demo,
    \\    .version = "0.1.0",
    \\    .minimum_zig_version = "0.17.0",
    \\    .fingerprint = 0x1,
    \\    .paths = .{""},
    \\    .dependencies = .{},
    \\}
    \\
;

test "a manifest without dependencies has none of either kind" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const manifest = try parse(arena.allocator(), sample);
    try std.testing.expectEqualStrings("demo", manifest.name);
    try std.testing.expectEqualStrings("0.17.0", manifest.minimum_zig_version.?);
    try std.testing.expectEqual(0, manifest.normal.len);
    try std.testing.expectEqual(0, manifest.dev.len);
}

test "put adds the dev list, then entries, then replaces one in place" {
    const gpa = std.testing.allocator;
    const first = try put(gpa, sample, .dev, .{ .name = "tool", .source = .{ .remote = .{ .url = "git+https://example.org/tool#v1", .hash = "tool-0.1.0-AAAA" } } });
    defer gpa.free(first);
    try std.testing.expectEqualStrings(
        \\.{
        \\    .name = .demo,
        \\    .version = "0.1.0",
        \\    .minimum_zig_version = "0.17.0",
        \\    .fingerprint = 0x1,
        \\    .paths = .{""},
        \\    .dependencies = .{},
        \\    .dev_dependencies = .{
        \\        .tool = .{
        \\            .url = "git+https://example.org/tool#v1",
        \\            .hash = "tool-0.1.0-AAAA",
        \\        },
        \\    },
        \\}
        \\
    , first);
    const second = try put(gpa, first, .dev, .{ .name = "local", .source = .{ .path = "../local" } });
    defer gpa.free(second);
    const third = try put(gpa, second, .dev, .{ .name = "tool", .source = .{ .remote = .{ .url = "git+https://example.org/tool#v2", .hash = "tool-0.2.0-BBBB" } } });
    defer gpa.free(third);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const manifest = try parse(arena.allocator(), third);
    try std.testing.expectEqual(0, manifest.normal.len);
    try std.testing.expectEqual(2, manifest.dev.len);
    try std.testing.expectEqualStrings("tool", manifest.dev[0].name);
    try std.testing.expectEqualStrings("tool-0.2.0-BBBB", manifest.dev[0].source.remote.hash);
    try std.testing.expectEqualStrings("local", manifest.dev[1].name);
    try std.testing.expectEqualStrings("../local", manifest.dev[1].source.path);
    const removed = try remove(gpa, third, .dev, "tool");
    defer gpa.free(removed);
    const after = try parse(arena.allocator(), removed);
    try std.testing.expectEqual(1, after.dev.len);
    try std.testing.expectEqualStrings("local", after.dev[0].name);
    try std.testing.expectError(error.NotFound, remove(gpa, removed, .dev, "tool"));
}

test "a pin that moves keeps the file as it is laid out, its comments too" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = ".{ .name = .x, .version = \"0.1.0\",\n  .dependencies = .{\n    .@\"a-b\" = .{ .hash = \"a-0.1.0-x\", .url = \"git+https://example.org/a#1\", .lazy = true }, // why a\n    .c = .{\n      // why this c\n      .url = \"git+https://example.org/c#1\", .hash = \"c-0.1.0-x\" }, } }\n";
    const moved: Dependency = .{ .name = "a-b", .source = .{ .remote = .{ .url = "git+https://example.org/a?ref=v0.2.0#22", .hash = "a-0.2.0-yy" } }, .lazy = true };
    const first = try put(a, text, .normal, moved);
    const second = try put(a, first, .normal, .{ .name = "c", .source = .{ .remote = .{ .url = "git+https://example.org/c#22", .hash = "c-0.2.0-yy" } } });
    try std.testing.expectEqualStrings(".{ .name = .x, .version = \"0.1.0\",\n  .dependencies = .{\n    .@\"a-b\" = .{ .hash = \"a-0.2.0-yy\", .url = \"git+https://example.org/a?ref=v0.2.0#22\", .lazy = true }, // why a\n    .c = .{\n      // why this c\n      .url = \"git+https://example.org/c#22\", .hash = \"c-0.2.0-yy\" }, } }\n", second);
    // One that changes in anything else is written again whole.
    var eager = moved;
    eager.lazy = false;
    const back = try parse(a, try put(a, text, .normal, eager));
    try std.testing.expect(!back.normal[0].lazy);
    try std.testing.expectEqualStrings("a-0.2.0-yy", back.normal[0].source.remote.hash);
    const by_path = try parse(a, try put(a, text, .normal, .{ .name = "c", .source = .{ .path = "../c" } }));
    try std.testing.expectEqualStrings("../c", by_path.normal[1].source.path);
}

test "a normal dependency goes in .dependencies, lazy when asked" {
    const gpa = std.testing.allocator;
    const result = try put(gpa, sample, .normal, .{ .name = "lib", .source = .{ .remote = .{ .url = "https://example.org/lib.tar.gz", .hash = "lib-1.0.0-CCCC" } }, .lazy = true });
    defer gpa.free(result);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const manifest = try parse(arena.allocator(), result);
    try std.testing.expectEqual(1, manifest.normal.len);
    try std.testing.expect(manifest.normal[0].lazy);
    try std.testing.expectEqual(0, manifest.dev.len);
}

test "put into a manifest whose last field has no trailing comma" {
    const gpa = std.testing.allocator;
    const result = try put(gpa, ".{ .name = .demo, .version = \"0.1.0\" }", .dev, .{ .name = "tool", .source = .{ .path = "tool" } });
    defer gpa.free(result);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const manifest = try parse(arena.allocator(), result);
    try std.testing.expectEqualStrings("tool", manifest.dev[0].source.path);
}

test "a tool is put in .tools, moved there in place and removed from it, and the other lists stay" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try put(a, sample, .dev, .{ .name = "lib", .source = .{ .path = "../lib" } });
    const first = try put(a, text, .tool, .{ .name = "gate", .source = .{ .remote = .{ .url = "git+https://example.org/gate?ref=v0.1.0#11", .hash = "gate-0.1.0-AAAA" } } });
    try std.testing.expect(std.mem.endsWith(u8, first,
        \\    .tools = .{
        \\        .gate = .{
        \\            .url = "git+https://example.org/gate?ref=v0.1.0#11",
        \\            .hash = "gate-0.1.0-AAAA",
        \\        },
        \\    },
        \\}
        \\
    ));
    const moved = try parse(a, try put(a, first, .tool, .{ .name = "gate", .source = .{ .remote = .{ .url = "git+https://example.org/gate?ref=v0.2.0#22", .hash = "gate-0.2.0-BBBB" } } }));
    try std.testing.expectEqual(1, moved.tools.len);
    try std.testing.expectEqualStrings("gate-0.2.0-BBBB", moved.tools[0].source.remote.hash);
    try std.testing.expectEqualStrings("lib", moved.dev[0].name);
    try std.testing.expectEqual(0, moved.normal.len);
    try std.testing.expectError(error.NotFound, remove(a, first, .dev, "gate"));
    const removed = try parse(a, try remove(a, first, .tool, "gate"));
    try std.testing.expectEqual(0, removed.tools.len);
    try std.testing.expectEqual(1, removed.dev.len);
}

test "a name in .tools and in .dependencies is refused" {
    try refusedTwice("dependencies");
}

test "a name in .tools and in .dev_dependencies is refused" {
    try refusedTwice("dev_dependencies");
}

/// A manifest that names `x` in `list` and in `.tools` is refused, whatever pins the two; one
/// whose tool has another name is read.
fn refusedTwice(comptime list: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const listed = ".{ .name = .demo, ." ++ list ++ " = .{ .x = .{ .path = \"../x\" } }, .tools = .{ .";
    try std.testing.expectError(error.NamedTwice, parse(a, listed ++ "x = .{ .path = \"../x\" } } }"));
    try std.testing.expectError(error.NamedTwice, parse(a, listed ++ "x = .{ .url = \"https://example.org/x.tar.gz\", .hash = \"x-0.1.0-AAAA\" } } }"));
    const apart = try parse(a, listed ++ "y = .{ .path = \"../x\" } } }");
    try std.testing.expectEqualStrings("y", apart.tools[0].name);
}

test "a package with a dev dependency or a tool has a development build, and one with neither has not" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(!(try parse(a, ".{ .name = .demo, .dependencies = .{ .x = .{ .path = \"../x\" } }, .dev_dependencies = .{}, .tools = .{} }")).developed());
    try std.testing.expect((try parse(a, ".{ .name = .demo, .dev_dependencies = .{ .x = .{ .path = \"../x\" } } }")).developed());
    try std.testing.expect((try parse(a, ".{ .name = .demo, .tools = .{ .x = .{ .path = \"../x\" } } }")).developed());
}

test "ensureList adds an empty list once" {
    const gpa = std.testing.allocator;
    const added = (try ensureList(gpa, sample, .dev)).?;
    defer gpa.free(added);
    try std.testing.expect(std.mem.find(u8, added, ".dev_dependencies = .{},") != null);
    try std.testing.expectEqual(null, try ensureList(gpa, added, .dev));
    try std.testing.expectEqual(null, try ensureList(gpa, sample, .normal));
}

test "a manifest that is not UTF-8 is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidManifest, parse(arena.allocator(), ".{ .name = .demo, .x = '\xe2\x82' }"));
}

/// The manifest `head` with a field `.x` of `times` of `open`, each closed by `close`.
fn nested(a: std.mem.Allocator, head: []const u8, open: []const u8, times: usize, close: []const u8) ![:0]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try text.print(a, "{s}.x = ", .{head});
    for (0..times) |_| try text.appendSlice(a, open);
    if (close.len == 0) try text.append(a, '1');
    for (0..times) |_| try text.appendSlice(a, close);
    try text.appendSlice(a, " }");
    return a.dupeSentinel(u8, text.items, 0);
}

test "a manifest is read as Zig reads it: a field bay does not read is parsed and no more" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = ".{ .name = .p, .dependencies = .{ .@\"b-c\" = .{ .path = \"src\" } }, ";
    for ([_]struct { [:0]const u8, bool }{
        // A number is not read where its field is not: std's float reader takes neither of these.
        .{ head ++ ".x = 0x.P0 }", true },
        .{ head ++ ".x = 0.0_05e94 }", true },
        .{ head ++ ".x = '\xc3' }", false },
        .{ try nested(a, head, ".{", 127, "}"), true },
        .{ try nested(a, head, ".{", 128, "}"), false },
        .{ try nested(a, head, "~", 128, ""), false },
        .{ head ++ ".dependencies = .{} }", false },
        .{ head ++ ".x = 1, .x = 2 }", true },
        .{ ".{ .@\"n\\x61me\" = .p, .dependencies = .{ .@\"b\\x2dc\" = .{ .path = \"s\\x72c\" } } }", true },
        .{ ".{ .@\"n\\q\" = .p, .dependencies = .{} }", false },
        // A dependency's fields are all read.
        .{ ".{ .name = .p, .dependencies = .{ .a = .{ .path = \"a\", .x = 0x.P0 } } }", false },
        .{ ".{ .name = .p, .dependencies = .{ .a = .{ .path = \"a\", .path = \"b\" } } }", false },
        // A fingerprint is a whole number.
        .{ ".{ .name = .p, .fingerprint = 0x.P0 }", false },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case[0]});
        if (case[1]) {
            const manifest = try parse(a, case[0]);
            try std.testing.expectEqualStrings("p", manifest.name);
            try std.testing.expectEqual(1, manifest.normal.len);
            try std.testing.expectEqualStrings("b-c", manifest.normal[0].name);
            try std.testing.expectEqualStrings("src", manifest.normal[0].source.path);
        } else try std.testing.expectError(error.InvalidManifest, parse(a, case[0]));
    }
}

test "a dependency missing its hash is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidManifest, parse(arena.allocator(), ".{ .name = .demo, .dev_dependencies = .{ .tool = .{ .url = \"x\" } } }"));
}

test "a path dependency is relative to the package, as Zig takes it: an absolute one is refused in every list" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const absolute = if (builtin.target.os.tag == .windows) "C:\\\\work\\\\tool" else "/work/tool";
    inline for (.{ "dependencies", "dev_dependencies", "tools", "overrides" }) |list| {
        try std.testing.expectError(error.AbsolutePath, parse(a, ".{ .name = .demo, ." ++ list ++ " = .{ .tool = .{ .path = \"" ++ absolute ++ "\" } } }"));
        const relative = try parse(a, ".{ .name = .demo, ." ++ list ++ " = .{ .tool = .{ .path = \"../tool\" } } }");
        const read = if (comptime std.mem.eql(u8, list, "dependencies")) relative.normal else if (comptime std.mem.eql(u8, list, "dev_dependencies")) relative.dev else if (comptime std.mem.eql(u8, list, "tools")) relative.tools else relative.overrides;
        try std.testing.expectEqualStrings("../tool", read[0].source.path);
    }
}

test "a prebuilt pin's fields are read, and put writes them back as they were" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\.{
        \\    .name = .demo,
        \\    .dev_dependencies = .{
        \\        .layers = .{
        \\            .url = "bay+https://repo.msys2.org/mingw/clang64/layers-1.4.363.0-1-any.pkg.tar.zst",
        \\            .hash = "N-V-__8AAC_9ngkzIdjDIfoFKFszRY5WsaeewthaOGDNyBWZ",
        \\            .lazy = true,
        \\            .sha256 = "d1a8baa9b2309edf9fd11dff8cf3bbbfc7104f9093894ef2f2221445960a7e20",
        \\            .size = 6218920,
        \\            .publisher = .{ .openpgp = "keys/msys2.pgp" },
        \\            .license = "clang64/share/licenses/vulkan-validation-layers/LICENSE",
        \\        },
        \\        .agility = .{
        \\            .url = "bay+https://api.nuget.org/v3-flatcontainer/microsoft.direct3d.d3d12/1.619.6/microsoft.direct3d.d3d12.1.619.6.nupkg",
        \\            .hash = "N-V-__8AAGVbtgC1hJ0Cm64qW3BbGIMGb--Sg6Rb7t8GVPbY",
        \\            .sha256 = "08f04892000000000000000000000000000000000000000000000000000af1e9",
        \\            .size = 35477552,
        \\            .publisher = .nuget,
        \\            .license = "LICENSE.txt",
        \\        },
        \\    },
        \\}
        \\
    ;
    const parsed = try parse(a, text);
    try std.testing.expectEqual(2, parsed.dev.len);
    const layers = parsed.dev[0].prebuilt.?;
    try std.testing.expectEqualStrings("d1a8baa9b2309edf9fd11dff8cf3bbbfc7104f9093894ef2f2221445960a7e20", &std.fmt.bytesToHex(layers.sha256, .lower));
    try std.testing.expectEqual(6218920, layers.size);
    try std.testing.expectEqualStrings("keys/msys2.pgp", layers.publisher.openpgp);
    try std.testing.expectEqualStrings("clang64/share/licenses/vulkan-validation-layers/LICENSE", layers.license);
    try std.testing.expect(parsed.dev[0].lazy);
    try std.testing.expectEqual(@as(?NugetRoot, null), parsed.dev[1].prebuilt.?.publisher.nuget);
    // Each entry put back as read leaves the manifest as it was.
    var edited: [:0]const u8 = text;
    for (parsed.dev) |dependency| edited = try put(a, edited, .dev, dependency);
    try std.testing.expectEqualStrings(text, edited);
}

test "a NuGet pin with a root reads back as written, and a root without its digest is refused" {
    const sha = "552f7bdcf1a7af9e6ce672017f4f12abf77240c78e761ac203d1d9d20ac89988";
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\.{ .name = .x, .version = "0.0.0", .fingerprint = 0x1, .dependencies = .{
        \\    .d3d12 = .{
        \\        .url = "bay+https://api.nuget.org/v3-flatcontainer/microsoft.direct3d.d3d12/1.619.6/microsoft.direct3d.d3d12.1.619.6.nupkg",
        \\        .hash = "N-V-x",
        \\        .sha256 = "08f0489281401aa430fc37322d6c3fc98a8025175aacd714c10d562f4963f1e9",
        \\        .size = 35477552,
        \\        .publisher = .{ .nuget = .{ .root = "https://cacerts.digicert.com/DigiCertTrustedRootG4.crt", .root_sha256 = "552f7bdcf1a7af9e6ce672017f4f12abf77240c78e761ac203d1d9d20ac89988" } },
        \\        .license = "LICENSE.txt",
        \\    },
        \\} }
    ;
    const parsed = try parse(a, source);
    const root = parsed.normal[0].prebuilt.?.publisher.nuget.?;
    try std.testing.expectEqualStrings("https://cacerts.digicert.com/DigiCertTrustedRootG4.crt", root.url);
    var want: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&want, sha);
    try std.testing.expectEqualSlices(u8, &want, &root.sha256);
    const written = try a.print("{f}", .{entryText(parsed.normal[0])});
    try std.testing.expect(std.mem.find(u8, written, ".publisher = .{ .nuget = .{ .root = \"https://cacerts.digicert.com/DigiCertTrustedRootG4.crt\", .root_sha256 = \"" ++ sha ++ "\" } },") != null);
    const missing = try std.mem.replaceOwned(u8, a, source, ", .root_sha256 = \"" ++ sha ++ "\"", "");
    try std.testing.expectError(error.InvalidManifest, parse(a, try a.dupeSentinel(u8, missing, 0)));
}

test "a prebuilt's fields belong to a bay+ URL, which must have them all" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fields = ".sha256 = \"d1a8baa9b2309edf9fd11dff8cf3bbbfc7104f9093894ef2f2221445960a7e20\", .size = 1, .publisher = .none, .license = \"LICENSE\"";
    for ([_][]const u8{
        // bay's fields on an archive Zig fetches.
        ".url = \"https://example.org/a.tar.gz\", .hash = \"N-V-x\", " ++ fields,
        // A prebuilt without its publisher, its size or its digest.
        ".url = \"bay+https://example.org/a.zip\", .hash = \"N-V-x\", .sha256 = \"d1a8baa9b2309edf9fd11dff8cf3bbbfc7104f9093894ef2f2221445960a7e20\", .size = 1, .license = \"LICENSE\"",
        ".url = \"bay+https://example.org/a.zip\", .hash = \"N-V-x\", .publisher = .none, .license = \"LICENSE\"",
        // A digest that is not 64 hexadecimal digits, a size that is not a number, a publisher bay does not know.
        ".url = \"bay+https://example.org/a.zip\", .hash = \"N-V-x\", .sha256 = \"d1a8\", .size = 1, .publisher = .none, .license = \"LICENSE\"",
        ".url = \"bay+https://example.org/a.zip\", .hash = \"N-V-x\", .sha256 = \"d1a8baa9b2309edf9fd11dff8cf3bbbfc7104f9093894ef2f2221445960a7e20\", .size = \"1\", .publisher = .none, .license = \"LICENSE\"",
        ".url = \"bay+https://example.org/a.zip\", .hash = \"N-V-x\", .sha256 = \"d1a8baa9b2309edf9fd11dff8cf3bbbfc7104f9093894ef2f2221445960a7e20\", .size = 1, .publisher = .{ .x509 = \"k\" }, .license = \"LICENSE\"",
        ".url = \"bay+https://example.org/a.zip\", .hash = \"N-V-x\", .sha256 = \"d1a8baa9b2309edf9fd11dff8cf3bbbfc7104f9093894ef2f2221445960a7e20\", .size = 1, .publisher = .{ .openpgp = \"k\", .minisign = \"RW\" }, .license = \"LICENSE\"",
        // A prebuilt is fetched, never a path.
        ".path = \"a\", " ++ fields,
        // A licence or key file outside the tree or the package: a dependency's manifest reaches no further.
        ".url = \"bay+https://example.org/a.zip\", .hash = \"N-V-x\", .sha256 = \"d1a8baa9b2309edf9fd11dff8cf3bbbfc7104f9093894ef2f2221445960a7e20\", .size = 1, .publisher = .none, .license = \"../../.ssh/id_ed25519\"",
        ".url = \"bay+https://example.org/a.zip\", .hash = \"N-V-x\", .sha256 = \"d1a8baa9b2309edf9fd11dff8cf3bbbfc7104f9093894ef2f2221445960a7e20\", .size = 1, .publisher = .none, .license = \"/etc/passwd\"",
        ".url = \"bay+https://example.org/a.zip\", .hash = \"N-V-x\", .sha256 = \"d1a8baa9b2309edf9fd11dff8cf3bbbfc7104f9093894ef2f2221445960a7e20\", .size = 1, .publisher = .{ .openpgp = \"C:\\\\keys\\\\k.asc\" }, .license = \"LICENSE\"",
        ".url = \"bay+https://example.org/a.zip\", .hash = \"N-V-x\", .sha256 = \"d1a8baa9b2309edf9fd11dff8cf3bbbfc7104f9093894ef2f2221445960a7e20\", .size = 1, .publisher = .{ .openpgp = \"keys/../../k.asc\" }, .license = \"LICENSE\"",
    }) |entry| {
        const text = try a.dupeSentinel(u8, try std.mem.concat(a, u8, &.{ ".{ .name = .demo, .dependencies = .{ .a = .{ ", entry, " } } }" }), 0);
        try std.testing.expectError(error.InvalidManifest, parse(a, text));
    }
}

test "any bytes parse or are refused, and a dependency put into what parses parses back" {
    const shakedown = @import("shakedown");
    const examples: []const []const u8 = &.{
        ".{ .name = .demo, .version = \"0.0.0\", .dependencies = .{} }",
        ".{ .name = .demo, .dependencies = .{ .a = .{ .url = \"git+https://example.org/a#1\", .hash = \"a-1\", .lazy = true } }, .dev_dependencies = .{ .t = .{ .path = \"../t\" } } }",
        ".{ .name = .demo, .dependencies = .{ .a = .{ .path = \"../a\" } }, .tools = .{ .t = .{ .url = \"git+https://example.org/t#1\", .hash = \"t-1\" } } }",
        ".{ .name = .demo, .paths = .{\"\"} }",
        ".{ .name = .demo, .x = 0x.P0, .y = 0.0_05e94 }",
        ".{ .name = .demo, .dependencies = .{ .p = .{ .url = \"bay+https://example.org/p.zip\", .hash = \"N-V-p\", .sha256 = \"d1a8baa9b2309edf9fd11dff8cf3bbbfc7104f9093894ef2f2221445960a7e20\", .size = 6218920, .publisher = .{ .openpgp = \"keys/k.pgp\" }, .license = \"LICENSE\" } } }",
    };
    const property = struct {
        fn body(_: void, case: *shakedown.Case) anyerror!void {
            var bytes: [4096]u8 = undefined;
            try parseAny(shakedown.gen.mutated(case.source, &bytes, examples));
        }
    };
    for (examples) |example| try parseAny(example);
    try shakedown.check(std.testing.allocator, {}, property.body, .{});
}

test "dependencies written in every form a manifest takes parse back as written" {
    const shakedown = @import("shakedown");
    const property = struct {
        fn body(_: void, case: *shakedown.Case) anyerror!void {
            var arena: std.heap.ArenaAllocator = .init(case.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            var written: [Kind.all.len]std.Io.Writer.Allocating = undefined;
            for (&written) |*text| text.* = .init(a);
            var wants: [Kind.all.len]std.ArrayList(Dependency) = @splat(.empty);
            const spellings = [_][]const u8{ "", "-core", "_x" };
            for (0..shakedown.gen.intRange(case.source, usize, 0, 10)) |n| {
                const name = try a.print("d{d}{s}", .{ n, spellings[shakedown.gen.intRange(case.source, usize, 0, spellings.len - 1)] });
                const kind = shakedown.gen.intRange(case.source, usize, 0, Kind.all.len - 1);
                const lazy = shakedown.gen.boolean(case.source);
                const source: Source = if (shakedown.gen.boolean(case.source))
                    .{ .remote = .{ .url = try a.print("git+https://example.org/{s}#{d}", .{ name, n }), .hash = try a.print("{s}-0.{d}.0-x", .{ name, n }) } }
                else
                    .{ .path = try a.print("../{s}", .{name}) };
                const w = &written[kind].writer;
                try w.print(".{f} = .{{ ", .{std.zig.fmtIdPU(name)});
                switch (source) {
                    .remote => |remote| try w.print(".url = \"{s}\", .hash = \"{s}\"", .{ remote.url, remote.hash }),
                    .path => |path| try w.print(".path = \"{s}\"", .{path}),
                }
                // Written false as often as left out: both are a dependency fetched at once.
                if (lazy) try w.writeAll(", .lazy = true") else if (shakedown.gen.boolean(case.source)) try w.writeAll(", .lazy = false");
                try w.writeAll(" }, ");
                try wants[kind].append(a, .{ .name = name, .source = source, .lazy = lazy });
            }
            const text = try a.dupeSentinel(u8, try a.print(".{{ .name = .demo, .version = \"0.0.0\", .dependencies = .{{ {s}}}, .dev_dependencies = .{{ {s}}}, .tools = .{{ {s}}} }}", .{ written[0].written(), written[1].written(), written[2].written() }), 0);
            errdefer std.debug.print("manifest: {s}\n", .{text});
            const parsed = try parse(a, text);
            for (parsed.lists(&Kind.all), wants) |got, want| {
                try std.testing.expectEqual(want.items.len, got.len);
                for (want.items, got) |w, g| {
                    try std.testing.expectEqualStrings(w.name, g.name);
                    try std.testing.expectEqual(w.lazy, g.lazy);
                    try std.testing.expectEqual(std.meta.activeTag(w.source), std.meta.activeTag(g.source));
                    switch (w.source) {
                        .remote => |remote| {
                            try std.testing.expectEqualStrings(remote.url, g.source.remote.url);
                            try std.testing.expectEqualStrings(remote.hash, g.source.remote.hash);
                        },
                        .path => |path| try std.testing.expectEqualStrings(path, g.source.path),
                    }
                    try std.testing.expectEqual(null, g.prebuilt);
                }
            }
        }
    };
    try shakedown.check(std.testing.allocator, {}, property.body, .{});
}

fn parseAny(bytes: []const u8) anyerror!void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = try a.dupeSentinel(u8, bytes, 0);
    _ = parse(a, source) catch |err| switch (err) {
        error.InvalidManifest, error.AbsolutePath, error.NamedTwice => return,
        error.OutOfMemory => return err,
    };
    const added: Dependency = .{ .name = "fuzzed", .source = .{ .path = "../fuzzed" } };
    for (Kind.all) |kind| {
        const edited = try put(a, source, kind, added);
        const back = try parse(a, edited);
        var found = false;
        for (back.list(kind)) |dependency| found = found or std.mem.eql(u8, dependency.name, added.name);
        try std.testing.expect(found);
    }
}

test "the fields resolution reads: version, fingerprint, overrides, coexist, the Zig, retractions" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text =
        \\.{
        \\    .name = .demo,
        \\    .version = "0.4.1",
        \\    .fingerprint = 0xa1b2c3d4e5f60718,
        \\    .minimum_zig_version = "0.17.0",
        \\    .zig_version = "0.17.0",
        \\    .dependencies = .{},
        \\    .overrides = .{ .aegis = .{ .path = "../aegis" } },
        \\    .coexist = .{ .strand, .warp },
        \\    .retracted = .{ "0.4.0" },
        \\}
    ;
    const parsed = try parse(arena.allocator(), text);
    try std.testing.expectEqualStrings("0.4.1", parsed.version);
    try std.testing.expectEqual(0xa1b2c3d4e5f60718, parsed.fingerprint);
    try std.testing.expectEqualStrings("0.17.0", parsed.zig_version.?);
    try std.testing.expectEqualStrings("../aegis", parsed.overrides[0].source.path);
    try std.testing.expectEqualStrings("warp", parsed.coexist[1]);
    try std.testing.expectEqualStrings("0.4.0", parsed.retracted[0]);
}

test "a path is written with / between its parts on every host" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A quote is still escaped as ZON escapes it.
    try std.testing.expectEqualStrings("a\\\"b/c", try a.print("{f}", .{portable("a\"b\\c")}));
    try std.testing.expectEqualStrings("../core", try a.print("{f}", .{portable("..\\core")}));
    try std.testing.expectEqualStrings("C:/work/core", try a.print("{f}", .{portable("C:\\work\\core")}));
}

test "a package hash names the package and its version" {
    const ghostty = named("ghostty-1.3.2-dev-5UdBC-lZeAVJbemF7Fz8y5ApP0uA6wTc2uzECn3c6Z_Y").?;
    try std.testing.expectEqualStrings("ghostty", ghostty.name);
    try std.testing.expectEqualStrings("dev", ghostty.version.pre.?);
    const aegis = named("aegis-0.2.1-" ++ &@as([44]u8, @splat('A'))).?;
    try std.testing.expectEqualStrings("aegis", aegis.name);
    try std.testing.expectEqual(1, aegis.version.patch);
    try std.testing.expectEqual(null, named("aegis-0.2.1-short"));
    try std.testing.expectEqual(null, named("1220" ++ &@as([64]u8, @splat('0'))));
}
