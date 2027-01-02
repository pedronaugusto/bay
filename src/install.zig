//! Global installs, as `cargo install` makes them: a package's programs built
//! the way its author builds them, `zig build install -Doptimize=ReleaseSafe`,
//! from a copy of its sources, into a prefix: `~/.local` by default, so they land
//! in `~/.local/bin`. What each install put where is recorded in bay's data
//! directory, so `bay uninstall` removes exactly that and `--update` follows where
//! an install came from: its branch, or the line of its release.
const std = @import("std");
const aegis = @import("aegis");
const child = @import("child.zig");
const strand = @import("strand");
const intake = @import("intake.zig");
const airlock = @import("airlock");
const ensign = @import("ensign");
const builtin = @import("builtin");
const Io = std.Io;
const manifest = @import("manifest.zig");
const network = @import("network.zig");
const fetch = @import("fetch.zig");
const dirs = @import("dirs.zig");
const lock = @import("lock.zig");
const say = @import("say.zig");
const store = @import("store.zig");
const published = @import("published.zig");
const root = @import("root.zig");
const resolve = @import("resolve.zig");
const toolchain = @import("toolchain.zig");
const tool_graph = @import("tool_graph.zig");
const tree_names = @import("tree.zig");
const takes = @import("takes.zig");

pub const Record = struct {
    name: []const u8,
    /// A URL as Zig records it, `?ref=` kept, or a directory.
    source: []const u8,
    prefix: []const u8,
    /// The installed files, links among them, relative to the prefix.
    files: []const []const u8,
};

const Records = struct { installs: []const Record = &.{} };

pub const Context = struct {
    io: Io,
    a: std.mem.Allocator,
    zig: []const u8,
    environ: *const std.process.Environ.Map,
    /// The package bay runs in, for `bay install` with no source; null outside one.
    package: ?[]const u8,
};

/// `bay install`'s arguments.
pub const Args = struct {
    prefix: ?[]const u8 = null,
    name: ?[]const u8 = null,
    force: bool = false,
    list: bool = false,
    update: bool = false,
    sources: []const []const u8 = &.{},

    pub const spec: ensign.Spec(@This()) = .{
        .about = "Build a package's programs (ReleaseSafe) into <prefix>/bin, ~/.local/bin by default; with no source, the package here",
        .options = .{
            .prefix = .{ .value_name = "DIR", .hint = .directory, .help = "Install under this directory's bin" },
            .name = .{ .help = "The name to record the install under" },
            .force = .{ .help = "Replace programs another install put in place, or move an install of the name from another prefix" },
            .list = .{ .help = "What bay installed, and from where" },
            .update = .{ .help = "Reinstall each one named, or every one, from its recorded branch, or at the newest release on its tag's line" },
            .sources = .{ .positional = true, .value_name = "SOURCE", .hint = .directory, .help = "A URL or directory to install from; with --update, the names to reinstall" },
        },
        .conflicts = &.{&.{ .list, .update }},
    };
};

/// `bay uninstall`'s argument.
pub const Uninstall = struct {
    name: []const u8,
    pub const spec: ensign.Spec(@This()) = .{
        .about = "Remove what an install put in place",
        .options = .{ .name = .{ .positional = true } },
    };
};

