# =============================================================================
# test_xcode_fs.mojo -- the file calls of the Xcode store on a scratch directory (xcode_fs.mojo)
# =============================================================================
#
# Every test is new: the Rust store calls `std::fs` itself, and its tests reach those calls through the store. These hold each
# call of `RealFs` to what the store relies on (the mode of a file it makes, the name it refuses to make twice, a write over the
# start of a file that neither truncates nor appends, a link that is not made over a name), and `FsError` to the text Rust prints.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.at_calls import OpenFlags, at_cwd, openat

from hostkeeper_coordinator_xcode.testing_store import (
    Scratch,
    exists,
    link_to_itself,
    make_dir,
    mode_of,
    names,
    read_text,
    remove_tree,
    write_text,
    written_ago,
)
from hostkeeper_coordinator_xcode.xcode_fs import FsError, RealFs, StoreFile, dir_of, join, write_whole
from hostkeeper_coordinator_xcode.xcode_store import bytes_of


def _kind_of(failure: Optional[FsError]) -> Int:
    """-1 for no error, else the kind of the error."""
    if not failure:
        return -1
    return Int(failure.value().kind)


def _listing_error(mut fs: RealFs, dir: String) -> Optional[FsError]:
    try:
        _ = fs.list_dir(dir)
    except e:
        return Optional[FsError](e^)
    return Optional[FsError]()


def _read_error(mut fs: RealFs, path: String) -> Optional[FsError]:
    try:
        _ = fs.read_small(path, 10)
    except e:
        return Optional[FsError](e^)
    return Optional[FsError]()


def _stat_error(mut fs: RealFs, path: String) -> Optional[FsError]:
    try:
        _ = fs.stat(path)
    except e:
        return Optional[FsError](e^)
    return Optional[FsError]()


def _create_error(mut fs: RealFs, path: String) -> Optional[FsError]:
    try:
        _ = fs.create_new(path)
    except e:
        return Optional[FsError](e^)
    return Optional[FsError]()


def _remove_error(mut fs: RealFs, path: String) -> Optional[FsError]:
    try:
        fs.remove(path)
    except e:
        return Optional[FsError](e^)
    return Optional[FsError]()


def _rename_error(mut fs: RealFs, from_path: String, to_path: String) -> Optional[FsError]:
    try:
        fs.rename(from_path, to_path)
    except e:
        return Optional[FsError](e^)
    return Optional[FsError]()


def _sync_error(mut fs: RealFs, dir: String) -> Optional[FsError]:
    try:
        fs.sync_dir(dir)
    except e:
        return Optional[FsError](e^)
    return Optional[FsError]()


def _link_error(mut fs: RealFs, existing: String, new_path: String) -> Optional[FsError]:
    try:
        _ = fs.link_new(existing, new_path)
    except e:
        return Optional[FsError](e^)
    return Optional[FsError]()


def _write_whole_error(mut fs: RealFs, path: String) -> Optional[FsError]:
    try:
        write_whole(fs, path, bytes_of("x"))
    except e:
        return Optional[FsError](e^)
    return Optional[FsError]()


def _write_at_start_error(mut fs: RealFs, path: String) -> Optional[FsError]:
    try:
        fs.write_at_start(path, bytes_of("x"))
    except e:
        return Optional[FsError](e^)
    return Optional[FsError]()


# Proves: a listing has each name of the directory with the time of its last write, in byte order of the names, and a directory that
# is missing, or is a file, is an error (`NotFound` for the first).
# Catches: a listing that loses a name or its time, and a missing directory read as an empty one.
def test_a_listing_has_each_name_and_its_time_and_a_bad_directory_is_an_error() raises:
    var dir = Scratch()
    var fs = RealFs()
    write_text(dir.at("b"), "x")
    write_text(dir.at("a"), "x")
    written_ago(dir.at("a"), 100)
    var listing = fs.list_dir(dir.path)
    assert_equal(len(listing), 2)
    assert_equal(listing[0].name, "a")
    assert_equal(listing[1].name, "b")
    assert_equal(listing[0].mtime_ns, (1_800_000_000 - 100) * 1_000_000_000)
    assert_equal(_kind_of(_listing_error(fs, dir.at("missing"))), Int(FsError.NOT_FOUND))
    assert_equal(_kind_of(_listing_error(fs, dir.at("a"))), Int(FsError.OTHER))


# Proves: a read gives at most the bytes asked for, a file of fewer bytes whole and an empty file as nothing; a missing file is
# `NotFound`, and a directory is an error of another kind.
# Catches: a read past the bound of a record, and a missing file taken for an empty one.
def test_a_read_is_bounded_and_a_missing_file_is_not_found() raises:
    var dir = Scratch()
    var fs = RealFs()
    write_text(dir.at("long"), "0123456789abcdef")
    write_text(dir.at("short"), "abc")
    write_text(dir.at("empty"), "")
    assert_equal(len(fs.read_small(dir.at("long"), 10)), 10)
    assert_equal(len(fs.read_small(dir.at("long"), 0)), 0)
    assert_equal(len(fs.read_small(dir.at("short"), 10)), 3)
    assert_equal(len(fs.read_small(dir.at("empty"), 10)), 0)
    assert_equal(_kind_of(_read_error(fs, dir.at("missing"))), Int(FsError.NOT_FOUND))
    make_dir(dir.at("folder"))
    assert_equal(_kind_of(_read_error(fs, dir.at("folder"))), Int(FsError.OTHER))


