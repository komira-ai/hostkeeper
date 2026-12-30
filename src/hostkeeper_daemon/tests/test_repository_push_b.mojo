# =============================================================================
# test_repository_push_b.mojo -- the repository sets the coordinator pushes: what is refused (and the last good set kept), what
# is a failure of the filesystem, and the installer lock.
# =============================================================================
#
# The port of ten tests of crates/hostkeeper-daemon/src/repository_push_tests.rs:
# a_wrong_fingerprint_is_refused_and_the_last_good_set_kept, files_of_another_owner_are_refused_by_the_loader,
# a_set_that_fails_its_checks_is_refused_and_nothing_is_written,
# a_key_rotation_is_applied_and_clears_an_earlier_refusal, the_report_is_empty_before_the_first_set,
# a_failure_of_the_filesystem_is_not_recorded_as_a_refusal, a_swap_that_the_filesystem_refuses_is_a_failure,
# a_leftover_staging_directory_or_file_is_removed_first, a_held_installer_lock_defers_the_set_to_the_next_heartbeat and
# an_installer_lock_that_cannot_be_opened_is_a_failure.
# The others are test_repository_push_a.mojo, test_repository_push_c.mojo and test_repository_push_hook.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.release import Repository as RepositoryEntry
from hostkeeper_install.repository_lock import InstallerLock
from hostkeeper_release.registry_files import repositories_digest
from hostkeeper_steps._sys import join, mkdir_p, read_file

from hostkeeper_daemon.link_seam import RepositoriesReport, RepositoryRefusal
from hostkeeper_daemon.repository_shared import Applied, Managed
from hostkeeper_daemon.testing_assert import lines
from hostkeeper_daemon.testing_mirror_push import assert_strs, bytes_of, exists, put_file, repeat, strs, text_of
from hostkeeper_daemon.testing_mirror_push_rig import (
    Rig,
    SHAPE_ETC_FILE,
    entry,
    keyring,
    komira,
    komira_files,
    set_of,
)


def _no_refusal() -> Optional[RepositoryRefusal]:
    return Optional[RepositoryRefusal]()


# Proves a set whose entry lists a fingerprint the keyring lacks is refused, with the live directory and the entries in use as
# they were, and the report says so with the set's generation, digest and the reason.
# Catches a refused set that still replaces the good one, or a report that forgets which set is in force.
def test_a_wrong_fingerprint_is_refused_and_the_last_good_set_kept() raises:
    var rig = Rig.new("push_wrong_fingerprint")
    var good = komira(1, 1)
    rig.push.apply(good)
    var before = rig.names()
    var bad = komira(2, 2)
    var fingerprints = List[String]()
    fingerprints.append(keyring(9).fingerprint)
    bad.entries[0].fingerprints = fingerprints^
    bad.digest = repositories_digest(bad.entries)
    rig.push.apply(bad)
    var report = rig.push.report()
    assert_equal(report.generation, 1)
    assert_equal(report.digest, good.digest)
    assert_true(Bool(report.refused))
    var refused = report.refused.value().copy()
    assert_equal(refused.generation, 2)
    assert_equal(refused.digest, bad.digest)
    assert_true("komira" in refused.reason, refused.reason)
    assert_strs(rig.names(), before)
    assert_true(read_file(join(rig.live, "komira.gpg")) == good.entries[0].keyring)
    assert_strs(rig.in_use(), strs("komira-stable", "komira-testing"))


# Proves a daemon whose owner is not the files' owner refuses the set at the loader, whatever the rules say of it, and keeps
# what it has.
# Catches a daemon that takes files another account owns.
def test_files_of_another_owner_are_refused_by_the_loader() raises:
    var rig = Rig.new("push_owner")
    var ports = rig.ports.copy()
    var managed = ports.managed.value().copy()
    ports.managed = Optional[Managed](Managed(managed.dir, managed.owner_uid + 1, managed.native))
    var made = rig.push_over(ports)
    var push = made.take()
    var applied = push.apply_set(komira(1, 1))
    assert_equal(applied.kind, Applied.REFUSED, String(applied))
    assert_false(exists(rig.live))


# Proves a set whose digest is not the digest of its entries is refused before anything is written, and an empty set and one the
# rules refuse are too.
# Catches a set that is written although its digest, its content or its size breaks the coordinator's own rules.
def test_a_set_that_fails_its_checks_is_refused_and_nothing_is_written() raises:
    var rig = Rig.new("push_checks")
    var digest = komira(1, 1)
    digest.digest = repeat("0", 64)
    var first = rig.push.apply_set(digest)
    assert_equal(first.kind, Applied.REFUSED)
    assert_true(repositories_digest(digest.entries) in first.text, first.text)
    var empty = set_of(1, List[RepositoryEntry]())
    assert_equal(rig.push.apply_set(empty), Applied.refused("the set holds no repository"))
    var invalid = komira(1, 1)
    invalid.entries[0].kind = "rpm"
    invalid.digest = repositories_digest(invalid.entries)
    var second = rig.push.apply_set(invalid)
    assert_equal(second.kind, Applied.REFUSED)
    assert_true("komira" in second.text, second.text)
    var nine = List[RepositoryEntry]()
    for n in range(9):
        var suites = List[String]()
        suites.append("stable")
        nine.append(entry("repo" + String(n), suites, UInt8(n)))
    assert_equal(rig.push.apply_set(set_of(1, nine^)).kind, Applied.REFUSED)
    assert_false(exists(rig.live))
    assert_false(exists(rig.staging()))


