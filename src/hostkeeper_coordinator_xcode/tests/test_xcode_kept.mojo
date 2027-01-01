# =============================================================================
# test_xcode_kept.mojo -- what the store keeps of its archives, and the digest of an upload (xcode_store.mojo)
# =============================================================================
#
# Ports `keeping_none_still_keeps_the_newest_release`, `keeping_as_many_as_there_are_or_more_keeps_all`,
# `an_installed_release_stays_beyond_the_newest`, `archives_of_one_release_are_ordered_by_digest` and
# `digesting_gives_the_sha256_of_what_was_fed_and_its_length` of crates/hostkeeper-coordinator/src/xcode_store_tests.rs.
#
# New: `archives_are_sorted_newest_first_by_release_then_by_digest`, `a_store_error_and_a_held_write_themselves`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_xcode.testing_store import archive, joined, sha
from hostkeeper_coordinator_xcode.testing_xcode import bytes_of, id
from hostkeeper_coordinator_xcode.xcode_fs import FsError
from hostkeeper_coordinator_xcode.xcode_store import (
    Archive,
    Digesting,
    Held,
    StoreError,
    hex,
    kept,
    sorted_archives,
)
from hostkeeper_coordinator_xcode.xcode_version import XcodeId


def _many(ids: List[Tuple[String, String]]) raises -> List[Archive]:
    """The archives of the ids `ids`, one digit each from `1`."""
    var out = List[Archive]()
    for i in range(len(ids)):
        out.append(archive(ids[i][0], ids[i][1], String(i + 1)))
    return out^


def _named(archives: List[Archive]) -> String:
    """The ids of `archives`, as `version/build` joined by `,`."""
    var out = List[String]()
    for i in range(len(archives)):
        out.append(archives[i].id.version.as_str() + "/" + archives[i].id.build)
    return joined(out)


def _three(a: String, ab: String, b: String, bb: String, c: String, cb: String) -> List[Tuple[String, String]]:
    var out = List[Tuple[String, String]]()
    out.append((a, ab))
    out.append((b, bb))
    out.append((c, cb))
    return out^


# Proves: with `keep` 0 the newest release stays and every other goes, and both lists are newest first whatever the order given.
# Catches: a policy that removes the release just pushed, and one that keeps nothing.
def test_keeping_none_still_keeps_the_newest_release() raises:
    var all = _many(_three("26.4", "26A1", "27.2", "27B52", "27.1", "27A9"))
    var decided = kept(all, 0, List[XcodeId]())
    assert_equal(_named(decided.stays), "27.2/27B52")
    assert_equal(_named(decided.goes), "27.1/27A9,26.4/26A1")


# Proves: `keep` newest stay, `keep` equal to the count and above it (up to `u32::MAX`) keep all, and an empty store keeps and
# removes nothing.
# Catches: an off-by-one at the boundary of the count, and an overflow on a large `keep`.
def test_keeping_as_many_as_there_are_or_more_keeps_all() raises:
    var all = _many(_three("27.1", "27A9", "27.2", "27B52", "26.4", "26A1"))
    var two = kept(all, 2, List[XcodeId]())
    assert_equal(_named(two.stays), "27.2/27B52,27.1/27A9")
    assert_equal(_named(two.goes), "26.4/26A1")
    var keeps = List[UInt32]()
    keeps.append(3)
    keeps.append(4)
    keeps.append(0xFFFFFFFF)
    for i in range(len(keeps)):
        var every = kept(all, keeps[i], List[XcodeId]())
        assert_equal(_named(every.stays), "27.2/27B52,27.1/27A9,26.4/26A1")
        assert_equal(len(every.goes), 0)
    var none = kept(List[Archive](), 5, List[XcodeId]())
    assert_equal(len(none.stays), 0)
    assert_equal(len(none.goes), 0)


