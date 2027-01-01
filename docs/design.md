# Architecture

bay is a package manager on top of Zig's. Zig fetches, hashes and builds; bay decides what to fetch and writes the
graph Zig builds. Every library stays plain Zig: `zig build` works without bay, from each manifest's exact pins. The
README says how to use it; this page holds how it works and why. Change it with the code.

Its models: Go modules (selection, workspaces, `replace`, the toolchain line), Cargo (commands, dev-dependencies,
install, tree), Bazel's bzlmod (one version by default), PubGrub (say why a graph is refused).

## Dev dependencies

`.dev_dependencies` sits beside `.dependencies`. Zig ignores the field, so no consumer sees it and nothing in it can
form a cycle. `build()` is what ships; `pub fn dev(b, tools)` is development. bay writes the development root under
`.zig-cache/bay`: it depends on the package, its dependencies, its dev dependencies and its tools, and calls `dev`
with a `tools` type whose declarations are the build scripts of the dev dependencies and the tools. A dependency's dev
dependencies are never part of a graph.

## Tools: a graph each

`.tools` holds what the development build runs, or whose build script it calls. The package's own code handles none of
its types, so nothing asks that the two agree on a version, and one graph for both would only make each refuse the
other's pins. A library the tests compile against does share types with the package: it is a dev dependency.

- **A tool resolves as `bay install` resolves it**: the tool is the root, with its dependencies, its `.overrides` and its
  `.coexist`, its dev dependencies left out. Its pins raise none of the package's and are not checked against its lines.
  The pins of the package and of the released tool are the lock; there is no lock file.
- **Zig is given path copies.** `zig build --fork` matches a package by its name and the low half of its fingerprint,
  whatever its hash, so a fork made for the package's graph would replace the tool's package of that name as well. Each
  package a tool is built from is copied to `.zig-cache/bay/tools/<tool>-<digest>/<name>-<version>`, where its manifest
  names the other copies by path and takes a new low half, made from its own and `<digest>`: another project to Zig.
  Nothing else in a copy differs. An archive with no manifest keeps its URL and hash, as no fork can match it.
  `<digest>` is over the selected revisions and their rewrites, so a graph is copied once. bay selects over the
  originals; the new fingerprints exist for Zig alone.
- **A name is in `.tools` or in the package's own graph, never both**, since `dev` reaches either by its name.
- **A tool at a path whose graph reaches the package's own directory is refused**: it shares the package's types.
- **A prebuilt a tool pins** is checked by the cloak the tool's own manifest pins, one the package pins by the cloak the
  package pins, in `.tools` or another list, else by bay's.
- **The package's own build never reads the list**, so a consumer, plain `zig build` and `bay build` resolve no tool.

## Selection

Minimal Version Selection, as Go first designed it. A pin is a minimum: for each package (name and fingerprint) the
selected revision is the highest `.version` that any revision the graph reaches pins. Every reached revision is read
and its pins followed, so the answer does not depend on order or depth and selections only rise. (A pruned variant
that counts only selected revisions' pins either depends on depth or can oscillate; Go's pruning rests on go.mod
listing every module, which a Zig manifest does not.) The cost is reading every revision pinned anywhere, until tidy
moves old pins past them.

