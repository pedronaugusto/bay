//! GitHub's REST API as bay uses it: the release a version's tag is published
//! as, with its notes and the programs the package ships. GITHUB_TOKEN
//! authorizes it; GITHUB_API_URL, as GitHub's own runners set it, names another
//! server (GitHub Enterprise, or a test's).
const std = @import("std");
const aegis = @import("aegis");
const strand = @import("strand");
const Io = std.Io;
const download = @import("download.zig");
const intake = @import("intake.zig");

pub const default_api = "https://api.github.com";

/// The `owner/repo` a remote on github.com names: `git@github.com:o/r.git`,
/// `ssh://git@github.com/o/r`, `https://github.com/o/r`. Null for any other
/// host or shape.
pub fn slug(url: []const u8) ?[]const u8 {
    const path = for ([_][]const u8{ "git@github.com:", "ssh://git@github.com/", "git+ssh://git@github.com/", "https://github.com/", "git+https://github.com/" }) |prefix| {
        if (std.mem.startsWith(u8, url, prefix)) break url[prefix.len..];
    } else return null;
    const bare = std.mem.trimEnd(u8, path[0 .. std.mem.findAny(u8, path, "?#") orelse path.len], "/");
    const named = if (std.mem.endsWith(u8, bare, ".git")) bare[0 .. bare.len - ".git".len] else bare;
    const slash = std.mem.findScalar(u8, named, '/') orelse return null;
    if (slash == 0 or slash == named.len - 1 or std.mem.findScalarPos(u8, named, slash + 1, '/') != null) return null;
    return named;
}

test "a GitHub remote names its repository in each form; another host or a deeper path names none" {
    for ([_][]const u8{ "git@github.com:o/r.git", "git@github.com:o/r", "ssh://git@github.com/o/r", "https://github.com/o/r.git", "git+https://github.com/o/r?ref=v1#abc" }) |url| try std.testing.expectEqualStrings("o/r", slug(url).?);
    for ([_][]const u8{ "git@gitlab.com:o/r.git", "https://github.com/o", "https://github.com/o/r/x", "git@github.com:/r" }) |url| try std.testing.expect(slug(url) == null);
}

/// A program a release carries, under the name a download asks for.
pub const Asset = struct { name: []const u8, bytes: []const u8 };

/// The name of a release's sums.
pub const sums_name = "SHA256SUMS";

/// The `SHA256SUMS` a release carries beside its programs: each program's
/// SHA-256 and its name, as `sha256sum` writes and `sha256sum -c` checks,
/// sorted by name.
pub fn sums(a: std.mem.Allocator, assets: []const Asset) ![]const u8 {
    const sorted = try a.dupe(Asset, assets);
    defer a.free(sorted);
    // A release's assets have distinct names.
    std.mem.sortUnstable(Asset, sorted, {}, struct {
        fn less(_: void, x: Asset, y: Asset) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    }.less);
    var out: Io.Writer.Allocating = .init(a);
    for (sorted) |asset| {
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(asset.bytes, &digest, .{});
        try out.writer.print("{s}  {s}\n", .{ &std.fmt.bytesToHex(digest, .lower), asset.name });
    }
    return out.toOwnedSlice();
}

test "SHA256SUMS lists each program's digest and name, sorted, as sha256sum writes them" {
    const text = try sums(std.testing.allocator, &.{ .{ .name = "b", .bytes = "" }, .{ .name = "a", .bytes = "abc" } });
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  a\n" ++
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855  b\n",
        text,
    );
}

pub const Api = struct {
    client: *download.Client,
    a: std.mem.Allocator,
    /// The API's base, `https://api.github.com` or GITHUB_API_URL.
    base: []const u8,
    token: []const u8,
    /// How long a request waits for all of its answer (`download.within`), then unanswered.
    deadline: download.Wait = download.answer_deadline,
};

/// What bay reads of a release GitHub holds (`release` in GitHub's schema, where none of these
/// is nullable), as `GET /repos/{owner}/{repo}/releases/tags/{tag}` and `POST .../releases`
/// answer it. Every field bay does not read is left unread.
pub const Release = struct {
    id: u64,
    upload_url: []const u8,
    html_url: []const u8 = "",
    assets: []const Held = &.{},
    /// The notes; nullable.
    body: ?[]const u8 = null,

    pub const Held = struct {
        id: u64 = 0,
        name: []const u8,
        /// `uploaded` once GitHub has all of it; `starter` where its upload was cut off, a file no
        /// one can download whose name takes no other upload until it is deleted.
        state: []const u8 = "uploaded",
        /// How many bytes it is; null where an answer leaves it out.
        size: ?u64 = null,
        /// `sha256:` and the SHA-256 of its bytes; nullable, for one uploaded before GitHub kept it.
        digest: ?[]const u8 = null,

        /// Whether it is `bytes`, by its digest, or by its size alone where GitHub holds none.
        fn is(held: Held, bytes: []const u8) bool {
            const digest = held.digest orelse return (held.size orelse bytes.len) == bytes.len;
            const named = "sha256:";
            if (!std.mem.startsWith(u8, digest, named)) return false;
            var own: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &own, .{});
            return std.mem.eql(u8, digest[named.len..], &std.fmt.bytesToHex(own, .lower));
        }
    };
};

/// A release as GitHub answers it.
pub fn readRelease(a: std.mem.Allocator, body: []const u8) !Release {
    return strand.json.parseLeaky(Release, a, body, .{ .ignore_unknown_fields = true });
}

pub const Error = error{ OutOfMemory, GitHub };

/// What went wrong with a request, for the caller to say.
pub const Problem = struct { what: []const u8 = "" };

/// The release for `tag` in `repository`, made with `notes` where GitHub holds
/// none, and given each of `assets` it does not hold whole yet: a run that stopped
/// part way is finished, never made twice, an upload it left cut off deleted and
/// sent again. Where `assets` hold its sums and GitHub does not yet, a program it holds whole
/// with other bytes (another build of it) is sent again too, so the sums are of what it holds.
/// A release that is not `latest` (a patch on an older line) leaves the repository's latest
/// release as it is. Returns the release's page.
pub fn publish(api: Api, repository: []const u8, tag: []const u8, notes: []const u8, latest: bool, assets: []const Asset, problem: *Problem) Error![]const u8 {
    const a = api.a;
    const at_tag = try a.print("{s}/repos/{s}/releases/tags/{s}", .{ api.base, repository, tag });
    const release: Release = found: {
        const held = try request(api, .GET, at_tag, null, "application/json", problem);
        if (held.status == .ok) break :found try parse(a, held.body, at_tag, problem);
        if (held.status != .not_found) return fail(a, problem, "{s} answered {d}: {s}", .{ at_tag, @backingInt(held.status), held.body });
        const releases = try a.print("{s}/repos/{s}/releases", .{ api.base, repository });
        const made = try request(api, .POST, releases, try releaseBody(a, tag, notes, latest, problem), "application/json", problem);
        if (made.status != .created) return fail(a, problem, "{s} answered {d}: {s}", .{ releases, @backingInt(made.status), made.body });
        break :found try parse(a, made.body, releases, problem);
    };
    // `upload_url` is a URI template: the part before `{?name,label}` takes the name.
    const upload = release.upload_url[0 .. std.mem.findScalar(u8, release.upload_url, '{') orelse release.upload_url.len];
    const sums_wait = for (release.assets) |one| {
        if (std.mem.eql(u8, one.name, sums_name) and std.mem.eql(u8, one.state, "uploaded")) break false;
    } else for (assets) |asset| {
        if (std.mem.eql(u8, asset.name, sums_name)) break true;
    } else false;
    for (assets) |asset| {
        const held: ?Release.Held = for (release.assets) |one| {
            if (std.mem.eql(u8, one.name, asset.name)) break one;
        } else null;
        if (held) |one| {
            if (std.mem.eql(u8, one.state, "uploaded") and (!sums_wait or one.is(asset.bytes))) continue;
            const stale = try a.print("{s}/repos/{s}/releases/assets/{d}", .{ api.base, repository, one.id });
            const gone = try request(api, .DELETE, stale, null, "application/json", problem);
            if (gone.status != .no_content and gone.status != .not_found) return fail(a, problem, "deleting {s}, to send it again, answered {d}: {s}", .{ asset.name, @backingInt(gone.status), gone.body });
        }
        if (!safeName(asset.name)) return fail(a, problem, "{s} is no name a release asset can take", .{asset.name});
        const url = try a.print("{s}?name={s}", .{ upload, asset.name });
        const sent = try request(api, .POST, url, asset.bytes, "application/octet-stream", problem);
        if (sent.status != .created) return fail(a, problem, "uploading {s} answered {d}: {s}", .{ asset.name, @backingInt(sent.status), sent.body });
    }
    return release.html_url;
}

