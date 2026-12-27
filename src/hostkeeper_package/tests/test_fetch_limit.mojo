# =============================================================================
# test_fetch_limit.mojo -- a fetch past its size limit is refused: `max_package_bytes` of the config's bounds, and the size
# the entry names.
# =============================================================================
#
# New in the Mojo port (the step's named test, "a fetch past its size limit is refused"; the Rust crate has the rows in
# tests/fetch.rs and src/entry_tests.rs, which test_fetch.mojo and test_entry.mojo port). The host of these tests has
# `max_package_bytes` 64 and `fetch_timeout_secs` 50.
#
# Two ways to be past the limit, each refused with the Rust reason and with the staging file gone:
#
#   * an entry whose size is above `max_package_bytes` (or 0) is refused before anything is asked: `package_digest_mismatch`
#     of the release, not one request, no staging directory made;
#   * a store that sends more bytes than the entry's size (which is at most `max_package_bytes`), announced or not, is stopped
#     at the first chunk past it and counts as having given other bytes: `package_digest_mismatch` of the release for a
#     location, `store_digest_mismatch` deferred when only mirrors answered. The bytes it gave are not all read.
#
# And the edge: an entry of exactly `max_package_bytes` bytes is fetched.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_package.failure import PackageFailure
from hostkeeper_package.fakes import (
    FakeFetcher,
    Host,
    Serve,
    artifact_url,
    bytes_of,
    entry_of,
    locations,
    mirror_url,
    sha256_hex,
    ARTIFACT_AT,
    ARCHIVE,
)
from hostkeeper_proto.release import Target
from hostkeeper_package._sys import join, lstat, read_text


def _host(name: String, mirrors: Bool) raises -> Host:
    return Host.new(test_tmpdir(), name, mirrors)


def _refusal(host: Host, fetcher: FakeFetcher, target: Target) raises -> PackageFailure:
    try:
        _ = host.run(fetcher.copy(), target)
    except e:
        return e.copy()
    raise Error("taken: the entry was pinned")


def _body(size: Int) -> List[UInt8]:
    """`size` bytes of `p`."""
    return bytes_of(String("p") * size)


def _one(a: String) -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    return out^


def _exists(path: String) raises -> Bool:
    return Bool(lstat(path))


# Proves an entry whose size is above `max_package_bytes` is refused as `package_digest_mismatch` of the release before
# anything is asked, however small the bytes the store has, and the service's staging directory is not even made. Catches a
# size limit checked after the transfer, and one checked against the store's bytes instead of the entry's.
def test_an_entry_above_the_limit_is_refused_before_anything_is_asked() raises:
    var host = _host("limit_entry", True)
    var fetcher = FakeFetcher(host.clock.copy())
    var small = _body(10)
    fetcher.route(artifact_url(), Serve.bytes(small.copy(), True, 7))
    fetcher.route(mirror_url("m1"), Serve.bytes(small.copy(), True, 7))
    var target = entry_of(_body(65), locations(_one("a"), _one(ARTIFACT_AT)))
    assert_equal(target.bytes, UInt64(65))
    assert_true(_refusal(host, fetcher, target) == PackageFailure.release("package_digest_mismatch"))
    assert_equal(len(fetcher.urls()), 0)
    assert_false(_exists(join(host.root(), "svc")))
    assert_equal(len(host.staged()), 0)


# Proves a store that sends more bytes than the limit is stopped and refused: an entry that is right (30 bytes) from a
# location that sends 200, announced and then not announced, is `package_digest_mismatch` of the release; the transfer ends
# at the first chunk past the entry's size, so the bytes given are far fewer than the 200; and the staging file is gone.
# Catches a store that is read to its end, one whose extra bytes are accepted, and a staging file left behind.
def test_a_store_that_sends_more_than_the_limit_is_stopped_and_refused() raises:
    var announced_host = _host("limit_store_announced", False)
    var announced = FakeFetcher(announced_host.clock.copy())
    announced.route(artifact_url(), Serve.bytes(_body(200), True, 7))
    var target = entry_of(bytes_of(ARCHIVE), locations(_one("a"), _one(ARTIFACT_AT)))
    assert_true(_refusal(announced_host, announced, target) == PackageFailure.release("package_digest_mismatch"))
    assert_equal(announced.calls()[0].given, UInt64(0))
    assert_equal(len(announced_host.staged()), 0)

    var streamed_host = _host("limit_store_streamed", False)
    var streamed = FakeFetcher(streamed_host.clock.copy())
    streamed.route(artifact_url(), Serve.unannounced(_body(200)))
    assert_true(_refusal(streamed_host, streamed, target) == PackageFailure.release("package_digest_mismatch"))
    assert_equal(streamed.calls()[0].given, UInt64(35))
    assert_equal(len(streamed_host.staged()), 0)


# Proves a mirror that sends more bytes than the limit is stopped too, and is the deferred `store_digest_mismatch` when only
# mirrors answered (the entry's own location is of a store the host does not define). Catches a mirror's excess blamed on the
# release.
def test_a_mirror_that_sends_more_than_the_limit_defers() raises:
    var host = _host("limit_mirror", True)
    var fetcher = FakeFetcher(host.clock.copy())
    fetcher.route(mirror_url("m1"), Serve.unannounced(_body(200)))
    fetcher.route(mirror_url("m2"), Serve.bytes(_body(200), True, 7))
    var target = entry_of(bytes_of(ARCHIVE), locations(_one("nowhere"), _one(ARTIFACT_AT)))
    assert_true(_refusal(host, fetcher, target) == PackageFailure.deferred("store_digest_mismatch"))
    var calls = fetcher.calls()
    assert_equal(len(calls), 2)
    assert_equal(calls[0].given, UInt64(35))
    assert_equal(calls[1].given, UInt64(0))
    assert_equal(len(host.staged()), 0)


# Proves an entry of exactly `max_package_bytes` is fetched, and a store that sends one byte more than that is refused.
# Catches a limit that is off by one on either side.
def test_the_limit_itself_is_fetched_and_one_byte_more_is_refused() raises:
    var host = _host("limit_edge", False)
    var exact = _body(64)
    var target = entry_of(exact.copy(), locations(_one("a"), _one(ARTIFACT_AT)))
    var fetcher = FakeFetcher(host.clock.copy())
    fetcher.route(artifact_url(), Serve.bytes(exact.copy(), True, 7))
    var pinned = host.run(fetcher.copy(), target)
    assert_equal(pinned.size(), UInt64(64))
    assert_equal(pinned.sha256().as_str(), sha256_hex(exact))
    assert_equal(read_text(pinned.path()), String("p") * 64)
    _ = pinned^

    var more = FakeFetcher(host.clock.copy())
    more.route(artifact_url(), Serve.unannounced(_body(65)))
    assert_true(_refusal(host, more, target) == PackageFailure.release("package_digest_mismatch"))
    assert_equal(len(host.staged()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
