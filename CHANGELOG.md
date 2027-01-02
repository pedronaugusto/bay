# Changelog

## [Unreleased]

## [0.7.1] - 2027-01-02

### Changed

- **For who comes from 0.7.0:** bay no longer keeps a copy of each package on the machine, nor fills a project's `zig-pkg`
  with clones of it. Zig unpacks each project's packages again, as up to 0.6.0, since a project's first build took longer
  with the clones. The copies 0.7.0 kept, in `packages` in bay's data directory, are still there: nothing reads them or
  removes them by itself. `bay clean --global` takes them away and says how much they held. Projects need no change, nor
  do programs that use bay's modules.

### Fixed

- A stop sent to bay alone (SIGTERM, SIGHUP or SIGINT) reaches the build it runs and what that started; bay waits for them
  and ends as they did, by the same signal or with the exit code of a program that answered it. A signal bay was started
  to ignore stays ignored. On Windows what bay runs ends with bay. Should the system take this from bay while it runs, bay
  says "a stop sent to bay no longer reaches what it runs", and why.
- A word that is neither a command nor a step is answered with the package's steps.

## [0.7.0] - 2027-01-02

### Added

- Each package is unpacked once on a machine whose file system makes copy-on-write clones: bay keeps one copy in its data
  directory, made from Zig's archive of the package, and fills every project's `zig-pkg`, and the folder bay reads
  packages from, with clones of it, each hashed before anything reads it. The files are the project's own to edit, and
  what is in a `zig-pkg` already is left as it is. The clones were run on macOS, on APFS. On Linux bay asks the file
  system for one, and where it gets none, there or elsewhere, each package is unpacked in the project as before.
- A package's copy that filled no project for 14 days is removed when bay adds another, and `bay clean --global` removes
  them all, named with their size.
- `bay new` writes a `.gitignore` with `.zig-cache/`, `zig-out/` and `zig-pkg/`, so a first `git add` takes none of them,
  and `bay init` writes it where there is none.

### Changed

- An entry bay keeps in Zig's package store is compressed by warp, which the `zig_store` module now imports beside aegis,
  airlock and hold. The archive's bytes differ from before; the files in it and the package's hash do not.
- Developed on preflight 0.29.0.

## [0.6.0] - 2027-01-01

### Breaking

- bay is on strand 0.21 and ensign 0.7: a program that uses either beside bay's modules moves to it. Migration: pin the
  same in its manifest.

### Added

- `.retracted` takes a range and a reason: `"0.4.0 - 0.4.3: a write past 4 GiB is lost"`. `bay outdated` and `bay audit`
  say the reason, in their JSON too. A bay up to 0.5.5 passes over such an entry, so a version that every bay is to
  avoid is also listed alone. `bay release` refuses an entry that is no version, range or either with a reason.

### Changed

- The `zig_store` module takes hold, whose tar writer writes what it keeps. Nothing changes for a build that has the module
  from bay's own.
- Pins ensign 0.7.0, strand 0.21.0 and hold 0.6.1; developed on preflight 0.28.1.

## [0.5.5] - 2026-12-29

### Added

- `--offline`, or `BAY_OFFLINE=1`, for any command: no network is reached, by bay, by the gits it runs or by the Zig that
  configures a build. What is not on this machine is named, each package of it, before anything is built.
- `--json`, for `list`, `tree`, `outdated`, `licenses` and `audit`: the result as one JSON document on a line of standard
  output, its form numbered. Any other command refuses it.
- `.policy` in a package's build.zig.zon says what it lets in. Its `.advisories` are those `bay audit` lets pass, each
  by its GHSA or CVE id with a reason and the last day it holds. With its `.release_age`, in days, no younger release is
  chosen by `add`, `update`, `upgrade` or `outdated`.
- `bay clean` removes the package's `.zig-cache/bay` and says how much it was. `--global` empties the caches bay keeps for
  every package, `--zig` removes the Zigs it installed that nothing here names, `--dry-run` only counts. The list of
  installs, a release waiting for its push and Zig's own cache stay. It is refused while another bay is at work with what
  it would remove, and removes nothing through a link.
- `bay --package <name> <command>`, `-p`, runs a command in the members of the workspace it names, and `bay --workspace
  --exclude <name> <command>` in all but those. A name no member has is refused before any runs.
- `bay exec <url or directory> [arguments]` builds a package's program and runs it, installing nothing. A release is built
  once and kept until `bay clean --global`.
- `bay sbom [--dev]` writes what a build contains as a software bill of materials, CycloneDX 1.6 in JSON.
- `.policy`'s `.sources` names the only places a package may be pinned from, direct or a dependency's; any other is refused
  before it is fetched.
- `.policy`'s `.licenses` names the licenses `bay licenses` takes, and it exits non-zero naming each package under another.
  `.unlicensed` allows, by name with a reason, a package whose license bay cannot read.
- `BAY_TOKEN_<HOST>` holds the token of a host whose packages are private, for repositories, archives and prebuilts over
  https. It is sent to that host alone, through redirects that stay at it and no further, and it is in no file, no message,
  no argument and no build's environment.
- `BAY_MIRROR`, pairs of `<prefix>=<prefix>`, has bay ask a mirror for what lies under a URL. Pins, hashes and signatures
  stay what they are.
- `BAY_NETWORK_TIMEOUT`, in seconds, bounds what one request, one git run against a remote or one of Zig's fetches may
  take in all: 15 minutes unless it is set. Silence is given up at a minute, or at the bound where that is less.
- While a git runs against a remote, bay says after ten seconds, and each minute from then on, for which remote it waits
  and when it gives up. Where nothing can run beside the git, it says so once, before it.

### Changed

- `clean`, `exec` and `sbom` are commands of bay's: a step of one of those names in a package's build is run with
  `bay build <step>` or `bay dev <step>`.
- A URL in what bay writes to stderr, and in what it passes on from the programs it runs, is written without the user and
  password before its host.
- `bay vendor` brings a package with no manifest itself, each try of it bounded as bay's other requests are.
- A dependency's `.hash` is one Zig writes: at most 110 characters of letters, digits, `-`, `_`, `+` and `.`. Its name and
  its `.path`, a member of `bay.work`, a file of a git package or a prebuilt archive, and a package's own name are ones
  the system can hold: no name in a path past 255 UTF-16 units, no path past 4,096, and on Windows only what it takes in a
  file's name, a drive only with its root (`C:/lib`, not `C:lib`). A link's target is at most 4,091 units, and a Zig
  version 128 characters. Any other is refused where it is read, by name.
- `bay completions` writes the script for Elvish and Nushell too, and bay's help shows its headings and names in colour on a
  terminal that has any, where `NO_COLOR` is not set.
- Pins aegis 0.7.0, airlock 0.11.0, almanac 0.3.0, ensign 0.6.0, hold 0.5.0, strand 0.19.0 and warp 0.8.0.

### Fixed

- `bay licenses` writes a package's licenses with a choice among them in parentheses, `(MIT OR Apache-2.0) AND ISC`.
- `bay install` brings the prebuilts its package's build takes, a lazy one where the build asks for it, as every other
  build does.
- A package with a link whose target holds a name longer than a file system's names may be is unpacked and copied with
  that link as it is, one to nothing.
- On Windows a package, a toolchain or a build just written is given its place once a scanner lets its files go, within
  two seconds.
- A prebuilt archive with a name Windows reads as a device is refused for all of them: `CONIN$`, `CONOUT$`, `COM0`,
  `LPT0`, the ports by a superscript digit, and any with spaces before its extension (`NUL .txt`) among them.
- The file a git writes for bay while it reads a remote, `heard-…` in bay's data directory, is removed however that git
  ends, and one that cannot be removed is named.

## [0.5.4] - 2026-12-27

### Changed

- Pins warp 0.7.0 and hold 0.3.1.

## [0.5.3] - 2026-12-27

### Fixed

- What bay prints is added to a file it is appended to, where it was written over the file's start: completions, man
  pages, help.

## [0.5.2] - 2026-12-27

### Added

- `bay release` keeps a package's install lines: every `<repository>#v<version>` of its own repository in the README.md
  beside its manifest and in each `.md` file below `docs/` there names the version it releases, in the version commit, a
  dry run's copy and a train's plan. The commit is still its base cut on GitHub with that change and no other in a page.
- `bay --workspace release --no-push` holds a whole train: every version commit is made, checked and left on its local
  branch, each member pinned at the version commits held before it, and nothing is pushed. The next `bay --workspace
  release` lands and tags them in order and checks none again. Before the first push it looks at the whole batch and
  stops where a member was cut again or a pin names something else than what is held, and it names each version dated
  another day than today. Held again after a change, only the changed member and those after it are checked again.

### Changed

- Every name a module exports has a doc comment.
- The nightly runs the releases on Windows in a job of their own, which the installs, prebuilts and workspaces held
  beside theirs, and Windows on ARM in one job. A plan of more than 19 jobs at once is refused (`at_most`).
- The end-to-end tests of trains run as three programs: two at once in `bay test-trains`, and those of what a train
  builds in `bay test-train-builds`. One after another they outlasted the nightly's Windows job.

### Fixed

- `bay release` compares a version with the release below it in the CHANGELOG. It read the one before from the
  `[Unreleased]` link, which a version cut by hand leaves where it was, so the next one's link took in both. Each release
  cut by hand without a link gets one in the same commit; a list that starts at a later release keeps its start.
- A lock another bay holds is reported as out of memory where there is none to read who holds it. It was reported as held
  by one that says nothing of itself.

## [0.5.1] - 2026-12-26

### Changed

- A package pinned at a commit (`git+https://…#<commit>`) is fetched with git where there is one, and an archive by bay
  itself, each held to its pin's hash. Zig fetches it where there is no git, or where the server gives git no commit by
  its id; one that hashes to something else is left to Zig, which refuses it, and bay says what it hashed to.
  The packages of a graph are fetched up to eight at once.
- `bay add` and `bay install` of a `git+https://` URL read it with git too, and record the same URL and hash as before.
- The nightly's thread check runs the tests that start threads, or a bay that does: the units, the releases, the
  trains, the prebuilts, and of the other end-to-end tests those that run a workspace's members at once or answer bay
  from a server. `bay test-threads` runs them. The tests it leaves out have one thread in every process.
  The bay those tests start is checked with them, its own source included, and a race in it fails the test whatever
  its command was to end as.
- The nightly's end-to-end jobs are by subject: installs, prebuilts and workspaces (`bay test-installs`), releases with
  the trains that are stopped or met by another (`bay test-releases`), the other trains (`bay test-trains`) and a train's
  plans (`bay test-plans`). Linux and Windows run them all, macOS the first two.

### Fixed

