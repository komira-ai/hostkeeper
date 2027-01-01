# =============================================================================
# test_xcode_partial_files.mojo -- the partial uploads' files, their listing and the sweep (xcode_partial.mojo)
# =============================================================================
#
# Ports `an_upload_is_begun_appended_read_and_removed`, `a_damaged_record_and_a_file_that_stays_are_errors`,
# `the_uploads_are_listed_oldest_first_and_a_bad_record_is_left_out`,
# `the_sweep_lapses_an_upload_by_its_file_and_each_other_name_by_its_own_time`, `opening_a_store_lapses_the_partial_uploads_a_day_old`,
# `a_sweep_that_cannot_examine_or_remove_is_an_error`, `an_upload_that_cannot_be_read_is_an_error` and
# `an_upload_that_cannot_be_started_or_opened_is_an_error` of crates/hostkeeper-coordinator/src/xcode_partial_tests.rs. The times
# of the files are set with `utimensat` (`written_ago`), and the store's clock is a number the test sets, so nothing waits.
#
# Differences: the `tracing` lines (a record that cannot be read, a lapsed file) are not read (the logger has no capture here); the
# names removed, which the Rust also checks against the log, are what `lapse` answers. The Rust's last assertion of
# `an_upload_that_cannot_be_read_is_an_error` (a store formats for a log without its clock) is no Mojo test: a store is not printed.
#
# New: `an_upload_record_reads_and_writes_as_serde_does`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.unix_clock import UnixClock
from hostkeeper_coordinator_xcode.testing_store import (
    FaultyFs,
    START,
    Scratch,
    exists,
    faulty_over,
    joined,
    link_to_itself,
    make_dir,
    mode_of,
    names,
    open_real,
    read_text,
    remove_tree,
    sha,
    store_over,
    try_lock,
    unlock,
    write_text,
    written_ago,
)
from hostkeeper_coordinator_xcode.xcode_fs import FsError, RealFs
from hostkeeper_coordinator_xcode.xcode_partial import (
    Upload,
    UploadRecord,
    append_upload,
    begin_upload,
    lapse,
    remove_upload,
    upload,
    upload_file_of,
    uploads,
)
from hostkeeper_coordinator_xcode.xcode_store import StoreError, XcodeStore, bytes_of


comptime DAY: UInt64 = 24 * 60 * 60


def _record(size: UInt64) -> UploadRecord:
    """The record of an upload of Xcode 27.2 (27B52) of `size` bytes, started by `ci-ops`."""
    return UploadRecord("27.2", "27B52", size, "ci-ops")


def _upload_error(mut store: XcodeStore[RealFs], digest: String) -> Optional[StoreError]:
    try:
        _ = upload(store, digest)
    except e:
        return Optional[StoreError](e^)
    return Optional[StoreError]()


def _remove_error(mut store: XcodeStore[RealFs], digest: String) -> Optional[StoreError]:
    try:
        remove_upload(store, digest)
    except e:
        return Optional[StoreError](e^)
    return Optional[StoreError]()


def _lapse_error(mut store: XcodeStore[RealFs]) -> Optional[StoreError]:
    try:
        _ = lapse(store, START)
    except e:
        return Optional[StoreError](e^)
    return Optional[StoreError]()


def _begin_error(mut store: XcodeStore[RealFs], digest: String) -> Optional[StoreError]:
    try:
        begin_upload(store, digest, _record(10))
    except e:
        return Optional[StoreError](e^)
    return Optional[StoreError]()


def _append_error(mut store: XcodeStore[RealFs], digest: String) -> Optional[StoreError]:
    try:
        _ = append_upload(store, digest)
    except e:
        return Optional[StoreError](e^)
    return Optional[StoreError]()


def _uploads_error(mut store: XcodeStore[RealFs]) -> Optional[StoreError]:
    try:
        _ = uploads(store)
    except e:
        return Optional[StoreError](e^)
    return Optional[StoreError]()


def _received(mut store: XcodeStore[RealFs], digest: String) raises -> UInt64:
    var found = upload(store, digest)
    assert_true(Bool(found))
    return found.value().received


