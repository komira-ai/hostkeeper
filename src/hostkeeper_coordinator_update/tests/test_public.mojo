# =============================================================================
# test_public.mojo -- the release list and assets read from GitHub with no
# token, the `ETag` kept between runs, GitHub's limit of requests without a
# token.
# =============================================================================
#
# The port of the tests of crates/xtask/src/coordinator_update/public_tests.rs
# that run against a scripted `Web` (`FakeWeb`): the first six of its nine. The
# other three run the real client; they are in test_https.mojo, over a scripted
# connection. One difference: Rust's `roots` returns the parsed certificates and
# its test counts them; `roots` here returns the PEM text, which the test
# compares whole.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_bytes

from runtime_paths import test_tmpdir
from supervisor import ChildSpec, run_with_timeout

from hostkeeper_config import debug_str

from hostkeeper_coordinator_update.contract import REPO
from hostkeeper_coordinator_update.fakes_web import FakeWeb, head_of
from hostkeeper_coordinator_update._posix import chmod_path
from hostkeeper_coordinator_update.files import (
    IoError,
    file_sha256,
    join,
    list_names,
    make_dir,
    make_dirs,
    meta,
    move,
    path_exists,
    read_bytes,
    read_text,
    remove_tree,
    sync_dir,
    sync_file,
    write_file,
)
from hostkeeper_coordinator_update.github import attestations_of, releases_of
from hostkeeper_coordinator_update.ports import FetchError, Get, Head, PortError, Release, StoredAsset
from hostkeeper_coordinator_update.public import (
    API_JSON,
    ETAG,
    LIST,
    MAX_LIST_BYTES,
    PublicReleases,
    roots,
)

comptime LIST_URL = "https://api.example.com/repos/komira-ai/hostkeeper/releases?per_page=100"
comptime ASSET_URL = "https://site.example.com/komira-ai/hostkeeper/releases/download/v0.1.219/a.tar"
comptime COMMIT = "0771c30f87f375ffd8b39e8b4630cd6ea377b764"


def _scratch(name: String) raises -> String:
    """A new directory of its own under the test's private temporary
    directory."""
    var dir = join(test_tmpdir(), name)
    make_dirs(dir, "make " + dir)
    return dir^


def _list_json() -> String:
    """The JSON of a list with the release v0.1.219 (keys in sorted order, as
    serde_json writes them)."""
    return (
        '[{"assets":[{"digest":null,"name":"SHA256SUMS"}],"draft":false,"tag_name":"v0.1.219","target_commitish":"'
        + String(COMMIT)
        + '"}]'
    )


def _release() -> Release:
    var assets = List[StoredAsset]()
    assets.append(StoredAsset(String("SHA256SUMS"), Optional[String]()))
    return Release(String("v0.1.219"), String(COMMIT), False, assets^)


def _releases() -> List[Release]:
    var out = List[Release]()
    out.append(_release())
    return out^


def _source(var web: FakeWeb, cache: String) -> PublicReleases[FakeWeb]:
    return PublicReleases[FakeWeb](web^, "https://api.example.com", "https://site.example.com", cache)


def _assert_get(got: Get, url: String, accept: String, etag: Optional[String], limit: Optional[UInt64]) raises:
    """One recorded GET: URL, `Accept`, `If-None-Match`, limit."""
    assert_equal(got.url, url)
    assert_equal(got.accept, accept)
    assert_equal(Bool(got.if_none_match), Bool(etag))
    if etag:
        assert_equal(got.if_none_match.value(), etag.value())
    assert_equal(Bool(got.limit), Bool(limit))
    if limit:
        assert_equal(got.limit.value(), limit.value())


def _list_error_in(why: String, var web: FakeWeb, cache: String) raises -> FetchError:
    """The error of one list request answered by `web`, with the list kept in
    `cache`."""
    var releases = _source(web^, cache)
    try:
        _ = releases.list(String(REPO))
    except e:
        return e.copy()
    raise Error("the list was " + why)


