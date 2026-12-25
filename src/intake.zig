//! Where bytes from outside enter bay: the files it is handed or finds (manifests, archives,
//! keys, a lock's holder), what the programs it runs print, and its standard input. Each read
//! is made here, so the entry points are these few; a whole file and a program's output come
//! back as `aegis.input.Untrusted`, which the parsers that refine them read by
//! `readForParse`. glint's A009 seam is this file alone (glint.json).
const std = @import("std");
const aegis = @import("aegis");
const Io = std.Io;

/// Bytes from outside, before a parser refines them.
pub const Bytes = aegis.input.Untrusted([]const u8);

/// A file's whole contents, at most `limit` bytes, as aegis reads them: a cancel that lands on
/// the file's length is `Canceled`. The bytes are `gpa`'s.
pub fn readFile(io: Io, dir: Io.Dir, path: []const u8, gpa: std.mem.Allocator, limit: aegis.units.Bytes(u64)) aegis.own.ReadFileError!Bytes {
    return .init(try aegis.own.readFile(io, dir, path, gpa, limit));
}

/// `readFile`, its bytes ending in `sentinel` (a manifest read for Zig's ZON parser).
pub fn readFileSentinel(io: Io, dir: Io.Dir, path: []const u8, gpa: std.mem.Allocator, limit: aegis.units.Bytes(u64), comptime sentinel: u8) aegis.own.ReadFileError!aegis.input.Untrusted([:sentinel]const u8) {
    return .init(try aegis.own.readFileSentinel(io, dir, path, gpa, limit, sentinel));
}

/// A program run to its end: how it ended, and what it printed, each `gpa`'s.
pub const Ran = struct {
    term: std.process.Child.Term,
    stdout: Bytes,
    stderr: Bytes,
};

/// Runs a program and collects what it prints, as `std.process.run`.
pub fn run(gpa: std.mem.Allocator, io: Io, options: std.process.RunOptions) std.process.RunError!Ran {
    const result = try std.process.run(gpa, io, options);
    return .{ .term = result.term, .stdout = .init(result.stdout), .stderr = .init(result.stderr) };
}

/// A wait bay gives what it asks of the network or of a program: a request's answer, a retry's
/// pause, a program's whole run.
pub const Wait = aegis.units.Duration(.millisecond, u32);

/// How long a program bay runs against a remote may take in all (git listing a remote's refs,
/// fetching or pushing; Zig fetching a package) before it is stopped: a connection gone silent
/// ends in no error of its own, and the program would wait on it for good.
pub const remote_deadline: Wait = .literal("15m");

/// `run`, given `deadline` in all: past it the program is stopped and `error.Timeout` returned.
pub fn runWithin(gpa: std.mem.Allocator, io: Io, options: std.process.RunOptions, deadline: Wait) std.process.RunError!Ran {
    var bounded = options;
    // One deadline for every read of what it prints: its whole run, not each wait between lines.
    bounded.timeout = (Io.Timeout{ .duration = .{ .raw = deadline.toIoDuration(), .clock = .awake } }).toDeadline(io);
    return run(gpa, io, bounded);
}

/// How long each try of a fetch Zig makes may take in all. Zig's fetch has no read timeout, and a
/// connection that went silent mostly answers when asked anew: it is given up early and tried
/// again. The last try has the whole deadline, for a line that is slow and not silent.
pub const fetch_tries: []const Wait = &.{ .literal("1m"), .literal("3m"), remote_deadline };

/// `runWithin` for a program that may be stopped and run again from the start, as Zig's fetch is:
/// given each of `tries` in turn, until it ends within one. `error.Timeout` past the last.
pub fn runTries(gpa: std.mem.Allocator, io: Io, options: std.process.RunOptions, tries: []const Wait) std.process.RunError!Ran {
    for (tries[0 .. tries.len - 1]) |deadline| {
        return runWithin(gpa, io, options, deadline) catch |err| if (err == error.Timeout) continue else return err;
    }
    return runWithin(gpa, io, options, tries[tries.len - 1]);
}

test "a program stopped at a try's deadline is run again, and its outcome is the try's it ended within" {
    // A program of the system's own shell.
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Silent the first time it gets as far as saying so, and done at once the next.
    const silent_once: std.process.RunOptions = .{ .argv = &.{ "sh", "-c", "if [ -e asked ]; then exit 3; fi; : > asked; sleep 10" }, .cwd = .{ .dir = tmp.dir } };
    // More than one short try: a loaded machine may stop the first before its shell began.
    const second: Wait = .literal("1s");
    const ran = try runTries(arena.allocator(), io, silent_once, &.{ second, second, second, .literal("1m") });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 3 }, ran.term);
    // Silent each time: the last try's deadline ends it.
    const short: Wait = .literal("100ms");
    try std.testing.expectError(error.Timeout, runTries(arena.allocator(), io, .{ .argv = &.{ "sleep", "10" } }, &.{ short, short }));
}

test "a program that runs past its deadline is stopped there, where it was waited on to its end" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // Ten seconds of doing nothing, on each system's own tools.
    const sleeper: []const []const u8 = if (@import("builtin").target.os.tag == .windows) &.{ "ping", "-n", "11", "127.0.0.1" } else &.{ "sleep", "10" };
    const started = Io.Clock.awake.now(io);
    const ran = runWithin(arena.allocator(), io, .{ .argv = sleeper }, .literal("300ms"));
    const waited = started.durationTo(Io.Clock.awake.now(io));
    try std.testing.expectError(error.Timeout, ran);
    try std.testing.expect(waited.nanoseconds < 5 * std.time.ns_per_s);
}

/// A reader over `file` (a positional one where the file has a position, as `File.reader`).
pub fn reader(file: Io.File, io: Io, buffer: []u8) Io.File.Reader {
    return file.reader(io, buffer);
}

/// A reader over a connection.
pub fn readerOfStream(stream: Io.net.Stream, io: Io, buffer: []u8) Io.net.Stream.Reader {
    return stream.reader(io, buffer);
}

/// A streaming reader over `file`: a pipe, standard input, or a file read once from its start.
pub fn readerStreaming(file: Io.File, io: Io, buffer: []u8) Io.File.Reader {
    return file.readerStreaming(io, buffer);
}

/// Reads `file` at `offset` into `buffers`, as `File.readPositional`.
pub fn readPositional(file: Io.File, io: Io, buffers: []const []u8, offset: u64) Io.File.ReadPositionalError!usize {
    return file.readPositional(io, buffers, offset);
}

/// A symbolic link's target, written into `buffer`, as `Dir.readLink`.
pub fn readLink(dir: Io.Dir, io: Io, path: []const u8, buffer: []u8) Io.Dir.ReadLinkError!usize {
    return dir.readLink(io, path, buffer);
}
