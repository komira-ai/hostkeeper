# =============================================================================
# test_xcode_put_range_remove.mojo -- what the coordinator does with a partial upload besides taking its parts: list it, remove it, lapse it
# =============================================================================
#
# Ports the nine tests of crates/hostkeeper-coordinator/src/xcode_put_range_remove_tests.rs: `remove_of_a_partial_upload_removes_it_and_audits_it`,
# `remove_of_a_sha_with_no_upload_is_unknown_and_touches_no_other_upload`, `remove_of_a_locked_partial_upload_is_refused_until_the_lock_is_stale`,
# `a_partial_removal_that_cannot_be_audited_removes_nothing`, `list_answers_the_partial_uploads_oldest_first`,
# `the_daily_job_removes_the_partial_uploads_a_day_old`, `a_lapse_removes_only_uploads`, `a_lapse_that_fails_is_logged` and
# `a_partial_removal_that_hits_a_disk_failure_is_store_failed` (`Xcode.List`, `Xcode.Remove` and the lapse are xcode_service.mojo's
# and xcode_keep.mojo's; the parts that make the uploads are xcode_put_range.mojo's).
#
# Differences from the Rust tests: the log lines (`a partial Xcode upload was removed`, `a lapsed file ... was removed`, the lapse
# that failed) are not read (the logger has no capture here): the answer of the removal, the names the lapse answers and the empty
# answer of a lapse that failed are asserted instead; the modification times are set to an absolute second.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from byte_buffer.file_identity import set_file_mtime_ns
from hostkeeper_proto.xcode import ListXcodeRequest, RemoveXcodeRequest, XcodeRefusal

from hostkeeper_coordinator_groups.testing import caller, entries
from hostkeeper_coordinator_groups.testing_repositories import FakeOrigin
from hostkeeper_coordinator_store.audit_actions import XCODE_PARTIAL_REMOVE, XCODE_REMOVE
from hostkeeper_coordinator_store.fake import audit_failure
from hostkeeper_coordinator_xcode.testing_put import (
    ARCHIVE,
    OTHER,
    ScriptedBody,
    SIZE,
    files_of,
    listing,
    lock_name,
    part_body,
    part_request,
    partial_names,
    put_farm,
    puts,
    query_of,
    ranged,
    refusal,
    send_as_operator,
    sha_of,
    uri_push,
    whole,
    good_push,
)
from hostkeeper_coordinator_xcode.testing_service import Farm, remove_of, remove_refusal
from hostkeeper_coordinator_xcode.testing_store import exists, joined, make_dir, read_text, remove_dir, remove_file, remove_tree, store_over, write_text
from hostkeeper_coordinator_xcode.xcode_fs import join
from hostkeeper_coordinator_xcode.xcode_keep import lapse_xcode_uploads
from hostkeeper_coordinator_xcode.xcode_partial import LOCK_STALE, lock_upload
from hostkeeper_coordinator_xcode.xcode_read import xcode_feed_job
from hostkeeper_coordinator_xcode.xcode_service import xcode_list, xcode_remove
from hostkeeper_coordinator_xcode.xcode_version import XcodeId

comptime _R = XcodeRefusal
comptime WHY = "the download was of the wrong file"
"""The operator's reason in the removals of these tests."""
comptime DAY: UInt64 = 24 * 60 * 60
"""A day, the time a partial upload may go without a write."""


def _first_part(mut farm: Farm) raises:
    var body = part_body(0, 10)
    assert_equal(send_as_operator(farm, part_request(0, 10), body).status, 202)


def _started(mut farm: Farm, bytes: String, version: String, build: String) raises:
    """A partial upload of the archive `bytes` as Xcode `version` of `build`, of which the first 10 bytes were sent."""
    var body = ScriptedBody().data(String(bytes[byte=:10]))
    var req = ranged(sha_of(bytes), version, build, 0, 10, bytes.byte_length())
    assert_equal(send_as_operator(farm, req, body).status, 202)


