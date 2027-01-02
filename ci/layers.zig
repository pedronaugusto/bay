//! Source layers, lowest first. Every production source has one place.
const gantry = @import("gantry");

pub const layers: []const gantry.rules.Layer = &.{
    .{ .name = "formats and words", .patterns = &.{
        "src/changelog.zig",
        "src/child.zig",
        "src/intake.zig",
        "src/minisign.zig",
        "src/openpgp.zig",
        "src/page_lines.zig",
        "src/plan.zig",
        "src/prefix.zig",
        "src/proxy.zig",
        "src/say.zig",
        "src/spdx.zig",
        "src/steps.zig",
        "src/system.zig",
        "src/zon.zig",
    } },
    .{ .name = "places on disk and settings", .patterns = &.{
        "src/dirs.zig",
        "src/document.zig",
        "src/lock.zig",
        "src/network.zig",
        "src/policy.zig",
        "src/runners.zig",
        "src/tree.zig",
        "src/zig_store.zig",
    } },
    .{ .name = "manifests and selection", .patterns = &.{
        "src/manifest.zig",
        "src/select.zig",
        "src/root.zig",
        "src/workspace.zig",
        "src/each.zig",
    } },
    .{ .name = "archives and requests", .patterns = &.{
        "src/archive.zig",
        "src/download.zig",
    } },
    .{ .name = "toolchains, gits and forges", .patterns = &.{
        "src/toolchain.zig",
        "src/git.zig",
        "src/github.zig",
        "src/remote.zig",
        "src/machines.zig",
        "src/clean.zig",
    } },
    .{ .name = "fetching", .patterns = &.{
        "src/fetch.zig",
        "src/nuget_signature.zig",
        "src/prebuilt.zig",
    } },
    .{ .name = "packages", .patterns = &.{"src/store.zig"} },
    .{ .name = "resolution", .patterns = &.{
        "src/published.zig",
        "src/resolve.zig",
        "src/upstream.zig",
        "src/takes.zig",
        "src/tidy.zig",
        "src/tool_graph.zig",
    } },
    .{ .name = "reports", .patterns = &.{
        "src/graph.zig",
        "src/licenses.zig",
        "src/audit.zig",
        "src/sbom.zig",
    } },
    .{ .name = "installs and releases", .patterns = &.{
        "src/install.zig",
        "src/exec.zig",
        "src/proof.zig",
        "src/release.zig",
    } },
    .{ .name = "commands", .patterns = &.{"src/main.zig"} },
};

/// Roots besides `main.zig`: none, as the modules others import are bay's own sources too.
pub const entries: []const []const u8 = &.{};

pub const modules: []const gantry.NamedModule = &.{};

pub const references: []const gantry.rules.ReferenceRule = &.{
    .{ .name = "named dependencies", .unresolved_only = true, .except_targets = &.{
        "aegis",
        "airlock",
        "airlock.testing",
        "almanac",
        "builtin",
        "conduit",
        "conduit.tty",
        "ensign",
        "hold",
        "link",
        "own",
        "reactor",
        "shakedown",
        "std",
        "strand",
        "warp",
    } },
    .{ .name = "source siblings", .suffix = ".zig", .relative = true, .except_targets = &.{"src/**"} },
};

/// The program and the two modules others import.
pub const required = [_][]const u8{
    "src/main.zig",
    "src/changelog.zig",
    "src/zig_store.zig",
};
