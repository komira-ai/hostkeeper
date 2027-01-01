# =============================================================================
# test_xcode_remove.mojo -- `Xcode.Remove` over the coordinator: an archive, and a partial upload (xcode_service.mojo)
# =============================================================================
#
# Ports `remove_deletes_the_archive_and_audits_it_once_under_the_operator`, `remove_clears_the_refusal_of_a_second_build_of_that_version`,
# `remove_of_an_unknown_archive_is_refused_and_writes_no_entry`, `remove_with_a_bad_sha256_or_reason_is_invalid_and_changes_nothing`,
# `remove_without_a_store_is_no_store`, `a_removal_that_cannot_be_audited_removes_nothing` and
# `a_store_that_cannot_be_read_or_removed_from_is_store_failed` of crates/hostkeeper-coordinator/src/xcode_service_tests.rs.
#
# Differences from the Rust tests: the alerts `xcode_version_taken` that `version_taken` builds of the refusals that stand (the last three
# lines of `remove_clears_the_refusal_of_a_second_build_of_that_version`) are built by `version_taken`, which lives in the alerts package's
# xcode_alerts.mojo (test_alerts_xcode.mojo); what is asserted here is the refusals (`xcode_taken`) before and after the removal. The Rust
# tests of the removal of a partial upload are those of xcode_put_range_remove_tests.rs, which are ported in test_xcode_put_range_remove.mojo.
#
# New: `remove_of_a_partial_upload_audits_it_first_and_removes_its_files`, `a_partial_upload_another_writer_holds_is_partial_locked`,
# `a_partial_upload_that_cannot_be_read_locked_audited_or_removed_is_store_failed_or_unavailable`, `the_answer_of_a_removal_is_the_entry_it_wrote`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.entry import Actor
from hostkeeper_proto.xcode import XcodeRefusal

from hostkeeper_coordinator_store.fake import audit_failure, store_failure
from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_xcode.testing_service import (
    Farm,
    FarmXcode,
    WHY,
    remove_of,
    remove_refusal,
    removal,
    subject_text,
)
from hostkeeper_coordinator_xcode.testing_store import (
    exists,
    make_dir,
    remove_file,
    sha,
    write_text,
)
from hostkeeper_coordinator_xcode.xcode_known import MemoryReleases, NoXcodeStore
from hostkeeper_coordinator_xcode.xcode_partial import (
    UploadRecord,
    append_upload,
    begin_upload,
    lock_path,
    lock_upload,
    upload_file_of,
    upload_path,
    upload_record_path,
)
from hostkeeper_coordinator_xcode.xcode_service import xcode_remove, xcode_taken
from hostkeeper_coordinator_xcode.xcode_store import Taken, bytes_of

comptime _R = XcodeRefusal


# Proves: `Remove` deletes the archive's file and record, leaves the other archive alone, appends exactly one `xcode_remove` entry by the
# operator (the operator's reason, and the release and archive as its subject), and answers that entry.
# Catches: a removal that leaves the record, removes the wrong archive, audits twice or under another name, or answers an entry that is
# not the one written.
def test_remove_deletes_the_archive_and_audits_it_once_under_the_operator() raises:
    var farm = Farm()
    var doomed = farm.add("27.1", "27A10")
    var other = farm.add("27.2", "27B20")
    var answer = xcode_remove(farm.world.rig.c.core, farm.xcode, caller(), remove_of(doomed.sha256, String(WHY)))
    assert_true(farm.files_gone(doomed))
    var held = farm.held()
    assert_equal(len(held), 1)
    assert_equal(held[0], other.sha256)
    assert_true(not farm.files_gone(other))
    var entries = farm.removals()
    assert_equal(len(entries), 1)
    assert_true(entries[0] == removal(entries[0].seq, "operator", doomed, String(WHY)))
    var told = answer.entry.value().copy()
    assert_equal(told.seq, entries[0].seq)
    assert_equal(told.by.value, Actor.ACTOR_OPERATOR)
    assert_equal(told.action, "xcode_remove")
    assert_equal(told.reason.value(), String(WHY))
    assert_equal(told.by_name.value(), "operator")