- **Commit pins are ordered by history, not version.** Between releases many commits carry the version their manifest
  last took, so a version names one content only at a release. A pin is a release when its `?ref=` is the tag of its
  manifest's version (or it names no commit, as an archive). When any pin of a package is a commit pin, bay selects the
  pinned commit that every other pinned commit (a release counting as its tag's commit) is an ancestor of. Commits that
  diverge are refused, never one picked. The releases pinned beside a commit keep their lines: each is held to the
  highest of them, so one commit pin cannot carry two lines of releases past the line check. History is kept under bay's
  data directory as commit objects only (`--filter=tree:0`), each fetched once from its pin's repository; a graph of
  releases fetches nothing.
- **Releases pin releases.** `bay release` refuses a pin at no release, because a consumer building with plain
  `zig build` never runs this selection and takes each manifest's pins as written.
- **The package under development always wins** over any revision of itself (Go's main module), so a dev tool that
  depends on it gets the working tree, not a second copy.
- **One version, one content.** Two revisions with one `.version` and different contents are refused, unless the
  root's own pins or overrides decide.
- **Incompatible versions** (another major; below 1.0, another minor) are refused unless the root lets named ones
  coexist (`.coexist`).
- **Every refusal names its chains**: for each pin it names, the shortest chain of pins from a main module that
  reaches it ("reached by app 0.1.0 (at <dir>) → glint <commit> → …"), a dev pin followed only from a main module. A
  refusal whose pin no one can find is one no one can act on.
- Lazy pins take part like any other; bay fetches what it must read.

## Materialization: one hash per package

Zig follows exact pins, so bay hands Zig a graph in which each package appears once.

- The root's own pins are raised to the selection in its `build.zig.zon`, as Go writes go.mod, so plain `zig build`
  uses the same direct versions. Commands that change the graph (`add`, `remove`, `update`, `tidy`) write it; builds
  only check, and refuse with the command to run.
- Every package appears under exactly one hash: the selected revision's, or for a main module (the package under
  development, a workspace member, an override path) the hash its pins name. Where the content differs from that hash
  a fork supplies it: a main module's directory, or a selected revision whose own pins differ, copied with only its
  manifest's pins rewritten. Forks live under `.zig-cache/bay/forks` and reach Zig as `--fork=<dir>`, matched by name
  and fingerprint; a fork stands for exactly one hash and pins only hashes, since Zig refuses a fetched package a path
  outside itself. A fork standing for two revisions would put one build.zig in two modules, which the one-hash rule
  rules out.
- Refused, since Zig cannot build them as one graph: a package that is a directory in one place and pinned
  elsewhere (`.overrides` makes them one), and a `.coexist` line that would need a fork (a fork applies to every line).
- Both builds share the project's `zig-pkg`. Before a Zig runs, bay fills it with the packages Zig would unpack there
  from its cache (next section); Zig unpacks what bay did not. bay's own reading copies follow Zig's rule for executable
  bits, so a fork is what Zig would unpack.

## One unpacked copy per machine (`src/copies.zig`)

Zig 0.17 unpacks every package into each project's own `zig-pkg`, lazy ones no build asks for too once its cache has them,
so a machine with many clones and worktrees held each package as many times.

- bay keeps one unpacked copy of each package, `packages/<hash>` in its data directory, and fills a tree's `zig-pkg` from
  it by copy-on-write clones, through airlock: `clonefile` on macOS, run on APFS, and on Linux `FICLONE`, by which bay
  asks the file system for one. The trees share the blocks of what none of them changed. The files are each tree's own: no
  links and no hard links, since a person may edit what is in `zig-pkg`, and the edit must reach nothing else.
- **A copy is made only from Zig's archive** (`p/<hash>.tar.gz`), never from a tree: Zig does not hash `zig-pkg` again, so
  a tree's files may be anything by now. And it is never trusted for being there: each clone is hashed as Zig hashes a
  package, in the tree, before it takes its name. Hashing reads the files once, less than the unpacking it saves. A copy
  someone edited, or that is half gone, is so found at its next use, and made again.
- **bay's own reading folder, `.zig-cache/bay/packages`, is filled the same way**, so a package bay reads costs no blocks
  there either. It stays a folder of its own: selection reads revisions no build takes, and `bay outdated` and
  `bay upgrade` read candidates, and in `zig-pkg` those would be files of a package that commits what it vendors.
- What Zig has no archive of is left to Zig, and so is every lazy package it would have had to fetch: what a build finds in
  `zig-pkg` is what it found before.
- A package is put together in a folder of a random name, `.tmp-bay-<random>`, beside the one it is then given, and
  a copy as `<hash>.partial` under its lock; each is renamed when whole. In a tree the rename replaces nothing. The random
  name is what keeps two bays in one tree apart: the tree's lock is a file in `.zig-cache`, which a person may remove
  while a bay works. What a killed bay left in a tree goes at a later run there, once it is a day old, whether or not a
  package is lacking; a half made copy goes when the copy is next made.
- **An archive that is not its package is told from a machine that fails.** A damaged archive, or one with other content,
  is named with what is wrong with it, and the other packages are still filled. A full disk, or a folder one may not write
  to, is said as that, and no archive is called bad for it. An archive with a link that leads out of the package is left
  to Zig without a word, since Zig takes it.
- **Each copy has a lock**, `<hash>.lock`, held while the copy is made, cloned from or removed: a second bay that wants it
  waits, then finds it. A bay holds one of them at a time, and its tree's store lock before it, so two never wait for
  each other.
  `bay clean --global` needs `use.lock`, which every bay at work shares. Should a copy go all the same, by hand, while a
  tree is filled from it, the clone does not hash to its name.
- **A copy that filled no tree for 14 days goes** when bay adds another. The time of its last use is its lock file's,
  set at each fill. Age rather than a limit on the size: a copy's blocks are mostly shared with the trees filled from
  it, so the sizes of files say little of what a copy costs, while what piles up is releases nothing pins any more,
  which age finds with one look at one file each. One taken away too soon costs one unpacking. The lock files stay,
  empty: removed, two bays could each hold one of the same name. A copy that cannot be removed is named with why, and
  stops nothing: the others still go, and the tree is filled.
- **Where the disk makes no clones there is no copy**, as a second whole one would save nothing: a small file is cloned
  first to learn it. There, and on Windows, FreeBSD and NetBSD, Zig unpacks as it does without bay. So it does after any
  failure here, which bay names in one line for the whole run and which fails no command.

## Workspaces and overrides

- `bay.work` (ZON) lists local package directories developed together, as `go.work`. Every member is a main module: a
  pin to a member resolves to its directory. It applies only to the packages it lists: a package below it that is
  neither a listed directory nor a checkout of a member (same name and fingerprint) builds with its own pins alone.
- `.overrides` in the root manifest replaces a package for the whole graph with another source (a fork, a path), as
  Go's `replace` and Cargo's `[patch]`; it applies only when its package is the root.
- `bay tidy` writes only its own package's manifest; `bay --workspace tidy` tidies every member. A member whose pins
  are behind the selection is built from a copy of its tree with only those pins rewritten, so no build needs another
  member's manifest changed. In a workspace, tidy pins each member a package depends on at its release (its own
  `.version` tagged on its remote); a member with unreleased work keeps its pin.