def _list_error(at: String, var web: FakeWeb) raises -> FetchError:
    """The error of one list request answered by `web`."""
    var dir = _scratch(at)
    var releases = _source(web^, dir)
    try:
        _ = releases.list(String(REPO))
    except e:
        return e.copy()
    raise Error("the list was not refused")


def _download_error(mut releases: PublicReleases[FakeWeb], name: String, dir: String) raises -> FetchError:
    try:
        releases.download(String(REPO), "v0.1.219", name, dir)
    except e:
        return e.copy()
    raise Error("the download was not refused")


# Proves: the first run asks for the list whole (GitHub's JSON, bounded) and
# keeps it with its ETag; the next asks with that ETag, and a 304 gives the
# same releases from the kept list without changing it. Catches: a list not
# kept, an ETag not sent back, a 304 not answered from the kept body, a kept
# list rewritten by a 304.
def test_the_list_is_kept_with_its_etag_and_a_304_is_answered_from_the_kept_list() raises:
    var dir = _scratch("cu-public-etag")
    var web = FakeWeb().then(head_of(200, etag='W/"one"'), _list_json()).then(head_of(304, etag='W/"one"'), "")
    var releases = _source(web^, dir)
    assert_true(releases.list(String(REPO)) == _releases())
    assert_equal(read_text(join(dir, LIST)), _list_json())
    assert_equal(read_text(join(dir, ETAG)), 'W/"one"')
    assert_true(releases.list(String(REPO)) == _releases())
    assert_equal(len(releases.web.seen), 2)
    _assert_get(releases.web.seen[0], LIST_URL, API_JSON, Optional[String](), Optional[UInt64](MAX_LIST_BYTES))
    _assert_get(
        releases.web.seen[1], LIST_URL, API_JSON, Optional[String](String('W/"one"')), Optional[UInt64](MAX_LIST_BYTES)
    )
    assert_equal(read_text(join(dir, LIST)), _list_json())


# Proves: a 200 replaces the kept list; when it comes with no ETag the old ETag
# is gone, so the next request has no If-None-Match (an old ETag beside a new
# list would make GitHub's 304 answer with the wrong list); a list whose ETag
# file is missing is asked for whole. Catches: an old ETag kept beside a new
# list, a conditional request made with no ETag file.
def test_a_new_list_replaces_the_kept_one_and_one_without_an_etag_is_asked_for_whole_next() raises:
    var dir = _scratch("cu-public-replace")
    write_file(join(dir, LIST), "[]", "write an old list")
    write_file(join(dir, ETAG), 'W/"old"\n', "write its ETag")
    var web = FakeWeb().then(head_of(200), _list_json()).then(head_of(200), "[]")
    var releases = _source(web^, dir)
    assert_true(releases.list(String(REPO)) == _releases())
    assert_false(path_exists(join(dir, ETAG)))
    assert_equal(len(releases.list(String(REPO))), 0)
    assert_equal(len(releases.web.seen), 2)
    assert_true(Bool(releases.web.seen[0].if_none_match))
    assert_equal(releases.web.seen[0].if_none_match.value(), 'W/"old"')
    assert_false(Bool(releases.web.seen[1].if_none_match))


def _limited(at: String, head: Head) raises -> String:
    """The text of the `RATE_LIMITED` error of a list request answered by
    `head`."""
    var err = _list_error(at, FakeWeb().then(head, ""))
    assert_equal(err.kind, FetchError.RATE_LIMITED)
    return err.text.copy()


def _failed(at: String, var web: FakeWeb) raises -> String:
    """The text of the `FAILED` error of a list request answered by `web`."""
    var err = _list_error(at, web^)
    assert_equal(err.kind, FetchError.FAILED)
    return String(err)


