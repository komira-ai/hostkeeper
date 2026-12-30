# =============================================================================
# test_testing_assert_walk.mojo -- the picture of a directory the tests compare: a directory that is not there, a link, a FIFO and
# a nested file.
# =============================================================================
#
# The port of `snapshot` of crates/hostkeeper-daemon/tests/support/mod.rs, whose Rust tests use it on directories of files and
# directories alone. The Mojo `snapshot` and `snapshot_paths` have rules of their own the tests of the daemon lean on (a link
# is described and not followed, a directory is no entry of `snapshot`, a path that is neither file nor link nor directory is an
# entry of `snapshot_paths` only, a directory that is not there gives an empty picture), each a test here.
#
# Deviations from the Rust: none in what is asserted. Not covered by a test, and why: the paths of `testing_assert` that stop the
# test with `abort` (a name that is no service name, a directory that cannot be read, a path that vanishes between its listing and
# its look, a link or a file that cannot be read) end the process, and a Mojo test cannot observe that.
#
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_steps._sys import join, mkdir_p, mkfifo, symlink

from hostkeeper_daemon.testing_assert import snapshot, snapshot_paths
from hostkeeper_daemon.testing_mirror_push import assert_strs, put_file, strs
from hostkeeper_daemon_health.testing_scratch import Scratch


# Proves the picture of a directory that is not there is empty, as that of an empty one is: no entry, no path. Catches a picture
# that stops the test for a directory a test compares before the daemon made it.
def test_a_directory_that_is_not_there_is_an_empty_picture() raises:
    var scratch = Scratch.new("assert_walk_absent")
    assert_equal(len(snapshot(scratch.join("absent"))), 0)
    assert_equal(len(snapshot_paths(scratch.join("absent"))), 0)
    mkdir_p(scratch.join("empty"))
    assert_equal(len(snapshot(scratch.join("empty"))), 0)
    assert_equal(len(snapshot_paths(scratch.join("empty"))), 0)
    _ = scratch^


# Proves what the two pictures hold of a directory with a file, a link, a FIFO and a directory with a file: `snapshot` has an entry
# for the file (`<path>\n<contents>`), one for the link (`<path>\n-> <target>`, not followed) and one for the nested file, none for
# the FIFO or the directory; `snapshot_paths` has every path, in the order of a walk by byte order that visits a directory before
# what is below it. Catches a picture that follows a link, reads a FIFO (and so waits for a writer for good), or lists a directory
# as a file.
def test_a_link_a_fifo_and_a_nested_file_are_pictured_as_they_are() raises:
    var scratch = Scratch.new("assert_walk_kinds")
    var root = scratch.join("tree")
    put_file(join(root, "a.txt"), "A")
    symlink("a.txt", join(root, "b-link"))
    mkfifo(join(root, "c-fifo"), 0o600)
    put_file(join(root, "d/e.txt"), "E")
    assert_strs(snapshot(root), strs("a.txt\nA", "b-link\n-> a.txt", "d/e.txt\nE"), "the snapshot")
    assert_strs(snapshot_paths(root), strs("a.txt", "b-link", "c-fifo", "d", "d/e.txt"), "the paths")
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
