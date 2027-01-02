//! `bay exec <source> [arguments]`: a program run once, with nothing installed and nothing
//! recorded, as `go run` with a package at a version runs one. It is built as `bay install` builds
//! it and kept in bay's data directory (`programs`) by what it was built from: the package's hash
//! and the Zig that built it. The same release runs again without a build, until
//! `bay clean --global`. A directory may have changed since, so it is built each time.
const std = @import("std");
const aegis = @import("aegis");
const child = @import("child.zig");
const builtin = @import("builtin");
const ensign = @import("ensign");
const Io = std.Io;
const dirs = @import("dirs.zig");
const install = @import("install.zig");
const lock = @import("lock.zig");
const network = @import("network.zig");
const say = @import("say.zig");
const toolchain = @import("toolchain.zig");

/// `bay exec`'s arguments.
pub const Args = struct {
    program: ?[]const u8 = null,
    source: []const u8,
    args: []const []const u8 = &.{},

    pub const spec: ensign.Spec(@This()) = .{
        .about = "Build a package's program (ReleaseSafe) and run it here, installing nothing; what follows the source is the program's own",
        .options = .{
            .program = .{ .value_name = "NAME", .help = "Which of its programs, where it has several and none has the package's name" },
            .source = .{ .positional = true, .value_name = "SOURCE", .hint = .directory, .help = "A URL or directory, as bay install takes one: a repository's is run at its newest release" },
            .args = .{ .positional = true, .raw = true, .help = "Passed to the program as given" },
        },
    };
};

/// Builds the program `args` names unless it is kept, and runs it with the terminal, the directory
/// and the environment bay has. Its exit code.
pub fn command(c: install.Context, args: Args) !u8 {
    const io = c.io;
    const a = c.a;
    const data = try dirs.data(io, a, c.environ);
    const found = try install.sourced(c, args.source, .as_given, null) orelse return 1;
    // What an install would build it with, so either Zig's program is its own.
    const key = try keyOf(a, found.name, found.hash orelse found.directory, try toolchain.forPackage(io, a, c.environ, found.directory));
    const kept = try std.Io.Dir.path.join(a, &.{ data, "programs", key });
    var running: child.Program = undefined;
    {
        // Held until the program runs, so no other bay replaces it in between.
        var building = try lock.wait(io, a, c.environ, .install, kept, install.poll);
        defer building.release(io);
        if (found.hash == null or !try isDirectory(io, kept)) {
            const code = try build(c, data, key, found, kept);
            if (code != 0) return code;
        }
        const program = try std.Io.Dir.path.join(a, &.{ kept, "bin", try programOf(io, a, kept, found.name, args.program) });
        const argv = try std.mem.concat(a, []const u8, &.{ &.{program}, args.args });
        running.start(a, io, .{ .argv = argv, .environ_map = try network.withoutTokens(a, c.environ) }) catch |err|
            try say.fail(io, "could not run {s}: {t}", .{ program, err });
    }
    defer running.end(io);
    return say.exited(io, found.name, try running.wait(io));
}

/// Builds what is at `found` into `kept`, whole or not at all.
fn build(c: install.Context, data: []const u8, key: []const u8, found: install.Sourced, kept: []const u8) !u8 {
    const work = try std.Io.Dir.path.join(c.a, &.{ data, "work", key });
    const stage = try std.Io.Dir.path.join(c.a, &.{ data, "stage", key });
    const code = try install.build(c, found.directory, work, stage, try std.Io.Dir.path.join(c.a, &.{ data, "cache", key }));
    if (code != 0) return code;
    // The program run is all that is kept: neither the copy built in nor its cache, but for a
    // directory's, which is built again.
    try Io.Dir.cwd().deleteTree(c.io, work);
    if (found.hash != null) try Io.Dir.cwd().deleteTree(c.io, try std.Io.Dir.path.join(c.a, &.{ data, "cache", key }));
    if (!try isDirectory(c.io, stage)) try say.fail(c.io, "{s} installs nothing", .{found.name});
    Io.Dir.cwd().deleteTree(c.io, kept) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => try say.fail(c.io, "could not replace {s}, which a run of it may hold: {t}", .{ kept, err }),
    };
    try Io.Dir.cwd().createDirPath(c.io, std.Io.Dir.path.dirname(kept).?); // safe: `kept` is in bay's data directory
    try dirs.settle(c.io, stage, kept);
    return 0;
}

