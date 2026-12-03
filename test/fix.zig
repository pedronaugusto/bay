//! bay fix end to end: the package's `fix` step run again while a pass changes its sources,
//! ended by the first pass that changes nothing, and refused where the passes never settle.
//! Each test works in a directory of its own, as resolution.zig's do.
const std = @import("std");
const fixture = @import("fixture.zig");
const Fixture = fixture.Fixture;
const refused = fixture.refused;
const succeeded = fixture.succeeded;

/// A package `p` whose `fix` step runs `fixer.zig` over its `src/root.zig`, which holds `pub
/// const n = <digit>;`: `settle` lowers the digit by one while it is above 0, as a fix that
/// exposes the next does; `toggle` swaps 1 and 2, as two fixes that undo each other do.
fn fixing(f: *Fixture, mode: []const u8) !void {
    try f.package("p", "p", "0.1.0", "", &.{}, "pub const n = 3;\n");
    try f.write("p", "build.zig", try f.a.print(
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {{
        \\    const fixer = b.addExecutable(.{{ .name = "fixer", .root_module = b.createModule(.{{ .root_source_file = b.path("fixer.zig"), .target = b.graph.host }}) }});
        \\    const run = b.addRunArtifact(fixer);
        \\    run.addArgs(&.{{ "{s}", "src/root.zig" }});
        \\    run.setCwd(b.path("."));
        \\    run.has_side_effects = true;
        \\    b.step("fix", "Rewrite the sources").dependOn(&run.step);
        \\}}
        \\
    , .{mode}));
    try f.write("p", "fixer.zig",
        \\const std = @import("std");
        \\pub fn main(init: std.process.Init) !void {
        \\    const a = init.arena.allocator();
        \\    const args = try init.minimal.args.toSlice(a);
        \\    const text = try std.Io.Dir.cwd().readFileAlloc(init.io, args[2], a, .limited(1 << 16));
        \\    const at = std.mem.findScalar(u8, text, '=').? + 2;
        \\    const out = try a.dupe(u8, text);
        \\    if (std.mem.eql(u8, args[1], "settle")) {
        \\        if (text[at] == '0') return;
        \\        out[at] = text[at] - 1;
        \\    } else out[at] = if (text[at] == '1') '2' else '1';
        \\    try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[2], .data = out });
        \\}
        \\
    );
}

test "bay fix runs the fix step again while a pass changes the sources, and stops at the first that changes nothing" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try fixing(&f, "settle");
    try std.testing.expect(succeeded(try f.bay("p", &.{"fix"})));
    // Three passes lowered it to 0 and a fourth changed nothing; one pass would leave 2.
    try std.testing.expectEqualStrings("pub const n = 0;\n", try f.tmp.dir.readFileAlloc(f.io, "p/src/root.zig", f.a, .limited(1 << 16)));
}

test "bay fix refuses fixes that never settle, each pass changing the sources again" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var f: Fixture = try .init(arena.allocator());
    defer f.deinit();
    try fixing(&f, "toggle");
    const unsettled = try f.bay("p", &.{"fix"});
    try std.testing.expect(refused(unsettled));
    try std.testing.expect(std.mem.find(u8, unsettled.stderr, "the fixes did not settle: each of 10 passes of the `fix` step changed the sources again") != null);
}
