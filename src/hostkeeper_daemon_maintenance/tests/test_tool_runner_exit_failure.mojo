# =============================================================================
# test_tool_runner_exit_failure.mojo -- what a tool that did not exit 0 said: the text of `exit_failure`, with the first line of its
# standard error or without it.
# =============================================================================
#
# The port of `exit_failure` of crates/hostkeeper-daemon/src/tool_runner.rs (`LaunchctlFailure` of the Rust launchctl port). The
# Rust tests read it through the steps that use it (ported in test_apt_packages.mojo); these tests call it on its own, for the cases
# those do not: the exit code alone, when the tool wrote nothing or the caller asks for no standard error.
#
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon_maintenance.tool_runner import ToolOutput, exit_failure


# Proves the text of a failed tool is its name and exit code alone when it wrote nothing to standard error: no colon, no detail.
# Catches a text that ends in `: ` with nothing after it.
def test_a_tool_that_wrote_nothing_is_named_with_its_exit_code_alone() raises:
    assert_equal(exit_failure("apt-get install", ToolOutput.exit(100, ""), True), "apt-get install failed with exit code 100")


# Proves the standard error stays out of the text when the caller asks for none (a step whose arguments name an account): the
# tool's own words are not in it. Catches a message that leaks what the tool wrote.
def test_the_standard_error_is_left_out_when_the_caller_asks_for_none() raises:
    var text = exit_failure("dscl . -create", ToolOutput.exit(14, "secret-account: not allowed\nmore"), False)
    assert_equal(text, "dscl . -create failed with exit code 14")


# Proves the first line of the standard error follows the exit code when it is asked for, trimmed, and only the first line; and
# that a tool ended by a signal says so, whatever the caller asked. Catches a text with every line, or one that reports a signal
# as an exit code.
def test_the_first_line_of_the_standard_error_follows_the_code_when_asked_for() raises:
    assert_equal(
        exit_failure("dpkg-query -W", ToolOutput.exit(2, "  no packages found  \nsecond line"), True),
        "dpkg-query -W failed with exit code 2: no packages found",
    )
    assert_equal(exit_failure("dpkg-query -W", ToolOutput.signaled(), True), "dpkg-query -W was ended by a signal")
    assert_equal(exit_failure("dpkg-query -W", ToolOutput.signaled(), False), "dpkg-query -W was ended by a signal")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