# Proves: a partial upload is begun with its record, appended to, read back with the bytes held, the size and who started it, and
# removed with its record, twice over without an error; the files are mode 0600; a record with no file is an upload of no bytes; a
# name that is not a SHA-256 is no upload.
# Catches: a partial upload whose bytes are not what the record says, files other users can read, and a removal that fails on what
# is already gone.
def test_an_upload_is_begun_appended_read_and_removed() raises:
    var dir = Scratch()
    var clock = UnixClock.fixed(START)
    var store = store_over(dir.path, clock)
    var name = sha("a")
    assert_false(Bool(upload(store, name)))
    assert_false(Bool(upload(store, "not a sha")))
    # A file left with no record holds no bytes of a new upload.
    write_text(upload_file_of(store, name), "left over")
    begin_upload(store, name, _record(100))
    assert_equal(_received(store, name), 0)
    var first = append_upload(store, name)
    first.write_all(bytes_of("hello"))
    var second = append_upload(store, name)
    second.write_all(bytes_of(" world"))
    var maybe = upload(store, name)
    var found = maybe.take()
    assert_equal(found.sha256, name)
    assert_equal(String(found.record), String(_record(100)))
    assert_equal(found.received, 11)
    assert_equal(read_text(upload_file_of(store, name)), "hello world")
    assert_equal(mode_of(dir.at(".partial-" + name)), 0o600)
    assert_equal(mode_of(dir.at(".partial-" + name + ".json")), 0o600)
    remove_upload(store, name)
    remove_upload(store, name)
    assert_equal(len(names(dir.path)), 0)
    begin_upload(store, name, _record(100))
    assert_equal(_received(store, name), 0)


# Proves: a record that is not a record is an error naming its file, and a file that cannot be removed is an error naming it (the
# partial upload's file is a non-empty directory).
# Catches: a damaged record read as an upload of nothing, and a removal that says it removed what it could not.
def test_a_damaged_record_and_a_file_that_stays_are_errors() raises:
    var dir = Scratch()
    var clock = UnixClock.fixed(START)
    var store = store_over(dir.path, clock)
    var record_path = dir.at(".partial-" + sha("a") + ".json")
    write_text(record_path, "{")
    var damaged = _upload_error(store, sha("a"))
    assert_true(Bool(damaged))
    assert_true(String(damaged.value()).startswith(record_path))
    var file = dir.at(".partial-" + sha("b"))
    make_dir(file)
    write_text(file + "/inside", "x")
    var stays = _remove_error(store, sha("b"))
    assert_true(Bool(stays))
    assert_true(String(stays.value()).startswith(file))


# Proves: the partial uploads are listed the one written longest ago first, with a tie by SHA-256, the time of the last write being
# that of its file (its record's for one with no file); a record that is damaged is left out, and names that are not an upload's
# record (the file, the lock, a record of a name that is not a SHA-256, an archive's record) are not uploads.
# Catches: an `Xcode.List` that fails for one bad record, one that lists an archive's record as an upload, and an order that changes
# between calls.
def test_the_uploads_are_listed_oldest_first_and_a_bad_record_is_left_out() raises:
    var dir = Scratch()
    var clock = UnixClock.fixed(START)
    var store = store_over(dir.path, clock)
    var digits = List[String]()
    var ages = List[UInt64]()
    digits.append("c")
    ages.append(700)
    digits.append("a")
    ages.append(800)
    digits.append("b")
    ages.append(800)
    digits.append("d")
    ages.append(900)
    for i in range(len(digits)):
        begin_upload(store, sha(digits[i]), _record(10))
        var file = append_upload(store, sha(digits[i]))
        file.write_all(bytes_of("xy"))
        written_ago(dir.at(".partial-" + sha(digits[i])), ages[i])
    # No file: the record's own time.
    begin_upload(store, sha("e"), _record(10))
    written_ago(dir.at(".partial-" + sha("e") + ".json"), 950)
    write_text(dir.at(".partial-" + sha("f") + ".json"), "{")
    var held = try_lock(store, sha("a"))
    write_text(dir.at(".partial-short.json"), "{}")
    write_text(dir.at(sha("9") + ".json"), "{}")
    var listed = List[String]()
    for one in uploads(store):
        listed.append(one.sha256 + " " + String(one.received) + " " + String(START - one.last_write_unix))
    var expected = List[String]()
    expected.append(sha("e") + " 0 950")
    expected.append(sha("d") + " 2 900")
    expected.append(sha("a") + " 2 800")
    expected.append(sha("b") + " 2 800")
    expected.append(sha("c") + " 2 700")
    assert_equal(joined(listed), joined(expected))
    unlock(held, store)
    remove_tree(dir.path)
    assert_true(Bool(_uploads_error(store)))