/// `bay install [--prefix <dir>] [--name <name>] [--force] [<url or directory>]`,
/// `bay install --list` and `bay install --update [name...]`.
pub fn command(c: Context, args: Args) !u8 {
    const mode: enum { one, list, update } = if (args.list) .list else if (args.update) .update else .one;
    const rest = args.sources;
    const prefix = args.prefix;
    const name = args.name;
    const force = args.force;
    switch (mode) {
        .list => {
            const records = try load(c);
            for (records.items) |record| {
                try say.out(c.io, "{s}  {s}\n", .{ record.name, record.source });
                for (record.files) |file| try say.out(c.io, "    {s}\n", .{try std.Io.Dir.path.join(c.a, &.{ record.prefix, file })});
            }
            if (records.items.len == 0) try say.note(c.io, "nothing installed", .{});
            return 0;
        },
        .update => {
            const records = try load(c);
            // Each name refused before any is built.
            for (rest) |wanted| if (find(records.items, wanted) == null) try notInstalled(c, wanted);
            for (records.items) |record| {
                if (rest.len != 0 and !contains(rest, record.name)) continue;
                if (std.mem.find(u8, record.source, "://") == null) {
                    if (try one(c, record.source, .as_given, record.prefix, record.name, false) != 0) return 1;
                    continue;
                }
                const url = try manifest.following(c.a, record.source) orelse {
                    try say.note(c.io, "{s} was installed from an exact commit; bay install it with a branch or tag to follow one", .{record.name});
                    continue;
                };
                if (try one(c, url, .on_its_line, record.prefix, record.name, false) != 0) return 1;
            }
            return 0;
        },
        .one => {
            if (rest.len > 1) try say.fail(c.io, "install takes one url or directory", .{});
            const source = if (rest.len == 1) rest[0] else c.package orelse try say.fail(c.io, "install needs a url or directory, or a package here", .{});
            return one(c, source, .as_given, prefix orelse try defaultPrefix(c), name, force);
        },
    }
}

/// `bay uninstall <name>`: removes the files the install of `name` put in place.
pub fn uninstall(c: Context, name: []const u8) !u8 {
    var held = try holdRecords(c);
    defer held.release(c.io);
    var records = try load(c);
    for (records.items, 0..) |record, index| {
        if (!std.mem.eql(u8, record.name, name)) continue;
        for (record.files) |file| try removeFile(c, record.prefix, file);
        _ = records.orderedRemove(index);
        try save(c, records.items);
        try say.note(c.io, "{s} uninstalled", .{record.name});
        return 0;
    }
    try notInstalled(c, name);
}

/// Removes `file` from `prefix`; one removed by hand since leaves nothing to remove.
fn removeFile(c: Context, prefix: []const u8, file: []const u8) !void {
    Io.Dir.cwd().deleteFile(c.io, try std.Io.Dir.path.join(c.a, &.{ prefix, file })) catch |err| switch (err) {
        // Nor does one whose directory is a file now.
        error.FileNotFound, error.NotDir => {},
        else => |e| return e,
    };
}

fn notInstalled(c: Context, name: []const u8) say.Failure!noreturn {
    try say.fail(c.io, "{s} is not installed; bay install --list names what is", .{name});
}

/// The install build of the package in `source`, copied to `work`, as bay builds any package:
/// with the Zig it names, its graph resolved, its pins raised to the selection in the copy
/// and a fork wherever content differs. A path out of the package is read from `source`, where
/// it is written for: its graph is resolved there, with what bay writes for it under `work`,
/// and the copy names such a dependency at its own directory.
fn buildCommand(c: Context, source: []const u8, work: []const u8, stage: []const u8, cache: []const u8) ![]const []const u8 {
    const zig = try toolchain.forPackage(c.io, c.a, c.environ, work);
    const manifest_path = try std.Io.Dir.path.join(c.a, &.{ work, "build.zig.zon" });
    var text = try c.a.dupeSentinel(u8, (try intake.readFile(c.io, Io.Dir.cwd(), manifest_path, c.a, .fromRaw(1 << 20))).readForParse(), 0);
    const parsed = try manifest.parse(c.a, text);
    const input: resolve.Input = .{ .io = c.io, .a = c.a, .environ = c.environ, .zig = zig, .package = work, .root = source, .parsed = parsed };
    const resolution = try resolve.resolve(input.installed());
    for (resolution.raises) |raise| text = try manifest.put(c.a, text, raise.kind, raise.to);
    for (parsed.normal) |dependency| {
        const outside = try pathOutside(c, source, dependency) orelse continue;
        var there = dependency;
        // From the copy as the system reaches it: `..` leaves a link's target, not the link.
        there.source = .{ .path = try std.Io.Dir.path.relativeAlloc(c.a, work, null, try Io.Dir.cwd().realPathFileAlloc(c.io, work, c.a), outside) };
        if (std.Io.Dir.path.isAbsolute(there.source.path))
            try say.fail(c.io, "{s} is at {s}, on another drive than {s}, where bay builds an install: Zig takes a path dependency by a relative path alone", .{ dependency.name, outside, work });
        text = try manifest.put(c.a, text, .normal, there);
    }
    try Io.Dir.cwd().writeFile(c.io, .{ .sub_path = manifest_path, .data = text });
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(c.a, &.{ zig, "build", "install", "-Doptimize=ReleaseSafe", "--prefix", stage, "--cache-dir", cache });
    // Where a dependency pins the package itself back, that is the copy too, whose pins are raised.
    const itself = try c.a.print("--fork={s}", .{source});
    for (try resolution.forks(.package)) |fork| try argv.append(c.a, if (std.mem.eql(u8, fork, itself)) try c.a.print("--fork={s}", .{work}) else fork);
    // What the build takes that Zig is not to fetch, there before it runs (takes.zig).
    var lazy: takes.Lazy = .empty;
    try takes.bring(resolution, false, &lazy);
    if (lazy.count() != 0) _ = try takes.configure(c.io, c.a, c.environ, try std.mem.concat(c.a, []const u8, &.{ argv.items, &.{"-l"} }), work, &lazy);
    return argv.toOwnedSlice(c.a);
}

