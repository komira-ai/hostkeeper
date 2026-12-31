# =============================================================================
# test_real_packages.mojo -- the real package store: the table that maps every failure of the pinned fetch onto the daemon's closed
# set of reasons, and the fetch of a `.pkg` by its pin through the host's stores.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/real_packages.rs, whole:
# every_pinned_failure_maps_to_one_closed_reason,
# package_errors_say_their_refusal_outcome_and_class,
# a_pkg_is_fetched_by_its_pin_into_a_file_that_lives_as_long_as_the_answer and
# a_host_with_no_store_has_no_source_and_a_mirror_with_other_bytes_is_logged.
# Not ported: none.
#
# The Rust `FakeFetcher` of the file is `hostkeeper_package.fakes.FakeFetcher` (it serves the bodies it was told by URL, answers 404
# for any other, and records each URL asked: `urls()`); the Rust `FakeClock` of the daemon's testing module is the steps' `FakeClock`;
# the Rust `Arc<Mutex<Vec<String>>>` of log lines is a `Notes`. The Rust test of the staging directory reads the names in it; an
# absent directory has none.
# =============================================================================

from hostkeeper_config.daemon import Bounds
from hostkeeper_config.names import ServiceName
from hostkeeper_hook import Class, Outcome
from hostkeeper_package.fakes import FakeFetcher, Serve, bytes_of, sha256_hex
from hostkeeper_package.failure import (
    FETCH_FAILED,
    NO_SPACE,
    NO_STORE,
    PACKAGE_DIGEST_MISMATCH,
    STORE_DIGEST_MISMATCH,
    PackageFailure,
    reasons,
)
from hostkeeper_package.stores import Stores, parse
from hostkeeper_placed.rig import there
from hostkeeper_proto.release import Location, Target
from hostkeeper_steps._sys import join, list_names, mkdir, read_file
from hostkeeper_steps.fakes import FakeClock, Notes
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_daemon.packages import PackageError, PackageRefusal
from hostkeeper_daemon.real_packages import RealPackages, refusal_of
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.testing_packages import FakePackages
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime SERVICE = "hello"

comptime Store = RealPackages[FakeFetcher, FakeFetcher, FakeClock, AlertSink]
"""The real store over fakes: its web fetcher, no coordinator, a clock that does not move, the daemon's alert sink."""


def _service() raises -> ServiceName:
    return ServiceName.parse(SERVICE)


def _names(dir: String) -> List[String]:
    """The sorted names in `dir`; empty when it is not there."""
    try:
        return list_names(dir)
    except:
        return List[String]()


def _has(found: List[String], text: String) -> Bool:
    for i in range(len(found)):
        if found[i] == text:
            return True
    return False


def _failed(store: Store, entry: Target) raises -> PackageError:
    """The error of the fetch of `entry`, which must fail."""
    var service = _service()
    try:
        _ = store.pinned(service, entry)
    except e:
        return e.copy()
    raise Error("the fetch of the entry did not fail")


def _assert_refused(error: PackageError, refusal: Refusal, outcome: Outcome, class_: Class) raises:
    assert_true(error.refusal() == refusal, String(error))
    assert_true(error.outcome() == outcome, String(error))
    assert_true(error.class_() == class_, String(error))
    assert_true(error.kind == PackageError.REFUSED, String(error))


def _row(reason: String, refusal: Refusal, outcome: Outcome, class_: Class) raises:
    """The library token `reason` of a pinned fetch maps to `refusal`, with the library's `outcome` and `class_`."""
    var known = reasons()
    assert_true(_has(known, reason), reason + " is a reason of the library")
    var failed = PackageFailure(outcome, class_, reason)
    var refused = refusal_of(failed)
    assert_true(refused.refusal == refusal, reason)
    assert_true(refused.outcome == outcome, reason)
    assert_true(refused.class_ == class_, reason)
    # The library's own token, but for its digest mismatch, which is the daemon's `digest_mismatch`.
    var token = String("digest_mismatch") if reason == PACKAGE_DIGEST_MISMATCH else reason
    assert_equal(refused.refusal.token(), token, reason)
    assert_equal(refused.detail, String(failed))


