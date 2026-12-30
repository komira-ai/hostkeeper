# =============================================================================
# test_repository_push_hook.mojo -- the two tests of the repository sets that change the staging directory between its writing
# and the loader's judgement of it.
# =============================================================================
#
# The port of two tests of crates/hostkeeper-daemon/src/repository_push_tests.rs:
# a_keyring_that_is_not_the_one_judged_is_refused_and_the_live_directory_kept and
# a_staged_directory_the_loader_refuses_is_refused_and_the_live_directory_kept. The others are test_repository_push_a.mojo,
# _b.mojo and _c.mojo.
#
# LIBRARY GAP: both tests call `RepositoryPush.apply_with(set, edit)`, the Rust `apply_with` (an edit made to the staging
# directory after the files are written and before the loader reads them). `repository_push.mojo` has no `apply_with` (its
# header says so); these tests are written as the Rust asserts them against
#     def apply_with(mut self, set: PushedSet, edit: def (String) raises -> None) -> Applied
# where `edit` is given the staging directory's path, and `apply_set` is `apply_with` of an edit that does nothing. Until that
# method exists this file does not compile: leave it out of `test_srcs`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import join, read_file

from hostkeeper_daemon.repository_shared import Applied
from hostkeeper_daemon.testing_mirror_push import assert_strs, bytes_of, exists, put_file, strs
from hostkeeper_daemon.testing_mirror_push_rig import Rig, keyring, komira


# The edit of the first test: the keyring of the staged file is replaced by another valid keyring.
def _swap_keyring(staged: String) raises:
    var other = keyring(7).bytes.copy()
    put_file(join(staged, "komira.gpg"), String(unsafe_from_utf8=Span(other)))


# The edit of the second test: a file that is not a repository file is put in the staged directory.
def _stray_file(staged: String) raises:
    put_file(join(staged, "notes.txt"), "x")


# Proves a keyring that is not the one the rules judged is refused: the keyring of the staged file is changed, after it is
# written and before the loader reads it, to another valid keyring, and the entry's fingerprint is no longer in it.
# Catches a set whose keyring is taken from the staging directory without being judged again.
def test_a_keyring_that_is_not_the_one_judged_is_refused_and_the_live_directory_kept() raises:
    var rig = Rig.new("push_swapped_keyring")
    rig.push.apply(komira(1, 1))
    var applied = rig.push.apply_with(komira(2, 2), _swap_keyring)
    assert_equal(applied.kind, Applied.REFUSED, String(applied))
    assert_true("keyring" in applied.text, applied.text)
    assert_true(read_file(join(rig.live, "komira.gpg")) == keyring(1).bytes)
    assert_strs(rig.in_use(), strs("komira-stable", "komira-testing"))


# Proves the loader's refusal of the staged files (a file that is not a repository file) is a refusal that keeps the live
# directory, and the leftover staging directory is removed by the next set.
# Catches a refused staging directory that replaces the live one, or one that blocks the next set.
def test_a_staged_directory_the_loader_refuses_is_refused_and_the_live_directory_kept() raises:
    var rig = Rig.new("push_loader_refuses")
    rig.push.apply(komira(1, 1))
    var applied = rig.push.apply_with(komira(2, 2), _stray_file)
    assert_equal(applied.kind, Applied.REFUSED, String(applied))
    assert_true(read_file(join(rig.live, "komira.gpg")) == keyring(1).bytes)
    assert_true(exists(rig.staging()))
    assert_equal(rig.push.apply_set(komira(3, 3)), Applied.written())
    assert_false(exists(rig.staging()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
