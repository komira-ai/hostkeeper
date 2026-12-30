# =============================================================================
# test_terminate_signal.mojo -- the daemon's SIGTERM future: the four ways a `Terminated` is built and when each is set, and what
# `sigterm` logs when the signal cannot be taken.
# =============================================================================
#
# New in the Mojo port: crates/hostkeeper-daemon/src/terminate.rs has no test of its own (its code runs in the Rust test
# `serve_until`, which sends the process a real SIGTERM). Each test here asserts
# what the code does.
# Deviations from the Rust: the future is polled (`is_set`); the process-wide flag of komira is never cleared, so no test here
# sends the process a signal: the `PROCESS` kind is asserted to be built and not set, the signal itself is not delivered.
# Not ported: a delivered SIGTERM (it would end the test program or set a flag no later test can clear).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps.deadman import StopFlag
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_daemon.terminate import Terminated, sigterm, sigterm_taken


# Proves `never` is not set, and `already` is. Catches a `never` that ends the serve loop at once, or an `already` that waits.
def test_never_is_not_set_and_already_is() raises:
    assert_equal(Terminated.never().kind, Terminated.NEVER)
    assert_false(Terminated.never().is_set())
    assert_equal(Terminated.already().kind, Terminated.FLAG)
    assert_true(Terminated.already().is_set())


# Proves a `Terminated` over a flag is set when the flag is, for the flag the test still holds: unset before `request()`, set after.
# Catches a handle that copies the flag's value instead of sharing it, which would never end on the test's request.
def test_a_terminated_over_a_flag_is_set_once_the_flag_is() raises:
    var flag = StopFlag()
    var terminated = Terminated.flag(flag)
    assert_false(terminated.is_set())
    flag.request()
    assert_true(terminated.is_set())
    assert_true(terminated.copy().is_set())


# Proves `sigterm` takes the signal: the result is the process kind, it is not set while no SIGTERM has come, and nothing is
# logged. Catches a `sigterm` that logs the failure of an install that worked, or answers a set future at once.
def test_sigterm_is_taken_and_not_set_before_a_signal_comes() raises:
    var log = Notes()
    var taken = sigterm(AlertSink.into(log))
    assert_equal(taken.kind, Terminated.PROCESS)
    assert_false(taken.is_set())
    assert_equal(len(log.lines()), 0)


# Proves `sigterm_taken` with an install that worked is the process kind and logs nothing. Catches a swapped condition.
def test_an_install_that_worked_logs_nothing() raises:
    var log = Notes()
    var taken = sigterm_taken(True, AlertSink.into(log))
    assert_equal(taken.kind, Terminated.PROCESS)
    assert_equal(len(log.lines()), 0)


# Proves an install that failed logs the one error line, by exact text, and gives a future that is never set. Catches a daemon that
# goes on with no word that SIGTERM keeps its default action (no clean-shutdown marker), or one that treats the failure as a
# signal.
def test_an_install_that_failed_logs_the_error_and_is_never_set() raises:
    var log = Notes()
    var failed = sigterm_taken(False, AlertSink.into(log))
    assert_equal(failed.kind, Terminated.NEVER)
    assert_false(failed.is_set())
    var lines = log.lines()
    assert_equal(len(lines), 1)
    assert_equal(
        lines[0],
        "error: SIGTERM is not taken, so the daemon stops at it with no clean-shutdown marker: the signal handler could not be"
        " installed",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
