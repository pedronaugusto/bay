//! `bay clean`: removes what bay can make or fetch again, and says how much it was. Here, a
//! package's `.zig-cache/bay`; with `--global`, the caches of bay's data directory; with `--zig`,
//! the Zigs bay installed that nothing here builds with. What only the person's word or a gate
//! made is no cache and is never touched: the list of installs, a release waiting for its push,
//! a manifest, `zig-pkg`; nor is Zig's own cache, which is Zig's. A bay at work holds a lock on what
//! it uses (`Using`), and a clean goes through no link.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const copies = @import("copies.zig");
const dirs = @import("dirs.zig");
const lock = @import("lock.zig");
const root = @import("root.zig");
const say = @import("say.zig");
const toolchain = @import("toolchain.zig");
const workspace = @import("workspace.zig");

/// The caches of bay's data directory, each by its folder there: the commits and tags read of
/// packages, the unpacked copies each tree's `zig-pkg` is filled from, archives and roots of
/// prebuilts, the signature check's build, what installs fetch and build in, and the programs
/// `bay exec` built.
const caches = [_][]const u8{ "history", "tags", copies.directory_name, "prebuilt", "tools", "fetch", "work", "stage", "cache", "programs" };

pub const Options = struct {
    global: bool = false,
    zig: bool = false,
    /// Say what would go, and remove nothing.
    dry_run: bool = false,
};

/// The lock a bay at work holds with every other, in the package it is run in and in bay's data
/// directory, and a clean takes for itself.
const at_work = "use.lock";

/// The locks one run holds so that no clean removes what it uses, from before it reads any of it
/// until it ends.
pub const Using = struct {
    held: [2]?lock.Held = .{ null, null },

    /// Takes them, waiting for a clean that is under way. The package's is in its `.zig-cache/bay`,
    /// made for it where `how` is `.made`; `.found` leaves a tree without one as it is.
    pub fn begin(using: *Using, io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, package: ?[]const u8, how: enum { made, found }) !void {
        if (try dirs.known(a, environ)) |data| using.held[0] = try share(io, a, try std.Io.Dir.path.join(a, &.{ data, "locks" }), true);
        if (package) |here| using.held[1] = try share(io, a, try std.Io.Dir.path.join(a, &.{ here, root.directory }), how == .made);
    }

    pub fn end(using: *Using, io: Io) void {
        for (&using.held) |*held| {
            if (held.*) |*one| one.release(io);
            held.* = null;
        }
    }
};

/// The lock of `directory`, shared. Null where it has none and can be given none: bay keeps nothing
/// in a directory it cannot write to, or in one that is not there.
fn share(io: Io, a: std.mem.Allocator, directory: []const u8, make: bool) !?lock.Held {
    const path = try std.Io.Dir.path.join(a, &.{ directory, at_work });
    return shared(io, directory, path, make, .now) catch |err| switch (err) {
        error.Canceled => |e| return e,
        error.WouldBlock => {
            try say.note(io, "waiting: bay clean is at work in {s}", .{directory});
            return shared(io, directory, path, make, .wait) catch |again| switch (again) {
                error.Canceled => |e| return e,
                else => return null,
            };
        },
        else => return null,
    };
}

fn shared(io: Io, directory: []const u8, path: []const u8, make: bool, when: enum { now, wait }) (Io.File.OpenError || Io.Dir.CreateDirPathError)!lock.Held {
    if (make) try Io.Dir.cwd().createDirPath(io, directory);
    return .{ .file = .init(try Io.Dir.cwd().createFile(io, path, .{ .lock = .shared, .lock_nonblocking = when == .now, .truncate = false })) };
}