/// Where the path dependency `dependency` of the package in `source` is, absolute, when a copy
/// of the package does not hold it (`tool_graph.nested`); null for one it holds, and for a pin.
fn pathOutside(c: Context, source: []const u8, dependency: manifest.Dependency) !?[]const u8 {
    const path = switch (dependency.source) {
        .remote => return null,
        .path => |path| path,
    };
    const target = try std.Io.Dir.path.resolveAlloc(c.a, &.{ source, path });
    return if (tool_graph.nested(target, source) == null) target else null;
}

/// Which revision of a URL an install takes: the one it names, or, for an update, the newest
/// release on the line of the release it names, as `bay update` moves a pin.
pub const Take = enum { as_given, on_its_line };

/// A package to build a program from: where its files are, the name its manifest or the person
/// gives it, the source as an install records it, and the hash of one that was fetched.
pub const Sourced = struct { directory: []const u8, name: []const u8, recorded: []const u8, hash: ?[]const u8 = null };

/// The package at `source`, a URL (`take` says at which revision) or a directory, fetched where
/// it is a URL; null once what kept it from being fetched is said.
pub fn sourced(c: Context, source: []const u8, take: Take, given_name: ?[]const u8) !?Sourced {
    var found: Sourced = if (std.mem.find(u8, source, "://") == null) here: {
        const directory = try Io.Dir.cwd().realPathFileAlloc(c.io, source, c.a);
        break :here .{ .directory = directory, .name = "", .recorded = directory };
    } else fetched: {
        // As `bay add` keeps them: packages unpacked under the store's place, fetches in a
        // scratch beside them, which each fetch empties.
        const place = try std.Io.Dir.path.join(c.a, &.{ try dirs.data(c.io, c.a, c.environ), "fetch" });
        const packages = try store.Store.init(c.io, c.a, c.environ, c.zig, place, null);
        const scratch = try std.Io.Dir.path.join(c.a, &.{ place, root.directory, "add" });
        var held = try lock.wait(c.io, c.a, c.environ, .install_fetch, place, poll);
        defer held.release(c.io);
        // A repository's URL is taken at its newest release, as `bay add` pins it.
        const url = switch (take) {
            .as_given => try published.fetchable(c.io, c.a, c.zig, packages, scratch, source),
            .on_its_line => try published.releaseOnLine(c.io, c.a, c.zig, packages, scratch, source),
        };
        const dependency = try fetch.fetch(c.io, c.a, c.environ, c.zig, scratch, url, given_name) orelse return null;
        const remote = dependency.source.remote; // safe: what is fetched is pinned by its hash
        break :fetched .{ .directory = try packages.directoryOf(.{ .url = remote.url, .hash = remote.hash }), .name = "", .recorded = remote.url, .hash = remote.hash };
    };
    const text = (intake.readFile(c.io, Io.Dir.cwd(), try std.Io.Dir.path.join(c.a, &.{ found.directory, "build.zig.zon" }), c.a, .fromRaw(1 << 20)) catch
        try say.fail(c.io, "{s} has no build.zig.zon", .{source})).readForParse();
    found.name = given_name orelse (try manifest.parse(c.a, try c.a.dupeSentinel(u8, text, 0))).name;
    // The name names directories bay writes and deletes: it must be a Zig identifier, as a manifest's is.
    if (!identifier(found.name)) try say.fail(c.io, "{s} is not a package name: letters, digits and _, not starting with a digit", .{found.name});
    return found;
}

