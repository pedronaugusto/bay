//! A stop sent to bay alone, as a supervisor, a script or an editor sends one: it reaches the build
//! bay runs and what that started, bay waits for them and ends as they did. And what a long-running
//! step or an editor needs of bay beside it: a build started inside a build, and Zig's build
//! protocol through `bay build --listen=-`. Only processes a test started are signalled.
const builtin = @import("builtin");
const std = @import("std");
const fixture = @import("fixture.zig");
const Io = std.Io;
const posix = std.posix;
const Fixture = fixture.Fixture;
const succeeded = fixture.succeeded;
const Term = std.process.Child.Term;

const is_windows = builtin.target.os.tag == .windows;

/// Says when it runs and as which process, and again only where nothing stopped it. With an argument it answers SIGTERM
/// itself and exits with 7.
const waits =
    \\const std = @import("std");
    \\pub fn main(init: std.process.Init) !void {
    \\    const args = try init.minimal.args.toSlice(init.arena.allocator());
    \\    if (@import("builtin").target.os.tag != .windows and args.len > 1)
    \\        std.posix.sigaction(.TERM, &.{ .handler = .{ .handler = answer }, .mask = std.posix.sigemptyset(), .flags = 0 }, null);
    \\    const pid: i32 = if (@import("builtin").target.os.tag == .windows) 0 else std.posix.system.getpid();
    \\    var line: [32]u8 = undefined;
    \\    try std.Io.File.stdout().writeStreamingAll(init.io, try std.mem.print(&line, "waiting {d}\n", .{pid}));
    \\    try init.io.sleep(.fromSeconds(30), .awake);
    \\    try std.Io.File.stdout().writeStreamingAll(init.io, "lived\n");
    \\}
    \\fn answer(_: std.posix.SIG) callconv(.c) void {
    \\    std.process.exit(7);
    \\}
    \\
;

/// A bay that runs, in a process group of its own, so that no terminal's Ctrl-C is meant for it.
const Started = struct {
    bay: std.process.Child,
    out: Io.File.Reader,
    buffer: [256]u8,
    /// The program it runs; 0 on Windows, where no test signals one.
    program: i32,

    /// Starts it in `dir` and returns once the program it runs does.
    fn start(one: *Started, f: *Fixture, dir: []const u8, args: []const []const u8) !void {
        const said = try f.tmp.dir.createFile(f.io, "said", .{});
        defer said.close(f.io);
        one.bay = try std.process.spawn(f.io, .{
            .argv = try std.mem.concat(f.a, []const u8, &.{ &.{f.bay_path}, args }),
            .cwd = .{ .path = try Io.Dir.path.join(f.a, &.{ f.root, dir }) },
            .environ_map = &f.env,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .{ .file = said },
            .pgid = if (is_windows) null else 0,
        });
        errdefer one.bay.kill(f.io);
        one.out = one.bay.stdout.?.readerStreaming(f.io, &one.buffer); // safe: its stdout is a pipe
        const first = one.out.interface.takeDelimiterInclusive('\n') catch |err| {
            std.debug.print("bay said:\n{s}\n", .{try f.tmp.dir.readFileAlloc(f.io, "said", f.a, .limited(1 << 20))});
            return err;
        };
        const pid = std.mem.cutPrefix(u8, std.mem.trimEnd(u8, first, "\r\n"), "waiting ") orelse return error.TestUnexpectedResult;
        one.program = try std.fmt.parseInt(i32, pid, 10);
    }

    fn send(one: *Started, signal: posix.SIG) !void {
        try posix.kill(one.bay.id.?, signal); // safe: it is waited for after the last signal
    }

    /// How bay ended. Its output ends once nothing that could write to it is left, so what it
    /// ran is gone by then, without the line it would have written.
    fn end(one: *Started, f: *Fixture) !Term {
        errdefer one.bay.kill(f.io);
        const rest = try one.out.interface.allocRemaining(f.a, .limited(1 << 16));
        try std.testing.expectEqualStrings("", rest);
        return one.bay.wait(f.io);
    }
};

/// What bay does about a signal is the test's, not that of whoever runs the tests: a script's job
/// is started with an interrupt ignored, and `nohup`'s with a hangup.
fn answerTo(signal: posix.SIG, handler: ?posix.Sigaction.handler_fn) posix.Sigaction {
    var before: posix.Sigaction = undefined;
    posix.sigaction(signal, &.{ .handler = .{ .handler = handler }, .mask = posix.sigemptyset(), .flags = 0 }, &before);
    return before;
}