# Proves a failure of the fetch reaches the daemon as one refusal of the closed set with the library's outcome and class: each
# library token a pinned fetch gives maps to one refusal, the daemon's `digest_mismatch` for the library's
# `package_digest_mismatch` and the library's own token for the others; a token the library adds later is `package_failed`; and
# every token of the closed set is 1 to 64 bytes of `[a-z0-9_]`, none twice. Catches a failure of the fetch that reaches the daemon
# as a free string, a token the closed set does not hold, or an outcome or class the library did not give.
def test_every_pinned_failure_maps_to_one_closed_reason() raises:
    _row(PACKAGE_DIGEST_MISMATCH, Refusal.DIGEST_MISMATCH, Outcome.FAILURE, Class.RELEASE)
    _row(FETCH_FAILED, Refusal.FETCH_FAILED, Outcome.DEFERRED, Class.ENVIRONMENT)
    _row(NO_SPACE, Refusal.NO_SPACE, Outcome.DEFERRED, Class.ENVIRONMENT)
    _row(NO_STORE, Refusal.NO_STORE, Outcome.FAILURE, Class.ENVIRONMENT)
    _row(STORE_DIGEST_MISMATCH, Refusal.STORE_DIGEST_MISMATCH, Outcome.DEFERRED, Class.ENVIRONMENT)

    var unknown = refusal_of(PackageFailure(Outcome.DEFERRED, Class.ENVIRONMENT, "brand_new"))
    assert_true(unknown.refusal == Refusal.PACKAGE_FAILED)
    assert_true(unknown.outcome == Outcome.DEFERRED)
    assert_true(unknown.class_ == Class.ENVIRONMENT)

    var seen = List[String]()
    var all = Refusal.all()
    for i in range(len(all)):
        var token = all[i].token()
        var grammar = token.byte_length() >= 1 and token.byte_length() <= 64
        var bytes = token.as_bytes()
        for k in range(len(bytes)):
            var b = bytes[k]
            if not ((b >= 97 and b <= 122) or (b >= 48 and b <= 57) or b == 95):
                grammar = False
        assert_true(grammar, String(all[i]) + ": " + token)
        assert_false(_has(seen, token), token + " twice")
        seen.append(token)


def _error_row(error: PackageError, refusal: Refusal, outcome: Outcome, class_: Class) raises:
    assert_true(error.refusal() == refusal, String(error))
    assert_true(error.outcome() == outcome, String(error))
    assert_true(error.class_() == class_, String(error))


# Proves a package error says its token, outcome and class as its variant does (not found and a digest mismatch blame the release
# and fail; no space, any other failure and a refusal of the real store as it was made), and a refusal's text keeps its token.
# Catches an error that reports another token, outcome or class than its variant says, and a refusal whose text drops its token.
def test_package_errors_say_their_refusal_outcome_and_class() raises:
    var refused = PackageError.refused(
        PackageRefusal(Refusal.PACKAGE_IO_ERROR, Outcome.DEFERRED, Class.ENVIRONMENT, "the disk")
    )
    assert_equal(String(refused), "the disk (io_error)")
    _error_row(PackageError.not_found("n"), Refusal.PACKAGE_NOT_FOUND, Outcome.FAILURE, Class.RELEASE)
    _error_row(PackageError.digest_mismatch("d"), Refusal.DIGEST_MISMATCH, Outcome.FAILURE, Class.RELEASE)
    _error_row(PackageError.no_space("s"), Refusal.NO_SPACE, Outcome.DEFERRED, Class.ENVIRONMENT)
    _error_row(PackageError.other("o"), Refusal.PACKAGE_FAILED, Outcome.DEFERRED, Class.ENVIRONMENT)
    _error_row(refused, Refusal.PACKAGE_IO_ERROR, Outcome.DEFERRED, Class.ENVIRONMENT)


struct _Rig(Movable):
    """A packages directory in a scratch directory and the fetcher the store asks."""

    var scratch: Scratch
    var packages: String
    var fetcher: FakeFetcher

    def __init__(out self, name: String) raises:
        self.scratch = Scratch.new(name)
        self.packages = join(self.scratch.path, "packages")
        mkdir(self.packages)
        self.fetcher = FakeFetcher(FakeClock())

    def open(self, var stores: Stores) -> Store:
        """A store over the packages directory that serves what the fetcher was routed, through `stores`."""
        return Store(self.fetcher.copy(), FakeClock(), Bounds(), stores^, self.packages)


def _channel() raises -> Stores:
    """The host's stores: `channel`, an https store."""
    return parse(
        bytes_of('[[store]]\nname = "channel"\nkind = "https"\nbase = "https://releases.example/"\n'),
        UInt32(0),
    )


def _pkg_entry(locator: String, bytes: List[UInt8]) -> Target:
    """An entry whose artifact is at `locator` of `channel`, and no attestation."""
    var locations = List[Location]()
    locations.append(Location("channel", locator))
    return Target("macos-pkg", locations^, sha256_hex(bytes), UInt64(len(bytes)), None, None, None, None)