- A fetch whose connection goes silent is given up after 60 seconds and tried again, four tries in all, and the error
  names the package, the host and what was waited for. It waited up to 15 minutes, longer than a hosted job may run.
  What still arrives, however slowly, keeps its 15 minutes. This holds for what bay downloads (archives, prebuilts,
  Zig, a run's artifacts) and for what it reads with git over https, or over ssh where you name no ssh of your own;
  `GIT_HTTP_LOW_SPEED_LIMIT` and `GIT_HTTP_LOW_SPEED_TIME` set another limit for git. A push is never repeated for it.
  A package whose host's name is not found, as with no network, has two tries, a second apart, and the error says so.
  bay says why it asks again before it waits, a git remote as well.
  A lazy package only the build's configuration asks for is still Zig's to fetch, and waits as Zig does.
- `bay release` and a train leave a `site.json` of another version off the release, and say at the end that they did,
  naming both versions; `bay release --dry-run` says it before anything is made. It was attached, so a site read the
  release as the version before.

## [0.5.0] - 2026-12-25

### Breaking

- `bay release` and a train take a development pin at a release alone, as they take a runtime pin, whatever the package:
  one of preflight or shakedown at a commit is refused too, by name. Between releases a development pin may still name a
  commit.
- A train reads no `"policy"` in its members' `ci/preflight.json`: members that name none, or different ones, are released
  together, each proved by its own gate and runs.
- `HEAVY_CORES` is not read: `BAY_JOBS`, or `--jobs`, says how many jobs a train's builds share.
- `bay release`, a train and `bay audit releases` read a package's tiers from its `ci/plan.json`, which preflight 0.25's
  `generate` writes, and nothing of its `ci.yml`. A package on GitHub is proved by its runs there where that plan has a
  release tier, the default branch's head holding one too; one with no plan is gated here, which `bay release` says.
  Generate the plan and land it before the next release. The audit names once the tags cut from a head with no plan, as
  ones whose jobs it does not read, and holds them to the rest.
- The counts of one GitHub plan (20 jobs at once, 5 on macOS, 6 and 2 of them kept for landings) are not built in: name
  the account's runners in `runners.zon`. With no such file a train dispatches each member's ci run once the jobs of
  those before it have started.

### Added

- `runners.zon`, beside `machines.zon` in bay's configuration directory: the runners the GitHub account has at once and
  what a batch keeps free, `.{ .jobs = 20, .macos = 5, .keep = .{ .jobs = 6, .macos = 2 } }`. One bay cannot read is
  refused before a train moves anything.
- Any CI that writes a `ci/plan.json` can prove a release: the format is versioned, and preflight's docs/plan.md
  describes it. A plan of another `schema_version` is refused, naming it and the one bay reads.
- `BAY_JOBS` is what `--jobs` is for `bay --workspace <command>` and a train where it is not given, in place of one per
  CPU. A value that is no count is refused, naming the variable. Another count builds nothing of a train again.

### Changed

- Pins aegis 0.6.0, ensign 0.5.0, airlock 0.9.0, hold 0.3.0, warp 0.6.0, strand 0.18.0 and almanac 0.2.0.
- A release's `### Security` entries come first in its section, before `### Breaking`. They came last.

### Fixed

- `bay release`, a train and `bay pin` take a package that pins a prebuilt (`bay+https://…`): its archive is downloaded
  again and held to its digest, its publisher and its hash. Each stopped at `UnsupportedUriScheme`, or refused an
  archive of a GitHub release as one it could not read.
- `bay install` of a directory builds with the packages its path dependencies and its `.overrides` name outside it, as
  they are when it runs: they were looked for beside the copy it is built in, so the build failed, took an older copy
  bay had left there, or built with the pin in place of the override. The copy goes once the install is done.
- `bay install --update` moves an install made at a release to the newest one on its line, as `bay update` moves a pin: it
  built the same tag again and said it was installed.
- Two bays that fetch in one package at once (`bay audit` beside `bay outdated`, two `bay add`s) take turns: each could
  record the package the other had brought.
- The README installs bay from the program a release carries, checked against its SHA256SUMS, and says what bay leaves
  out, where it is tested and how: it told only of a build from source, with an old tag.
- The copy a dry run and a train build in holds the files git tracks or would add, and none it ignores: `bay tidy
  --dry-run` failed on Windows with `PermissionDenied` where an ignored folder held links to directories, and copied
  every ignored file. A package in a folder git ignores is copied whole.
- Two development builds of one package at once each read its development root whole: one could rewrite it as the other's
  Zig read it, which failed on half a manifest.
- A file of a member or of a tool at a path that is made executable is so in the copy a build is made from: only a change
  of its contents made the copy again, so a build that ran it kept failing.
- The Zig bay installs is held to the name Zig signs for the version and system asked for: the signature was held to the
  file the download index named, so an index naming another of Zig's builds had it installed as the one asked for.
- `ZIG`, and the zig an entry of `PATH` holds, may be a path from here: bay ran it so in other directories, and the first
  package to fetch failed.
- `bay audit releases` in a shallow clone that lacks the head a release was cut from says that, and how to bring it: it
  reported the head as one with no `ci/plan.json`, and as no part of the release's history.
- `bay add` and `bay install` of a repository's URL are refused where its newest release is listed and cannot be
  fetched: one failed fetch pinned or built the unreleased head of its default branch.
- A train that warms its members' caches ends where GitHub stops answering it (a token revoked, an outage): a run it
  can read nothing of in forty looks is left to end by itself, where the train looked again for good, and every other
  train on the machine waited behind it.
- `bay release` and the train go on from a version tagged `1.2.0` as from one tagged `v1.2.0`, and `bay pin` finds a
  dependency's version under either: a package tagged with no `v` was taken for a release under way, and its released
  version could be tagged again at another commit.
- `bay --workspace release --dry-run` fails for a member whose turn would be refused on what GitHub proves of it: its
  base's runs not green, or a pin of another member at a commit that member's release is not cut from. It said every
  member was proved there and read none of it, so the train released some before it refused the rest.
- A package Zig fetches for bay is tried again when its connection goes silent, after one minute and after three: it
  was waited on for fifteen, longer than many CI jobs may run, and then failed.
- `bay --workspace release --dry-run` is refused while a train runs in the workspace, as a second train is: it emptied
  the copies the running one was building its release commits in.
- `bay licenses` names every license one file holds, not the first bay looks for, and knows the BSD licenses by their
  clauses however the third is worded, with BSD-4-Clause and NCSA beside them: a file with Apache's text and MIT's was
  listed as Apache-2.0, and an older BSD-3-Clause as BSD-2-Clause.
- `bay tree --why` finds a package with no manifest by the name `bay tree` shows it under, and says when the package
  builds with nothing of the name given: it printed nothing for either.
- `bay --workspace update`, `upgrade` and `remove` of a name act in the members that pin it, and refuse one none of them
  pins before any member runs: the first member that did not pin it failed, and those that ship it were skipped. A run
  that stops says that the members it had written are not tidied.
- Two commands that write a package's pins at once (`bay add` in two terminals) take turns, so both pins are written:
  each wrote the manifest it had read with its own change, and one was lost.
- Two projects that each check a NuGet package with a cloak of their own checkout build it in turn and each run their
  own: they built at once into one folder, under one name.
- `--locked` refuses `bay pin`, `bay release`, `bay init` and `bay new`, which write a manifest whatever it holds, but for
  a dry run: they ignored it.
- A prebuilt pinned with a `.size` past 4 GiB is refused by name before anything is downloaded; the largest one a pin
  can write stopped bay with an integer overflow.
- An empty or relative `XDG_DATA_HOME` or `XDG_CONFIG_HOME` is passed over for the default under the home, as the XDG
  specification says: bay kept its data in a `bay` folder of whichever directory it ran in.
- A train's plan starts each member as soon as the ones it needs have ended: it also waited for every member listed
  before it to write its output, so one slow build held back members that did not need it.
- `bay upgrade` moves no pin back: an upstream with no manifest goes to the newest tag named as its own is, as `bay
  outdated` compares them (`v1.15` to `v1.16`, where it went to an older `v1.1.1`), and a pin at a commit that holds the
  newest release stays, and is said to.
- A tag pinned by its whole ref (`?ref=refs/tags/v1.15`) is read as the tag it is by `bay outdated`, `bay update` and
  `bay audit`: `outdated` said its package was at its newest release.
- `bay audit` reads the advisories of a GitHub package pinned over SSH (`git+ssh://git@github.com/…`), as a private
  repository's is: it named it as one it could not read.
- One content of a package pinned at a release's tag, at another commit of the same files and as an archive is selected
  and checked as all of them, so a graph is accepted or refused whatever order its packages are listed in: the way read
  first stood for the others, and a release pinned on another line could go unsaid.
- A GitHub Release finished by another run has a SHA256SUMS of the programs it holds: one uploaded before, whose bytes
  are not the ones built again, is replaced while the sums are not out, where the sums named the new build's.
- `bay pin` of a package whose releases GitHub's runs prove pushes the re-pin with no tag and says that `bay release`
  follows once its runs are green: with entries waiting it was refused at the end, its commit left on the branch.
- `bay audit releases` reads the proof of a run whose artifacts GitHub let expire, 90 days on, by its name, and names a
  tag once where GitHub no longer holds a run it names: each release that old was said to be none bay made.
- `bay install --force` replaces a file another install put in place, as its help says, and that install no longer
  counts it as its own: it was refused all the same.
- An install that stops while it puts its files in place leaves a record of each, so `bay uninstall` removes them and the
  next install does not take them for the person's.
- `bay install --update <name>` refuses a name that is not installed, before it builds any: it did nothing and exited 0.
- `bay install --update` replaces no file bay did not install, as an install without `--force` does not: a program the
  package's build came to install overwrote a file of the person's by that name, which `bay uninstall` then deleted.
- `bay audit` reads the advisories of a package whose repository was renamed or moved to another owner since it was
  pinned, and a release goes on where the package's own was: bay asks GitHub's API again where it says the repository is
  now, on the API alone, so the token goes nowhere else. The first answer ended the command with `answered 301`.
- A batch counts a run that starts while bay looks at what the account has going, and finds the account's repositories
  where the remote writes the owner in another case than GitHub does. Both were left out, and more jobs were
  dispatched than the runners had free.
- A `build.zig.zon` with a float std's reader does not take (`0x.p1`, `0.0_05e94`), or nested deeper than the stack, no
  longer stops bay, a fetched package's among them. bay reads a manifest as Zig does, from its syntax tree: a field it does
  not read is parsed and held to nothing more, one it reads is refused where it is given twice, and so is a manifest nested
  more than 128 deep.
- A prebuilt's archive and a NuGet root are on the disk before they are kept by their digest: each was renamed unsynced,
  and a machine that lost power could keep an empty file under it. Two bays that fetch one root at once each write a file
  of their own.
- A run that warms a member's caches and never lists a job, as one GitHub refused to start, is let go after 40 looks, and
  said: the train waited on it for good where its plan left no room for the next.

## [0.4.3] - 2026-12-24

### Fixed

- `bay release`, a train and its plan take a tag of any name beside the exact commit of an upstream that is no Zig
  package (`?ref=v1.15#<commit>`, or `?ref=refs/tags/v1.15#<commit>`), where its repository has that tag at that
  commit; only a version of three numbers passed before. The refusal says what else the name is: a branch, a tag at
  another commit, no tag, or a branch and a tag at two commits. The last is refused of a version's tag too, and
  `bay audit` finds it.

## [0.4.2] - 2026-12-23

### Added

- `.tools` in `build.zig.zon`, beside `.dependencies` and `.dev_dependencies`: the programs and build helpers the
  development build runs, each resolved in a graph of its own, as `bay install` resolves it. Nothing the package pins
  reaches a tool and nothing a tool pins moves or refuses a pin of the package, so a tool may ship an
  older line of the package, or of what the package depends on. `dev` reaches a tool as it reaches a dev dependency, by
  `tools.<name>` and `b.dependency`. The package's own build never reads the list.
- An older bay does not read `.tools`: the development build of a package that has one stops there at `tools.<name>`, as
  a name `tools` does not have. Update bay first.
- `bay add --tool <url>` pins a tool, and moves there a name in `.dev_dependencies`; `bay remove --tool <name>` removes
  one. `bay update`, `upgrade`, `outdated` and `list` take tools as they take any pin, and `bay tidy` moves none.
- `bay tree` shows each tool's graph in a section of its own, `bay audit` checks them and names the tool that brings a
  finding, `bay licenses --dev` lists their packages, and `bay fetch` and `bay vendor` bring them.
- In a workspace a tool that is a member is built from its tree, on the members' trees; one that is no member is built as
  it was released. A member waits for no other that is only its tool.
- `bay release` holds a tool's pin to a version tag, at the commit and the hash it has there, never to a bare commit. A
  release and a train build every tool from its pin and move none; `bay pin <tool> <version>` moves one, named in the
  CHANGELOG as `- Developed with <tool> <version>.`

### Fixed

- An artifact proves a release only where the run that made it is of the repository's own code: `bay release` counts no
  other for a tier and refuses a `release-<file>` of another, and `bay audit releases` names a tag whose run is not.
- `bay outdated` names a package whose repository or newest release could not be read among those it did not check, and `bay audit` names it and fails, as what it retracts is not known; `bay add` and `bay install` of a repository's URL whose tags could not be listed are refused. Each took a repository that could not be read for one with no release: nothing was retracted, everything was at its newest, and the default branch was fetched.
- `bay audit` reads an advisory's range whose versions leave numbers out (`< 1.2`, `<= 2.13`), a missing one 0, and reports an advisory whose range it cannot read (`1.x`) as a finding, with the range, going on to the packages after it: either ended the run with `error: InvalidRange`, naming no package.
- `bay audit` reads what a package pinned by a GitHub archive URL retracts from the repository the archive comes from, as `bay outdated` does, and names each package whose URL names no repository as one whose retractions it did not read: it checked neither, and said no retraction held.
- bay run from a git hook, an alias or `git rebase --exec` works in its own repositories: every git it runs is without the variables that name the repository the outer git is in (`GIT_DIR`, `GIT_INDEX_FILE` and the like), and one in a repository of bay's own never looks for another above it. A pin's history was fetched into the hook's repository, or the fetch failed as in no repository.
- `bay release` run again deletes a file of the GitHub Release whose upload was cut off and sends it whole: GitHub lists it by name, so it was taken for one already there, and the release was finished with a file no one could download.
- Installs that run at once, as `bay --workspace install` runs its members, are each recorded: an install reads what is installed again once its build is done and holds it until it has written its own, and waits for another that builds the same name or fetches. The last one done wrote the list as it was before the others, so `bay uninstall` did not know them.
- `bay install` puts the links a build installs in the prefix, a versioned library's `libfoo.so.1` and `libfoo.so` among them, and `bay uninstall` removes them; a link to where the build ran is refused by name. Only files were installed, so a program that loads the library by such a name did not start.
- `bay licenses` lists each line of a package whose lines coexist (`.coexist`), and two packages of one name, each with its license and what it ships with: it listed one of them, and left out what only the other depends on.
- `bay licenses` and `bay tree` leave out what a workspace's member is only developed with where a package ships with that member: no build of the package contains it, and it was listed as shipped.
- A `git+ssh` or `git+file` URL whose ref is a whole one (`#refs/tags/v1.0.0`) is pinned at the commit an annotated tag names: the pin held the tag object's id, which Zig refuses as no commit.
- A package fetched with git whose commit holds two paths this machine's disk takes for one (`Makefile` and `makefile` on macOS and Windows) is refused, naming one: it was written with one of them missing, and pinned at a hash no other machine gives it.
- A prebuilt's archive is refused where a link in it leads out of its tree through another of its links, as one whose own target leaves the tree is.
- `bay release` refuses a tree with files git does not hold whatever `status.showUntrackedFiles` says: with it set to `no` they were not seen, and went into the version commit.
- A train (`bay --workspace release`) never undoes a change it did not make: a member whose tree changed since the train began is refused and left as it is, and one whose turn fails goes back to where it began with every other change in its tree kept. Both were put back with `git reset --hard` and `git clean`, so files edited or added in a member while the train ran were deleted. Where bay stops before it commits what it wrote, what the changed files held is kept as a git tree it names; `bay pin` does so too.
- A release whose version commit could not be made (`bay tidy` failing, a commit hook or a signature refusing it) leaves the tree as it was, and so does a train's closing re-pin: the CHANGELOG stayed cut and the manifest at the new version, and the next `bay release` refused the tree for changes it had made itself.
- A train's member whose version commit the remote took, but could not be read back from (a network that dropped, an ssh refused), keeps that commit, said to be on the remote, and the next train tags it: it was said that nothing of it had landed, and the member was put back behind its remote, which the next train refused.
- `bay release` names git's own error where the remote's default branch could not be read (a refused key, no network): it took the branch to be `main`, and refused a release from `master` as one to another branch.
- `bay release --dry-run`, a train and `bay tidy --dry-run` build a package that holds a symbolic link: the copy they build in is a clone with the package's files laid over it, and a link already there ended them with `error: PathAlreadyExists`. The copy holds the files as they stand and no others, so one deleted since the commit is not in it.
- `bay <step>`, `bay tidy`'s `generate` and `bay vendor` bring the prebuilts a build takes before they list its steps, as `bay build` does: on a fresh clone of a package with a prebuilt in `.dependencies` each stopped at Zig's `unsupported URL scheme` until something else had brought it.
- A build that asks for one lazy prebuilt only once it has another is given both in one run: the second was not brought, and the build stopped at its URL until run again.
- On Windows a NuGet pin with a root is added and fetched: the program that checks its author's signature is looked for as `cloak-nuget-check.exe`, the name Zig installs it under there.
- A pin that moves keeps `build.zig.zon` as it is laid out, its comments too: only its URL and hash are written, as a release writes only the version. A pin was written again whole and the file formatted, which lost a comment inside the entry, and a train refused the release commit of a member whose manifest was not laid out as `zig fmt` lays it.
- `bay tidy` gives a nested manifest the package's pin of a prebuilt whole, its SHA-256, size, publisher and licence with its URL and hash: the pin was left with the last two alone, which bay then refused to read. A pin whose OpenPGP key file the nested manifest cannot name stays as it is, said.
- In a workspace, a pin of a member at an archive's URL stays as it is, and `bay tidy`, `add`, `update`, `upgrade` and `remove` go on: each asked that URL for its git tags and stopped at the 404.
- The runs that warm a train's caches count every macOS job the account's other runs hold, whichever member goes first: after a member with no macOS job, the next was dispatched with those runs unread.
- A gate on another machine whose output cannot be read there and then (no thread or memory for it) ends with that error: the bundle being sent to the machine was closed twice.
- A machine in `machines.zon` may name its directory relative to where bay runs there (`.directory = "bay"`, below the login's home over ssh): the release commit was written there and looked for below it, so every gate on the machine was red.
- The Zig on the PATH is the first `zig` there that can be run: a folder of that name, or an entry this user may not read, is passed over, where bay took the folder for the compiler or stopped at `error: AccessDenied`.
- Members built side by side (`bay --workspace --jobs 4 build`) that pin one package at commits each find them the first time: every bay fetched into the package's one history at once, and one failed with git's `could not lock config file`.
- `bay install` refuses two contents of one version of a package though the package's `.dev_dependencies` pin one of
  them: what a package is only developed with decides nothing of its install.
- `bay audit` checks a package that `.overrides` names by a revision, as it checks any package a build takes: it was left
  out, so an advisory or a retraction that held it was never named.

## [0.4.1] - 2026-12-23

### Fixed

- The jobs of a suite preflight compiles apart (`<tier>-compiled-matrix` in `ci.yml`) are among the jobs that prove a
  release, each shard by its name, and count in what a train takes a ci run to hold of the account's runners.
  `<tier>-run-matrix`, as preflight 0.19.0 and before write it, is read as well.
- A `ci.yml` with a matrix bay does not know, or one not written as preflight writes it, is refused by the matrix's name.
  So is one that names no job of its release tier, and one that carries `release-matrix` and lists no tiers for its
  dispatch.
- A `ci.yml` that offers a `release` of its own and holds none of preflight's matrices is no longer taken for preflight's:
  the package is gated here, as one with no `ci.yml` is.
- A download, and an answer of GitHub's API, whose connection ends before the bytes its `Content-Length` declares is
  refused, with its URL, the bytes received and the bytes declared. An answer of GitHub's API past the most bay keeps
  (1 MiB, a listing's page 8 MiB) is refused by its length, never read as its first part.

## [0.4.0] - 2026-12-20

### Changed

- Pins ensign 0.4.2 and airlock 0.8.2 and hold 0.2.3 and warp 0.5.2 and strand 0.16.1 and almanac 0.1.1 and aegis 0.5.1.
- `bay --workspace release` asks its members to be gated alike, not to name one policy: every member names the same
  `"policy"` in its ci/preflight.json, whatever its value. A member with none, one whose file bay cannot read, or
  members naming different policies refuse the train before anything moves, each member named with the policy it
  names. A train that passed before passes as is.
- Development on preflight 0.23.1, the workflow generated for it; `site` in ci/preflight.json says what the package
  is in a release's `site.json`.
- Development on preflight 0.21.1, the workflow generated for it. ci/workflow.json gives the Linux release legs' measured seconds (`legs_seconds`, from the latest nightly) in place of `release_legs`, which preflight 0.21 refuses; each tier folds the legs into the fewest jobs they fit.

### Fixed

- A request to GitHub's API (`bay release`'s reads of a run, its jobs and artifacts, its
  release) that goes out over a connection kept alive from the one before, which GitHub has
  closed meanwhile, is asked once more on a new connection: it failed with `could not reach
  …: HttpConnectionClosing` (relic v0.30.0's release, twice in a row). Only an idempotent
  request (a GET) is asked again, once, and only where its connection was one kept alive and
  closed before any byte of an answer, as HTTP allows (RFC 9110 §9.2.2); a new connection
  closed unanswered is reported as before.
- A release whose CHANGELOG section is longer than a GitHub Release holds (125,000 characters,
  its proving runs counted) gets a GitHub Release that says so in one line and links the
  section in CHANGELOG.md at the tag, by the anchor GitHub gives its heading, the runs named
  after it: GitHub refused the Release (422, `body is too long`) after the tag was pushed
  (relic's 0.30.0 section, 296,390 characters). A section that fits is the Release's notes
  whole, as before; none is cut short.

## [0.3.2] - 2026-12-20

### Changed

- Pins hold 0.2.2.

### Fixed

- `bay release` at a detached HEAD that the remote's tag of the manifest's version names finishes that release's GitHub Release from the tag alone, wherever the remote's branches stand, and makes it the repository's latest only where no tag names a later version: it was finished only from a branch whose remote head was the tag, so a release on a line beside the default branch (glint's v0.9.0 and v0.9.1), or one the default branch had moved past, could not be finished by bay.
- Every GitHub listing bay reads follows its pages: a run's artifacts, the artifacts of a name, a run's jobs and the runs going. Each was read as its first page of a hundred, so `bay release` attached no file a proving run listed past its hundredth artifact, and a release proof could miss a job or a run. `bay release` says "with 1 file", not "with 1 files".
- `bay audit` reads every security advisory a repository publishes: it read the first hundred, so a package with more was matched against part of them. Every listing bay reads follows the next page its `Link` header names, as GitHub pages a listing whether it counts its pages or passes a cursor, as advisories do; a next page off the API is refused, so the token goes nowhere else. `bay audit` reads GitHub's API at GITHUB_API_URL where it is set, as `bay release` does.

### Security

- A package bay unpacks (`bay fetch`, and a package Zig keeps that bay unpacks into its store) no longer leaves a symbolic link leading out of its tree. hold 0.2.1's extraction made a hard link to a symbolic link a tar had made over a written file, and checked that link's target only where the archive put it. From the hard link's shallower name, the target led anywhere outside the tree, for whatever then read or built the package. hold 0.2.2 makes a hard link only to a file the extraction wrote. A prebuilt pin's archive refuses every hard link and was never exposed. Zig's toolchains are verified by their minisign signature before they are unpacked.

## [0.3.1] - 2026-12-18

### Added

- `bay fix`, as `cargo fix` and `go fix`: the build's `fix` step (preflight's: glint's deterministic fixes, the Zig release's deprecations among them), run again while a pass changes the package's `.zig` and `.zon` files, so a fix one pass exposes, or one that needs the types the next pass compiles from the fixed code, is made too; the first pass that changes nothing ends it, with that pass's status. Ten passes that each change the sources are refused as fixes that undo each other. `bay fix` ran the step once, as any step name does.
- A release's GitHub Release carries the files its proving runs offer it: each `release-<file>` artifact a run its tag names as proof keeps is attached as `<file>`, the bytes that run made and ran green with, never built again (preflight's release and nightly runs offer each runner's toolchain so, which a package pinned to the release fetches by its package hash). The artifact is read as GitHub serves it, a zip of that one file, from the storage GitHub redirects its download to, which takes no token. A name two runs offer is taken from the first.
- The `zig_store` module: Zig's package store as bay keeps it, for a tool that keeps a package there without `zig fetch`. `hashTree` names a tree as Zig's fetch names it (its manifest's `paths` applied, the files they leave out deleted), `place` keeps it as `p/<hash>.tar.gz` as Zig's build does, `holds` checks an entry against its name, and `onlyDirectory` names an archive's single top directory.
- A maintenance line: a patch released on an older line while the default branch has moved past it. `bay release`, and a train's member, release from the branch of the line the manifest's version is on, `line/0.8` for 0.8.x below 1.0 and `line/2` for 2.x.y, made from the line's last tag: a change there that makes another release is refused, the version commit lands and is tagged on that branch, never the default one, its full run proves it on `release/vX.Y.Z` as any release's does, and its GitHub Release leaves the repository's latest as it is. A release went only to the default branch, so an older line could take no fix once a new one was under way there.

### Changed

- bay builds with Zig 0.17.1, as the packages it develops with do (`.minimum_zig_version`); the packages it serves may still name Zig 0.17.0.
- Every request bay makes routes as curl does: through the proxy the environment names (`http_proxy`, `https_proxy`, `all_proxy`), except to the loopback, which is never proxied, and to a host `no_proxy` (else `NO_PROXY`) names: a comma list of names, each naming the hosts under it (a leading dot ignored), `*` for all, addresses and CIDR ranges. Each hop of a redirect is routed on its own. std's HTTP client reads no `no_proxy`, so a proxy set for the world took bay's requests to its own loopback servers and to the hosts named around it, and only Zig's download and prebuilt archives followed the environment's proxy at all; the GitHub API, a remote's refs and the audit now do too. The git bay runs is given the loopback in its `no_proxy`, as git proxies it otherwise.
- `bay add` of an SSH remote as git names it on GitHub, GitLab, Codeberg or Bitbucket (`git@github.com:o/r`, `ssh://git@github.com/o/r`) fetches it over SSH and pins its public URL, `git+https://github.com/o/r`, which every consumer and hosted job fetches without the keys that fetched it; the commit and hash are the same. It pinned `git+ssh://`, which no one without those keys could fetch. A `git+ssh://` URL is still pinned as given.
- A train goes faster, and its output reads as before. Its plan builds the members with nothing between them at once, each as soon as the batch members it needs have built, within the train's `--jobs <n>` (by default the cores the machine gave it, `HEAVY_CORES`, else one per CPU): at least four jobs a build, each build given its share (`-j`, `HEAVY_CORES`, `PREFLIGHT_JOBS`), and each member's output written whole, in train order. Each landed member's full run is dispatched on GitHub as soon as it lands, within the batch's share of the runners, while the next member lands, where every run waited for the last landing. A red run no longer stops the dispatches still to go: a member that depends on the red one, directly or through the batch, is not dispatched, as it could not be tagged, and is named waiting on that red run; every other member's run is dispatched, and the member tagged once it is green.
- Pins aegis 0.5.0, ensign 0.4.1, airlock 0.8.1, hold 0.2.1, warp 0.5.1 and strand 0.16.0.
- Development on preflight 26bfa62 and shakedown 0.8.0, and the workflow generated for its ci, release and nightly tiers.
- bay reads and writes JSON and ZON with strand, a new dependency: GitHub's answers, the advisories, the Zig and NuGet indexes, a train's plan, `bay.work`, `machines.zon`, `zig env` and the install records. Each read is bounded in size, depth and items, a key given twice is refused, and text that is no UTF-8 is refused by name. Its dates (a release's, when a lock was taken, the earliest a dispatched run was made) are almanac's, a new dependency too, in place of std's epoch arithmetic, over which bay read a clock before 1970 as 1970: notes like that are refused by name before they go to GitHub as a release's body, where std's writer sent the text as an array of its bytes' numbers, which GitHub refused.
- `bay release` proves a release by the green runs of the head it is cut from, as Go and Rust release a commit their CI ran green: no run is made for a release. Where the package's `ci.yml` dispatches preflight's `release` tier, every job of that tier, as `ci.yml` is at the default branch's head on the remote, must have run green on that head in any run: its ci and nightly runs where the nightly runs every release-only job, else its release run. A job is its work, its matrix entry less its name, timeout and cache key. Each tier's runs are found by the artifact preflight's `proof` job uploads once its gate is green (`preflight-<tier>-<commit>`) and read with the person's own login before anything is made; a job no green run holds is named, with the tiers that run it and the `gh workflow run` that dispatches them. The version commit must be that head cut: every file the same but the manifest's `.version`, the CHANGELOG's `[Unreleased]` section and the version's, and any pin moved from a commit onto that commit cut, read in that member's own clone; a change not landed is refused, the branch put back. It is then configured and built here (`bay fetch`, then its `check` step), lands on the default branch, and is tagged at once, the annotated tag's `Proved-by:` lines naming those runs. The release commit used to wait on `release/vX.Y.Z` for its release tier before it reached main, and a package's local gate ran there too. A package with no such tiers on GitHub is still gated here and on the machines in `machines.zon`, then landed and tagged.
- The jobs that prove a release are read from the package's `ci.yml` as it is at the head the release is cut from, as preflight generates it, never assumed.
- A version the CHANGELOG releases and no tag names is a release under way: `bay release` takes it up at HEAD, proving and tagging that head, and never cuts it again. A fix lands on the version commit with its line in that version's section, and once its head has its runs green, the release tags it; an entry under `[Unreleased]` meanwhile is refused.
- `bay --workspace release` releases the family as one batch. Nothing moves until every member is on its default branch, clean and not behind its remote, and the family builds in the workspace at the commits it releases: the dry run's plan, each member's release commit made in a copy, pinned as the train pins it, and built. Then in dependency order each member is pinned at the version commits of the batch members before it as their tags will pin them (`?ref=vX.Y.Z#<commit>`: Zig fetches the commit and never reads the ref), proved as `bay release` proves one, landed and tagged at once; a member that fails stops only the members that depend on it. Members were released one at a time, each waiting on its own release tier before the next could pin it.
- A train warms the caches of each member it moved on its default branch, its version commit released there or its closing re-pin pushed: once the train is done, the member's ci run is dispatched on that branch (`ci.yml`, tier `ci`), paced to 14 of GitHub Free's 20 jobs and 3 of its 5 macOS jobs at a time, the rest left to the account's landings, and not waited on. preflight's ci tier saves its caches only on the default branch, where no push runs it, so the next landing of each member compiled cold. A member whose remote is not on GitHub, whose train moved an older line, or whose `ci.yml` offers no ci tier is left as it is; a dispatch GitHub refuses, or a run that ends red, is said and never fails the train.
- A train's plan builds each release commit's copy in the member's own Zig cache, where every copy compiled from a cold cache of its own, which it then deleted. A copy built before at the same inputs (its tree, the trees of the workspace members it builds with, the members built at their pins, the commands that build it and the variables of bay, preflight and Zig they are given (`BAY`, `BAY_*`, `PREFLIGHT_*`, `ZIG`, `ZIG_*`, but the share of the train's jobs), the version its Zig says, and bay's version, not its binary; a shell's own variables such as `TERM` are none of it) is not built again: a train run again once a member is fixed builds only the copies whose inputs changed, where every member's was built again. What was built is kept under the workspace's `.zig-cache/bay/train-proven` and forgotten once a train releases every member.
- `bay audit releases` accepts a tag whose `Proved-by:` lines name green runs of one commit, the tagged one or in its history, each holding its tier's proof and every job of the release tier among them, and a GitHub Release naming them; the tags from before the first such release are history.
- A NuGet pin's signature is checked by `cloak-nuget-check` built from cloak's v0.24.0 tag, where bay pinned a cloak commit from before that release.
- The files bay writes that a person keeps go through airlock, whole and on disk once bay says they are written: the manifests bay's commands write (`bay add`, `bay tidy`, `bay init` and the rest), the CHANGELOG.md and build.zig.zon a release writes, build.zig, installed.zon, and the records in bay's data directory of a gated release and of the run found for a head. They were written in place (a manifest beside and renamed over, with no sync), so a crash could leave a file half written or a rename not yet on disk.

### Fixed

- A package bay fetches for a build is named as its fetch starts (`bay: fetching <url>, pinned as <hash>`), and one Zig fetches for it is stopped at the deadline a git fetch has (15 minutes), named: Zig's fetch has no read timeout, and a fetch inside `bay dev` once held a hosted job for 305 s with no line saying what it waited on (relic's ci 50379205725).
- A dependency's `.path` that is absolute is refused where bay reads the manifest, naming it and why (Zig takes only a path relative to the package), for every command: bay wrote it into the root it builds as it was, and Zig refused that root with `expected path relative to build root; found absolute path`, naming no manifest of the package's. `bay add --path` writes a relative path, as it did.
- A package whose manifest writes its `paths` in another form than Zig's own (`"src/"`, `"./src"`, as ghostty's zig_js does) is named as Zig names it: Zig resolves each path before comparing it with the files, and bay compared it as written, so it refused a good entry of Zig's store as corrupt, and `bay add` of such a package deleted the files those paths hold from what it kept and pinned the hash of the rest.
- bay installs Zig 0.17.1: unpacking its `.tar.xz` panicked (`@memcpy arguments alias`), where a match in the archive reaches back the whole window; warp, which reads the archive, is pinned at the commit that fixes it.
- A train's plan keys a member's release commit on the commands that build it, whole: two of them were lists gone from memory when read, so a bay built with optimization crashed planning a train (`Segmentation fault`, on macOS, Linux and Windows), or could key the copy on whatever stood there.
- `bay add` and `bay install` take a `file:` URL with no `//` (`file:C:/pkgs/t.tar`, `file:t.tar`) for the file it names, where they read it as an SSH remote on a host named `file` and asked git for its tags.
- The allowance of development pins at a commit ends when preflight 0.20.0 and shakedown 0.8.0 are tagged, the releases the family's tools go to next, where it waited for a shakedown 0.7.0 that is never tagged and so never ended.
- The `changelog` module bay exports names its own import of aegis, which `src/changelog.zig` has read since its contracts moved onto `aegis.assert`: a consumer that adds none (preflight's compiled-API check builds each exported module so) compiled it with no module named `aegis`.
- bay keeps every package it fetches in Zig's store itself, as Zig's own build keeps one: the tree hashed as Zig hashes it (the manifest's `paths` applied), and kept as `p/<hash>.tar.gz` with the tree under `<hash>/`. It never stores through `zig fetch`, whose entry for an archive under one top directory (Zig 0.17.1, outside a project) kept that directory in, so the entry was named by a hash its content did not have and every later build refused the pin ("hash mismatch"). `bay add` of an archive (`https:`, `file:` or a path; tar, gzip, xz, zstd or zip) brings, unpacks, hashes and places it; a git checkout and a prebuilt's tree are hashed and placed the same way. An entry bay reads is hashed again, and one whose content is not its name is named there, with the hash its content has.
- `bay release`, a train and its dry run refuse any pin that names a version tag its repository has not, or has at another commit (`?ref=v1.2.3#<commit>`): a development pin allowed at a commit passed with whatever tag stood beside it. `bay audit` names each such pin of the package and fails. Pin an unreleased commit with no tag beside it.
- No git bay runs asks for a credential: every one runs with `GIT_TERMINAL_PROMPT=0` and `GCM_INTERACTIVE=never`, as Go's `cmd/go` runs git, so a remote that wants a credential no helper gives fails at once with git's own error. A git that fetches only what bay reads (a pin, its tags, a pin's history, a gate machine's bundle) runs an ssh that asks nothing either, as `cmd/go` fetches a module: where the person names no ssh of their own (`GIT_SSH`, `GIT_SSH_COMMAND`, or `core.sshCommand` outside a repository's own configuration), `ssh -o ControlMaster=no -o BatchMode=yes`, so a key that wants its passphrase, or a host not yet known, fails with ssh's error. A release's fetch and push of the person's own remote keep ssh as the person has it, which may ask for their passphrase. The history a commit pin is checked against is fetched from the pin's own URL, `https://github.com/...` for most, into a partial clone, and a fetch there that wanted a credential opened git's prompt, or Git Credential Manager's, in the middle of a run. A read of that history (`show-ref`, `merge-base`) fetches nothing it lacks from that remote (`GIT_NO_LAZY_FETCH=1`), so it asks nothing of the network.
- A package bay asks whether Zig has without a fetch is found in the project's `zig-pkg` or as its archive in Zig's cache (`p/<hash>.tar.gz`), the one form Zig 0.17 keeps one in there: a directory `p/<hash>`, left by an earlier Zig, counted as had, so bay fetched nothing and the build fetched it, or failed offline.
- A train's re-pin onto another commit of the same content (a merge that changes no file, which keeps the package's hash) is a commit named for what moved, `Pin glint 0.9.0`, as every re-pin's is. Its moves were read by hash alone, so gantry's re-pin of glint from 0.9.0's version commit onto the merge after it was committed as "What the build makes from the pins, made again", which says nothing moved.
- A train's plan resolves each member it lands as the member's run on GitHub resolves it, and refuses there: no workspace, every pin fetched as pinned (a released development tool's pins included), and the batch members released before it at their version commits, which it has not made yet, each made on its checkout's head. In the workspace, a member built from its tree wins over every pin of it, so a pin elsewhere on a commit its release does not contain passed the plan and was refused on GitHub. Gantry, developed with preflight 0.19.0, which pins glint at line/0.8's 348f70, was planned and built with glint's tree, and its run refused glint 0.9.0's version commit and 348f70 as diverged.
- Every git bay runs against a remote (a release's and a train's fetch, `ls-remote` and push; a git pin's fetch, its tags and the history a commit pin is checked against) runs again where it never reached the remote, as bay's own requests are asked again: up to four tries, a second's wait before the second and twice as long before each after. git runs under `LC_ALL=C`, and what it and the ssh or curl under it say tells a remote never reached (a name not looked up, a connection refused, reset, timed out or closed before ssh's greeting) from a refusal the remote gave (permission denied, no such repository, a push rejected), which is never run again. A push that never reached the remote changed nothing there, and run again pushes the same commit. A moment without a network (`ssh: connect to host github.com port 22`) stopped a train's plan at its fetch. The history a commit pin is checked against is fetched within the 15 minutes every git against a remote has, where it had no deadline.
- A train lands each version commit built where its plan built the release commit, in the member's release copy, and finds there what the plan compiled. Zig keys a development build's package by its directory, so the landing's check in the member's tree compiled it all again in the same cache: a member's copy at another directory compiled 109 of the 118 cache entries its tree's check had made, and at the copy's own directory, its version and CHANGELOG changed, none.
- A train's plan takes up a release under way, its version commit landed and no tag on it, as its run does: at its version, built at HEAD and never cut again, with the members after it planned onto it. The plan said "nothing to release" of it, so a member pinning its last release on an older line (reactor on airlock 0.7.0, with airlock 0.8.0 under way) stopped the plan at its tidy. Its re-pins onto a batch member's other version are named in its own section, in the plan and the run, where the run named them in [Unreleased] and then refused the release for holding them. The plan refuses one where the run refuses it: entries waiting in its [Unreleased] section, or a tag here that its remote lacks.
- The line check holds the releases pinned beside a commit pin to one line: each to the highest of them, which the commit selected by history contains. Any commit pin of a package turned the check off for every pin of it, so a graph pinning `aegis` at `v0.4.0` and at `v0.5.0` passed whenever some third pin named an `aegis` commit, and built with the 0.5 line where the 0.4 pin's package was written for the 0.4 one.
- A train orders a development tool whose release ends the allowance of development pins at a commit (shakedown before 0.7.0) after the members it is developed with, whatever order `bay.work` lists them in. With the tool listed last, the members' development edges to it won the ring and it went first, its own development pins (airlock, preflight) at commits no allowance takes, and the train refused it; the members keep their commit pins on its unreleased head, which the allowance takes. The tools and their releases are one list, `commit_pins.zig`, which the release's pin check reads too.
- bay's own requests (a Zig build and its index, a prebuilt archive and its signature, a remote's refs) are asked again where the network fails them before any answer: a name its resolver could not look up then, a route gone, a connection reset or timed out. Up to four tries, a second's wait before the second and twice as long before each after, and then the error the last try met. An answer the server gives, a status or a body that is not the one pinned, is never asked again. A moment without a network (`NetworkUnreachable` from GitHub's API) stopped a train in its plan.
- Every HTTP request bay makes itself (GitHub's API, and the requests above) has a deadline: 60 seconds for its answer (all of it, for GitHub's API, a second more for each 64 KiB a payload sends) and 15 minutes for a body once its head has come. A connection gone silent past it is a request unanswered: asked again as one the network failed, and a look at a run on GitHub looked again, never on a status or a hash. A train waited on one such connection for over an hour, the run it looked at long green. The programs bay runs against a remote (git listing refs, fetching and pushing; `zig fetch` of a package) are stopped at 15 minutes in all, where they too waited for good.
- A workspace member built from a copy with its pins rewritten (its working fork) is made again only when its tree has changed: the digest of the tree it was made from is kept beside it. It was replaced at every resolve, and a build step that runs bay in the same package (preflight's `generate --portable-tests`, its per-target `bay dev ci-check`) replaced it under the outer build while Zig read it ("file contents changed during update").
- `bay tidy --dry-run` configures the builds with the package itself as the copy it writes, with the pins tidy would write. Where the development build reached the package through a dependency (a tool the package develops with that depends on it), it took the package's tree with its pins as they stood, beside the copy's. A workspace member pinned at its old release there and its new release in the copy were then two versions of one tree, and Zig refused the build ("file exists in modules"). A train's dry run stopped at such a member, though its tidy was clean.
- `bay release` reads every answer GitHub gives its hosted gate: a job's `runner_id` and a run's `status`, which GitHub's schema allows to be null, are optional, where a skipped job's `"runner_id": null` refused the whole jobs list ("answered jobs bay cannot read") and stopped the release before its tag. Every field bay reads of a run, a job and a release is checked against GitHub's schema, and the readers are tested on answers GitHub gave: a green release tier, one a person cancelled, a push run whose macOS job had no runner, and a run still in progress.
- `bay release` runs again a release tier that failed only because GitHub gave a job no runner when preflight's `runners` job failed for it, as it does ("Every job had a runner"), where that job's red made it a red run, refused.
- `bay release`'s hosted gate looks again where GitHub does not answer a look (a 5xx, a dropped connection), up to five in a row while it waits on the run and among its forty looks for the dispatched run, where one unanswered look stopped the release.
- `bay release` stands once its tag is pushed: a GitHub Release that cannot be finished then (its `dist` build, or GitHub's answer) is said and left for `bay release` at the tag, where the release failed, and a train stopped the members that pin it although the tag was out.
- `bay release --dry-run` and a train's dry run make each release commit in a copy of the package, the section cut and the manifest at the version it would tag, made again by `bay tidy`, and build it (`bay fetch`, then its check), refusing one that does not build there with what Zig said. A train builds every member so before anything moves: its first step is the plan. The plan never built the release commit: glint's build, which refuses a manifest whose version differs from `src/version.zig`, planned clean, and the train stopped at glint's gate after its release commit. Each copy, and `bay tidy --dry-run`'s, is a clone of the package's repository with its files laid over it, so a step that asks git where it stands (preflight's `generate`) reads the copy, not the package around it.
- `bay --workspace release --dry-run` refuses a member where its run refuses it, before anything moves: a checkout off its remote's default branch, a tree with changes, or a branch behind its remote. The plan passed a member checked out on another branch, and the run refused it at its turn. The run checks a member so before its re-pin, which it committed on that branch first.
- `bay --workspace release --dry-run` plans the closing pass as it runs: each member re-pinned there runs its tidy with every member the train releases at its tree, and `bay tidy --dry-run` runs the `generate` step that would follow, with the pins it would write, in a copy of the package, and refuses with what it said. The plan only listed the step, and showed the closing pass as a line: packages' dry run exited 0 while the train would have tagged glint, gantry and preflight and stopped at "aegis develops with preflight 0.19.0", whose `generate` refuses the `"compile_once"` key four members still carry.
- `bay release` runs again the jobs of a release tier GitHub gave no runner (cancelled before one took them, with no steps, the run a failure: "The job was not acquired by Runner of type hosted even after multiple attempts"), up to three times, each said, and then refuses, naming the jobs that never ran, where it refused at once as a red. GitHub gives a queued macOS job up after 15 minutes when it has no runner, which cancelled bay's own macOS shard twice and would have refused a car of a train. A run a person cancelled is still refused as it stands.
- `bay install` refuses a name recorded under another prefix, naming that install, unless `--force` moves it, before anything is built. It moved the record and deleted the other prefix's files without a word: bay's own install, `~/.local/bin/bay`, went when a scratch install under another prefix took the name. `--name` records the second beside it.
- `bay tidy --dry-run`, and so a train's dry run, configures the builds with the pins tidy would write, in a copy of the package under its cache, and refuses a build that does not configure, with what Zig said. It configured the package's own manifest with forks made for the tidied pins, which did not configure wherever tidy moved one (a workspace member's tree the root of the module pinned and of the one tidy pins: wave1's aperture, and 37 such notes across the waves), and said so in a note, which also hid a build that stops as it configures (glint's, on a panic in preflight's build helper) where the run then stopped. `bay tidy` says what Zig said where a build does not configure with the pins written.
- `bay --workspace release` gates each member on what its release publishes, as its hosted gate builds it: the members the train has released are at their tags, their trees, and every other member builds at the member's pins, its tidy, its build and its gate alike, where every member built from its tree. A member developed with one the train releases after it (a ring: gantry developed with preflight, which ships gantry) was gated on that member's tree, and its hosted gate on the pin: preflight 72a0988's files passed here and were read by preflight a4c8d3c there. A development pin on a member built at its pin, at a commit no branch or tag of that member's origin holds, is refused, the run's dry run too: the hosted gate could not fetch it.
- `bay --workspace release --dry-run` shows the version the run tags: a member's first release (nothing released in CHANGELOG.md, no tag of its version here or on the remote) is the version its manifest names, where the plan showed the next one, and so did the pins of the members after it. One rule decides a release's version, and the plan and the run both follow it.
- `bay --workspace release --dry-run` refuses a member's pins the run refuses, a package that is no member pinned at a commit or a branch, or by a hash its URL does not hold, naming the member, where the plan showed it clean and the run then refused it at once. The pins the train moves to its own releases before that member are checked by the run once moved, as before.
- `bay release` and a train, its dry run too, refuse a release whose graph, as Zig fetches it with no fork, holds one package (its name and fingerprint) at one version under two hashes, naming each hash and what pins it. Zig refuses such a graph ("contradictory hash", Zig master since 0.18.0-dev), and so would any build of the release with Zig alone; bay's forks joined them only in bay's own builds (glint 0.7.5 and ensign 0.3.1 in ladar's Zig master job).
- `bay --workspace release` builds each member on the pins it moved it to (`bay dev check`, a compile here) before anything of it is gated or pushed, and stops that member on a compile error, its re-pin undone, where the error first showed in the hosted run of its release (bay 0.3.0's first run, on ensign 0.4.0's `terminalWidth`). The dry run names the step.
- A file a GitHub release publishes (`https://github.com/<owner>/<repo>/releases/download/<tag>/<file>`) is a release pin, fixed by its hash as a tarball on any other host is, where `bay release` refused it as a URL it cannot read as an archive of one revision: what the rule protects is bytes a hash fixes, and a file replaced since fails the fetch. An archive of a branch (`archive/refs/heads/...`) is still refused.
- A batch's run with macOS jobs is dispatched only while they fit in the account's 5 macOS runners beside every macOS job its runs hold, the batch's and every other's (a landing's ci, a nightly, a hand dispatch), read from the runs queued or in progress in each of the owner's repositories, private ones too: before such a run goes, at most once in ten looks (five minutes), two requests a repository with runs. The batch counted only its own runs against its share (3), so its runs went while the account's others held the rest, and a macOS job left waiting past its runner's wait was cancelled unrun, its run red.

## [0.3.0] - 2026-11-22

### Breaking

- `bay release` goes only to the remote's default branch: a branch whose upstream (or, with none, its own name) is another branch is refused by name, where it was released to that branch, so every release is on one line.
- `bay --workspace release` refuses a train whose members do not each say they are the family's, `"policy": "family"` in their `ci/preflight.json`, naming each one without it, or with another policy, before anything moves. bay never writes the key.
- Commit pins of one package that diverge, none containing the others, are refused, each named with who pins it: pin a commit that contains them all. The highest version their manifests said was selected, and it silently lacked the other branch's commits. A package pinned at a commit and by an archive is refused too, as history cannot place an archive.

### Added

- `bay release` gates a package on GitHub before its tag, where its `ci.yml` dispatches a release tier: the release commit is pushed to `release/vX.Y.Z`, the tier dispatched on it with the person's own login (`GITHUB_TOKEN`, else `gh auth token`; bay stores no token) and waited on, each job said as it ends, one hosted run at a time on the machine. Green, main and the tag go in one atomic push that deletes the candidate. Red, the candidate is deleted, the failing jobs and the run named and the branch put back, and nothing is tagged. A gated commit whose push failed keeps its run for the next `bay release`.
- `bay audit releases` checks each release tag of the package's GitHub repository, from the first release gated there on: an annotated tag whose `Gated-by` run was a green release tier on its commit and candidate branch, and a GitHub Release whose notes name that run. Each tag that falls short is named with what it lacks, and the command fails; the tags before are named once, as history. It reads git and GitHub only, with the person's login where there is one.
- `bay pin <dependency> <version>` moves the package onto a dependency's release as a workspace's train moves a member: pinned at the tag and tidied, "Pins x 1.2.0." under `### Changed`, committed, gated and pushed. It is released when `[Unreleased]` held entries before; a re-pin alone is pushed with no tag, its entry waiting for the next release. `--dry-run` says which.
- `bay man` writes bay's manual pages (ensign's `writeManPage`): `bay man add` the page of `bay add`, for `man -l -`, and `bay man --directory DIR` every page, as `bay.1`, `bay-add.1` and the rest, for a man path. Each carries the version and the day its CHANGELOG heading gives it.
- `bay release` takes an archive that is no Zig package (no `build.zig.zon`: its hash is `N-V-…`, a tree-sitter grammar, a body of queries) pinned at its exact commit, which with its hash fixes it as a tag would; a Zig package is still released at a version tag, and a branch or any ref that moves is refused for both, the refusal naming which case it is. Every grammar archive ztreesitter pins was refused as "no version tag of its repository", though none has versions to tag.
- A NuGet pin can hold the package's author signature to a root: `bay add --nuget --nuget-root <url> --nuget-root-sha256 <hex>` pins `.publisher = .{ .nuget = .{ .root, .root_sha256 } }`. Wherever bay downloads the package it checks the signature with cloak's `cloak-nuget-check` (the chain to that root, at the time the signature's timestamp proves, and the package hash the signature names), built once from the cloak bay pins with the Zig it manages and kept by cloak's hash. The root certificate is fetched from its URL when pinning and kept by its SHA-256. `bay outdated` lists the root beside the pin. A plain `.nuget` stays nuget.org's catalog hash.
- `bay release` publishes the tag's GitHub Release on a remote at github.com, after the push. Its notes are the version's CHANGELOG section. Where the build has a `dist` step, it also carries the programs that step installs into `dist`, built from the release commit, and their `SHA256SUMS`. `GITHUB_TOKEN` authorizes it, and `GITHUB_API_URL` names another server, as GitHub's runners set it. A release pushed without a token, or one that stopped part way, is finished by the next `bay release` at the tag: GitHub keeps the release once made, and only the files it does not yet hold are uploaded. `--dry-run` names the release it would publish.
- OpenPGP detached signatures are verified as RFC 9580 verifies a version 4 signature over a binary document, on std alone: RSA (PKCS #1 v1.5) or Ed25519 over SHA-256, SHA-384 or SHA-512, by a key from a file, binary or armored, every block of a keyring file read. The file is the only trust: no keyring, web of trust or key server is consulted. SHA-1, text signatures and a hashed critical subpacket bay does not know are refused. MSYS2 signs its packages so (RSA over SHA-512); its signature over `mingw-w64-clang-x86_64-vulkan-validation-layers-1.4.363.0-1` verifies with MSYS2's keyring.
- A prebuilt archive is unpacked by bay itself, through hold's tar and zip readers and warp's gzip and zstd decoders, only once it is authenticated: its size and SHA-256 those its pin holds, then its publisher's signature, before a byte of it is read as an archive, so its integrity rests on those and not on the archive's own checksums. Three formats, told by their first bytes: a tar in gzip, a tar in zstd (a window above 128 MiB refused from the frame's header) and a zip of stored or deflated entries, as a NuGet package is. xz and bzip2 are refused by name, as is an encrypted zip entry or one compressed otherwise, naming it; a zip's directory is checked against the archive's bounds before any entry is read, and an entry whose bytes are not its declared size or whose CRC-32 is not theirs is refused. The archive is read twice, once to check every entry and write nothing, once to write it: a name that is absolute, climbs out with `..` or that some system cannot hold (a backslash, `:`, a control byte, a Windows device name, a trailing dot or space), two names one where case folds, a hard link or a device, a link out of the tree, and a tree larger than the pin allows are each refused, naming the entry. The tree is the one Zig's fetch makes: a single top directory taken away, empty directories dropped, links written last, programs marked by their first bytes. git's checkout writes its tree through the same code.
- Prebuilt pins: a library or tool that ships only built, in an archive Zig's fetch does not take, is pinned behind a `bay+https://` URL. `bay add --name <name>` pins it once its publisher vouches for it: a minisign key (`--minisign`, the signature at the URL plus `.minisig`, its trusted comment naming the file), an OpenPGP key file the package ships (`--openpgp`, at the URL plus `.sig`), nuget.org's catalog for a package on api.nuget.org (`--nuget`, its SHA-512 read from the index at `https://api.nuget.org/v3/index.json`; another feed is refused by name), or none (`--no-publisher`). The pin records the archive's `.sha256` and `.size`, its `.publisher`, its `.license` (the tree's one licence file, else `--license <path>`), and the hash Zig gives its tree. Wherever bay downloads it (`bay add`, `bay update`, a machine without it), the archive is downloaded no further than its size, checked against its digest and its publisher before it is unpacked, unpacked within the size the hash records, and handed to Zig's cache by `zig fetch`, whose hash must be the pin's; bay keeps it in its data directory by its digest, one download at a time, so a cleared cache fills again offline. A build brings the prebuilts it takes before it runs, a lazy one only when its configuration asks for it; `bay fetch` and `bay vendor` bring every one. Plain http is refused but to this machine's loopback address by number. `bay update <name> <bay+https://…>` moves one to another URL with the same checks; `bay outdated` does not list prebuilts, as no version protocol is common to their sources, and says so; `bay licenses` lists each by its pin's name with what its licence file states, or that bay does not read it. A licence or key file a dependency's pin names must be inside its tree or package. A `bay+` pin needs bay: `zig build` takes one once `bay fetch` has put it in Zig's cache.
- `bay licenses` knows Apache-2.0 WITH LLVM-exception by its wording, as libc++ ships it; it said Apache-2.0.
- An upstream with no `build.zig.zon` (a C library's repository, a set of headers), which Zig names by its hash alone, is known by the key that pins it and by its URL: the repository, and the tag a git URL's `?ref=` names, or a GitHub `archive/refs/tags/<tag>` archive or `releases/download/<tag>/` asset. `bay outdated` compares that tag with the repository's tags named the same way (`v1.15`, `VER-2-13-3`; a pre-release never), and `bay licenses` and `bay tree` print the key and the tag. `bay audit` matches the tag against the advisories of the repository the URL comes from. Before, `outdated` passed such a package over, `licenses` listed it as `N-V-… 0.0.0`, and `audit` said only "not read for N-V-…". A series of patches over it in `patches/<key>`, which retrofit applies in the package's build, is counted beside its tag (`+ 2 patches`).

### Changed

- bay's own development holds it to the family's policy: `"policy": "family"` in ci/preflight.json, beside the hardened profile ci/workflow.json already declares, so its release tier runs the profile on shakedown's quarantine and refuses a rule set below its default.
- A release's tag is annotated, its message the version and, where GitHub's release tier passed it, a `Gated-by:` line with the run's page, which the GitHub Release's notes link too. It was a lightweight tag.
- `bay release` publishes the GitHub Release with `gh`'s login where `GITHUB_TOKEN` is not set.
- `bay release` takes a development pin at an exact commit (a git pin whose fragment is a full commit, with or without the ref it was fetched from) until preflight 0.19.0 and shakedown 0.7.0 are released, read from the repositories of the package's own pins on them, and names each such pin in its output. A runtime pin is still held to a version tag, and a branch or a ref that moves is refused for both. It refused every development pin at no release.
- The family move: aegis f52eabe, the one aegis the family moves to, with the dependencies on it moved (hold d5a0f2f, warp 0e8a04d, airlock 3ef2f54, ensign 1e6ff3c), and preflight ci-standard 158c176 and shakedown c29751d in the development build; ci.yml regenerated. No glint-ignore is left in bay: a store takes the project's cloak from the manifest its caller read, where it read the manifest a second time and passed over a failure; text that is no semantic version is `remote.semantic`'s null; the cloak tool's scratch directories are removed through `cleared`, which says one it cannot remove and returns that note's failure; a kept NuGet root that cannot be read is said before it is downloaded again; a gate's lines after one the terminal or its log refused are read and dropped, so the gate runs to its end, the refusal still ending the release.
- Pins hold 47bf34e and warp 79a4611 (new: the archive readers; hold's zip and tar readers carry fuzzed crafted-input properties of their own), airlock 0f9e915 (hold's), preflight ci-standard f991816 and shakedown 327bc61 in the development build; ci.yml regenerated (`bay generate`).
- Pins aegis c8982a8, still 0.2.4: six additive commits after 3c0b13e (the role declarations a linter reads, `lint_rules`), the aegis the development build's preflight selects. Nothing bay calls changed.
- The README states bay's stability policy (0.x, tracking Zig 0.17.x; a breaking change to its commands or manifest keys only in a minor release, with its CHANGELOG entry; a patch release never breaks), where it said work was in progress.
- The contracts left on `std.debug.assert` (a re-pin's list, a tidy's manifest, a release's change) are `aegis.assert.invariant`: they hold in every build.
- Pins aegis breaking-0.3 (3c0b13e), with airlock, ensign and shakedown at their commits on it, where `Owned.lend()` is gone: a package directory or a machine's stdin is lent by value, `borrow().*`, and `bay each` waits on its board's guard (`guard.waitUncancelable(&changed, io, .none)`); airlock (reflink-lock) and shakedown on it.
- A package's commit pins are ordered by its git history, not by the versions their manifests say: between releases many commits carry one version. bay selects the commit every other pinned commit is an ancestor of, a release counting as the commit its tag names, as Go orders pseudo-versions by their commits. A release and a commit descending from its tag select the commit; commits on one line select the newest. Such graphs were refused as "two contents" of one version, or as "a different line" when a fix's commit still said the version before the release it was merged into. A pin is a release when it is a git pin whose `?ref=` is the tag of the version its manifest says, or a pin of no commit (an archive); a graph of releases alone is selected by version as before and fetches nothing more. To order commits, bay keeps each package's history in its data directory (`history/<name>-<fingerprint>.git`): commit objects alone (`--filter=tree:0`), each commit fetched once from its own pin's repository. `bay release` still refuses a pin at no release.
- `bay tidy --dry-run` says what tidy would pin and which build's `generate` step it would then run, and writes and runs nothing. A train's dry run runs it in each member, then lists the car's steps (the re-pin, the release commit, the gate and where, the push): the first family train went red at a `generate` step its dry run never looked at.
- One train per workspace and one gate per directory on a machine: each holds a lock in bay's data directory, and a second refuses by name, saying since when the first holds it. Two trains once gated one copy at once, and the second's build failed on a file the first was writing.
- `bay release` refuses a manifest whose git pins name no release: each `?ref=` must be a version tag on its repository at the commit the pin holds, dependencies, development dependencies and overrides alike, each one named. A forge's archive pin (`/owner/repo/archive/<revision>` on GitHub, Codeberg, Forgejo or Gitea, GitHub's `tarball` and `zipball`, api.github.com and codeload, GitLab's `/-/archive/` under any depth of groups, Bitbucket's `/get/`) must name a version tag or the commit one names: an archive of a commit no tag names was taken as a release. A URL on a known forge (github.com, api.github.com, codeload.github.com, gitlab.com, bitbucket.org, codeberg.org, whatever the host's case) that bay cannot read as one of those is refused, as is one there with an empty path segment, a query or not https: it passed on its hash. A URL on any other host names no repository bay can read, and its hash fixes what its host published. Released tags of the family carried development pins on branches (`?ref=aegis-0.2`, `?ref=enforcement`): fixed by their commits, but at code no tag fixes.
- A commit `bay release` gated green and has not pushed is recorded in bay's data directory (`gated/<repository>/<tag>`), where it was a ref, `refs/bay/gated/<tag>`: a ref travels with a fetch, a bundle or a mirror clone, and one made by hand was taken as a gate passed. Only this machine's gate writes the record now.
- `bay release` fetches every remote pin, as Zig records it, and refuses one whose `.hash` is not what its URL holds, naming both: Zig takes a package its cache holds by the hash alone, so a hash of other content built here and passed.
- `bay release` and `bay --workspace release`, and a machine's side of either, build with the Zig each package's manifest names and ignore a `ZIG` the shell set: a stand-in for Zig that passed every build called the gate green.
- The gate `bay release` runs on this machine is given no `PREFLIGHT_PORTABLE`, so it runs the jobs that say the same on any machine (the source checks), as the machine that releases must: an `elsewhere` it inherited from the shell left them to no machine, and the gate came out green with them unproven. Only a machine beside it is told `elsewhere`.
- `bay tidy`, and with it every command that tidies and a train's re-pin, gives each other manifest under the package (a sample, a fixture, a conformance build) the package's own `.url` and `.hash` for each package both pin remotely, and names each move. preflight's lint asks for exactly this, and nothing wrote it: preflight's `sample/bay` kept developing with shakedown 0.4.17 when preflight moved on, so bay refused the sample in preflight 0.18.2's gate ("pinned below the selection"). A package only the nested manifest pins, or takes by path, stays as it is, and hidden directories, `zig-out` and `zig-pkg` are not read. `--locked` refuses a nested manifest that would change.
- `bay release` refuses a package inside a workspace with other members (a `bay.work` in its directory or one above), naming the file and the members. Their working trees would stand in for what the package pins, so the gate would pass on code no release holds: aegis 0.2.2's gate once ran under a stray `bay.work`, developed with unreleased glint and preflight. `bay --workspace release` still releases the members, each in the workspace it was made for.
- `bay release` on a branch with no upstream pushes it to its own name on the remote, as `git push -u` would, and makes that its upstream: the remote git pushes to by default (`remote.pushDefault`), or the one remote there is. It refused the branch before, asking for `git push -u` first. With more than one remote and none the default, it still refuses, naming that. A dry run says the branch would take the upstream.
- Pins aegis 0.4.0, ensign 0.4.0, airlock 0.7.0, hold 0.2.0 and warp 0.5.0.
- `bay` with no command asks the terminal for its width with a `try`: ensign 0.4.0's `terminalWidth` returns `Canceled` for a cancel that lands while asking, which bay now passes on instead of failing to build.

### Fixed

- A `bay.work` holds only its members. A package below a workspace's file that the workspace lists neither by directory nor as a checkout of a member (a scratch clone of something else) took the members as main modules all the same: a fresh blackbox clone under a workspace developing a WIP glint was refused, its aegis "diverging" through that glint's pins. It now builds with its own pins.
- A dependency's development pins are not read. Selection read every pin of every revision it reached and counted what they reached among a package's candidates, so a commit only a dependency's `.dev_dependencies` reach, in no build of it or of anything depending on it, could make a package's pins "diverge". A main module's development pins are read as before.
- A refusal that names who pins a revision also prints the chain of pins from the root that reaches it, each revision by name and version and a directory one by its path (`reached by app 0.1.0 (at …) > uplink 0.1.0`).
- No run of bay fails without a sentence. A program bay runs and waits for (Zig for `bay build`, `bay dev` and `bay <step>`, `zig init`, an install's build, a machine's `bay gate`) that was ended by a signal, or stopped, ended the run with code 1 and nothing said; bay now names how it ended (`zig was ended by signal 9 (KILL) before it exited`). A build listing that does not configure and wrote nothing is named too, with its exit code.
- A crafted archive no longer stops bay. A zip whose central directory record's name, extra and comment lengths passed 64 KiB together stopped it in std's zip reader (an integer overflow; undefined in a ReleaseFast build), and std's tar, gzip, zstd and xz readers were reached by archive bytes too. Every archive bay reads now goes through hold's readers and warp's decoders, whose lengths are checked: a prebuilt's, Zig's toolchain archive (its tar.xz, or its zip on Windows), and a package Zig keeps in its cache (`p/<hash>.tar.gz`). The last two are written by hold's extraction, names and links kept inside the tree.
- `bay outdated` names each package it cannot check and why ("not checked: blob (its URL names no tag)"). Its "every package is at its newest release" line then says "every package checked". It said every package was newest while it had passed over the packages with no manifest, and the packages pinned by an archive URL.
- `bay audit` reads the advisories of a package pinned by a GitHub archive URL from the repository the archive comes from. It refused the URL's `/archive/…` path, so the package was "not read".
- A pin bay rewrites in place (`bay add` of a name already there, `bay update`, `bay tidy`, a train's re-pin) no longer leaves a blank line after it in the manifest.
- `bay install` takes a repository's URL as `bay add` does: `https://github.com/owner/repo`, as a browser shows it, is the git repository there, and a git URL that names no ref installs the newest release. It handed the page's URL to Zig's fetch, which refused the HTML, and installed a bare git URL from the default branch's head. Both commands now find the source one way, and a `git+ssh` or `git+file` URL with no ref takes the newest release too, where `bay add` pinned its default branch.
- A cancel stops bay where it lands: finding the package or the one around it, `bay init` and `bay new` asking whether a manifest is there, a machine's gate asking whether its clone is there, `bay add` asking whether the source is a directory, and `bay licenses` reading a package's directory each took a cancel for an answer (no manifest, no clone, a name to fetch, no license) and went on: `bay init` ran `zig init`, a machine's gate ran `git init`. A ref that cannot be followed for want of memory is no longer read as a pin at a bare commit.

## [0.2.2] - 2026-10-27

### Added

- `bay vendor --all-hosts` vendors every package any host's build may ask for: each revision in the graph with every package below it, lazy ones included, so a bundle made on one host builds on every other. Where a package holds a link this account may not make, as Windows makes a symbolic link only for an account with SeCreateSymbolicLinkPrivilege, it is refused by the package's name and the link's, with the right it needs, and `bay vendor` without the flag still vendors what this host's builds take.

### Changed

- Pins aegis 0.2.1, the 0.2 line: `SecretBytes` holds no allocator.
- `bay fetch` and `bay vendor` fetch what the builds take on this host: each build's dependencies, and the lazy ones its configuration asks for, which Zig fetches as it configures the package's build and the development build. A lazy package only another host's build or another option asks for is no longer fetched. `bay vendor` still unpacks every revision selection reads into `zig-pkg`, so the project resolves offline as before; a package with no manifest is among them only when a build takes it.
- Pins ensign 0.3.1 and airlock 0.6.0.

### Fixed

- The development build uses the cache Zig picks for the package build, `ZIG_LOCAL_CACHE_DIR` when it is set, as it says it shares the package's. It named `<package>/.zig-cache` always, so under that variable the two builds compiled into two caches.
- Development: the tests share one cache for what Zig compiles, so a fixture's package cloned, checked out to gate or copied to a machine builds once, as do the build runners fixtures share. On GitHub's macOS runner (Debug) the suite took 423 s, not 493 s; on Windows it gained little, its tests' times summing to 687 s, not 704 s. Its slowest tests still build with Zig from cold, 108 s on macOS and 111 s on Windows, so each stays held to 300 s.
- Reading a dependency's manifest fetches the dependency and what it needs to build, not its lazy dependencies. bay fetched it with `zig build --fetch=all`, which unpacked every lazy package below it: preflight pins Alpine's riscv64 root file system for its machine, whose links Windows makes only for an account with SeCreateSymbolicLinkPrivilege, so on any other Windows account no package developed with preflight resolved ("could not fetch … as it is pinned").
- Development: the tests that link a folder make a junction on Windows, which any account makes, where a symbolic link needs SeCreateSymbolicLinkPrivilege, through one helper of their own that sets the mount point with the Windows API (`FSCTL_SET_REPARSE_POINT`), run by no shell, and tested itself; the test of a Zig found where bay keeps toolchains links that Zig's folder there, not its program. Both failed with `PermissionDenied` on an account without the privilege.

## [0.2.1] - 2026-10-25

### Changed

- Pins airlock 0.5.5.

### Fixed

- Windows: `bay install` replaces a program that is running, bay itself among them, so bay updates itself. The program moves aside to `<file>.old` by airlock's rename, which asks only to delete the name, as a running image allows; std's asks to write it too, which the image refuses, so the install failed with `FileBusy` and left the old program in place. Each step of a replacement that fails names itself and its path, and an earlier `.old` still running is named as such, `FileBusy` as well as `AccessDenied`.

## [0.2.0] - 2026-10-25

### Breaking

- The `changelog` module no longer has `today`: the module reads and writes CHANGELOG.md and reads no clock. A release dates its section itself.

### Fixed

- A machine in `machines.zon` gates a release with `PREFLIGHT_PORTABLE=elsewhere`, so the jobs that say the same on any machine (the source checks, the compiles of named targets) run once, on the machine making the release. preflight 0.18.1's gate runs them there by default; earlier ones ran them only where the hosted gate's runner system was, Linux, so a release gated on one Mac ran no source checks, as bay 0.1.21's did.
- bay's source checks pass under the aegis pack of the glint its preflight pins, and bay holds what it shares and owns as aegis does. A file is read whole by aegis's `readFile`, which returns a cancel that lands on the file's length, and a release bundle is read to a stated limit of 1 GiB. A workspace's members publish how they ended through one guarded board that the members waiting on them watch, and the runs `--jobs` allows are counted there too, where an event, a semaphore and an outcome written in two places did it. `machines.zon` names why it is refused without a variable any thread could reach. git's `cat-file`, a gate's stdin and the package's directory each have one owner that releases them, and the test signer's key is held as a secret. Nothing is left reported: what `git ls-tree` lists is parsed before any path in it is written (a path outside the tree refused, as before), a link's target is followed to tell a folder from a file only where it stays inside the tree, a blob git says is past 1 GiB is refused before it is read, and checking a downloaded Zig stops when it is canceled.
- Writing pins makes again what the build makes from them: `bay tidy` runs the package's `generate` step after it, the package build's or else the development build's, so `add`, `remove`, `update`, `upgrade` and a train's re-pin write the pins and what follows from them together. preflight's `generate` writes the CI caller naming the preflight pinned; `bay update preflight` left the caller naming the old pin, which only the release gate found ("not what generate makes"). `bay tidy` runs it even when no pin moves (pins written with `--no-tidy` or by hand); `--locked` runs nothing; a build that does not configure with the pins written is named and left to the next `bay tidy`. A release's cut makes it again for the version it names, in the release commit, and refuses a manifest whose tidy would move a pin; a train commits what is made again with no pin moved, and its `--dry-run` tidies in memory, changing no file.

## [0.1.21] - 2026-10-25

### Changed

- Pins aegis 0.1.18 and ensign 0.3.0.

## [0.1.20] - 2026-10-24

### Fixed

- A pin of files with no manifest (Zig names its hash `N-V-`) is not fetched while bay resolves the graph: it pins nothing and has no version to select, and Zig fetches it when a build asks for it. bay fetched every pin it reached, lazy ones included, so a host that cannot unpack such an archive could build nothing that reached it: preflight's lazy riscv64 machine image, whose symlinks Windows refuses an account without the symlink privilege, stopped every development build on such a host.
- Development: the test of a release gated on a machine writes `machines.zon` where bay reads its configuration on the host, `%APPDATA%\bay` on Windows. It wrote the XDG path on every host, so on Windows bay read no machines and the test failed after a release gated here alone.

## [0.1.19] - 2026-10-24

### Changed

- Pins aegis 0.1.17 and ensign 0.2.4.

## [0.1.18] - 2026-10-24

### Added

- A train runs a member's `generate` step after moving its pins, when its build or its development build has one, and commits what it makes with the re-pin: preflight's makes the CI caller, which names the preflight the member pins, so a train that moves preflight keeps every caller current.

### Fixed

- Development: each test is held to 300 s, not 120 s: an end-to-end test builds its fixtures' packages with Zig from cold, which a hosted Windows runner (windows-latest, Debug) or a shared machine took past two minutes.
- `bay --workspace release --dry-run` prints the train's whole plan: each member's release and what makes it (its `[Unreleased]` section, the pins that move, to releases there now or made earlier in the train), the members whose development pins alone move, and the closing pass. It printed "nothing to release" for a member whose shipped pins would move, which the train releases.

## [0.1.17] - 2026-10-23

### Added

- The train's closing pass: a member whose development pin would close a ring goes first (a tool developed with a release of a member that ships it); once every release is out, it pins the releases made after it, and is gated and pushed with no tag (`bay --workspace release`).

### Changed

- A red release names each red gate and the log that holds its whole output (`.zig-cache/bay/release/gate-<machine>.log`, `gate-here.log` for this machine's): "the gate is red on bench (its output: ...)". This machine's gate is relayed and logged as the machines' are. A refused release exits 1, as before; the test now holds the code itself.
- A release names the branch it moved on the remote: "released bay v0.1.17 at ...: origin/main and the tag v0.1.17 on origin", where it named the local branch, which need not be the remote's.
- Pins ensign 0.2.3.

## [0.1.16] - 2026-10-22

### Added

- `bay release`: the version the CHANGELOG's `[Unreleased]` section makes (Breaking and Removed the minor below 1.0, the major from it; Added and Deprecated the minor from 1.0; the rest the patch), the section cut into the release and the manifest's `.version` set, committed as `Release vX.Y.Z`, gated by the package's own `gate` step on that commit, then the branch and its tag pushed in one atomic push over SSH and read back. It refuses a tree with changes, a branch behind its remote, a remote that is not SSH, a version already tagged, a manifest and a changelog at different releases, and an entry under no group. A red gate puts the branch back; a stopped release is finished by the next run; `--dry-run` prints the version, the section and the plan; `--no-push` commits and gates, holding the gated commit for a later `bay release` to push without gating it again.
- The machines a release is gated on besides this one, in `machines.zon` in bay's configuration directory: the release commit goes to each as a git bundle on the command that runs bay there, and each gates it at once with this one.
- `bay --workspace release`: the members in dependency order, each pinned at the releases of the members before it, the re-pins named under `### Changed`, then released.
- The `changelog` module: CHANGELOG.md read as bay releases from it, for a tool that checks a package against it.

### Changed

- Development: the lint gates the aegis pack, glint's A001-A005 (`ci/preflight.json`).

## [0.1.15] - 2026-10-18

### Fixed

- A manifest or `bay.work` that is not UTF-8 is refused as unreadable: std's ZON reader panicked on a character literal whose UTF-8 sequence is cut short (`'\xe2\x82'`), found by the hardened profile's fuzzing.

### Changed

- aegis 0.1.14 (from 0.1.6), the version the development build selects since preflight 0.10.0.
- Developed with preflight 0.10.0 (from 0.5.3): Z026 gated, every test under preflight's runner, the caller checked against its plan, a test leaving its output held failing, and the API-diff check; bay met each with nothing to change.
- The hardened profile: the release tier runs the suite with safety on, fuzzes its properties, and runs it under ThreadSanitizer.
- The end-to-end tests run where bay is built for the host it runs on: they run the host's Zig, which the riscv64 kernel's leg has none of; that leg runs the unit tests.

## [0.1.14] - 2026-10-17

### Fixed

- A command that writes pins (`add`, `remove`, `update`, `upgrade`) and is then refused by the graph leaves the manifest as it was: the edit is tidied and resolved in memory, the package's own revision read from it, and written once, only when it resolves. `bay add ../dir` of a path dependency whose pins were behind the selection wrote the pin, then refused.
- README: the install section says what is true (from source; `zig build dist` builds the six host programs), and `bay update` is shown moving along a release line.

## [0.1.13] - 2026-10-14

### Fixed

- A fetched package, the store's and `bay vendor`'s, is unpacked under a `--pkg-dir` relative to the build Zig runs, and the development build's is `zig-pkg` relative to the package: Zig 0.17 makes the path dependencies of a package it unpacks under an absolute one absolute, then refuses them ("expected path relative to build root"), which bay 0.1.12's fetch met in ghostty's `pkg/` packages.

### Changed

- The manifest parser's fuzz test is a shakedown `check` property over its examples with a few edits, as every package's are, where it was a fuzz test of std's: it runs as many seeded cases in every test run and shrinks what fails. The tests are the development build's, `bay test`, with shakedown a development dependency; `zig build` builds the program alone.

## [0.1.12] - 2026-10-14

### Fixed

- A package pinned by an archive URL is fetched as a build fetches it, as the one dependency of a scratch build. `zig fetch <url>` in Zig 0.17.0 keeps an archive's top directory in the copy it stores in Zig's cache while printing the hash without it, so every later build unpacked other content and refused the pin ("hash mismatch ... the fetched package has N-V-..."); ghostty's dependencies in morse's and visor's conformance builds met it. A copy an earlier bay left in a cache (`p/<hash>.tar.gz` holding one more directory) is not repaired: delete it.

## [0.1.11] - 2026-10-14

### Fixed

- `bay --workspace update`, `upgrade`, `add` and `remove` write every member before any is tidied, then tidy them all: a member tidied first resolved against members not yet moved, and was refused for a mix of lines. `--no-tidy` leaves the tidy to a later `bay tidy` by hand too.

### Changed

- Pins aegis 0.1.6, ensign 0.2.2.

## [0.1.10] - 2026-10-13

### Fixed

- `build.zig` configures on Zig master, where `standardOptimizeOption` returns an optional mode: the build functions take `?std.lang.Optimize`, which 0.17 passes as well.

### Changed

- Pins aegis 0.1.5.

## [0.1.9] - 2026-10-13

### Added

- `bay audit`: each package the builds select, checked against its repository's published security advisories on GitHub (with `GITHUB_TOKEN` when set) and against its own newest release's retractions; it fails on any finding, so CI can gate on it.
- `bay completions <shell>`: the completion script for bash, zsh, fish or PowerShell.
- `bay --help` and `bay <command> --help`: help for every command, generated with the command line itself.

### Changed

- The command line is read by [ensign](https://github.com/pedronaugusto/ensign) from one declaration: mistakes are named with the nearest command or option, `--locked` is accepted after the command too, and `--jobs` (`-j`) takes 1 to 4096. A new dependency: ensign.
- `bay --workspace` runs each member after the members it is developed with too, so a member whose gate runs a tool released in the same workspace (a linter, preflight) lands after it; a development dependency that would close a ring is left out, and that member uses the release it pins.

### Fixed

- `bay remove <name>` finds a development pin without `--dev` when the name is only there; a name in both lists keeps its development pin unless `--dev` names it.
- `bay add https://host/owner/repo`, a repository's page URL, adds the git repository there (Zig fetched it as a file and refused its HTML); a git URL with no ref is pinned at its newest release, or the default branch where there is none.

## [0.1.8] - 2026-10-13

### Fixed

- A test of the train itself: a dependent landed from a scratch checkout pins its dependency's new release.
- A workspace member checked out a second time (a landing's scratch worktree, another clone) is that member, not a second package beside it: the stale copy replaced the one being built, so `tidy` there pinned what the stale copy pinned and left a landing behind a dependency's new release. A raise that would lower a pin is refused, naming both versions.

### Changed

- Pins aegis 0.1.3.

## [0.1.7] - 2026-10-12

### Fixed

- A path dependency that is no workspace member is refused while its own pins are behind the selection, as a member is: Zig builds it from its directory with its manifest's pins, which no fork rewrites, so it built stale versions without a word.

## [0.1.6] - 2026-10-12

### Fixed

- A workspace member a build reaches by its directory is refused while its own pins are behind the selection, and when a pin by hash reaches it as well: Zig builds a path dependency with its own manifest's pins and cannot fork it, so 0.1.5 built the stale pins without a word, or the member twice. `bay --workspace tidy` settles the first.
- A workspace is one graph for `.coexist` too: the packages every member names may keep two lines, where only the package being built was read. A package naming itself there is refused.

## [0.1.5] - 2026-10-12

### Fixed

- A workspace member a build reaches only by a path, at the member's own directory, is no longer given a `--fork`: Zig refuses a fork that matches no package it fetched, so the build failed. bay forks only the packages a build fetches by hash.

### Changed

- Pins aegis 0.1.2.

## [0.1.4] - 2026-10-12

### Added

- `bay upgrade [name...]` pins each dependency named, or every one with a git URL, at the newest release tag of its repository that its newest release does not retract, across lines and from a bare commit too, in the list it is in. A repository with no release tag stays as it is, and is said to.
- `bay add` takes several URLs. It pins all of them, then tidies once, as `bay upgrade` does, so packages that pin each other can move together.

### Fixed

- `bay add <url>` for a dependency already pinned keeps it in the list it is in. Without `--dev` it wrote into `.dependencies` even when the package was pinned only in `.dev_dependencies`, and ended up in both; `--dev` now only chooses the list of a dependency not pinned yet.

### Changed

- Pins aegis 0.1.1 and preflight 0.3.4.

## [0.1.3] - 2026-10-12

### Fixed

- `bay add <url>?ref=<tag>` pins the commit the tag names. A `git+https` URL went to `zig fetch` as given, and Zig reads a ref only from the fragment, so it fetched HEAD and the pin recorded the tag beside the head's commit; the two agreed only while the tag was at the head.

## [0.1.2] - 2026-10-12

### Fixed

- A fork is named to Zig by its absolute path. A relative one was read against a different directory once Zig had fetched a package from a remote and configured again, and a cold development build of a package its own tools pin failed with `FileSystemFailure`.

### Added

- A `check` step, in the package build and the development build: the program and the tests compiled, nothing run, as the release tier compiles a package in ReleaseSmall.

## [0.1.1] - 2026-10-12

### Fixed

- A development build runs in the package's directory, as the package build does, so a test or tool it runs reads the package's files by their path in it; it ran in `.zig-cache/bay`, where none of them is.

## [0.1.0] - 2026-10-12

### Added

- `.dev_dependencies` beside `.dependencies`, and the development build that runs a package's `dev` function with them. The development build has the package's own dependencies too, as a crate's tests have its dependencies in Cargo: a dependency the package ships and develops with is listed once, and a name pinned differently in both lists is refused.
- One version of each package, as Go selects it (Minimal Version Selection): every revision the graph reaches is read, and each package builds at the highest `.version` any of them pins, whatever the order or depth they are found in; the package under development wins over every revision of itself. Zig gets a graph with each package once, a dependency whose pins differ built from a copy with only its pins rewritten (`zig build --fork`). Two contents claiming one version, two lines of one package, a package that is a directory in one place and pinned in another, a coexisting line that needs a fork, and a ring are refused in a sentence that names who asks.
- `bay tidy` writes the package's own pins to the selection; a build that disagrees stops; `bay --locked` never writes a manifest; `add`, `remove` and `update` tidy. Manifests are written whole, never half.
- Workspaces (`bay.work`): every member is built from its directory, and the workspace resolves as one graph with every member's development in it. `bay tidy` pins each member the package depends on at its release, the tag of the member's own `.version`; a member whose pins are behind builds from a copy of its tree with them rewritten, so no command writes outside its package.
- `bay --workspace [--jobs <n>] <command>`: the command in every member, each after the members it ships with and the rest at once; a failure skips what depends on it.
- `.overrides`, `.coexist`, and `.retracted`: a newer release withdraws versions, as Go's `retract`; `bay outdated` names a withdrawn version in use and `bay update` never moves to one.
- `bay update` follows a recorded ref: a branch to its head, a release tag to the newest release on its line.
- `git+ssh://` and `git+file://` dependencies, fetched with the system's git to the hash Zig gives the same tree; a tree's paths stay inside it.
- The exact Zig a package names (`.zig_version`, else `.minimum_zig_version`, 0.17.0 or newer), downloaded from ziglang.org and verified against the index's SHA-256 and Zig's minisign key. With no Zig named or on the `PATH`, bay starts a package with the Zig it was built with, installed as any other.
- `bay tree` with `--why` and `--duplicates`, `bay outdated`, `bay licenses [--dev]`, `bay locate` and `bay version`.
- `bay vendor`: Zig unpacks every package the graph reads into the project's `zig-pkg`, which both builds read, so a project resolves and builds with no remote reachable.
- `bay <step>` resolves and fetches before it looks for the step; a build runs in its own root, where Zig reads every path of it.
- `bay new`, `init`, `add`, `remove`, `update`, `list`, `fetch`, and `bay dev`; bay sets `BAY` to itself for what it runs.
- `bay install`, `install --list`, `install --update` and `uninstall`: global installs, as `cargo install` makes them, built as anything depending on the package would build it, without its development, and recorded by absolute place.
- `zig build dist`: the release programs for Linux, macOS and Windows on x86_64 and aarch64.
- Paths in a manifest bay writes use `/` on every host; on Windows links to directories are made as such, and a running program is moved aside before an install replaces it.

[Unreleased]: https://github.com/pedronaugusto/bay/compare/v0.7.1...HEAD
[0.7.1]: https://github.com/pedronaugusto/bay/compare/v0.7.0...v0.7.1
[0.7.0]: https://github.com/pedronaugusto/bay/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/pedronaugusto/bay/compare/v0.5.5...v0.6.0
[0.5.5]: https://github.com/pedronaugusto/bay/compare/v0.5.4...v0.5.5
[0.5.4]: https://github.com/pedronaugusto/bay/compare/v0.5.3...v0.5.4
[0.5.3]: https://github.com/pedronaugusto/bay/compare/v0.5.2...v0.5.3
[0.5.2]: https://github.com/pedronaugusto/bay/compare/v0.5.1...v0.5.2
[0.5.1]: https://github.com/pedronaugusto/bay/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/pedronaugusto/bay/compare/v0.4.3...v0.5.0
[0.4.3]: https://github.com/pedronaugusto/bay/compare/v0.4.2...v0.4.3
[0.4.2]: https://github.com/pedronaugusto/bay/compare/v0.4.1...v0.4.2
[0.4.1]: https://github.com/pedronaugusto/bay/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/pedronaugusto/bay/compare/v0.3.2...v0.4.0
[0.3.2]: https://github.com/pedronaugusto/bay/compare/v0.3.1...v0.3.2
[0.3.1]: https://github.com/pedronaugusto/bay/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/pedronaugusto/bay/compare/v0.2.2...v0.3.0
[0.2.2]: https://github.com/pedronaugusto/bay/compare/v0.2.1...v0.2.2
[0.2.1]: https://github.com/pedronaugusto/bay/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/pedronaugusto/bay/compare/v0.1.21...v0.2.0
[0.1.21]: https://github.com/pedronaugusto/bay/compare/v0.1.20...v0.1.21
[0.1.20]: https://github.com/pedronaugusto/bay/compare/v0.1.19...v0.1.20
[0.1.19]: https://github.com/pedronaugusto/bay/compare/v0.1.18...v0.1.19
[0.1.18]: https://github.com/pedronaugusto/bay/compare/v0.1.17...v0.1.18
[0.1.17]: https://github.com/pedronaugusto/bay/compare/v0.1.16...v0.1.17
[0.1.16]: https://github.com/pedronaugusto/bay/compare/v0.1.15...v0.1.16
[0.1.15]: https://github.com/pedronaugusto/bay/compare/v0.1.14...v0.1.15
[0.1.14]: https://github.com/pedronaugusto/bay/compare/v0.1.13...v0.1.14
[0.1.13]: https://github.com/pedronaugusto/bay/compare/v0.1.10...v0.1.13
[0.1.10]: https://github.com/pedronaugusto/bay/compare/v0.1.9...v0.1.10
[0.1.9]: https://github.com/pedronaugusto/bay/compare/v0.1.8...v0.1.9
[0.1.8]: https://github.com/pedronaugusto/bay/compare/v0.1.7...v0.1.8
[0.1.7]: https://github.com/pedronaugusto/bay/compare/v0.1.6...v0.1.7
[0.1.6]: https://github.com/pedronaugusto/bay/compare/v0.1.5...v0.1.6
[0.1.5]: https://github.com/pedronaugusto/bay/compare/v0.1.4...v0.1.5
[0.1.4]: https://github.com/pedronaugusto/bay/compare/v0.1.3...v0.1.4
[0.1.3]: https://github.com/pedronaugusto/bay/compare/v0.1.2...v0.1.3
[0.1.2]: https://github.com/pedronaugusto/bay/compare/v0.1.1...v0.1.2
[0.1.1]: https://github.com/pedronaugusto/bay/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/pedronaugusto/bay/releases/tag/v0.1.0