/// Builds the package in `directory` as its author does, from a copy made at `work`, so that no
/// package cache of Zig's is written to, into `stage`; `cache` is the build's own. Each is made
/// new but the cache. The build's exit code.
pub fn build(c: Context, directory: []const u8, work: []const u8, stage: []const u8, cache: []const u8) !u8 {
    try Io.Dir.cwd().deleteTree(c.io, work);
    try Io.Dir.cwd().deleteTree(c.io, stage);
    try resolve.copyTree(c.io, c.a, directory, work);
    const argv = try buildCommand(c, directory, work, stage, cache);
    var program: child.Program = undefined;
    program.start(c.a, c.io, .{ .argv = argv, .cwd = work, .environ_map = try network.withoutTokens(c.a, c.environ) }) catch |err|
        try say.fail(c.io, "could not run {s}: {t}", .{ argv[0], err });
    defer program.end(c.io);
    return say.exited(c.io, argv[0], try program.wait(c.io));
}

/// Installs one package from `source`, a URL (`take` says at which revision) or a directory,
/// replacing an earlier install of the same name. What it records is absolute, so an
/// `uninstall` or `--update` from anywhere names the same places. Installs run at
/// once, a workspace's members among them: each place they share is held while one
/// uses it, and what is installed is read again once the build is done, so each
/// adds to what the others recorded meanwhile.
fn one(c: Context, source: []const u8, take: Take, given_prefix: []const u8, given_name: ?[]const u8, force: bool) !u8 {
    const data = try dirs.data(c.io, c.a, c.environ);
    const prefix = try std.Io.Dir.path.resolveAlloc(c.a, &.{ try Io.Dir.cwd().realPathFileAlloc(c.io, ".", c.a), given_prefix });
    const found = try sourced(c, source, take, given_name) orelse return 1;
    const name = found.name;
    const recorded = found.recorded;
    // Refused before anything is built, and again below by what is recorded then.
    if (!force) try refuseMove(c, (try load(c)).items, name, prefix);
    const work = try std.Io.Dir.path.join(c.a, &.{ data, "work", name });
    var building = try lock.wait(c.io, c.a, c.environ, .install, work, poll);
    defer building.release(c.io);
    const stage = try std.Io.Dir.path.join(c.a, &.{ data, "stage", name });
    const code = try build(c, found.directory, work, stage, try std.Io.Dir.path.join(c.a, &.{ data, "cache", name }));
    if (code != 0) return code;
    const tree = try listTree(c, stage);
    const files = try tree.paths(c.a);
    if (files.len == 0) try say.fail(c.io, "{s} installs nothing", .{name});
    // The stage and the copy built in go: a link into them would lead nowhere.
    for (tree.links) |link| if (std.Io.Dir.path.isAbsolute(link.target) and std.mem.startsWith(u8, link.target, data))
        try say.fail(c.io, "{s} is a link to {s}, where it was built, which an install does not keep", .{ link.path, link.target });
    var recording = try holdRecords(c);
    defer recording.release(c.io);
    var records = try load(c);
    if (!force) try refuseMove(c, records.items, name, prefix);
    const previous = find(records.items, name);
    for (files) |file| {
        const destination = try std.Io.Dir.path.join(c.a, &.{ prefix, file });
        for (records.items) |record| {
            if (std.mem.eql(u8, record.name, name) or !std.mem.eql(u8, record.prefix, prefix)) continue;
            if (!force and contains(record.files, file)) try say.fail(c.io, "{s} belongs to {s}: bay uninstall {s} first, or --force takes it from that install", .{ destination, record.name, record.name });
        }
        const ours = if (previous) |index| std.mem.eql(u8, records.items[index].prefix, prefix) and contains(records.items[index].files, file) else false;
        // A link is there itself, whatever it leads to.
        if (!ours and !force) if (airlock.stat(c.io, Io.Dir.cwd(), destination, .{})) |_| {
            try say.fail(c.io, "{s} exists and bay did not install it; --force replaces it", .{destination});
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => |e| return e,
        };
    }
    var stage_dir = try Io.Dir.cwd().openDir(c.io, stage, .{});
    defer stage_dir.close(c.io);
    var prefix_dir = try Io.Dir.cwd().createDirPathOpen(c.io, prefix, .{});
    defer prefix_dir.close(c.io);
    // What the earlier install put in place and this one does not: all of it, when the prefix moved.
    const left: []const []const u8 = if (previous) |index| try leftBehind(c.a, records.items[index], prefix, files) else &.{};
    const moved = if (previous) |index| !std.mem.eql(u8, records.items[index].prefix, prefix) else false;
    if (moved) for (left) |file| try removeFile(c, records.items[previous.?].prefix, file); // safe: only an earlier install moves
    // The record names every file bay put in the prefix from before the first is put there until
    // after the last is removed, so an install that stops between is one `uninstall` knows whole.
    const during: Record = .{ .name = name, .source = recorded, .prefix = prefix, .files = if (moved) files else try std.mem.concat(c.a, []const u8, &.{ files, left }) };
    try takeFrom(c.a, &records, name, prefix, files);
    const own = find(records.items, name) orelse at: {
        try records.append(c.a, during);
        break :at records.items.len - 1;
    };
    records.items[own] = during;
    try save(c, records.items);
    if (!moved) for (left) |file| try removeFile(c, prefix, file);
    for (tree.files) |file| {
        try moveAside(c, prefix_dir, file);
        stage_dir.copyFile(file, prefix_dir, file, c.io, .{ .make_path = true }) catch |err|
            try say.fail(c.io, "could not put {s} in {s}: {t}", .{ file, prefix, err });
    }
    for (tree.links) |link| {
        if (std.Io.Dir.path.dirname(link.path)) |parent| try prefix_dir.createDirPath(c.io, parent);
        try moveAside(c, prefix_dir, link.path);
        _ = airlock.symLink(c.io, prefix_dir, link.target, link.path, .{ .target_kind = if (link.to_directory) .directory else .file }) catch |err|
            try say.fail(c.io, "could not put the link {s} in {s}: {t}", .{ link.path, prefix, err });
    }
    records.items[own].files = files;
    try save(c, records.items);
    // The copy and what it built are not read again; one that stays is removed by the next
    // install of the name.
    for ([_][]const u8{ work, stage }) |done| Io.Dir.cwd().deleteTree(c.io, done) catch |err| try say.note(c.io, "{s} is left behind: {t}", .{ done, err });
    try say.note(c.io, "{s} installed from {s}", .{ name, recorded });
    for (files) |file| try say.out(c.io, "{s}\n", .{try std.Io.Dir.path.join(c.a, &.{ prefix, file })});
    return 0;
}