def _written_at(path: String, unix: UInt64) raises:
    """Sets the time of the last write of the file `path` to the unix second `unix`."""
    assert_true(set_file_mtime_ns(path, Int(unix) * 1_000_000_000))


def _removal(mut farm: Farm, sha256: String) -> Int:
    return remove_refusal(farm.world.rig.c.core, farm.xcode, caller(), sha256, String(WHY))


def _count(farm: Farm, action: String) raises -> Int:
    return len(entries(farm.world.rig, action))


# Proves: `Remove` of a SHA-256 the store holds only as a partial upload removes its file and its record, appends one
# `xcode_partial_remove` entry by the operator (the operator's reason, the release and the SHA-256 as the subject) and no `xcode_remove`,
# answers that entry; the query says `none` after it.
# Catches: a partial upload that only a lapse can remove (a wrong file that is resumed again and again), a removal audited as the
# removal of a stored archive, or one that is not audited.
def test_remove_of_a_partial_upload_removes_it_and_audits_it() raises:
    var farm = put_farm()
    _first_part(farm)
    var sha = sha_of(ARCHIVE)

    var answer = xcode_remove(farm.world.rig.c.core, farm.xcode, caller(), remove_of(sha, String(WHY)))

    assert_equal(joined(listing(farm)), "")
    var removals = entries(farm.world.rig, String(XCODE_PARTIAL_REMOVE))
    assert_equal(len(removals), 1)
    assert_equal(removals[0].by, "operator")
    assert_equal(removals[0].reason.value(), String(WHY))
    assert_equal(removals[0].subject.value(), "Xcode 27.2 (27B52) " + sha)
    assert_equal(_count(farm, String(XCODE_REMOVE)), 0)
    assert_equal(answer.entry.value().seq, removals[0].seq)
    assert_equal(answer.entry.value().action, String(XCODE_PARTIAL_REMOVE))
    assert_equal(answer.entry.value().reason.value(), String(WHY))
    var probe = ScriptedBody()
    assert_equal(send_as_operator(farm, query_of(sha), probe).body, '{"received":0,"size":0,"state":"none"}')


# Proves: `Remove` of a SHA-256 the store holds neither as an archive nor as a partial upload is still `unknown_archive`, with another
# partial upload left alone.
# Catches: a removal of a partial upload that answers success for any SHA-256, or that removes the one it was not asked for.
def test_remove_of_a_sha_with_no_upload_is_unknown_and_touches_no_other_upload() raises:
    var farm = put_farm()
    _first_part(farm)

    assert_equal(_removal(farm, sha_of(OTHER)), _R.XCODE_REFUSAL_UNKNOWN_ARCHIVE)

    assert_equal(joined(listing(farm)), joined(partial_names()))
    assert_equal(_count(farm, String(XCODE_PARTIAL_REMOVE)), 0)


# Proves: `Remove` of a partial upload whose lock another writer holds is `partial_locked` and removes nothing and audits nothing, up to
# the second before the lock is stale; at `LOCK_STALE` seconds without a refresh it is made.
# Catches: a removal under a request that is writing the file, and a lock that keeps an abandoned upload from ever being removed.
def test_remove_of_a_locked_partial_upload_is_refused_until_the_lock_is_stale() raises:
    var farm = put_farm()
    _first_part(farm)
    var clock = farm.xcode.store.value().clock.copy()
    var other = store_over(farm.dir, clock)
    var writer = lock_upload(other, sha_of(ARCHIVE))
    var made = clock.now()

    clock.set(made + LOCK_STALE - 1)
    assert_equal(_removal(farm, sha_of(ARCHIVE)), _R.XCODE_REFUSAL_PARTIAL_LOCKED)
    var held = partial_names()
    held.append(lock_name())
    assert_equal(joined(listing(farm)), joined(held))
    assert_equal(_count(farm, String(XCODE_PARTIAL_REMOVE)), 0)

    clock.set(made + LOCK_STALE)
    assert_equal(_removal(farm, sha_of(ARCHIVE)), 0)
    assert_equal(joined(listing(farm)), "")
    assert_equal(_count(farm, String(XCODE_PARTIAL_REMOVE)), 1)
    writer^.release(other)


