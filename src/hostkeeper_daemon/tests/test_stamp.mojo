# =============================================================================
# test_stamp.mojo -- the version stamp: the first 12 digits of a release commit after the version, nothing after it for a
# developer build, and a commit accepted only when it is 40 lowercase hex digits.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/stamp.rs, all six tests:
# a_release_build_prints_the_version_and_the_first_12_digits_of_the_commit, a_build_without_a_commit_prints_the_version_alone,
# a_commit_shorter_than_12_digits_is_printed_whole, only_40_lowercase_hex_digits_are_a_commit,
# a_build_input_is_absent_or_a_full_commit and the_binary_version_is_the_crate_version_and_the_build_commit.
#
# Not ported: none. The Rust `const { assert!(COMMIT_IS_VALID) }` is a run-time `commit_is_valid()` here, and the crate's version
# `env!("CARGO_PKG_VERSION")` is `stamp.VERSION`.
# =============================================================================

from hostkeeper_daemon.stamp import VERSION, commit_is_valid, is_commit, is_valid_input, release_commit, version, version_text
from std.testing import TestSuite, assert_equal, assert_false, assert_true

comptime COMMIT = "0123456789abcdef0123456789abcdef01234567"


def _some(text: String) -> Optional[String]:
    return Optional[String](text.copy())


# Proves the release stamp: a release build prints the version, `+`, and exactly the first 12 digits. Catches a stamp that carries
# the whole commit, or none of it.
def test_a_release_build_prints_the_version_and_the_first_12_digits_of_the_commit() raises:
    assert_equal(version_text("0.1.7", _some(String(COMMIT))), "0.1.7+0123456789ab")


# Proves a developer build prints the version alone: without a commit the text is the version. Catches a developer build that
# prints a `+` suffix.
def test_a_build_without_a_commit_prints_the_version_alone() raises:
    assert_equal(version_text("0.1.7", Optional[String]()), "0.1.7")


# Proves a short commit is printed whole: the text carries what there is. Catches a commit shorter than 12 digits being cut or
# failing.
def test_a_commit_shorter_than_12_digits_is_printed_whole() raises:
    assert_equal(version_text("0.1.7", _some("abc")), "0.1.7+abc")


# Proves only 40 lowercase hex digits are a commit: the full commit passes; one digit short, one too many, upper case, a
# character that is not a hex digit and the empty text do not. Catches a check that lets a malformed commit into a stamp.
def test_only_40_lowercase_hex_digits_are_a_commit() raises:
    var commit = String(COMMIT)
    assert_true(is_commit(commit))
    assert_false(is_commit(String(commit[byte=:39])))
    assert_false(is_commit(commit + "0"))
    assert_false(is_commit(commit.upper()))
    assert_false(is_commit("g" + String(commit[byte=1:])))
    assert_false(is_commit(""))


# Proves the input check of a build: no commit and a full commit are valid, a short one is not. Catches a build input that is
# rejected when absent, or accepted when malformed.
def test_a_build_input_is_absent_or_a_full_commit() raises:
    assert_true(is_valid_input(Optional[String]()))
    assert_true(is_valid_input(_some(String(COMMIT))))
    assert_false(is_valid_input(_some("abc")))


# Proves the `--version` text is built from the crate's version and the build's commit: it is `version_text` of both, and the
# build's commit passed the check. Catches `--version` text that is not built from this crate's version and build commit.
def test_the_binary_version_is_the_crate_version_and_the_build_commit() raises:
    assert_true(commit_is_valid())
    assert_equal(version(), version_text(String(VERSION), release_commit()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