/// The files the install `earlier` put in place that one of the same name, of `files` under
/// `prefix`, does not put over them.
fn leftBehind(a: std.mem.Allocator, earlier: Record, prefix: []const u8, files: []const []const u8) ![]const []const u8 {
    if (!std.mem.eql(u8, earlier.prefix, prefix)) return earlier.files;
    var left: std.ArrayList([]const u8) = .empty;
    for (earlier.files) |file| if (!contains(files, file)) try left.append(a, file);
    return left.items;
}

/// Takes `files` under `prefix` out of every record but `name`'s, which has them now; an install
/// left with no file is one no more.
fn takeFrom(a: std.mem.Allocator, records: *std.ArrayList(Record), name: []const u8, prefix: []const u8, files: []const []const u8) !void {
    var index: usize = 0;
    while (index < records.items.len) {
        const record = &records.items[index];
        if (!std.mem.eql(u8, record.name, name) and std.mem.eql(u8, record.prefix, prefix)) {
            record.files = try leftBehind(a, record.*, prefix, files);
            if (record.files.len == 0) {
                _ = records.orderedRemove(index);
                continue;
            }
        }
        index += 1;
    }
}

test "a file one install takes from another is in the one's record alone, and an install left with none is gone" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var records: std.ArrayList(Record) = .empty;
    try records.appendSlice(a, &.{
        .{ .name = "one", .source = "s", .prefix = "p", .files = &.{ "bin/one", "bin/both" } },
        .{ .name = "two", .source = "s", .prefix = "p", .files = &.{"bin/both"} },
        .{ .name = "elsewhere", .source = "s", .prefix = "q", .files = &.{"bin/both"} },
        .{ .name = "three", .source = "s", .prefix = "p", .files = &.{"bin/both"} },
    });
    try takeFrom(a, &records, "three", "p", &.{"bin/both"});
    try std.testing.expectEqual(3, records.items.len);
    try std.testing.expectEqual(1, records.items[0].files.len);
    try std.testing.expectEqualStrings("bin/one", records.items[0].files[0]);
    try std.testing.expectEqualStrings("elsewhere", records.items[1].name);
    try std.testing.expectEqualStrings("three", records.items[2].name);
    for (records.items[1..]) |record| try std.testing.expectEqual(1, record.files.len);
    // Under another prefix, everything of the earlier install is left behind.
    try std.testing.expectEqual(1, (try leftBehind(a, records.items[1], "p", &.{"bin/both"})).len);
}