/// The new release GitHub is asked to make: its tag, named by it, with `notes`, and whether it
/// becomes the repository's latest (GitHub makes a new release the latest unless told not to).
fn releaseBody(a: std.mem.Allocator, tag: []const u8, notes: []const u8, latest: bool, problem: *Problem) Error![]const u8 {
    return json(a, .{ .tag_name = tag, .name = tag, .body = notes, .make_latest = if (latest) "true" else "false" }, problem);
}

/// `value` as the JSON a request sends, written by strand's checked writer: text that is no
/// UTF-8 (notes read from a CHANGELOG) is refused by name, never sent as JSON GitHub would refuse.
fn json(a: std.mem.Allocator, value: anytype, problem: *Problem) Error![]const u8 {
    var body: Io.Writer.Allocating = .init(a);
    strand.json.write(&body.writer, value, .{}) catch |err| switch (err) {
        error.WriteFailed, error.OutOfMemory => return error.OutOfMemory,
        else => return fail(a, problem, "bay cannot send this to GitHub as JSON ({t})", .{err}),
    };
    return body.written();
}

test "a release on an older line asks GitHub to keep the latest release, and one on the default branch to be it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var problem: Problem = .{};
    try std.testing.expectEqualStrings("{\"tag_name\":\"v0.8.1\",\"name\":\"v0.8.1\",\"body\":\"Fixed.\",\"make_latest\":\"false\"}", try releaseBody(arena.allocator(), "v0.8.1", "Fixed.", false, &problem));
    try std.testing.expectEqualStrings("{\"tag_name\":\"v0.9.0\",\"name\":\"v0.9.0\",\"body\":\"New.\",\"make_latest\":\"true\"}", try releaseBody(arena.allocator(), "v0.9.0", "New.", true, &problem));
    // Notes that are no UTF-8 are refused by name, never sent for GitHub to refuse.
    try std.testing.expectError(error.GitHub, releaseBody(arena.allocator(), "v0.9.1", "caf\xe9", false, &problem));
    try std.testing.expectEqualStrings("bay cannot send this to GitHub as JSON (InvalidUtf8)", problem.what);
}

/// A name of letters, digits, `.`, `-` and `_`: one that needs no escaping in a
/// query, as `zig build dist`'s programs and SHA256SUMS are.
fn safeName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '-', '_' => {},
        else => return false,
    };
    return true;
}

fn parse(a: std.mem.Allocator, body: []const u8, url: []const u8, problem: *Problem) Error!Release {
    return readRelease(a, body) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail(a, problem, "{s} answered a release bay cannot read ({t})", .{ url, err }),
    };
}

fn fail(a: std.mem.Allocator, problem: *Problem, comptime format: []const u8, args: anytype) Error {
    problem.what = try a.print(format, args);
    return error.GitHub;
}

/// An answer of GitHub's API: its status, its body, the next page its `Link` header names, and
/// where its `Location` header sends the request, if any.
const Answer = struct { status: std.http.Status, body: []const u8, next: ?[]const u8 = null, location: ?[]const u8 = null };

/// The most redirects a request follows on the API, as `download.get` does.
const most_redirects = 3;

/// Whether `url` is of the API at `api.base`: the only place the token goes.
fn onApi(api: Api, url: []const u8) bool {
    return std.mem.startsWith(u8, url, api.base) and (url.len == api.base.len or url[api.base.len] == '/');
}

/// Whether `status` says the resource is at the answer's `Location`, which GitHub's API answers
/// for a repository renamed or moved to another owner, its new place named by its id.
fn moved(status: std.http.Status) bool {
    return switch (status) {
        .moved_permanently, .found, .temporary_redirect, .permanent_redirect => true,
        else => false,
    };
}

/// One request with the token and GitHub's media type; the answer's body is
/// kept up to 1 MiB, which is all a release's JSON or an error says.
fn request(api: Api, method: std.http.Method, url: []const u8, payload: ?[]const u8, content_type: []const u8, problem: *Problem) Error!Answer {
    return answered(api, method, url, payload, content_type, 1 << 20, problem);
}

/// `url` asked by `method`, with `payload` where there is one, its answer's body kept whole up to
/// `most` bytes. An answer that sends the request to another place on the API (a repository
/// renamed since its URL was written) is followed there, asked the same; one that sends it off
/// the API is refused, naming the place: the token goes nowhere else.
fn answered(api: Api, method: std.http.Method, url: []const u8, payload: ?[]const u8, content_type: []const u8, most: usize, problem: *Problem) Error!Answer {
    var at = url;
    for (0..most_redirects + 1) |_| {
        const answer = try answeredAt(api, method, at, payload, content_type, most, problem);
        if (!moved(answer.status)) return answer;
        const to = answer.location orelse return answer;
        if (!onApi(api, to)) return fail(api.a, problem, "{s} sends bay off the API, to {s}", .{ at, to });
        at = to;
    }
    return fail(api.a, problem, "{s} is redirected more than {d} times", .{ url, most_redirects });
}

/// One place of `answered`, asked: a body longer than `most` is refused, and one shorter than its
/// answer declares, as `download.get` refuses it.
fn answeredAt(api: Api, method: std.http.Method, url: []const u8, payload: ?[]const u8, content_type: []const u8, most: usize, problem: *Problem) Error!Answer {
    const a = api.a;
    if (api.client.network.offline) return fail(a, problem, "{s} is on a network, and this run reaches none", .{url});
    // A payload (a release's program) adds a second for each 64 KiB it sends.
    const sends: u32 = @intCast(@min(if (payload) |sent| sent.len / (64 << 10) else 0, std.math.maxInt(u32)));
    const deadline = api.client.network.within(api.deadline).saturatingAdd(download.Wait.literal("1s").saturatingMul(sends));
    // Given `deadline` for all of its answer: a connection gone silent is a look unanswered,
    // which the caller looks again after, where it would wait on it for good.
    const routed = api.client.route(std.Uri.parse(url) catch return fail(a, problem, "{s} is not a URL", .{url}));
    return download.keptAlive(routed, method, deadline, askOnce, .{ api, method, url, payload, content_type, most, problem }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // Said already (`askOnce`).
        error.GitHub => error.GitHub,
        error.StreamTooLong => fail(a, problem, "{s} answered more than {d} bytes", .{ url, most }),
        error.Timeout => fail(a, problem, "{s} did not answer within {f}", .{ url, deadline }),
        else => fail(a, problem, "could not reach {s}: {t}", .{ url, err }),
    };
}

/// One try of `answeredAt`.
fn askOnce(api: Api, method: std.http.Method, url: []const u8, payload: ?[]const u8, content_type: []const u8, most: usize, problem: *Problem) anyerror!Answer {
    const a = api.a;
    const headers = [_]std.http.Header{
        .{ .name = "accept", .value = "application/vnd.github+json" },
        .{ .name = "x-github-api-version", .value = "2022-11-28" },
    };
    const uri = try std.Uri.parse(url);
    var asked = try api.client.route(uri).request(method, uri, .{
        .headers = .{
            .content_type = .{ .override = content_type },
            .user_agent = .{ .override = "bay" },
            // The body as it is sent: the length its answer declares is its own.
            .accept_encoding = .{ .override = "identity" },
            // With no token, GitHub answers what it shows anyone: a public repository's runs and releases.
            .authorization = if (api.token.len == 0) .omit else .{ .override = try a.print("Bearer {s}", .{api.token}) },
        },
        .extra_headers = &headers,
        // A redirect is answered, not followed by std, which would take the token wherever it
        // leads: `answered` follows one on the API alone.
        .redirect_behavior = .unhandled,
    });
    defer asked.deinit();
    if (payload) |bytes| {
        asked.transfer_encoding = .{ .content_length = bytes.len };
        var sending = try asked.sendBodyUnflushed(&.{});
        try sending.writer.writeAll(bytes);
        try sending.end();
        try asked.connection.?.flush(); // safe: a request holds its connection until deinit
    } else try asked.sendBodiless();
    var head_buffer: [16 * 1024]u8 = undefined;
    var response = try asked.receiveHead(&head_buffer);
    // Read before the body, which reuses what the head is held in.
    const status = response.head.status;
    // An answer of no content ends at its head and gives no length (RFC 9112 6.3), which std
    // reads as a body that lasts until the connection closes.
    if (status == .no_content) response.head.content_length = 0;
    const whole = download.declared(&response.head);
    const location = if (response.head.location) |to| try a.dupe(u8, to) else null;
    var next: ?[]const u8 = null;
    var fields = response.head.iterateHeaders();
    while (fields.next()) |field| if (std.ascii.eqlIgnoreCase(field.name, "link")) {
        if (nextLink(field.value)) |to| next = try a.dupe(u8, to);
    };
    var transfer_buffer: [64]u8 = undefined;
    const body = response.reader(&transfer_buffer).allocRemaining(a, .limited(most)) catch |err| switch (err) {
        error.ReadFailed => return response.bodyErr() orelse error.ReadFailed,
        else => |e| return e,
    };
    if (whole) |bytes| if (body.len != bytes) return fail(a, problem, "{s} sent {d} of the {d} bytes it declared before its connection ended", .{ url, body.len, bytes });
    return .{ .status = status, .body = body, .next = next, .location = location };
}

