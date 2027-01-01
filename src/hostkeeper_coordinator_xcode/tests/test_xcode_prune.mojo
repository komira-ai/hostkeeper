# =============================================================================
# test_xcode_prune.mojo -- the pruning of the Xcode store to what its groups keep, the lapse of the partial uploads, and the keeps
# =============================================================================
#
# Ports `prune_keeps_the_newest_releases_the_largest_group_keeps_and_audits_each_removal`,
# `prune_keeps_the_newest_release_when_no_group_keeps_xcode`, `prune_without_a_store_does_nothing`,
# `a_prune_that_cannot_audit_or_remove_leaves_the_archive_and_goes_on`, `prune_of_a_store_that_cannot_be_listed_does_nothing` and
# `the_keep_is_the_largest_of_the_groups_and_a_hosts_is_its_groups` of crates/hostkeeper-coordinator/src/xcode_service_tests.rs.
#
# Not ported here: `kept_holds_each_installed_release_and_at_least_the_newest` is in test_xcode_kept.mojo for `kept`, and its last line
# (a coordinator no host has reported to holds no installed release) is in the maintenance package's test_maintenance_xcode.mojo, whose
# `xcodes_installed` computes the installed Xcode ids from the reports it keeps and gives them to `prune_xcode_store` as a parameter.
#
# Differences from the Rust tests: `prune_xcode_store` takes the installed Xcode ids as a parameter and answers the SHA-256 of the
# archives it removed; `lapse_xcode_uploads` answers the names it removed; a host's group is read through the groups' `EnrolledHosts`.
#
# New: `prune_keeps_each_installed_release_beyond_what_the_groups_keep`, `lapse_removes_the_partial_uploads_not_written_for_a_day`,
# `lapse_without_a_store_or_over_a_store_that_cannot_be_listed_removes_nothing`, `a_group_name_that_is_no_group_keeps_nothing`, `a_host_whose_record_cannot_be_read_keeps_nothing`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_groups.seams import EnrolledError, EnrolledHost, EnrolledHosts, NoEnrollment
from hostkeeper_coordinator_store.fake import audit_failure
from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_coordinator_xcode.testing_service import Farm, FarmXcode, pruned_reason, removal, xcode_id
from hostkeeper_coordinator_xcode.testing_store import (
    exists,
    make_dir,
    remove_file,
    remove_tree,
    sha,
    written_ago,
)
from hostkeeper_coordinator_xcode.xcode_keep import (
    lapse_xcode_uploads,
    prune_xcode_store,
    xcode_keep_largest,
    xcode_keep_of,
)
from hostkeeper_coordinator_xcode.xcode_known import MemoryReleases, NoXcodeStore
from hostkeeper_coordinator_xcode.xcode_partial import UploadRecord, append_upload, begin_upload, upload_file_of, upload_path
from hostkeeper_coordinator_xcode.xcode_store import bytes_of
from hostkeeper_coordinator_xcode.xcode_version import XcodeId


def _none() -> List[XcodeId]:
    return List[XcodeId]()


# Proves: with groups that keep 2 and 1 Xcode releases and four archives, pruning keeps exactly the newest two, removes the other two
# (files and records), and appends one `xcode_remove` entry by `coordinator` for each, naming the release and archive and saying it was
# pruned; a second prune changes nothing and writes nothing.
# Catches: a prune that keeps the wrong releases (the oldest, or one per group), a removal with no audit line or one under an
# operator's name, or a prune that is not idempotent.
def test_prune_keeps_the_newest_releases_the_largest_group_keeps_and_audits_each_removal() raises:
    var farm = Farm()
    farm.group_keeping("alpha", 2)
    farm.group_keeping("beta", 1)
    var oldest = farm.add("27.1", "27A10")
    var second = farm.add("27.2", "27B20")
    var third = farm.add("27.3", "27C30")
    var newest = farm.add("27.4", "27D40")
    var gone = prune_xcode_store(farm.world.rig.c.core, farm.xcode, _none())
    var held = farm.held()
    assert_equal(len(held), 2)
    assert_true(held[0] == newest.sha256 and held[1] == third.sha256)
    assert_true(farm.files_gone(second) and farm.files_gone(oldest))
    assert_equal(len(gone), 2)
    assert_true(gone[0] == second.sha256 and gone[1] == oldest.sha256)
    var entries = farm.removals()
    assert_equal(len(entries), 2)
    assert_true(entries[0] == removal(entries[0].seq, "coordinator", second, pruned_reason(second)))
    assert_true(entries[1] == removal(entries[1].seq, "coordinator", oldest, pruned_reason(oldest)))
    var audited = len(farm.world.audit())
    assert_equal(len(prune_xcode_store(farm.world.rig.c.core, farm.xcode, _none())), 0)
    assert_equal(len(farm.world.audit()), audited)
    assert_equal(len(farm.held()), 2)