# Proves: GitHub's answers for a used-up limit (403 with no requests remaining,
# 403 or 429 with Retry-After, any 429) are RATE_LIMITED, saying when to try
# again; a 403 that is not the limit, a 404, a 304 to a request that kept no
# list, a body that is not GitHub's JSON, and a request that got no answer are
# FAILED, naming the request. Catches: a limit read as a failure or a failure
# read as the limit (the run would wait for nothing, or retry a real error),
# and an error that does not name the request.
def test_a_used_up_limit_is_rate_limited_and_any_other_refusal_is_a_failure() raises:
    var what = "GET " + String(LIST_URL)
    var head = head_of(403, remaining="0", reset="1794337278")
    assert_equal(
        _limited("cu-public-limit-a", head),
        "GitHub's limit of requests without a token is used up ("
        + what
        + ": HTTP 403, reset at 1794337278 (Unix time))",
    )
    assert_equal(
        _limited("cu-public-limit-b", head_of(403, retry_after="60")),
        "GitHub's limit of requests without a token is used up (" + what + ": HTTP 403, retry after 60 seconds)",
    )
    assert_equal(
        _limited("cu-public-limit-c", head_of(429)),
        "GitHub's limit of requests without a token is used up (" + what + ": HTTP 429)",
    )

    assert_equal(
        _failed("cu-public-403", FakeWeb().then(head_of(403, remaining="12"), "")),
        what + ": HTTP 403",
    )
    assert_equal(_failed("cu-public-404", FakeWeb().then(head_of(404), "")), what + ": HTTP 404")
    assert_equal(_failed("cu-public-304", FakeWeb().then(head_of(304), "")), what + ": HTTP 304")
    assert_equal(_failed("cu-public-down", FakeWeb().fails("connection refused")), "GET: connection refused")
    assert_true(
        _failed("cu-public-html", FakeWeb().then(head_of(200), "<html>")).startswith(what + ": not JSON: "),
        "the body is named as not JSON",
    )
    assert_equal(
        _failed("cu-public-shape", FakeWeb().then(head_of(200), "{}")),
        what + ": the reply is missing or not a list",
    )


# Proves: a download directory the list cannot be written to, or whose ETag
# cannot be removed, is a failure that names the file, not a list quietly not
# kept. Catches: a write or a remove error swallowed.
def test_a_list_that_cannot_be_kept_fails_the_run() raises:
    var dir = _scratch("cu-public-keep")
    var gone = join(dir, "missing")
    var web = FakeWeb().then(head_of(200, etag="x"), _list_json())
    var err = _list_error_in("not kept", web^, gone)
    assert_true(String(err).startswith("write " + join(gone, LIST) + ": "), String(err))
    make_dir(join(dir, ETAG), "make an ETag that is a directory")
    var again = FakeWeb().then(head_of(200, etag="x"), _list_json())
    var err2 = _list_error_in("not kept", again^, dir)
    assert_true(String(err2).startswith("remove " + join(dir, ETAG) + ": "), String(err2))


