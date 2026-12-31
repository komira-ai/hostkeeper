# =============================================================================
# test_stamp_commit_of.mojo -- the commit a build is given as the text of its build input: none for an empty one, the commit
# otherwise, and what the stamp makes of it.
# =============================================================================
#
# No Rust test: `release_commit()` is the one function the Rust build reads `option_env!("RELEASE_COMMIT")` through, and its
# `RELEASE_COMMIT` is empty in this build (step H24 injects it), so the arm of a given commit has no test of its own there. These
# tests assert what `commit_of`, the function `release_commit()` is made of, does, and the version the stamp prints from its answer.
#
# Not ported: none. The ported tests of the stamp are in test_stamp.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.stamp import RELEASE_COMMIT, commit_of, is_valid_input, release_commit, version_text

comptime COMMIT = "0123456789abcdef0123456789abcdef01234567"


# Proves an empty build input is no commit: `commit_of("")` is none, and the build of this package, whose `RELEASE_COMMIT` is
# empty, answers none from `release_commit()` too. Catches an empty commit read as a commit of no digits, which would print
# `0.1.0+` after the version.
def test_an_empty_build_input_is_no_commit() raises:
    assert_false(Bool(commit_of("")))
    assert_equal(String(RELEASE_COMMIT), "")
    assert_false(Bool(release_commit()))


# Proves a commit given as text is the commit: `commit_of` answers it as it is, the stamp prints the first 12 digits after the
# version, and the build input is acceptable. Catches a given commit that is dropped or changed on the way to the stamp.
def test_a_given_commit_is_kept_whole_and_stamped_by_its_first_12_digits() raises:
    var found = commit_of(COMMIT)
    assert_true(Bool(found))
    assert_equal(found.value(), String(COMMIT))
    assert_equal(version_text("0.1.7", found), "0.1.7+0123456789ab")
    assert_true(is_valid_input(found))


# Proves a text that is no full commit is still carried, and refused by the acceptance check: `commit_of("abc")` is that text and
# `is_valid_input` of it is false. Catches `commit_of` judging the commit (the check is `is_valid_input`'s alone).
def test_a_short_input_is_carried_and_refused_by_the_check() raises:
    var found = commit_of("abc")
    assert_true(Bool(found))
    assert_equal(found.value(), "abc")
    assert_false(is_valid_input(found))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
