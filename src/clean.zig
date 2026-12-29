//! `bay clean`: removes what bay can make or fetch again, and says how much it was. Here, a
//! package's `.zig-cache/bay`; with `--global`, the caches of bay's data directory; with `--zig`,
//! the Zigs bay installed that nothing here builds with. What only the person's word or a gate
//! made is no cache and is never touched: the list of installs, a release waiting for its push,
//! a manifest, `zig-pkg`; nor is Zig's own cache, which is Zig's.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const dirs = @import("dirs.zig");
const root = @import("root.zig");
const say = @import("say.zig");
const toolchain = @import("toolchain.zig");
const workspace = @import("workspace.zig");

/// The caches of bay's data directory, each by its folder there: the commits and tags read of
/// packages, archives and roots of prebuilts, the signature check's build, what installs fetch and
/// build in, and the programs `bay exec` built.
const caches = [_][]const u8{ "history", "tags", "prebuilt", "tools", "fetch", "work", "stage", "cache", "programs" };

pub const Options = struct {
    global: bool = false,
    zig: bool = false,
    /// Say what would go, and remove nothing.
    dry_run: bool = false,
};

/// Removes what `options` asks for: `package`'s own where they ask for nothing of the machine's.
/// Each thing removed is said with its size.
pub fn command(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map, package: ?[]const u8, options: Options) !u8 {
    var cleaning: Cleaning = .{ .io = io, .a = a, .dry_run = options.dry_run };
    const data = if (options.global or options.zig) try dirs.data(io, a, environ) else "";
    if (!options.global and !options.zig) {
        const here = package orelse try say.fail(io, "no build.zig.zon here or in any directory above; --global and --zig clean what bay keeps for every package", .{});
        try cleaning.clear(try std.Io.Dir.path.join(a, &.{ here, root.directory }));
    }
    if (options.global) for (caches) |name| try cleaning.clear(try std.Io.Dir.path.join(a, &.{ data, name }));
    if (options.zig) {
        const kept = try inUse(io, a, package);
        const toolchains = try std.Io.Dir.path.join(a, &.{ data, "zig" });
        for (try entriesOf(io, a, toolchains)) |name| {
            if (named(kept, name) or isLock(name)) continue;
            try cleaning.remove(try std.Io.Dir.path.join(a, &.{ toolchains, name }));
        }
    }
    try say.note(io, "{Bi:.1} {s}", .{ cleaning.freed, if (options.dry_run) "would be removed" else "removed" });
    return 0;
}

const Cleaning = struct {
    io: Io,
    a: std.mem.Allocator,
    dry_run: bool,
    freed: u64 = 0,

    /// Empties the directory at `path`, but for the locks in it, which another bay may hold.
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
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return &.{},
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
        const entry = walker.next(io) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            else => return size,
        } orelse return size;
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