# Proves: the sweep removes the three names of a partial upload together by the last write of its file (a record or a lock older
# than the file does not lapse it, and a file older than a day takes its newer record and lock with it), at a day and a second and
# not at a day; a record or a lock with no file goes by its own age; `.upload-` files go by their own age; and nothing else is
# touched. It answers the names removed, in order.
# Catches: a lapse that removes the record of an upload that is still being written (its record is a day older than its last
# block), one that leaves a lock or record beside a removed file, and one that removes an archive.
def test_the_sweep_lapses_an_upload_by_its_file_and_each_other_name_by_its_own_time() raises:
    var dir = Scratch()
    var clock = UnixClock.fixed(START)
    var store = store_over(dir.path, clock)
    var a = ".partial-" + sha("a")
    var b = ".partial-" + sha("b")
    var c = ".partial-" + sha("c")
    var d = ".partial-" + sha("d")
    # Still being written: the file is new, the record and the lock are old.
    _put(dir, a, 5)
    _put(dir, a + ".json", 3 * DAY)
    _put(dir, a + ".lock", 3 * DAY)
    # Exactly a day: stays. A day and a second: goes, with its newer record and lock.
    _put(dir, b, DAY)
    _put(dir, b + ".json", DAY - 10)
    _put(dir, c, DAY + 1)
    _put(dir, c + ".json", 10)
    _put(dir, c + ".lock", 10)
    # No file: by their own age.
    _put(dir, d + ".json", DAY + 5)
    _put(dir, d + ".lock", DAY - 5)
    _put(dir, ".partial-odd", DAY + 5)
    _put(dir, ".upload-old", DAY + 5)
    _put(dir, ".upload-new", DAY - 5)
    _put(dir, "keep.xip", 9 * DAY)
    _put(dir, "keep.json", 9 * DAY)
    var removed = lapse(store, START)
    var gone = List[String]()
    gone.append(c)
    gone.append(c + ".json")
    gone.append(c + ".lock")
    gone.append(d + ".json")
    gone.append(".partial-odd")
    gone.append(".upload-old")
    assert_equal(joined(removed), joined(gone))
    var left = List[String]()
    left.append(a)
    left.append(a + ".json")
    left.append(a + ".lock")
    left.append(b)
    left.append(b + ".json")
    left.append(d + ".lock")
    left.append(".upload-new")
    left.append("keep.json")
    left.append("keep.xip")
    assert_equal(joined(names(dir.path)), joined(left))


def _put(dir: Scratch, name: String, age: UInt64) raises:
    write_text(dir.at(name), "x")
    written_ago(dir.at(name), age)


# Proves: opening a store runs the same sweep: a partial upload not written for more than a day is removed with its record and
# lock, and one written within it stays, so a coordinator that starts does not remove what another coordinator of the directory is
# writing.
# Catches: partial uploads of a stopped coordinator that stay for ever, and a start that removes another coordinator's upload in
# progress.
def test_opening_a_store_lapses_the_partial_uploads_a_day_old() raises:
    var dir = Scratch()
    var old = ".partial-" + sha("a")
    var new = ".partial-" + sha("b")
    _put(dir, old, DAY + 1)
    _put(dir, old + ".json", DAY + 1)
    _put(dir, old + ".lock", DAY + 1)
    _put(dir, new, 60)
    _put(dir, new + ".json", 60)
    _ = open_real(dir.path)
    var left = List[String]()
    left.append(new)
    left.append(new + ".json")
    assert_equal(joined(names(dir.path)), joined(left))


# Proves: a sweep that cannot remove a file is an error naming the file, and a directory that cannot be listed is one naming the
# directory.
# Catches: a lapse that skips a file it could not remove, which then stays for ever unseen.
def test_a_sweep_that_cannot_examine_or_remove_is_an_error() raises:
    var dir = Scratch()
    var clock = UnixClock.fixed(START)
    var store = store_over(dir.path, clock)
    var name = ".partial-" + sha("a")
    # A file that is removable only as a file: a non-empty directory of the name.
    make_dir(dir.at(name))
    write_text(dir.at(name) + "/inside", "x")
    written_ago(dir.at(name), 2 * DAY)
    var stuck = _lapse_error(store)
    assert_true(Bool(stuck))
    assert_true(Bool(String(stuck.value()).find(name)))
    var gone = dir.path.copy()
    remove_tree(gone)
    var unlisted = _lapse_error(store)
    assert_true(Bool(unlisted))
    assert_true(Bool(String(unlisted.value()).find(gone)))


