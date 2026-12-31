# =============================================================================
# test_testing_scratch_directory.mojo -- the scratch directory a test owns: made empty below the test's temporary directory, named
# after the test, removed with everything in it when it is dropped, and refused when the program has no test temporary directory.
# =============================================================================
#
# The port of the `Scratch` of crates/hostkeeper-daemon/tests/support (a `TempDir`: made at `new`, removed on drop). The Rust has
# no test of it; these assert its contract.
#
# Deviations from the Rust: the directory is `name` below komira's test temporary directory, and what an earlier run left under
# that name is removed first.
# Not ported: none.
# =============================================================================

from std.os import getenv, setenv
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError, join, list_names, lstat, mkdir_p, write_private

from hostkeeper_daemon_health.testing_scratch import Scratch


# Proves a new scratch directory is an empty directory below the test's temporary directory, named as asked, that `join` names a
# path in it, and that what an earlier scratch of the same name left is gone. Catches a scratch that is not empty, or a path that is
# not below the directory.
def test_a_new_scratch_is_empty_and_named_after_the_test() raises:
    var first = Scratch.new("scratch-named")
    assert_true(first.path.endswith("scratch-named"), first.path)
    assert_equal(first.join("a/b"), first.path + "/a/b")
    write_private(first.join("left-behind"), "x".as_bytes())
    var path = first.path.copy()
    _ = first^
    assert_false(Bool(lstat(path)), "the first scratch is removed when it is dropped")

    var again = Scratch.new("scratch-named")
    assert_equal(again.path, path)
    assert_equal(len(list_names(again.path)), 0)
    _ = again^


# Proves a scratch is removed with everything below it: a nested tree is gone once the scratch is dropped. Catches a scratch that
# leaves a directory behind for the next run.
def test_a_dropped_scratch_removes_its_whole_tree() raises:
    var scratch = Scratch.new("scratch-tree")
    mkdir_p(scratch.join("one/two/three"))
    write_private(scratch.join("one/two/three/file"), "x".as_bytes())
    var path = scratch.path.copy()
    assert_true(Bool(lstat(path)))
    _ = scratch^
    assert_false(Bool(lstat(path)))


# Proves a program with no test temporary directory (`TEST_TMPDIR` empty) gets an error of its own that says so, not a directory
# below `/tmp`: the error is `OTHER` and names the variable. The variable is put back before the test ends. Catches a scratch that
# falls back to a directory other runs share.
def test_a_program_with_no_test_directory_is_refused() raises:
    var kept = getenv("TEST_TMPDIR", "")
    _ = setenv("TEST_TMPDIR", "", True)
    var refused = Optional[IoError]()
    try:
        var made = Scratch.new("scratch-no-base")
        _ = made^
    except e:
        refused = Optional[IoError](e.copy())
    _ = setenv("TEST_TMPDIR", kept, True)
    assert_true(Bool(refused), "a scratch was made with no test directory")
    assert_equal(refused.value().kind, IoError.OTHER)
    assert_true("TEST_TMPDIR" in String(refused.value()), String(refused.value()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
