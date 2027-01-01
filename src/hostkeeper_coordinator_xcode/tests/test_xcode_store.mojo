# =============================================================================
# test_xcode_store.mojo -- the Xcode store over a scratch directory (xcode_store.mojo)
# =============================================================================
#
# Ports `open_refuses_a_missing_directory_and_a_file`, `open_removes_a_stale_upload_and_nothing_else`,
# `stores_of_one_directory_name_their_uploads_apart`, `an_upload_file_is_private_and_each_one_is_its_own`,
# `a_committed_archive_is_held_and_read_back_with_private_files`, `archives_are_listed_newest_release_first`,
# `an_archive_whose_file_is_missing_is_not_held`, `a_damaged_record_is_left_out_of_the_listing_and_is_an_error_by_digest`,
# `a_directory_that_cannot_be_read_is_an_error_not_an_empty_store`, `holds_tells_free_already_and_a_version_taken`,
# `a_taken_version_stands_until_its_archive_is_removed`, `removing_an_archive_deletes_both_files_and_can_be_repeated`,
# `a_commit_that_fails_keeps_nothing`, `a_version_is_reserved_by_one_upload_at_a_time`,
# `an_upload_that_cannot_be_cleared_or_made_is_an_error`, `a_record_or_file_that_cannot_be_read_or_removed_is_an_error` and
# `removing_quietly_never_fails_the_caller` of crates/hostkeeper-coordinator/src/xcode_store_tests.rs. The pruning and the digest
# (`kept`, `Digesting`, `hex`) are test_xcode_kept.mojo's.
#
# Differences: a test keeps the scratch directory it made (the farm's sandbox removes it); the change lock is a flag (`changing`
# answers False where the Rust would wait).
#
# New: `the_change_lock_is_taken_by_one_change_at_a_time`, `a_record_reads_and_writes_as_serde_does`,
# `a_store_does_not_open_without_random_bytes_for_its_token`, `a_record_that_is_no_text_is_an_error_by_digest`,
# `a_commit_whose_record_cannot_be_written_keeps_nothing`,
# `a_directory_that_cannot_be_synced_fails_a_commit_and_a_removal`, `an_archive_that_cannot_be_checked_is_an_error`.
#
# Not ported: the reads of the `tracing` lines (the logger has no capture here).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.unix_clock import UnixClock
from hostkeeper_coordinator_xcode.testing_store import (
    FaultyFs,
    START,
    Scratch,
    archive,
    exists,
    make_dir,
    mode_of,
    names,
    open_real,
    put,
    read_text,
    remove_dir,
    remove_file,
    remove_tree,
    sha,
    show,
    write_text,
    written_ago,
)
from hostkeeper_coordinator_xcode.xcode_fs import FsEntry, FsError, RealFs
from hostkeeper_coordinator_xcode.xcode_store import (
    Archive,
    Held,
    Record,
    STALE_UPLOAD,
    StoreError,
    Taken,
    XcodeStore,
    bytes_of,
    remove_quietly,
    sweep,
)
from hostkeeper_coordinator_xcode.testing_xcode import id


def _open_error(dir: String) -> Optional[StoreError]:
    try:
        _ = XcodeStore[RealFs].open(RealFs(), dir, 1024, START)
    except e:
        return Optional[StoreError](e^)
    return Optional[StoreError]()


def _archives_error(mut store: XcodeStore[RealFs]) -> Optional[StoreError]:
    try:
        _ = store.archives()
    except e:
        return Optional[StoreError](e^)
    return Optional[StoreError]()


def _archive_error(mut store: XcodeStore[RealFs], digest: String) -> Optional[StoreError]:
    try:
        _ = store.archive(digest)
    except e:
        return Optional[StoreError](e^)
    return Optional[StoreError]()


def _held_error(mut store: XcodeStore[RealFs]) -> Optional[StoreError]:
    try:
        _ = store.held()
    except e:
        return Optional[StoreError](e^)
    return Optional[StoreError]()