/// A workflow run as bay reads it: which commit it ran on, where it stands, and how it ended.
/// Each field GitHub's schema (`workflow-run`) allows to be null is optional here, and every
/// field bay does not read is left unread: a run GitHub answers is never one bay cannot read.
pub const Run = struct {
    id: u64,
    head_sha: []const u8,
    /// The branch it ran on. Nullable.
    head_branch: ?[]const u8 = null,
    /// `queued`, `in_progress`, `completed` (and GitHub's waiting states). Nullable.
    status: ?[]const u8 = null,
    /// Set once completed: `success`, `failure`, `cancelled`, `timed_out`, and the rest. Nullable.
    conclusion: ?[]const u8 = null,
    html_url: []const u8 = "",
    created_at: []const u8 = "",
    /// Which attempt of the run this is: one, then one more for each re-run.
    run_attempt: u32 = 1,
    /// The repository it ran in, and the one its code is of. The second is null where that one is
    /// gone.
    repository: ?Named = null,
    head_repository: ?Named = null,

    const Named = struct { id: u64 };

    pub fn completed(ran: Run) bool {
        return std.mem.eql(u8, ran.status orelse return false, "completed");
    }

    /// Whether it is of the repository's own code: a repository lists the runs another one's pull
    /// request starts too. A run that does not name both repositories is not.
    pub fn own(ran: Run) bool {
        const ran_in = ran.repository orelse return false;
        const code_of = ran.head_repository orelse return false;
        return ran_in.id == code_of.id;
    }
};

/// One job of a run, as the runs a batch dispatches are paced by it: its name, where it stands,
/// and the runner it asks for. Every field bay does not read is left unread.
pub const Job = struct {
    name: []const u8,
    status: []const u8,
    /// The labels its `runs-on` asks a runner for (`macos-latest`, `ubuntu-24.04`, …).
    labels: []const []const u8 = &.{},

    /// Holding a runner, or waiting for one: queued, waiting or in progress, not completed.
    pub fn active(job: Job) bool {
        return !std.mem.eql(u8, job.status, "completed");
    }

    /// Asks for a macOS runner, which the account has fewer of.
    pub fn onMacos(job: Job) bool {
        for (job.labels) |label| if (std.mem.startsWith(u8, label, "macos")) return true;
        return false;
    }
};

/// A run as GitHub's `GET /repos/{owner}/{repo}/actions/runs/{id}` answers it.
pub fn readRun(a: std.mem.Allocator, body: []const u8) !Run {
    return strand.json.parseLeaky(Run, a, body, .{ .ignore_unknown_fields = true });
}

/// The jobs as `GET /repos/{owner}/{repo}/actions/runs/{id}/jobs` answers them.
pub fn readJobs(a: std.mem.Allocator, body: []const u8) ![]const Job {
    const Listing = struct { jobs: []const Job = &.{} };
    return (try strand.json.parseLeaky(Listing, a, body, .{ .ignore_unknown_fields = true })).jobs;
}

/// The runs as `GET /repos/{owner}/{repo}/actions/runs` answers them.
pub fn readRuns(a: std.mem.Allocator, body: []const u8) ![]const Run {
    const Listing = struct { workflow_runs: []const Run = &.{} };
    return (try strand.json.parseLeaky(Listing, a, body, .{ .ignore_unknown_fields = true })).workflow_runs;
}

/// How many runs `GET /repos/{owner}/{repo}/actions/runs` holds in all (`total_count`), where
/// its page shows only the first.
pub fn readRunCount(a: std.mem.Allocator, body: []const u8) !u64 {
    const Listing = struct { total_count: u64 = 0 };
    return (try strand.json.parseLeaky(Listing, a, body, .{ .ignore_unknown_fields = true })).total_count;
}

/// The repositories as `GET /user/repos` and `GET /users/{owner}/repos` answer them, `owner/name`
/// each.
pub fn readRepositories(a: std.mem.Allocator, body: []const u8) ![]const []const u8 {
    const Listed = struct { full_name: []const u8 };
    const listed = try strand.json.parseLeaky([]const Listed, a, body, .{ .ignore_unknown_fields = true });
    const names = try a.alloc([]const u8, listed.len);
    for (listed, names) |one, *name| name.* = one.full_name;
    return names;
}

/// The repositories `owner` holds, `owner/name` each, all of whose runs take the account's
/// runners. With a token of `owner`'s, every one (`GET /user/repos?affiliation=owner`), private
/// ones included; else, or with another user's token, the public ones (`GET /users/{owner}/repos`).
/// An owner is one name whatever its case, as GitHub takes it: a remote's URL may write it in
/// another than GitHub answers.
pub fn repositories(api: Api, owner: []const u8, problem: *Problem) Error![]const []const u8 {
    const a = api.a;
    var held: std.ArrayList([]const u8) = .empty;
    const prefix = try a.print("{s}/", .{owner});
    if (api.token.len != 0) {
        for (try listing(api, []const u8, readRepositories, "repositories", "{s}/user/repos?affiliation=owner", .{api.base}, problem)) |name| {
            if (std.ascii.startsWithIgnoreCase(name, prefix)) try held.append(a, name);
        }
    }
    if (held.items.len == 0) {
        for (try listing(api, []const u8, readRepositories, "repositories", "{s}/users/{s}/repos?type=owner", .{ api.base, owner }, problem)) |name| {
            if (std.ascii.startsWithIgnoreCase(name, prefix)) try held.append(a, name);
        }
    }
    return held.items;
}

/// The most entries a page of a listing holds, which bay asks each for.
const page_size = 100;

/// The most bytes a page's body holds: a hundred advisories, each with its description, run to a
/// few hundred KiB.
const page_bytes = 8 << 20;

/// Every entry of a GitHub listing at `url_format` read by `read`, page after page as each
/// page's `Link` header names the next (`rel="next"`), GitHub's paging whether a listing counts
/// its pages or passes a cursor (a repository's advisories). A listing read as its first page
/// alone loses what comes after it: a run's artifacts past the hundredth, which `bay release`
/// attaches (preflight's release run keeps 43). A next page is asked only of the API: the token
/// goes nowhere else.
fn listing(api: Api, comptime T: type, comptime read: anytype, comptime what: []const u8, comptime url_format: []const u8, url_args: anytype, problem: *Problem) Error![]const T {
    const a = api.a;
    var held: std.ArrayList(T) = .empty;
    const join = if (comptime std.mem.findScalar(u8, url_format, '?') == null) "?" else "&";
    var url: []const u8 = try a.print(url_format ++ join ++ "per_page={d}", url_args ++ .{page_size});
    while (true) {
        const answer = try answered(api, .GET, url, null, "application/json", page_bytes, problem);
        if (answer.status != .ok) return fail(a, problem, "{s} answered {d}: {s}", .{ url, @backingInt(answer.status), answer.body });
        try held.appendSlice(a, read(a, answer.body) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return fail(a, problem, "{s} answered " ++ what ++ " bay cannot read ({t})", .{ url, err }),
        });
        const next = answer.next orelse return held.items;
        if (!onApi(api, next)) return fail(a, problem, "{s} names its next page off the API, at {s}", .{ url, next });
        url = next;
    }
}

/// The URL a `Link` header names as the next page (`<url>; rel="next"`), or null.
fn nextLink(value: []const u8) ?[]const u8 {
    var links = std.mem.splitScalar(u8, value, ',');
    while (links.next()) |raw| {
        const link = std.mem.trim(u8, raw, " ");
        if (link.len == 0 or link[0] != '<') continue;
        const end = std.mem.findScalar(u8, link, '>') orelse continue;
        var params = std.mem.splitScalar(u8, link[end + 1 ..], ';');
        while (params.next()) |param| {
            if (std.mem.eql(u8, std.mem.trim(u8, param, " "), "rel=\"next\"")) return link[1..end];
        }
    }
    return null;
}