# Proves: removing the archive of a version whose second build was refused clears the standing refusal: the refusal of that version
# stands until the removal and is gone after it, while the refusal of another version stands.
# Catches: a refusal that outlives the archive it names.
def test_remove_clears_the_refusal_of_a_second_build_of_that_version() raises:
    var farm = Farm()
    var held = farm.add("27.1", "27A10")
    _ = farm.add("27.2", "27B20")
    farm.xcode.store.value().note_taken("27.1", "27A10", "27A11")
    farm.xcode.store.value().note_taken("27.2", "27B20", "27B21")
    var before = xcode_taken(farm.xcode)
    assert_equal(len(before), 2)
    assert_true(before[0] == Taken("27.1", "27A10", "27A11"))
    assert_true(before[1] == Taken("27.2", "27B20", "27B21"))
    assert_equal(String(before[0]), "Taken(27.1 27A10 27A11)")
    _ = xcode_remove(farm.world.rig.c.core, farm.xcode, caller(), remove_of(held.sha256, String(WHY)))
    var after = xcode_taken(farm.xcode)
    assert_equal(len(after), 1)
    assert_true(after[0] == before[1])


# Proves: a sha256 the store does not hold is `unknown_archive`, and removes nothing and writes no entry.
# Catches: a removal of an unknown archive that is audited as made.
def test_remove_of_an_unknown_archive_is_refused_and_writes_no_entry() raises:
    var farm = Farm()
    var held = farm.add("27.1", "27A10")
    assert_equal(
        remove_refusal(farm.world.rig.c.core, farm.xcode, caller(), sha("a"), String(WHY)), _R.XCODE_REFUSAL_UNKNOWN_ARCHIVE
    )
    assert_equal(farm.held()[0], held.sha256)
    assert_equal(len(farm.removals()), 0)


# Proves: a sha256 that is not 64 lowercase hex characters (short, upper case, a path, empty), and a reason that is empty, blank, over
# 256 bytes or holds a control character, are `invalid_request`, and nothing is removed and no entry written.
# Catches: a name that reaches the store's paths unchecked (`../`), or a removal with no reason.
def test_remove_with_a_bad_sha256_or_reason_is_invalid_and_changes_nothing() raises:
    var farm = Farm()
    var held = farm.add("27.1", "27A10")
    var good = held.sha256.copy()
    var shas = List[String]()
    shas.append(String(good[byte=:63]))
    shas.append(good.upper())
    shas.append("../" + good)
    shas.append(String())
    shas.append(good.copy())
    shas.append(good.copy())
    shas.append(good.copy())
    shas.append(good.copy())
    var reasons = List[String]()
    for _ in range(4):
        reasons.append(String(WHY))
    reasons.append(String())
    reasons.append("   ")
    reasons.append(String("x") * 257)
    reasons.append("line\nbreak")
    for i in range(len(shas)):
        assert_equal(
            remove_refusal(farm.world.rig.c.core, farm.xcode, caller(), shas[i], reasons[i]),
            _R.XCODE_REFUSAL_INVALID_REQUEST,
            String(i),
        )
    assert_equal(farm.held()[0], good)
    assert_equal(len(farm.removals()), 0)


# Proves: without a store, `Remove` of a well-formed request is `no_store`.
# Catches: a removal that finds no archive and says `unknown_archive` for a coordinator that has no store at all.
def test_remove_without_a_store_is_no_store() raises:
    var farm = Farm()
    var xcode = FarmXcode(MemoryReleases(), NoXcodeStore())
    assert_equal(
        remove_refusal(farm.world.rig.c.core, xcode, caller(), sha("a"), String(WHY)), _R.XCODE_REFUSAL_NO_STORE
    )