def _holds_error(mut store: XcodeStore[RealFs]) raises -> Optional[StoreError]:
    var wanted = id("27.2", "27B52")
    try:
        _ = store.holds(wanted, sha("a"))
    except e:
        return Optional[StoreError](e^)
    return Optional[StoreError]()


def _remove_error(mut store: XcodeStore[RealFs], held: Archive) -> Optional[StoreError]:
    try:
        store.remove(held)
    except e:
        return Optional[StoreError](e^)
    return Optional[StoreError]()


def _upload_file_error(mut store: XcodeStore[RealFs], digest: String) -> Optional[StoreError]:
    try:
        _ = store.upload_file(digest)
    except e:
        return Optional[StoreError](e^)
    return Optional[StoreError]()


def _listed(mut store: XcodeStore[RealFs]) raises -> String:
    return show(store.archives())


def _holds(mut store: XcodeStore[RealFs], version: String, build: String, digit: String) raises -> Held:
    return store.holds(id(version, build), sha(digit))


# Proves: a directory that does not exist, and a file in place of one, are each refused with the path first in the text.
# Catches: a store that creates the directory it was given, or starts on a file.
def test_open_refuses_a_missing_directory_and_a_file() raises:
    var dir = Scratch()
    var missing = dir.at("missing")
    var why = _open_error(missing)
    assert_true(Bool(why))
    assert_equal(why.value().kind, StoreError.NOT_A_DIRECTORY)
    assert_equal(why.value().path, missing)
    assert_true(String(why.value()).startswith(missing + ": not a directory"))
    assert_false(exists(missing))
    var file = dir.at("file")
    write_text(file, "x")
    var again = _open_error(file)
    assert_true(Bool(again))
    assert_equal(again.value().kind, StoreError.NOT_A_DIRECTORY)
    assert_equal(again.value().path, file)


# Proves: opening removes the upload files whose last write is older than the store's bound (a name starting `.upload-`) and
# nothing else, a fresh one (another coordinator's upload in progress) and a file that is not an upload stay, and the store reports
# the limit it was given.
# Catches: a half-written upload that stays on the disk for good, a start that removes an upload another coordinator of the
# directory is writing, and a start that removes an archive.
def test_open_removes_a_stale_upload_and_nothing_else() raises:
    var dir = Scratch()
    var left = dir.at(".upload-" + sha("a") + "-aa-0")
    write_text(left, "half")
    written_ago(left, STALE_UPLOAD + 60)
    var fresh = dir.at(".upload-" + sha("a") + "-bb-0")
    write_text(fresh, "going")
    written_ago(fresh, STALE_UPLOAD - 60)
    var other = dir.at("notes.txt")
    write_text(other, "keep")
    var store = XcodeStore[RealFs].open(RealFs(), dir.path, 4242, START)
    assert_false(exists(left))
    assert_true(exists(fresh))
    assert_true(exists(other))
    assert_equal(store.max_bytes, 4242)
    assert_equal(len(store.archives()), 0)


# Proves: the upload files of two stores opened on one directory never share a name, even for one digest and one count, and a store
# that cannot draw random bytes does not open.
# Catches: two coordinators that mount one directory (each its own process, possibly both pid 1) writing one upload file.
def test_stores_of_one_directory_name_their_uploads_apart() raises:
    var dir = Scratch()
    var one = open_real(dir.path)
    var two = open_real(dir.path)
    var first = one.upload_file(sha("b"))
    var second = two.upload_file(sha("b"))
    assert_true(first.path != second.path)
    var broken = Optional[StoreError]()
    try:
        _ = XcodeStore[RealFs].open_with(
            RealFs(), dir.path, 1024, START, UnixClock.fixed(START), Optional[List[UInt8]]()
        )
    except e:
        broken = Optional[StoreError](e^)
    assert_true(Bool(broken))
    assert_equal(broken.value().kind, StoreError.IO)
    assert_equal(broken.value().path, dir.path)
    assert_equal(
        String(broken.value()), dir.path + ": no random bytes for the names of uploads"
    )