/// The lock of `directory` for a clean alone, or a refusal while a bay is at work there: what it
/// uses would go from under it. Null where there is no such directory.
fn alone(io: Io, a: std.mem.Allocator, directory: []const u8, what: []const u8) !?lock.Held {
    const file = Io.Dir.cwd().createFile(io, try std.Io.Dir.path.join(a, &.{ directory, at_work }), .{ .lock = .exclusive, .lock_nonblocking = true, .truncate = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.WouldBlock => try say.fail(io, "a bay is at work with {s}: clean it once that has ended", .{what}),
        else => |e| return e,
    };
    return .{ .file = .init(file) };
}

/// Removes what `options` asks for: `package`'s own where they ask for nothing of the machine's.
/// Each thing removed is said with its size. Refused while a bay is at work with it, and where a
/// folder of it is a link: what that leads to may be anyone's.
pub fn command(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, package: ?[]const u8, options: Options) !u8 {
    var cleaning: Cleaning = .{ .io = io, .a = a, .dry_run = options.dry_run };
    if (options.global or options.zig) {
        const data = try dirs.data(io, a, environ);
        var held: ?lock.Held = if (options.dry_run) null else try alone(io, a, try std.Io.Dir.path.join(a, &.{ data, "locks" }), "what bay keeps for every package");
        defer if (held) |*one| one.release(io);
        // Each looked at before any is emptied.
        var here: std.ArrayList([]const u8) = .empty;
        if (options.global) for (caches) |name| {
            const path = try std.Io.Dir.path.join(a, &.{ data, name });
            if (try isFolder(io, path)) try here.append(a, path);
        };
        const toolchains = try std.Io.Dir.path.join(a, &.{ data, "zig" });
        const old: []const []const u8 = if (options.zig and try isFolder(io, toolchains)) try unused(io, a, environ, package, toolchains) else &.{};
        for (here.items) |path| try cleaning.clear(path);
        for (old) |path| try cleaning.remove(path);
    } else {
        const here = package orelse try say.fail(io, "no build.zig.zon here or in any directory above; --global and --zig clean what bay keeps for every package", .{});
        const own = try std.Io.Dir.path.join(a, &.{ here, root.directory });
        if (try isFolder(io, std.Io.Dir.path.dirname(own).?) and try isFolder(io, own)) { // safe: joined of two
            var held: ?lock.Held = if (options.dry_run) null else try alone(io, a, own, here);
            defer if (held) |*one| one.release(io);
            try cleaning.clear(own);
        }
    }
    try say.note(io, "{Bi:.1} {s}", .{ cleaning.freed, if (options.dry_run) "would be removed" else "removed" });
    return 0;
}

/// Whether a folder is at `path`, itself and no link to one, which is refused.
fn isFolder(io: Io, path: []const u8) !bool {
    const stat = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    if (stat.kind != .directory) try say.fail(io, "{s} is a link, or no folder: what is there is not bay's to remove", .{path});
    return true;
}

/// The Zigs in `toolchains` that nothing here builds with, and what is left of an install that
/// stopped. What has no version for its name is not bay's.
fn unused(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, package: ?[]const u8, toolchains: []const u8) ![]const []const u8 {
    const kept = try inUse(io, a, package);
    const zig = environ.get("ZIG") orelse "";
    var old: std.ArrayList([]const u8) = .empty;
    for (try entriesOf(io, a, toolchains)) |name| {
        if (named(kept, name)) continue;
        const installed = if (std.SemanticVersion.parse(std.mem.cutSuffix(u8, name, ".partial") orelse name)) |_| true else |err| switch (err) {
            // Not a Zig of bay's: it stays.
            error.InvalidVersion, error.Overflow => false,
        };
        if (!installed) continue;
        const path = try std.Io.Dir.path.join(a, &.{ toolchains, name });
        // The one named by hand for every build.
        if (std.mem.startsWith(u8, zig, path) and zig.len > path.len and std.Io.Dir.path.isSep(zig[path.len])) continue;
        try old.append(a, path);
    }
    return old.items;
}

const Cleaning = struct {
    io: Io,
    a: std.mem.Allocator,
    dry_run: bool,
    freed: u64 = 0,

    /// Empties the directory at `path`, but for the locks in it, which every bay keeps.
    fn clear(cleaning: *Cleaning, path: []const u8) !void {
        const size = try emptied(cleaning.io, cleaning.a, path, cleaning.dry_run) orelse return;
        try cleaning.count(path, size);
    }

    fn remove(cleaning: *Cleaning, path: []const u8) !void {
        const size = try sizeOf(cleaning.io, cleaning.a, path);
        if (!cleaning.dry_run) try delete(cleaning.io, path);
        try cleaning.count(path, size);
    }

    fn count(cleaning: *Cleaning, path: []const u8, size: u64) !void {
        cleaning.freed +|= size;
        try say.out(cleaning.io, "{Bi:.1}  {s}\n", .{ size, path });
    }
};

/// Removes everything in the directory at `path` but its locks, and returns the bytes its files
/// held; null where there is nothing to remove. With `dry_run` it only counts.
fn emptied(io: Io, a: std.mem.Allocator, path: []const u8, dry_run: bool) !?u64 {
    var size: u64 = 0;
    var any = false;
    for (try entriesOf(io, a, path)) |name| {
        if (isLock(name)) continue;
        any = true;
        const entry = try std.Io.Dir.path.join(a, &.{ path, name });
        size +|= try sizeOf(io, a, entry);
        if (!dry_run) try delete(io, entry);
    }
    return if (any) size else null;
}

fn delete(io: Io, path: []const u8) !void {
    Io.Dir.cwd().deleteTree(io, path) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => try say.fail(io, "could not remove {s}: {t}", .{ path, err }),
    };
}

