//! What a package lets in: the `.policy` of its build.zig.zon (docs/design.md, What a package
//! allows). It is the root's alone, as `.overrides` is, so a dependency's is never read here; Zig
//! ignores it. A name in it bay does not know is refused: a misspelt limit would limit nothing.
const std = @import("std");
const aegis = @import("aegis");
const almanac = @import("almanac");
const Io = std.Io;
const intake = @import("intake.zig");
const say = @import("say.zig");
const Tree = @import("zon.zig").Tree;

/// Whole days, as a policy counts them.
pub const Days = aegis.units.Duration(.day, u16);

pub const Policy = struct {
    /// `.release_age`: how old a release's tag is before bay chooses the release itself; null for
    /// any age.
    release_age: ?Days = null,
    /// `.advisories`: those `bay audit` lets pass, each with why and until when.
    advisories: []const Accepted = &.{},

    /// The policy of the package in `directory`; one that sets nothing where it has no manifest, or
    /// none in it. What bay cannot use is said and refused.
    pub fn read(io: Io, a: std.mem.Allocator, directory: []const u8) !Policy {
        const path = try std.Io.Dir.path.join(a, &.{ directory, "build.zig.zon" });
        const text = if (intake.readFile(io, Io.Dir.cwd(), path, a, .fromRaw(1 << 20))) |taken| taken.readForParse() else |err| switch (err) {
            error.FileNotFound => return .{},
            else => |e| return e,
        };
        var problem: []const u8 = "";
        return parse(a, text, &problem) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.InvalidManifest => try say.fail(io, "{s} is not a manifest bay can read", .{path}),
            error.InvalidPolicy => try say.fail(io, "{s}: .policy: {s}", .{ path, problem }),
        };
    }
};

/// An advisory the package takes as it is: `.{ .id = "GHSA-…", .reason = "…", .until = "2027-03-01" }`.
pub const Accepted = struct {
    /// The advisory's id, as its publisher gives it.
    id: []const u8,
    /// Why it does no harm here.
    reason: []const u8,
    /// The last day it is accepted, in UTC.
    until: almanac.Date,

    /// Whether it is accepted on `day`.
    pub fn holds(accepted: Accepted, day: almanac.Date) bool {
        return day.order(accepted.until) != .gt;
    }
};

pub const ParseError = error{ InvalidManifest, InvalidPolicy, OutOfMemory };

/// The `.policy` of the manifest `text`. On `error.InvalidPolicy`, `problem` is what it refuses.
pub fn parse(arena: std.mem.Allocator, text: []const u8, problem: *[]const u8) ParseError!Policy {
    const tree: Tree = try .init(arena, text);
    const root = try tree.fields(tree.root()) orelse return error.InvalidManifest;
    const node = try Tree.field(root, "policy") orelse return .{};
    var reading: Reading = .{ .tree = &tree, .problem = problem };
    return reading.policy(node);
}

const Reading = struct {
    tree: *const Tree,
    problem: *[]const u8,

    fn refuse(reading: *Reading, comptime format: []const u8, args: anytype) error{ InvalidPolicy, OutOfMemory }!noreturn {
        reading.problem.* = try reading.tree.a.print(format, args);
        return error.InvalidPolicy;
    }

    fn policy(reading: *Reading, node: Tree.Node) ParseError!Policy {
        var read: Policy = .{};
        for (try reading.entries(node, "it")) |entry| {
            const field = std.meta.stringToEnum(std.meta.FieldEnum(Policy), entry.name) orelse try reading.refuse("bay knows no .{s}", .{entry.name});
            switch (field) {
                .release_age => {
                    const days = std.math.cast(u16, reading.tree.unsigned(entry.value) orelse 0) orelse 0;
                    if (days == 0) try reading.refuse(".release_age is a number of days, from 1 to {d}", .{std.math.maxInt(u16)});
                    read.release_age = .fromRaw(days);
                },
                .advisories => read.advisories = try reading.list(Accepted, entry, acceptedOf),
            }
        }
        return read;
    }

    /// The fields of `what`, each given once.
    fn entries(reading: *Reading, node: Tree.Node, what: []const u8) ParseError![]const Tree.Field {
        return try reading.tree.entries(node) orelse try reading.refuse("{s} is no struct, as .{{ .name = value }} is", .{what});
    }

    /// The items of the list `entry` holds, each as `one` reads it.
    fn list(reading: *Reading, comptime T: type, entry: Tree.Field, comptime one: fn (*Reading, Tree.Node) ParseError!T) ParseError![]const T {
        const items = try reading.tree.items(entry.value) orelse try reading.refuse(".{s} is no list, as .{{ a, b }} is", .{entry.name});
        const all = try reading.tree.a.alloc(T, items.len);
        for (items, all) |item, *slot| slot.* = try one(reading, item);
        return all;
    }

    /// The string at `node`, one that says something.
    fn words(reading: *Reading, node: Tree.Node, what: []const u8) ParseError![]const u8 {
        const text = try reading.tree.string(node) orelse try reading.refuse("{s} is no string", .{what});
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) try reading.refuse("{s} is empty", .{what});
        return text;
    }

    fn acceptedOf(reading: *Reading, node: Tree.Node) ParseError!Accepted {
        var id: ?[]const u8 = null;
        var reason: ?[]const u8 = null;
        var until: ?almanac.Date = null;
        for (try reading.entries(node, "one of .advisories")) |entry| {
            const field = std.meta.stringToEnum(std.meta.FieldEnum(Accepted), entry.name) orelse try reading.refuse("one of .advisories has an .{s}, and bay knows .id, .reason and .until", .{entry.name});
            switch (field) {
                .id => id = try reading.words(entry.value, "an advisory's .id"),
                .reason => reason = try reading.words(entry.value, "an advisory's .reason"),
                .until => {
                    const text = try reading.words(entry.value, "an advisory's .until");
                    until = dayOf(text) orelse try reading.refuse("an advisory's .until is a day, as 2027-03-01 is, and not {s}", .{text});
                },
            }
        }
        const named = id orelse try reading.refuse("one of .advisories has no .id", .{});
        return .{
            .id = named,
            .reason = reason orelse try reading.refuse("{s} is accepted with no .reason", .{named}),
            .until = until orelse try reading.refuse("{s} is accepted with no .until, the last day it is", .{named}),
        };
    }
};