# Proves: an upload file is made with mode 0600 in the store's directory under a name that starts `.upload-` and holds the digest,
# two uploads of one digest get two files, and neither is an archive.
# Catches: an archive's bytes readable by other users while they are written, and two uploads of one digest writing to one file.
def test_an_upload_file_is_private_and_each_one_is_its_own() raises:
    var dir = Scratch()
    var store = open_real(dir.path)
    var first = store.upload_file(sha("b"))
    var second = store.upload_file(sha("b"))
    assert_true(first.path != second.path)
    for path in [first.path.copy(), second.path.copy()]:
        assert_equal(mode_of(path), 0o600)
        assert_true(path.startswith(dir.path + "/.upload-" + sha("b") + "-"))
    assert_equal(len(store.archives()), 0)


# Proves: a commit whose record cannot be written (its path is a directory) is an error naming the file, and leaves no archive.
# Catches: a commit that renames the upload into place when its record was not written, which holds an archive nobody can list.
def test_a_commit_whose_record_cannot_be_written_keeps_nothing() raises:
    var dir = Scratch()
    var store = open_real(dir.path)
    var held = archive("27.2", "27B52", "a")
    make_dir(store.record_path(held.sha256))
    var made = store.upload_file(held.sha256)
    made.file.write_all(bytes_of("hello"))
    _ = store.changing()
    var why = String()
    try:
        store.commit(made.path, held)
    except e:
        why = String(e)
    store.done_changing()
    assert_true(why.byte_length() > 0)
    assert_false(exists(store.archive_path(held.sha256)))
    assert_equal(_listed(store), "")


# Proves: a directory that cannot be synced fails a commit, which keeps neither its archive nor its record, and fails a removal after
# both files are gone.
# Catches: a commit that reports success for an archive a crash could lose, and a removal that hides its failed sync.
def test_a_directory_that_cannot_be_synced_fails_a_commit_and_a_removal() raises:
    var dir = Scratch()
    var store = XcodeStore[FaultyFs].open(FaultyFs(), dir.path, 1024, START)
    var held = archive("27.2", "27B52", "a")
    store.fs.sync_dir_fails = True
    var made = store.upload_file(held.sha256)
    made.file.write_all(bytes_of("hello"))
    _ = store.changing()
    var commit_why = String()
    try:
        store.commit(made.path, held)
    except e:
        commit_why = String(e)
    assert_true(commit_why.byte_length() > 0)
    assert_false(exists(store.archive_path(held.sha256)))
    assert_false(exists(store.record_path(held.sha256)))
    store.fs.sync_dir_fails = False
    var stored = archive("27.3", "27C1", "b")
    var again = store.upload_file(stored.sha256)
    again.file.write_all(bytes_of("hello"))
    store.commit(again.path, stored)
    store.fs.sync_dir_fails = True
    var remove_why = String()
    try:
        store.remove(stored)
    except e:
        remove_why = String(e)
    store.done_changing()
    assert_true(remove_why.byte_length() > 0)
    assert_false(exists(store.archive_path(stored.sha256)))
    assert_false(exists(store.record_path(stored.sha256)))


# Proves: a commit whose record is written and synced but whose last directory sync fails fails as a whole: it names the failure, and
# neither the archive nor its record is left.
# Catches: a commit that reports success for an archive a crash could lose, or that leaves the renamed archive where a later upload
# of the same release finds it held.
def test_a_commit_whose_final_directory_sync_fails_leaves_nothing() raises:
    var dir = Scratch()
    var store = XcodeStore[FaultyFs].open(FaultyFs(), dir.path, 1024, START)
    var held = archive("27.2", "27B52", "a")
    store.fs.sync_dir_fails = True
    store.fs.sync_dir_ok_first = 1
    var made = store.upload_file(held.sha256)
    made.file.write_all(bytes_of("hello"))
    _ = store.changing()
    var why = String()
    try:
        store.commit(made.path, held)
    except e:
        why = String(e)
    store.done_changing()
    assert_equal(why, dir.path + ": Input/output error (os error 5)")
    assert_false(exists(store.archive_path(held.sha256)))
    assert_false(exists(store.record_path(held.sha256)))
    assert_equal(len(store.archives()), 0)