- A tool that is a member (told by name and fingerprint, as a pin of one is) is built as its own directory builds it in
  the workspace: from its tree, on the members' trees, the package bay runs in among them. A tool that is no member sees
  none. In a train, told by `BAY_TRAIN_PINNED` in the environment, which names the members built at their pins and is
  set where there are none, every tool is its pin.
- `bay --workspace [--jobs n] <command>` runs the command in every member, a member's normal dependencies first and
  independent members at once, as many as `--jobs`, else `BAY_JOBS`, else the CPUs say; a failure skips the members that
  depend on it. `.tools` is no edge of that order: a build
  copies the tool's tree as it stands, and a train builds it from its pin.

## Toolchain and fetching

- `.zig_version` (default `.minimum_zig_version`) names the exact Zig, since pre-1.0 releases break. bay runs that
  Zig, downloaded from ziglang.org with its minisign signature checked, kept under bay's data directory; `ZIG` names one
  by hand. CI installs nothing but bay.
- A connection that goes silent is given up after 60 s and the request made again, four in all (two for a package whose
  host's name is not found: whoever builds with no network waits to be told): `zig build --fetch`
  waits on one for good, past the ten minutes a hosted job has. bay watches its own downloads byte by byte; git has its
  low-speed limit over https and ssh its keep-alives, and bay ends a git that was sent nothing at all, as the system
  waits minutes for a connection that never opens. A body that still arrives has 15 minutes, as an archive over a slow
  link needs them (`BAY_NETWORK_TIMEOUT` sets another bound, Reaching a network). A push is not run again once the remote was reached: it may have arrived.
- So `git+https://` pins at a commit are fetched with git as well, as anyone may read them (no credentials), and an
  archive by bay, rather than by watching Zig: what Zig keeps while it fetches is its own, and says nothing while it
  waits. The hash decides: a tree that is not the pin's is never kept for it, and Zig, which fetches wherever git is
  missing or cannot, judges the pin.
- Zig still fetches one kind itself, and waits on a silent connection as Zig does: a lazy package only a build's own
  configuration asks for. Bringing those too would configure each build twice wherever one is missing, for everyone.
- `git+ssh://` and `git+file://` are fetched with the system's git (the person's keys and agent): the commit's tree is
  written out, hashed as Zig hashes it and put in Zig's cache by bay itself (`src/zig_store.zig`), under the hash Zig
  gives the same commit over https, so Zig builds the pin and never fetches it. Tags, `update` and `outdated` read such remotes with
  `git ls-remote`. `bay add` takes an SSH remote as git names it (`ssh://`, or scp's `user@host:path`, its path read
  from the root as Go reads it) as `git+ssh://` to fetch, and records a forge's (GitHub, GitLab, Codeberg, Bitbucket)
  by its public `git+https://` URL, which a consumer fetches without the keys; a `git+ssh://` pin is recorded as given.
- `bay update` follows a recorded ref: a branch to its head, a release tag to the newest release on its line; a new
  line is `bay add` at its tag.

## The command line

- What holds for a whole run is an option before the command, one spelling over all of them, never a flag a command has
  of its own: `--locked` (no manifest changes), `--offline` (no network is reached), `--json` (the result as one
  document), and which members it runs in, `--workspace`, `--package NAME`, `--exclude NAME`. `--locked`, `--offline`
  and `--json` are taken after the command too. A command one of them has no meaning for refuses it by name before it
  does anything, so an option is never silently nothing.
