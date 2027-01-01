# =============================================================================
# test_tool_text.mojo -- the words the Mac's boot steps say of a tool that ended or did not run.
# =============================================================================
#
# The port of the `exit_failure`, `run` and Debug-of-an-exit-code texts of crates/hostkeeper-daemon/src/login_account.rs that the
# modules of this package share (the other texts of that file are the login account's, step H23).
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon_mac.testing import output
from hostkeeper_daemon_mac.tool_text import debug_code, did_not_run, ended_with, why_not_run
from hostkeeper_launchd.launchctl import LaunchctlError


# Proves an exit code is written as Rust's Debug writes an option: `Some(1)` and, for a run ended by a signal, `None`. Catches a
# signal-ended run reported as an exit code.
def test_the_exit_code_is_written_as_an_option() raises:
    assert_equal(debug_code(Optional[Int](1)), "Some(1)")
    assert_equal(debug_code(Optional[Int]()), "None")


# Proves the words of a tool that ended name its code and its trimmed error output. Catches an error output left untrimmed or
# dropped.
def test_a_tool_that_ended_says_its_code_and_its_error_output() raises:
    assert_equal(
        ended_with("host:", "pmset -g", output(Optional[Int](2), "", "  no such setting \n")),
        "host: pmset -g ended with Some(2): no such setting",
    )
    assert_equal(
        ended_with("host:", "pmset -g", output(Optional[Int](), "out", "")),
        "host: pmset -g ended with None: ",
    )


# Proves a tool that did not run says why: the words of its failed start, or its deadline in seconds. Catches a deadline reported
# as a start failure.
def test_a_tool_that_did_not_run_says_why() raises:
    assert_equal(why_not_run(LaunchctlError.spawn("pmset", "no such file"), 30), "no such file")
    assert_equal(why_not_run(LaunchctlError.timed_out("pmset"), 30), "killed at its deadline of 30 seconds")
    assert_equal(
        did_not_run("host:", "pmset -g", LaunchctlError.timed_out("pmset"), 5),
        "host: pmset -g did not run: killed at its deadline of 5 seconds",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