# Proves: the sweep takes the names in any order and answers those it removes in the order of their partial upload and then of their
# name, whatever the order it was given them in.
# Catches: a sweep whose answer follows the order of the listing, which a directory need not give in byte order.
def test_the_sweep_answers_in_name_order_whatever_order_it_is_given() raises:
    var dir = Scratch()
    var first = ".partial-" + sha("a")
    var second = ".partial-" + sha("b")
    write_text(dir.at(first), "x")
    write_text(dir.at(second), "y")
    var entries = List[FsEntry]()
    entries.append(FsEntry(second, 0))
    entries.append(FsEntry(first, 0))
    var fs = RealFs()

    var removed = sweep(fs, dir.path, entries, START)

    assert_equal(len(removed), 2)
    assert_equal(removed[0], first)
    assert_equal(removed[1], second)
    assert_equal(len(names(dir.path)), 0)


# Proves: an archive file that cannot be examined is an error naming it, not an archive the store lacks.
# Catches: a store that answers `none` for a file it could not look at, and lets the same release be uploaded again.
def test_an_archive_that_cannot_be_checked_is_an_error() raises:
    var dir = Scratch()
    var store = XcodeStore[FaultyFs].open(FaultyFs(), dir.path, 1024, START)
    var held = archive("27.2", "27B52", "a")
    put(store, held)
    store.fs.stat_fails_for = store.archive_path(held.sha256)
    var why = String()
    try:
        _ = store.archive(held.sha256)
    except e:
        why = String(e)
    assert_true(why.startswith(store.archive_path(held.sha256)))


# Proves: a committed upload is listed and read back as the archive that was committed, its file holds the uploaded bytes, its file
# and its record have mode 0600, and the upload's own file is gone.
# Catches: a record that loses a field, a committed archive that is not held, and an archive created readable by other users.
def test_a_committed_archive_is_held_and_read_back_with_private_files() raises:
    var dir = Scratch()
    var store = open_real(dir.path)
    var held = archive("27.2", "27B52", "a")
    put(store, held)
    assert_equal(_listed(store), show([held.copy()]))
    var read = store.archive(sha("a"))
    assert_true(Bool(read))
    assert_equal(String(read.value()), String(held))
    var file = store.archive_path(sha("a"))
    assert_equal(file, dir.at(sha("a") + ".xip"))
    assert_equal(read_text(file), "hello")
    assert_equal(mode_of(file), 0o600)
    assert_equal(mode_of(dir.at(sha("a") + ".json")), 0o600)
    for name in names(dir.path):
        assert_false(name.startswith(".upload-"))
    var ids = store.held()
    assert_equal(len(ids), 1)
    assert_true(ids[0] == id("27.2", "27B52"))


# Proves: the archives are listed newest release first, a version compared by its numbers (`27.10` after `27.9`), and an archive
# the store does not hold, or one named by something that is not a digest, is none.
# Catches: a listing in the directory's order or in the text's order, and a lookup that answers for a name that is not a digest.
def test_archives_are_listed_newest_release_first() raises:
    var dir = Scratch()
    var store = open_real(dir.path)
    put(store, archive("27.9", "27A1", "a"))
    put(store, archive("27.10", "27B1", "2"))
    put(store, archive("26.4", "26A1", "3"))
    var versions = List[String]()
    for one in store.archives():
        versions.append(one.id.version.as_str())
    assert_equal(versions[0], "27.10")
    assert_equal(versions[1], "27.9")
    assert_equal(versions[2], "26.4")
    assert_equal(len(versions), 3)
    assert_false(Bool(store.archive(sha("9"))))
    assert_false(Bool(store.archive("../etc/passwd")))
    assert_false(Bool(store.archive(sha("A"))))