- **Members are chosen, then ordered.** `--package` names some and implies the workspace; `--workspace` with `--exclude`
  takes all but some. The order is the workspace's, less the members left out: one chosen runs without waiting for one
  that was not. A name no member has is refused before any runs. A release takes no choice, as which members it releases
  is what changed since their last.
- **`--json` writes one document, on one line of stdout,** and every note stays on stderr. Each has `form`, a number
  raised when a field is removed or changes meaning (a new field raises nothing), `command`, and the `package` it is of.
  In a workspace each member writes its own line, so the whole is JSON Lines, in the order the members ended. A command
  that fails before its result writes no document. One computation feeds the text and the document (`src/document.zig`
  has every type), so they cannot disagree. `list`, `tree`, `outdated`, `licenses` and `audit` have one; `bay sbom` is a
  document already, in another's form.
- `bay exec <source> [args]` builds a program as `bay install` does and runs it from bay's data directory, with nothing
  installed and nothing recorded. What it built is kept by what it was built from (a package's hash, the program's Zig),
  so the same release runs again without a build, until `bay clean --global`. A directory is built each time, as it may
  have changed.
- `bay clean` removes what bay can make again and says how much it was: the package's `.zig-cache/bay`; with `--global`,
  in its place, the caches of bay's data directory, the packages' unpacked copies among them; with `--zig` each
  installed Zig but those the package, its workspace and bay itself name. Never a record of an install, a release
  waiting for its push, a manifest, `zig-pkg` or Zig's own cache. Every bay holds a lock (`use.lock`), shared with the
  others, on both places while it runs, builds and all, and a clean takes it alone or is refused: waiting would hang a
  build whose own step cleans. A bay that starts meanwhile waits for the clean. A folder that is a link is refused too,
  as what it leads to may be anyone's.

## What a package allows: `.policy`

One field of the manifest says what the package lets in, each part checked by the command whose subject it is:

    .policy = .{
        .release_age = 7,
        .sources = .{ "https://github.com/owner", "https://codeberg.org/owner/repo" },
        .licenses = .{ "MIT", "Apache-2.0 WITH LLVM-exception" },
        .unlicensed = .{ .{ .package = "table", .reason = "public domain, says its README" } },
        .advisories = .{ .{ .id = "GHSA-xxxx-xxxx-xxxx", .reason = "bay never parses XML", .until = "2027-03-01" } },
    }

- It is the root's alone, as `.overrides` is: a dependency's policy is its own development's. Zig ignores it. A name in
  it bay does not know is refused, as a misspelt limit would limit nothing.
- `release_age`, in days, leaves out of every choice bay makes (`add` of a repository, `update`, `upgrade`, `outdated`)
  a release whose tag is younger. The age is the tag's own date, or the commit's for a light tag, as git records it: a
  date its author writes, so it holds against haste and not against a forger. A tag named by hand is taken as named, and
  what a manifest pins already is selected as ever.
- `sources` is held where a package is loaded, before a byte of it is fetched, whether or not it is here already, so the
  answer is no accident of a cache. An entry covers a URL at a whole step of its path: `https://github.com/owner` is not
  `https://github.com/owner-two`; a URL that could be read two ways (a `..`, an encoded separator, two `@`) is covered by
  none (`src/prefix.zig`). A mirror changes nothing here: the URL pinned is what is asked about.
- `licenses` is held by `bay licenses`, which then fails naming what is not allowed. An expression is allowed as SPDX
  reads it (`src/spdx.zig`): one side of an `OR`, both of an `AND`. A package whose licence bay cannot read is allowed by
  name, with a reason, never by the lack of a finding.
- `advisories` accepts one for this package, by either of its names (the GHSA's or the CVE's: they are one fault), with
  why and until when, both required: past its day `bay audit` fails on it again and says the acceptance ended. An
  accepted one is still said, and one that accepts nothing is named, so it can be removed.

## Reaching a network

`src/network.zig` is the one place that says how bay reaches one, for its own requests, the gits it runs and what it
hands Zig: whether at all, for how long, from where and as whom. Its settings are the environment's, as `BAY_JOBS` is,
since they are a machine's and no package's; children inherit them, so a member's bay and a step that runs bay keep to
them. A token alone is taken out of the environment of what is no bay: a build runs what its packages wrote.

- **Whether** (`--offline`, `BAY_OFFLINE`): a request, or a git that would read a remote, is refused by what it was for,
  at once. Zig has no such switch: where bay reaches a network differently than Zig would, the build is configured first
  with proxies nothing listens at in Zig's environment, bay brings what Zig then says it lacks (or, offline, names it),
  and the build itself runs in the environment it was given, needing nothing.