# Proves: an asset is GET <site>/<repo>/releases/download/<tag>/<name>,
# unbounded, written to <dir>/<name>; a 404 fails, a used-up limit is
# RATE_LIMITED, and a request that got no answer fails, each leaving no file; a
# file already there is never overwritten (nothing is asked for it). Catches:
# a wrong download URL, a bound on an image tarball, a half-written or empty
# file left behind by a refusal, an existing file overwritten.
def test_an_asset_is_fetched_from_its_public_download_url_and_a_refusal_leaves_no_file() raises:
    var dir = _scratch("cu-public-asset")
    var web = (
        FakeWeb()
        .then(head_of(200), "the sums")
        .then(head_of(404), "")
        .then(head_of(429, retry_after="30"), "")
        .fails("reset by peer")
    )
    var releases = _source(web^, dir)
    releases.download(String(REPO), "v0.1.219", "SHA256SUMS", dir)
    assert_equal(read_text(join(dir, "SHA256SUMS")), "the sums")

    var missing = _download_error(releases, "a.tar", dir)
    assert_equal(missing.kind, FetchError.FAILED)
    assert_equal(String(missing), "GET " + String(ASSET_URL) + ": HTTP 404")
    var limited = _download_error(releases, "a.tar", dir)
    assert_equal(limited.kind, FetchError.RATE_LIMITED)
    assert_equal(
        String(limited),
        "GitHub's limit of requests without a token is used up (GET "
        + String(ASSET_URL)
        + ": HTTP 429, retry after 30 seconds)",
    )
    var down = _download_error(releases, "a.tar", dir)
    assert_equal(down.kind, FetchError.FAILED)
    assert_equal(String(down), "GET: reset by peer")
    assert_false(path_exists(join(dir, "a.tar")))
    _assert_get(
        releases.web.seen[0],
        "https://site.example.com/komira-ai/hostkeeper/releases/download/v0.1.219/SHA256SUMS",
        "application/octet-stream",
        Optional[String](),
        Optional[UInt64](),
    )
    assert_equal(releases.web.targets[0].value(), join(dir, "SHA256SUMS"))

    var exists = _download_error(releases, "SHA256SUMS", dir)
    assert_true(String(exists).startswith("create " + join(dir, "SHA256SUMS") + ": "), String(exists))
    assert_equal(len(releases.web.seen), 4, "nothing was asked for it")


def _roots_error(path: String) raises -> PortError:
    try:
        _ = roots(path)
    except e:
        return e.copy()
    raise Error("the bundle was not refused")


# Proves: --ca-bundle's PEM text is the roots (a text with a certificate is
# taken whole, its other PEM items kept); a bundle that cannot be read or holds
# no certificate is refused by name. Catches: an unreadable or certificate-less
# bundle accepted (the client would then trust nothing, or the wrong thing).
def test_the_roots_are_the_ca_bundles_certificates() raises:
    var dir = _scratch("cu-public-roots")
    var cert = "-----BEGIN CERTIFICATE-----\nMIIBszCCAVmgAwIBAgIUQ2xhdWRl\n-----END CERTIFICATE-----\n"
    var key = "-----BEGIN PRIVATE KEY-----\nMC4CAQAwBQYDK2VwBCIEIHVk\n-----END PRIVATE KEY-----\n"
    var pem = join(dir, "ca.pem")
    write_file(pem, cert + key, "write the bundle")
    assert_equal(roots(pem), cert + key)
    var missing = join(dir, "missing.pem")
    var err = _roots_error(missing)
    assert_equal(err.what, "--ca-bundle " + missing)
    assert_true(err.why.byte_length() > 0)
    var empty = join(dir, "empty.pem")
    write_file(empty, key, "write a bundle with no certificate")
    assert_true(
        _roots_error(empty) == PortError("--ca-bundle " + empty, "no certificate could be read")
    )


def _json(text: String) raises -> JsonValue:
    var bytes = List[UInt8]()
    var raw = text.as_bytes()
    for i in range(len(raw)):
        bytes.append(raw[i])
    return parse_json_bytes(bytes)


def _releases_why(text: String) raises -> String:
    """The `why` of the refusal of the releases JSON `text` (its `what` is
    asserted by the caller's table)."""
    var parsed = _json(text)
    try:
        _ = releases_of(parsed, "GET releases")
    except e:
        assert_equal(e.what, "GET releases")
        return e.why.copy()
    raise Error("the releases were accepted: " + text)


def test_a_release_list_names_each_field_that_is_missing_or_of_the_wrong_kind() raises:
    """A releases reply that is not a list, or whose release or asset lacks a
    field of its kind, is refused naming the request and the field."""
    var head = '"tag_name":"v1","target_commitish":"c"'
    assert_equal(_releases_why("{}"), "the reply is missing or not a list")
    assert_equal(_releases_why('[{"tag_name":5}]'), "tag_name is missing or not a string")
    assert_equal(
        _releases_why("[{" + head + ',"draft":"no"}]'), "draft is missing or not true or false"
    )
    assert_equal(_releases_why("[{" + head + ',"draft":false}]'), "assets is missing or not a list")
    assert_equal(
        _releases_why("[{" + head + ',"draft":false,"assets":[{}]}]'), "name is missing or not a string"
    )


