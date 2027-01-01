# bay

**A package manager for Zig, built on Zig's own.** bay selects one version of every
package across the whole graph, keeps development tools out of what a package ships,
develops many packages together as one workspace, and builds each with the exact Zig
it names.

Zig fetches, hashes, caches and builds. bay decides what Zig fetches and writes the
packages Zig builds, adding what a Zig manifest has no words for:

- **Development dependencies**: the test and benchmark libraries a package is
  developed with, kept out of what it ships.
- **Tools**: the linters, generators and CI programs its development runs, each built
  from the versions it was released with, whatever the package itself pins.
- **One version of each package**: when two dependencies pin different revisions
  of a third, bay selects one, so a type that crosses between them is one type.
- **Workspaces**: several packages developed together, each built from its local
  checkout, run in dependency order, and pinned at each other's releases.
- **The exact Zig**: the version a package names, downloaded and verified.

A package developed with bay is still a plain Zig package. Anyone without bay builds
it with `zig build` from its manifest, as before.

Builds packages for Zig 0.17.

## Install

Each [release](https://github.com/pedronaugusto/bay/releases/latest) carries the program
for every host, `bay-x86_64-linux`, `bay-aarch64-linux`, `bay-x86_64-macos`,
`bay-aarch64-macos`, `bay-x86_64-windows.exe` and `bay-aarch64-windows.exe`, and their
`SHA256SUMS`. Download one, check it, and have it install bay:

```sh
curl -fLO https://github.com/pedronaugusto/bay/releases/latest/download/bay-aarch64-macos
curl -fLO https://github.com/pedronaugusto/bay/releases/latest/download/SHA256SUMS
shasum -a 256 -c --ignore-missing SHA256SUMS    # sha256sum on Linux
chmod +x bay-aarch64-macos
./bay-aarch64-macos install https://github.com/pedronaugusto/bay
```

That builds the newest release and puts it in `~/.local/bin` (`%LOCALAPPDATA%\bay\bin` on
Windows), and `bay install --update bay` updates it from there. No Zig is needed first: bay
builds each package with the Zig it names, installing it on first use, and starts a new
package with the Zig on the `PATH`, or else the release bay was built with.

From source, with Zig 0.17.1:

```sh
zig build -Doptimize=ReleaseSafe
./zig-out/bin/bay install
```

`zig build dist` builds the program for every host into `zig-out/dist`.

## Stability

bay is 0.x and tracks Zig 0.17.x. A breaking change, to its commands or to the manifest
keys it reads, comes only in a minor release (0.2 to 0.3), with a CHANGELOG entry saying
what changed and what to write instead; a patch release never breaks.

## A first package

```sh
bay new example && cd example
bay add git+https://github.com/owner/library#v1.2.0   # a dependency it ships
bay add --dev git+https://github.com/owner/harness    # a library its tests compile against
bay add --tool git+https://github.com/owner/checker   # a program its development runs
bay test                                               # zig build test, with all three
bay tree                                               # what it builds with
bay update                                             # library to its newest v1 release, never v2
```

An existing package adopts bay with `bay init` at its root, which adds an empty
`.dev_dependencies`, a `dev` function and, where there is no `.gitignore`, one that names
`.zig-cache/`, `zig-out/` and `zig-pkg/`, and changes nothing else. Move a tool out of
`.dependencies` with `bay remove <name>` and `bay add --tool <url>`, and its steps
from `build` into `dev`. Projects that depend on yours never see the difference.

## Development dependencies

`.dev_dependencies` sits beside `.dependencies`, with the same entries. Zig ignores
it, so a package that depends on yours never fetches what is in it, and a library that
is itself developed with your package forms no cycle. It is for what the tests and
benchmarks compile against, one graph with the package; a program the development only
runs goes in `.tools` (below).

```zig
.{
    .name = .example,
    .version = "0.1.0",
    .minimum_zig_version = "0.17.0",
    .fingerprint = 0x...,
    .paths = .{ "build.zig", "build.zig.zon", "src" },
    .dependencies = .{},
    .dev_dependencies = .{
        .harness = .{
            .url = "git+https://example.org/harness?ref=v0.3.0#...",
            .hash = "harness-0.3.0-...",
        },
    },
    .tools = .{
        .checker = .{
            .url = "git+https://example.org/checker?ref=v1.2.0#...",
            .hash = "checker-1.2.0-...",
        },
    },
}
```

`build.zig` keeps `build` for what the package ships and adds `dev` for its
development:

```zig
pub fn build(b: *std.Build) void {
    // Modules, artifacts and steps that need only .dependencies.
}

pub fn dev(b: *std.Build, tools: type) void {
    // tools.<name> is the build.zig of each dev dependency and each tool; the package is
    // a dependency here.
    tools.checker.addChecks(b, b.dependency("example", .{}));
}
```

`bay <step>` runs the step from the package's own build, or, when it has none by
that name, from its development build. In `dev`, the package is
`b.dependency("example", ...)`, and a dependency it ships is reached by its own name,
the same package Zig gives the package. `b.dependency("<name>", ...)` finds a dev
dependency and a tool as well. A dependency that is both shipped and used in
development is listed once, in `.dependencies`.

`bay fix` rewrites the sources as the build's `fix` step does, as `cargo fix` and `go fix`
do: with preflight's, glint's deterministic fixes, the Zig release's deprecations among them
(a deprecated alias's target, a deprecated function's replacement call, a form the release
took out of the language). It runs the step again while a pass changes the package's `.zig`
and `.zon` files, as a fix may expose another and each pass's types are compiled from the code
the one before wrote, and stops at the first pass that changes nothing.

## Tools

`.tools` names what the development build runs, or whose build script it calls: a linter,
a generator, the checks of a CI. An entry has the fields of any dependency (`.url` and
`.hash`, or `.path`; `.lazy`), and `dev` reaches it as it reaches a dev dependency.

Each tool is resolved in a graph of its own, as `bay install` resolves it: with its own
dependencies, `.overrides` and `.coexist`, and without its dev dependencies. Nothing the
package pins reaches the tool, nothing the tool pins moves or refuses a pin of the package,
and two tools share nothing. A tool that pins `library` 0.5 is built with it in a package
that ships `library` 0.6, or that is `library`. The Zig is the package's, as one
`zig build` runs both.

A type of a package never crosses between a tool and the package's own code, since each may
have the package at another version. A package whose types the tests handle is a dev
dependency. So is a build helper at a `.path` that depends on the package's own directory:
bay refuses it in `.tools`. A name in `.tools` is in neither of the other two lists.

`bay add --tool <url>` pins one, and moves there a name now in `.dev_dependencies`.
`bay update` and `bay outdated` follow the tool's own pin; what is inside a tool moves with
the tool's next release. `bay tree` shows each tool's graph in a section of its own,
`bay audit` reads them all and names the tool that brings a finding, `bay licenses --dev`
lists their packages, and `bay fetch` and `bay vendor` bring them. The package's own build,
which is what a consumer gets, never reads `.tools`.

## One version of each package

Two dependencies may pin different revisions of a third. Zig builds both, and when a
value of one reaches the other the build fails with `expected type 'T', found 'T'`.
bay selects one, by Go's Minimal Version Selection: a pin is a minimum, every revision
the graph reaches is read, and each package builds at the highest `.version` any of
them pins. The answer is the same whatever order or depth packages are found in, and
it only rises as pins do.

A version names one content only at a release. Between releases, many commits carry
the version their manifest last took, so bay reads a pin's version only when the pin is
a release: a git pin whose `?ref=` is the tag of the version its manifest says, or a pin
of no commit, as an archive is. When any pin of a package is a commit pin (a branch, a
bare commit, a tag of another version), bay orders the package's pinned commits by its
history, as Go orders pseudo-versions by their commits: it selects the commit that every
other pinned commit is an ancestor of, a release counting as the commit its tag names.
So a release and a commit that descends from its tag select the commit, and commits on
one line select the newest, whatever versions their manifests say. The releases pinned
beside a commit still name their lines: each is held to the highest of them, as without
one, so a pin of `v0.4.0` beside pins of `v0.5.0` and a commit is refused as a different
line, though the commit selected contains both. Commits that diverge,
none containing the others, are refused, each named with who pins it: pin a commit that
contains them all. To order them bay keeps each such package's history in its data
directory (`history/<name>-<fingerprint>.git`): commit objects alone, no trees or files,
each commit fetched once from its own pin's repository the first time it is asked about.
A graph of releases alone fetches nothing for this.

`bay release` still refuses a pin at no release, and that is why: a consumer building
with plain `zig build` never runs bay's selection and takes each manifest's pins as
written, so a released package pins what a version fixes, never commits only bay's
ordering by history reconciles. Commit pins are for development between releases.
What fixes a pin depends on what it pins. A Zig package (its archive holds a
`build.zig.zon`, which Zig's hash records: an archive with none hashes as `N-V-…`) has
versions, so a release pins it at a version tag at the commit the tag names. An archive
that is no Zig package (a tree-sitter grammar, a body of queries) has no version to tag:
its exact commit, with the hash bay proves its URL holds, fixes it as a tag would. The tag it
was taken at may stand beside that commit, under whatever name the upstream gave it
(`?ref=v1.15#<commit>`, or the tag's whole ref, `?ref=refs/tags/v1.15#<commit>`), where its
repository has that tag at that commit and no branch of that name at another. A branch, or
any ref that moves, is refused for both, and the refusal says which case it is.
A prebuilt (below) is fixed by its archive's digest: a release downloads the archive again
and holds it to its pin. A development pin and a tool's are held to the same as a runtime pin. A version tag named
beside a commit (`?ref=v1.2.3#<commit>`) says the commit is that release, so any pin that
names one is refused where its repository has no such tag or has it at another commit; a
pin of an unreleased commit, between releases, names the commit alone. `bay audit` checks
the tags the same without a release.

Zig then gets a graph in which each package appears once. A dependency whose own pins
name other revisions is built from a copy with only those pins rewritten, which
`zig build --fork` substitutes for it; no package's files are edited. The package's
own pins must already name the selection: a build that disagrees stops and says why,
and `bay tidy` writes them. It also gives every other manifest under the package (a
sample, a fixture, a conformance build) the package's own pin of each package both pin,
so a nested build tests what the package ships and develops with; a package only the
nested manifest pins, or takes by path, stays as it is. A prebuilt's pin is given whole; its
OpenPGP key file is the nested manifest's own copy, or the package's where that is below the
nested manifest, since a manifest names no file outside its package: with neither, the pin
stays as it is and bay says so.

| Case | What bay does |
| --- | --- |
| The package is also a dependency of what it is developed with | The working tree wins over every revision of it: one copy, the one under test. A tool in `.tools` keeps the release it pins |
| Two contents claim one version | Between releases, ordered by their commits (above); two releases are refused, naming who pins each, unless the package pins one itself |
| Commit pins of one package on one line | The newest commit, the one every other pinned commit (or release tag) is an ancestor of |
| Commit pins that diverge | Refused, naming each commit and who pins it: pin a commit that contains them all |
| A commit pin beside an archive pin of one package | Refused: an archive names no commit history can place |
| Two lines of one package: a new major, or below 1.0 a new minor | Refused, naming who asks for each, unless the package lists it in `.coexist` |
| A package that is a directory in one place and pinned in another | Refused, naming both: Zig would build two; `.overrides` makes one |
| A coexisting line whose own pins must be rewritten | Refused: Zig would rewrite every line |
| A member reached by its directory whose pins are behind the selection, or reached by hash as well | Refused: Zig reads its pins as written, or builds it twice |
| A package naming itself in `.coexist` | Refused: a package builds one line of itself |
| A path dependency whose own pins are behind the selection | Refused: Zig builds it with its pins as written; name it in `bay.work` to have them tidied |
| Packages that depend on each other in a ring | Refused |

A version names one content, so every published change gets its own `.version`. A
release that is bad is withdrawn with `.retracted` in a newer release's manifest, as
Go's `retract`: `bay outdated` says when a build uses a withdrawn version, and `bay
update` never moves to one. An entry is a version or a range with both its ends in it, and after a
colon why, which `bay outdated` and `bay audit` say too:

```zig
.retracted = .{ "0.3.1", "0.4.0 - 0.4.3: a write past 4 GiB is lost" },
```

A bay up to 0.5.5 knows versions alone and passes over an entry with a range or a reason. `bay
release` refuses an entry that is none of these.

## Workspaces

A `bay.work` in the package's directory, or any directory above it, names packages
developed together:

```zig
.{ .members = .{ "aegis", "shakedown", "relic" } }
```

Every member is built from its directory wherever the graph pins it, so a change in
one is built and tested against the others before it is published anywhere. A member
whose own pins are behind the selection is built from a copy of its working tree with
only those pins rewritten, so no member's manifest has to change for another to build.
A member the graph reaches by its directory (a `.path` pin) is the exception: Zig builds
it from there with its own manifest's pins, so bay refuses it while those pins are behind
the selection, and when a pin by hash reaches it too, which Zig would build as a second
package. `bay --workspace tidy` settles the first.

A member's pins are what everyone outside the workspace builds with, so `bay tidy`
pins each member the package depends on at its release: the tag of the member's own
`.version` (`v1.4.0` or `1.4.0`) on its remote. A member whose version has no tag yet
has unreleased work, and pins to it stay. Pins of every other package go to the one
version selected, and the workspace is one graph, every member's development in it:
a tool one member develops with can raise the floor another member ships with, as in
a Go workspace. `bay tidy` writes only the package's own manifests; `bay --workspace
tidy` tidies every member.

A member named in another's `.tools` is built from its directory too, as its own directory
builds it in the workspace: on the members' trees, with its own development in its graph. A
tool that is no member is built as it was released and sees no member. To develop a linter
and try it on a package, list both in `bay.work`; to check the package with the released
linter, leave the linter out. `bay tidy` moves no tool's pin, a member's or not.

`bay --workspace <command>` runs a command in every member, each after the members it
ships with and the members in its `.dev_dependencies`, and members with nothing between
them at once: `--jobs <n>` at most, else what the variable `BAY_JOBS` says, else one per
CPU. A `BAY_JOBS` that is no count is refused. A development dependency that would close a
ring, as a tool developed with a released copy of a package that ships it, is left out of
the order: that member uses the release it pins. A member in another's `.tools` holds up
neither. A member that fails skips the members that depend on it, and the rest go on.
`bay --workspace release` releases them in that order (below).

```sh
bay --workspace test
bay --workspace --jobs 4 build -Doptimize=ReleaseSafe
```

## Overrides

`.overrides` replaces a package for the whole graph, with a revision or a directory:

```zig
.overrides = .{
    .library = .{ .path = "../library" },
},
```

It applies only where the package that declares it is the one being built.

## Private repositories

A public repository is fetched over https, anonymously. One that cannot be reached that way is pinned
by an ssh URL, which bay fetches with the system's git, using the keys and agent
already set up for it:

```sh
bay add git+ssh://git@github.com/owner/private#v1.0.0
```

The remote as git names it, `ssh://git@host/owner/repo` or `git@host:owner/repo`, is fetched
the same way. On GitHub, GitLab, Codeberg and Bitbucket it is pinned by its public URL,
`git+https://github.com/owner/repo`, so every consumer and hosted job fetches it without your
keys, as Go records a module's path whatever fetched it; the commit and the hash are the same.
On another host it is pinned as `git+ssh://`. A `git+ssh://` URL is pinned as given.

bay writes the commit's tree as git stores it, hashes it as Zig does and keeps it in Zig's
cache, so the pin is the hash Zig gives the same commit over https, and every build finds
the package there. `git+file://` works the same for a repository on disk. Tags,
`update` and `outdated` read such a remote through git too.

Over https, a host's token is read from the environment, where a job has its secrets. The variable is `BAY_TOKEN_` and
the host in capitals, a dot as `_`, a hyphen as `__`, and a port that is not https's own after another `_`:

```sh
export BAY_TOKEN_GIT_EXAMPLE_ORG="$SECRET"          # https://git.example.org
export BAY_TOKEN_MY__FORGE_ORG_8443="user:password" # https://my-forge.org:8443
```

One with a colon is a user and password, as GitHub asks of git (`x-access-token:<token>`); any other is sent as a bearer
token. It goes with requests to that host alone, repositories, archives and prebuilts, and never over plain http, but to
this machine. A redirect to the same host, scheme and port is followed with it, one to anywhere else without it. bay
writes it nowhere, prints it nowhere and takes it out of the environment of Zig's builds and of the programs it runs.
Zig's own fetch has no token, so what bay cannot bring with one is refused. A host written as an IPv6 address, or with an
`_` in its name, has no variable: reach a private repository there over ssh.

## Reaching a network

How bay reaches a network is a machine's affair, so it is set in the environment, and holds for
bay's own requests, the gits it runs and what it has Zig fetch.

One request, or one git, may take 15 minutes in all, and a remote that sends nothing for a
minute is asked again. `BAY_NETWORK_TIMEOUT` sets another bound, in seconds:

```sh
BAY_NETWORK_TIMEOUT=120 bay fetch
```

`--offline`, before a command or after it, reaches no network at all, and `BAY_OFFLINE=1` does it
for every bay of a shell or a job:

```sh
bay fetch             # once, with a network
bay --offline test    # from then on
```

What is not on this machine is named, every package of it at once, and nothing is built. The
packages a build's own configuration asks for are among them: Zig is given no network either
while it configures. `bay release`, `bay pin` and `bay audit` ask a network whatever is here, and
refuse the option.

`BAY_MIRROR` has bay ask another place for what lies under a URL: pairs of the start of a URL, `=` and the start of the
one that stands for it, parted by spaces, the first that covers a URL taken:

```sh
export BAY_MIRROR="https://github.com=https://mirror.example.org/github https://ziglang.org=https://mirror.example.org/zig"
```

A manifest names the package's own URL whatever the mirror, and what comes must have the hash, the digest and the
signature it always must. It holds for `http(s)`: repositories, archives, prebuilts and Zig itself. git's `insteadOf` does
the same for SSH.

git says nothing while it waits, so bay does, after ten seconds and then each minute:

```
bay: git fetch has waited 10s for https://github.com/owner/repo; it is given up at 2m (BAY_NETWORK_TIMEOUT sets it)
```

## Upstreams with no manifest

A C library's repository or a set of headers has no `build.zig.zon`, so Zig names it by
its hash alone (`N-V-…`). bay knows it by the key that pins it and by its URL: the
repository, and the tag the URL names (a git URL's `?ref=`, or a GitHub
`archive/refs/tags/<tag>` archive or `releases/download/<tag>/` asset):

```zig
.directx_headers = .{
    .url = "https://github.com/microsoft/DirectX-Headers/archive/refs/tags/v1.619.5.tar.gz",
    .hash = "N-V-__8AA…",
},
```

`bay outdated` compares the tag with the repository's tags named the same way (`v1.15`,
`VER-2-13-3`), never a pre-release, and prints `directx_headers v1.619.5 -> v1.620.1`.
`bay audit` matches the tag against the repository's advisories. `bay licenses` and
`bay tree` print the key and the tag. When `outdated` cannot check a package (its URL
names no tag, or no repository bay can list), it names it and says why.

A package's own patches over such an upstream are applied by its build with
[retrofit](https://github.com/pedronaugusto/retrofit), kept as a `git format-patch` series
in `patches/<key>`. `bay outdated` counts them (`directx_headers v1.619.5 + 2 patches ->
v1.620.1`): the patches move with the pin only if each still applies exactly.

## Prebuilt archives

Some libraries and tools ship only built, in archives Zig's fetch does not take: a
NuGet package, an MSYS2 package, a release's zip. bay pins one behind a `bay+https://`
URL, once its publisher vouches for it:

```sh
bay add --name layers --openpgp keys/msys2.asc --license clang64/share/licenses/vulkan-validation-layers/LICENSE \
  bay+https://repo.msys2.org/mingw/clang64/mingw-w64-clang-x86_64-vulkan-validation-layers-1.4.363.0-1-any.pkg.tar.zst
```

The publisher is a minisign key (`--minisign <key>`, the signature at the URL plus
`.minisig`), an OpenPGP key file in the package (`--openpgp <file>`, at the URL plus
`.sig`), nuget.org's catalog for a package on api.nuget.org (`--nuget`), or none
(`--no-publisher`, the digest alone). nuget.org's catalog is nuget.org's word; a NuGet
package's author signs it too, and `--nuget-root <url> --nuget-root-sha256 <hex>` holds
that signature to a root you choose, named by its certificate's SHA-256 (the certificate
is fetched from the URL and kept by its digest). bay checks the signature with cloak's
`cloak-nuget-check`, which it builds once from the cloak it pins, with the Zig it manages:
the author's signature must chain to that root, at the time its timestamp proves, and the
package must be the one it signed. bay holds no trust store. The pin records the archive's SHA-256 and size,
its publisher, the file in it that states its licence, and the hash Zig gives the tree
it unpacks to. Wherever bay downloads it, the archive is held to its size, checked
against its digest and its publisher before a byte is unpacked, unpacked as Zig unpacks
(tar.gz, tar.zst, or a zip's stored and deflated entries), and kept in Zig's cache if its
tree has the pinned hash. bay keeps the archive by its digest, so a cleared cache
fills again offline. A build brings what it takes, a lazy one only when its
configuration asks for it; `bay fetch` and `bay vendor` bring every one.

A `bay+` pin needs bay: Zig fetches no `bay+` URL, so a package that pins one builds
with `bay build`, or with `zig build` once `bay fetch` has put it in Zig's cache.

`bay update <name> <bay+https://…>` moves a prebuilt to another URL, checked by the
publisher its pin names. `bay outdated` does not list prebuilts, as no version protocol
is common to their sources, and says so; `bay licenses` lists what each one's licence
file states.

## Releasing

`bay release` releases the package from its `CHANGELOG.md`, written as
[Keep a Changelog](https://keepachangelog.com) writes one: each change that reaches users
adds a line under `## [Unreleased]`, in its group.

```markdown
## [Unreleased]

### Fixed

- A manifest that is not UTF-8 is refused.
```

The version is what the section asks for: `### Breaking` and `### Removed` move the minor
below 1.0 and the major from it, `### Added` and `### Deprecated` the minor from 1.0, and
anything else the last number. An empty section releases nothing. The section becomes
`## [X.Y.Z] - date` (its groups in order, a group written twice made one), the manifest's
`.version` takes the version, and both are committed as `Release vX.Y.Z`, the version
commit. With them go the install lines of the package's pages, the README beside the manifest
and each `.md` file below `docs/` there: a URL of the package's own repository at a release
(`git+https://github.com/you/pkg#v1.2.0`, over https or SSH, with `.git` or without) names the
new one. Another repository's stays, and so does a branch, a commit or a prerelease. So does
`?ref=v1.2.0`, which is a pin's label and no install line: Zig reads a ref after the `#` alone,
and `zig fetch --save` of `?ref=v1.2.0` pins the default branch's head under that name. A
release goes to the remote's default branch, or to the maintenance branch of the line its
version is on: `line/0.8` for 0.8.x (below 1.0 a new minor is a new line), `line/2` for
2.x.y. A line's branch is made from its last tag once the default branch has moved past it,
takes only that line's patches (a change that makes another release is refused there), and
its release is tagged on it, never on the default branch, and published on GitHub without
becoming the repository's latest. A branch with no upstream goes where `git push -u` would
send it, under its own name on the remote git pushes to by default or the one remote there
is, and keeps that as its upstream.

On GitHub, where the package's `ci/plan.json` has a `release` tier, a release is proved by
the runs of the head it is cut from, the head of the default branch on the remote: every
job of its release tier must have run green there, in any run, which is its ci and nightly
runs where the nightly runs every release-only job, else its release run. preflight's
`generate` writes that file beside the workflow, and [its
page](https://github.com/pedronaugusto/preflight/blob/main/docs/plan.md) describes the
format, so any CI that writes one can prove a release: the tiers and their jobs, which
jobs are one work in two tiers, and the artifact a tier's green run leaves
(`preflight-<tier>-<commit>`). bay reads the plan as it is at that head, and nothing of
the workflow; a head with none, or one of a `schema_version` it does not read, is refused.
It finds the runs by that artifact, with your own login (`GITHUB_TOKEN`, else `gh auth
token`; bay keeps no token), before it makes anything, and an artifact counts only where
the run that made it is of the repository's own code; a job no green run holds is named,
with the tiers that run it and the `gh workflow run` that dispatches them, and nothing is
made. The version commit must be that head cut: every file the same but the manifest's
`.version`, the CHANGELOG's `[Unreleased]` section become the version's, the version its
pages' install lines name and, in a train, a pin moved from a commit onto that commit cut, read in that member's own clone. No tool's
pin moves. A change not landed is refused there (land it, its runs green, then release),
the branch put back. The version commit is then configured and built here (`bay fetch`,
then its `check` step), lands on the default branch, and gets an annotated tag whose
`Proved-by:` lines name those runs. No run is made for a release, as Go's and Rust's
releases tag a commit their CI ran green. A version the CHANGELOG releases and no tag
names is a release under way: a fix lands on it with its line in that version's own
section, and once the fix's head has its runs, the next `bay release` tags it, never
cutting the version again (an entry under `[Unreleased]` meanwhile is refused). A package
with no plan, or one with no release tier, is gated here instead, by its own `gate` step
(preflight's, from its development build) and on the machines below, before its version
commit lands and is tagged; a red gate leaves the branch where it was.

The GitHub Release follows the tag, its notes the section and the runs. `bay audit
releases` checks each release tag of the repository so: annotated, its runs of the
repository's own code and green on one commit, the tagged one or in its history, each
holding the artifact its tier leaves and every job of the release tier among them, by the
plan at that commit, its GitHub Release naming them; the tags from before the first such
release are named once, as history, and so are those cut from a head with no
`ci/plan.json`, or with a run GitHub no longer holds, whose jobs are not read. `bay release --dry-run` prints the version, the
section and the plan, and makes the version commit in a copy of the package (the section
cut, the manifest and the README's install lines at the new version, `bay tidy`) and builds it (`bay fetch`, `bay
check`), so a package that does not build at the version it would release is refused
before any commit; `bay release --no-push` commits and checks (or gates), and holds the
commit for a later `bay release`, someone else's it may be, to land without checking it
again.

`bay --workspace release --no-push` holds a train the same way: each member's version
commit is made and checked in order and stays on its local branch, the members after it
pinned at it, and nothing is pushed. `bay --workspace release` in the same clones then
lands and tags them in that order, checking none again. A held package is on no remote, so
bay puts it in Zig's cache from its own clone, and again if the cache was cleared. To
change a member meanwhile, commit on top of its version commit or cut it again, and run
`--no-push` once more: it is checked again and the members after it are moved onto it.
Before the first push the batch is looked at whole: a version commit its branch no longer
has, or a pin on a version that is neither tagged nor held as pinned, stops it, and a
version dated another day than today is named. A tool's pin moves in no train, so one on a
held version is refused.

It refuses a tree with changes, a branch behind its remote, a branch with no upstream that
more than one remote could take, a branch that would go anywhere but the remote's default
branch, a remote that is not SSH, a package in a workspace with
other members (their trees would stand in for its pins in the gate; `bay --workspace
release` releases them), a version already tagged, a manifest and a changelog at
different releases, and a line under no group. A release stopped after its commit is finished by the next `bay
release`, which checks the commit again; one whose landing failed after a green check is landed
without checking it again; one tagged whose tag never reached this clone is tagged here.

Two branches adding lines under one group merge with no conflict when git merges
CHANGELOG.md with its `union` driver:

```text
# .gitattributes
CHANGELOG.md merge=union
```

A gate runs what its machine can run (a Mac its macOS suites, Linux its own). The machines
a release is gated on besides this one are named in `machines.zon` in bay's configuration
directory (`$XDG_CONFIG_HOME/bay`, `~/.config/bay`, `%APPDATA%\bay`), each with the command
that runs bay there and a directory there for its copies, a relative one below where that
command runs (the login's home, over ssh):

```zig
.{
    .{ .name = "linux", .bay = .{ "ssh", "linux-box", "bay" }, .directory = "/home/me/bay" },
}
```

The version commit reaches each as a git bundle on that command's stdin, and every machine
gates at once with this one, its lines named; the tag waits for all of them.

`bay --workspace release` releases the workspace's members together, as one batch, each
proved by its own gate and runs, whatever the others' are. Each is on its remote's
default branch or its line's maintenance branch, clean and not behind it, or nothing
moves; then the batch is built once in the workspace at the commits it releases: the dry
run's plan, each member's release commit made in a copy, pinned as the train pins it, and
built (`bay fetch`, `bay check`) in the member's own Zig cache. Members with nothing
between them build at once, each as soon as the batch members it needs have built, within
the train's `--jobs <n>` (`BAY_JOBS`, else one per CPU, by default), at least four jobs a
build and each given its share; each member's output is written whole, in train order. A
copy built before at the same inputs (its tree, the trees of the members it builds with,
its Zig and bay) is not built again, so a train run again once a member is fixed builds
only what changed; what was built is forgotten once a train releases every member. Then,
in dependency order, one member at a time, each is pinned at the version commits of the batch members
it depends on, as their tags will pin them: `?ref=vX.Y.Z#<commit>`, which Zig fetches by
its commit before the tag exists. Its re-pinned dependencies are named in its CHANGELOG
(`- Pins a 0.3.1.` under `### Changed`), what its build makes from its pins made again
(its `generate` step, when either build has one: preflight's makes the CI caller, which
names the preflight the member pins), and committed; then its version commit is made,
checked and landed as `bay release` lands one. Each is checked on what its release
publishes: the batch members whose version commits are made are at those commits, which
are their trees, and every other member builds at the pins, not from its tree; a
development pin on such a member at a commit its origin holds on no branch or tag is
refused. A tool in `.tools` is built from its pin, a member of the batch or not, and the
train moves no such pin. A member whose only change is development pins is checked and
pushed with no tag; a member that fails stops the members that depend on it. It goes
back to where its turn began, and what you changed in its tree meanwhile stays; one with
such changes before its turn is refused and left as it is.

Each member is proved as `bay release` proves one, before it is made: the runs of the head
it is cut from read on GitHub, and its version commit that head cut, each pin it moved
onto a batch member's version commit moved from the commit that member was cut from (so a
member developed with an older commit of another is refused, put back, and released once
it develops with that member's landed head). It is then tagged at once, so the members
after it pin tags that exist at exactly those commits; a member that fails stops the
members that depend on it, and every other member goes on, as its release stands alone.
Once the train is done, each member it moved on its default branch has its ci run
dispatched there, which warms its caches, as the account's runners allow. How many it has
at once is named in `runners.zon`, beside `machines.zon`, with what a batch leaves free
for the account's landings:

```zig
.{ .jobs = 20, .macos = 5, .keep = .{ .jobs = 6, .macos = 2 } }
```

`jobs` is every runner, `macos` those of them that are Macs, and `keep` is nothing where
it is not given. A job queued too long is cancelled unrun, so a run is dispatched only
while the jobs its plan holds at once fit beside the jobs the runs going still have queued
or in progress, its macOS jobs beside those of every other run of the account. With no
`runners.zon`, a run goes once each one before it has its jobs started, so a full account
takes no more of them. A development pin that would close a ring (a tool developed with a
member that ships it) moves last, once the release it waits for is out. `--dry-run` prints
the plan and changes nothing: each member's release and what makes it, its section or the
pins that move, the batch's own releases included; each member's `generate` step run with
the pins it would write, in a copy, and again for each closing re-pin with the trees of
the releases it waits for, so a config the new release's `generate` refuses stops the
plan, with what it said; each version commit made in a copy and configured, as `bay
release --dry-run` makes it; each member resolved as its run on GitHub resolves it, with
no workspace, its own pins and its released development tools' pins fetched, and the batch
members before it at their version commits, made on their heads, so a pin elsewhere on a
commit a release will not contain is refused before anything moves; and each member
refused where its run would refuse it: a checkout off its remote's default branch, a base
whose runs are not green, a pin of another member at a commit that member is not cut from.
The dry run says what stops each and goes on to the next, as the train would.

`bay pin <dependency> <version>` moves one package onto the release of a dependency or a tool
as the train moves a member: pinned at the tag, tidied, the re-pin named (`- Pins a 0.3.1.`,
or `- Developed with checker 1.3.0.` for a tool) and committed, then released
when `[Unreleased]` held entries before it, or gated and pushed with no tag when the re-pin
is all there is, its entry waiting for the next release. Where GitHub's runs prove the
package's releases, none has seen the moved pin yet: the re-pin is checked here and pushed
with no tag, and `bay release` follows once that head's runs are green.

## The exact Zig

bay builds each package with exactly the Zig it names: `.zig_version`, or else
`.minimum_zig_version`, 0.17.0 or newer. bay keeps its own copy of each version,
downloaded from ziglang.org on first use and checked against the release index's
SHA-256 and Zig's minisign key; the Zig on the `PATH` builds only what names no
version. Setting `ZIG` names another Zig by hand, a path from here included.

## In CI

```sh
bay --locked tidy     # fails if a manifest is not what the selection says
bay --locked test     # runs the step; nothing is written
```

`--locked` refuses any change to a manifest. `bay vendor` unpacks every package
the graph reads, and every package the builds take on this host, into the project's
`zig-pkg`, which the package's build and its development build both read before the
network, so the project resolves and builds with no remote reachable. A lazy package
only another host's build asks for is not fetched; `bay vendor --all-hosts` fetches
every package below the graph, lazy ones included, for a bundle any host builds from.
A package that commits what it vendors takes `zig-pkg/` out of its `.gitignore`.

Where the file system makes copy-on-write clones, bay unpacks a package once on a machine, in
its data directory, and fills each project's `zig-pkg`, and the folder it reads packages from
itself (`.zig-cache/bay/packages`), from there with clones: many checkouts of a project share
the disk blocks of their packages. The files are each project's own, so one may be edited there
and no other project sees it. A copy that filled no project for 14 days is removed when bay adds
another. The clones were run on macOS, on APFS. On Linux bay asks the file system for one, and
where it gets none, there or elsewhere, it leaves the unpacking to Zig.

## Commands

| Command | Does |
| --- | --- |
| `bay new <name>` | A new package in a new directory: `zig init`, then the empty dev list, a `dev` function and a `.gitignore` |
| `bay init` | The same for the package here, adding only what is missing |
| `bay build [args]` | `zig build` of the package, the arguments passed on as given |
| `bay <step> [args]` | The step from the package's build, or else its development build |
| `bay fix [args]` | The `fix` step, again until a pass changes no `.zig` or `.zon` file of the package |
| `bay dev [args]` | `zig build` in the development build, as given |
| `bay add [--dev \| --tool] [--lazy] [--name <name>] <url or dir>...` | Pin dependencies through `zig fetch`, then tidy once; a repository's URL (`https://github.com/owner/repo`) is pinned at its newest release; a name already pinned stays in its list, `--dev` or `--tool` picks the list of a new one, and `--tool` moves one from `.dev_dependencies`; a `bay+https://` URL is a prebuilt, given its `--name`, its publisher (`--minisign`, `--openpgp`, `--nuget` or `--no-publisher`) and, when it holds several licence files, `--license` |
| `bay remove [--dev \| --tool] <name>` | Drop a dependency from the list that holds it; `--dev` where it ships and is developed with; `--tool`, from `.tools` alone |
| `bay update [name [bay+url]...]` | Pin what each recorded ref names now: a branch at its head, a release tag at the newest release on its line; a prebuilt's name followed by a `bay+` URL moves it there |
| `bay upgrade [name...]` | Pin each at the newest release tag of its repository, across lines, whether it was pinned at a tag or a commit, and never back: a pin past it, and a repository with no release tag, stay |
| `bay tidy` | Pin each package at the version selection picks, and in a workspace each member at its release; nested manifests take the package's pins; a tool's own pin stays |
| `bay list` | Every list, with its pins |
| `bay tree [--why <name>] [--duplicates]` | The resolved graph, then each tool's; in each, the paths to one package; the packages pinned at several revisions, and by whom |
| `bay outdated` | Packages the builds use, and tools, with a newer release on their remote, or at a version their newest release retracts |
| `bay licenses [--dev]` | Each package a build contains, with the license its files state, held to `.policy`'s `.licenses` where it names them; `--dev` adds what its development uses, the tools and their packages among it |
| `bay audit` | Each package the builds select, the tools' own graphs included, checked against its repository's published security advisories (GitHub; `GITHUB_TOKEN` when set) and its own retractions, and each pin that names a version tag beside its commit, against its repository's tags; fails on any finding, and where a package's newest release could not be read |
| `bay audit releases` | Each release tag of the package's GitHub repository, checked as `bay release` makes it: annotated, its `Proved-by` lines naming green runs of one commit that ran every job of its release tier, that commit the tagged one or in its history, its GitHub Release naming them; fails on any tag that falls short |
| `bay vendor` | Every package the graph and each tool's read and the builds take on this host, into `zig-pkg`; `--all-hosts`, every package any host's build may ask for |
| `bay release [--dry-run] [--no-push]` | Release the package from its CHANGELOG's `[Unreleased]` section: proved by every job of its release tier green on GitHub, in any run, on the head it is cut from where its `ci/plan.json` has that tier (else gated here and on the machines in `machines.zon`), the version commit configured and built here and landed, and its tag pushed on it over SSH |
| `bay --workspace release [--dry-run] [--no-push]` | Release every member that changed as one batch: version commits landed in dependency order, each pinned at those before it, proved by the green runs of the head it is cut from (or its own gate here) and tagged before the members that pin it; `--no-push` makes and checks them all and holds them here for the next one to land |
| `bay pin [--dry-run] <dependency> <version>` | Move the package onto the release of a dependency or a tool: pinned, named in the CHANGELOG, committed, checked and pushed; released when `[Unreleased]` held entries before, unless GitHub's runs prove its releases: `bay release` follows once theirs are green |
| `bay locate [--dev]` | The package's directory, or its development build's root |
| `bay fetch` | Fetch what both builds take on this host, lazy dependencies their configuration asks for included, and the packages the tools are built from |
| `bay sbom [--dev]` | What a build contains as a software bill of materials, CycloneDX 1.6 in JSON; `--dev` adds what its development uses, marked `excluded` |
| `bay clean [--global] [--zig] [--dry-run]` | Remove what bay can make or fetch again, each thing named with its size: the package's `.zig-cache/bay`; or, with `--global`, the caches bay keeps for every package, and with `--zig`, the Zigs it installed that nothing here names. Refused while a bay is at work with them, and through a link |
| `bay install [--prefix <dir>] [--name <name>] [--force] [<url or dir>]` | Build a package's programs (ReleaseSafe) into `<dir>/bin`, `~/.local/bin` by default; with no source, the package here |
| `bay install --list` | What bay installed, and from where |
| `bay install --update [name...]` | Reinstall each from its recorded branch, or at the newest release on its tag's line |
| `bay uninstall <name>` | Remove exactly what its install put in place |
| `bay exec [--program <name>] <url or dir> [argument]...` | Build a package's program (ReleaseSafe) and run it here with the arguments, installing nothing; a release already built runs at once |
| `bay completions <shell>` | The completion script for bash, zsh, fish, PowerShell, Elvish or Nushell |
| `bay man [command]` | A manual page, bay's own or a command's, for `man -l -`; `--directory DIR` writes every page (`bay.1`, `bay-add.1`, ...) for a man path |

`bay --help` and `bay <command> --help` say what each takes. `bay --offline <command>` reaches no network ([Reaching a
network](#reaching-a-network)). `bay --json <command>` writes the result as a document ([JSON](#json)). `bay --locked <command>` refuses to write a manifest, so `pin`, `release`, `init` and `new`, which are there to, are refused whole, but for a dry run. `add`, `remove`, `update` and `upgrade`
tidy after they write, once for all they pinned. `bay --workspace [--jobs <n>] <command>` runs the command in
every member of the workspace, after the members in its `.dependencies` and `.dev_dependencies`; `BAY_JOBS` is what
`--jobs` is when not given. `bay --package <name> <command>` (`-p`, again for each more) runs it in the members named, and
`bay --workspace --exclude <name> <command>` in all but those, from anywhere in the workspace and in its order.

## JSON

`list`, `tree`, `outdated`, `licenses` and `audit` take `--json`: the result is one document on one line of standard
output, and what bay says besides stays on standard error.

```sh
bay outdated --json
```

```json
{"form":1,"command":"outdated","package":"app","packages":[{"name":"lib","version":"0.1.1","newest":"0.2.0","tag":"v0.2.0","new_line":true,"upstream":false}],"unchecked":[],"prebuilts":[]}
```

Each document has `form`, `command` and the `package` it is of. `form` is raised when a field is removed or comes to mean
something else; a field added raises nothing, so a reader passes over names it does not know. A field with nothing to say
is left out. The fields are listed, with what each means, in [`src/document.zig`](src/document.zig). In a workspace,
`bay --workspace --json <command>` writes a line for each member, as each ends. The exit code is the command's own, and
`bay audit` writes its document when it fails on a finding too; a command that could not finish writes none.

`bay sbom` writes a document of another form, [CycloneDX 1.6](https://cyclonedx.org/docs/1.6/json/), with or without
`--json`: each package that `bay licenses` lists, with its version, its license where bay reads an SPDX expression, a
prebuilt's SHA-256, where it is had, what it is built with, and Zig's hash as the property `bay:zig:hash`. It holds no time
and no serial number, so the same graph gives the same bytes.

## Manifest fields

All are ignored by Zig.

| Field | Meaning |
| --- | --- |
| `.dev_dependencies` | Dependencies of the package's development only, one graph with the package |
| `.tools` | What the development build runs, each in a graph of its own |
| `.overrides` | Packages replaced for the whole graph when this package is built |
| `.coexist = .{ .name }` | Packages whose incompatible lines may be selected side by side |
| `.retracted = .{ "0.4.0 - 0.4.3: why" }` | Versions of this package a newer release withdraws, each entry a version or a range, with why or without: `outdated` names them in use, `update` skips them |
| `.zig_version` | The exact Zig to build with; `.minimum_zig_version` when absent |
| `.policy` | What the package lets in ([Policy](#policy)) |
| `.sha256`, `.size`, `.publisher`, `.license` | A prebuilt pin's (a `bay+` URL's): the archive's digest and size, who vouches for it, and the file in it that states its licence |

## Policy

`.policy` in a package's build.zig.zon says what it lets in. It is the root's alone: a dependency's is its own
development's, and is not read. A name in it bay does not know is refused.

```zig
.policy = .{
    .release_age = 7,
    .sources = .{ "https://github.com/owner", "https://codeberg.org/other/repo" },
    .licenses = .{ "MIT", "Apache-2.0", "Apache-2.0 WITH LLVM-exception" },
    .unlicensed = .{
        .{ .package = "table", .reason = "public domain, as its README says" },
    },
    .advisories = .{
        .{ .id = "GHSA-xxxx-xxxx-xxxx", .reason = "it is in the XML reader, which nothing here calls", .until = "2027-03-01" },
    },
},
```

- `.release_age`, in days: `add` of a repository, `update`, `upgrade` and `outdated` go on as though a release were not
  there until its tag is that old, and name what they leave out. The date is the annotated tag's, or the commit's of a
  light one, as its author's git wrote it: it holds against haste, not against a forged date. A tag named by hand is
  taken, a branch is followed, and `bay audit` reads what the newest release retracts whatever its age.
- `.sources`: the only places a package may be pinned from, each the start of a URL, up to a whole step of its path, with
  no `git+` or `bay+`. A pin from anywhere else, direct or a dependency's, is refused before a byte of it is fetched,
  even when it is here already. A repository fetched over SSH is under `ssh://`. `.{}` allows none. Path dependencies
  are not asked about.
- `.licenses`: the ones `bay licenses` takes, as SPDX names them; it exits non-zero naming each package under another. Of
  `MIT OR GPL-3.0-only` one side is enough; `AND` asks for both. A license with an exception is allowed only as written.
- `.unlicensed`: a package bay reads no license of, or not all, by name with the reason it is allowed. It covers what bay
  could not read, never a license it did.
- `.advisories`: those `bay audit` finds and lets pass, each by its GHSA id or its CVE id, with the reason and the last
  day it holds, in UTC. All three are required. It is still said, with its reason; after its day it fails the audit again. One that nothing selected has is
  named, so it can be taken out.

## Global installs

`bay install` fetches a package as `zig fetch` does (a `git+https` or archive URL, at
a `#tag`, `#branch` or `#commit`; a repository's URL with no ref, as a browser shows
it, `https://github.com/owner/repo`, at its newest release, as `bay add` pins one),
copies its sources and builds them as anything that depends on the package would:
what it ships, without its development dependencies, as `cargo install` does. Zig's
package cache is never written to. bay records what each install put where in
`~/.local/share/bay/installed.zon` (`$XDG_DATA_HOME/bay`): `uninstall` removes exactly
that, and a file bay did not install, or another install's, is never replaced without
`--force`, which takes it. A name is one install: installing it under another prefix than
the one recorded is refused, naming that install, unless `--force` moves it (its files
there removed); `--name` records another beside it. `--update` builds a directory or a
branch again as it stands, and an install made at a release at the newest one on its
line; one made at an exact commit stays. Installed programs run without bay.

`bay exec https://github.com/owner/tool --help` runs a package's program without an install: the source is what
`bay install` takes, all after it is the program's, and the exit code is the program's too. The build is kept by the
package's hash and the Zig that built it, so the same release is built once; a directory is built each time. A package
with several programs runs the one named as the package, or the one `--program` names. `bay clean --global` removes what
is kept.

## How it works

The development build is a package bay writes under `.zig-cache/bay`. It depends on the
package, the package's dependencies, its dev dependencies and its tools, and its `build`
calls the package's `dev` with a `tools` type whose declarations are the build scripts
of the dev dependencies and the tools. Either build runs in the package's directory, as
Cargo runs a crate's tests in its own, so what it runs reads the package's files by
their path in it; the development build's root, which its paths are relative to, is what
`bay locate --dev` names for a tool that reads a configured build. Copies for rewritten
pins live under `.zig-cache/bay/forks`, the copies each tool is built from under
`.zig-cache/bay/tools`, and an archive bay must read is unpacked under
`.zig-cache/bay/packages`. bay sets `BAY` to its own path for everything it runs.

## Scope

bay decides what Zig builds with, and Zig builds it. It has no registry, as a package is
the URL it is fetched from, and no lock file, as each manifest pins what it was made with
and selection gives one answer from those pins. It installs programs from their source,
never a built one. What a package's CI runs is that package's: bay reads what the runs
proved and dispatches one run after a train. It reads a token from the environment where
a host asks for one, and keeps no token and no key of its own.

## Platforms

Linux, macOS and Windows, x86-64 and AArch64. The hosted tests run on x86-64 Linux and
Windows and AArch64 macOS at each landing, and nightly on AArch64 Linux and Windows, on
riscv64 Linux under QEMU and on x86-64 FreeBSD too. The program for an Intel Mac is
built and not tested. Pins over ssh and releases use the git on the `PATH`; a pin
at a commit over https is fetched with it too, and by Zig where there is none.
Windows lets few accounts make a symbolic link; there bay refuses by name a prebuilt whose
tree needs one.

## Testing

`bay test` runs the unit tests and the end-to-end tests, which run the built program on
packages and git repositories they write, with a stand-in for GitHub's API on this machine.
`bay test-ci` leaves out the slow ones, and `bay test-release` runs those alone: whole
releases, trains, workspaces, installs and prebuilts. The readers of manifests, archives
and OpenPGP signatures are held to properties on generated and damaged input, which the
nightly also runs under Zig's fuzzer. `bay test-threads` runs the tests that start threads,
or a bay that does, which the nightly runs under ThreadSanitizer. `bay test
-Dtest-filter=<words>` runs the tests whose names hold those words.

`bay test-release` has five parts, which the nightly runs in jobs: `test-installs`
(installs, prebuilts and workspaces), `test-releases` (one package's releases, and the
trains that are stopped or met by another), `test-train-builds` (what a train builds, and
what it does not build again), `test-trains` (the other trains) and `test-plans` (a train's
plan). Linux runs all five in one job. Windows runs `test-train-builds` after
`test-installs` in one job, and each of the others in a job of its own.
macOS runs the first two, where files, links, processes and locks are met: bay's own code
asks for Windows and never for macOS, so the order a train builds and pushes in is the same
there as on Linux.

## License

MIT
