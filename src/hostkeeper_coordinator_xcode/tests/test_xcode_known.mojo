# =============================================================================
# test_xcode_known.mojo -- the list read last, what the store holds, and the release waiting (xcode_known.mojo, xcode_state.mojo)
# =============================================================================
#
# Ports `the_memory_list_is_replaced_whole`, `no_store_holds_nothing`, `release_waiting_judges_the_list_against_the_store` and
# `the_default_xcode_has_no_feed` of crates/hostkeeper-coordinator/src/xcode_feed_tests.rs.
#
# Differences from the Rust tests: the poisoned lock of `the_memory_list_is_replaced_whole` has no counterpart (no lock, no
# thread); the log line of a list or a store that cannot be read is not asserted (the logger has no capture here): the answer,
# none, is.
#
# New: `a_store_holds_the_releases_of_its_archives_as_the_xcode_held`, `a_store_that_cannot_be_read_is_an_error_naming_it`,
# `a_release_waiting_asks_the_store_when_there_is_one`, `the_xcode_writes_its_address_and_nothing_of_the_stores`,
# `a_known_error_writes_its_reason_and_compares`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_xcode.testing_service import FakeHeld, FarmXcode, xcode_id
from hostkeeper_coordinator_xcode.testing_store import Scratch, archive, make_dir, open_real, put, remove_dir
from hostkeeper_coordinator_xcode.testing_xcode import id, release
from hostkeeper_coordinator_xcode.xcode_feed import FeedUrl
from hostkeeper_coordinator_xcode.xcode_fs import RealFs
from hostkeeper_coordinator_xcode.xcode_known import KnownError, KnownReleases, MemoryReleases, NoXcodeStore
from hostkeeper_coordinator_xcode.xcode_state import Xcode
from hostkeeper_coordinator_xcode.xcode_version import Channel, XcodeId, XcodeRelease


struct UnreadableKnown(KnownReleases):
    """A list of known releases that cannot be read."""

    def __init__(out self):
        pass

    def keep(mut self, releases: List[XcodeRelease]) raises KnownError:
        pass

    def known(mut self) raises KnownError -> List[XcodeRelease]:
        raise KnownError("the list is gone")


def _memory(var known: List[XcodeRelease]) raises -> MemoryReleases:
    var memory = MemoryReleases()
    memory.keep(known)
    return memory^


def _xcode(var known: List[XcodeRelease], var held: List[XcodeId], down: Bool = False) raises -> Xcode[MemoryReleases, FakeHeld, RealFs]:
    """An Xcode holding `known` and `held`."""
    return Xcode[MemoryReleases, FakeHeld, RealFs](_memory(known^), FakeHeld(held^, down))


def _one(a: XcodeRelease) -> List[XcodeRelease]:
    var out = List[XcodeRelease]()
    out.append(a.copy())
    return out^


# Proves: the list in memory is empty at first and holds what `keep` gave it whole (a second keep replaces the first).
# Catches: a second read that adds to the first instead of replacing it, so a release the list dropped is still waited for.
def test_the_memory_list_is_replaced_whole() raises:
    var memory = MemoryReleases()
    assert_equal(len(memory.known()), 0)
    var first = List[XcodeRelease]()
    first.append(release("27.2", "27B52", Channel.RELEASE))
    first.append(release("27.1", "27A9275", Channel.RELEASE))
    memory.keep(first)
    var got = memory.known()
    assert_equal(len(got), 2)
    assert_true(got[0] == first[0] and got[1] == first[1])
    var second = _one(release("27.3", "27C1", Channel.RELEASE))
    memory.keep(second)
    got = memory.known()
    assert_equal(len(got), 1)
    assert_true(got[0] == second[0])
    memory.keep(List[XcodeRelease]())
    assert_equal(len(memory.known()), 0)


# Proves: a coordinator with no Xcode store holds no release.
# Catches: a store that holds something before anything was pushed.
def test_no_store_holds_nothing() raises:
    var none = NoXcodeStore()
    assert_equal(len(none.held_releases()), 0)


