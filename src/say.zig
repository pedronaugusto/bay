//! Everything bay tells the person running it: a command's result on stdout,
//! where a script reads it; what it did, and why it stopped, on stderr after
//! `bay: `. A write that fails is returned, never dropped. A URL on stderr has lost the
//! user and the password before its host.
const std = @import("std");
const Term = @import("conduit").Child.Term;
const Io = std.Io;

/// A failure reported in a sentence: the run ends with code 1 and no trace.
/// `WriteFailed` when stderr took no sentence.
pub const Failure = error{ Reported, WriteFailed };

/// Reports a failure in a sentence. `try say.fail(...)` ends the command.
pub fn fail(io: Io, comptime format: []const u8, args: anytype) Failure!noreturn {
    try note(io, format, args);
    return error.Reported;
}

/// Tells what a command did, on stderr.
pub fn note(io: Io, comptime format: []const u8, args: anytype) Io.Writer.Error!void {
    try tell(io, "bay: " ++ format ++ "\n", args);
}

/// Writes a command's result to stdout.
pub fn out(io: Io, comptime format: []const u8, args: anytype) Io.Writer.Error!void {
    try write(io, Io.File.stdout(), format, args);
}

/// The exit code of a program bay ran and waited for. A program that ended any other way
/// (a signal, a stop) has no code of its own and may have said nothing, so how it ended is
/// reported, naming the signal, and the run ends with 1: a run never fails without a sentence.
pub fn exited(io: Io, program: []const u8, term: Term) Failure!u8 {
    return switch (term) {
        // Windows has codes of 32 bits, whose large ones are the system's for how a program broke.
        .exited => |code| std.math.cast(u8, code) orelse try fail(io, "{s} exited with code {d} (0x{x})", .{ program, code, code }),
        .signal => |signal| try fail(io, "{s} was ended by signal {f} before it exited: a kill from outside it (the system short of memory, a supervisor, a crash), not a failure it reported", .{ program, Signal{ .signal = signal } }),
        .stopped => |signal| try fail(io, "{s} was stopped by signal {f} before it exited", .{ program, Signal{ .signal = signal } }),
        .unknown => |status| try fail(io, "{s} ended with wait status {d}, which is neither an exit nor a signal", .{ program, status }),
    };
}

/// A signal by number and, where the target names it, by name: `9 (KILL)`.
const Signal = struct {
    signal: std.posix.SIG,
    pub fn format(s: Signal, w: *Io.Writer) Io.Writer.Error!void {
        if (std.posix.SIG == void) return w.writeAll("(none on this target)");
        try w.print("{d}", .{@backingInt(s.signal)});
        if (std.enums.tagName(std.posix.SIG, s.signal)) |name| try w.print(" ({s})", .{name});
    }
};

/// Passes on what a program bay ran wrote to stderr, as it wrote it.
pub fn relay(io: Io, text: []const u8) Io.Writer.Error!void {
    try tell(io, "{s}", .{text});
}

fn write(io: Io, file: Io.File, comptime format: []const u8, args: anytype) Io.Writer.Error!void {
    var buffer: [1024]u8 = undefined;
    var writer = file.writerStreaming(io, &buffer);
    try writer.interface.print(format, args);
    try writer.interface.flush();
}

// What a person reads, and a job's log keeps: a URL in it has lost its user and password.
fn tell(io: Io, comptime format: []const u8, args: anytype) Io.Writer.Error!void {
    var buffer: [1024]u8 = undefined;
    var writer = Io.File.stderr().writerStreaming(io, &buffer);
    try withoutUsers(&writer.interface, format, args);
    try writer.interface.flush();
}

fn withoutUsers(to: *Io.Writer, comptime format: []const u8, args: anytype) Io.Writer.Error!void {
    var buffer: [256]u8 = undefined;
    var shown: Shown = .{ .to = to, .writer = .{ .buffer = &buffer, .vtable = &.{ .drain = Shown.drain } } };
    try shown.writer.print(format, args);
    try shown.writer.flush();
    try shown.end();
}