# Proves: when no group keeps Xcode, pruning still keeps the newest release (the one just pushed) and removes the others.
# Catches: a prune that empties the store when `xcode_keep` is 0 everywhere.
def test_prune_keeps_the_newest_release_when_no_group_keeps_xcode() raises:
    var farm = Farm()
    farm.group_keeping("alpha", 0)
    var older = farm.add("27.1", "27A10")
    var newest = farm.add("27.2", "27B20")
    assert_equal(xcode_keep_largest(farm.world.rig.c.core), 0)
    _ = prune_xcode_store(farm.world.rig.c.core, farm.xcode, _none())
    var held = farm.held()
    assert_equal(len(held), 1)
    assert_equal(held[0], newest.sha256)
    assert_true(farm.files_gone(older))
    assert_equal(len(farm.removals()), 1)


# Proves: a release a Mac reports installed stays however old: the prune of four archives that keep 1, given the oldest as installed,
# keeps the newest and the oldest.
# Catches: an installed Xcode pruned from under a Mac.
def test_prune_keeps_each_installed_release_beyond_what_the_groups_keep() raises:
    var farm = Farm()
    farm.group_keeping("alpha", 1)
    var oldest = farm.add("27.1", "27A10")
    var second = farm.add("27.2", "27B20")
    var newest = farm.add("27.4", "27D40")
    var installed = List[XcodeId]()
    installed.append(xcode_id("27.1", "27A10"))
    var gone = prune_xcode_store(farm.world.rig.c.core, farm.xcode, installed)
    var held = farm.held()
    assert_equal(len(held), 2)
    assert_true(held[0] == newest.sha256 and held[1] == oldest.sha256)
    assert_equal(len(gone), 1)
    assert_equal(gone[0], second.sha256)


# Proves: a coordinator with no store prunes nothing and writes no entry.
# Catches: a prune that fails or audits without a store.
def test_prune_without_a_store_does_nothing() raises:
    var farm = Farm()
    var xcode = FarmXcode(MemoryReleases(), NoXcodeStore())
    var audited = len(farm.world.audit())
    assert_equal(len(prune_xcode_store(farm.world.rig.c.core, xcode, _none())), 0)
    assert_equal(len(farm.world.audit()), audited)


# Proves: an archive whose removal cannot be audited stays, with no file removed and no entry written, and is pruned by the next run
# once the store takes commits; an archive whose file cannot be removed is a log line and the prune goes on to the archives after it.
# Catches: files removed before their audit line, a prune that stops at the first failure, or one that panics.
def test_a_prune_that_cannot_audit_or_remove_leaves_the_archive_and_goes_on() raises:
    var farm = Farm()
    var oldest = farm.add("27.1", "27A10")
    var stuck = farm.add("27.2", "27B20")
    var newest = farm.add("27.3", "27C30")
    farm.world.rig.fake.refuse(audit_failure())
    assert_equal(len(prune_xcode_store(farm.world.rig.c.core, farm.xcode, _none())), 0)
    assert_equal(len(farm.removals()), 0)
    assert_equal(len(farm.held()), 3)
    farm.world.rig.fake.heal()

    var file = farm.xcode.store.value().archive_path(stuck.sha256)
    remove_file(file)
    make_dir(file)
    var gone = prune_xcode_store(farm.world.rig.c.core, farm.xcode, _none())
    assert_equal(len(gone), 1)
    assert_equal(gone[0], oldest.sha256)
    assert_true(farm.files_gone(oldest))
    assert_true(exists(farm.xcode.store.value().record_path(stuck.sha256)))
    assert_equal(len(farm.removals()), 2)
    assert_true(exists(farm.xcode.store.value().archive_path(newest.sha256)))


# Proves: a store whose directory cannot be listed is pruned as nothing: no entry, no panic.
# Catches: a prune that treats an unreadable store as one with nothing to keep.
def test_prune_of_a_store_that_cannot_be_listed_does_nothing() raises:
    var farm = Farm()
    _ = farm.add("27.1", "27A10")
    remove_tree(farm.dir)
    assert_equal(len(prune_xcode_store(farm.world.rig.c.core, farm.xcode, _none())), 0)
    assert_equal(len(farm.removals()), 0)


# Proves: the partial uploads not written for a day are removed by the lapse, by the clock of the audit, and a newer one stays; no
# entry is written for it.
# Catches: a partial upload that is never removed, one removed before its day, and a removal written to the audit.
def test_lapse_removes_the_partial_uploads_not_written_for_a_day() raises:
    var farm = Farm()
    begin_upload(farm.xcode.store.value(), sha("a"), UploadRecord("27.5", "27E1", 100, "ci-ops"))
    begin_upload(farm.xcode.store.value(), sha("b"), UploadRecord("27.6", "27F1", 100, "ci-ops"))
    var stale = append_upload(farm.xcode.store.value(), sha("a"))
    stale.write_all(bytes_of("abc"))
    var fresh = append_upload(farm.xcode.store.value(), sha("b"))
    fresh.write_all(bytes_of("abc"))
    written_ago(upload_file_of(farm.xcode.store.value(), sha("a")), 85_500)
    written_ago(upload_file_of(farm.xcode.store.value(), sha("b")), 1_000)
    var audited = len(farm.world.audit())
    var removed = lapse_xcode_uploads(farm.world.rig.c.core, farm.xcode)
    assert_true(len(removed) > 0)
    assert_false(exists(upload_path(farm.xcode.store.value(), sha("a"))))
    assert_true(exists(upload_path(farm.xcode.store.value(), sha("b"))))
    assert_equal(len(farm.world.audit()), audited)
    assert_equal(len(lapse_xcode_uploads(farm.world.rig.c.core, farm.xcode)), 0)


