# =============================================================================
# test_prune_newest.mojo -- the versions a prune keeps besides `current`, `previous`
# and what the records use (design section 4.7 and Q14): the pinned version, whatever
# its age, and the newest `Protected.newest` other whole versions, newest by the time
# each was sealed, then by the greater name.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/prune_newest.rs. Every Rust test is ported.
# The time of a seal is `mtime_ns`, the nanoseconds since the epoch, where the Rust has a
# `SystemTime`; the sets are sorted lists (see the header of prune.mojo).
#
# No fixture file is read.
# =============================================================================

from byte_buffer.file_identity import set_file_mtime_ns
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import join, list_names, mkdir_p, symlink
from hostkeeper_steps.artifact import tree_digest
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.prune import PRUNE_PREFIX, Protected, PruneInputs, Sealed, prune, prune_plan
from hostkeeper_steps.seal import Seal

comptime PACKAGE = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


def _set(*items: String) -> List[String]:
    """The names, as a set: in the order given, which is byte order."""
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


def _joined(names: List[String]) -> String:
    """The names as one text."""
    var out = String()
    for i in range(len(names)):
        out += names[i] + "|"
    return out^


def _same(actual: List[String], expected: List[String], what: String) raises:
    """The two lists name the same, in the same order."""
    assert_equal(_joined(actual), _joined(expected), what)


def _at(secs: Int) -> Int:
    """The second `secs` after the epoch, in nanoseconds."""
    return secs * 1000000000


def _inputs(versions: List[String], seals: List[Sealed], var protected: Protected) -> PruneInputs:
    """The inputs of a directory whose `versions` have a directory, whose `seals` each have a seal written at its second,
    `current` C and `previous` B."""
    var inputs = PruneInputs()
    inputs.versions = versions.copy()
    inputs.seals = seals.copy()
    inputs.current = Optional[String]("C")
    inputs.previous = Optional[String]("B")
    inputs.protected = protected^
    return inputs^


def _newest(newest: Int) -> Protected:
    """Keeps the newest `newest`."""
    var protected = Protected()
    protected.newest = newest
    return protected^


def _whole() -> List[Sealed]:
    """Of A, D, E, F and G, whole and sealed at seconds 1, 4, 5, 6 and 7, besides `current` C and `previous` B (sealed at 3
    and 2)."""
    var out = List[Sealed]()
    out.append(Sealed("A", _at(1)))
    out.append(Sealed("B", _at(2)))
    out.append(Sealed("C", _at(3)))
    out.append(Sealed("D", _at(4)))
    out.append(Sealed("E", _at(5)))
    out.append(Sealed("F", _at(6)))
    out.append(Sealed("G", _at(7)))
    return out^


def _names_all() -> List[String]:
    return _set("A", "B", "C", "D", "E", "F", "G")


# Proves the rule keeps the right number of others, counts neither `current` nor `previous` among them, and keeps the newest
# rather than the oldest: with 2 to keep, F and G stay with B and C, and A, D and E go; with 0, only B and C stay; with more
# than there are, every version stays. Catches a rule that keeps the wrong number, or the oldest.
def test_the_rule_keeps_the_newest_others_and_deletes_the_older() raises:
    var two = prune_plan(_inputs(_names_all(), _whole(), _newest(2)))
    _same(two.keep, _set("B", "C", "F", "G"), "two keep")
    _same(two.delete, _set("A", "D", "E"), "two delete")
    assert_false(two.unresolved)

    var none = prune_plan(_inputs(_names_all(), _whole(), _newest(0)))
    _same(none.keep, _set("B", "C"), "none keep")
    _same(none.delete, _set("A", "D", "E", "F", "G"), "none delete")

    var all = prune_plan(_inputs(_names_all(), _whole(), _newest(32)))
    _same(all.keep, _names_all(), "all keep")
    assert_equal(len(all.delete), 0)


# Proves the newest are the last sealed whole versions, whatever their names, and that half a version is never new: G is the
# greatest name and sealed first, so with 2 to keep the two sealed last, E and A, stay; a seal with no directory (Y, the newest
# seal) and a directory with no seal (Z) go, and are not counted among the 2. Catches a rule that orders by name, or keeps
# either half of a version for being new.
def test_the_newest_are_the_last_sealed_whole_versions_whatever_their_names() raises:
    var seals = List[Sealed]()
    seals.append(Sealed("G", _at(1)))
    seals.append(Sealed("D", _at(2)))
    seals.append(Sealed("B", _at(3)))
    seals.append(Sealed("C", _at(4)))
    seals.append(Sealed("E", _at(5)))
    seals.append(Sealed("A", _at(6)))
    seals.append(Sealed("Y", _at(9)))
    var planned = prune_plan(_inputs(_set("A", "B", "C", "D", "E", "G", "Z"), seals, _newest(2)))
    _same(planned.keep, _set("A", "B", "C", "E"), "keep")
    _same(planned.delete, _set("D", "G", "Y", "Z"), "delete")