- **For how long** (`BAY_NETWORK_TIMEOUT`, seconds, 900): what one request, or one git, may take in all; a silence is
  given up at 60 s, or at the whole bound where that is less. A git that is still waiting after 10 s says for which
  remote and until when, and again each minute, since git says nothing itself; where nothing can run beside it, once and
  before it.
- **From where** (`BAY_MIRROR`, `<prefix>=<prefix>` pairs parted by spaces): a URL under the first is asked for under the
  second. The pin, its hash, its digest and its publisher's signature are what they were, and held as ever. Only http(s)
  is mirrored, git having its own `insteadOf`. Zig knows no mirror, so what bay could not bring under one is refused, and
  not left to Zig's fetch, which would ask the host the mirror stands for.
- **As whom** (`BAY_TOKEN_<HOST>`, the host's dots as `_` and its hyphens as `__`): one host's token, `user:password`
  for Basic or a bearer token as it is. It goes to that host over https, in a header: never in a URL, an argument, a
  message, a file or a cache's name. A redirect that stays at the host, its scheme and its port is followed with it,
  as curl and git do, and from the first that leaves them it is left behind for good. Zig is never given one: bay
  brings what needs it, or refuses. A git gets it as a header set for the one URL it asks, in its environment, and no
  other host's. git would take that header along to wherever it is redirected, so it follows no redirect: bay asks the
  host first where it has the repository, `/r.git` for `/r` or a new name, and gives git that URL. A host two of which
  could share a variable's name (a hyphen beside a dot, a number for a last label) has none. Plain http to the
  loopback is the one exception, for a server on the same machine.

## An SBOM: `bay sbom`

`bay sbom [--dev]` writes CycloneDX 1.6 as JSON, of what `bay licenses [--dev]` lists. CycloneDX rather than SPDX 2.3, as
bay can fill every field it writes: SPDX asks for the moment and a unique address of the document, which make two runs
differ, and for a download location in a grammar a Zig URL has no exact form in. The document has no serial number and no
timestamp, both optional, so one graph gives the same bytes tomorrow. Zig's package hash is no algorithm the format names,
so it is the property `bay:zig:hash`; a prebuilt's SHA-256 is a `hashes` entry. A licence bay read is an SPDX expression;
one it could not is left out, never guessed. A package two graphs build with others below it has one entry, with all it is
built with in either; one from a directory is named by its path from the package, so no machine's own path is in it.

## Seeing and checking

`bay tree` (`--why`, `--duplicates`), the package's graph and then each tool's; `--locked` refuses to change a manifest
(reading remotes is allowed); `bay outdated` reads newer tags; `bay vendor` puts the whole graph into `zig-pkg`, which
Zig reads before any network; `bay licenses [--dev]` lists the license each package's files state (an SPDX line, else
the wording). `.retracted` in a package's newest release names its bad versions, alone or as a range and with why, read as Go reads `retract`: `outdated`
reports one in use and `update` never moves to one; builds do not consult the network. With no advisory database for
Zig, `bay audit` reads each selected package's published security advisories from its repository's forge, matches them
against the version selected, in the package's graph and in each tool's, naming the tool that brings one, adds any
retracted version, and exits non-zero on a finding, or where a package's newest release could not be read, so CI can
gate on it.

## Releasing: `bay release`

Choosing a version, writing the changelog, tagging and re-pinning dependents is the package manager's job; the gate
(preflight) only verifies. So one command releases, and the commit tagged is the commit the gate saw whole. `bay
release` is the one writer of a `vX.Y.Z` tag, of its GitHub Release and of a dependent's pin onto a release; everything
else reads them, and `bay audit releases` checks that it was so.

- **The CHANGELOG is the input.** Every user-visible change adds a `- ` entry under `## [Unreleased]`, in one of
  `### Security`, `Breaking`, `Added`, `Changed`, `Deprecated`, `Removed`, `Fixed`, the order a release writes them
  in. Each repository's `.gitattributes` gives CHANGELOG.md git's `union` merge driver, so concurrent branches adding
  lines never conflict; bay orders the section at release. One reader of the format, bay's `changelog` module (std only), which preflight imports, so the
  checker reads what the writer writes.
- **A tool's pin is held as a runtime pin is**: at a version tag of its repository, at the commit the tag names, with the
  hash its URL holds, and never at a bare commit. A release and a train build the tool from that pin and move none, so a
  version commit that moves, adds or drops a tool is not the cut of its base. `bay pin` moves one, named in the
  CHANGELOG as what the package is developed with (`- Developed with checker 1.3.0.`), apart from what it ships.
