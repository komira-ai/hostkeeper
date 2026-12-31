# =============================================================================
# test_sys.mojo -- the file layer of this package (`_sys`): a read at an offset, a new file made once, a file written whole,
# a tree removed. The Rust crate has these as `std` calls (`FileExt::read_exact_at`, `OpenOptions::create_new`, `fs::write`,
# `fs::remove_dir_all`); these are the tests of the Mojo port of them, each held to the text and kind the Rust call gives.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import IoError, join, lstat, mkdir, open_nofollow, read_file, symlink

from hostkeeper_pxe._sys import UNEXPECTED_EOF, create_new, pread, pread_fd, remove_dir_all, write_bytes
from hostkeeper_pxe.testing import bytes_of, scratch


def test_a_read_at_an_offset_gives_exactly_what_was_asked() raises:
    """Proves `pread` gives the bytes at an offset, an empty read gives nothing, and a read past the end of the file is an
    `UnexpectedEof` error, never a short answer. Catches a read that returns what the file has when it has less."""
    var dir = scratch("pread")
    var path = join(dir, "f")
    write_bytes(path, bytes_of("0123456789"))
    var fd = open_nofollow(path, False)
    assert_true(pread(fd, 3, 4) == bytes_of("3456"))
    assert_true(pread_fd(fd.raw(), 0, 10) == bytes_of("0123456789"))
    assert_equal(len(pread(fd, 10, 0)), 0)
    var failed = Optional[IoError]()
    try:
        _ = pread(fd, 8, 4)
    except e:
        failed = Optional[IoError](e^)
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, UNEXPECTED_EOF)
    assert_equal(String(failed.value()), "failed to fill whole buffer")


def test_a_read_of_a_directory_fails_with_its_os_error() raises:
    """Proves a read of a descriptor that is a directory fails with the operating system's error (EISDIR). Catches an error of
    the call taken for the end of the file."""
    var dir = scratch("pread-dir")
    var fd = open_nofollow(dir, False)
    var failed = Optional[IoError]()
    try:
        _ = pread(fd, 0, 1)
    except e:
        failed = Optional[IoError](e^)
    assert_true(Bool(failed))
    assert_equal(String(failed.value()), String(IoError.os(21)))


def test_a_new_file_is_made_once_with_its_mode() raises:
    """Proves `create_new` makes a file with exactly the mode given, whatever the umask, refuses a name that is taken (a file,
    a directory, or a link) with `File exists (os error 17)`, and never writes through a link. Catches a file made over an
    existing one, or through a link to somewhere else."""
    var dir = scratch("create-new")
    var path = join(dir, "new")
    var fd = create_new(path, 0o644)
    assert_equal(lstat(path).value().mode & 0o777, 0o644)
    _ = fd^
    var taken = List[String]()
    taken.append(path)
    var folder = join(dir, "folder")
    mkdir(folder)
    taken.append(folder)
    var target = join(dir, "target")
    write_bytes(target, bytes_of("kept"))
    var link = join(dir, "link")
    symlink(target, link)
    taken.append(link)
    for name in taken:
        var failed = Optional[IoError]()
        try:
            _ = create_new(name, 0o644)
        except e:
            failed = Optional[IoError](e^)
        assert_true(Bool(failed), name)
        assert_equal(String(failed.value()), "File exists (os error 17)")
    assert_true(read_file(target) == bytes_of("kept"))


def test_a_file_written_whole_replaces_what_was_there() raises:
    """Proves `write_bytes` makes the file or empties it first. Catches a write over a longer file that leaves its tail."""
    var dir = scratch("write-bytes")
    var path = join(dir, "f")
    write_bytes(path, bytes_of("a longer content"))
    write_bytes(path, bytes_of("short"))
    assert_true(read_file(path) == bytes_of("short"))


def test_a_tree_is_removed_with_its_links_not_followed() raises:
    """Proves `remove_dir_all` removes a directory with everything below it, takes a link away without following it, unlinks a
    path that is not a directory, and refuses a path with nothing at it with `No such file or directory (os error 2)`. Catches
    a removal that follows a link out of the tree."""
    var dir = scratch("remove-all")
    var outside = join(dir, "outside")
    mkdir(outside)
    write_bytes(join(outside, "kept"), bytes_of("kept"))
    var tree = join(dir, "tree")
    mkdir(tree)
    mkdir(join(tree, "inner"))
    write_bytes(join(join(tree, "inner"), "file"), bytes_of("x"))
    symlink(outside, join(tree, "link"))
    remove_dir_all(tree)
    assert_true(not lstat(tree))
    assert_true(read_file(join(outside, "kept")) == bytes_of("kept"))
    var lone = join(dir, "lone")
    write_bytes(lone, bytes_of("x"))
    remove_dir_all(lone)
    assert_true(not lstat(lone))
    var failed = Optional[IoError]()
    try:
        remove_dir_all(lone)
    except e:
        failed = Optional[IoError](e^)
    assert_true(Bool(failed))
    assert_equal(String(failed.value()), String(IoError.os(2)))
    assert_equal(failed.value().kind, IoError.NOT_FOUND)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
