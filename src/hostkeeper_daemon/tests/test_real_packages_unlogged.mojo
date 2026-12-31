# =============================================================================
# test_real_packages_unlogged.mojo -- the real package store with no log given: a mirror that gave other bytes is said on standard
# error, and the fetch still succeeds.
# =============================================================================
#
# The port of the last arm of `RealPackages::pinned` of crates/hostkeeper-daemon/src/real_packages.rs (the `store_digest_mismatch`
# line goes to `eprintln!` when no log was given). The Rust test of the mismatch (ported in test_real_packages.mojo) gives the store
# a log and reads the line; the line on standard error cannot be read back, so this test asserts what is left to assert: the fetch
# succeeds with the right bytes, and asks the mirror first and the store of the entry's location second.
#
# Not ported: the text on standard error. A test cannot read the process's own standard error.
# =============================================================================

from hostkeeper_config.daemon import Bounds
from hostkeeper_config.names import ServiceName
from hostkeeper_package.fakes import FakeFetcher, Serve, bytes_of, sha256_hex
from hostkeeper_package.stores import Stores, parse
from hostkeeper_proto.release import Location, Target
from hostkeeper_steps._sys import join, mkdir, read_file
from hostkeeper_steps.fakes import FakeClock
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_daemon.real_packages import RealPackages
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime Store = RealPackages[FakeFetcher, FakeFetcher, FakeClock, AlertSink]
"""The real store over fakes, its log type the daemon's alert sink (none is given)."""


# Proves a mirror that gave other bytes before the location gave the right ones does not fail the fetch when the store has no log:
# the `.pkg` is fetched, its bytes are the entry's, and the two stores were asked in order, the mirror first. Catches a store with
# no log that fails, or stops at the mirror's wrong bytes, instead of saying so on standard error and going on.
def test_a_mirror_with_other_bytes_does_not_fail_a_store_with_no_log() raises:
    var scratch = Scratch.new("pinned-unlogged")
    var packages = join(scratch.path, "packages")
    mkdir(packages)
    var bytes = bytes_of("the signed pkg")
    var locator = String("hello/1.0.0/hello-1.0.0-macos-arm64.pkg")
    var stores = parse(
        bytes_of(
            '[[store]]\nname = "channel"\nkind = "https"\nbase = "https://releases.example/"\n\n'
            + '[[store]]\nname = "lan"\nkind = "oci"\nbase = "https://lan.example/"\n'
            + 'mirror = true\nrepository = "releases"\n'
        ),
        UInt32(0),
    )
    var fetcher = FakeFetcher(FakeClock())
    var mirror = "https://lan.example/v2/releases/blobs/sha256:" + sha256_hex(bytes)
    var origin = "https://releases.example/" + locator
    fetcher.route(mirror, Serve.bytes(bytes_of("wrong bytes"), True, 4096))
    fetcher.route(origin, Serve.bytes(bytes.copy(), True, 4096))
    var locations = List[Location]()
    locations.append(Location("channel", locator))
    var entry = Target("macos-pkg", locations^, sha256_hex(bytes), UInt64(len(bytes)), None, None, None, None)

    var store = Store(fetcher.copy(), FakeClock(), Bounds(), stores^, packages)
    var pinned = store.pinned(ServiceName.parse("hello"), entry)
    assert_true(read_file(pinned.path()) == bytes)
    var asked = fetcher.urls()
    assert_equal(len(asked), 2)
    assert_equal(asked[0], mirror)
    assert_equal(asked[1], origin)
    _ = pinned^
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
