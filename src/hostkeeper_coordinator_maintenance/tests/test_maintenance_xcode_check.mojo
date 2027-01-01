# =============================================================================
# test_maintenance_xcode_check.mojo -- what the Xcode store holds, and the archive a run of `probe` names (maintenance_xcode.mojo).
# =============================================================================
#
# Ports the part of crates/hostkeeper-coordinator/src/maintenance_xcode_check_tests.rs that asks only what the store holds:
# an_archive_is_invalid_on_a_coordinator_without_an_xcode_store, an_archive_is_store_failed_while_the_store_cannot_be_read, and
# the held and not held halves of an_archive_that_is_not_a_held_sha256_of_a_run_of_probe_alone_is_invalid (at `require_archive`).
# The order of a probe turn is test_decide_maintenance_order.mojo's.
# Not ported here (they need `Maintenance.Schedule`, `Maintenance.Get` or `Maintenance.List`; test_maintenance_xcode_calls.mojo ports them):
# the rest of an_archive_that_is_not_a_held_sha256_of_a_run_of_probe_alone_is_invalid (the text of the digest and the kinds, each
# leaving the state and the audit as they were), a_run_with_an_archive_holds_only_hosts_of_groups_that_keep_xcode,
# the_run_shows_its_archive_in_every_answer.
# New: the_store_as_read_is_its_archives_nothing_without_a_store_and_none_when_it_cannot_be_read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator_maintenance import MaintenanceRefusal

from hostkeeper_coordinator_xcode.testing_service import Farm, FarmXcode
from hostkeeper_coordinator_xcode.xcode_fs import StoreFs
from hostkeeper_coordinator_xcode.testing_store import make_dir, remove_tree
from hostkeeper_coordinator_xcode.xcode_known import KnownReleases, MemoryReleases, NoXcodeStore, XcodeHeld
from hostkeeper_coordinator_xcode.xcode_state import Xcode

from hostkeeper_coordinator_maintenance.maintenance_xcode import ArchiveRefused, require_archive, xcode_archives


def _refusal[K: KnownReleases, H: XcodeHeld, F: StoreFs](mut xcode: Xcode[K, H, F], sha256: String) -> Int:
    """The number of the refusal `require_archive` makes for `sha256`; 0 when it holds."""
    try:
        require_archive(xcode, sha256)
    except refused:
        return refused.refusal
    return 0


# Proves: the store as the decision reads it is the archives it holds, in any order; nothing (an empty list, not none) for a
# coordinator without a store; none when its directory cannot be read. Catches: a coordinator without a store read as a store that
# cannot be read, which would hold every turn with `xcode` forever, or a lost store read as an empty one.
def test_the_store_as_read_is_its_archives_nothing_without_a_store_and_none_when_it_cannot_be_read() raises:
    var bare = FarmXcode(MemoryReleases(), NoXcodeStore())
    var none_held = xcode_archives(bare)
    assert_true(Bool(none_held))
    assert_equal(len(none_held.value()), 0)

    var farm = Farm()
    _ = farm.add("27.1", "27A10")
    _ = farm.add("27.2", "27B52")
    assert_equal(len(xcode_archives(farm.xcode).value()), 2)

    remove_tree(farm.dir)
    assert_false(Bool(xcode_archives(farm.xcode)))
    make_dir(farm.dir)
    assert_equal(len(xcode_archives(farm.xcode).value()), 0)


# Proves: the archive a run of `probe` names is held when the store holds an archive of that SHA-256, and is refused `invalid_request`
# when it holds none of it, and on a coordinator without a store; `store_failed` while the store cannot be read. Catches: a run that
# stores an archive name no daemon can fetch, or a lost store reported as an archive that is not there.
def test_an_archive_is_held_or_invalid_or_store_failed() raises:
    var farm = Farm()
    var held = farm.add("27.2", "27B52")
    assert_equal(_refusal(farm.xcode, held.sha256), 0)
    assert_equal(_refusal(farm.xcode, "0" * 64), MaintenanceRefusal.MAINTENANCE_REFUSAL_INVALID_REQUEST)

    var bare = FarmXcode(MemoryReleases(), NoXcodeStore())
    assert_equal(_refusal(bare, held.sha256), MaintenanceRefusal.MAINTENANCE_REFUSAL_INVALID_REQUEST)

    remove_tree(farm.dir)
    assert_equal(_refusal(farm.xcode, held.sha256), MaintenanceRefusal.MAINTENANCE_REFUSAL_STORE_FAILED)

    var refusal = ArchiveRefused(MaintenanceRefusal.MAINTENANCE_REFUSAL_INVALID_REQUEST)
    assert_true(refusal == ArchiveRefused(MaintenanceRefusal.MAINTENANCE_REFUSAL_INVALID_REQUEST))
    assert_true(refusal != ArchiveRefused(MaintenanceRefusal.MAINTENANCE_REFUSAL_STORE_FAILED))
    assert_equal(String(refusal), "ArchiveRefused(3)")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