test "a Link header's next page is the one it names rel=\"next\", whatever order it gives them in" {
    try std.testing.expectEqualStrings("https://api.github.com/repos/o/r/security-advisories?per_page=100&after=Y3Vyc29y", nextLink("<https://api.github.com/repos/o/r/security-advisories?per_page=100&after=Y3Vyc29y>; rel=\"next\"").?);
    try std.testing.expectEqualStrings("https://api.github.com/x?page=3", nextLink("<https://api.github.com/x?page=1>; rel=\"prev\", <https://api.github.com/x?page=3>; rel=\"next\", <https://api.github.com/x?page=9>; rel=\"last\"").?);
    try std.testing.expectEqual(null, nextLink("<https://api.github.com/x?page=1>; rel=\"first\", <https://api.github.com/x?page=2>; rel=\"prev\""));
    try std.testing.expectEqual(null, nextLink(""));
}

/// Whether `repository` has ever run a workflow: one that has not runs nothing now either.
pub fn hasRuns(api: Api, repository: []const u8, problem: *Problem) Error!bool {
    const a = api.a;
    const url = try a.print("{s}/repos/{s}/actions/runs?per_page=1", .{ api.base, repository });
    const answer = try request(api, .GET, url, null, "application/json", problem);
    if (answer.status != .ok) return fail(a, problem, "{s} answered {d}: {s}", .{ url, @backingInt(answer.status), answer.body });
    return (readRunCount(a, answer.body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(a, problem, "{s} answered runs bay cannot read ({t})", .{ url, err }),
    }) != 0;
}

/// The runs of `repository` going now, queued or in progress, each once. The queued ones are
/// asked first: a run that starts between the two answers is then in both, where the other
/// order would leave it out of both.
pub fn runsGoing(api: Api, repository: []const u8, problem: *Problem) Error![]const Run {
    const a = api.a;
    var going: std.ArrayList(Run) = .empty;
    for ([_][]const u8{ "queued", "in_progress" }) |status| {
        for (try listing(api, Run, readRuns, "runs", "{s}/repos/{s}/actions/runs?status={s}", .{ api.base, repository, status }, problem)) |one| {
            for (going.items) |*held| {
                if (held.id != one.id) continue;
                held.* = one;
                break;
            } else try going.append(a, one);
        }
    }
    return going.items;
}

/// Starts `workflow` (its file name, `ci.yml`) on `ref` with `inputs` (a JSON object), as its
/// `workflow_dispatch` takes them. GitHub answers no run: `newestRun` finds it.
pub fn dispatch(api: Api, repository: []const u8, workflow: []const u8, ref: []const u8, inputs: []const u8, problem: *Problem) Error!void {
    const a = api.a;
    const url = try a.print("{s}/repos/{s}/actions/workflows/{s}/dispatches", .{ api.base, repository, workflow });
    const body = try a.print("{{\"ref\":{s},\"inputs\":{s}}}", .{ try json(a, ref, problem), inputs });
    const sent = try request(api, .POST, url, body, "application/json", problem);
    if (sent.status != .no_content) return fail(a, problem, "{s} answered {d}: {s}", .{ url, @backingInt(sent.status), sent.body });
}

/// The newest run dispatched on `branch` at `head_sha` created at or after `since` (GitHub's
/// `YYYY-MM-DDTHH:MM:SSZ`, which orders as text), or null while GitHub shows none yet.
pub fn newestRun(api: Api, repository: []const u8, branch: []const u8, head_sha: []const u8, since: []const u8, problem: *Problem) Error!?Run {
    const a = api.a;
    var encoded: Io.Writer.Allocating = .init(a);
    for (branch) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '-', '_', '~' => encoded.writer.writeByte(byte) catch return error.OutOfMemory,
        else => encoded.writer.print("%{X:0>2}", .{byte}) catch return error.OutOfMemory,
    };
    const url = try a.print("{s}/repos/{s}/actions/runs?branch={s}&event=workflow_dispatch&per_page=20", .{ api.base, repository, encoded.written() });
    const answer = try request(api, .GET, url, null, "application/json", problem);
    if (answer.status != .ok) return fail(a, problem, "{s} answered {d}: {s}", .{ url, @backingInt(answer.status), answer.body });
    const listed = readRuns(a, answer.body) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(a, problem, "{s} answered runs bay cannot read ({t})", .{ url, err }),
    };
    var newest: ?Run = null;
    for (listed) |one| {
        if (!std.mem.eql(u8, one.head_sha, head_sha)) continue;
        if (std.mem.order(u8, one.created_at, since) == .lt) continue;
        if (newest == null or one.id > newest.?.id) newest = one;
    }
    return newest;
}

/// An artifact a run uploaded, as bay reads it: its name, whether GitHub has let it expire, and
/// the run that made it, with the commit that run ran on, the repository it ran in and the one
/// its code is of.
pub const Artifact = struct {
    /// GitHub's id of it, which its download is asked by; 0 where an answer leaves it out.
    id: u64 = 0,
    name: []const u8,
    expired: bool = false,
    workflow_run: ?struct { id: u64, head_sha: []const u8 = "", repository_id: ?u64 = null, head_repository_id: ?u64 = null } = null,

    /// Whether a run of the repository's own code made it, at `commit` where one is given. A
    /// repository keeps the artifacts of the runs another one's pull request starts too, under
    /// whatever name that code gives them, so an artifact proves a release, or is a file of one,
    /// only where this holds. A run that does not name both repositories is refused.
    pub fn ownRun(artifact: Artifact, commit: ?[]const u8) bool {
        const made = artifact.workflow_run orelse return false;
        const repository = made.repository_id orelse return false;
        const head = made.head_repository_id orelse return false;
        if (repository != head) return false;
        return if (commit) |sha| std.mem.eql(u8, made.head_sha, sha) else true;
    }
};

test "a run is the repository's own only where it says its code is" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { named: []const u8, own: bool }{
        .{ .named = ",\"repository\":{\"id\":1,\"name\":\"r\"},\"head_repository\":{\"id\":1,\"name\":\"r\"}", .own = true },
        .{ .named = ",\"repository\":{\"id\":1},\"head_repository\":{\"id\":2}", .own = false },
        .{ .named = ",\"repository\":{\"id\":1},\"head_repository\":null", .own = false },
        .{ .named = ",\"head_repository\":{\"id\":1}", .own = false },
        .{ .named = "", .own = false },
    }) |case| {
        const ran = try readRun(a, try a.print("{{\"id\":5,\"head_sha\":\"0f1e\"{s}}}", .{case.named}));
        try std.testing.expectEqual(case.own, ran.own());
    }
}

test "an artifact is the repository's own only where its run says its code is, at the commit asked" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { made: []const u8, own: bool, at_commit: bool }{
        .{ .made = ",\"workflow_run\":{\"id\":5,\"repository_id\":1,\"head_repository_id\":1,\"head_sha\":\"0f1e\"}", .own = true, .at_commit = true },
        .{ .made = ",\"workflow_run\":{\"id\":5,\"repository_id\":1,\"head_repository_id\":1,\"head_sha\":\"beef\"}", .own = true, .at_commit = false },
        .{ .made = ",\"workflow_run\":{\"id\":5,\"repository_id\":1,\"head_repository_id\":1}", .own = true, .at_commit = false },
        .{ .made = ",\"workflow_run\":{\"id\":5,\"repository_id\":1,\"head_repository_id\":2,\"head_sha\":\"0f1e\"}", .own = false, .at_commit = false },
        // A run that names one repository of the two, or neither, and no run at all.
        .{ .made = ",\"workflow_run\":{\"id\":5,\"repository_id\":1,\"head_repository_id\":null,\"head_sha\":\"0f1e\"}", .own = false, .at_commit = false },
        .{ .made = ",\"workflow_run\":{\"id\":5,\"head_repository_id\":1,\"head_sha\":\"0f1e\"}", .own = false, .at_commit = false },
        .{ .made = ",\"workflow_run\":{\"id\":5,\"head_sha\":\"0f1e\"}", .own = false, .at_commit = false },
        .{ .made = ",\"workflow_run\":null", .own = false, .at_commit = false },
        .{ .made = "", .own = false, .at_commit = false },
    }) |case| {
        const listed = try readArtifacts(a, try a.print("{{\"artifacts\":[{{\"name\":\"n\"{s}}}]}}", .{case.made}));
        try std.testing.expectEqual(1, listed.len);
        try std.testing.expectEqual(case.own, listed[0].ownRun(null));
        try std.testing.expectEqual(case.at_commit, listed[0].ownRun("0f1e"));
    }
}

