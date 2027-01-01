//! Packages a unit test writes in a directory of its own, and the store that finds them there:
//! a graph resolved with no Zig run and nothing fetched. The package bay runs in is `app`.
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;
const intake = @import("intake.zig");
const manifest = @import("manifest.zig");
const resolve = @import("resolve.zig");
const store = @import("store.zig");
const workspace = @import("workspace.zig");

pub const Packages = struct {
    a: std.mem.Allocator,
    io: Io,
    tmp: aegis.own.OwnedIo(std.testing.TmpDir, cleanTmp),
    environ: std.process.Environ.Map,
    /// The test's directory, absolute.
    top: []const u8,

    /// `a` is an arena's.
    pub fn init(a: std.mem.Allocator) !Packages {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var environ = try std.testing.environ.createMap(a);
        // The tests may run in a train's gate, which is not the train a test means.
        _ = environ.swapRemove(workspace.pinned_variable);
        return .{ .a = a, .io = io, .tmp = .init(tmp), .environ = environ, .top = try tmp.dir.realPathFileAlloc(io, ".", a) };
    }

    pub fn deinit(p: *Packages) void {
        p.environ.deinit();
        p.tmp.deinit(p.io);
    }

    fn cleanTmp(tmp: *std.testing.TmpDir, _: Io) void {
        tmp.cleanup();
    }

    /// The test's directory, open; `deinit` closes it.
    pub fn dir(p: *Packages) Io.Dir {
        return p.tmp.borrow().dir;
    }

    /// `below`, a path under the test's directory, absolute.
    pub fn path(p: *Packages, below: []const u8) ![]const u8 {
        return std.Io.Dir.path.resolveAlloc(p.a, &.{ p.top, below });
    }

    /// Writes the package `name` in `directory`, under the test's: a source file, and a manifest
    /// that holds `fields` beside what every package's does.
    pub fn write(p: *Packages, directory: []const u8, name: []const u8, version: []const u8, fields: []const u8) !void {
        try p.dir().createDirPath(p.io, try p.a.print("{s}/src", .{directory}));
        try p.dir().writeFile(p.io, .{ .sub_path = try p.a.print("{s}/src/root.zig", .{directory}), .data = try p.a.print("pub const version = \"{s}\";\n", .{version}) });
        try p.dir().writeFile(p.io, .{
            .sub_path = try p.a.print("{s}/build.zig.zon", .{directory}),
            .data = try p.a.print(".{{ .name = .{s}, .version = \"{s}\", .fingerprint = 0x{x}, .paths = .{{\"\"}}, {s} }}\n", .{ name, version, fingerprint(name), fields }),
        });
    }

    /// Writes the package `name` where the store finds the pin this returns, an entry of a
    /// manifest's list; `mark` tells two contents of one version apart.
    pub fn pinned(p: *Packages, name: []const u8, version: []const u8, mark: u8, fields: []const u8) ![]const u8 {
        const digest: [44]u8 = @splat(mark);
        const hash = try p.a.print("{s}-{s}-{s}", .{ name, version, &digest });
        try p.write(try p.a.print("app/zig-pkg/{s}", .{hash}), name, version, fields);
        return p.a.print(".{s} = .{{ .url = \"https://example.invalid/{s}.tar.gz\", .hash = \"{s}\" }}, ", .{ name, hash, hash });
    }

    /// The store of the package bay runs in.
    pub fn stored(p: *Packages) !*store.Store {
        const unpacked = try std.Io.Dir.path.join(p.a, &.{ try p.path("app"), store.unpacked_directory });
        const made = try p.a.create(store.Store);
        const filling = try p.a.create(store.Filling);
        filling.* = .{};
        made.* = .{
            .io = p.io,
            .a = p.a,
            .zig = "zig",
            .environ = &p.environ,
            .directories = try p.a.dupe([]const u8, &.{ try p.path("app/zig-pkg"), unpacked }),
            .global = try p.path("global"),
            .unpacked = unpacked,
            .filling = filling,
            .network = try .read(p.io, &p.environ),
        };
        return made;
    }

    /// What resolves the package in `directory`, under the test's, for the one bay runs in.
    pub fn input(p: *Packages, directory: []const u8) !resolve.Input {
        const text = try intake.readFileSentinel(p.io, p.dir(), try p.a.print("{s}/build.zig.zon", .{directory}), p.a, .fromRaw(1 << 16), 0);
        return .{
            .io = p.io,
            .a = p.a,
            .environ = &p.environ,
            .zig = "zig",
            .package = try p.path("app"),
            .root = try p.path(directory),
            .parsed = try manifest.parse(p.a, text.readForParse()),
        };
    }
};

/// A fingerprint Zig takes for `name`, the same at every version.
pub fn fingerprint(name: []const u8) u64 {
    return (@as(u64, std.hash.Crc32.hash(name)) << 32) | 0x11112222;
}