/// `YYYY-MM-DD`, and nothing else a date may be written as.
fn dayOf(text: []const u8) ?almanac.Date {
    if (text.len != "2027-03-01".len or text[4] != '-' or text[7] != '-') return null;
    return almanac.Date.parse(text) catch null;
}

/// The day it is, in UTC.
pub fn today(io: Io) !almanac.Date {
    return (try almanac.instant.toDateTime(almanac.now(io), .utc)).date;
}

test "a package's policy accepts an advisory with its reason, to the end of its day" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var problem: []const u8 = "";
    const read = try parse(a,
        \\.{ .name = .app, .policy = .{
        \\    .advisories = .{ .{ .id = "GHSA-1", .reason = "no XML is parsed", .until = "2027-03-01" } },
        \\} }
    , &problem);
    try std.testing.expectEqual(1, read.advisories.len);
    const accepted = read.advisories[0];
    try std.testing.expectEqualStrings("GHSA-1", accepted.id);
    try std.testing.expectEqualStrings("no XML is parsed", accepted.reason);
    try std.testing.expect(accepted.holds(try .init(2027, 2, 28)));
    try std.testing.expect(accepted.holds(try .init(2027, 3, 1)));
    try std.testing.expect(!accepted.holds(try .init(2027, 3, 2)));
    try std.testing.expectEqual(null, read.release_age);
    try std.testing.expectEqual(Days.literal("7d"), (try parse(a, ".{ .policy = .{ .release_age = 7 } }", &problem)).release_age.?);
    // None is none, and so is an empty one.
    for ([_][]const u8{ ".{ .name = .app }", ".{ .name = .app, .policy = .{} }", ".{ .name = .app, .policy = .{ .advisories = .{} } }" }) |text|
        try std.testing.expectEqual(0, (try parse(a, text, &problem)).advisories.len);
}

test "a policy bay cannot use is refused with what is wrong in it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "1", "it is no struct" },
        .{ ".{ .advisorys = .{} }", "bay knows no .advisorys" },
        .{ ".{ .release_age = 0 }", ".release_age is a number of days" },
        .{ ".{ .release_age = 65536 }", ".release_age is a number of days" },
        .{ ".{ .release_age = \"7\" }", ".release_age is a number of days" },
        .{ ".{ .advisories = 1 }", ".advisories is no list" },
        .{ ".{ .advisories = .{ \"GHSA-1\" } }", "one of .advisories is no struct" },
        .{ ".{ .advisories = .{ .{ .reason = \"r\", .until = \"2027-03-01\" } } }", "has no .id" },
        .{ ".{ .advisories = .{ .{ .id = \"GHSA-1\", .until = \"2027-03-01\" } } }", "GHSA-1 is accepted with no .reason" },
        .{ ".{ .advisories = .{ .{ .id = \"GHSA-1\", .reason = \" \", .until = \"2027-03-01\" } } }", ".reason is empty" },
        .{ ".{ .advisories = .{ .{ .id = \"GHSA-1\", .reason = \"r\" } } }", "GHSA-1 is accepted with no .until" },
        .{ ".{ .advisories = .{ .{ .id = \"GHSA-1\", .reason = \"r\", .until = \"2027-02-29\" } } }", "not 2027-02-29" },
        .{ ".{ .advisories = .{ .{ .id = \"GHSA-1\", .reason = \"r\", .until = \"20270301\" } } }", "not 20270301" },
        .{ ".{ .advisories = .{ .{ .id = \"GHSA-1\", .reason = \"r\", .untill = \"2027-03-01\" } } }", "has an .untill" },
    };
    for (cases) |case| {
        var problem: []const u8 = "";
        try std.testing.expectError(error.InvalidPolicy, parse(a, try a.print(".{{ .name = .app, .policy = {s} }}", .{case[0]}), &problem));
        if (std.mem.find(u8, problem, case[1]) == null) {
            std.debug.print("{s} is refused with: {s}\n", .{ case[0], problem });
            return error.TestUnexpectedResult;
        }
    }
    // A field given twice, in it or as itself, is the manifest's fault.
    var problem: []const u8 = "";
    for ([_][]const u8{ ".{ .policy = .{ .advisories = .{}, .advisories = .{} } }", ".{ .policy = .{}, .policy = .{} }", "1" }) |text|
        try std.testing.expectError(error.InvalidManifest, parse(a, text, &problem));
}

test "a policy is read whole or not at all where memory runs out" {
    const Reads = struct {
        fn one(gpa: std.mem.Allocator) !void {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            var problem: []const u8 = "";
            const read = try parse(arena.allocator(), ".{ .policy = .{ .advisories = .{ .{ .id = \"GHSA-1\", .reason = \"r\", .until = \"2027-03-01\" } } } }", &problem);
            try std.testing.expectEqualStrings("GHSA-1", read.advisories[0].id);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Reads.one, .{});
}