- **The version** is the section's: Breaking and Removed are breaking (the minor below 1.0); from 1.0 Added and
  Deprecated move the minor; the rest the last number. An empty section releases nothing. preflight's gate checks the
  section against its API diff since the last tag, so a disagreement is a refusal, never a silent bump.
- **Steps.** Refuse a dirty tree, a branch behind its remote, a release to anything but the remote's default branch or
  the maintenance branch of the line the version is on (`line/0.8`, `line/2`: made from the line's last tag, it takes
  that line's patches only, and its release is tagged there and is not GitHub's latest), a push URL that is not SSH, a
  version already tagged, or a pin at no release. Write `## [X.Y.Z] - date` and `.version`, commit `Release vX.Y.Z`: the
  version commit.
- **The proof: the green runs of the head the release is cut from.** A package on github.com whose `ci/plan.json`
  has a `release` tier is proved by the runs of its base, the remote's default-branch head the release starts on: every
  job of its release tier, as the plan is at that commit, must have run green there, in any run. The plan is a
  versioned file (`src/plan.zig`) that preflight's `generate` writes with the workflow and its lint holds to it, so bay
  parses no workflow, and what it does not know it refuses: another `schema_version`, a name or a work that is not as
  the format says, a base with no plan, a release tier that names no job. A job is its `work`, one text for the same
  step, arguments and machine in whichever tier, so the ci tier's test job is the release tier's, and the release
  tier's source checks, at a higher bar, are not the ci tier's of that name; bay compares works and makes none. A
  tier's runs at that commit are found by the artifact the plan's `proof` names, uploaded once the tier's gate is green
  (`preflight-<tier>-<commit>`, kept 90 days), counted only where the run that made it is of the repository's own code
  (its `head_repository_id` is its `repository_id`, both given): GitHub lists beside them the artifacts of runs that
  another repository's pull request started, named as that code likes. They are then read for how they ended, through
  GitHub's API with the person's own login (`GITHUB_TOKEN`, else `gh auth token`; bay stores none), before anything is
  made; the green runs that hold the release jobs between them prove it (the ci run and the nightly run, where the
  nightly runs every release-only job, else the release run). A job no green run
  holds is named, with the tiers that would run it, what their runs show and the `gh workflow run` that dispatches
  them, and the release refused. No run is made for a release, as Go's and Rust's releases tag a commit their CI ran green; nothing
  on the Mac runs a full suite.
- **The version commit is its base cut** (`proof.notCut`): every file the same but the manifest's `.version`, the
  CHANGELOG's `[Unreleased]` section and the version's (the text outside them byte for byte the base's), the version
  its pages' install lines name (`page_lines.at`, which wrote them and reads them here), and any pin
  that moves, moved from a commit onto that commit cut, read the same way in that workspace member's own clone, every
  file naming the pin's URL, hash or commit naming the new ones (a nested manifest; the CI caller that names the
  preflight it pins). A file added, deleted or with its mode changed is refused. So a change not landed is refused
  (the branch put back): it lands first, as every change does, and its head's runs prove the release. Then the
  version commit is configured and built here (`bay fetch`, then its `check` step, or its install step where neither
  build has one).
- **The tag goes on the version commit.** An annotated tag, its message the version and a `Proved-by:` line for each
  of those runs, pushed atomically with the branch and read back with `git ls-remote`, and only then the local
  tag. A GitHub Release follows, its notes the CHANGELOG section and the runs, and for programs, binaries and
  `SHA256SUMS`. A package with no plan, or no release tier in it, is gated here
  instead, through its own `gate` step (the preflight its manifest pins: run, never linked, which would make bay judge
  every package with its own preflight and close a ring), here and on each machine in `machines.zon` (a name, the
  command that runs bay there, a directory), sent as a git bundle, all at once, each line of output named; then landed
  and tagged.
- **Git is the record of an interrupted release.** A version commit that fails its build or gate resets the branch. A
  version the CHANGELOG releases and no tag names is a release under way, its version commit landed or not: the next
  run takes it up at HEAD, proving that head and tagging it, never cutting the version again; a fix lands on it,
  its runs green there, with its line in the version's own section, and an entry under `[Unreleased]` meanwhile is
  refused. A release found on the remote is confirmed and tagged here. A commit checked green whose landing failed is
  recorded in bay's data directory and landed next time without a second check: only the same user can write the
  record, and that user can push with git anyway.