# Proves: a removal whose audit line cannot be kept is `audit_unavailable`, and one whose commit fails `store_failed`, and either
# removes no file; once the store takes commits again the same removal is made.
# Catches: files removed before their audit line is written.
def test_a_removal_that_cannot_be_audited_removes_nothing() raises:
    var farm = Farm()
    var archive = farm.add("27.1", "27A10")
    for audit in range(2):
        if audit == 0:
            farm.world.rig.fake.refuse(audit_failure())
        else:
            farm.world.rig.fake.refuse(store_failure())
        assert_equal(
            remove_refusal(farm.world.rig.c.core, farm.xcode, caller(), archive.sha256, String(WHY)),
            _R.XCODE_REFUSAL_AUDIT_UNAVAILABLE if audit == 0 else _R.XCODE_REFUSAL_STORE_FAILED,
        )
        assert_equal(farm.held()[0], archive.sha256)
        assert_equal(len(farm.removals()), 0)
    farm.world.rig.fake.heal()
    _ = xcode_remove(farm.world.rig.c.core, farm.xcode, caller(), remove_of(archive.sha256, String(WHY)))
    assert_true(farm.files_gone(archive))


# Proves: a record the store cannot read is `store_failed` and writes no entry; a file that cannot be removed is `store_failed` after the
# entry was written (the audit comes first), and the record stays.
# Catches: an unreadable record told as an unknown archive, or a failed removal told as done.
def test_a_store_that_cannot_be_read_or_removed_from_is_store_failed() raises:
    var farm = Farm()
    var unreadable = farm.add("27.1", "27A10")
    var stuck = farm.add("27.2", "27B20")
    write_text(farm.xcode.store.value().record_path(unreadable.sha256), "not a record")
    assert_equal(
        remove_refusal(farm.world.rig.c.core, farm.xcode, caller(), unreadable.sha256, String(WHY)),
        _R.XCODE_REFUSAL_STORE_FAILED,
    )
    assert_equal(len(farm.removals()), 0)

    var file = farm.xcode.store.value().archive_path(stuck.sha256)
    remove_file(file)
    make_dir(file)
    assert_equal(
        remove_refusal(farm.world.rig.c.core, farm.xcode, caller(), stuck.sha256, String(WHY)),
        _R.XCODE_REFUSAL_STORE_FAILED,
    )
    assert_equal(len(farm.removals()), 1)
    assert_true(exists(farm.xcode.store.value().record_path(stuck.sha256)))


def _partial(mut farm: Farm, digit: String) raises -> String:
    """Starts a partial upload of Xcode 27.5 (27E1) named by `sha(digit)` with three bytes received: its SHA-256."""
    begin_upload(farm.xcode.store.value(), sha(digit), UploadRecord("27.5", "27E1", 100, "ci-ops"))
    var file = append_upload(farm.xcode.store.value(), sha(digit))
    file.write_all(bytes_of("abc"))
    return sha(digit)


# Proves: `Remove` of a SHA-256 the store holds only in part removes the partial upload (its file and its record) after the entry
# `xcode_partial_remove` is appended by the operator with the operator's reason and the release and SHA-256 as its subject.
# Catches: a partial upload removed with no audit line, audited under the archive's action, or left behind.
def test_remove_of_a_partial_upload_audits_it_first_and_removes_its_files() raises:
    var farm = Farm()
    var digest = _partial(farm, "a")
    var answer = xcode_remove(farm.world.rig.c.core, farm.xcode, caller(), remove_of(digest, String(WHY)))
    assert_false(exists(upload_path(farm.xcode.store.value(), digest)))
    assert_false(exists(upload_record_path(farm.xcode.store.value(), digest)))
    var all = farm.world.audit()
    var entry = all[len(all) - 1].copy()
    assert_equal(entry.action, "xcode_partial_remove")
    assert_equal(entry.by, "operator")
    assert_equal(entry.reason.value(), String(WHY))
    assert_equal(entry.subject.value(), "Xcode 27.5 (27E1) " + digest)
    assert_equal(answer.entry.value().seq, entry.seq)
    assert_equal(answer.entry.value().action, "xcode_partial_remove")
    assert_equal(len(farm.removals()), 0)


