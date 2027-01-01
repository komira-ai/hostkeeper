# =============================================================================
# test_files_dirs.mojo -- the daemon's own directories made closed to group and others: the parents `make_private` makes, a
# directory that is not one, and the durable write of a small file with its two stop points.
# =============================================================================
#
# The port of the refusals of crates/hostkeeper-daemon/tests/state_dirs.rs (a file or a link where a directory belongs), at the
# level of the functions files.mojo holds; the whole-start tests are test_state_dirs.mojo's. The Rust has no test of `make_private`
# or `write_atomic` of its own, so the others assert what the code does.
# New in the Mojo port, with no Rust test: `_create_all` (Rust's `DirBuilder::recursive`, a library call there), `_parent_of`
# (Rust's `Path::parent`) and the error of a name that `mkdir` finds taken and `lstat` finds nothing at, which Rust passes on
# as the `NotFound` of `symlink_metadata`.
# Deviations from the Rust: none beyond files.mojo's header. A mode is compared on its permission bits only, and no test asserts
# the 0755 of a made parent exactly, since it is cut by the umask of the process that runs the test.
# A Mojo-only check that a Mac cannot run: test_make_private_of_a_name_that_vanishes_is_not_found makes a dangling link and asks
# `make_private` for it with a trailing slash; a Mac's `mkdir` of that name makes the directory the link leads to, so the name does not
# vanish there, and the case prints why it is skipped.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.path_calls import FileKind

from hostkeeper_steps._sys import IoError, chmod, join, lstat, mkdir_p, read_text, symlink, write_private
from hostkeeper_steps.fakes import linux_only_here

from hostkeeper_daemon.files import WriteGate, WriteStep, _create_all, _parent_of, crossed, make_private, write_atomic
from hostkeeper_daemon_health.testing_scratch import Scratch


# The permission bits of `path`, not followed.
def _mode(path: String) raises -> Int:
    var found = lstat(path)
    assert_true(Bool(found), msg=path + " is there")
    return Int(found.value().mode) & 0o7777


def _is_dir(path: String) raises -> Bool:
    var found = lstat(path)
    return Bool(found) and found.value().kind == FileKind.DIRECTORY


# The error `make_private` of `path` fails with; the test fails when it does not.
def _make_private_failed(path: String) raises -> IoError:
    try:
        make_private(path)
    except e:
        return e.copy()
    raise Error("make_private of " + path + " did not fail")


# The error `_create_all` of `path` fails with; the test fails when it does not.
def _create_all_failed(path: String) raises -> IoError:
    try:
        _create_all(path, 0o755)
    except e:
        return e.copy()
    raise Error("_create_all of " + path + " did not fail")


# Proves the names that have no parent to make (the empty path, the root, the current directory) are left as they are with no
# error. Catches a recursion that goes on to make "" or "/".
def test_create_all_leaves_the_empty_path_the_root_and_dot_alone() raises:
    _create_all("", 0o755)
    _create_all("/", 0o755)
    _create_all(".", 0o755)


# Proves the missing directories of a path are all made, from the top down, and that one that is there already keeps its mode.
# Catches a version that stops at the first missing parent, or one that re-modes what it finds.
def test_create_all_makes_the_missing_parents_and_leaves_an_existing_one_as_it_is() raises:
    var scratch = Scratch.new("files-create-all")
    var top = scratch.join("a")
    mkdir_p(top)
    chmod(top, 0o711)
    var deep = scratch.join("a/b/c/d")
    _create_all(deep, 0o755)
    assert_true(_is_dir(scratch.join("a/b")))
    assert_true(_is_dir(scratch.join("a/b/c")))
    assert_true(_is_dir(deep))
    assert_equal(_mode(top), 0o711)
    _create_all(deep, 0o755)
    assert_true(_is_dir(deep))
    _ = scratch^


# Proves a path below a file is the `NotADirectory` error, passed on and not retried by making the parent. Catches a retry loop
# on an error that making the parent cannot cure.
def test_create_all_below_a_file_fails_with_not_a_directory() raises:
    var scratch = Scratch.new("files-create-all-file")
    write_private(scratch.join("file"), String("x").as_bytes())
    var failed = _create_all_failed(scratch.join("file/below/more"))
    assert_equal(failed.kind, IoError.NOT_A_DIRECTORY)
    assert_equal(failed.errno, 20)
    _ = scratch^


# Proves `_parent_of` is `Path::parent` with the fall back `make_private` uses: the part before the last slash, the root for a
# name directly below it, and the path itself when it has no slash. Catches a parent of "/x" that is empty.
def test_parent_of_is_the_part_before_the_last_slash() raises:
    assert_equal(_parent_of("/a/b/c"), "/a/b")
    assert_equal(_parent_of("a/b"), "a")
    assert_equal(_parent_of("/a"), "/")
    assert_equal(_parent_of("a"), "a")