- **The train**, `bay --workspace release`: the workspace's members as one batch, each proved by its own gate and runs,
  whatever the others' are. Refused first: a member off its default branch or its line's maintenance branch, dirty or
  behind; then the batch is built once in the workspace at the commits it releases (the dry run's plan: each member
  resolved as its run on GitHub resolves it, with no workspace, its pins fetched as pinned and the batch members before
  it at their version commits, made on their heads, which a workspace member built from its tree would hide; each
  member's release commit made in a copy, pinned as the train pins it, and built in the member's Zig cache, members with
  nothing between them at once within the train's `--jobs`, each build given its share and its output written whole, in
  train order; one built before at the same inputs, its tree, the trees of the members it builds with, its Zig and bay,
  is not built again, until a train releases every member). In dependency order each member is pinned at the version
  commits of the batch members it depends on, as their tags will pin them (`?ref=vX.Y.Z#<commit>`: Zig fetches the
  commit and never reads the ref, so the pin fetches before the tag exists and is byte for byte the tag's pin after),
  tidied to the releases there are (one `### Changed` line, "Pins x 1.2.0 and y 0.3.1.", for the versions that moved),
  and its version commit landed; a member whose only change is development pins is checked and pushed untagged. Each
  member is proved before it is made, as one release is, and tagged at once, so the tags the members after it pin exist
  at exactly those commits. A failed member stops its dependents only; every other member goes on. Once the train is
  done, each member it moved on its default branch has its ci run dispatched there (preflight saves caches only from the
  default branch), paced to the account's runners. What a plan may ask is the repository's choice, in its
  `ci/plan.json`; what an account has is the person's, in `runners.zon` (`src/runners.zig`: its runners, its Macs, and
  what a batch keeps free for landings), so neither writes the other's numbers. A run goes only while what its plan
  holds at once, and one job more for the short ones the plan leaves out, fits beside the jobs the runs going still have
  queued or in progress. With no `runners.zon` there is no count to hold it to, and dispatching all at once would queue
  jobs GitHub later cancels unrun: each run waits until those before it list their jobs and none is queued. One train at
  a time on the machine takes the `release_queue` lock.
- **A held train**, `bay --workspace release --no-push`: the batch made and checked, and none of it out until someone
  says so. Each version commit stays on its local branch, and the record its check leaves in bay's data directory has a
  second line, the hash Zig gives its package. The member after it pins the version's tag, that commit and that hash,
  byte for byte the pin the tag will make, though no remote could give it: bay writes the commit's tree into Zig's
  global cache from the member's own clone. The cache is only a copy, so each train puts back what is missing there and
  holds it to the recorded hash. The train that lands the batch checks none of it again: the runs of each base are read
  then, and each member is pushed, tagged and its record dropped in its turn, once its tag is out. Before the first push
  the batch is read whole, as one refused halfway would leave half of it out: each recorded commit is its branch's head
  or below it, and each pin on a member's version that no tag names is that member's record, commit and hash. So
  another clone, which holds no record, lands none of it. A version is dated the day it was cut; one of another day is
  named and goes out as it is, as only whoever releases can say whether it matters. A member changed meanwhile is
  checked at its new head, its record replaced, and the members after it re-pinned on top of their version commits;
  nothing is reset. Development pins alone wait as a commit, and the closing pass is the landing train's, as its pins
  name tags. A held version is a pin's only inside such a train: a tool's pin, which no train moves and which is no
  edge of its order, is refused on one, and so is a member that a machine in `machines.zon` would gate as well, which
  could not fetch what it pins.
- **One package onto one release**, `bay pin <dependency> <version>`: pinned at the tag and tidied, the re-pin named
  and committed as the train does, then released when the section held entries before it; a re-pin alone is checked
  and pushed untagged, its entry waiting for the next release. A package whose releases GitHub's runs prove is pushed
  untagged whatever waits: no run has seen the moved pin, so `bay release` follows once that head's are green. The
  refusals of a release come first.
- **The audit**, `bay audit releases`: every `v*` tag of the package's repository on GitHub, from the first release
  proved there on, must be an annotated tag whose `Proved-by` lines name runs of one commit, the tagged one or in
  its history, each of the repository's own code, green and holding its tier's proof, that between them ran every job of
  the release tier as the plan is at that commit, with a GitHub Release whose notes name the runs. Each tag that falls
  short is named with what it lacks, and the run fails; the tags before that first release are named once, as history. A
  tag cut from a head with no plan is held to all but its jobs and artifacts, which nothing there says how to read, and
  is named once as such, and so is one a run of which GitHub no longer holds. A proof is read by its name, so one
  GitHub let expire counts.
- `--dry-run` prints the version, the section and the plan, and writes nothing. A train's reads each member's proof
  on GitHub too, and fails where a member's turn would refuse it: its base's runs, and that each pin it moves moves
  onto the commit it was at, cut.

## Prebuilt pins

Runtimes and tools that ship only as archives Zig's fetch refuses are pinned as Zig itself is: by URL and digest,
checked against what the publisher signs.