# Proves: a partial upload whose lock another writer holds is `partial_locked`: nothing is removed and no entry is written.
# Catches: a removal under the feet of a writer that is appending to the upload.
def test_a_partial_upload_another_writer_holds_is_partial_locked() raises:
    var farm = Farm()
    var digest = _partial(farm, "a")
    var audited = len(farm.world.audit())
    var writer = lock_upload(farm.xcode.store.value(), digest)
    assert_equal(
        remove_refusal(farm.world.rig.c.core, farm.xcode, caller(), digest, String(WHY)), _R.XCODE_REFUSAL_PARTIAL_LOCKED
    )
    writer^.release(farm.xcode.store.value())
    assert_true(exists(upload_path(farm.xcode.store.value(), digest)))
    assert_equal(len(farm.world.audit()), audited)
    assert_equal(remove_refusal(farm.world.rig.c.core, farm.xcode, caller(), digest, String(WHY)), 0)


# Proves: a partial upload whose record cannot be read, or whose lock cannot be examined, or whose files cannot be removed, is
# `store_failed`; one whose audit line cannot be kept is `audit_unavailable`, and removes nothing.
# Catches: a failure told as an unknown upload, or files removed before their audit line.
def test_a_partial_upload_that_cannot_be_read_locked_audited_or_removed_is_store_failed_or_unavailable() raises:
    var farm = Farm()
    var damaged = _partial(farm, "a")
    write_text(upload_record_path(farm.xcode.store.value(), damaged), "not a record")
    assert_equal(
        remove_refusal(farm.world.rig.c.core, farm.xcode, caller(), damaged, String(WHY)), _R.XCODE_REFUSAL_STORE_FAILED
    )

    var locked = _partial(farm, "b")
    make_dir(lock_path(farm.xcode.store.value(), locked))
    assert_equal(
        remove_refusal(farm.world.rig.c.core, farm.xcode, caller(), locked, String(WHY)), _R.XCODE_REFUSAL_STORE_FAILED
    )

    var audited = _partial(farm, "c")
    farm.world.rig.fake.refuse(audit_failure())
    assert_equal(
        remove_refusal(farm.world.rig.c.core, farm.xcode, caller(), audited, String(WHY)),
        _R.XCODE_REFUSAL_AUDIT_UNAVAILABLE,
    )
    farm.world.rig.fake.heal()
    assert_true(exists(upload_path(farm.xcode.store.value(), audited)))

    var stuck = _partial(farm, "d")
    var file = upload_path(farm.xcode.store.value(), stuck)
    remove_file(file)
    make_dir(file)
    var before = len(farm.world.audit())
    assert_equal(
        remove_refusal(farm.world.rig.c.core, farm.xcode, caller(), stuck, String(WHY)), _R.XCODE_REFUSAL_STORE_FAILED
    )
    assert_equal(len(farm.world.audit()), before + 1)
    assert_true(exists(upload_record_path(farm.xcode.store.value(), stuck)))


# Proves: the answer of a removal is the entry it wrote, as the call that made it says it: its number, its actor and its name.
# Catches: an answer that is another entry of the audit, or one that hides who removed.
def test_the_answer_of_a_removal_is_the_entry_it_wrote() raises:
    var farm = Farm()
    var archive = farm.add("27.1", "27A10")
    var answer = xcode_remove(farm.world.rig.c.core, farm.xcode, caller(), remove_of(archive.sha256, String(WHY)))
    var all = farm.world.audit()
    assert_equal(answer.entry.value().seq, all[len(all) - 1].seq)
    assert_equal(subject_text(archive), all[len(all) - 1].subject.value())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