/// A writer that passes text on without what stands before the `@` of a URL's host.
const Shown = struct {
    to: *Io.Writer,
    writer: Io.Writer,
    /// How much of `://` the text ends with.
    scheme: u2 = 0,
    /// A URL's authority as far as it is read: it goes on once its end is seen, less its user.
    authority: [longest]u8 = undefined,
    len: usize = 0,
    place: enum { text, authority, too_long } = .text,

    // A host's name is 253 bytes at the most and its port 6: an authority past this is not passed on.
    const longest = 512;
    const separator = "://";

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const shown: *Shown = @alignCast(@fieldParentPtr("writer", w));
        try shown.pass(w.buffered());
        w.end = 0;
        var taken: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try shown.pass(bytes);
            taken += bytes.len;
        }
        for (0..splat) |_| try shown.pass(data[data.len - 1]);
        return taken + data[data.len - 1].len * splat;
    }

    fn pass(shown: *Shown, bytes: []const u8) Io.Writer.Error!void {
        for (bytes) |byte| {
            if (shown.place != .text) switch (byte) {
                // the user ends at the last one, as `network.shown` reads it
                '@' => {
                    shown.len = 0;
                    shown.place = .authority;
                    continue;
                },
                '/', '?', '#', ' ', '\t', '\r', '\n', '"', '\'', '`', ',', ';', '(', ')', '<', '>' => try shown.end(),
                else => {
                    if (shown.len == longest) shown.place = .too_long else {
                        shown.authority[shown.len] = byte;
                        shown.len += 1;
                    }
                    continue;
                },
            };
            try shown.to.writeByte(byte);
            shown.scheme = if (byte == separator[shown.scheme]) shown.scheme + 1 else if (byte == separator[0]) 1 else 0;
            if (shown.scheme == separator.len) {
                shown.scheme = 0;
                shown.place = .authority;
            }
        }
    }

    // The authority has ended, or the text has.
    fn end(shown: *Shown) Io.Writer.Error!void {
        switch (shown.place) {
            .text => {},
            .authority => try shown.to.writeAll(shown.authority[0..shown.len]),
            .too_long => try shown.to.writeAll("..."),
        }
        shown.len = 0;
        shown.place = .text;
    }
};

test "what bay says of a URL leaves out the user and the password before its host" {
    const long = &@as([700]u8, @splat('u'));
    for ([_][2][]const u8{
        .{ "https://me:pa@ss@example.org:8443/r is not here", "https://example.org:8443/r is not here" },
        .{ "git+https://token@example.org/r.git#main, pinned", "git+https://example.org/r.git#main, pinned" },
        .{ "from https://me:word@example.org", "from https://example.org" },
        .{ "https://a:b@one.org and https://c:d@two.org/x", "https://one.org and https://two.org/x" },
        .{ "https://" ++ long ++ ":word@example.org/r", "https://example.org/r" },
        .{ "https://" ++ long ++ "/r", "https://.../r" },
        // no user is before the host, or no host is there
        .{ "https://example.org/@scope/name@1.0", "https://example.org/@scope/name@1.0" },
        .{ "git@example.org:o/r ://x :// a:b@c", "git@example.org:o/r ://x :// a:b@c" },
        .{ "file:///srv/r", "file:///srv/r" },
    }) |case| {
        var out_buffer: [128]u8 = undefined;
        var to: Io.Writer = .fixed(&out_buffer);
        try withoutUsers(&to, "{s}", .{case[0]});
        try std.testing.expectEqualStrings(case[1], to.buffered());
        // in pieces, as a sentence of several parts is written
        to = .fixed(&out_buffer);
        const half = case[0].len / 2;
        try withoutUsers(&to, "{s}{s}", .{ case[0][0..half], case[0][half..] });
        try std.testing.expectEqualStrings(case[1], to.buffered());
    }
}

/// Passes on a line another machine's bay wrote, after the machine's name.
pub fn named(io: Io, name: []const u8, text: []const u8) Io.Writer.Error!void {
    try tell(io, "{s}: {s}\n", .{ name, text });
}
