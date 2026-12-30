# =============================================================================
# test_repository_push_edges.mojo -- two edges of applying a repository set: the live directory already holds the set's files but one
# cannot be read, and the edit made to the staging directory fails.
# =============================================================================
#
# The port of the two paths of `apply_set` of crates/hostkeeper-daemon/src/repository_push.rs that repository_push_tests.rs does
# not run: `adoptable` answering none when a file of the live directory cannot be read (the loader would never see it), and the
# `Fault::Io` of a failing `edit` (a seam of the tests, `apply_with`). The tests of the rest are test_repository_push_a.mojo to
# _c.mojo and test_repository_push_hook.mojo.
#
# Not ported: nothing. The unreadable file is a real one at mode 0000, so no test needs root.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import chmod, join, read_file

from hostkeeper_daemon.repository_shared import Applied
from hostkeeper_daemon.testing_mirror_push import exists
from hostkeeper_daemon.testing_mirror_push_rig import Rig, keyring, komira


def _refused_edit(staged: String) raises:
    """An edit of the staging directory that fails."""
    raise Error("the edit was refused")


# Proves a live directory that holds exactly the set's files is not adopted when one of them cannot be read: the same set applied
# again is written afresh (`Written`, not `Adopted`), and the live directory then holds the set's keyring, readable. Catches a set
# adopted over a file nobody can check, which would leave the loader's view of the host unproven.
def test_a_live_file_that_cannot_be_read_is_written_again_and_not_adopted() raises:
    var rig = Rig.new("push_unreadable_live")
    assert_equal(rig.push.apply_set(komira(1, 1)), Applied.written())
    chmod(join(rig.live, "komira.gpg"), 0o000)
    assert_equal(rig.push.apply_set(komira(1, 1)), Applied.written())
    assert_true(read_file(join(rig.live, "komira.gpg")) == keyring(1).bytes)
    assert_equal(rig.push.apply_set(komira(1, 1)), Applied.adopted())


# Proves an edit of the staging directory that fails fails the set with the edit's own text and changes nothing live: the set is
# `Failed`, the live directory is not made, and the staging directory is left for the next set to remove. Catches an edit error that
# is dropped, so a half-edited directory is judged, or one that replaces the live directory.
def test_an_edit_that_fails_fails_the_set_and_leaves_the_live_directory() raises:
    var rig = Rig.new("push_edit_fails")
    var applied = rig.push.apply_with(komira(1, 1), _refused_edit)
    assert_equal(applied, Applied.failed("the edit was refused"))
    assert_false(exists(rig.live), "no live directory")
    assert_true(exists(rig.staging()), "the staging directory stays")
    assert_equal(rig.push.apply_set(komira(1, 1)), Applied.written())
    assert_false(exists(rig.staging()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