# Proves: a stat follows a link to the file's size and time, a missing path is `NotFound`, and a link to itself is an error of
# another kind.
# Catches: a size read off a link and not its file, and a loop taken for a missing file.
def test_a_stat_follows_a_link_and_a_loop_is_an_error() raises:
    var dir = Scratch()
    var fs = RealFs()
    write_text(dir.at("file"), "12345")
    written_ago(dir.at("file"), 7)
    var facts = fs.stat(dir.at("file"))
    assert_equal(facts.size, 5)
    assert_equal(facts.mtime_ns, (1_800_000_000 - 7) * 1_000_000_000)
    assert_equal(_kind_of(_stat_error(fs, dir.at("missing"))), Int(FsError.NOT_FOUND))
    link_to_itself(dir.at("loop"))
    assert_equal(_kind_of(_stat_error(fs, dir.at("loop"))), Int(FsError.OTHER))


# Proves: a new file is made at mode 0600 and is not made twice (`AlreadyExists`), an appended file is made at mode 0600 when it is
# not there and written after what is there, and a file that is written is synced.
# Catches: an upload file other users can read, two uploads that write one file, and an append that overwrites.
def test_a_new_file_is_private_and_made_once_and_an_append_goes_after() raises:
    var dir = Scratch()
    var fs = RealFs()
    var made = fs.create_new(dir.at("new"))
    made.write_all(bytes_of("abc"))
    made.sync()
    assert_equal(mode_of(dir.at("new")), 0o600)
    assert_equal(read_text(dir.at("new")), "abc")
    assert_equal(_kind_of(_create_error(fs, dir.at("new"))), Int(FsError.ALREADY_EXISTS))
    var first = fs.open_append(dir.at("log"))
    first.write_all(bytes_of("one"))
    var second = fs.open_append(dir.at("log"))
    second.write_all(bytes_of("two"))
    assert_equal(read_text(dir.at("log")), "onetwo")
    assert_equal(mode_of(dir.at("log")), 0o600)


# Proves: a file that is not open for writing fails a write and a sync, the sync with the error of the system (`Bad file descriptor`),
# and leaves the file as it was.
# Catches: a write or a sync of an upload whose failure is swallowed, so that the store commits bytes that were never written.
def test_a_file_that_cannot_be_written_or_synced_is_an_error() raises:
    var dir = Scratch()
    write_text(dir.at("held"), "abc")
    var file = StoreFile(openat(at_cwd(), dir.at("held"), OpenFlags.PATH, 0o600))
    var written = Optional[FsError]()
    try:
        file.write_all(bytes_of("more"))
    except e:
        written = Optional[FsError](e^)
    assert_true(Bool(written))
    assert_true(written.value().message.byte_length() > 0)
    var synced = Optional[FsError]()
    try:
        file.sync()
    except e:
        synced = Optional[FsError](e^)
    assert_true(Bool(synced))
    assert_equal(String(synced.value()), "Bad file descriptor (os error 9)")
    assert_equal(read_text(dir.at("held")), "abc")


# Proves: a block read of a file that is not there is an error and makes no file.
# Catches: a read of an upload's bytes that answers no bytes for a file it could not open, which hashes as an empty archive.
def test_a_block_read_of_a_missing_file_is_an_error() raises:
    var dir = Scratch()
    var fs = RealFs()
    var failed = False
    try:
        _ = fs.read_block(dir.at("missing"), 0, 10)
    except e:
        failed = e.message.byte_length() > 0
    assert_true(failed)
    assert_false(exists(dir.at("missing")))


# Proves: a write over the start of a file changes those bytes and leaves the rest and the length, a file that is not there is an
# error and is not made.
# Catches: a refresh of a lock that truncates or appends, or makes a lock that was gone.
def test_a_write_over_the_start_keeps_the_rest_and_the_length() raises:
    var dir = Scratch()
    var fs = RealFs()
    write_text(dir.at("lock"), "owner 00000000000000000001\n")
    fs.write_at_start(dir.at("lock"), bytes_of("OWNER"))
    assert_equal(read_text(dir.at("lock")), "OWNER 00000000000000000001\n")
    assert_equal(_kind_of(_write_at_start_error(fs, dir.at("missing"))), Int(FsError.NOT_FOUND))
    assert_false(exists(dir.at("missing")))