# Proves a `.pkg` is fetched by its pin alone: the real store fetches the entry's artifact (the one request its location names)
# into a staging file of the service's package directory that lives as long as the answer and is gone with it; other bytes are
# `package_digest_mismatch` (`digest_mismatch`, a release failure) and leave nothing; and the fake source answers a digest it does
# not serve with its refusal. Catches a `.pkg` fetched into a file the store deletes before the installer's `stage` reads it, a
# pinned fetch that asks for an attestation, a refusal of the library mapped to another reason, and a fake that answers anything
# but its refusal for a digest it does not serve.
def test_a_pkg_is_fetched_by_its_pin_into_a_file_that_lives_as_long_as_the_answer() raises:
    var rig = _Rig("pinned")
    var bytes = bytes_of("the signed pkg")
    var locator = String("hello/1.0.0/hello-1.0.0-macos-arm64.pkg")
    var url = "https://releases.example/" + locator
    rig.fetcher.route(url, Serve.bytes(bytes.copy(), True, 4096))
    var store = rig.open(_channel())
    var pinned = store.pinned(_service(), _pkg_entry(locator, bytes))
    assert_true(read_file(pinned.path()) == bytes)
    assert_true(pinned.path().startswith(join(rig.packages, SERVICE)), pinned.path())
    var asked = rig.fetcher.urls()
    assert_equal(len(asked), 1)
    assert_equal(asked[0], url)
    var path = pinned.path()
    _ = pinned^
    assert_false(there(path), "the staging file goes with the answer")

    var other = _failed(store, _pkg_entry(locator, bytes_of("other bytes")))
    _assert_refused(other, Refusal.DIGEST_MISMATCH, Outcome.FAILURE, Class.RELEASE)
    assert_equal(len(_names(join(rig.packages, SERVICE))), 0, "no staging file is left")

    var fake = FakePackages.new(rig.packages)
    var missed = _failed_fake(fake, _pkg_entry(locator, bytes))
    assert_true(missed.kind == PackageError.DIGEST_MISMATCH, String(missed))
    _ = rig.scratch.path  # the directory goes with its last use: keep it until here


def _failed_fake(fake: FakePackages, entry: Target) raises -> PackageError:
    var service = _service()
    try:
        _ = fake.pinned(service, entry)
    except e:
        return e.copy()
    raise Error("the fake served a digest it was not given")


# Proves a host with no store has no source and a mirror that gave other bytes is not silent: with no store the fetch is `no_store`
# (a failure of the environment) and asks nothing; a mirror that gives other bytes before the location gives the right ones is
# logged as `store_digest_mismatch` naming it, and the fetch still succeeds. Catches a host with no store resolving an entry anyway,
# and a mirror that gave other bytes going unsaid.
def test_a_host_with_no_store_has_no_source_and_a_mirror_with_other_bytes_is_logged() raises:
    var rig = _Rig("pinned-stores")
    var bytes = bytes_of("the signed pkg")
    var locator = String("hello/1.0.0/hello-1.0.0-macos-arm64.pkg")
    var entry = _pkg_entry(locator, bytes)

    var none = rig.open(Stores())
    var refused = _failed(none, entry)
    _assert_refused(refused, Refusal.NO_STORE, Outcome.FAILURE, Class.ENVIRONMENT)
    assert_equal(len(rig.fetcher.urls()), 0)

    var both = parse(
        bytes_of(
            '[[store]]\nname = "channel"\nkind = "https"\nbase = "https://releases.example/"\n\n'
            + '[[store]]\nname = "lan"\nkind = "oci"\nbase = "https://lan.example/"\n'
            + 'mirror = true\nrepository = "releases"\n'
        ),
        UInt32(0),
    )
    var mirror = "https://lan.example/v2/releases/blobs/sha256:" + sha256_hex(bytes)
    rig.fetcher.route(mirror, Serve.bytes(bytes_of("wrong bytes"), True, 4096))
    rig.fetcher.route("https://releases.example/" + locator, Serve.bytes(bytes.copy(), True, 4096))
    var logged = Notes()
    var store = rig.open(both^).with_log(AlertSink.into(logged))
    var pinned = store.pinned(_service(), entry)
    assert_true(read_file(pinned.path()) == bytes)
    var lines = logged.lines()
    assert_equal(len(lines), 1)
    assert_equal(
        lines[0],
        "store_digest_mismatch: the store lan gave other bytes than the entry names for hello",
    )
    _ = pinned^  # the staging file goes with the answer: keep it until here
    _ = rig.scratch.path  # the directory goes with its last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