- **One entry in `.dependencies` or `.dev_dependencies`**, with bay's fields beside Zig's: `.url =
  "bay+https://…"`, `.hash` (Zig's hash of the unpacked tree, checked at every build), `.sha256` and `.size` (the
  archive's bytes, checked before anything is unpacked; the download stops past `.size`), `.publisher` and
  `.license`. The build reaches it by name, `b.lazyDependency(...)`, with no bay code in `build.zig`; Zig ignores the
  unknown fields, so plain `zig build` and bay read one entry. Zig fetches no `bay+` scheme, so a plain build that
  needs the pin stops at its line and never runs without it. Plain `bay+http` is allowed only to a loopback address
  written as a number.
- **`.publisher` is required**, from a closed set bay checks: `.minisign` (key; the signature at URL + `.minisig`,
  its trusted comment naming the file), `.openpgp` (a key file the package ships; a v4 detached signature at URL +
  `.sig`, RSA PKCS#1 v1.5 or Ed25519 over SHA-256 or SHA-512; no keyring), `.nuget` (the SHA-512 `packageHash` from
  nuget.org's catalog, a document apart from the blob: nuget.org's word over TLS, so it catches a swapped mirror, not
  nuget.org itself; with `.root` and `.root_sha256` it also checks the author's signature, chained to that root,
  through cloak's `cloak-nuget-check`, built from the cloak bay pins, so bay carries no CMS or trust store), or
  `.none`, written by hand so the choice shows. A `.nuget` pin outside nuget.org is refused until a pin can name its
  feed's index.
- **OpenPGP is checked in bay; NuGet's author signature is not.** An `.openpgp` pin's check is one detached
  signature against the one key the pin names, through std's own RSA, Ed25519 and SHA-2 (SHA-1 only for the v4
  fingerprint), with no keyring and no trust store, so it stays in `openpgp.zig`. A NuGet author signature is CMS
  chained to a root through a certificate store, which is cloak's, so it goes to cloak's tool. That keeps cloak out of
  the toolchain's closure: bay does not depend on cloak, whose tool is built only for a `.nuget` pin that names a root.
- **One pin, one archive.** A runtime that needs three archives is three pins, and the consumer's build that knows
  the layout puts them together.
- **Formats are told by the bytes**, never the URL or Content-Type: zip (stored, deflate, zip64), and a tar in gzip or
  zstd. xz and bzip2 are refused by name. A zstd frame is decoded at the window it declares, refused above 128 MiB (the
  reference decoder's default limit), with no override.
- **The tree is the one Zig's fetch would make**, so a pin hashes alike everywhere: a single top directory stripped,
  empty directories dropped, executable bits from file headers. Every entry name is checked before anything is
  written (relative, no `..`, no drive or UNC prefix, no backslash, NUL, `:` or reserved name, no two names equal under
  case folding). A link inside the tree is kept as Zig keeps it, and refused by name on a host that cannot make links;
  a link out of the tree, by its target's names or through the links on them, is refused. The unpack stops past the
  size the hash records.
- **A release takes a prebuilt's pin as fixed**, by its SHA-256, wherever its URL is, and reads the archive from that URL
  again, whatever bay keeps, to hold it to the whole pin: its digest, its publisher and the hash of its tree.
- **Kept by digest** in `<data>/prebuilt/<sha256>`, written under another name behind a lock and synced before it is
  given that one, as a NuGet root is; bay puts the tree in Zig's cache itself (`src/zig_store.zig`), so a cleared cache
  refills from the archive with no network.
- **Fetched only when a build needs it.** A non-lazy prebuilt is brought before `zig build`. For a lazy one Zig lacks,
  bay first runs the same build with `-l`, reads the `info: fetching lazy dependency <hash>` lines configure prints
  for what it needs, fetches those, again while the build with them asks for another, then builds. The steps of a build
  are listed the same way. The line is Zig's text, not an interface: if it changes the probe finds
  nothing and the build stops at the pin's line, never runs without it, and bay's test of the probe quotes the exact
  text on the Zig bay builds with. `bay fetch` brings every prebuilt; `bay vendor` includes their trees.
- A prebuilt has no manifest, so selection does not read it.

## Rules

- bay is a toolchain package: its runtime closure is std and the packages it is built on (aegis, airlock, almanac,
  ensign, hold, strand, warp), never cloak or anything above them; what needs more (a CMS check) is a separate tool bay runs.
- bay writes only its own package's files, its `.zig-cache/bay`, the project's `zig-pkg`, where it replaces nothing,
  Zig's cache, bay's data directory and, for an install, its prefix; everything in the data directory is a cache, safe
  to delete, except the record of a gated release waiting for its push and `installed.zon`, what each install put where.