/// The zip GitHub serves artifact `id` of `repository` as, up to `limit` bytes. GitHub answers
/// `GET /repos/{owner}/{repo}/actions/artifacts/{id}/zip` with a redirect to storage whose
/// address is its own authorization, so the token goes only to the API, never there. Its
/// download failing is said where it fails (`download.get`), as `error.Reported`.
pub fn artifactZip(api: Api, repository: []const u8, id: u64, limit: u64, problem: *Problem) ![]const u8 {
    // Asked of the API for each try: the address GitHub gives is good for a minute.
    const Storage = struct {
        api: Api,
        repository: []const u8,
        id: u64,
        problem: *Problem,

        pub fn next(storage: *const @This()) Error![]const u8 {
            return artifactLocation(storage.api, storage.repository, storage.id, storage.problem);
        }
    };
    const storage: Storage = .{ .api = api, .repository = repository, .id = id, .problem = problem };
    var zip: Io.Writer.Allocating = .init(api.a);
    _ = download.getFrom(api.client, &storage, .{ .memory = &zip }, .{ .limit = limit, .signed = true }) catch |err| switch (err) {
        // The only way an allocating writer fails.
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    return zip.toOwnedSlice();
}

fn artifactLocation(api: Api, repository: []const u8, id: u64, problem: *Problem) Error![]const u8 {
    const url = try api.a.print("{s}/repos/{s}/actions/artifacts/{d}/zip", .{ api.base, repository, id });
    var at: []const u8 = url;
    // A place still on the API is a renamed repository's, asked in turn; one off it is the storage.
    for (0..most_redirects + 1) |_| {
        at = try artifactLocationAt(api, at, problem);
        if (!onApi(api, at)) return at;
    }
    return fail(api.a, problem, "{s} is redirected more than {d} times", .{ url, most_redirects });
}

/// Where the answer at `url` on the API sends its download.
fn artifactLocationAt(api: Api, url: []const u8, problem: *Problem) Error![]const u8 {
    const a = api.a;
    const Ask = struct {
        fn once(on: Api, at: []const u8) anyerror!struct { status: std.http.Status, location: ?[]const u8 } {
            const headers = [_]std.http.Header{
                .{ .name = "accept", .value = "application/vnd.github+json" },
                .{ .name = "x-github-api-version", .value = "2022-11-28" },
            };
            const uri = try std.Uri.parse(at);
            var asked = try on.client.route(uri).request(.GET, uri, .{
                .headers = .{ .user_agent = .{ .override = "bay" }, .authorization = if (on.token.len == 0) .omit else .{ .override = try on.a.print("Bearer {s}", .{on.token}) } },
                .extra_headers = &headers,
                // Answered, not followed: the redirect's target takes no token.
                .redirect_behavior = .unhandled,
            });
            defer asked.deinit();
            try asked.sendBodiless();
            var redirect_buffer: [8 * 1024]u8 = undefined;
            const response = try asked.receiveHead(&redirect_buffer);
            return .{ .status = response.head.status, .location = if (response.head.location) |to| try on.a.dupe(u8, to) else null };
        }
    };
    const routed = api.client.route(std.Uri.parse(url) catch return fail(a, problem, "{s} is not a URL", .{url}));
    if (api.client.network.offline) return fail(a, problem, "{s} is on a network, and this run reaches none", .{url});
    const deadline = api.client.network.within(api.deadline);
    const answer = download.keptAlive(routed, .GET, deadline, Ask.once, .{ api, url }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Timeout => return fail(a, problem, "{s} did not answer within {f}", .{ url, deadline }),
        else => return fail(a, problem, "could not reach {s}: {t}", .{ url, err }),
    };
    if (answer.status.class() != .redirect) return fail(a, problem, "{s} answered {d}, not where to download it", .{ url, @backingInt(answer.status) });
    return answer.location orelse fail(a, problem, "{s} answered {d} with no location", .{ url, @backingInt(answer.status) });
}

/// The artifacts as `GET /repos/{owner}/{repo}/actions/artifacts` and
/// `GET /repos/{owner}/{repo}/actions/runs/{id}/artifacts` answer them.
pub fn readArtifacts(a: std.mem.Allocator, body: []const u8) ![]const Artifact {
    const Listing = struct { artifacts: []const Artifact = &.{} };
    return (try strand.json.parseLeaky(Listing, a, body, .{ .ignore_unknown_fields = true })).artifacts;
}

/// The artifacts of `repository` named `name` that GitHub still keeps: the runs that uploaded
/// each are what a release proof reads.
pub fn artifactsNamed(api: Api, repository: []const u8, name: []const u8, problem: *Problem) Error![]const Artifact {
    return kept(api.a, try listing(api, Artifact, readArtifacts, "artifacts", "{s}/repos/{s}/actions/artifacts?name={s}", .{ api.base, repository, name }, problem));
}

/// The artifacts run `id` uploaded that GitHub still keeps, whose files can be had.
pub fn runArtifacts(api: Api, repository: []const u8, id: u64, problem: *Problem) Error![]const Artifact {
    return kept(api.a, try uploaded(api, repository, id, problem));
}

/// Every artifact run `id` uploaded, those GitHub let expire among them: it lists their names
/// still, which say what the run did.
pub fn uploaded(api: Api, repository: []const u8, id: u64, problem: *Problem) Error![]const Artifact {
    return listing(api, Artifact, readArtifacts, "artifacts", "{s}/repos/{s}/actions/runs/{d}/artifacts", .{ api.base, repository, id }, problem);
}

/// The artifacts of `listed` GitHub has not let expire.
fn kept(a: std.mem.Allocator, listed: []const Artifact) error{OutOfMemory}![]const Artifact {
    var held: std.ArrayList(Artifact) = .empty;
    for (listed) |one| if (!one.expired) try held.append(a, one);
    return held.items;
}

/// One advisory as GitHub publishes it for a repository; the fields bay reads.
pub const Advisory = struct {
    ghsa_id: []const u8,
    /// The same advisory's id in the CVE list, where it has one.
    cve_id: ?[]const u8 = null,
    summary: []const u8 = "",
    severity: ?[]const u8 = null,
    state: []const u8 = "published",
    html_url: []const u8 = "",
    vulnerabilities: []const Vulnerability = &.{},

    pub const Vulnerability = struct {
        vulnerable_version_range: ?[]const u8 = null,
        patched_versions: ?[]const u8 = null,
    };
};

/// The advisories as `GET /repos/{owner}/{repo}/security-advisories` answers them.
pub fn readAdvisories(a: std.mem.Allocator, body: []const u8) ![]const Advisory {
    return strand.json.parseLeaky([]const Advisory, a, body, .{ .ignore_unknown_fields = true });
}

/// Every security advisory `repository` publishes, GitHub's cursor followed page after page.
pub fn advisories(api: Api, repository: []const u8, problem: *Problem) Error![]const Advisory {
    return listing(api, Advisory, readAdvisories, "advisories", "{s}/repos/{s}/security-advisories", .{ api.base, repository }, problem);
}

/// The run `id` as it stands, or null where GitHub holds none: it lets go of a run in time.
pub fn run(api: Api, repository: []const u8, id: u64, problem: *Problem) Error!?Run {
    const a = api.a;
    const url = try a.print("{s}/repos/{s}/actions/runs/{d}", .{ api.base, repository, id });
    const answer = try request(api, .GET, url, null, "application/json", problem);
    if (answer.status == .not_found) return null;
    if (answer.status != .ok) return fail(a, problem, "{s} answered {d}: {s}", .{ url, @backingInt(answer.status), answer.body });
    return readRun(a, answer.body) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => fail(a, problem, "{s} answered a run bay cannot read ({t})", .{ url, err }),
    };
}

/// The jobs of run `id`.
pub fn jobs(api: Api, repository: []const u8, id: u64, problem: *Problem) Error![]const Job {
    return listing(api, Job, readJobs, "jobs", "{s}/repos/{s}/actions/runs/{d}/jobs", .{ api.base, repository, id }, problem);
}

/// The notes of the GitHub Release published at `tag`, or null where there is none.
pub fn releaseNotes(api: Api, repository: []const u8, tag: []const u8, problem: *Problem) Error!?[]const u8 {
    const a = api.a;
    const url = try a.print("{s}/repos/{s}/releases/tags/{s}", .{ api.base, repository, tag });
    const answer = try request(api, .GET, url, null, "application/json", problem);
    if (answer.status == .not_found) return null;
    if (answer.status != .ok) return fail(a, problem, "{s} answered {d}: {s}", .{ url, @backingInt(answer.status), answer.body });
    const Held = struct { body: ?[]const u8 = null };
    const held = strand.json.parseLeaky(Held, a, answer.body, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(a, problem, "{s} answered a release bay cannot read", .{url}),
    };
    return held.body orelse "";
}

