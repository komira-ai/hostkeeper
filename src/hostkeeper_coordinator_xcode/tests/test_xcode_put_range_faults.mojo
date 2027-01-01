# =============================================================================
# test_xcode_put_range_faults.mojo -- the upload that resumes when the store fails: what each failure answers and leaves on disk
# (xcode_put_range.mojo)
# =============================================================================
#
# All tests are new (the Rust tests reach the store's failures only through the one it makes of a lock that cannot be examined, which
# test_xcode_put_range.mojo holds). Each makes one call of the store fail, with a name the store needs made a directory or a link to
# itself, or with `FaultyFs` (`faulty_put_farm`), and holds the answer to exactly `500 store_failed` (or the archive stored, when
# only the cleanup failed), and the files the failure leaves, which are the bytes a later request resumes from.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.text_bytes import text_of
from hostkeeper_coordinator_xcode.testing_put import (
    ARCHIVE,
    Landing,
    ScriptedBody,
    SIZE,
    answer,
    answered,
    faulty_put_farm,
    files_of,
    lock_name,
    part_body,
    part_request,
    partial_names,
    put_farm,
    query_of,
    read_file,
    refusal,
    send_as_operator,
    send_faulty,
    sha_of,
)
from hostkeeper_coordinator_xcode.testing_store import Scratch, joined, link_to_itself, make_dir, names, remove_file
from hostkeeper_coordinator_xcode.xcode_fs import RealFs, join
from hostkeeper_coordinator_xcode.xcode_known import MemoryReleases, NoXcodeStore
from hostkeeper_coordinator_xcode.xcode_put_range import xcode_upload_query
from hostkeeper_coordinator_xcode.xcode_state import Xcode


def _held_bytes(dir: String) raises -> String:
    """The bytes the partial upload of `ARCHIVE` holds in the store's directory `dir`, as text."""
    return text_of(read_file(join(dir, partial_names()[0])))


# Proves: a part is 500 `store_failed` when the lock cannot be refreshed before the first block is written (the write over the lock is
# refused), the partial upload is left begun with no byte, and the lock is not left.
# Catches: a refresh that fails and lets the block be written under a lock that is no longer kept, or one answered as `partial_locked`.
def test_a_part_is_store_failed_when_the_lock_cannot_be_refreshed() raises:
    var farm = faulty_put_farm()
    farm.xcode.store.value().fs.refuse_write_at_start = True
    var body = part_body(0, 10)

    assert_equal(send_faulty(farm, part_request(0, 10), body), refusal(500, "store_failed"))

    assert_equal(joined(names(farm.dir)), joined(partial_names()))
    assert_equal(_held_bytes(farm.dir), "")


# Proves: a part whose block cannot be written (the file is not open for writing) is 500 `store_failed`, the failure of the write
# and not of the sync that follows it is answered, and the partial upload is left begun with no byte and no lock.
# Catches: a failed write that is stored as written, and a failed sync that hides the write's failure.
def test_a_part_is_store_failed_when_its_block_cannot_be_written() raises:
    var farm = faulty_put_farm()
    farm.xcode.store.value().fs.append_path_only = True
    var body = part_body(0, 10)

    assert_equal(send_faulty(farm, part_request(0, 10), body), refusal(500, "store_failed"))

    assert_equal(joined(names(farm.dir)), joined(partial_names()))
    assert_equal(_held_bytes(farm.dir), "")


# Proves: a last part whose file cannot be read back to be hashed is 500 `store_failed`, nothing is stored, and the partial upload keeps
# every byte that was sent, so that the next request hashes and commits them.
# Catches: a read failure taken for an empty file, which is refused as a digest mismatch and removes the bytes.
def test_a_part_is_store_failed_when_the_file_cannot_be_read_to_be_hashed() raises:
    var farm = faulty_put_farm()
    farm.xcode.store.value().fs.read_block_fails = True
    var body = part_body(0, SIZE)

    assert_equal(send_faulty(farm, part_request(0, SIZE), body), refusal(500, "store_failed"))

    assert_equal(joined(names(farm.dir)), joined(partial_names()))
    assert_equal(_held_bytes(farm.dir), String(ARCHIVE))
    assert_equal(len(farm.xcode.store.value().archives()), 0)


# Proves: a resumed part and the query are 500 `store_failed` when the partial upload's file cannot be examined (it is a link to
# itself), and the query of an archive whose record cannot be read (a directory is where it is) is the same; nothing is removed.
# Catches: an upload that cannot be examined answered as one that is not there, which is started again over the bytes it holds.
def test_a_partial_upload_that_cannot_be_examined_is_store_failed_for_a_part_and_a_query() raises:
    var farm = put_farm()
    var first = part_body(0, 10)
    assert_equal(send_as_operator(farm, part_request(0, 10), first).status, 202)
    var file = join(farm.dir, partial_names()[0])
    remove_file(file)
    link_to_itself(file)

    var second = part_body(10, SIZE)
    assert_equal(send_as_operator(farm, part_request(10, SIZE), second), refusal(500, "store_failed"))
    var query = ScriptedBody()
    assert_equal(send_as_operator(farm, query_of(sha_of(ARCHIVE)), query), refusal(500, "store_failed"))

    assert_equal(joined(names(farm.dir)), joined(partial_names()))