# Proves `make_private` of a new directory makes it 0700 with its missing parents, and of an existing one of 0755 sets it to 0700
# with what it holds kept. Catches a directory left open to group and others.
def test_make_private_makes_a_new_directory_0700_and_closes_an_existing_one() raises:
    var scratch = Scratch.new("files-make-private")
    var fresh = scratch.join("up/inner")
    make_private(fresh)
    assert_equal(_mode(fresh), 0o700)
    assert_true(_is_dir(scratch.join("up")))

    var open_dir = scratch.join("open")
    mkdir_p(open_dir)
    chmod(open_dir, 0o755)
    write_private(join(open_dir, "keep"), String("kept").as_bytes())
    make_private(open_dir)
    assert_equal(_mode(open_dir), 0o700)
    assert_equal(read_text(join(open_dir, "keep")), "kept")
    _ = scratch^


# Proves a file, and a link to a directory, where the directory belongs are refused with `AlreadyExists` and the text
# "<path> is not a directory", and are left as they were. Catches a call that chmods through a link or replaces a file.
def test_make_private_refuses_a_file_and_a_link_and_leaves_them() raises:
    var scratch = Scratch.new("files-make-private-refused")
    var file = scratch.join("file")
    write_private(file, String("x").as_bytes())
    var failed = _make_private_failed(file)
    assert_equal(failed.kind, IoError.ALREADY_EXISTS)
    assert_equal(failed.message, file + " is not a directory")
    assert_equal(read_text(file), "x")

    var target = scratch.join("target")
    mkdir_p(target)
    chmod(target, 0o755)
    var link = scratch.join("link")
    symlink(target, link)
    var linked = _make_private_failed(link)
    assert_equal(linked.message, link + " is not a directory")
    assert_equal(_mode(target), 0o755)
    _ = scratch^


# Proves a name that `mkdir` finds taken but that `lstat` finds nothing at (a dangling link written with a trailing slash, which
# `lstat` follows) is the `NotFound` error of the Rust's `symlink_metadata`, not a success. Catches an absent `lstat` answer
# taken for a directory.
def test_make_private_of_a_name_that_vanishes_is_not_found() raises:
    if linux_only_here("make_private of a name that vanishes", "a Mac's mkdir of a dangling link and a slash makes what it leads to"):
        return
    var scratch = Scratch.new("files-make-private-vanished")
    var link = scratch.join("dangling")
    symlink(scratch.join("nowhere"), link)
    var failed = _make_private_failed(link + "/")
    assert_equal(failed, IoError.os(2))
    assert_equal(failed.kind, IoError.NOT_FOUND)
    _ = scratch^


# Proves `write_atomic` with the gate that never stops writes the file 0600 and leaves no temporary one, and that each stop ends the
# write with `stopped at <step>`: before the rename the target is not there, after it the target holds the bytes. Catches a
# gate that is read at the wrong step, or a stop that is no error.
def test_write_atomic_writes_the_file_and_each_gate_stops_it_where_it_says() raises:
    var scratch = Scratch.new("files-write-atomic")
    write_atomic(scratch.path, "plain", String("one").as_bytes(), WriteGate.never())
    assert_equal(read_text(scratch.join("plain")), "one")
    assert_equal(_mode(scratch.join("plain")), 0o600)
    assert_false(Bool(lstat(scratch.join("plain.tmp"))))

    var before = String()
    try:
        write_atomic(scratch.path, "early", String("two").as_bytes(), WriteGate.at(WriteStep.BEFORE_RENAME))
    except e:
        before = e.message.copy()
    assert_equal(before, "stopped at BeforeRename")
    assert_false(Bool(lstat(scratch.join("early"))))

    var after = String()
    try:
        write_atomic(scratch.path, "late", String("three").as_bytes(), WriteGate.at(WriteStep.AFTER_RENAME))
    except e:
        after = e.message.copy()
    assert_equal(after, "stopped at AfterRename")
    assert_equal(read_text(scratch.join("late")), "three")
    _ = scratch^


# Proves `crossed` raises only at the step its gate names, with the Debug name of the step. Catches a crossing that raises at
# every step.
def test_crossed_raises_only_at_the_gated_step() raises:
    crossed(WriteGate.never(), WriteStep.BEFORE_RENAME)
    crossed(WriteGate.at(WriteStep.AFTER_RENAME), WriteStep.BEFORE_RENAME)
    var text = String()
    try:
        crossed(WriteGate.at(WriteStep.AFTER_RENAME), WriteStep.AFTER_RENAME)
    except e:
        text = e.message.copy()
    assert_equal(text, "stopped at AfterRename")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
