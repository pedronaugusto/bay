//! Where bay keeps what it owns on this machine, apart from any package.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const say = @import("say.zig");

/// bay's data directory, for its install records, build copies and Zig
/// toolchains: `$XDG_DATA_HOME/bay`, `~/.local/share/bay`, or
/// `%LOCALAPPDATA%\bay\data` on Windows.
pub fn data(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]const u8 {
    if (builtin.target.os.tag == .windows) return std.Io.Dir.path.join(a, &.{ environ.get("LOCALAPPDATA") orelse try say.fail(io, "LOCALAPPDATA is not set", .{}), "bay", "data" });
    if (environ.get("XDG_DATA_HOME")) |home| return std.Io.Dir.path.join(a, &.{ home, "bay" });
    return std.Io.Dir.path.join(a, &.{ environ.get("HOME") orelse try say.fail(io, "HOME is not set", .{}), ".local", "share", "bay" });
}

/// bay's configuration directory, for what the person sets once for every
/// package (the machines a release is gated on, the runners a batch is paced
/// by): `$XDG_CONFIG_HOME/bay`, `~/.config/bay`, or `%APPDATA%\bay` on Windows.
pub fn config(io: Io, a: std.mem.Allocator, environ: *const std.process.Environ.Map) ![]const u8 {
    if (builtin.target.os.tag == .windows) return std.Io.Dir.path.join(a, &.{ environ.get("APPDATA") orelse try say.fail(io, "APPDATA is not set", .{}), "bay" });
    if (environ.get("XDG_CONFIG_HOME")) |home| return std.Io.Dir.path.join(a, &.{ home, "bay" });
    return std.Io.Dir.path.join(a, &.{ environ.get("HOME") orelse try say.fail(io, "HOME is not set", .{}), ".config", "bay" });
}
