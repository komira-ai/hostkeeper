# =============================================================================
# test_serve_waiting.mojo -- how a served daemon waits: it looks at the two flags it waits for, pauses, looks again; a SIGTERM
# (the flag of a test) ends it after the shutdown marker is judged, and an exit for its own update ends it without.
# =============================================================================
#
# The port of the serving tests of crates/hostkeeper-daemon/tests/serve_health.rs, over `serve_paced`: the loops are started first,
# a SIGTERM judges the clean-shutdown marker before the loops stop, and an exit for the update never judges it
# (`FakeLoops` writes `start`, `judge` and `stop` in the order they were called). test_serves_nothing.mojo serves to the
# update's exit with the flag already set.
#
# Not ported: the Rust runs the wait on an async runtime and ends it from a task. Deviation: the pause between two looks is the
# parameter `Pause` of `serve_paced`, so the test's pause sets the flag the first time it is called, and the second look finds it: no
# clock, no thread, and no assertion of a time. The daemon's own pause, `SleepPause`, is called once, whose end is its whole result.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon.serve import Pause, SleepPause, serve_paced
from hostkeeper_daemon.start import Started, startup_notifying
from hostkeeper_daemon.terminate import Terminated
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_orders import own_version
from hostkeeper_daemon.testing_packages import FakeNotifier
from hostkeeper_daemon.testing_start import FakeLoops
from hostkeeper_steps.deadman import StopFlag
from hostkeeper_steps.fakes import Notes


# A pause that sets `flag` and writes `wait` to `calls` each time it is called. A handle: copies share the flag and the log.
struct _SetsFlag(Pause, Copyable, Movable):
    var flag: StopFlag
    var calls: Notes

    def __init__(out self, flag: StopFlag):
        self.flag = flag.copy()
        self.calls = Notes()

    def wait(self):
        self.calls.add("wait")
        self.flag.request()


def _started(rig: StdHost) raises -> Started[StdHost.Ports]:
    var notifier = FakeNotifier.new(Notes())
    return startup_notifying(rig.settings(), rig.ports(), own_version(), notifier)


# `lines` joined by a comma.
def _text(lines: List[String]) -> String:
    var out = String()
    for i in range(len(lines)):
        if i > 0:
            out += ","
        out += lines[i]
    return out^


# Proves a daemon whose flags are both unset at the first look pauses and looks again, and when the second look finds the SIGTERM it
# judges the shutdown marker once and then stops the loops: `start`, `judge`, `stop`, with one pause between the looks. Catches a
# wait that never looks again, or a SIGTERM that stops the loops before the marker is judged (the marker would then say the
# daemon was killed).
def test_a_look_that_finds_nothing_pauses_and_the_next_finds_the_sigterm() raises:
    var rig = StdHost.new("serve-waiting-pause")
    var flag = StopFlag()
    var pause = _SetsFlag(flag)
    var loops = FakeLoops()
    serve_paced(_started(rig), loops, Terminated.flag(flag), pause.copy())
    assert_equal(_text(pause.calls.lines()), "wait")
    assert_equal(_text(loops.order.lines()), "start,judge,stop")
    assert_equal(loops.judged[], 1)
    assert_equal(loops.stopped[], 1)
    assert_true(rig.rig.dir.path.byte_length() > 0)


# Proves a SIGTERM that is set at the first look ends the serving with no pause: the marker is judged, then the loops stop.
# Catches a wait that pauses before it looks.
def test_a_sigterm_set_at_the_first_look_ends_the_serving_without_a_pause() raises:
    var rig = StdHost.new("serve-waiting-set")
    var pause = _SetsFlag(StopFlag())
    var loops = FakeLoops()
    serve_paced(_started(rig), loops, Terminated.already(), pause.copy())
    assert_equal(len(pause.calls.lines()), 0)
    assert_equal(_text(loops.order.lines()), "start,judge,stop")
    assert_true(rig.rig.dir.path.byte_length() > 0)


# Proves an exit for the daemon's own update wins over a SIGTERM that is set too: the loops start and stop and the marker is never
# judged (the exit is a restart, not a shutdown). Catches a daemon that judges the marker at its own update, which would report
# every update as a shutdown.
def test_an_exit_for_the_update_never_judges_the_shutdown_marker() raises:
    var rig = StdHost.new("serve-waiting-restart")
    var started = _started(rig)
    var daemon = started.daemon_handle()
    daemon.ctx.restart.request()
    var pause = _SetsFlag(StopFlag())
    var loops = FakeLoops()
    serve_paced(started^, loops, Terminated.already(), pause.copy())
    assert_equal(len(pause.calls.lines()), 0)
    assert_equal(_text(loops.order.lines()), "start,stop")
    assert_equal(loops.judged[], 0)
    assert_true(rig.rig.dir.path.byte_length() > 0)


# Proves the pause of the daemon itself returns. Catches a pause that never ends, which would hang a daemon that waits for its
# flags.
def test_the_pause_of_the_daemon_returns() raises:
    SleepPause().wait()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
