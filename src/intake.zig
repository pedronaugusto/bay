//! Where bytes from outside enter bay: the files it is handed or finds (manifests, archives,
//! keys, a lock's holder), what the programs it runs print, and its standard input. Each read
//! is made here, so the entry points are these few; a whole file and a program's output come
//! back as `aegis.input.Untrusted`, which the parsers that refine them read by
//! `readForParse`. glint's A009 seam is this file alone (glint.json).
const std = @import("std");
const aegis = @import("aegis");
const child = @import("child.zig");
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
    term: child.Term,
    stdout: Bytes,
    stderr: Bytes,
};

/// A program to run to its end, with nothing on its standard input.
pub const Options = struct {
    argv: []const []const u8,
    /// The directory it runs in; bay's own when null.
    cwd: ?[]const u8 = null,
    /// Its environment; bay's own when null.
    environ_map: ?*const std.process.Environ.Map = null,
    /// The most each of its streams may hold.
    most: aegis.units.Bytes(usize) = .literal("1GiB"),
};

pub const RunError = child.StartError || child.OutputError || error{
    /// It had not ended by its deadline, and was stopped.
    Timeout,
    /// It printed more than `Options.most`.
    StreamTooLong,
};

/// Runs a program and collects what it prints.
pub fn run(gpa: std.mem.Allocator, io: Io, options: Options) RunError!Ran {
    return runUntil(gpa, io, options, .none, null) catch |err| switch (err) {
        error.Unheard => unreachable, // unreachable: nothing was to be heard
        else => |e| e,
    };
}

fn runUntil(gpa: std.mem.Allocator, io: Io, options: Options, until: Io.Timeout, heard: ?Heard) (RunError || error{Unheard})!Ran {
    var program: child.Program = undefined;
    try program.start(gpa, io, .{
        .argv = options.argv,
        .cwd = options.cwd,
        .environ_map = options.environ_map,
        .streams = .{ .stdin = .ignore, .stdout = .pipe, .stderr = .pipe },
    });
    defer program.end(io);
    // Without a task to listen on, a silence ends at the deadline.
    var listening: ?Io.Future(bool) = if (heard) |one| io.concurrent(unheard, .{ &program, io, one }) catch null else null;
    defer if (listening) |*task| {
        _ = task.cancel(io);
    };
    var printed = try program.output(gpa, io, .{ .max_bytes = options.most, .timeout = until });
    defer printed.deinit();
    if (listening) |*task| if (task.cancel(io)) return error.Unheard;
    if (printed.timedOut()) {
        // The silence allowed may be the whole time: which of the two comes first then says nothing.
        if (heard) |one| if (try silent(io, one.file)) return error.Unheard;
        return error.Timeout;
    }
    if (printed.stdoutTruncated() or printed.stderrTruncated()) return error.StreamTooLong;
    return .{ .term = printed.term(), .stdout = .init(printed.takeStdout()), .stderr = .init(printed.takeStderr()) };
}

/// A wait bay gives what it asks of the network or of a program: a request's answer, a retry's
/// pause, a program's whole run.
pub const Wait = aegis.units.Duration(.millisecond, u32);

/// `run`, given `deadline` in all: past it the program is stopped and `error.Timeout` returned.
pub fn runWithin(gpa: std.mem.Allocator, io: Io, options: Options, deadline: Wait) RunError!Ran {
    return runUntil(gpa, io, options, within(io, deadline), null) catch |err| switch (err) {
        error.Unheard => unreachable, // unreachable: nothing was to be heard
        else => |e| e,
    };
}

/// `deadline` from now: one for the program's whole run, not each wait between lines.
fn within(io: Io, deadline: Wait) Io.Timeout {
    return (Io.Timeout{ .duration = .{ .raw = deadline.toIoDuration(), .clock = .awake } }).toDeadline(io);
}

/// What a program run against a remote writes as the remote first answers it: a file that is not
/// there, or is empty, until then.
pub const Heard = struct { file: []const u8, within: Wait };

/// `runWithin` for a program that is stopped too where the remote it runs against has sent it
/// nothing at all by `heard.within`: `error.Unheard`, whatever it waited in (a connection never
/// opened, one opened and never answered).
pub fn runHeard(gpa: std.mem.Allocator, io: Io, options: Options, deadline: Wait, heard: Heard) (RunError || error{Unheard})!Ran {
    return runUntil(gpa, io, options, within(io, deadline), heard);
}

/// Whether nothing is in `file`, where a program writes what its remote sends.
fn silent(io: Io, file: []const u8) Io.Cancelable!bool {
    const written = Io.Dir.cwd().statFile(io, file, .{}) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return true,
    };
    return written.size == 0;
}