test "a look at GitHub whose connection goes silent is unanswered at its deadline, where it waited for good" {
    const io = std.testing.io;
    var silent: download.Loopback = try .init(io);
    defer silent.deinit(io);
    // A request given up leaves its connection to the arena, as bay's own allocator holds it.
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    var client: download.Client = try .init(a, io, &environ);
    const api: Api = .{ .client = &client, .a = a, .base = try silent.url(a), .token = "t", .deadline = .literal("200ms") };
    var problem: Problem = .{};
    const looked = newestRun(api, "o/r", "release/v0.1.0", "1111111111111111111111111111111111111111", "2026-01-01T00:00:00Z", &problem);
    try std.testing.expectError(error.GitHub, looked);
    try std.testing.expect(std.mem.find(u8, problem.what, "did not answer within 200ms") != null);
}

/// A server on the loopback answering one connection's requests in turn, which it keeps open
/// after each, as GitHub's API does: each answer sent as it is written here. Keeps each
/// request's line and what it sent.
const KeptServer = struct {
    server: aegis.own.Server,
    answers: []const []const u8,
    a: std.mem.Allocator,
    asked: std.ArrayList(struct { line: []const u8, sent: []const u8 }) = .empty,
    /// What stopped `serve`, for the test to fail on.
    failed: ?anyerror = null,

    /// `publish` of v1.0.0 with `assets`, to a GitHub that holds the release with the `held`
    /// ones (as its answer lists them) and answers what is asked after it with `answers`; each
    /// request's line is one of `lines`, the release asked for first.
    fn finishes(held: []const u8, assets: []const Asset, answers: []const []const u8, lines: []const []const u8) !void {
        const io = std.testing.io;
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        // What the server's thread keeps is an arena of its own.
        var kept_arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer kept_arena.deinit();
        var environ: std.process.Environ.Map = .init(a);
        const loopback: Io.net.IpAddress = try .parse("127.0.0.1", 0);
        const server = try loopback.listen(io, .{});
        const base = try a.print("http://127.0.0.1:{d}", .{server.socket.address.getPort()});
        const release = try a.print("{{\"id\":8,\"upload_url\":\"{s}/upload{{?name,label}}\",\"html_url\":\"page\",\"assets\":[{s}]}}", .{ base, held });
        const first = try a.print("HTTP/1.1 200 OK\r\ncontent-length: {d}\r\n\r\n{s}", .{ release.len, release });
        var kept_server: KeptServer = .{ .server = .init(server), .a = kept_arena.allocator(), .answers = try std.mem.concat(a, []const u8, &.{ &.{first}, answers }) };
        defer kept_server.server.deinit(io);
        var client: download.Client = try .init(a, io, &environ);
        const thread = try std.Thread.spawn(.{}, KeptServer.serve, .{&kept_server});
        var problem: Problem = .{};
        const page = publish(.{ .client = &client, .a = a, .base = base, .token = "t", .deadline = .literal("5s") }, "o/r", "v1.0.0", "Notes.", true, assets, &problem);
        // Closes the connection, which ends the server where it waits for a request bay did not make.
        client.deinit();
        thread.join();
        if (page) |_| {} else |_| try std.testing.expectEqualStrings("", problem.what);
        try std.testing.expectEqualStrings("page", try page);
        try std.testing.expectEqual(null, kept_server.failed);
        try std.testing.expectEqual(lines.len, kept_server.asked.items.len);
        for (lines, kept_server.asked.items) |line, one| {
            try std.testing.expectEqualStrings(line, one.line);
            // An upload sends the whole of the file it names.
            for (assets) |asset| if (std.mem.startsWith(u8, line, try a.print("POST /upload?name={s} ", .{asset.name}))) try std.testing.expectEqualStrings(asset.bytes, one.sent);
        }
    }

    fn serve(s: *KeptServer) void {
        s.answer() catch |err| {
            s.failed = err;
        };
    }

    fn answer(s: *KeptServer) !void {
        const io = std.testing.io;
        const stream = try s.server.borrowMut().accept(io);
        defer stream.close(io);
        var in: [16 * 1024]u8 = undefined;
        var reader = intake.readerOfStream(stream, io, &in);
        var out: [4096]u8 = undefined;
        var writer = stream.writer(io, &out);
        for (s.answers) |said| {
            var head: std.ArrayList(u8) = .empty;
            while (!std.mem.endsWith(u8, head.items, "\r\n\r\n")) try head.append(s.a, try reader.interface.takeByte());
            const named = "content-length: ";
            const length: usize = if (std.ascii.findIgnoreCase(head.items, named)) |at| length: {
                const rest = head.items[at + named.len ..];
                break :length try std.fmt.parseUnsigned(usize, rest[0..std.mem.findScalar(u8, rest, '\r').?], 10); // safe: the head ends in one
            } else 0;
            const sent = try s.a.alloc(u8, length);
            try reader.interface.readSliceAll(sent);
            try s.asked.append(s.a, .{ .line = head.items[0..std.mem.findScalar(u8, head.items, '\r').?], .sent = sent }); // safe: as above
            try writer.interface.writeAll(said);
            try writer.interface.flush();
        }
    }
};

const asked_for = "GET /repos/o/r/releases/tags/v1.0.0 HTTP/1.1";
const deleted = "HTTP/1.1 204 No Content\r\n\r\n";
const uploaded_whole = "HTTP/1.1 201 Created\r\ncontent-length: 2\r\n\r\n{}";

test "a release's file whose upload was cut off is deleted and sent again, and one GitHub has whole is left" {
    try KeptServer.finishes("{\"id\":21,\"name\":\"whole\",\"state\":\"uploaded\"},{\"id\":22,\"name\":\"program\",\"state\":\"starter\"}", &.{ .{ .name = "whole", .bytes = "w" }, .{ .name = "program", .bytes = "all of it" } }, &.{ deleted, uploaded_whole }, &.{ asked_for, "DELETE /repos/o/r/releases/assets/22 HTTP/1.1", "POST /upload?name=program HTTP/1.1" });
}

test "a release finished with programs built again sums the bytes GitHub holds: one that differs is sent again before its sums are, and none after" {
    const built = [_]Asset{ .{ .name = "a", .bytes = "abc" }, .{ .name = "b", .bytes = "built again" }, .{ .name = "c", .bytes = "longer than it was" }, .{ .name = sums_name, .bytes = "the sums of the three" } };
    // GitHub gives the digest of a, which is abc's, and of b, which is not its bytes'; of c, no
    // digest and another size.
    const held = "{\"id\":31,\"name\":\"a\",\"size\":3,\"digest\":\"sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad\"}," ++
        "{\"id\":32,\"name\":\"b\",\"size\":11,\"digest\":\"sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad\"}," ++
        "{\"id\":33,\"name\":\"c\",\"size\":4,\"digest\":null}";
    try KeptServer.finishes(held, &built, &.{ deleted, uploaded_whole, deleted, uploaded_whole, uploaded_whole }, &.{
        asked_for,
        "DELETE /repos/o/r/releases/assets/32 HTTP/1.1",
        "POST /upload?name=b HTTP/1.1",
        "DELETE /repos/o/r/releases/assets/33 HTTP/1.1",
        "POST /upload?name=c HTTP/1.1",
        "POST /upload?name=SHA256SUMS HTTP/1.1",
    });
    // Its sums out, a release's programs are what they name: nothing is sent.
    try KeptServer.finishes(held ++ ",{\"id\":34,\"name\":\"SHA256SUMS\",\"size\":9}", &built, &.{}, &.{asked_for});
}

