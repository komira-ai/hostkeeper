# =============================================================================
# test_start_drop_retry.mojo -- a started daemon dropped without `end()` releases its lock, and the thread that retries hostkeeper's
# own `activate` is refused with a line in the log when it cannot start.
# =============================================================================
#
# Not a port of a Rust test: in Rust `drop(started)` is the one way a `Started` ends (ported in test_startup.mojo as
# `first^.end()`), and `thread::spawn` has no failing case, so the Rust crate has no test of either. In Mojo a `Started` can also be
# dropped by an early return, which `Started.__deinit__` ends the same way; and `NamedThread` refuses a name longer than 15 bytes,
# which `start_retry_thread` (the one function the start calls to make the thread, given its name) logs. Each test states what the
# code does.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import lstat

from hostkeeper_daemon.settings import LOCK_FILE
from hostkeeper_daemon.start import Started, start_retry_thread, startup
from hostkeeper_daemon.testing_assert import alerting, lines
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_orders import own_version
from hostkeeper_daemon.testing_ports import TestPorts
from hostkeeper_daemon.testing_rig import PlainRig


# The daemon of the rig, started.
def _start(rig: PlainRig) raises -> Started[TestPorts[NoHook]]:
    try:
        return startup(rig.settings(), rig.ports(), own_version())
    except e:
        raise Error(String(e))


# Proves a started daemon that is dropped, not ended, gives up the lock of its state directory: a second start on the same
# directory is not `Locked`, and the lock file is still there. Catches a drop that keeps the lock, which would stop every restart
# of a daemon whose start returned early.
def test_a_started_daemon_that_is_dropped_releases_its_lock() raises:
    var rig = PlainRig.new("start-dropped", NoHook())
    var first = _start(rig)
    assert_true(Bool(lstat(rig.state + "/" + LOCK_FILE)), "the first daemon holds its lock file")
    _ = first^
    var second = _start(rig)
    assert_true(Bool(lstat(rig.state + "/" + LOCK_FILE)), "the lock file is there")
    second^.end()
    _ = rig^


# Proves a retry thread whose name is longer than 15 bytes does not start and is logged as one line, as `hostkeeper daemon: ` and the
# thread's refusal, naming the thread; nothing else is logged. Catches a start that stops, or that says nothing, when the thread of
# the retry cannot be made.
def test_a_retry_thread_that_cannot_start_is_a_line_in_the_log() raises:
    var rig = StdHost.new("start-retry-refused")
    var pair = alerting(rig.daemon())
    start_retry_thread(pair[0].ctx, String("hk-test-over-long-thread"))
    var got = lines(pair[1])
    assert_equal(len(got), 1)
    assert_equal(
        got[0],
        String(
            "hostkeeper daemon: the retry of the activate of hostkeeper's own package could not start: "
            "NamedThread hk-test-over-long-thread: a thread name is at most 15 bytes, got 24"
        ),
    )
    assert_true(rig.state.byte_length() > 0, "the rig outlives the daemon: its scratch directory goes with its last use")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