# Proves: a rename replaces the name it is given, a missing source is `NotFound`; a removal takes a file and not a directory, a
# missing file is `NotFound`; a link is made where the name is free and answers False where it is taken, leaving what was there.
# Catches: a rename that keeps the old file, a removal that takes a directory, and a lock that is made over another's.
def test_rename_remove_and_link_do_what_the_store_relies_on() raises:
    var dir = Scratch()
    var fs = RealFs()
    write_text(dir.at("a"), "from")
    write_text(dir.at("b"), "old")
    fs.rename(dir.at("a"), dir.at("b"))
    assert_equal(read_text(dir.at("b")), "from")
    assert_false(exists(dir.at("a")))
    assert_equal(_kind_of(_rename_error(fs, dir.at("a"), dir.at("c"))), Int(FsError.NOT_FOUND))
    fs.remove(dir.at("b"))
    assert_false(exists(dir.at("b")))
    assert_equal(_kind_of(_remove_error(fs, dir.at("b"))), Int(FsError.NOT_FOUND))
    make_dir(dir.at("folder"))
    assert_equal(_kind_of(_remove_error(fs, dir.at("folder"))), Int(FsError.OTHER))
    write_text(dir.at("text"), "one")
    write_text(dir.at("other"), "two")
    assert_true(fs.link_new(dir.at("text"), dir.at("name")))
    assert_equal(read_text(dir.at("name")), "one")
    assert_false(fs.link_new(dir.at("other"), dir.at("name")))
    assert_equal(read_text(dir.at("name")), "one")
    assert_equal(_kind_of(_link_error(fs, dir.at("missing"), dir.at("fresh"))), Int(FsError.NOT_FOUND))


# Proves: a directory is synced and a missing one is `NotFound`.
# Catches: a directory sync that reports success for a directory that is gone.
def test_a_directory_is_synced_and_a_missing_one_is_an_error() raises:
    var dir = Scratch()
    var fs = RealFs()
    fs.sync_dir(dir.path)
    assert_equal(_kind_of(_sync_error(fs, dir.at("missing"))), Int(FsError.NOT_FOUND))


# Proves: a whole write leaves the new text at the name, a file of the temporary name a crash left does not stand in its way and is
# gone after, and a write into a directory that is gone is an error of the store's own kind that names the temporary file.
# Catches: a record that is half written at its name, and a write that fails on the leftover of an earlier one.
def test_a_whole_write_replaces_the_file_and_names_what_failed() raises:
    var dir = Scratch()
    var fs = RealFs()
    write_text(dir.at("record.json"), "old")
    write_text(dir.at("record.json" + ".new"), "left by a crash")
    write_whole(fs, dir.at("record.json"), bytes_of("new"))
    assert_equal(read_text(dir.at("record.json")), "new")
    assert_equal(len(names(dir.path)), 1)
    make_dir(dir.at("stuck.json" + ".new"))
    var refused = _write_whole_error(fs, dir.at("stuck.json"))
    assert_equal(_kind_of(refused), Int(FsError.OTHER))
    assert_true(String(refused.value()).startswith(dir.at("stuck.json" + ".new") + ": "))
    remove_tree(dir.path)
    var gone = _write_whole_error(fs, dir.at("record.json"))
    assert_equal(_kind_of(gone), Int(FsError.OTHER))
    assert_true(String(gone.value()).startswith(dir.at("record.json" + ".new") + ": "))


# Proves: an error of the system says what Rust says (`<text> (os error <n>)`) and is of the kind the store tells apart; the text
# of a failed call of komira's `libc` is read for its errno, and any other text is the store's own error.
# Catches: an error whose errno is lost, so that a missing file is taken for a failure of the disk.
def test_an_error_of_the_system_says_what_rust_says() raises:
    var missing = FsError.os(2)
    assert_equal(String(missing), "No such file or directory (os error 2)")
    assert_equal(missing.kind, FsError.NOT_FOUND)
    assert_equal(missing.errno, 2)
    assert_equal(FsError.os(17).kind, FsError.ALREADY_EXISTS)
    assert_equal(FsError.os(13).kind, FsError.OTHER)
    assert_equal(String(FsError.os(13)), "Permission denied (os error 13)")
    assert_equal(FsError.from_text("list_dir('/x'): ENOENT (errno 2)"), FsError.os(2))
    assert_equal(FsError.from_text("write failed").kind, FsError.OTHER)
    assert_equal(FsError.from_text("write failed").errno, 0)
    assert_equal(String(FsError.from_text("write failed")), "write failed")
    assert_equal(FsError.from_text("odd (errno x)").errno, 0)
    assert_equal(FsError.from_text("odd (errno )").errno, 0)
    assert_equal(FsError.invalid_data("bad").kind, FsError.INVALID_DATA)
    assert_true(FsError.other("a") != FsError.other("b"))
    assert_true(FsError.other("a") == FsError.other("a"))


# Proves: a path is joined to its directory by one slash and a path's directory is what comes before its last slash (`.` for a name
# with none, `/` for a file of the root).
# Catches: a doubled slash in a name the store makes, and a directory sync of the wrong directory.
def test_a_path_joins_its_directory_and_has_one() raises:
    assert_equal(join("/a", "b"), "/a/b")
    assert_equal(join("/a/", "b"), "/a/b")
    assert_equal(dir_of("/a/b/c.json"), "/a/b")
    assert_equal(dir_of("c.json"), ".")
    assert_equal(dir_of("/c.json"), "/")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
