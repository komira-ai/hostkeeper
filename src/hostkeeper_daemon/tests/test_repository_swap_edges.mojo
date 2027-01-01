# =============================================================================
# test_repository_swap_edges.mojo -- the edges of the file-level helpers of the mirror and the repository push: a file that is
# there already, the parent of a path, the undo of a failed exchange, and the segments `under` refuses.
# =============================================================================
#
# The port of the cases of crates/hostkeeper-daemon/src/repository_push.rs and src/mirror.rs that their unit tests reach through
# `write_file`, `swap`, `exchange` and `under`; the Rust has no test of its own for a failed exchange (its `exchange` is one
# atomic call), so these tests assert what the Mojo three-rename exchange does.
# Not ported: a `fchmod` that fails after the file is made (an operating-system error no test can make on a file the process
# just made).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.path_calls import FileKind

from hostkeeper_steps._sys import IoError, mkdir, read_text, lstat, write_private
from hostkeeper_steps.fakes import linux_only_here

from hostkeeper_daemon.repository_swap import _parent_of, _undo, exchange, under, write_file
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime _ENOENT = 2
comptime _EEXIST = 17
comptime _ENOTDIR = 20


def _put(path: String, text: String) raises:
    write_private(path, text.as_bytes())


def _is_there(path: String) raises -> Bool:
    return Bool(lstat(path))


def _is_dir(path: String) raises -> Bool:
    var found = lstat(path)
    return Bool(found) and found.value().kind == FileKind.DIRECTORY


# The errno an exchange of `a` and `b` fails with; the test fails when it does not fail.
def _exchange_errno(a: String, b: String) raises -> Int:
    try:
        exchange(a, b)
    except e:
        return e.errno
    raise Error("the exchange did not fail")


# The errno `write_file` fails with at `path`; the test fails when it does not fail.
def _write_errno(path: String) raises -> Int:
    try:
        write_file(path, "new".as_bytes(), 0o600)
    except e:
        return e.errno
    raise Error("write_file did not fail")


# Proves a file that is there already is an error naming EEXIST and is left as it was: nothing is written over it. Catches a
# write_file that truncates or replaces a file it did not make.
def test_write_file_over_an_existing_file_is_exists_and_leaves_it() raises:
    var scratch = Scratch.new("swap-edges-write")
    var path = scratch.join("there")
    _put(path, "old")
    assert_equal(_write_errno(path), _EEXIST)
    assert_equal(read_text(path), "old")
    assert_true(_is_there(scratch.path))


# Proves the parent of a path: trailing slashes do not count, a name with no slash and the root have none, and a name directly
# below the root has the root. Catches a swap that syncs the wrong directory, or one that runs on a path with no parent.
def test_the_parent_of_a_path_ignores_trailing_slashes() raises:
    var above = _parent_of("/a/b//")
    assert_true(Bool(above))
    assert_equal(above.value(), "/a")
    var relative = _parent_of("a/b")
    assert_true(Bool(relative))
    assert_equal(relative.value(), "a")
    assert_false(Bool(_parent_of("name")))
    assert_false(Bool(_parent_of("/")))
    var root = _parent_of("/name")
    assert_true(Bool(root))
    assert_equal(root.value(), "/")


# Proves an exchange whose first path is not there fails with that error, removes a leftover `<b>.exchange` of a crash first, and
# puts `b` back as it was. Catches an exchange that leaves `b` parked, or one that trips on its own leftover.
def test_an_exchange_whose_first_path_is_absent_puts_the_second_back() raises:
    var scratch = Scratch.new("swap-edges-absent")
    var b = scratch.join("b")
    mkdir(b)
    _put(b + "/f", "bee")
    _put(b + ".exchange", "leftover")
    assert_equal(_exchange_errno(scratch.join("a"), b), _ENOENT)
    assert_true(_is_dir(b))
    assert_equal(read_text(b + "/f"), "bee")
    assert_false(_is_there(b + ".exchange"))
    _ = scratch^


# Proves an exchange whose last rename fails (a file cannot go to the name `a/` of a directory) puts both back: `a` is the
# directory it was, `b` the file with its text, nothing is parked, and the error is the one of the rename. Catches an exchange
# that leaves the two swapped or `b` parked after a failure.
def test_an_exchange_whose_last_rename_fails_undoes_both_renames() raises:
    if linux_only_here("an exchange whose last rename fails", "replacing a live directory is renameat2 with RENAME_EXCHANGE, which only Linux has; a Mac is never sent a set"):
        return
    var scratch = Scratch.new("swap-edges-last")
    var a = scratch.join("a")
    var b = scratch.join("b")
    mkdir(a)
    _put(a + "/f", "ay")
    _put(b, "bee")
    assert_equal(_exchange_errno(a + "/", b), _ENOTDIR)
    assert_true(_is_dir(a))
    assert_equal(read_text(a + "/f"), "ay")
    assert_equal(read_text(b), "bee")
    assert_false(_is_there(b + ".exchange"))
    _ = scratch^


# Proves the undo of an exchange renames each pair in order, and that the first rename that fails ends it, with no error: the
# pair after it is not renamed. Catches an undo that goes on after a failed step and writes over what the failed step left.
def test_the_undo_stops_at_the_first_rename_that_fails() raises:
    var scratch = Scratch.new("swap-edges-undo")
    _put(scratch.join("held"), "held")
    var steps = List[String]()
    steps.append(scratch.join("missing"))
    steps.append(scratch.join("x"))
    steps.append(scratch.join("held"))
    steps.append(scratch.join("y"))
    _undo(steps)
    assert_true(_is_there(scratch.join("held")))
    assert_false(_is_there(scratch.join("y")))
    var both = List[String]()
    both.append(scratch.join("held"))
    both.append(scratch.join("y"))
    both.append(scratch.join("y"))
    both.append(scratch.join("z"))
    _undo(both)
    assert_false(_is_there(scratch.join("held")))
    assert_equal(read_text(scratch.join("z")), "held")
    _ = scratch^


# Proves a path with a `.` segment is not under its prefix, as one with `..`, an empty segment or a `%` is not, and a plain path
# is. Catches a path that climbs or stays in place passing as a name below the prefix.
def test_a_dot_segment_is_not_under_the_prefix() raises:
    assert_true(under("a/b", "a"))
    assert_false(under("a/./b", "a"))
    assert_false(under("a/../b", "a"))
    assert_false(under("a//b", "a"))
    assert_false(under("a/b%", "a"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