# Proves: a removal of a partial upload whose audit line cannot be appended is `audit_unavailable` and removes nothing, and the lock it
# took is released.
# Catches: files removed that the audit does not say, and a lock left by a refused removal that blocks the next part.
def test_a_partial_removal_that_cannot_be_audited_removes_nothing() raises:
    var farm = put_farm()
    _first_part(farm)
    farm.world.rig.fake.refuse(audit_failure())

    assert_equal(_removal(farm, sha_of(ARCHIVE)), _R.XCODE_REFUSAL_AUDIT_UNAVAILABLE)

    assert_equal(joined(listing(farm)), joined(partial_names()))
    var body = part_body(10, 20)
    assert_equal(send_as_operator(farm, part_request(10, 20), body).status, 202)


# Proves: `Xcode.List` answers each partial upload, the one written longest ago first, with its SHA-256, version, build, the bytes held,
# the size, the operator who started it and the time of its last write; an archive stored is no upload; a coordinator without a store
# answers none.
# Catches: uploads in progress that the console and `hk xcode list` cannot show, an order that changes between calls, and a stored
# archive listed twice.
def test_list_answers_the_partial_uploads_oldest_first() raises:
    var farm = put_farm()
    var listed = xcode_list(farm.world.rig.c.core, farm.xcode, caller(), ListXcodeRequest())
    assert_equal(len(listed.uploads), 0)
    _started(farm, ARCHIVE, "27.2", "27B52")
    _started(farm, OTHER, "27.1", "27B40")
    _written_at(join(farm.dir, ".partial-" + sha_of(ARCHIVE)), 1_800_000_500)
    _written_at(join(farm.dir, ".partial-" + sha_of(OTHER)), 1_800_000_100)

    listed = xcode_list(farm.world.rig.c.core, farm.xcode, caller(), ListXcodeRequest())

    assert_equal(len(listed.uploads), 2)
    assert_equal(listed.uploads[0].sha256, sha_of(OTHER))
    assert_equal(listed.uploads[0].version, "27.1")
    assert_equal(listed.uploads[0].build, "27B40")
    assert_equal(listed.uploads[0].received_bytes, 10)
    assert_equal(listed.uploads[0].size_bytes, UInt64(OTHER.byte_length()))
    assert_equal(listed.uploads[0].started_by, "operator")
    assert_equal(listed.uploads[0].last_write_unix, 1_800_000_100)
    assert_equal(listed.uploads[1].sha256, sha_of(ARCHIVE))
    assert_equal(listed.uploads[1].version, "27.2")
    assert_equal(listed.uploads[1].build, "27B52")
    assert_equal(listed.uploads[1].received_bytes, 10)
    assert_equal(listed.uploads[1].size_bytes, UInt64(SIZE))
    assert_equal(listed.uploads[1].started_by, "operator")
    assert_equal(listed.uploads[1].last_write_unix, 1_800_000_500)
    assert_equal(len(listed.archives), 0)

    # The archive that is stored is no upload; the other upload stays.
    var last = part_body(10, SIZE)
    assert_equal(send_as_operator(farm, part_request(10, SIZE), last).status, 201)
    listed = xcode_list(farm.world.rig.c.core, farm.xcode, caller(), ListXcodeRequest())
    assert_equal(len(listed.archives), 1)
    assert_equal(len(listed.uploads), 1)
    assert_equal(listed.uploads[0].sha256, sha_of(OTHER))