test "a repository's advisories are read past the first hundred, each page the cursor its Link names, and a next page off the API is refused unasked" {
    // A server on the loopback answering a listing's pages in turn, one connection each: each
    // page's body and its Link header, `{api}` in it the server's URL. Keeps each request's line.
    const ListingServer = struct {
        server: Io.net.Server,
        pages: []const struct { body: []const u8, link: []const u8 = "" },
        asked: [4][256]u8 = undefined,
        asked_len: [4]usize = @splat(0),
        authorized: [4]bool = @splat(false),
        /// What stopped `serve`, for the test to fail on.
        failed: ?anyerror = null,
        /// Set by `stop`: the connection `serve` takes next ends it, unanswered.
        stopping: std.atomic.Value(bool) = .init(false),

        fn url(l: *@This(), a: std.mem.Allocator) ![]const u8 {
            return a.print("http://127.0.0.1:{d}", .{l.server.socket.address.getPort()});
        }

        /// Ends `serve` where it waits for a page bay did not ask for; where every page was
        /// answered, the connection waits in the listen queue until the server is closed.
        fn stop(l: *@This()) !void {
            l.stopping.store(true, .release);
            const wake = try l.server.socket.address.connect(std.testing.io, .{ .mode = .stream });
            wake.close(std.testing.io);
        }

        fn serve(l: *@This()) void {
            l.answer() catch |err| {
                l.failed = err;
            };
        }

        fn answer(l: *@This()) !void {
            const io = std.testing.io;
            var base_buffer: [64]u8 = undefined;
            const base = try std.mem.print(&base_buffer, "http://127.0.0.1:{d}", .{l.server.socket.address.getPort()});
            for (l.pages, 0..) |one, n| {
                const stream = try l.server.accept(io);
                defer stream.close(io);
                if (l.stopping.load(.acquire)) return;
                var in: [16 * 1024]u8 = undefined;
                var reader = stream.reader(io, &in);
                var head: [8 * 1024]u8 = undefined;
                var len: usize = 0;
                while (len < head.len and !std.mem.endsWith(u8, head[0..len], "\r\n\r\n")) : (len += 1) {
                    head[len] = try reader.interface.takeByte();
                }
                const line = head[0 .. std.mem.find(u8, head[0..len], "\r\n") orelse len];
                @memcpy(l.asked[n][0..line.len], line);
                l.asked_len[n] = line.len;
                l.authorized[n] = std.ascii.findIgnoreCase(head[0..len], "authorization: Bearer t") != null;
                var link_buffer: [512]u8 = undefined;
                var link: []const u8 = "";
                if (one.link.len != 0) link = if (std.mem.find(u8, one.link, "{api}")) |at|
                    try std.mem.print(&link_buffer, "link: {s}{s}{s}\r\n", .{ one.link[0..at], base, one.link[at + 5 ..] })
                else
                    try std.mem.print(&link_buffer, "link: {s}\r\n", .{one.link});
                var out: [4096]u8 = undefined;
                var writer = stream.writer(io, &out);
                try writer.interface.print("HTTP/1.1 200 OK\r\ncontent-length: {d}\r\n{s}connection: close\r\n\r\n{s}", .{ one.body.len, link, one.body });
                try writer.interface.flush();
            }
        }
    };

    // `count` advisories as GitHub lists them, GHSA ids numbered from `first`.
    const listedAdvisories = struct {
        fn of(a: std.mem.Allocator, first: usize, count: usize) ![]const u8 {
            var body: std.ArrayList(u8) = .empty;
            try body.append(a, '[');
            for (first..first + count) |n| try body.print(a, "{s}{{\"ghsa_id\":\"GHSA-{d:0>4}\",\"summary\":\"s\",\"vulnerabilities\":[{{\"vulnerable_version_range\":\"< 1.0.0\"}}]}}", .{ if (n == first) "" else ",", n });
            try body.append(a, ']');
            return body.items;
        }
    }.of;

    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    var client: download.Client = try .init(a, io, &environ);
    defer client.deinit();
    const loopback: Io.net.IpAddress = try .parse("127.0.0.1", 0);

    // 150 advisories: GitHub's first page of a hundred, its cursor naming the other fifty.
    var listed: ListingServer = .{ .server = try loopback.listen(io, .{}), .pages = &.{
        .{ .body = try listedAdvisories(a, 0, 100), .link = "<{api}/repos/o/r/security-advisories?per_page=100&after=Y3Vyc29y>; rel=\"next\"" },
        .{ .body = try listedAdvisories(a, 100, 50) },
    } };
    defer listed.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, ListingServer.serve, .{&listed});
    var problem: Problem = .{};
    const read = advisories(.{ .client = &client, .a = a, .base = try listed.url(a), .token = "t" }, "o/r", &problem);
    try listed.stop();
    thread.join();
    try std.testing.expectEqual(null, listed.failed);
    const all = try read;
    try std.testing.expectEqual(150, all.len);
    try std.testing.expectEqualStrings("GHSA-0149", all[149].ghsa_id);
    try std.testing.expectEqualStrings("GET /repos/o/r/security-advisories?per_page=100 HTTP/1.1", listed.asked[0][0..listed.asked_len[0]]);
    try std.testing.expectEqualStrings("GET /repos/o/r/security-advisories?per_page=100&after=Y3Vyc29y HTTP/1.1", listed.asked[1][0..listed.asked_len[1]]);
    try std.testing.expect(listed.authorized[0] and listed.authorized[1]);

    // A next page on another host is never asked, the token never sent there.
    var elsewhere: ListingServer = .{ .server = try loopback.listen(io, .{}), .pages = &.{
        .{ .body = try listedAdvisories(a, 0, 100), .link = "<https://elsewhere.invalid/repos/o/r/security-advisories?after=x>; rel=\"next\"" },
    } };
    defer elsewhere.server.deinit(io);
    const second = try std.Thread.spawn(.{}, ListingServer.serve, .{&elsewhere});
    const refused = advisories(.{ .client = &client, .a = a, .base = try elsewhere.url(a), .token = "t" }, "o/r", &problem);
    try elsewhere.stop();
    second.join();
    try std.testing.expectEqual(null, elsewhere.failed);
    try std.testing.expectError(error.GitHub, refused);
    try std.testing.expect(std.mem.find(u8, problem.what, "names its next page off the API, at https://elsewhere.invalid/") != null);
}

/// A server on the loopback that sends `answers` in turn, one connection each, `{api}` in one
/// standing for the server's URL. For a test.
const Answers = struct {
    loopback: download.Loopback,
    thread: std.Thread,

    fn start(a: std.mem.Allocator, answers: []const []const u8) !*Answers {
        const io = std.testing.io;
        const s = try a.create(Answers);
        s.loopback = try .init(io);
        errdefer s.loopback.deinit(io);
        const base = try s.loopback.url(a);
        const written = try a.alloc([]const u8, answers.len);
        for (answers, written) |answer, *one| one.* = try std.mem.replaceOwned(u8, a, answer, "{api}", base);
        s.thread = try std.Thread.spawn(.{}, serve, .{ s, written });
        return s;
    }

    fn serve(s: *Answers, answers: []const []const u8) void {
        for (answers) |answer| s.loopback.answer(std.testing.io, answer);
    }

    /// Ends the server of `answers` answers. Each one no request took is taken by a connection
    /// made here and closed, so the server never waits for a request bay did not make.
    fn stop(s: *Answers, answers: usize) !void {
        const io = std.testing.io;
        for (0..answers) |_| {
            const wake = try s.loopback.server.borrow().socket.address.connect(io, .{ .mode = .stream });
            wake.close(io);
        }
        s.thread.join();
        s.loopback.deinit(io);
    }
};

/// An answer of 200 with `body`, whose connection ends with it.
fn okAnswer(comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 200 OK\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n", .{body.len}) ++ body;
}

test "a repository renamed since its URL was written is asked where GitHub says it is now, on the API alone" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    var client: download.Client = try .init(a, io, &environ);
    defer client.deinit();
    var problem: Problem = .{};
    const renamed = try Answers.start(a, &.{
        "HTTP/1.1 301 Moved Permanently\r\nlocation: {api}/repositories/7/security-advisories\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}",
        comptime okAnswer("[{\"ghsa_id\":\"GHSA-1\"}]"),
    });
    const base = try renamed.loopback.url(a);
    const read = advisories(.{ .client = &client, .a = a, .base = base, .token = "t" }, "o/old", &problem);
    try renamed.stop(2);
    if (read) |_| {} else |_| std.debug.print("{s}\n", .{problem.what});
    try std.testing.expectEqual(1, (try read).len);
    try std.testing.expectEqualStrings("GHSA-1", (try read)[0].ghsa_id);

    // A place off the API is never asked: the token goes nowhere else.
    const elsewhere = try Answers.start(a, &.{"HTTP/1.1 301 Moved Permanently\r\nlocation: https://elsewhere.invalid/repositories/7\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}"});
    const refused = advisories(.{ .client = &client, .a = a, .base = try elsewhere.loopback.url(a), .token = "t" }, "o/old", &problem);
    try elsewhere.stop(1);
    try std.testing.expectError(error.GitHub, refused);
    try std.testing.expect(std.mem.endsWith(u8, problem.what, "sends bay off the API, to https://elsewhere.invalid/repositories/7"));
}

