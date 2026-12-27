# =============================================================================
# test_fetch.mojo -- fetch of an entry's artifact by its pin, through the public API only: the host's stores are a real
# stores.toml in a scratch directory, and the network is a fake fetcher keyed by URL. The clock moves only when a test moves
# it.
# =============================================================================
#
# The port of crates/hostkeeper-package/tests/fetch.rs with its support (tests/fetch/support.rs, which is
# `hostkeeper_package.fakes.Host` and the entries and URLs of the rows); every test is ported, with the same names. The
# rows that are the network adapter's own (tests/fetch/network.rs) are another file's.
#
# `Serve` of the support (an enum of what the fake network answers) is `fakes.Serve` (`bytes`, `unannounced`, `status`,
# `hang`), and the fetcher's clock is the fake the host holds, which `Serve.hang` moves past any deadline.
#
# New in the Mojo port: `a_source_is_asked_with_its_stores_credential_origin_and_redirects` (the support's host defines an
# oci store `lan` with a basic credential and an https store with one redirect, which no Rust row asks) and the deadline of
# the source after a hung one (`a_hung_mirror_does_not_use_up_the_next_sources_deadline` also reads the deadline).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_package.entry import Pinned
from hostkeeper_package.failure import PackageFailure
from hostkeeper_package.fakes import (
    ARCHIVE,
    ARTIFACT_AT,
    FakeFetcher,
    Host,
    Serve,
    artifact_url,
    bytes_of,
    entry,
    entry_of,
    locations,
    mirror_url,
    published,
    sha256_hex,
    stamp_at,
    wrong,
)
from hostkeeper_proto.release import Blob, Target
from hostkeeper_package._sys import chmod, join, lstat, mkdir, read_text, write_atomic


def _host(name: String, mirrors: Bool) raises -> Host:
    return Host.new(test_tmpdir(), name, mirrors)


def _archive() -> List[UInt8]:
    return bytes_of(ARCHIVE)


def _refusal(host: Host, fetcher: FakeFetcher, target: Target) raises -> PackageFailure:
    """What the fetch is refused with; raises when it pins."""
    try:
        _ = host.run(fetcher.copy(), target)
    except e:
        return e.copy()
    raise Error("taken: the entry was pinned")


def _asked(fetcher: FakeFetcher, urls: List[String]) -> List[String]:
    """The URLs of `urls` that `fetcher` was asked for, in order."""
    var out = List[String]()
    var seen = fetcher.urls()
    for i in range(len(seen)):
        for j in range(len(urls)):
            if seen[i] == urls[j]:
                out.append(seen[i].copy())
                break
    return out^