/// What a build is kept by: the package's name, to be known by, and a digest of what was built,
/// `from` a hash or a directory, with `zig`.
fn keyOf(a: std.mem.Allocator, name: []const u8, from: []const u8, zig: []const u8) ![]const u8 {
    var state: std.crypto.hash.sha2.Sha256 = .init(.{});
    // No path and no hash holds a zero byte, so what is before one is told from what is after.
    for ([_][]const u8{ from, zig }) |part| {
        state.update(part);
        state.update(&.{0});
    }
    return a.print("{s}-{x}", .{ name, state.finalResult()[0..16] });
}

fn isDirectory(io: Io, path: []const u8) !bool {
    var dir = Io.Dir.cwd().openDir(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => |e| return e,
    };
    dir.close(io);
    return true;
}

const extension = if (builtin.target.os.tag == .windows) ".exe" else "";

/// The file in `kept`'s `bin` to run: the program `asked` for, else the only one, else the one of
/// the package's own name. Any other is refused, naming what there is.
fn programOf(io: Io, a: std.mem.Allocator, kept: []const u8, package: []const u8, asked: ?[]const u8) ![]const u8 {
    var programs: std.ArrayList([]const u8) = .empty;
    if (Io.Dir.cwd().openDir(io, try std.Io.Dir.path.join(a, &.{ kept, "bin" }), .{ .iterate = true })) |opened| {
        var bin: Bin = .init(opened);
        defer bin.deinit(io);
        var entries = bin.borrow().iterate();
        while (try entries.next(io)) |entry| {
            if (entry.kind == .directory) continue;
            // On Windows a library and a program's symbols lie beside it.
            const name = std.mem.cutSuffix(u8, entry.name, extension) orelse continue;
            try programs.append(a, try a.dupe(u8, name));
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => |e| return e,
    }
    std.mem.sortUnstable([]const u8, programs.items, {}, struct {
        fn lessThan(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lessThan);
    const chosen = choose(programs.items, package, asked) orelse {
        if (programs.items.len == 0) try say.fail(io, "{s} installs no program", .{package});
        const names = try std.mem.join(a, ", ", programs.items);
        if (asked) |name| try say.fail(io, "{s} installs no program named {s}; it has {s}", .{ package, name, names });
        try say.fail(io, "{s} installs {s}: name the one to run with --program", .{ package, names });
    };
    return a.print("{s}{s}", .{ chosen, extension });
}

const Bin = aegis.own.OwnedIo(Io.Dir, closeDir);

fn closeDir(dir: *Io.Dir, io: Io) void {
    dir.close(io);
}

fn choose(programs: []const []const u8, package: []const u8, asked: ?[]const u8) ?[]const u8 {
    if (asked == null and programs.len == 1) return programs[0];
    const wanted = asked orelse package;
    for (programs) |name| if (std.mem.eql(u8, name, wanted)) return name;
    return null;
}

test "the program run is the one asked for, else the only one, else the package's own" {
    const two = [_][]const u8{ "gate", "gate-check" };
    try std.testing.expectEqualStrings("gate", choose(&two, "gate", null).?);
    try std.testing.expectEqualStrings("gate-check", choose(&two, "gate", "gate-check").?);
    try std.testing.expectEqual(null, choose(&two, "other", null));
    try std.testing.expectEqualStrings("gate", choose(two[0..1], "other", null).?);
    try std.testing.expectEqual(null, choose(two[0..1], "other", "gate-check"));
    try std.testing.expectEqual(null, choose(&.{}, "other", null));
}

test "a build is kept by what it was built from and the Zig that built it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try keyOf(a, "gate", "gate-0.1.0-x", "/zig/0.17.1/zig");
    try std.testing.expectEqualStrings(one, try keyOf(a, "gate", "gate-0.1.0-x", "/zig/0.17.1/zig"));
    try std.testing.expect(std.mem.startsWith(u8, one, "gate-"));
    try std.testing.expectEqual("gate-".len + 32, one.len);
    for ([_][2][]const u8{ .{ "gate-0.1.0-x", "/zig/0.17.2/zig" }, .{ "gate-0.1.1-x", "/zig/0.17.1/zig" }, .{ "gate-0.1.0-x/zig", "/0.17.1/zig" } }) |other|
        try std.testing.expect(!std.mem.eql(u8, one, try keyOf(a, "gate", other[0], other[1])));
}