test "a run that starts between the two looks at what is going is counted once, and an owner is matched whatever its case" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    var client: download.Client = try .init(a, io, &environ);
    defer client.deinit();
    var problem: Problem = .{};
    // Run 5 is queued at the first look and in progress at the second.
    const started = try Answers.start(a, &.{
        comptime okAnswer("{\"workflow_runs\":[{\"id\":5,\"head_sha\":\"0f1e\",\"status\":\"queued\"}]}"),
        comptime okAnswer("{\"workflow_runs\":[{\"id\":5,\"head_sha\":\"0f1e\",\"status\":\"in_progress\"},{\"id\":6,\"head_sha\":\"0f1e\",\"status\":\"in_progress\"}]}"),
    });
    const going = runsGoing(.{ .client = &client, .a = a, .base = try started.loopback.url(a), .token = "" }, "o/r", &problem);
    try started.stop(2);
    try std.testing.expectEqual(2, (try going).len);
    try std.testing.expectEqual(5, (try going)[0].id);
    try std.testing.expectEqualStrings("in_progress", (try going)[0].status.?);

    const owned = try Answers.start(a, &.{comptime okAnswer("[{\"full_name\":\"Owner/one\"},{\"full_name\":\"other/two\"}]")});
    const names = repositories(.{ .client = &client, .a = a, .base = try owned.loopback.url(a), .token = "" }, "owner", &problem);
    try owned.stop(1);
    try std.testing.expectEqual(1, (try names).len);
    try std.testing.expectEqualStrings("Owner/one", (try names)[0]);
}

test "an answer whose connection ends before the body it declares is refused, a listing's page and a single one alike" {
    // A server on the loopback that answers one connection for each of `bodies`, declaring eight
    // bytes more than it sends before it closes.
    const CutServer = struct {
        server: Io.net.Server,
        bodies: []const []const u8,
        /// What stopped `serve`, for the test to fail on.
        failed: ?anyerror = null,

        fn serve(s: *@This()) void {
            s.answer() catch |err| {
                s.failed = err;
            };
        }

        fn answer(s: *@This()) !void {
            const io = std.testing.io;
            for (s.bodies) |body| {
                const stream = try s.server.accept(io);
                defer stream.close(io);
                var in: [16 * 1024]u8 = undefined;
                var reader = stream.reader(io, &in);
                var last: [4]u8 = @splat(0);
                while (!std.mem.eql(u8, &last, "\r\n\r\n")) {
                    @memmove(last[0..3], last[1..4]);
                    last[3] = try reader.interface.takeByte();
                }
                var out: [4096]u8 = undefined;
                var writer = stream.writer(io, &out);
                try writer.interface.print("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {d}\r\nconnection: close\r\n\r\n{s}", .{ body.len + 8, body });
                try writer.interface.flush();
            }
        }
    };

    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    var client: download.Client = try .init(a, io, &environ);
    defer client.deinit();
    const loopback: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    // Each body is JSON bay reads, so nothing but its length says it is not whole.
    var cut: CutServer = .{ .server = try loopback.listen(io, .{}), .bodies = &.{ "{\"jobs\":[]}", "{\"id\":7,\"head_sha\":\"1111111111111111111111111111111111111111\"}" } };
    defer cut.server.deinit(io);
    const thread = try std.Thread.spawn(.{}, CutServer.serve, .{&cut});
    const api: Api = .{ .client = &client, .a = a, .base = try a.print("http://127.0.0.1:{d}", .{cut.server.socket.address.getPort()}), .token = "t" };
    var page_problem: Problem = .{};
    const listed = jobs(api, "o/r", 7, &page_problem);
    var single_problem: Problem = .{};
    const single = run(api, "o/r", 7, &single_problem);
    thread.join();
    try std.testing.expectEqual(null, cut.failed);
    try std.testing.expectError(error.GitHub, listed);
    try std.testing.expectEqualStrings(try a.print("{s}/repos/o/r/actions/runs/7/jobs?per_page=100 sent 11 of the 19 bytes it declared before its connection ended", .{api.base}), page_problem.what);
    try std.testing.expectError(error.GitHub, single);
    try std.testing.expectEqualStrings(try a.print("{s}/repos/o/r/actions/runs/7 sent 62 of the 70 bytes it declared before its connection ended", .{api.base}), single_problem.what);
}

test "a GET whose kept-alive connection GitHub closed unanswered is asked once more on a fresh one; a fresh connection closed unanswered is reported, not asked again" {
    // A server on the loopback that takes a connection for each entry of `keeps` in turn and reads
    // a request on it. Where the entry is true it answers it, keeps the connection alive, and
    // reads the client's next request on it, then closes it unanswered, as GitHub's API closes
    // an idle kept-alive connection; where false it closes after the request, unanswered.
    const ClosingServer = struct {
        server: Io.net.Server,
        keeps: []const bool,
        /// The bodies answered, one for each answer, in turn.
        bodies: []const []const u8,
        accepted: usize = 0,
        requests: usize = 0,
        answered: usize = 0,
        /// What stopped `serve`, for the test to fail on.
        failed: ?anyerror = null,

        fn serve(s: *@This()) void {
            s.answer() catch |err| {
                s.failed = err;
            };
        }

        fn answer(s: *@This()) !void {
            const io = std.testing.io;
            for (s.keeps) |keeps| {
                const stream = try s.server.accept(io);
                defer stream.close(io);
                s.accepted += 1;
                var in: [16 * 1024]u8 = undefined;
                var reader = stream.reader(io, &in);
                try head(&reader.interface);
                s.requests += 1;
                if (!keeps) continue;
                const body = s.bodies[s.answered];
                s.answered += 1;
                var out: [4096]u8 = undefined;
                var writer = stream.writer(io, &out);
                try writer.interface.print("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: {d}\r\n\r\n{s}", .{ body.len, body });
                try writer.interface.flush();
                // The client's next request over the kept-alive connection, never answered; or
                // the client closing it, idle, at the end.
                head(&reader.interface) catch |err| switch (err) {
                    error.EndOfStream => continue,
                    else => return err,
                };
                s.requests += 1;
            }
        }

        /// Reads a request's head, through its blank line.
        fn head(reader: *Io.Reader) !void {
            var last: [4]u8 = @splat(0);
            while (!std.mem.eql(u8, &last, "\r\n\r\n")) {
                @memmove(last[0..3], last[1..4]);
                last[3] = try reader.takeByte();
            }
        }
    };

    const io = std.testing.io;
    // A request given up leaves its connection to the arena, as bay's own allocator holds it.
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    const loopback: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    const run_body = "{\"id\":7,\"head_sha\":\"1111111111111111111111111111111111111111\",\"status\":\"completed\",\"conclusion\":\"success\"}";

    // Three requests: a run, the run again, its jobs (a listing's page). The second and the third
    // each go out over the connection the one before kept alive, which the server closes
    // unanswered, and each is asked again on a fresh connection: three connections, five requests.
    var closing: ClosingServer = .{ .server = try loopback.listen(io, .{}), .keeps = &.{ true, true, true }, .bodies = &.{ run_body, run_body, "{\"jobs\":[]}" } };
    defer closing.server.deinit(io);
    var client: download.Client = try .init(a, io, &environ);
    const thread = try std.Thread.spawn(.{}, ClosingServer.serve, .{&closing});
    const api: Api = .{ .client = &client, .a = a, .base = try a.print("http://127.0.0.1:{d}", .{closing.server.socket.address.getPort()}), .token = "t" };
    var problem: Problem = .{};
    const first = run(api, "o/r", 7, &problem);
    const again = run(api, "o/r", 7, &problem);
    const listed = jobs(api, "o/r", 7, &problem);
    // Closes the last connection, idle, which ends the server.
    client.deinit();
    thread.join();
    try std.testing.expectEqual(null, closing.failed);
    if (first) |_| {} else |_| std.debug.print("{s}\n", .{problem.what});
    try std.testing.expectEqual(7, (try first).?.id);
    try std.testing.expectEqual(7, (try again).?.id);
    try std.testing.expectEqual(0, (try listed).len);
    try std.testing.expectEqual(3, closing.accepted);
    try std.testing.expectEqual(5, closing.requests);

    // A fresh connection closed unanswered is the server's answer: reported, and asked no more.
    var fresh: ClosingServer = .{ .server = try loopback.listen(io, .{}), .keeps = &.{false}, .bodies = &.{} };
    defer fresh.server.deinit(io);
    var second_client: download.Client = try .init(a, io, &environ);
    defer second_client.deinit();
    const second = try std.Thread.spawn(.{}, ClosingServer.serve, .{&fresh});
    const unanswered = run(.{ .client = &second_client, .a = a, .base = try a.print("http://127.0.0.1:{d}", .{fresh.server.socket.address.getPort()}), .token = "t", .deadline = .literal("2s") }, "o/r", 7, &problem);
    second.join();
    try std.testing.expectEqual(null, fresh.failed);
    try std.testing.expectError(error.GitHub, unanswered);
    try std.testing.expect(std.mem.find(u8, problem.what, "HttpConnectionClosing") != null);
    try std.testing.expectEqual(1, fresh.accepted);
}