/// How often an install looks again whether the one it waits for is done.
pub const poll: Io.Duration = aegis.units.Duration(.millisecond, u32).fromRaw(100).toIoDuration();

/// The list of what is installed, held from its reading to its writing, and while the files it
/// names change: whoever holds it is the only one to change either.
fn holdRecords(c: Context) !lock.Held {
    return lock.wait(c.io, c.a, c.environ, .install_records, try recordsPath(c), poll);
}

fn recordsPath(c: Context) ![]const u8 {
    return std.Io.Dir.path.join(c.a, &.{ try dirs.data(c.io, c.a, c.environ), "installed.zon" });
}

/// Refuses an install of `name` under `prefix` where it is recorded under another. One record per
/// name: the name recorded under another prefix is an install there, whose files this one would
/// delete, as it moves the record (bay's own, ~/.local/bin/bay, went when a scratch install under
/// another prefix took its name). `--force` moves it.
fn refuseMove(c: Context, records: []const Record, name: []const u8, prefix: []const u8) !void {
    const index = find(records, name) orelse return;
    if (std.mem.eql(u8, records[index].prefix, prefix)) return;
    try say.fail(c.io, "{s} is installed under {s}, from {s}; installing it under {s} would remove that install: --name records this one beside it under another name, --force moves it here", .{ name, records[index].prefix, records[index].source, prefix });
}

fn find(records: []const Record, name: []const u8) ?usize {
    for (records, 0..) |record, index| if (std.mem.eql(u8, record.name, name)) return index;
    return null;
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |candidate| if (std.mem.eql(u8, candidate, item)) return true;
    return false;
}

/// What a build installs: its files, and its links (a versioned library's names) with what each
/// leads to, relative to the prefix.
const Tree = struct {
    files: []const []const u8 = &.{},
    links: []const Link = &.{},

    const Link = struct { path: []const u8, target: []const u8, to_directory: bool };

    /// Every path it puts in the prefix.
    fn paths(tree: Tree, a: std.mem.Allocator) ![]const []const u8 {
        const every = try a.alloc([]const u8, tree.files.len + tree.links.len);
        @memcpy(every[0..tree.files.len], tree.files);
        for (tree.links, every[tree.files.len..]) |link, *path| path.* = link.path;
        return every;
    }
};

