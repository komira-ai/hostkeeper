# =============================================================================
# test_entry.mojo -- fetch_pinned of one entry's artifact: the unit-level rows of the module's table, the staging file
# written through a writer that fails, and the coordinator's own store.
# =============================================================================
#
# The port of crates/hostkeeper-package/src/entry_tests.rs; every test is ported, with the same names. The rows with
# several sources are test_fetch.mojo (tests/fetch.rs), and the size limit is test_fetch_limit.mojo.
#
# `PinnedEnv` holds its ports as values of type parameters: the fetcher of the web and the fetcher of the coordinator
# (`Optional[K]`; a host without one is `Optional[FakeFetcher]()`), the clock, the bounds, the host's stores (a copy) and the
# packages root (a path). A read-only service directory is made with `chmod` and restored by the test itself, after the
# attempt, whether the attempt was refused or not (Rust's `ReadOnlyDir` restores it on drop). As in the Rust test, the
# orphan that cannot be removed is refused only for a user the mode binds: root removes it, so the test is for the CI's
# own user.
#
# New in the Mojo port: a location of the file's own store named `coordinator` is fetched through the web fetcher even
# when a coordinator fetcher is given, and the fetch's size is the entry's, however many bytes the size allows.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.daemon import Bounds
from hostkeeper_config.names import ServiceName
from hostkeeper_package.entry import Pinned, PinnedEnv, fetch_pinned, fetch_pinned_with
from hostkeeper_package.failure import (
    FETCH_FAILED,
    NO_SPACE,
    NO_STORE,
    PACKAGE_DIGEST_MISMATCH,
    PackageFailure,
)
from hostkeeper_package.fakes import (
    CHANNEL,
    EROFS,
    ENOSPC,
    FailingWriter,
    FakeFetcher,
    Serve,
    bytes_of,
    service_dir,
    sha256_hex,
)
from hostkeeper_package.ports import NetError
from hostkeeper_package.stage import PlainWriter, StageWriter
from hostkeeper_package.stores import Stores, parse
from hostkeeper_proto.release import Blob, Location, Target
from hostkeeper_package._sys import chmod, join, list_names, lstat, read_text, write_atomic
from hostkeeper_steps.fakes import FakeClock, scratch

comptime ARCHIVE = "the bytes of svc 1.0.0"
comptime PKG_PATH = "/repositories/acme/pool/group/config.pkg"


def _location(store: String, locator: String) -> Location:
    return Location(store, locator)


def _entry() -> Target:
    """An entry whose artifact is at two locations of the `channel` store, which is the only store the tests' host has."""
    var locations = List[Location]()
    locations.append(_location("channel", "one/svc.pkg"))
    locations.append(_location("channel", "two/svc.pkg"))
    return Target(
        "macos-pkg",
        locations^,
        sha256_hex(bytes_of(ARCHIVE)),
        UInt64(String(ARCHIVE).byte_length()),
        Optional[Blob](),
        None,
        None,
        None,
    )


def _network(clock: FakeClock) -> FakeFetcher:
    var fetcher = FakeFetcher(clock.copy())
    fetcher.route(CHANNEL + "/one/svc.pkg", Serve.bytes(bytes_of(ARCHIVE), True, 4))
    fetcher.route(CHANNEL + "/two/svc.pkg", Serve.bytes(bytes_of(ARCHIVE), True, 4))
    return fetcher^


def _channel_only() raises -> Stores:
    """The stores of a host with the `channel` store alone."""
    var text = '[[store]]\nname = "channel"\nkind = "https"\nbase = "' + CHANNEL + '/"\n'
    return parse(bytes_of(text), 0)


def _stores_with_mirror() raises -> Stores:
    """The stores of a host with the `channel` store and an `oci` mirror named `lan`."""
    var text = (
        '[[store]]\nname = "channel"\nkind = "https"\nbase = "' + CHANNEL + '/"\n'
        + '[[store]]\nname = "lan"\nkind = "oci"\nbase = "https://lan.example/"\n'
        + 'mirror = true\nrepository = "releases"\n'
    )
    return parse(bytes_of(text), 0)


def _lan_url() -> String:
    """The URL `lan` is asked for the artifact."""
    return "https://lan.example/v2/releases/blobs/sha256:" + sha256_hex(bytes_of(ARCHIVE))