# Proves seals of the same time are ordered by the greater name: D, E and F sealed in the same second, with 2 to keep, keep
# the two greater names, E and F. Catches a tie broken by the order of the inputs, or not at all.
def test_seals_of_the_same_time_are_ordered_by_the_greater_name() raises:
    var seals = List[Sealed]()
    seals.append(Sealed("A", _at(1)))
    seals.append(Sealed("B", _at(2)))
    seals.append(Sealed("C", _at(3)))
    seals.append(Sealed("D", _at(5)))
    seals.append(Sealed("E", _at(5)))
    seals.append(Sealed("F", _at(5)))
    var planned = prune_plan(_inputs(_set("A", "B", "C", "D", "E", "F"), seals, _newest(2)))
    _same(planned.keep, _set("B", "C", "E", "F"), "keep")
    _same(planned.delete, _set("A", "D"), "delete")

    var reversed = List[Sealed]()
    for i in range(len(seals)):
        reversed.append(seals[len(seals) - 1 - i].copy())
    var again = prune_plan(_inputs(_set("A", "B", "C", "D", "E", "F"), reversed, _newest(2)))
    _same(again.keep, _set("B", "C", "E", "F"), "keep, seals in another order")


# Proves the pin is kept whatever its age and is not one of the newest: the pin names A, the oldest, and with 1 to keep A stays
# besides G, the newest; a pin of a version that is not there keeps nothing else; and a version a record protects is not counted
# among the newest either. Catches a pin counted among the newest, or kept only while it is new.
def test_the_pin_is_kept_whatever_its_age_and_is_not_one_of_the_newest() raises:
    var pinned = Protected()
    pinned.pinned = _set("A")
    pinned.newest = 1
    var planned = prune_plan(_inputs(_names_all(), _whole(), pinned^))
    _same(planned.keep, _set("A", "B", "C", "G"), "pinned keep")
    _same(planned.delete, _set("D", "E", "F"), "pinned delete")

    var elsewhere = Protected()
    elsewhere.pinned = _set("Q")
    elsewhere.newest = 1
    var other = prune_plan(_inputs(_names_all(), _whole(), elsewhere^))
    _same(other.keep, _set("B", "C", "G"), "elsewhere keep")

    var recorded = Protected()
    recorded.switch_targets = _set("G")
    recorded.newest = 1
    var third = prune_plan(_inputs(_names_all(), _whole(), recorded^))
    _same(third.keep, _set("B", "C", "F", "G"), "recorded keep")


# Proves the newest kept when the links do not resolve are not read as permission to delete the rest: `current` naming no
# directory keeps everything, whatever is to be kept. Catches a count that deletes while a link is unresolved.
def test_an_unresolved_link_keeps_everything_whatever_the_count() raises:
    var unresolved = _inputs(_names_all(), _whole(), _newest(1))
    unresolved.current = Optional[String]("Q")
    var planned = prune_plan(unresolved)
    assert_true(planned.unresolved)
    _same(planned.keep, _names_all(), "keep")
    assert_equal(len(planned.delete), 0)


def _sealed_version(layout: Layout, version: String, secs: Int) raises:
    """Version `version` of `layout`, a one-file tree, sealed, its seal last written at second `secs`."""
    var dir = layout.version_path(version)
    mkdir_p(dir)
    with open(join(dir, "x"), "w") as f:
        f.write(version)
    var seal = Seal.new(tree_digest(dir), String(PACKAGE))
    with open(layout.seal_path(version), "w") as f:
        f.write(seal.to_json())
    assert_true(set_file_mtime_ns(layout.seal_path(version), _at(secs)))


def _names(layout: Layout) raises -> List[String]:
    """The names in the package directory of `layout`, sorted, but for those a prune renames to."""
    var out = List[String]()
    var names = list_names(layout.dir())
    for i in range(len(names)):
        if not names[i].startswith(PRUNE_PREFIX):
            out.append(names[i].copy())
    return out^


# Proves a prune on disk reads the time from the seals and keeps by it: of 1.0.0 to 6.0.0 with `current` 6.0.0 and `previous`
# 5.0.0, where 1.0.0 was staged last (a rollback target fetched again) and 4.0.0 first, keeping 2 others leaves 1.0.0 and 3.0.0
# with their seals, and deletes 2.0.0 and 4.0.0 whole. Catches a prune that reads no time from the seals, or keeps by name.
def test_a_prune_keeps_the_versions_staged_last() raises:
    var layout = Layout.package(join(scratch(test_tmpdir(), "pn_newest"), "web"))
    mkdir_p(layout.dir())
    _sealed_version(layout, "4.0.0", 10)
    _sealed_version(layout, "2.0.0", 20)
    _sealed_version(layout, "3.0.0", 30)
    _sealed_version(layout, "5.0.0", 40)
    _sealed_version(layout, "6.0.0", 50)
    _sealed_version(layout, "1.0.0", 60)
    symlink("6.0.0", layout.current_path())
    symlink("5.0.0", layout.previous_path())

    var report = prune(layout, _newest(2))

    _same(report.deleted, _set("2.0.0", "4.0.0"), "deleted")
    _same(report.kept, _set("1.0.0", "3.0.0", "5.0.0", "6.0.0"), "kept")
    assert_equal(len(report.failed), 0)
    _same(
        _names(layout),
        _set(
            "1.0.0",
            "1.0.0.seal",
            "3.0.0",
            "3.0.0.seal",
            "5.0.0",
            "5.0.0.seal",
            "6.0.0",
            "6.0.0.seal",
            "current",
            "previous",
        ),
        "what is left",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