# Proves: an upload whose record cannot be read (the record's path is a directory) or whose file cannot be examined (it is a link to
# itself) is an error naming the path.
# Catches: a failure of the disk read as an upload of no bytes, which would then be started again over the bytes it holds.
def test_an_upload_that_cannot_be_read_is_an_error() raises:
    var dir = Scratch()
    var clock = UnixClock.fixed(START)
    var store = store_over(dir.path, clock)
    var record_path = dir.at(".partial-" + sha("a") + ".json")
    make_dir(record_path)
    var unreadable = _upload_error(store, sha("a"))
    assert_true(Bool(unreadable))
    assert_true(String(unreadable.value()).startswith(record_path))
    begin_upload(store, sha("b"), _record(10))
    var data = dir.at(".partial-" + sha("b"))
    link_to_itself(data)
    var looped = _upload_error(store, sha("b"))
    assert_true(Bool(looped))
    assert_true(String(looped.value()).startswith(data))


# Proves: starting an upload and opening its file to append are errors naming the path when the store's directory is gone.
# Catches: an upload that goes on, in memory, after the disk refused it.
def test_an_upload_that_cannot_be_started_or_opened_is_an_error() raises:
    var dir = Scratch()
    var clock = UnixClock.fixed(START)
    var store = store_over(dir.path, clock)
    remove_tree(dir.path)
    var not_started = _begin_error(store, sha("a"))
    assert_true(Bool(not_started))
    assert_true(Bool(String(not_started.value()).find(sha("a"))))
    var not_opened = _append_error(store, sha("a"))
    assert_true(Bool(not_opened))
    assert_true(Bool(String(not_opened.value()).find(sha("a"))))


# Proves: an upload's record is the object `serde_json::json!` writes (the members in the order of their names, on one line),
# reads back whole, ignores a member it does not know, and is refused when a member is of the wrong type or missing or when it is not
# UTF-8 text.
# Catches: a record another release of the coordinator cannot read, and one that loses a member.
def test_an_upload_record_reads_and_writes_as_serde_does() raises:
    var record = _record(100)
    assert_equal(
        String(unsafe_from_utf8=Span(record.to_bytes())),
        '{"build":"27B52","by":"ci-ops","size":100,"version":"27.2"}',
    )
    assert_equal(String(UploadRecord.from_bytes(record.to_bytes())), String(record))
    assert_equal(
        UploadRecord.from_bytes(bytes_of('{"version":"1","build":"2","size":3,"by":"b","x":null}')).size, 3
    )
    var refused = List[String]()
    refused.append('{"version":"1","build":"2","size":"3","by":"b"}')
    refused.append('{"version":"1","build":"2","size":3}')
    refused.append("[1]")
    for i in range(len(refused)):
        var kind = UInt8(255)
        try:
            _ = UploadRecord.from_bytes(bytes_of(refused[i]))
        except e:
            kind = e.kind
        assert_equal(kind, FsError.INVALID_DATA)
    var not_text = List[UInt8]()
    not_text.append(0xFF)
    var kind = UInt8(255)
    try:
        _ = UploadRecord.from_bytes(not_text)
    except e:
        kind = e.kind
    assert_equal(kind, FsError.INVALID_DATA)
    assert_true(_record(1) != _record(2))
    var one = Upload(sha("a"), _record(1), 2, 3)
    assert_true(one == Upload(sha("a"), _record(1), 2, 3))
    assert_true(one != Upload(sha("a"), _record(1), 2, 4))


# Proves: an upload whose record was read but whose file is not there, and whose record then cannot be examined for its time, is an
# error naming the partial file, and not an upload written at some other time.
# Catches: a record that cannot be examined taken as an upload of no age, which the sweep or the list would then misjudge.
def test_an_upload_whose_record_cannot_be_examined_for_its_time_is_an_error() raises:
    var dir = Scratch()
    var store = faulty_over(dir.path, UnixClock.fixed(START))
    begin_upload(store, sha("a"), _record(100))
    store.fs.stat_fails_for = store.dir + "/.partial-" + sha("a") + ".json"
    var why = String()
    try:
        _ = upload(store, sha("a"))
    except e:
        why = String(e)
    assert_equal(why, store.dir + "/.partial-" + sha("a") + ": Input/output error (os error 5)")


# Proves: a removal of a partial upload whose files are gone but whose directory cannot be synced is an error naming the directory, and
# both files are gone.
# Catches: a removal that reports success for a directory a crash could bring the files back in.
def test_a_removal_of_an_upload_whose_directory_cannot_be_synced_is_an_error() raises:
    var dir = Scratch()
    var store = faulty_over(dir.path, UnixClock.fixed(START))
    begin_upload(store, sha("a"), _record(100))
    var file = append_upload(store, sha("a"))
    file.write_all(bytes_of("abc"))
    store.fs.sync_dir_fails = True
    var why = String()
    try:
        remove_upload(store, sha("a"))
    except e:
        why = String(e)
    assert_equal(why, dir.path + ": Input/output error (os error 5)")
    assert_equal(joined(names(dir.path)), "")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