# Proves: a record whose archive file is missing is not an archive: it is not listed, not read by its digest and not held by `held`.
# Catches: a release counted as stored while its bytes are not there.
def test_an_archive_whose_file_is_missing_is_not_held() raises:
    var dir = Scratch()
    var store = open_real(dir.path)
    put(store, archive("27.2", "27B52", "a"))
    remove_file(store.archive_path(sha("a")))
    assert_equal(len(store.archives()), 0)
    assert_false(Bool(store.archive(sha("a"))))
    assert_equal(len(store.held()), 0)


# Proves: a record that is not JSON, one whose version is not a version number and one that is too large to be a record are each
# left out of the listing while the others are listed, and each is an error when read by its digest.
# Catches: one damaged record that hides every archive or is read as a release.
def test_a_damaged_record_is_left_out_of_the_listing_and_is_an_error_by_digest() raises:
    var dir = Scratch()
    var store = open_real(dir.path)
    put(store, archive("27.2", "27B52", "a"))
    var texts = List[String]()
    texts.append("{ not json")
    texts.append('{"version":"x.y","build":"1","size":1,"by":"a","at_unix":1}')
    var big = String()
    for _ in range(10_000):
        big += " "
    texts.append(big^)
    var digits = List[String]()
    digits.append("b")
    digits.append("c")
    digits.append("d")
    for i in range(len(digits)):
        write_text(dir.at(sha(digits[i]) + ".json"), texts[i])
        write_text(store.archive_path(sha(digits[i])), "bytes")
    write_text(dir.at("notes.json"), "{}")
    assert_equal(_listed(store), show([archive("27.2", "27B52", "a")]))
    for i in range(len(digits)):
        var why = _archive_error(store, sha(digits[i]))
        assert_true(Bool(why))
        assert_equal(why.value().kind, StoreError.IO)
        assert_equal(why.value().path, dir.at(sha(digits[i]) + ".json"))


# Proves: a directory that can no longer be read is an error of the listing, of `holds` and of `held`, not an empty store.
# Catches: a store that reads as empty while its directory is gone, so a release is stored again over what was lost.
def test_a_directory_that_cannot_be_read_is_an_error_not_an_empty_store() raises:
    var dir = Scratch()
    var inner = dir.at("store")
    make_dir(inner)
    var store = XcodeStore[RealFs].open(RealFs(), inner, 1024, START)
    remove_tree(inner)
    var listing = _archives_error(store)
    assert_true(Bool(listing))
    assert_equal(listing.value().kind, StoreError.IO)
    assert_equal(listing.value().path, inner)
    assert_true(Bool(_holds_error(store)))
    assert_true(Bool(_held_error(store)))


# Proves: `holds` says Free for a release the store has nothing of; Already for the same version and build, and for the same digest
# under another release; and VersionTaken with the held build for the same version under another build and another digest.
# Catches: a second build of a version stored beside the first, and the same bytes stored twice.
def test_holds_tells_free_already_and_a_version_taken() raises:
    var dir = Scratch()
    var store = open_real(dir.path)
    assert_equal(_holds(store, "27.2", "27B52", "a"), Held(Held.FREE, ""))
    put(store, archive("27.2", "27B52", "a"))
    assert_equal(_holds(store, "27.2", "27B52", "b"), Held(Held.ALREADY, ""))
    assert_equal(_holds(store, "27.3", "27C1", "a"), Held(Held.ALREADY, ""))
    assert_equal(_holds(store, "27.2", "27B52", "a"), Held(Held.ALREADY, ""))
    assert_equal(_holds(store, "27.2", "27B99", "b"), Held(Held.VERSION_TAKEN, "27B52"))
    assert_equal(_holds(store, "27.3", "27C1", "b"), Held(Held.FREE, ""))