# Proves: a release a Mac reports installed stays though it is older than the newest `keep`, in its place among the kept; an
# installed id that no archive has (another build of a held version) keeps nothing.
# Catches: a prune that removes the Xcode a Mac is running, and one that matches an installed release by its version alone.
def test_an_installed_release_stays_beyond_the_newest() raises:
    var all = _many(_three("27.2", "27B52", "27.1", "27A9", "26.4", "26A1"))
    var installed = List[XcodeId]()
    installed.append(id("26.4", "26A1"))
    installed.append(id("27.1", "27A0"))
    var decided = kept(all, 1, installed)
    assert_equal(_named(decided.stays), "27.2/27B52,26.4/26A1")
    assert_equal(_named(decided.goes), "27.1/27A9")


# Proves: two archives of one release (same version and build, two digests) are ordered by digest whatever the order given, so which
# of them the newest `keep` keeps does not depend on the order the directory listed them in.
# Catches: a prune whose result changes with the order of the directory.
def test_archives_of_one_release_are_ordered_by_digest() raises:
    var low = archive("27.2", "27B52", "1")
    var high = archive("27.2", "27B52", "2")
    for flip in range(2):
        var given = List[Archive]()
        if flip == 0:
            given.append(high.copy())
            given.append(low.copy())
        else:
            given.append(low.copy())
            given.append(high.copy())
        var decided = kept(given, 1, List[XcodeId]())
        assert_equal(len(decided.stays), 1)
        assert_equal(decided.stays[0].sha256, low.sha256)
        assert_equal(len(decided.goes), 1)
        assert_equal(decided.goes[0].sha256, high.sha256)


# Proves: the digest of `abc` fed in two chunks is the known SHA-256 of `abc` as lowercase hex, the count is the bytes fed, and
# nothing fed is the digest of the empty input with a count of 0.
# Catches: a digest that is not over every chunk, a count of chunks in place of bytes, and hex in capitals or with a digit lost.
def test_digesting_gives_the_sha256_of_what_was_fed_and_its_length() raises:
    var digesting = Digesting()
    digesting.feed(bytes_of("a"))
    digesting.feed(bytes_of("bc"))
    assert_equal(digesting.bytes(), 3)
    assert_equal(digesting^.finish(), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    var empty = Digesting()
    assert_equal(empty.bytes(), 0)
    assert_equal(empty^.finish(), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    var four = List[UInt8]()
    four.append(0x00)
    four.append(0xFF)
    four.append(0x0A)
    four.append(0xA0)
    assert_equal(hex(four), "00ff0aa0")


# Proves: a list of archives is sorted newest release first, two archives of one release by digest, whatever its order, and the
# sort keeps every archive.
# Catches: a listing that drops an archive or puts an older release first.
def test_archives_are_sorted_newest_first_by_release_then_by_digest() raises:
    var given = List[Archive]()
    given.append(archive("26.4", "26A1", "3"))
    given.append(archive("27.2", "27B52", "2"))
    given.append(archive("27.2", "27B52", "1"))
    given.append(archive("27.10", "27D1", "4"))
    var ordered = sorted_archives(given^)
    assert_equal(_named(ordered), "27.10/27D1,27.2/27B52,27.2/27B52,26.4/26A1")
    assert_equal(ordered[1].sha256, sha("1"))
    assert_equal(ordered[2].sha256, sha("2"))


# Proves: a store error writes as the Rust's text (the path first; for a directory that cannot be read, saying so) and a `Held`
# names what it is.
# Catches: an error whose text loses its path.
def test_a_store_error_and_a_held_write_themselves() raises:
    var source = FsError.os(2)
    assert_equal(String(source), "No such file or directory (os error 2)")
    assert_equal(String(StoreError.io("/x/a", source.copy())), "/x/a: No such file or directory (os error 2)")
    assert_equal(
        String(StoreError.not_a_directory("/x", source.copy())),
        "/x: not a directory the coordinator can read: No such file or directory (os error 2)",
    )
    assert_true(source.is_not_found())
    assert_false(FsError.other("x").is_not_found())
    assert_equal(String(Held(Held.VERSION_TAKEN, "27B52")), "Held(2 27B52)")
    assert_true(Held(Held.FREE, "") != Held(Held.ALREADY, ""))
    assert_true(StoreError.io("/a", source.copy()) != StoreError.io("/b", source.copy()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
