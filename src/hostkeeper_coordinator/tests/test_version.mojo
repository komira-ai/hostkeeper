# =============================================================================
# test_version.mojo -- the version text the program prints: `hostkeeper-coordinator X.Y.Z+<12 hex | unknown>`.
# =============================================================================
#
# Ports `the_version_names_the_commit_it_was_built_from` of crates/hostkeeper-coordinator/tests/config.rs and the stamp rules of
# crates/hostkeeper-coordinator/src/stamp.rs (`short_commit`): a commit of 40 lowercase hex digits is printed by its first 12.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from cli_flags import CliError, CliErrorKind

from hostkeeper_coordinator.flags import program
from hostkeeper_coordinator.version import COMMIT, PROGRAM, VERSION, short_commit, version_line, version_text

comptime FULL = "0123456789abcdef0123456789abcdef01234567"


# Proves: a commit of 40 lowercase hex digits is printed by its first 12, after the version and a `+`. Catches: a stamp that prints the
# whole commit or cuts it at another width.
def test_a_full_commit_is_printed_by_its_first_twelve_digits() raises:
    assert_equal(version_text("1.2.3", FULL), "1.2.3+0123456789ab")
    assert_equal(short_commit(FULL), "0123456789ab")


# Proves: no commit is `unknown`, and so is any text that is not a commit: uppercase hex, a short or a long text, a non-hex digit.
# Catches: a stamp that prints whatever text the build was given.
def test_no_commit_and_a_malformed_one_are_unknown() raises:
    assert_equal(version_text("1.2.3", ""), "1.2.3+unknown")
    assert_equal(short_commit("0123456789ABCDEF0123456789ABCDEF01234567"), "unknown")
    assert_equal(short_commit("0123456789abcdef0123456789abcdef0123456"), "unknown")
    assert_equal(short_commit("0123456789abcdef0123456789abcdef012345678"), "unknown")
    assert_equal(short_commit("0123456789abcdef0123456789abcdef0123456g"), "unknown")
    assert_equal(short_commit("abc"), "unknown")


# Proves: a commit already cut to 12 lowercase hex digits (what a checkout's stamp is) is printed as it is. Catches: a checkout's stamp
# turned into `unknown`.
def test_a_twelve_digit_commit_is_printed_as_it_is() raises:
    assert_equal(short_commit("0123456789ab"), "0123456789ab")
    assert_equal(version_text("0.1.0", "0123456789ab"), "0.1.0+0123456789ab")
    assert_equal(short_commit("0123456789AB"), "unknown")


# Proves: `--version` is `hostkeeper-coordinator <package version>+<12 hex digits of the commit, or unknown>` and nothing else, and the
# text the parser prints for it is that line and a line end. Catches: a version line that names no commit, or one the parser does not
# print.
def test_the_version_line_names_the_program_the_version_and_the_commit() raises:
    var line = version_line()
    var prefix = String(PROGRAM, " ", VERSION, "+")
    assert_true(line.startswith(prefix), line)
    var stamp = String(line[byte = prefix.byte_length() :])
    var hex = stamp.byte_length() == 12
    for b in stamp.as_bytes():
        if not ((b >= 48 and b <= 57) or (b >= 97 and b <= 102)):
            hex = False
    assert_true(hex or stamp == "unknown", stamp)
    assert_equal(stamp, short_commit(String(COMMIT)))

    var args: List[String] = ["--version"]
    var refused = CliError(CliErrorKind.MISUSE, String(), String(), 1)
    try:
        _ = program().parse(args)
    except e:
        refused = e^
    assert_true(refused.kind == CliErrorKind.VERSION)
    assert_equal(refused.exit_status, 0)
    assert_true(refused.to_stdout())
    assert_equal(refused.text, line + "\n")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