# Proves: a refused second build is noted once per version (a later note for the version replaces the earlier), `taken` lists the
# notes in version order, and removing the held archive of a version clears that version's note and no other.
# Catches: an alert for a taken version that stays after its archive is removed, and one that clears another version's.
def test_a_taken_version_stands_until_its_archive_is_removed() raises:
    var dir = Scratch()
    var store = open_real(dir.path)
    assert_equal(len(store.taken()), 0)
    var first = archive("27.2", "27B52", "a")
    var second = archive("28.0", "28A1", "b")
    put(store, first)
    put(store, second)
    store.note_taken("28.0", "28A1", "28A2")
    store.note_taken("27.2", "27B52", "27B99")
    store.note_taken("27.2", "27B52", "27B77")
    var standing = store.taken()
    assert_equal(len(standing), 2)
    assert_equal(standing[0], Taken("27.2", "27B52", "27B77"))
    assert_equal(standing[1], Taken("28.0", "28A1", "28A2"))
    _ = store.changing()
    store.remove(first)
    store.done_changing()
    var left = store.taken()
    assert_equal(len(left), 1)
    assert_equal(left[0], Taken("28.0", "28A1", "28A2"))


# Proves: removing an archive deletes its file and its record, so it is no longer held, and removing it again is not an error.
# Catches: a removal that leaves the bytes behind, and one that fails on what is already gone.
def test_removing_an_archive_deletes_both_files_and_can_be_repeated() raises:
    var dir = Scratch()
    var store = open_real(dir.path)
    var held = archive("27.2", "27B52", "a")
    put(store, held)
    _ = store.changing()
    store.remove(held)
    assert_false(exists(store.archive_path(sha("a"))))
    assert_false(exists(dir.at(sha("a") + ".json")))
    assert_equal(len(store.archives()), 0)
    store.remove(held)
    store.done_changing()


# Proves: a commit whose upload file is missing fails and leaves neither a record nor an archive, so nothing is held.
# Catches: a record written for an archive that was never moved into place, which would list a release the store cannot serve.
def test_a_commit_that_fails_keeps_nothing() raises:
    var dir = Scratch()
    var store = open_real(dir.path)
    _ = store.changing()
    var wanted = archive("27.2", "27B52", "a")
    var failed = Optional[StoreError]()
    try:
        store.commit(dir.at(".upload-gone"), wanted)
    except e:
        failed = Optional[StoreError](e^)
    store.done_changing()
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, StoreError.IO)
    assert_equal(failed.value().path, store.archive_path(sha("a")))
    assert_false(exists(dir.at(sha("a") + ".json")))
    assert_false(exists(store.archive_path(sha("a"))))
    assert_equal(len(names(dir.path)), 0)


# Proves: a second reservation of a version is refused while the first stands, another version is reserved at once, and the version
# is free again when the first reservation is released.
# Catches: two uploads of one version at the same time, and a reservation that outlives its upload.
def test_a_version_is_reserved_by_one_upload_at_a_time() raises:
    var dir = Scratch()
    var store = open_real(dir.path)
    assert_true(store.reserve("27.2"))
    assert_false(store.reserve("27.2"))
    assert_true(store.reserve("27.3"))
    store.release("27.2")
    assert_true(store.reserve("27.2"))
    assert_false(store.reserve("27.2"))
    store.release("27.2")
    store.release("27.3")
    assert_true(store.reserve("27.3"))


# Proves: a left upload that cannot be removed stops the open with an error naming it, and an upload file that cannot be made (the
# directory is gone) is an error, not a file elsewhere.
# Catches: an open that starts over an upload it could not clear, and an upload that is written somewhere that is not the store.
def test_an_upload_that_cannot_be_cleared_or_made_is_an_error() raises:
    var dir = Scratch()
    var stuck = dir.at(".upload-" + sha("a") + "-aa-0")
    make_dir(stuck)
    written_ago(stuck, STALE_UPLOAD + 60)
    var why = _open_error(dir.path)
    assert_true(Bool(why))
    assert_equal(why.value().kind, StoreError.IO)
    assert_equal(why.value().path, stuck)
    remove_dir(stuck)
    var inner = dir.at("store")
    make_dir(inner)
    var store = XcodeStore[RealFs].open(RealFs(), inner, 1024, START)
    remove_dir(inner)
    var made = _upload_file_error(store, sha("b"))
    assert_true(Bool(made))
    assert_equal(made.value().kind, StoreError.IO)


