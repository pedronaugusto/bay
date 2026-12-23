//! The runners the person's GitHub account has at once, named once in `runners.zon` in bay's
//! configuration directory, beside `machines.zon`:
//!
//!     .{ .jobs = 20, .macos = 5, .keep = .{ .jobs = 6, .macos = 2 } }
//!
//! `jobs` is every runner, `macos` those of them that are Macs, and `keep` what a batch's runs
//! leave free for the account's other ones. They are the account's, which no repository knows, so
//! what a package's plan asks for says nothing of them. With no file bay takes the account for full
//! as its own runs show it (`proof.warm`).
const std = @import("std");
const strand = @import("strand");
const Io = std.Io;
const intake = @import("intake.zig");
const dirs = @import("dirs.zig");
const say = @import("say.zig");

pub const file_name = "runners.zon";

/// Runners held at once: on every system, and those of them that are Macs.
pub const Count = struct { jobs: u32 = 0, macos: u32 = 0 };

/// An account's runners.
pub const Runners = struct {
    jobs: u32,
    macos: u32,
    /// What a batch leaves free, so a landing's runs never wait behind it.
    keep: Count = .{},

    /// What a batch's runs hold at most: the account's runners but those it keeps.
    pub fn batch(held: Runners) Count {
        return .{ .jobs = held.jobs -| held.keep.jobs, .macos = held.macos -| held.keep.macos };
    }
};

/// The runners the person named; null when there is no `runners.zon`.
pub fn load(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map) !?Runners {
    const path = try std.Io.Dir.path.join(a, &.{ try dirs.config(io, a, environ), file_name });
    const text = if (intake.readFile(io, Io.Dir.cwd(), path, a, .fromRaw(1 << 20))) |taken| taken.readForParse() else |err| switch (err) {
        error.FileNotFound => return null,
        else => try say.fail(io, "could not read {s}: {t}", .{ path, err }),
    };
    return switch (try parse(a, text)) {
        .runners => |held| held,
        .invalid => |why| try say.fail(io, "{s}: {s}", .{ path, why }),
    };
}

/// The runners a `runners.zon` names, or why it is refused.
const Parsed = union(enum) { runners: Runners, invalid: []const u8 };

fn parse(a: std.mem.Allocator, source: []const u8) error{OutOfMemory}!Parsed {
    var diagnostics: strand.core.Diagnostics = .{};
    const held = strand.zon.parseLeaky(Runners, a, source, .{ .diagnostics = &diagnostics }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .invalid = try a.print("{d}:{d}: {t}", .{ diagnostics.line orelse 1, diagnostics.column orelse 1, err }) },
    };
    if (held.macos > held.jobs) return .{ .invalid = try a.print("{d} macOS runners are more than the {d} of every system, which count them", .{ held.macos, held.jobs }) };
    if (held.keep.jobs >= held.jobs) return .{ .invalid = try a.print("it keeps {d} of {d} runners, which leaves a batch none", .{ held.keep.jobs, held.jobs }) };
    if (held.keep.macos > held.macos) return .{ .invalid = try a.print("it keeps {d} of {d} macOS runners", .{ held.keep.macos, held.macos }) };
    return .{ .runners = held };
}

test "an account's runners are read with what a batch keeps of them, nothing where the file names none" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const shared = (try parse(a, ".{ .jobs = 20, .macos = 5, .keep = .{ .jobs = 6, .macos = 2 } }")).runners;
    try std.testing.expectEqual(20, shared.jobs);
    try std.testing.expectEqual(5, shared.macos);
    try std.testing.expectEqual(Count{ .jobs = 14, .macos = 3 }, shared.batch());
    const whole = (try parse(a, ".{ .jobs = 40, .macos = 0 }")).runners;
    try std.testing.expectEqual(Count{ .jobs = 40, .macos = 0 }, whole.batch());
}

test "runners that leave a batch none, that count more Macs than runners, or under a name that is none of theirs are refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ ".{ .jobs = 0, .macos = 0 }", "it keeps 0 of 0 runners, which leaves a batch none" },
        .{ ".{ .jobs = 6, .macos = 1, .keep = .{ .jobs = 6 } }", "it keeps 6 of 6 runners, which leaves a batch none" },
        .{ ".{ .jobs = 4, .macos = 5 }", "5 macOS runners are more than the 4 of every system, which count them" },
        .{ ".{ .jobs = 20, .macos = 5, .keep = .{ .macos = 6 } }", "it keeps 6 of 5 macOS runners" },
    }) |case| try std.testing.expectEqualStrings(case[1], (try parse(a, case[0])).invalid);
    for ([_][]const u8{ ".{ .jobs = 20 }", ".{ .jobs = 20, .macos = 5, .reserve = .{ .jobs = 6 } }", ".{ .jobs = -1, .macos = 0 }", "" }) |text|
        try std.testing.expect(try parse(a, text) == .invalid);
}