def test_an_asset_digest_is_read_only_from_sha256_text() raises:
    """An asset's digest `sha256:<hex>` is read as its hex; any other text, or
    a digest that is not text, gives none."""
    var text = (
        '[{"tag_name":"v1","target_commitish":"c","draft":true,"assets":['
        '{"name":"a","digest":"sha256:abc123"},{"name":"b","digest":"md5:zz"},{"name":"c","digest":7}]}]'
    )
    var got = releases_of(_json(text), "GET releases")
    assert_equal(len(got), 1)
    assert_true(got[0].draft)
    assert_equal(len(got[0].assets), 3)
    assert_equal(got[0].assets[0].sha256.value(), "abc123")
    assert_false(Bool(got[0].assets[1].sha256))
    assert_false(Bool(got[0].assets[2].sha256))


def _attestation_why(text: String) raises -> String:
    var parsed = _json(text)
    try:
        _ = attestations_of(parsed, "gh attestation verify")
    except e:
        assert_equal(e.what, "gh attestation verify")
        return e.why.copy()
    raise Error("the attestations were accepted: " + text)


def test_an_attestation_whose_signer_uri_is_not_a_github_workflow_ref_is_refused() raises:
    """A certificate's `buildSignerURI` that lacks the GitHub prefix or the
    `@<ref>` is refused with the URI quoted, and a reply that is not a list
    is refused."""
    var shape = " is not https://github.com/<workflow>@<ref>"
    var uris = List[String]()
    uris.append("https://example.com/o/r/.github/workflows/a.yml@refs/heads/main")
    uris.append("https://github.com/o/r/a.yml")
    for i in range(len(uris)):
        var text = '[{"verificationResult":{"signature":{"certificate":{"buildSignerURI":"' + uris[i] + '"}}}}]'
        assert_equal(_attestation_why(text), "buildSignerURI " + debug_str(uris[i]) + shape)
    assert_equal(_attestation_why("[{}]"), "buildSignerURI is missing or not a string")
    assert_equal(_attestation_why("{}"), "the reply is missing or not a list")


def _ln(target: String, link: String) -> ChildSpec:
    var spec = ChildSpec("/bin/ln")
    spec.with_arg("-s")
    spec.with_arg(target)
    spec.with_arg(link)
    return spec^


def test_join_adds_one_slash_and_make_dirs_accepts_a_trailing_slash() raises:
    """`join` does not double a slash the directory ends in, and `make_dirs`
    of a path ending in a slash makes the directory and its parents."""
    assert_equal(join("/a/", "b"), "/a/b")
    assert_equal(join("/a", "b"), "/a/b")
    var dir = join(_scratch("cu-files-slash"), "x/y/")
    make_dirs(dir, "make " + dir)
    assert_true(path_exists(join(dir, ".")))