# Proves: a record that cannot be read (a directory stands where the file should be) is an error naming it, and a file of an archive
# that cannot be removed makes the removal an error naming that file and keeps the record.
# Catches: a read error taken for an archive that is not there, and a removal that reports success over a file it left.
def test_a_record_or_file_that_cannot_be_read_or_removed_is_an_error() raises:
    var dir = Scratch()
    var store = open_real(dir.path)
    var record = dir.at(sha("a") + ".json")
    make_dir(record)
    var why = _archive_error(store, sha("a"))
    assert_true(Bool(why))
    assert_equal(why.value().path, record)
    var held = archive("27.2", "27B52", "b")
    put(store, held)
    remove_file(store.archive_path(sha("b")))
    make_dir(store.archive_path(sha("b")))
    _ = store.changing()
    var removal = _remove_error(store, held)
    store.done_changing()
    assert_true(Bool(removal))
    assert_equal(removal.value().path, store.archive_path(sha("b")))
    assert_true(exists(dir.at(sha("b") + ".json")))


# Proves: removing a file that is not there, or one that cannot be removed, is not an error of the caller: the file that stands stays.
# Catches: a failed cleanup of a refused upload that fails the refusal's answer too.
def test_removing_quietly_never_fails_the_caller() raises:
    var dir = Scratch()
    var fs = RealFs()
    remove_quietly(fs, dir.at("missing"))
    var stuck = dir.at("stuck")
    make_dir(stuck)
    remove_quietly(fs, stuck)
    assert_true(exists(stuck))
    var file = dir.at("file")
    write_text(file, "x")
    remove_quietly(fs, file)
    assert_false(exists(file))


# Proves: the change lock is refused while a change holds it and is free again when it is done.
# Catches: two changes of the store (a commit and a removal) that check what it holds at the same time.
def test_the_change_lock_is_taken_by_one_change_at_a_time() raises:
    var dir = Scratch()
    var store = open_real(dir.path)
    assert_true(store.changing())
    assert_false(store.changing())
    store.done_changing()
    assert_true(store.changing())


# Proves: a record is the object serde writes (the members in the order of the fields, on one line), reads back whole, ignores a
# member it does not know, and is refused for a member of the wrong type or one that is missing.
# Catches: a record another release of the coordinator cannot read, or one that loses a member.
def test_a_record_reads_and_writes_as_serde_does() raises:
    var record = Record("27.2", "27B52", 5, "ci-ops", 1_800_000_000)
    var text = String(unsafe_from_utf8=Span(record.to_bytes()))
    assert_equal(text, '{"version":"27.2","build":"27B52","size":5,"by":"ci-ops","at_unix":1800000000}')
    assert_equal(String(Record.from_bytes(record.to_bytes())), String(record))
    var extra = Record.from_bytes(
        bytes_of('{"version":"1","build":"2","size":3,"by":"b","at_unix":4,"more":[1]}')
    )
    assert_equal(extra.at_unix, 4)
    var refused = List[String]()
    refused.append('{"version":1,"build":"2","size":3,"by":"b","at_unix":4}')
    refused.append('{"version":"1","build":"2","size":3,"by":"b"}')
    for i in range(len(refused)):
        var kind = UInt8(255)
        try:
            _ = Record.from_bytes(bytes_of(refused[i]))
        except e:
            kind = e.kind
        assert_equal(kind, FsError.INVALID_DATA)


# Proves: a record whose bytes are not UTF-8 text is an error of reading it by its digest, and the listing leaves it out.
# Catches: a binary file named like a record that is read as a release.
def test_a_record_that_is_no_text_is_an_error_by_digest() raises:
    var dir = Scratch()
    var store = open_real(dir.path)
    with open(dir.at(sha("e") + ".json"), "w") as file:
        var bytes = List[UInt8]()
        bytes.append(0xFF)
        bytes.append(0xFE)
        file.write_bytes(bytes)
    write_text(store.archive_path(sha("e")), "bytes")
    assert_equal(len(store.archives()), 0)
    var why = _archive_error(store, sha("e"))
    assert_true(Bool(why))
    assert_equal(String(why.value().source), "invalid unicode code point")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