# Proves: the daily job removes a partial upload not written for more than a day, with its record and its lock, and names each removal,
# and keeps one written within the day; no audit entry is written for a lapse.
# Catches: partial uploads that stay for ever on a store nobody restarts, a lapse of a partial upload that is still being written, a
# record or lock left behind, and an audit entry for bytes that were never stored.
def test_the_daily_job_removes_the_partial_uploads_a_day_old() raises:
    var farm = put_farm()
    _started(farm, ARCHIVE, "27.2", "27B52")
    _started(farm, OTHER, "27.1", "27B40")
    var now = farm.world.rig.c.core.ops.unix_now()
    var lapsing = partial_names()
    var kept = ".partial-" + sha_of(OTHER)
    # A stopped writer's lock, which the lapse removes with the upload it belongs to.
    var other = store_over(farm.dir, farm.xcode.store.value().clock)
    var dead = lock_upload(other, sha_of(ARCHIVE))
    _written_at(join(farm.dir, lapsing[0]), now - DAY - 1)
    _written_at(join(farm.dir, kept), now - DAY + 60)
    var origin = FakeOrigin()

    var ran = xcode_feed_job(farm.world.rig.c.core, farm.xcode, origin, List[XcodeId]())

    assert_equal(joined(listing(farm)), kept + "," + kept + ".json")
    assert_equal(joined(ran.lapsed), lapsing[0] + "," + lapsing[1] + "," + lock_name())
    assert_equal(_count(farm, String(XCODE_REMOVE)), 0)
    assert_equal(_count(farm, String(XCODE_PARTIAL_REMOVE)), 0)
    dead^.release(other)


# Proves: a file of the directory that is not a partial upload or an upload file is never removed by a lapse, whatever its age, and the
# lock of a partial upload with no file is removed by its own age.
# Catches: a sweep that removes an archive or its record because it is old.
def test_a_lapse_removes_only_uploads() raises:
    var farm = put_farm()
    var body = whole(ARCHIVE)
    assert_equal(send_as_operator(farm, good_push(ARCHIVE), body).status, 201)
    write_text(join(farm.dir, lock_name()), "someone 0\n")
    var now = farm.world.rig.c.core.ops.unix_now()
    var found = listing(farm)
    for i in range(len(found)):
        _written_at(join(farm.dir, found[i]), now - 10 * DAY)

    var lapsed = lapse_xcode_uploads(farm.world.rig.c.core, farm.xcode)

    assert_equal(joined(lapsed), lock_name())
    assert_equal(joined(listing(farm)), joined(files_of(sha_of(ARCHIVE))))


# Proves: a lapse that cannot be made (the directory is gone) removes nothing and answers none, so that the job goes on; the failure is
# a log line.
# Catches: a lapse that raises into the job, or one that fails silently with a name it did not remove.
def test_a_lapse_that_fails_is_logged() raises:
    var farm = put_farm()
    remove_tree(farm.dir)

    var lapsed = lapse_xcode_uploads(farm.world.rig.c.core, farm.xcode)

    assert_equal(len(lapsed), 0)


# Proves: a removal of a partial upload is `store_failed` when its record cannot be read, when its lock cannot be examined and when its
# file cannot be removed; the first two change nothing and write no entry, and the third has written its entry first (the audit comes
# before the files go) and released its lock.
# Catches: a failure of the disk answered as success or as `unknown_archive`, and a lock left by a failed removal that blocks the next
# part.
def test_a_partial_removal_that_hits_a_disk_failure_is_store_failed() raises:
    var farm = put_farm()
    _first_part(farm)
    var sha = sha_of(ARCHIVE)
    var record = join(farm.dir, partial_names()[1])
    var data = join(farm.dir, partial_names()[0])
    var lock = join(farm.dir, lock_name())
    var failed = _R.XCODE_REFUSAL_STORE_FAILED

    var text = read_text(record)
    remove_file(record)
    make_dir(record)
    assert_equal(_removal(farm, sha), failed)
    remove_dir(record)
    write_text(record, text)

    make_dir(lock)
    assert_equal(_removal(farm, sha), failed)
    remove_dir(lock)
    assert_equal(_count(farm, String(XCODE_PARTIAL_REMOVE)), 0)

    remove_file(data)
    make_dir(data)
    write_text(join(data, "inside"), "x")
    assert_equal(_removal(farm, sha), failed)
    assert_equal(_count(farm, String(XCODE_PARTIAL_REMOVE)), 1)
    assert_false(exists(lock), "the lock is released")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
