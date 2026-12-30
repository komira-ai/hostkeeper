# =============================================================================
# test_serial_baseline_files.mojo -- the write of the baseline's two files: a new file renamed over the old one, left alone when it
# is already right.
# =============================================================================
#
# crates/hostkeeper-daemon/src/mac_files.rs has no test of `replace` apart from the Mac's; the baseline's tests reach it through the
# looks (test_serial_baseline.mojo). Not ported: none. Every test here (nine) is new in the Mojo port, and asserts what `replace` does as
# its header says.
# =============================================================================

from libc.path_calls import FileKind
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError, chmod, geteuid, list_names, lstat, mkdir_p, read_text, symlink

from hostkeeper_daemon_health.serial_baseline_files import parent_of, pid_named_by, process_id, replace
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_daemon_health.testing_serial import write_text

comptime _BYTES = "baseline\n"


def _written(path: String, owner: UInt32) raises IoError -> Bool:
    var text = String(_BYTES)
    return replace(path, text.as_bytes(), owner, "hostkeeper-serial-console")


def _error(path: String) -> Optional[IoError]:
    try:
        _ = _written(path, geteuid())
    except e:
        return Optional[IoError](e.copy())
    return None


# Proves a file is made whole with mode 0644 for its owner, in directories the write makes, with no temporary file left beside it.
# Catches a file made at another mode or left beside a leftover.
def test_a_new_file_is_made_whole_in_directories_the_write_makes() raises:
    var scratch = Scratch.new("serial-files-new")
    var dir = scratch.join("a/b")
    var path = dir + "/file"
    assert_true(_written(path, geteuid()), "written")
    assert_equal(read_text(path), String(_BYTES))
    var meta = lstat(path).value()
    assert_equal(meta.mode, 0o644)
    assert_equal(meta.uid, geteuid())
    var names = list_names(dir)
    assert_equal(len(names), 1)
    assert_equal(names[0], "file")
    assert_false(Bool(_error(scratch.join("c/d"))), "a good write raises nothing")
    _ = scratch^


# Proves a file that holds the bytes, with the owner and the mode, is not written again (its inode stays). Catches a rewrite on every
# look.
def test_a_file_that_is_right_is_left_alone() raises:
    var scratch = Scratch.new("serial-files-same")
    var path = scratch.join("file")
    assert_true(_written(path, geteuid()), "the first write")
    var inode = lstat(path).value().inode
    assert_false(_written(path, geteuid()), "the second write")
    assert_equal(lstat(path).value().inode, inode)
    _ = scratch^


# Proves a file of other bytes, of another mode or of another owner than the one asked is replaced. Catches a file left at 0600 or
# with the operator's text.
def test_a_file_that_differs_in_bytes_mode_or_owner_is_replaced() raises:
    var scratch = Scratch.new("serial-files-differs")
    var path = scratch.join("file")
    write_text(path, "other\n")
    assert_true(_written(path, geteuid()), "other bytes")
    assert_equal(read_text(path), String(_BYTES))
    var meta_before = lstat(path).value()
    assert_equal(meta_before.mode, 0o644)
    write_text(scratch.join("private"), String(_BYTES))
    assert_equal(lstat(scratch.join("private")).value().mode, 0o600)
    assert_true(_written(scratch.join("private"), geteuid()), "another mode")
    assert_equal(lstat(scratch.join("private")).value().mode, 0o644)
    assert_true(_written(path, geteuid() + 1), "another owner")
    write_text(path, "BASELINE\n")
    chmod(path, 0o644)
    assert_true(_written(path, geteuid()), "the same length, other bytes")
    assert_equal(read_text(path), String(_BYTES))
    _ = scratch^


# Proves a link or a directory at the target is refused with the Rust text and left as it is. Catches a link followed, or a
# directory replaced.
def test_something_that_is_not_a_file_is_refused_and_left() raises:
    var scratch = Scratch.new("serial-files-refused")
    write_text(scratch.join("real"), "real\n")
    symlink(scratch.join("real"), scratch.join("link"))
    var refused = _error(scratch.join("link"))
    assert_true(Bool(refused), "a link is refused")
    assert_equal(String(refused.value()), "something other than a file is at its path")
    assert_true(lstat(scratch.join("link")).value().kind == FileKind.SYMLINK, "the link stays")
    assert_equal(read_text(scratch.join("real")), "real\n")
    mkdir_p(scratch.join("dir"))
    assert_true(Bool(_error(scratch.join("dir"))), "a directory is refused")
    assert_true(lstat(scratch.join("dir")).value().kind == FileKind.DIRECTORY, "the directory stays")
    _ = scratch^


# Proves a temporary file an earlier run left under the name is removed and the write goes on, and one that cannot be removed (a
# directory) fails the write with the target not made. Catches a write that stops at a leftover.
def test_a_leftover_temporary_file_is_removed_first() raises:
    var scratch = Scratch.new("serial-files-leftover")
    var leftover = scratch.join(".hostkeeper-serial-console." + String(process_id()) + ".tmp")
    write_text(leftover, "left\n")
    assert_true(_written(scratch.join("file"), geteuid()), "written over a leftover")
    assert_equal(len(list_names(scratch.path)), 1)
    mkdir_p(leftover)
    assert_true(Bool(_error(scratch.join("other"))), "a directory in the way")
    assert_false(Bool(lstat(scratch.join("other"))), "the target is not made")
    _ = scratch^


# Proves a target whose directory cannot be made (a file is in the way) fails. Catches a write that reports success without a file.
def test_a_directory_that_cannot_be_made_fails_the_write() raises:
    var scratch = Scratch.new("serial-files-nodir")
    write_text(scratch.join("blocked"), "")
    assert_true(Bool(_error(scratch.join("blocked/file"))), "a file in the way")
    _ = scratch^


# Proves a write whose rename fails (the target named with a trailing slash, where no file can go) leaves no temporary file beside
# it and raises the rename's error. Catches a temporary file left behind by a failed write.
def test_a_failed_rename_leaves_no_temporary_file() raises:
    var scratch = Scratch.new("serial-files-rename")
    assert_true(Bool(_error(scratch.join("name/"))), "the rename fails")
    var names = list_names(scratch.path)
    assert_equal(len(names), 0)
    _ = scratch^


# Proves the directory of a path is Rust's `Path::parent`, a bare name's being `.`. Catches a parent cut at the wrong slash.
def test_the_parent_of_a_path() raises:
    assert_equal(parent_of("a/b"), "a")
    assert_equal(parent_of("a/b//"), "a")
    assert_equal(parent_of("b"), ".")
    assert_equal(parent_of("/b"), "/")
    assert_equal(parent_of("/a/b/c"), "/a/b")


# Proves the process id is the number the link of this process names, and 0 for a link that is missing or leads to no number. Catches
# a temporary file named with a pid of 0 for every run.
def test_the_process_id_is_read_from_a_link() raises:
    var scratch = Scratch.new("serial-files-pid")
    symlink("4242", scratch.join("number"))
    symlink("not-a-number", scratch.join("text"))
    assert_equal(pid_named_by(scratch.join("number")), 4242)
    assert_equal(pid_named_by(scratch.join("text")), 0)
    assert_equal(pid_named_by(scratch.join("missing")), 0)
    assert_true(process_id() > 0, "this process has an id")
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()