/// Whether `name` is a lock's, as every one bay takes is named.
fn isLock(name: []const u8) bool {
    return std.mem.endsWith(u8, name, ".lock");
}

fn named(names: []const []const u8, name: []const u8) bool {
    for (names) |one| if (std.mem.eql(u8, one, name)) return true;
    return false;
}

/// The names in the directory at `path`, read before any of them is removed; none where there is
/// no such directory.
fn entriesOf(io: Io, a: std.mem.Allocator, path: []const u8) ![]const []const u8 {
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => |e| return e,
    };
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| try names.append(a, try a.dupe(u8, entry.name));
    return names.items;
}

/// The bytes the files at `path` hold, a link counted as nothing and never followed. What goes
/// meanwhile, or cannot be read, counts as nothing.
fn sizeOf(io: Io, a: std.mem.Allocator, path: []const u8) !u64 {
    const itself = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return 0,
    };
    if (itself.kind == .file) return itself.size;
    if (itself.kind != .directory) return 0;
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return 0,
    };
    defer dir.close(io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    var size: u64 = 0;
    while (true) {
        const next = walker.next(io) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            else => return size,
        };
        const entry = next orelse return size;
        if (entry.kind != .file) continue;
        const file = entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => continue,
        };
        size +|= file.size;
    }
}

/// The versions of Zig `--zig` keeps: the one the package here names, those the members of its
/// workspace name, and the one bay itself was built with, which a package that names none gets.
fn inUse(io: Io, a: std.mem.Allocator, package: ?[]const u8) ![]const []const u8 {
    var versions: std.ArrayList([]const u8) = .empty;
    try versions.append(a, builtin.zig_version_string);
    const here = package orelse try Io.Dir.cwd().realPathFileAlloc(io, ".", a);
    if (package) |directory| if (try toolchain.versionFor(io, a, directory)) |version| try versions.append(a, version);
    for (try workspace.all(io, a, here) orelse &.{}) |member| if (try toolchain.versionFor(io, a, member)) |version| try versions.append(a, version);
    return versions.items;
}

test "a cache is emptied but for its locks, its files' bytes counted, and a dry run removes nothing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cache/one/deep");
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/one/deep/file", .data = "12345" });
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/two", .data = "123" });
    try tmp.dir.writeFile(io, .{ .sub_path = "cache/fetch.lock", .data = "held" });
    const path = try std.Io.Dir.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "cache" });
    try std.testing.expectEqual(8, (try emptied(io, a, path, true)).?);
    try std.testing.expectEqual(3, (try entriesOf(io, a, path)).len);
    try std.testing.expectEqual(8, (try emptied(io, a, path, false)).?);
    const left = try entriesOf(io, a, path);
    try std.testing.expectEqual(1, left.len);
    try std.testing.expectEqualStrings("fetch.lock", left[0]);
    // Nothing left to remove, and no such directory.
    try std.testing.expectEqual(null, try emptied(io, a, path, false));
    try std.testing.expectEqual(null, try emptied(io, a, try std.Io.Dir.path.join(a, &.{ path, "none" }), false));
}