def _same(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def _one(a: String) -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    return out^


def _two(a: String, b: String) -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    out.append(b.copy())
    return out^


def _three(a: String, b: String, c: String) -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    out.append(b.copy())
    out.append(c.copy())
    return out^


def _exists(path: String) raises -> Bool:
    return Bool(lstat(path))


# Proves a mirror that answers with the right bytes is asked first, the location is never asked, and the pinned artifact has
# the entry's size and SHA-256; the staging file is the only file left, and it is removed with its value. Catches mirrors
# tried after the locations, a location asked although a mirror gave the bytes, and a staging file left behind.
def test_a_mirror_with_the_right_bytes_wins_and_the_locations_are_not_asked() raises:
    var host = _host("mirror_wins", True)
    var fetcher = FakeFetcher(host.clock.copy())
    fetcher.route(mirror_url("m1"), Serve.bytes(_archive(), True, 7))
    fetcher.route(artifact_url(), Serve.bytes(wrong(), True, 7))
    var pinned = host.run(fetcher.copy(), entry())
    assert_equal(len(pinned.other_bytes), 0)
    _same(_asked(fetcher, _two(mirror_url("m1"), artifact_url())), _one(mirror_url("m1")))
    assert_equal(pinned.sha256().as_str(), sha256_hex(_archive()))
    assert_equal(pinned.size(), UInt64(len(_archive())))
    assert_equal(read_text(pinned.path()), ARCHIVE)
    assert_equal(len(host.staged()), 1)
    var kept = pinned.path()
    _ = pinned^
    assert_false(_exists(kept))
    assert_equal(len(host.staged()), 0)


# Proves a mirror that answers with other bytes and then a location with the right ones: the location wins and the mirror
# is reported as having given other bytes, once; the second mirror, being down, is asked too. Catches a mirror's wrong bytes
# failing the order when a location has the right ones, and a mismatch that is not reported.
def test_a_mirror_with_other_bytes_is_reported_and_the_location_is_used() raises:
    var host = _host("mirror_wrong", True)
    var fetcher = FakeFetcher(host.clock.copy())
    fetcher.route(mirror_url("m1"), Serve.bytes(wrong(), True, 7))
    fetcher.route(artifact_url(), Serve.bytes(_archive(), True, 7))
    var pinned = host.run(fetcher.copy(), entry())
    _same(pinned.other_bytes, _one("m1"))
    _same(
        _asked(fetcher, _three(mirror_url("m1"), mirror_url("m2"), artifact_url())),
        _three(mirror_url("m1"), mirror_url("m2"), artifact_url()),
    )


# Proves only mirrors that answer with other bytes (the entry's locations name a store the host does not define) is
# `store_digest_mismatch`, deferred, and a location that also gave other bytes makes it the release's fault, a mirror down
# and a location wrong too. Catches a mirror's disagreement blamed on the release, and a location's blamed on the host.
def test_only_mirrors_with_other_bytes_defer_and_a_wrong_location_fails_the_release() raises:
    var host = _host("only_mirrors", True)
    var undefined = entry_of(_archive(), locations(_one("nowhere"), _one(ARTIFACT_AT)))
    var fetcher = FakeFetcher(host.clock.copy())
    fetcher.route(mirror_url("m1"), Serve.bytes(wrong(), True, 7))
    fetcher.route(mirror_url("m2"), Serve.bytes(wrong(), True, 7))
    assert_true(_refusal(host, fetcher, undefined) == PackageFailure.deferred("store_digest_mismatch"))
    assert_equal(len(host.staged()), 0)

    var second = FakeFetcher(host.clock.copy())
    second.route(mirror_url("m1"), Serve.bytes(wrong(), True, 7))
    second.route(mirror_url("m2"), Serve.status(503))
    second.route(artifact_url(), Serve.bytes(wrong(), True, 7))
    assert_true(_refusal(host, second, entry()) == PackageFailure.release("package_digest_mismatch"))
    assert_equal(len(host.staged()), 0)


# Proves a mirror that hangs past the deadline is given up on and a location, with its own deadline, gives the bytes; the
# hung mirror is not "other bytes"; and the location's deadline is the fetch timeout (50 s) from when it was asked. Catches
# one deadline shared by all sources (the location would have none left) and a hang counted as a mismatch.
def test_a_hung_mirror_does_not_use_up_the_next_sources_deadline() raises:
    var host = _host("mirror_hangs", True)
    var fetcher = FakeFetcher(host.clock.copy())
    fetcher.route(mirror_url("m1"), Serve.hang())
    fetcher.route(artifact_url(), Serve.bytes(_archive(), True, 7))
    var pinned = host.run(fetcher.copy(), entry())
    assert_equal(len(pinned.other_bytes), 0)
    var calls = fetcher.calls()
    var last = calls[len(calls) - 1].copy()
    assert_equal(last.url, artifact_url())
    assert_true(last.limit.deadline == stamp_at(host.clock, host.clock.mono_secs() + 50))
    assert_true(calls[0].limit.deadline == stamp_at(host.clock, 1050))


# Proves every source down (a status, nothing there, a hang) is `fetch_failed`, deferred, and nothing is left staged. Catches
# a down source treated as bad bytes.
def test_every_source_down_defers_with_fetch_failed() raises:
    var host = _host("all_down", True)
    var fetcher = FakeFetcher(host.clock.copy())
    fetcher.route(mirror_url("m1"), Serve.status(500))
    fetcher.route(mirror_url("m2"), Serve.hang())
    fetcher.route(artifact_url(), Serve.status(404))
    assert_true(_refusal(host, fetcher, entry()) == PackageFailure.deferred("fetch_failed"))
    assert_equal(len(host.staged()), 0)


# Proves with no mirror, every location of the entry giving other bytes is the release's fault. Catches wrong bytes at a
# location treated as a fault of the host.
def test_every_location_with_other_bytes_fails_the_release() raises:
    var host = _host("all_wrong", False)
    var both = entry_of(_archive(), locations(_two("a", "b"), _two(ARTIFACT_AT, ARTIFACT_AT)))
    var at_b = "https://b.example/" + String(ARTIFACT_AT)
    var fetcher = FakeFetcher(host.clock.copy())
    fetcher.route(artifact_url(), Serve.bytes(wrong(), True, 7))
    fetcher.route(at_b, Serve.bytes(wrong(), True, 7))
    assert_true(_refusal(host, fetcher, both) == PackageFailure.release("package_digest_mismatch"))
    _same(fetcher.urls(), _two(artifact_url(), at_b))
    assert_equal(len(host.staged()), 0)


# Proves a host that defines no mirror and none of the entry's stores cannot ask anyone: `no_store`, a failure of the
# environment, and not one request is made; a location of an undefined store is skipped and the next is used; so is a
# location whose locator breaks the grammar. Catches a missing store treated as a down source, and a skipped location that
# stops the walk.
def test_no_store_fails_the_environment_and_an_undefined_location_is_skipped() raises:
    var host = _host("no_store", False)
    var no_store = PackageFailure.environment("no_store")

    var nobody = entry_of(_archive(), locations(_one("nowhere"), _one(ARTIFACT_AT)))
    var fetcher = published(host)
    assert_true(_refusal(host, fetcher, nobody) == no_store)
    assert_equal(len(fetcher.urls()), 0)

    var bad_locator = entry_of(_archive(), locations(_one("a"), _one("../etc/passwd")))
    assert_true(_refusal(host, published(host), bad_locator) == no_store)

    var skipping = entry_of(_archive(), locations(_two("nowhere", "a"), _two(ARTIFACT_AT, ARTIFACT_AT)))
    var skipped = published(host)
    var pinned = host.run(skipped.copy(), skipping)
    assert_equal(pinned.size(), UInt64(len(_archive())))
    var urls = skipped.urls()
    for i in range(len(urls)):
        assert_false("nowhere" in urls[i], urls[i])


# Proves a source that sends one byte more than the entry's size (announced, or not announced) is stopped and counts as
# giving other bytes; one that sends one byte fewer does too. Catches a size bound that is off by one, and bytes accepted
# past the size.
def test_one_byte_over_or_under_is_other_bytes() raises:
    var over = _archive()
    over.append(UInt8(ord("!")))
    var under = _archive()
    _ = under.pop()
    var cases = List[String]()
    cases.append("announced over")
    cases.append("unannounced over")
    cases.append("under")
    var serves = List[Serve]()
    serves.append(Serve.bytes(over.copy(), True, 7))
    serves.append(Serve.unannounced(over.copy()))
    serves.append(Serve.bytes(under.copy(), True, 7))
    for i in range(len(cases)):
        var host = _host("off_by_one", False)
        var fetcher = FakeFetcher(host.clock.copy())
        fetcher.route(artifact_url(), serves[i].copy())
        assert_true(_refusal(host, fetcher, entry()) == PackageFailure.release("package_digest_mismatch"), cases[i])
        assert_equal(len(host.staged()), 0, cases[i])


# Proves an entry that asks for more than the host allows, or that no fetch can be made for, is refused before any request:
# bytes over `max_package_bytes` or 0, a digest that is not one. Catches the bound checked only after the transfer, and a
# malformed entry that reaches the network.
def test_an_entry_that_cannot_be_fetched_is_refused_before_any_request() raises:
    var host = _host("refused_first", True)
    var fetcher = published(host)
    var over = entry()
    over.bytes = 65
    var none = entry()
    none.bytes = 0
    var digest = entry()
    digest.digest = "xyz"
    var cases = List[String]()
    cases.append("bytes over max_package_bytes")
    cases.append("no bytes")
    cases.append("a digest that is not one")
    var targets = List[Target]()
    targets.append(over^)
    targets.append(none^)
    targets.append(digest^)
    for i in range(len(cases)):
        assert_true(_refusal(host, fetcher, targets[i]) == PackageFailure.release("package_digest_mismatch"), cases[i])
    assert_equal(len(fetcher.urls()), 0)
    assert_equal(len(host.staged()), 0)


# Proves orphan staging files of earlier fetches in the service's directory are removed before the fetch, and other names
# are left. Catches a fetch that leaves an earlier fetch's partial file, or removes a file that is not a staging file.
def test_orphan_staging_files_are_removed_first() raises:
    var host = _host("orphans", False)
    var dir = join(host.root(), "svc")
    mkdir(dir)
    chmod(dir, 0o755)
    var partial = bytes_of("partial")
    write_atomic(dir, ".fetch-1-1", Span(partial))
    var kept = bytes_of("kept")
    write_atomic(dir, "1.0.0", Span(kept))
    var nothing = FakeFetcher(host.clock.copy())
    assert_true(_refusal(host, nothing, entry()) == PackageFailure.deferred("fetch_failed"))
    _same(host.staged(), _one("1.0.0"))


# Proves a service directory that group or others can write is refused as `fetch_failed`, without a request. Catches staging
# files made in a directory another account can write.
def test_a_service_directory_others_can_write_is_refused() raises:
    var host = _host("open_dir", False)
    var dir = join(host.root(), "svc")
    mkdir(dir)
    chmod(dir, 0o777)
    var fetcher = published(host)
    var refusal = _refusal(host, fetcher, entry())
    chmod(dir, 0o755)
    assert_true(refusal == PackageFailure.deferred("fetch_failed"))
    assert_equal(len(fetcher.urls()), 0)


# Proves a store that gave other bytes at two sources (two locations in it) is reported once. Catches a store listed once
# per bad source, which would log one store twice.
def test_a_store_that_gave_other_bytes_twice_is_reported_once() raises:
    var host = _host("reported_once", False)
    var target = entry_of(
        _archive(),
        locations(_three("a", "a", "b"), _three("x/one", "x/two", ARTIFACT_AT)),
    )
    var fetcher = FakeFetcher(host.clock.copy())
    fetcher.route("https://a.example/x/one", Serve.bytes(wrong(), True, 7))
    fetcher.route("https://a.example/x/two", Serve.bytes(wrong(), True, 7))
    fetcher.route("https://b.example/" + String(ARTIFACT_AT), Serve.bytes(_archive(), True, 7))
    var pinned = host.run(fetcher.copy(), target)
    _same(pinned.other_bytes, _one("a"))


# Proves only the artifact's URL is ever asked for, whatever else the entry carries. Catches a fetch that asks for a second
# blob of the entry.
def test_an_entry_with_an_attestation_field_is_fetched_by_its_artifact_alone() raises:
    var host = _host("no_bundle", False)
    var target = entry()
    target.attestation = Optional[Blob](
        Blob(
            sha256_hex(bytes_of("a bundle")),
            UInt64(8),
            locations(_one("a"), _one("svc/1.0.0/svc.sigstore.json")),
        )
    )
    var fetcher = published(host)
    _ = host.run(fetcher.copy(), target)
    _same(fetcher.urls(), _one(artifact_url()))


# Proves each source is asked with its own store's credential, origin, redirects and challenge answer: an oci store with a
# basic credential (3 redirects, a token challenge may be answered), an https store with one redirect and no credential, and
# every one of them with a deadline of its own. Catches a credential sent to a store it was not made for, a store's redirects
# lost, and a source asked with the settings of the one before it.
def test_a_source_is_asked_with_its_stores_credential_origin_and_redirects() raises:
    var host = _host("asked_with", False)
    var target = entry_of(_archive(), locations(_two("lan", "b"), _two("team/app", ARTIFACT_AT)))
    var lan_url = "https://lan.example/v2/team/app/blobs/sha256:" + sha256_hex(_archive())
    var b_url = "https://b.example/" + String(ARTIFACT_AT)
    var fetcher = FakeFetcher(host.clock.copy())
    fetcher.route(lan_url, Serve.bytes(wrong(), True, 7))
    fetcher.route(b_url, Serve.bytes(_archive(), True, 7))
    var pinned = host.run(fetcher.copy(), target)
    _same(pinned.other_bytes, _one("lan"))
    var calls = fetcher.calls()
    assert_equal(len(calls), 2)
    assert_equal(calls[0].url, lan_url)
    assert_equal(calls[0].authorization.value(), "Basic dXNlcjpzZWNyZXQ=")
    assert_equal(calls[0].origin, "https://lan.example:443")
    assert_equal(calls[0].redirects, UInt32(3))
    assert_true(calls[0].answer_challenge)
    assert_equal(calls[1].url, b_url)
    assert_false(Bool(calls[1].authorization))
    assert_equal(calls[1].origin, "https://b.example:443")
    assert_equal(calls[1].redirects, UInt32(1))
    assert_false(calls[1].answer_challenge)
    assert_true(calls[0].limit.deadline == stamp_at(host.clock, 1050))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
