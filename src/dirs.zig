//! Where bay keeps what it owns on this machine, apart from any package.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const airlock = @import("airlock");
const say = @import("say.zig");

/// Gives what bay has just written at `from` the name `to`. Windows lets no name go while a
/// scanner holds a file under it, and a new one is scanned: the move is tried again for a while.
/// Nothing is synced: what is lost with the machine is fetched or built again.
pub fn settle(io: Io, from: []const u8, to: []const u8) Io.Dir.RenameError!void {
    const options: airlock.RenameOptions = .{};
    return airlock.renameUnsynced(io, .cwd(), from, .cwd(), to, options.busy_deadline);
}

/// `settle` where nothing may be replaced: whatever has the name `to` stays, and this is
/// `error.PathAlreadyExists`.
pub fn settleNew(io: Io, from: []const u8, to: []const u8) airlock.RenamePreserveUnsyncedError!void {
    const options: airlock.RenameOptions = .{};
    return airlock.renamePreserveUnsynced(io, .cwd(), from, .cwd(), to, options.busy_deadline);
}

/// bay's data directory, for its install records, build copies and Zig
/// toolchains: `$XDG_DATA_HOME/bay` (`xdg`), else `~/.local/share/bay`, or
/// `%LOCALAPPDATA%\bay\data` on Windows.
pub fn data(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]const u8 {
    return try known(a, environ) orelse try say.fail(io, "{s} is not set", .{if (builtin.target.os.tag == .windows) "LOCALAPPDATA" else "HOME"});
}

/// `data`; null where the environment names no home to have it in.
pub fn known(a: std.mem.Allocator, environ: *const std.process.Environ.Map) error{OutOfMemory}!?[]const u8 {
    if (builtin.target.os.tag == .windows) return try std.Io.Dir.path.join(a, &.{ environ.get("LOCALAPPDATA") orelse return null, "bay", "data" });
    if (xdg(environ, "XDG_DATA_HOME")) |home| return try std.Io.Dir.path.join(a, &.{ home, "bay" });
    return try std.Io.Dir.path.join(a, &.{ environ.get("HOME") orelse return null, ".local", "share", "bay" });
}

/// bay's configuration directory, for what the person sets once for every
/// package (the machines a release is gated on, the runners a batch is paced
/// by): `$XDG_CONFIG_HOME/bay` (`xdg`), else `~/.config/bay`, or `%APPDATA%\bay` on Windows.
pub fn config(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]const u8 {
    if (builtin.target.os.tag == .windows) return std.Io.Dir.path.join(a, &.{ environ.get("APPDATA") orelse try say.fail(io, "APPDATA is not set", .{}), "bay" });
    if (xdg(environ, "XDG_CONFIG_HOME")) |home| return std.Io.Dir.path.join(a, &.{ home, "bay" });
    return std.Io.Dir.path.join(a, &.{ environ.get("HOME") orelse try say.fail(io, "HOME is not set", .{}), ".config", "bay" });
}

/// The directory the variable `name` gives, where it is an absolute path. The XDG Base Directory
/// Specification takes an empty one as unset and a relative one as invalid: either would put
/// bay's data in whichever directory bay runs in.
fn xdg(environ: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    const given = environ.get(name) orelse return null;
    return if (std.Io.Dir.path.isAbsolute(given)) given else null;
}

test "a directory of the person's is where the XDG variable says when it is absolute, else under the home" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest; // no XDG variable is read there
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    try environ.put("HOME", "/h");
    for ([_]?[]const u8{ null, "", "here" }) |given| {
        if (given) |value| for ([_][]const u8{ "XDG_DATA_HOME", "XDG_CONFIG_HOME" }) |name| try environ.put(name, value);
        try std.testing.expectEqualStrings("/h/.local/share/bay", try data(std.testing.io, a, &environ));
        try std.testing.expectEqualStrings("/h/.config/bay", try config(std.testing.io, a, &environ));
    }
    try environ.put("XDG_DATA_HOME", "/data");
    try std.testing.expectEqualStrings("/data/bay", try data(std.testing.io, a, &environ));
}