# Proves: a lapse without a store, and over a store whose directory cannot be listed, removes nothing and fails nothing.
# Catches: a lapse that fails the job for a store that is gone.
def test_lapse_without_a_store_or_over_a_store_that_cannot_be_listed_removes_nothing() raises:
    var farm = Farm()
    var xcode = FarmXcode(MemoryReleases(), NoXcodeStore())
    assert_equal(len(lapse_xcode_uploads(farm.world.rig.c.core, xcode)), 0)
    remove_tree(farm.dir)
    assert_equal(len(lapse_xcode_uploads(farm.world.rig.c.core, farm.xcode)), 0)


# Proves: `xcode_keep_largest` is the largest `xcode_keep` of the groups (0 with none), and `xcode_keep_of` the `xcode_keep` of the
# host's own group: 0 for a host in a group that keeps none, for one in no group and for one that never enrolled, and for a
# coordinator with no enrollment.
# Catches: a Mac read the largest keep of another group, or a host in no group allowed to read the store.
def test_the_keep_is_the_largest_of_the_groups_and_a_hosts_is_its_groups() raises:
    var farm = Farm()
    assert_equal(xcode_keep_largest(farm.world.rig.c.core), 0)
    farm.group_keeping("alpha", 2)
    farm.group_keeping("beta", 1)
    farm.group_keeping("gamma", 0)
    var hosts = List[String]()
    var groups = List[String]()
    hosts.append("d1")
    groups.append("alpha")
    hosts.append("d2")
    groups.append("beta")
    hosts.append("d3")
    groups.append("gamma")
    hosts.append("d4")
    groups.append("")
    for i in range(len(hosts)):
        farm.world.enroll(hosts[i])
        if groups[i].byte_length() > 0:
            _ = farm.world.move_to(hosts[i], groups[i])
    assert_equal(xcode_keep_largest(farm.world.rig.c.core), 2)
    var keeps = List[UInt32]()
    keeps.append(2)
    keeps.append(1)
    keeps.append(0)
    keeps.append(0)
    for i in range(len(hosts)):
        assert_equal(xcode_keep_of(farm.world.rig.c.core, farm.world.enrolled, hosts[i]), keeps[i], hosts[i])
    assert_equal(xcode_keep_of(farm.world.rig.c.core, farm.world.enrolled, "never"), 0)
    assert_equal(xcode_keep_of(farm.world.rig.c.core, NoEnrollment(), "d1"), 0)


# Proves: a host whose record names a group the store holds no group of keeps nothing, and one whose group name is no group name too.
# Catches: a host of a group that was removed allowed to read the store.
def test_a_group_name_that_is_no_group_keeps_nothing() raises:
    var farm = Farm()
    farm.group_keeping("alpha", 3)
    farm.world.enrolled.enroll("d1", "storage", "gone")
    farm.world.enrolled.enroll("d2", "storage", "Not A Group")
    assert_equal(xcode_keep_of(farm.world.rig.c.core, farm.world.enrolled, "d1"), 0)
    assert_equal(xcode_keep_of(farm.world.rig.c.core, farm.world.enrolled, "d2"), 0)


struct UnreadableEnrolled(EnrolledHosts, Copyable, Movable):
    """An enrollment store whose records cannot be read."""

    def __init__(out self):
        pass

    def has_enrollment(self) -> Bool:
        return True

    def enrolled_hosts(self) raises EnrolledError -> List[EnrolledHost]:
        raise EnrolledError("unreadable")

    def enrolled_host(self, node_id: String) raises EnrolledError -> Optional[EnrolledHost]:
        raise EnrolledError("unreadable")

    def held(self, node_id: String) raises EnrolledError -> Int:
        raise EnrolledError("unreadable")

    def set_membership(
        mut self, node_id: String, group: String, var moving_from: Optional[String]
    ) raises EnrolledError -> EnrolledHost:
        raise EnrolledError("unreadable")

    def forget_updating(mut self, node_id: String, service: String):
        pass

    def deny_host(mut self, node_id: String) raises EnrolledError -> Bool:
        raise EnrolledError("unreadable")

    def retire(mut self, node_id: String):
        pass

    def approve_matching(mut self, host_id: String, records: List[InventoryRecord]):
        pass


# Proves: a host whose record cannot be read keeps nothing, and neither does a host on a coordinator with no enrollment.
# Catches: an unreadable enrollment store that lets the host read releases the group may not keep.
def test_a_host_whose_record_cannot_be_read_keeps_nothing() raises:
    var farm = Farm()
    farm.group_keeping("alpha", 3)
    assert_equal(xcode_keep_of(farm.world.rig.c.core, UnreadableEnrolled(), "d1"), 0)
    assert_equal(xcode_keep_of(farm.world.rig.c.core, NoEnrollment(), "d1"), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