# Proves: the query of an archive whose record cannot be read (a directory is where the record is) is 500 `store_failed`, not `none`.
# Catches: a record that cannot be read answered as an archive the store lacks, which a client then sends whole again.
def test_a_query_is_store_failed_when_the_record_of_the_archive_cannot_be_read() raises:
    var farm = put_farm()
    var record = join(farm.dir, files_of(sha_of(ARCHIVE))[0])
    make_dir(record)
    var body = ScriptedBody()

    assert_equal(send_as_operator(farm, query_of(sha_of(ARCHIVE)), body), refusal(500, "store_failed"))

    assert_equal(joined(names(farm.dir)), files_of(sha_of(ARCHIVE))[0])


# Proves: a part is 500 `store_failed` when the partial upload's record cannot be written (its temporary name is taken by a directory),
# and the body is not written anywhere: the directory holds the directory alone, and no lock.
# Catches: an upload that goes on to write bytes it has no record of, which no later request can resume.
def test_a_part_is_store_failed_when_the_record_cannot_be_written() raises:
    var farm = put_farm()
    var taken = join(farm.dir, partial_names()[1] + ".new")
    make_dir(taken)
    var body = part_body(0, 10)

    assert_equal(send_as_operator(farm, part_request(0, 10), body), refusal(500, "store_failed"))

    assert_equal(joined(names(farm.dir)), partial_names()[1] + ".new")


# Proves: a part is 500 `store_failed` when the partial upload's file cannot be opened (a directory is where it is), after its record
# is written, and no lock is left.
# Catches: an open that fails and is answered as `bad_request`, which a client would not retry, or that leaves the lock held.
def test_a_part_is_store_failed_when_the_partial_file_cannot_be_opened() raises:
    var farm = put_farm()
    make_dir(join(farm.dir, partial_names()[0]))
    var body = part_body(0, 10)

    assert_equal(send_as_operator(farm, part_request(0, 10), body), refusal(500, "store_failed"))

    assert_equal(joined(names(farm.dir)), joined(partial_names()))
    assert_false(lock_name() in names(farm.dir))


# Proves: a last part that is stored is answered 201 with the archive even when the partial upload's record cannot be removed
# afterwards (that is only logged): the archive and its record are held, and the record of the partial upload stays.
# Catches: a cleanup that fails the request of an archive that is stored, which a client would send again and be refused as held.
def test_a_stored_archive_is_answered_when_its_partial_record_cannot_be_removed() raises:
    var farm = faulty_put_farm()
    var sha = sha_of(ARCHIVE)
    farm.xcode.store.value().fs.remove_fails_for = join(farm.dir, partial_names()[1])
    var body = part_body(0, SIZE)

    var got = send_faulty(farm, part_request(0, SIZE), body)

    assert_equal(got, answer(201, '{"build":"27B52","sha256":"' + sha + '","size":29,"version":"27.2"}'))
    var expected = List[String]()
    expected.append(partial_names()[1])
    expected.append(files_of(sha)[0])
    expected.append(files_of(sha)[1])
    assert_equal(joined(names(farm.dir)), joined(expected))
    assert_equal(text_of(read_file(farm.xcode.store.value().archive_path(sha))), String(ARCHIVE))


# Proves: the query of a coordinator with no store is 404 `not_found`, as the push is.
# Catches: a query answered with a state for a coordinator that keeps nothing.
def test_the_query_of_a_coordinator_without_a_store_is_not_found() raises:
    var bare = Xcode[MemoryReleases, NoXcodeStore, RealFs](MemoryReleases(), NoXcodeStore())

    var got = answered(xcode_upload_query(bare, caller(), False, query_of(sha_of(ARCHIVE))))

    assert_equal(got, refusal(404, "not_found"))


# Proves: a body that fails at its end, after the last byte, is 400 `bad_request`, and the bytes it gave stay in the partial upload.
# Catches: a body that fails at its end and discards what it gave, or one taken as a complete part.
def test_a_body_that_fails_after_its_last_byte_is_bad_request_and_keeps_its_bytes() raises:
    var farm = put_farm()
    var body = part_body(0, SIZE)
    body.landing = Optional[Landing](Landing(Scratch().at("missing"), ARCHIVE, "27.2", "27B52"))

    assert_equal(send_as_operator(farm, part_request(0, SIZE), body), refusal(400, "bad_request"))

    assert_equal(joined(names(farm.dir)), joined(partial_names()))
    assert_equal(_held_bytes(farm.dir), String(ARCHIVE))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