def _service() raises -> ServiceName:
    return ServiceName.parse("svc")


def _pin_with[W: StageWriter](
    root: String, fetcher: FakeFetcher, stores: Stores, target: Target, writer: W
) raises -> Pinned:
    var env = PinnedEnv(fetcher.copy(), Optional[FakeFetcher](), FakeClock(), Bounds(), stores.copy(), root)
    return fetch_pinned_with(env, _service(), target, writer.copy())


def _pin(root: String, fetcher: FakeFetcher, target: Target) raises -> Pinned:
    return _pin_with(root, fetcher, _channel_only(), target, PlainWriter())


def _attempt[
    W: StageWriter
](root: String, fetcher: FakeFetcher, stores: Stores, target: Target, writer: W) raises -> Optional[PackageFailure]:
    """What the pinned fetch is refused with, none when it pins (the file is removed at once)."""
    var env = PinnedEnv(fetcher.copy(), Optional[FakeFetcher](), FakeClock(), Bounds(), stores.copy(), root)
    var name = _service()
    try:
        _ = fetch_pinned_with(env, name, target, writer.copy())
    except e:
        return Optional[PackageFailure](e.copy())
    return None


def _refusal(root: String, fetcher: FakeFetcher, target: Target) raises -> PackageFailure:
    """What the pinned fetch from the channel is refused with; raises when it pins."""
    var refused = _attempt(root, fetcher, _channel_only(), target, PlainWriter())
    if not refused:
        raise Error("taken: the entry was pinned")
    return refused.take()


def _asked(fetcher: FakeFetcher) -> List[String]:
    return fetcher.urls()