# Proves a rotation of the keyring and its fingerprints under the same name is applied: the file holds the new keyring, the
# report shows the new generation and digest, and a refusal that came before is cleared.
# Catches a rotation that keeps the old keyring, or a report that goes on showing a refusal the next set cleared.
def test_a_key_rotation_is_applied_and_clears_an_earlier_refusal() raises:
    var rig = Rig.new("push_rotation")
    rig.push.apply(komira(1, 1))
    var refused = komira(2, 2)
    refused.digest = repeat("0", 64)
    rig.push.apply(refused)
    assert_true(Bool(rig.push.report().refused))
    var rotated = komira(3, 2)
    rig.push.apply(rotated)
    assert_true(rig.push.report() == RepositoriesReport(3, rotated.digest, _no_refusal()))
    assert_true(read_file(join(rig.live, "komira.gpg")) == keyring(2).bytes)
    _ = rig.scratch.path  # the scratch directory goes with its last use: keep it until here


# Proves the report is generation 0 and no digest, and no refusal, until a set is applied.
# Catches a report that claims a set before one is applied.
def test_the_report_is_empty_before_the_first_set() raises:
    var rig = Rig.new("push_start")
    assert_true(rig.push.report() == RepositoriesReport(0, String(), _no_refusal()))


# Proves a failure of the filesystem (the live directory's parent cannot be made: a file is in its way) is logged and not
# recorded as a refusal, and nothing is in force.
# Catches a failed write that is reported to the coordinator as a refused set, which it would then never send again.
def test_a_failure_of_the_filesystem_is_not_recorded_as_a_refusal() raises:
    var rig = Rig.shaped("push_io", SHAPE_ETC_FILE)
    var applied = rig.push.apply_set(komira(1, 1))
    assert_equal(applied.kind, Applied.FAILED, String(applied))
    rig.push.apply(komira(1, 1))
    assert_true(rig.push.report() == RepositoriesReport(0, String(), _no_refusal()))
    var seen = lines(rig.log)
    assert_equal(len(seen), 1)
    assert_true(seen[0].startswith("error: repositories generation 1 is not written: "), seen[0])


# Proves a live path the system cannot look at (a name too long) fails at the swap, after the set was staged and judged, as a
# failure of the filesystem: nothing is recorded, and what was staged is left for the next set to remove.
# Catches a swap error that is taken for a refusal, or one that puts half a set in use.
def test_a_swap_that_the_filesystem_refuses_is_a_failure() raises:
    var long = repeat("r", 300)
    var rig = Rig.new("push_swap_io")
    var ports = rig.ports.copy()
    var managed = ports.managed.value().copy()
    ports.managed = Optional[Managed](Managed(join(join(rig.base, "etc/hostkeeper"), long), managed.owner_uid, managed.native))
    var made = rig.push_over(ports)
    var push = made.take()
    var applied = push.apply_set(komira(1, 1))
    assert_equal(applied.kind, Applied.FAILED, String(applied))
    assert_true(exists(rig.staging()))
    assert_true(rig.ports.repositories.snapshot().is_empty())


# Proves a staging directory left by an earlier run, with a file in it, and one that is a plain file, are removed before the set
# is staged.
# Catches a first step that fails because an earlier run left its staging directory.
def test_a_leftover_staging_directory_or_file_is_removed_first() raises:
    var rig = Rig.new("push_leftover")
    mkdir_p(rig.staging())
    put_file(join(rig.staging(), "old.sources"), "x")
    assert_equal(rig.push.apply_set(komira(1, 1)), Applied.written())
    assert_false(exists(rig.staging()))
    put_file(rig.staging(), "x")
    assert_equal(rig.push.apply_set(komira(2, 2)), Applied.written())
    assert_false(exists(rig.staging()))
    assert_strs(rig.names(), komira_files())


# Proves a set that finds the installer lock held does nothing and is not recorded, the line says so, and the same set is
# applied once the lock is let go.
# Catches a set that is written while a stage holds the installer lock, or one that is lost when it finds the lock held.
def test_a_held_installer_lock_defers_the_set_to_the_next_heartbeat() raises:
    var rig = Rig.new("push_busy")
    var set = komira(1, 1)
    var held = rig.ports.lock.hold()
    rig.push.apply(set)
    assert_false(exists(rig.live))
    assert_true(rig.push.report() == RepositoriesReport(0, String(), _no_refusal()))
    assert_strs(
        lines(rig.log),
        strs("repositories generation 1: the installer lock is held; it is tried again at the next heartbeat"),
    )
    _ = held^
    rig.push.apply(set)
    assert_strs(rig.names(), komira_files())
    assert_equal(rig.push.report().generation, 1)


# Proves a lock file that cannot be opened is a failure of the filesystem, and applies nothing.
# Catches a set that is written, or refused, when the lock cannot be taken at all.
def test_an_installer_lock_that_cannot_be_opened_is_a_failure() raises:
    var rig = Rig.new("push_lock_io")
    var ports = rig.ports.copy()
    ports.lock = InstallerLock(join(rig.base, "missing/installer.lock"))
    var made = rig.push_over(ports)
    var push = made.take()
    var applied = push.apply_set(komira(1, 1))
    assert_equal(applied.kind, Applied.FAILED, String(applied))
    assert_true(applied.text.startswith("the installer lock: "), applied.text)
    assert_false(exists(rig.live))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