test "a stop sent to bay alone ends the build it runs and what that started, and bay by the same signal" {
    if (is_windows) return error.SkipZigTest; // no signals: the job's test below is Windows's
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.application("app", "", &.{}, waits);
    for ([_]posix.SIG{ .TERM, .HUP, .INT }) |signal| {
        const before = answerTo(signal, posix.SIG.DFL);
        defer posix.sigaction(signal, &before, null);
        var started: Started = undefined;
        try started.start(&f, "app", &.{ "build", "run" });
        try started.send(signal);
        try std.testing.expectEqual(Term{ .signal = signal }, try started.end(&f));
    }
}

test "a program that answers the stop itself ends bay with its own exit code" {
    if (is_windows) return error.SkipZigTest; // no signals
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.application("app", "", &.{}, waits);
    const before = answerTo(.TERM, posix.SIG.DFL);
    defer posix.sigaction(.TERM, &before, null);
    var started: Started = undefined;
    try started.start(&f, ".", &.{ "exec", "./app", "answers" });
    try started.send(.TERM);
    try std.testing.expectEqual(Term{ .exited = 7 }, try started.end(&f));
}

test "a signal bay was started to ignore stays ignored" {
    if (is_windows) return error.SkipZigTest; // no signals
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.application("app", "", &.{}, waits);
    const term = answerTo(.TERM, posix.SIG.DFL);
    defer posix.sigaction(.TERM, &term, null);
    var started: Started = undefined;
    {
        // As `nohup` starts one.
        const before = answerTo(.HUP, posix.SIG.IGN);
        defer posix.sigaction(.HUP, &before, null);
        try started.start(&f, ".", &.{ "exec", "./app" });
    }
    // A hangup bay heard would be passed on, and the program and bay would end by it.
    try started.send(.HUP);
    try started.send(.TERM);
    try std.testing.expectEqual(Term{ .signal = .TERM }, try started.end(&f));
}

test "a stop sent to bay and to what it runs at once, as a terminal sends one, is still a stop to bay" {
    if (is_windows) return error.SkipZigTest; // no signals
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.application("app", "", &.{}, waits);
    const before = answerTo(.INT, posix.SIG.DFL);
    defer posix.sigaction(.INT, &before, null);
    for (0..2) |_| {
        var started: Started = undefined;
        try started.start(&f, "app", &.{ "exec", "." });
        try posix.kill(-started.bay.id.?, .INT); // safe: bay leads a group of its own
        try std.testing.expectEqual(Term{ .signal = .INT }, try started.end(&f));
    }
    // The program is gone before bay has heard of it: bay waits 200 ms for the stop.
    var seen: usize = 0;
    for (0..20) |_| {
        var started: Started = undefined;
        try started.start(&f, "app", &.{ "exec", "." });
        const from = Io.Clock.awake.now(f.io);
        try posix.kill(started.program, .INT);
        try f.io.sleep(.fromMilliseconds(50), .awake);
        try started.send(.INT);
        const apart = from.durationTo(Io.Clock.awake.now(f.io));
        const term = try started.end(&f);
        // A machine too busy to send the second in time says nothing of bay.
        if (apart.nanoseconds > 150 * std.time.ns_per_ms) continue;
        try std.testing.expectEqual(Term{ .signal = .INT }, term);
        seen += 1;
        if (seen == 3) break;
    } else return error.TestMachineTooBusy;
}

test "on Windows what bay runs ends with bay, however bay ends" {
    if (!is_windows) return error.SkipZigTest; // a job of bay's holds its programs there
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.application("app", "", &.{}, waits);
    var started: Started = undefined;
    try started.start(&f, ".", &.{ "exec", "./app" });
    // The pipe is the test's until it has read it to its end.
    started.bay.stdout = null;
    defer started.out.file.close(f.io);
    started.bay.kill(f.io);
    try std.testing.expectEqualStrings("", try started.out.interface.allocRemaining(f.a, .limited(1 << 16)));
}