test "a clean is refused while a bay is at work with what it would remove, and has it to itself once none is" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    const app = try std.Io.Dir.path.join(a, &.{ top, "app" });
    var environ: std.process.Environ.Map = .init(a);
    for ([_][]const u8{ "HOME", "XDG_DATA_HOME", "LOCALAPPDATA" }) |name| try environ.put(name, top);
    const data = (try dirs.known(a, &environ)).?;
    const own = try std.Io.Dir.path.join(a, &.{ app, root.directory });
    const locks = try std.Io.Dir.path.join(a, &.{ data, "locks" });
    // A tree with no cache is left as it is by a run that asks for that.
    try tmp.dir.createDirPath(io, "app");
    var one: Using = .{};
    defer one.end(io);
    try one.begin(io, a, &environ, app, .found);
    try std.testing.expect(one.held[1] == null);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "app/.zig-cache", .{}));
    one.end(io);
    // Two at work at once, and each keeps the clean away.
    var other: Using = .{};
    defer other.end(io);
    try one.begin(io, a, &environ, app, .made);
    try other.begin(io, a, &environ, app, .made);
    one.end(io);
    try tmp.dir.writeFile(io, .{ .sub_path = "app/.zig-cache/bay/packages", .data = "" });
    try std.testing.expectError(error.Reported, command(io, a, &environ, app, .{}));
    try std.testing.expectError(error.Reported, command(io, a, &environ, app, .{ .global = true }));
    try tmp.dir.access(io, "app/.zig-cache/bay/packages", .{});
    other.end(io);
    for ([_][]const u8{ own, locks }) |directory| {
        var held = (try alone(io, a, directory, directory)).?;
        held.release(io);
    }
    try std.testing.expect(null == try alone(io, a, try std.Io.Dir.path.join(a, &.{ top, "none" }), "nothing"));
}

test "a clean removes nothing through a link, and of the Zigs only what bay installed and nothing names" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    var environ: std.process.Environ.Map = .init(a);
    for ([_][]const u8{ "HOME", "XDG_DATA_HOME", "LOCALAPPDATA" }) |name| try environ.put(name, top);
    const folder = @import("link").folder;
    // The package's cache is one, or its `bay` is, or a cache of the machine's.
    try tmp.dir.createDirPath(io, "theirs/bay");
    try tmp.dir.writeFile(io, .{ .sub_path = "theirs/bay/file", .data = "" });
    try tmp.dir.createDirPath(io, "one");
    try tmp.dir.createDirPath(io, "two/.zig-cache");
    const theirs = try std.Io.Dir.path.join(a, &.{ top, "theirs" });
    try folder(io, theirs, try std.Io.Dir.path.join(a, &.{ top, "one", ".zig-cache" }));
    try folder(io, theirs, try std.Io.Dir.path.join(a, &.{ top, "two", ".zig-cache", "bay" }));
    for ([_][]const u8{ "one", "two" }) |name| try std.testing.expectError(error.Reported, command(io, a, &environ, try std.Io.Dir.path.join(a, &.{ top, name }), .{}));
    const data = (try dirs.known(a, &environ)).?;
    try Io.Dir.cwd().createDirPath(io, data);
    try folder(io, theirs, try std.Io.Dir.path.join(a, &.{ data, "programs" }));
    try std.testing.expectError(error.Reported, command(io, a, &environ, null, .{ .global = true }));
    try tmp.dir.access(io, "theirs/bay/file", .{});
    const toolchains = try std.Io.Dir.path.join(a, &.{ data, "zig" });
    for ([_][]const u8{ "0.1.0", "0.1.1", "0.1.2.partial", "mine", builtin.zig_version_string }) |name| try Io.Dir.cwd().createDirPath(io, try std.Io.Dir.path.join(a, &.{ toolchains, name }));
    try environ.put("ZIG", try std.Io.Dir.path.join(a, &.{ toolchains, "0.1.1", "zig" }));
    try tmp.dir.writeFile(io, .{ .sub_path = "one/build.zig.zon", .data = ".{ .name = .one, .version = \"0.1.0\", .fingerprint = 0x1, .paths = .{\"\"} }" });
    // No workspace above the tests' own directory is asked.
    try tmp.dir.writeFile(io, .{ .sub_path = "bay.work", .data = ".{ .members = .{ \"one\" } }" });
    const old = try unused(io, a, &environ, try std.Io.Dir.path.join(a, &.{ top, "one" }), toolchains);
    try std.testing.expectEqual(2, old.len);
    for (old) |path| try std.testing.expect(std.mem.endsWith(u8, path, "0.1.0") or std.mem.endsWith(u8, path, "0.1.2.partial"));
}