def _same(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def _one(a: String) -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    return out^


def _exists(path: String) raises -> Bool:
    return Bool(lstat(path))


# Proves a storage fault stops the fetch at once: a full disk is `no_space`, another write error is `fetch_failed`, only
# the first source is asked in each case (the fault is the host's, not the source's), and nothing is left staged. Catches
# a disk fault blamed on a source (and so retried at the next), a full disk reported as a network failure, and a partial
# file left behind.
def test_a_storage_fault_stops_at_once_with_the_hosts_reason() raises:
    var root = scratch(test_tmpdir(), "pinned_storage")
    var fetcher = _network(FakeClock())
    var full = _attempt(root, fetcher, _channel_only(), _entry(), FailingWriter(ENOSPC))
    assert_true(full.value() == PackageFailure.deferred(NO_SPACE))
    assert_equal(len(fetcher.calls()), 1)
    assert_equal(len(list_names(join(root, "svc"))), 0)

    var read_only_fetcher = _network(FakeClock())
    var read_only = _attempt(root, read_only_fetcher, _channel_only(), _entry(), FailingWriter(EROFS))
    assert_true(read_only.value() == PackageFailure.deferred(FETCH_FAILED))
    assert_equal(len(read_only_fetcher.calls()), 1)
    assert_equal(len(list_names(join(root, "svc"))), 0)


# Proves an orphan staging file that cannot be removed (a read-only service directory) defers the fetch with
# `fetch_failed` before any request, and once the directory is writable again the next fetch sweeps the orphan and
# succeeds. Catches an orphan sweep that is skipped or whose failure is ignored.
def test_an_orphan_that_cannot_be_removed_defers_before_any_request() raises:
    var root = scratch(test_tmpdir(), "pinned_orphan_stuck")
    var dir = join(root, "svc")
    service_dir(dir)
    var partial = bytes_of("partial")
    write_atomic(dir, ".fetch-1-0", Span(partial))
    var fetcher = _network(FakeClock())
    chmod(dir, 0o555)
    var refused = _attempt(root, fetcher, _channel_only(), _entry(), PlainWriter())
    chmod(dir, 0o755)
    assert_true(refused.value() == PackageFailure.deferred(FETCH_FAILED))
    assert_equal(len(fetcher.calls()), 0)
    _same(list_names(dir), _one(".fetch-1-0"))
    var pinned = _pin(root, fetcher, _entry())
    assert_equal(read_text(pinned.path()), ARCHIVE)
    _ = pinned^


# Proves a store that gave other bytes at its first two locations is reported once, and its third location, which has the
# right bytes, is used. Catches a store reported once per bad source, and a wrong location that ends the walk.
def test_other_bytes_are_reported_once_per_store() raises:
    var root = scratch(test_tmpdir(), "pinned_reported")
    service_dir(join(root, "svc"))
    var target = _entry()
    target.locations.append(_location("channel", "three/svc.pkg"))
    var fetcher = FakeFetcher(FakeClock())
    fetcher.route(CHANNEL + "/one/svc.pkg", Serve.bytes(bytes_of("wrong"), True, 4))
    fetcher.route(CHANNEL + "/two/svc.pkg", Serve.bytes(bytes_of("wrong"), True, 4))
    fetcher.route(CHANNEL + "/three/svc.pkg", Serve.bytes(bytes_of(ARCHIVE), True, 4))
    var pinned = _pin(root, fetcher, target)
    _same(pinned.other_bytes, _one("channel"))
    assert_equal(len(fetcher.urls()), 3)


# Proves the right bytes from a location give a `Pinned` whose file holds exactly those bytes and whose digest and size are
# the entry's; the file is in the service's staging directory while the `Pinned` lives and gone once it is destroyed; an
# attestation field of the entry is not read and only the artifact's URL is ever requested. Catches a pinned fetch that
# hands back a file other than the one it checked, a digest or size that is not the entry's, a staging file left behind
# after use, and a bundle asked for.
def test_a_pinned_fetch_gives_the_entrys_bytes_and_removes_the_file_on_drop() raises:
    var root = scratch(test_tmpdir(), "pinned_good")
    var fetcher = _network(FakeClock())
    var target = _entry()
    _ = target.locations.pop()
    target.attestation = Optional[Blob](Blob("not a digest", UInt64(0), List[Location]()))
    var pinned = _pin(root, fetcher, target)
    assert_equal(read_text(pinned.path()), ARCHIVE)
    assert_equal(pinned.sha256().as_str(), sha256_hex(bytes_of(ARCHIVE)))
    assert_equal(pinned.size(), UInt64(String(ARCHIVE).byte_length()))
    assert_equal(len(pinned.other_bytes), 0)
    assert_true(pinned.path().startswith(join(root, "svc") + "/.fetch-"))
    assert_equal(len(list_names(join(root, "svc"))), 1)
    _same(_asked(fetcher), _one(CHANNEL + "/one/svc.pkg"))
    var path = pinned.path()
    _ = pinned^
    assert_false(_exists(path))
    assert_equal(len(list_names(join(root, "svc"))), 0)


# Proves a location that gives other bytes is `package_digest_mismatch` of the release, every source failing to answer is
# a deferred `fetch_failed`, a host that defines none of the entry's stores has `no_store` and nothing is asked, and nothing
# is left staged in any case. Catches a wrong artifact accepted, a down network blamed on the release, a missing store
# mistaken for a source, and a partial file left behind.
def test_a_pinned_fetch_refuses_other_bytes_and_reports_a_silent_network_and_a_missing_store() raises:
    var root = scratch(test_tmpdir(), "pinned_refused")
    var svc = join(root, "svc")
    var target = _entry()
    _ = target.locations.pop()

    var wrong = FakeFetcher(FakeClock())
    wrong.route(CHANNEL + "/one/svc.pkg", Serve.bytes(bytes_of("wrong"), True, 4))
    assert_true(_refusal(root, wrong, target) == PackageFailure.release(PACKAGE_DIGEST_MISMATCH))
    assert_equal(len(list_names(svc)), 0)

    var silent = FakeFetcher(FakeClock())
    assert_true(_refusal(root, silent, target) == PackageFailure.deferred(FETCH_FAILED))
    assert_equal(len(silent.calls()), 1)
    assert_equal(len(list_names(svc)), 0)

    var nowhere = target.copy()
    nowhere.locations[0].store = "nowhere"
    var fetcher = _network(FakeClock())
    assert_true(_refusal(root, fetcher, nowhere) == PackageFailure.environment(NO_STORE))
    assert_equal(len(fetcher.calls()), 0)


# Proves a mirror that gives other bytes is asked first and recorded in `other_bytes`, and the location after it, with the
# right bytes, wins. Catches a mirror skipped in a pinned fetch, a mirror's wrong bytes ending the walk, and a mirror that
# is not reported.
def test_a_pinned_fetch_records_a_mirror_that_gave_other_bytes() raises:
    var root = scratch(test_tmpdir(), "pinned_mirror")
    var fetcher = FakeFetcher(FakeClock())
    fetcher.route(_lan_url(), Serve.bytes(bytes_of("wrong"), True, 4))
    fetcher.route(CHANNEL + "/one/svc.pkg", Serve.bytes(bytes_of(ARCHIVE), True, 4))
    var pinned = _pin_with(root, fetcher, _stores_with_mirror(), _entry(), PlainWriter())
    _same(pinned.other_bytes, _one("lan"))
    assert_equal(read_text(pinned.path()), ARCHIVE)
    _ = pinned^
    var asked = List[String]()
    asked.append(_lan_url())
    asked.append(CHANNEL + "/one/svc.pkg")
    _same(_asked(fetcher), asked)


# Proves an entry whose size is 0 or over `max_package_bytes`, or whose digest is no digest, is `package_digest_mismatch`
# of the release before any request, and nothing is staged. Catches a size or digest that no fetch can ask for being
# requested anyway.
def test_a_pinned_fetch_refuses_an_unaskable_pin_before_any_request() raises:
    var root = scratch(test_tmpdir(), "pinned_pin")
    var over = Bounds().max_package_bytes + 1
    var sizes = List[UInt64]()
    var digests = List[String]()
    sizes.append(0)
    digests.append(sha256_hex(bytes_of(ARCHIVE)))
    sizes.append(over)
    digests.append(sha256_hex(bytes_of(ARCHIVE)))
    sizes.append(UInt64(String(ARCHIVE).byte_length()))
    digests.append("not a digest")
    for i in range(len(sizes)):
        var target = _entry()
        target.bytes = sizes[i]
        target.digest = digests[i].copy()
        var fetcher = _network(FakeClock())
        assert_true(_refusal(root, fetcher, target) == PackageFailure.release(PACKAGE_DIGEST_MISMATCH), String(i))
        assert_equal(len(fetcher.calls()), 0)
        assert_false(_exists(join(root, "svc")))


# Proves a service path that is not a directory is `fetch_failed` before any request. Catches a pinned fetch that stages its
# file through a path that is not the service's directory.
def test_a_pinned_fetch_with_a_service_path_that_is_not_a_directory_defers() raises:
    var root = scratch(test_tmpdir(), "pinned_not_dir")
    var file = bytes_of("a file")
    write_atomic(root, "svc", Span(file))
    var fetcher = _network(FakeClock())
    assert_true(_refusal(root, fetcher, _entry()) == PackageFailure.deferred(FETCH_FAILED))
    assert_equal(len(fetcher.calls()), 0)


def _in_coordinator() -> Target:
    """A `macos-pkg` entry whose only location is `PKG_PATH` in the `coordinator` store."""
    var target = _entry()
    var locations = List[Location]()
    locations.append(_location("coordinator", String(String(PKG_PATH)[byte=1:])))
    target.locations = locations^
    return target^


def _pin_via(
    root: String, fetcher: FakeFetcher, coordinator: Optional[FakeFetcher], target: Target
) raises -> Pinned:
    """`fetch_pinned` for `target` with `coordinator` as the fetcher of the coordinator store."""
    var env = PinnedEnv(fetcher.copy(), coordinator.copy(), FakeClock(), Bounds(), _channel_only(), root)
    return fetch_pinned(env, _service(), target)


def _via_refusal(
    root: String, fetcher: FakeFetcher, coordinator: Optional[FakeFetcher], target: Target
) raises -> PackageFailure:
    var env = PinnedEnv(fetcher.copy(), coordinator.copy(), FakeClock(), Bounds(), _channel_only(), root)
    var name = _service()
    try:
        _ = fetch_pinned(env, name, target)
    except e:
        return e.copy()
    raise Error("taken: the entry was pinned")


# Proves a location in the `coordinator` store is asked of the coordinator fetcher alone, at `/` and its locator, and the
# bytes it gives are accepted by the entry's size and SHA-256. Catches a coordinator location asked of the web fetcher, a
# path other than `/` and the locator, and bytes taken without the digest check.
def test_a_coordinator_location_is_fetched_through_the_coordinator_fetcher_by_its_path() raises:
    var root = scratch(test_tmpdir(), "pinned_coordinator")
    var web = FakeFetcher(FakeClock())
    var coordinator = FakeFetcher(FakeClock())
    coordinator.route(PKG_PATH, Serve.bytes(bytes_of(ARCHIVE), True, 4))
    var pinned = _pin_via(root, web, Optional[FakeFetcher](coordinator.copy()), _in_coordinator())
    assert_equal(read_text(pinned.path()), ARCHIVE)
    assert_equal(pinned.sha256().as_str(), sha256_hex(bytes_of(ARCHIVE)))
    assert_equal(pinned.size(), UInt64(String(ARCHIVE).byte_length()))
    assert_equal(len(web.calls()), 0)
    var calls = coordinator.calls()
    assert_equal(len(calls), 1)
    assert_equal(calls[0].url, PKG_PATH)


# Proves other bytes from the coordinator are `package_digest_mismatch` (the location is named by the entry), and a 404 and a
# refused connection defer `fetch_failed`. Catches coordinator bytes taken without the digest, and a coordinator failure
# that is not a deferral.
def test_the_coordinators_wrong_bytes_are_refused_and_its_failures_defer() raises:
    var root = scratch(test_tmpdir(), "pinned_coordinator_bad")
    var web = FakeFetcher(FakeClock())
    var wrong = FakeFetcher(FakeClock())
    wrong.route(PKG_PATH, Serve.bytes(bytes_of("other bytes"), True, 4))
    var refusal = _via_refusal(root, web, Optional[FakeFetcher](wrong.copy()), _in_coordinator())
    assert_true(refusal == PackageFailure.release(PACKAGE_DIGEST_MISMATCH))

    var missing = FakeFetcher(FakeClock())
    var absent = _via_refusal(root, web, Optional[FakeFetcher](missing.copy()), _in_coordinator())
    assert_true(absent == PackageFailure.deferred(FETCH_FAILED))

    var refused = FakeFetcher(FakeClock())
    refused.route(PKG_PATH, Serve.net(NetError.connect()))
    var down = _via_refusal(root, web, Optional[FakeFetcher](refused.copy()), _in_coordinator())
    assert_true(down == PackageFailure.deferred(FETCH_FAILED))
    assert_equal(len(web.calls()), 0)


# Proves without a coordinator fetcher a coordinator location is no source (`no_store`), nothing is asked, and a channel
# location of the same entry is still used. Catches a coordinator location sent to the web fetcher, and one that hides the
# entry's other locations.
def test_without_a_coordinator_fetcher_a_coordinator_location_is_no_store() raises:
    var root = scratch(test_tmpdir(), "pinned_no_coordinator")
    var web = _network(FakeClock())
    var none = _via_refusal(root, web, Optional[FakeFetcher](), _in_coordinator())
    assert_true(none == PackageFailure.environment(NO_STORE))
    assert_equal(len(web.calls()), 0)

    var both = _in_coordinator()
    for i in range(len(_entry().locations)):
        both.locations.append(_entry().locations[i].copy())
    var pinned = _pin_via(root, web, Optional[FakeFetcher](), both)
    assert_equal(pinned.sha256().as_str(), sha256_hex(bytes_of(ARCHIVE)))
    assert_equal(len(web.calls()), 1)


# Proves a location of a store the file itself names `coordinator` (kind https) is asked of the web fetcher even when a
# coordinator fetcher is given: only the implicit store is the coordinator's. Catches a store taken for the coordinator by
# its name.
def test_a_files_own_store_named_coordinator_is_fetched_through_the_web() raises:
    var root = scratch(test_tmpdir(), "pinned_named_coordinator")
    var text = '[[store]]\nname = "coordinator"\nkind = "https"\nbase = "' + CHANNEL + '/"\n'
    var stores = parse(bytes_of(text), 0)
    var target = _entry()
    var locations = List[Location]()
    locations.append(_location("coordinator", "one/svc.pkg"))
    target.locations = locations^
    var web = _network(FakeClock())
    var coordinator = FakeFetcher(FakeClock())
    var env = PinnedEnv(web.copy(), Optional[FakeFetcher](coordinator.copy()), FakeClock(), Bounds(), stores.copy(), root)
    var pinned = fetch_pinned(env, _service(), target)
    assert_equal(read_text(pinned.path()), ARCHIVE)
    _ = pinned^
    assert_equal(len(coordinator.calls()), 0)
    _same(_asked(web), _one(CHANNEL + "/one/svc.pkg"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