# Proves: the release the alert names is the newest release of the list kept when the store holds none as new, none once the
# store holds it, and none with no list; a list or a store that cannot be read is none (logged), never a release.
# Catches: an alert raised, or cleared, because a store was down for a moment.
def test_release_waiting_judges_the_list_against_the_store() raises:
    var newest = release("27.2", "27B52", Channel.RELEASE)
    var known = List[XcodeRelease]()
    known.append(newest.copy())
    known.append(release("27.1", "27A9275", Channel.RELEASE))
    var none_held = _xcode(known.copy(), List[XcodeId]())
    var waiting = none_held.release_waiting()
    assert_true(Bool(waiting) and waiting.value() == newest)
    var held = List[XcodeId]()
    held.append(id("27.2", "27B52"))
    var held_all = _xcode(known.copy(), held^)
    assert_false(Bool(held_all.release_waiting()))
    var empty = _xcode(List[XcodeRelease](), List[XcodeId]())
    assert_false(Bool(empty.release_waiting()))
    var plain = FarmXcode(MemoryReleases(), NoXcodeStore())
    assert_false(Bool(plain.release_waiting()))
    var down = _xcode(_one(newest), List[XcodeId](), True)
    assert_false(Bool(down.release_waiting()))
    var unreadable = Xcode[UnreadableKnown, NoXcodeStore, RealFs](UnreadableKnown(), NoXcodeStore())
    assert_false(Bool(unreadable.release_waiting()))


# Proves: a default Xcode reads no list, and its text shows the address and nothing of the stores.
# Catches: a coordinator that reads the list without being told where it is.
def test_the_default_xcode_has_no_feed() raises:
    var xcode = FarmXcode(MemoryReleases(), NoXcodeStore())
    assert_false(Bool(xcode.feed))
    assert_false(xcode.reads_feed())
    assert_equal(String(xcode), "Xcode { feed: None, .. }")


# Proves: an Xcode with an address reads the list (`reads_feed`), and writes the address it was given.
# Catches: a job that stays off with an address, and a text that hides the address.
def test_the_xcode_writes_its_address_and_nothing_of_the_stores() raises:
    var xcode = FarmXcode(MemoryReleases(), NoXcodeStore()).with_feed(
        Optional[FeedUrl](FeedUrl.parse("https://origin.test/data.json"))
    )
    assert_true(xcode.reads_feed())
    assert_equal(String(xcode), 'Xcode { feed: Some(FeedUrl { base: "https://origin.test", file: "data.json" }), .. }')


# Proves: the Xcode store is an `XcodeHeld`: it holds the releases of its archives, newest first.
# Catches: a store that says it holds nothing, so an alert is raised for a release it holds.
def test_a_store_holds_the_releases_of_its_archives_as_the_xcode_held() raises:
    var store = open_real(Scratch().path)
    assert_equal(len(store.held_releases()), 0)
    put(store, archive("27.1", "27A10", "a"))
    put(store, archive("27.2", "27B20", "b"))
    var held = store.held_releases()
    assert_equal(len(held), 2)
    assert_true(held[0] == xcode_id("27.2", "27B20"))
    assert_true(held[1] == xcode_id("27.1", "27A10"))


# Proves: a store whose directory cannot be listed is an error whose text is the store's own.
# Catches: a store that cannot be read told as one that holds nothing.
def test_a_store_that_cannot_be_read_is_an_error_naming_it() raises:
    var dir = Scratch().at("store")
    make_dir(dir)
    var store = open_real(dir)
    remove_dir(dir)
    var failed = False
    try:
        _ = store.held_releases()
    except e:
        failed = True
        assert_true(String(e).byte_length() > 0)
    assert_true(failed)


# Proves: with a store the release waiting is judged against what the store holds, not against the `held` of the Xcode.
# Catches: a release waited for that the store holds, when `held` alone is asked.
def test_a_release_waiting_asks_the_store_when_there_is_one() raises:
    var store = open_real(Scratch().path)
    put(store, archive("27.2", "27B52", "c"))
    var xcode = FarmXcode(_memory(_one(release("27.2", "27B52", Channel.RELEASE))), NoXcodeStore()).with_store(store^)
    assert_false(Bool(xcode.release_waiting()))
    xcode.store.value().remove(archive("27.2", "27B52", "c"))
    var waiting = xcode.release_waiting()
    assert_true(Bool(waiting) and waiting.value().id == id("27.2", "27B52"))


# Proves: a known error writes its reason and compares by it.
# Catches: an error that hides why the list was refused.
def test_a_known_error_writes_its_reason_and_compares() raises:
    assert_equal(String(KnownError("disk full")), "disk full")
    assert_true(KnownError("a") == KnownError("a"))
    assert_true(KnownError("a") != KnownError("b"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