/// What is under `path`.
fn listTree(c: Context, path: []const u8) !Tree {
    var dir = Io.Dir.cwd().openDir(c.io, path, .{ .iterate = true }) catch return .{};
    defer dir.close(c.io);
    var walker = try dir.walk(c.a);
    defer walker.deinit();
    var files: std.ArrayList([]const u8) = .empty;
    var links: std.ArrayList(Tree.Link) = .empty;
    while (try walker.next(c.io)) |entry| switch (entry.kind) {
        .file => try files.append(c.a, try c.a.dupe(u8, entry.path)),
        .sym_link => {
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const length = try intake.readLink(dir, c.io, entry.path, &buffer);
            // Windows makes a link to a directory apart from one to a file: what it reaches says which.
            const to_directory = try @import("tree.zig").leadsToDirectory(c.io, dir, entry.path);
            try links.append(c.a, .{ .path = try c.a.dupe(u8, entry.path), .target = try c.a.dupe(u8, buffer[0..length]), .to_directory = to_directory });
        },
        else => {},
    };
    return .{ .files = files.items, .links = links.items };
}

/// `~/.local`, whose `bin` is on PATH on most systems; `%LOCALAPPDATA%\bay` on Windows.
fn defaultPrefix(c: Context) ![]const u8 {
    if (builtin.target.os.tag == .windows) return std.Io.Dir.path.join(c.a, &.{ c.environ.get("LOCALAPPDATA") orelse try say.fail(c.io, "LOCALAPPDATA is not set; give --prefix", .{}), "bay" });
    return std.Io.Dir.path.join(c.a, &.{ c.environ.get("HOME") orelse try say.fail(c.io, "HOME is not set; give --prefix", .{}), ".local" });
}

fn load(c: Context) !std.ArrayList(Record) {
    const path = try recordsPath(c);
    const text = if (intake.readFile(c.io, Io.Dir.cwd(), path, c.a, .fromRaw(1 << 24))) |taken| taken.readForParse() else |err| switch (err) {
        error.FileNotFound => return .empty,
        else => return err,
    };
    const records = strand.zon.parseLeaky(Records, c.a, text, .{ .ignore_unknown_fields = true }) catch
        try say.fail(c.io, "{s} is not a record bay can read", .{path});
    var list: std.ArrayList(Record) = .empty;
    try list.appendSlice(c.a, records.installs);
    return list;
}

fn save(c: Context, records: []const Record) !void {
    const data = try dirs.data(c.io, c.a, c.environ);
    try Io.Dir.cwd().createDirPath(c.io, data);
    var out: Io.Writer.Allocating = .init(c.a);
    try strand.zon.write(&out.writer, Records{ .installs = records }, .{});
    try out.writer.writeByte('\n');
    _ = try airlock.writeFile(c.io, Io.Dir.cwd(), try recordsPath(c), out.written(), .{});
}

/// Whether `name` is a Zig identifier: what a manifest's `.name` must be.
fn identifier(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

test "an install's name is an identifier, never a path" {
    try std.testing.expect(identifier("bay"));
    try std.testing.expect(identifier("zig_tool2"));
    for ([_][]const u8{ "", "2fast", "../..", "a/b", "a-b", "a.b" }) |name| try std.testing.expect(!identifier(name));
}

/// On Windows a running program cannot be written over, only renamed: the one
/// being replaced, bay itself among them, moves aside to `<file>.old` first.
fn moveAside(c: Context, dir: Io.Dir, file: []const u8) !void {
    if (builtin.target.os.tag != .windows) return;
    dir.access(c.io, file, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |e| return e,
    };
    const aside = try c.a.print("{s}.old", .{file});
    if (!tree_names.nameable(aside)) try say.fail(c.io, "{s} is too long a name to replace: what is there moves aside to {s} first", .{ file, aside });
    dir.deleteFile(c.io, aside) catch |err| switch (err) {
        error.FileNotFound => {},
        error.AccessDenied, error.FileBusy => try say.fail(c.io, "{s} still runs from an earlier install: end it and install again", .{aside}),
        else => |e| try say.fail(c.io, "could not remove {s}, which an earlier install moved aside: {t}", .{ aside, e }),
    };
    // airlock's rename asks only to delete the name, which a running image allows;
    // std's asks to write it as well, which the image refuses (FileBusy).
    _ = airlock.rename(c.io, dir, file, dir, aside, .{}) catch |err|
        try say.fail(c.io, "could not move {s} aside to {s} to replace it: {t}", .{ file, aside, err });
}
