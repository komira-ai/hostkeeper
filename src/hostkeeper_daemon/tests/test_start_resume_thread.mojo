# =============================================================================
# test_start_resume_thread.mojo -- the thread that resumes the maintenance turn at the daemon's start
# (`hostkeeper_daemon.start.start_resume_thread`).
# =============================================================================
#
# New in the Mojo port (the Rust `thread::spawn` cannot fail to name a thread):
#   * test_a_thread_name_past_fifteen_bytes_is_logged_and_gives_no_thread: the thread cannot start, so there is none and the log
#     says `the resume of the maintenance turn could not start: <why>`. Catches a thread that cannot start taking the daemon's start
#     down or failing silently.
#   * test_a_thread_name_of_fifteen_bytes_starts: the longest name the OS takes starts a thread and logs nothing. Catches a bound
#     one byte short.
#   * test_a_second_join_of_the_resume_gives_none: a start with no turn to resume joins to none, and a second join is none too.
#     Catches a join that answers twice for one thread.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.start import start_resume_thread, startup
from hostkeeper_daemon.testing_assert import alerting, lines
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_maintain import assert_nothing_driven
from hostkeeper_daemon.testing_orders import own_version
from hostkeeper_daemon.testing_rig import PlainRig


# Proves a name of 16 bytes gives no thread and one log line starting `hostkeeper daemon: the resume of the maintenance turn could
# not start: `.
def test_a_thread_name_past_fifteen_bytes_is_logged_and_gives_no_thread() raises:
    var rig = PlainRig.new("resume-thread-long", NoHook())
    var made = alerting(rig.daemon())
    var daemon = made[0].copy()
    var log = made[1].copy()
    var thread = start_resume_thread(daemon.ctx, String("0123456789abcdef"))
    assert_false(Bool(thread), "no thread for a name the OS refuses")
    var said = lines(log)
    assert_equal(len(said), 1)
    assert_true(
        said[0].startswith("hostkeeper daemon: the resume of the maintenance turn could not start: "), said[0]
    )
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a name of 15 bytes starts a thread and logs nothing.
def test_a_thread_name_of_fifteen_bytes_starts() raises:
    var rig = PlainRig.new("resume-thread-fifteen", NoHook())
    var made = alerting(rig.daemon())
    var daemon = made[0].copy()
    var log = made[1].copy()
    var thread = start_resume_thread(daemon.ctx, String("0123456789abcde"))
    assert_true(Bool(thread), "a thread for a name of 15 bytes")
    assert_equal(len(lines(log)), 0)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a start with no turn to resume joins to none, and a second join is none too.
def test_a_second_join_of_the_resume_gives_none() raises:
    var rig = PlainRig.new("resume-thread-join", NoHook())
    var started = startup(rig.settings(), rig.ports(), own_version())
    assert_nothing_driven(started.join_maintenance(), "the first join")
    assert_nothing_driven(started.join_maintenance(), "the second join")
    started^.end()
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