test "a build a step of a build starts in the same project runs, and waits for no lock of the outer one" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.package("app", "app", "0.1.0", "", &.{}, "");
    // `outer` runs for as long as bay's own build of `inner` does, as a step that builds again on each save.
    try f.write("app", "build.zig", try f.a.print(
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {{
        \\    const again = b.addSystemCommand(&.{{ "{f}", "build", "inner" }});
        \\    again.setCwd(b.path("."));
        \\    again.stdio = .inherit;
        \\    b.step("outer", "Build again").dependOn(&again.step);
        \\    const exe = b.addExecutable(.{{ .name = "inner", .root_module = b.createModule(.{{ .root_source_file = b.path("src/main.zig"), .target = b.graph.host }}) }});
        \\    b.step("inner", "Say so").dependOn(&b.addRunArtifact(exe).step);
        \\}}
        \\
    , .{std.zig.fmtString(f.bay_path)}));
    try f.write("app", "src/main.zig", "const std = @import(\"std\");\npub fn main(init: std.process.Init) !void {\n    try std.Io.File.stdout().writeStreamingAll(init.io, \"inner built\\n\");\n}\n");
    const ran = try std.process.run(f.a, f.io, .{
        .argv = &.{ f.bay_path, "build", "outer" },
        .cwd = .{ .path = try Io.Dir.path.join(f.a, &.{ f.root, "app" }) },
        .environ_map = &f.env,
        // Far past what the two builds take: one that waited for the other would wait for ever.
        .timeout = .{ .duration = .{ .raw = .fromSeconds(300), .clock = .awake } },
    });
    if (!succeeded(ran)) std.debug.print("bay said:\n{s}\n", .{ran.stderr});
    try std.testing.expect(succeeded(ran));
    try std.testing.expectEqualStrings("inner built\n", ran.stdout);
}

test "an editor builds over Zig's protocol through bay, and is told an error's file, line and column" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try f.application("app", "", &.{}, "pub fn main() void {\n    const n: u8 = \"text\";\n    _ = n;\n}\n");
    const app = try Io.Dir.path.join(f.a, &.{ f.root, "app" });
    var bay = try std.process.spawn(f.io, .{ .argv = &.{ f.bay_path, "build", "--listen=-" }, .cwd = .{ .path = app }, .environ_map = &f.env, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore });
    errdefer bay.kill(f.io);
    var in: [1024]u8 = undefined;
    var out: [256]u8 = undefined;
    var from = bay.stdout.?.readerStreaming(f.io, &in); // safe: its stdout is a pipe
    var to = bay.stdin.?.writerStreaming(f.io, &out); // safe: its stdin is a pipe
    const client: std.zig.Client = .{ .in = &from.interface, .out = &to.interface };
    // What bay does first (selecting, fetching) writes nothing here: the first bytes are the protocol's.
    try std.testing.expectEqual(.bsp_handshake, (try client.receiveMessage()).tag);
    try std.testing.expectEqual(std.zig.Server.build_system_version, (try from.interface.takeStruct(std.zig.Server.Message.Handshake, .little)).version);
    const configured = try client.receiveMessage();
    try std.testing.expectEqual(.bsp_configuration, configured.tag);
    const path = try from.interface.readAllocAll(f.a, configured.bytes_len);
    const file = try (try f.tmp.dir.openDir(f.io, "app", .{})).openFile(f.io, path, .{});
    defer file.close(f.io);
    const configuration: std.Build.Configuration = try .loadFile(f.a, f.io, file);
    try client.serveBuildSteps(&.{configuration.default_step}, .{ .watch = false });
    var failed: usize = 0;
    while (true) {
        const message = try client.receiveMessage();
        if (message.tag == .bsp_build_completed) break;
        var body: Io.Reader = .fixed(try from.interface.readAllocAll(f.a, message.bytes_len));
        if (message.tag != .bsp_step_completed) continue;
        const step = try body.takeStruct(std.zig.Server.Message.BuildStepCompleted, .little);
        const errors: std.zig.ErrorBundle = try .readAlloc(&body, f.a, step.error_bundle.extra_len, step.error_bundle.string_bytes_len);
        if (errors.errorMessageCount() == 0) continue;
        failed += 1;
        try std.testing.expectEqual(.failure, step.status);
        const at = errors.getSourceLocation(errors.getErrorMessage(errors.getMessages()[0]).src_loc);
        try std.testing.expectEqualStrings("main.zig", Io.Dir.path.basename(errors.nullTerminatedString(at.src_path)));
        // Counted from zero, as the protocol does.
        try std.testing.expectEqual(1, at.line);
        try std.testing.expectEqual(18, at.column);
    }
    try std.testing.expectEqual(1, failed);
    try client.serveBodylessMessage(.exit);
    try std.testing.expectEqual(Term{ .exited = 0 }, try bay.wait(f.io));
}