/// Stops `program` where nothing was heard of its remote in the time it is given; whether it did.
fn unheard(program: *child.Program, io: Io, heard: Heard) bool {
    io.sleep(heard.within.toIoDuration(), .awake) catch |err| switch (err) {
        error.Canceled => return false,
    };
    const nothing = silent(io, heard.file) catch |err| switch (err) {
        error.Canceled => return false,
    };
    if (!nothing) return false;
    program.child.kill(io, .terminate) catch |err| {
        // It goes on to its deadline, which stops it harder.
        std.log.warn("could not stop a program its remote has sent nothing: {t}", .{err});
        return false;
    };
    return true;
}

test "a program its remote has sent nothing is stopped at the silence allowed, and one it has sent something runs on" {
    // Programs of the system's own shell.
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const here = try tmp.dir.realPathFileAlloc(io, ".", a);
    const file = try std.Io.Dir.path.join(a, &.{ here, "heard" });
    const heard: Heard = .{ .file = file, .within = .literal("1s") };
    const whole: Wait = .literal("1m");
    try std.testing.expectError(error.Unheard, runHeard(a, io, .{ .argv = &.{ "sleep", "10" } }, whole, heard));
    // A silence as long as the whole run is a silence still.
    for (0..3) |_| try std.testing.expectError(error.Unheard, runHeard(a, io, .{ .argv = &.{ "sleep", "10" } }, heard.within, heard));
    const answered = try runHeard(a, io, .{ .argv = &.{ "sh", "-c", "echo x > heard; sleep 2; echo done; echo said >&2; exit 3" }, .cwd = here }, whole, heard);
    try std.testing.expectEqual(child.Term{ .exited = 3 }, answered.term);
    try std.testing.expectEqualStrings("done\n", answered.stdout.readForParse());
    try std.testing.expectEqualStrings("said\n", answered.stderr.readForParse());
    // Answered, it has its deadline and no longer.
    try std.testing.expectError(error.Timeout, runHeard(a, io, .{ .argv = &.{ "sleep", "10" } }, .literal("2s"), heard));
}

test "a cancel ends the wait for a program a remote is to be heard by as a cancel, and the program with it" {
    // Programs of the system's own shell.
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const here = try tmp.dir.realPathFileAlloc(io, ".", a);
    const heard: Heard = .{ .file = try std.Io.Dir.path.join(a, &.{ here, "heard" }), .within = .literal("1m") };
    const options: Options = .{ .argv = &.{ "sh", "-c", "echo $$ > pid; exec sleep 60" }, .cwd = here };
    var running = try io.concurrent(runHeard, .{ a, io, options, .literal("1m"), heard });
    const pid = while (true) {
        try io.sleep(.fromMilliseconds(10), .awake);
        const text = tmp.dir.readFileAlloc(io, "pid", a, .limited(32)) catch continue;
        break std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, text, "\n"), 10) catch continue;
    };
    try std.testing.expectError(error.Canceled, running.cancel(io));
    // Reaped with it, so no process has its number.
    try std.testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(@intCast(0))));
}

/// `runWithin` for a program that may be stopped and run again from the start, as Zig's fetch is:
/// given each of `tries` in turn, until it ends within one. `error.Timeout` past the last.
pub fn runTries(gpa: std.mem.Allocator, io: Io, options: Options, tries: []const Wait) RunError!Ran {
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
    const silent_once: Options = .{ .argv = &.{ "sh", "-c", "if [ -e asked ]; then exit 3; fi; : > asked; sleep 10" }, .cwd = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator()) };
    // More than one short try: a loaded machine may stop the first before its shell began.
    const second: Wait = .literal("1s");
    const ran = try runTries(arena.allocator(), io, silent_once, &.{ second, second, second, .literal("1m") });
    try std.testing.expectEqual(child.Term{ .exited = 3 }, ran.term);
    // Silent each time: the last try's deadline ends it.
    const short: Wait = .literal("100ms");
    try std.testing.expectError(error.Timeout, runTries(arena.allocator(), io, .{ .argv = &.{ "sleep", "10" } }, &.{ short, short }));
}

test "a program that runs past its deadline is stopped there, where it was waited on to its end" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // A minute of doing nothing, on each system's own tools.
    const sleeper: []const []const u8 = if (@import("builtin").target.os.tag == .windows) &.{ "ping", "-n", "61", "127.0.0.1" } else &.{ "sleep", "60" };
    const started = Io.Clock.awake.now(io);
    const ran = runWithin(arena.allocator(), io, .{ .argv = sleeper }, .literal("300ms"));
    const waited = started.durationTo(Io.Clock.awake.now(io));
    try std.testing.expectError(error.Timeout, ran);
    try std.testing.expect(waited.nanoseconds < 30 * std.time.ns_per_s);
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