def test_a_failed_file_operation_names_the_operation_it_was() raises:
    """Reading, hashing, listing, moving, syncing and `stat` of a path that is
    not there each fail with an `IoError` naming the operation, as the caller
    gave it."""
    var dir = _scratch("cu-files-missing")
    var gone = join(dir, "gone")
    var got = IoError(String(), String())
    try:
        _ = meta(gone)
    except e:
        got = e.copy()
    assert_equal(got.what, gone)
    assert_true(got.why.byte_length() > 0)
    got = IoError(String(), String())
    try:
        _ = read_bytes(gone)
    except e:
        got = e.copy()
    assert_equal(got.what, "read " + gone)
    assert_true(got.why.byte_length() > 0)
    got = IoError(String(), String())
    try:
        _ = file_sha256(gone)
    except e:
        got = e.copy()
    assert_equal(got.what, "read " + gone)
    assert_true(got.why.byte_length() > 0)
    got = IoError(String(), String())
    try:
        _ = list_names(gone, "list gone")
    except e:
        got = e.copy()
    assert_equal(got.what, "list gone")
    assert_true(got.why.byte_length() > 0)
    got = IoError(String(), String())
    try:
        move(gone, join(dir, "elsewhere"), "move gone")
    except e:
        got = e.copy()
    assert_equal(got.what, "move gone")
    assert_true(got.why.byte_length() > 0)
    got = IoError(String(), String())
    try:
        sync_file(gone)
    except e:
        got = e.copy()
    assert_equal(got.what, gone)
    assert_true(got.why.byte_length() > 0)
    got = IoError(String(), String())
    try:
        sync_dir(gone)
    except e:
        got = e.copy()
    assert_equal(got.what, gone)
    assert_true(got.why.byte_length() > 0)


def test_remove_tree_removes_a_link_and_never_what_it_points_to() raises:
    """Removing a symbolic link removes the link and leaves its target
    directory and the files in it."""
    var dir = _scratch("cu-files-link")
    var real = join(dir, "real")
    make_dir(real, "make " + real)
    var kept = join(real, "kept")
    write_file(kept, "kept", "write kept")
    var link = join(dir, "link")
    var made = run_with_timeout(_ln(real, link), 60_000, 4096)
    assert_equal(Int(made.exit.exit_code), 0)
    remove_tree(link, "remove " + link)
    assert_false(path_exists(link))
    assert_equal(read_text(kept), "kept")


def test_remove_tree_that_cannot_remove_a_file_names_what_it_was_removing() raises:
    """A tree holding a file its directory does not let the owner remove fails
    with the operation the caller named; for a user the mode does not stop
    (root) the tree is removed."""
    var dir = _scratch("cu-files-locked")
    var outer = join(dir, "outer")
    make_dir(outer, "make " + outer)
    write_file(join(outer, "inner"), "inner", "write inner")
    chmod_path(outer, 0o500)
    var what = "remove the locked tree"
    var got = IoError(String(), String())
    var failed = False
    try:
        remove_tree(outer, what)
    except e:
        got = e.copy()
        failed = True
    if not failed:
        # The mode did not stop this user (root): the tree is gone.
        assert_false(path_exists(outer))
        return
    chmod_path(outer, 0o700)
    assert_equal(got.what, what)
    assert_true(got.why.byte_length() > 0)


def _get_of(url: String) -> Get:
    return Get(url.copy(), String(API_JSON), Optional[String](), Optional[UInt64]())


def test_the_scripted_web_with_no_answer_left_fails_the_get() raises:
    """A scripted web that has given every answer it had raises
    `GET: no scripted answer is left`."""
    var web = FakeWeb()
    var got = PortError(String(), String())
    try:
        _ = web.get(_get_of("https://x.example.com/a"), Optional[String]())
    except e:
        got = e.copy()
    assert_equal(got.what, "GET")
    assert_equal(got.why, "no scripted answer is left")


def test_the_scripted_web_refuses_to_overwrite_the_file_a_200_is_written_to() raises:
    """A scripted 200 whose target file exists fails naming `write <path>`
    and leaves the file as it was."""
    var dir = _scratch("cu-fake-target")
    var target = join(dir, "there")
    write_file(target, "old", "write there")
    var web = FakeWeb().then(head_of(200), "new")
    var got = PortError(String(), String())
    try:
        _ = web.get(_get_of("https://x.example.com/a"), Optional[String](target))
    except e:
        got = e.copy()
    assert_equal(got.what, "write " + target)
    assert_true(got.why.byte_length() > 0)
    assert_equal(read_text(target), "old")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
