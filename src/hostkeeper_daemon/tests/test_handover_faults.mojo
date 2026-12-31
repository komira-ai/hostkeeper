# =============================================================================
# test_handover_faults.mojo -- the hand-over where the record cannot be written, and the names `Handed` writes.
# =============================================================================
#
# The Rust crates/hostkeeper-daemon/tests/handover.rs (test_handover.mojo) runs the hand-over that execs, the one that falls back,
# the busy state directory and the lock and the record that cannot be read; `Handed` is `#[derive(Debug)]` there, which the port
# writes by hand (`Handed.write_to`), and the Rust has no test for a record that cannot be written when the count is raised, or when
# the exec returned. These tests are written for the Mojo port (the coverage gate of the package).
#
# Not ported: none (nothing here is a port of a Rust test).
#
# Deviations from the Rust: a record that cannot be written is the record's directory with the write bit taken (mode 0500), which a
# test that is not root cannot write a file into; the test restores the mode (0700) before it asserts, so that its scratch directory
# goes. The exec of the second test is an exec that takes that bit away and returns an error, as an exec that came back after a
# state change would; it runs nothing.
# =============================================================================

from hostkeeper_steps._sys import IoError, chmod
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.layout import SelfUpdateError
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_daemon.handover import Exec, HandOverError, Handed, at_daemon_start, hand_over
from hostkeeper_daemon.state_lock import try_hold
from hostkeeper_daemon.testing_selfupdate import NEW, OLD, SelfRig, awaiting


# An exec that runs nothing: it notes the binary it was given, takes the write bit from the directory `close` when it has one, and
# returns an error, as an exec that could not be made returns.
struct _Exec(Exec, Copyable, Movable):
    var close: String
    var calls: Notes

    def __init__(out self, close: String):
        self.close = close.copy()
        self.calls = Notes()

    def exec(self, binary: String) -> IoError:
        self.calls.add(binary)
        if self.close.byte_length() > 0:
            try:
                chmod(self.close, 0o500)
            except:
                pass
        return IoError.other("the fake exec runs nothing")


# A host of `OLD` that an update to `NEW` handed over to: `NEW` staged as `versions/0.2.0`, `next` naming it, `current` still `OLD`,
# and the record waiting for `NEW` with `next` and a start count of 0.
def _handed_over(name: String) raises -> SelfRig:
    var s = SelfRig.new(name)
    assert_true(s.daemon().order(s.order(NEW, 1)) == awaiting(False))
    var rec = s.rig.record("hostkeeper")
    assert_true(Bool(rec.progress.awaiting_restart), msg="the wait")
    assert_true(Bool(rec.progress.awaiting_restart.value().starts), msg="the count")
    assert_equal(rec.progress.awaiting_restart.value().starts.value(), UInt32(0))
    return s^


# Proves each answer of the hand-over is written as Rust's `Debug` writes it. Catches a name that is another answer's, which the
# start's log would say.
def test_each_answer_of_the_hand_over_is_written_by_its_name() raises:
    assert_equal(String(Handed.not_pending()), "NotPending")
    assert_equal(String(Handed.settles()), "Settles")
    assert_equal(String(Handed.busy()), "Busy")
    assert_equal(String(Handed.fell_back()), "FellBack")
    assert_equal(String(Handed.exec_failed("/bin/x", "boom")), 'ExecFailed { binary: "/bin/x", error: "boom" }')


# Proves a hand-over whose record cannot be written when the count is raised is an error of the record, nothing is exec'd, the state
# directory's lock is let go, and the start that goes on says so in one line that carries the error's text and answers `NotPending`.
# Catches an exec made with the count not durable, a lock kept after the error, or a start stopped by it.
def test_a_record_that_cannot_be_written_for_the_count_is_an_error_and_no_exec() raises:
    var s = _handed_over("ho-faults-count")
    var exec = _Exec("")
    var dir = s.hk_state()
    chmod(dir, 0o500)
    var error = Optional[HandOverError]()
    try:
        _ = hand_over(s.rig.state, String(OLD), exec.copy())
    except e:
        error = Optional[HandOverError](e.copy())
    var log = Notes()
    var handed = at_daemon_start(s.rig.state, String(OLD), exec.copy(), AlertSink.into(log))
    chmod(dir, 0o700)
    assert_true(Bool(error), "the hand-over is an error")
    assert_equal(error.value().kind, HandOverError.SELF_UPDATE)
    assert_equal(error.value().self_update.kind, SelfUpdateError.RECORD)
    assert_equal(len(exec.calls.lines()), 0, "nothing is exec'd")
    assert_true(handed == Handed.not_pending(), String(handed))
    var said = log.lines()
    assert_equal(len(said), 1)
    assert_equal(said[0], "hostkeeper daemon: the hand-over of the update was not read: " + String(error.value()))
    var again = try_hold(s.rig.state)
    assert_true(Bool(again), msg="the lock is let go")
    again.take().release()
    _ = s^


# Proves an exec that returned, after which the update cannot be settled (the record's directory is closed to writing), is an error
# of the hand-over, naming the settlement's failure; the binary was exec'd once and the lock is let go. Catches an exec that came back
# whose failure is not said, which would leave the hand-over waiting.
def test_a_settlement_after_an_exec_that_returned_is_an_error_when_it_cannot_be_written() raises:
    var s = _handed_over("ho-faults-settle")
    var exec = _Exec(s.hk_state())
    var error = Optional[HandOverError]()
    try:
        _ = hand_over(s.rig.state, String(OLD), exec.copy())
    except e:
        error = Optional[HandOverError](e.copy())
    chmod(s.hk_state(), 0o700)
    assert_true(Bool(error), "the hand-over is an error")
    assert_equal(error.value().kind, HandOverError.SELF_UPDATE)
    var calls = exec.calls.lines()
    assert_equal(len(calls), 1)
    assert_equal(calls[0], s.layout().version_path(String(NEW)))
    assert_false(Bool(s.rig.record("hostkeeper").state.is_finished()), "the update is still waiting")
    var again = try_hold(s.rig.state)
    assert_true(Bool(again), msg="the lock is let go")
    again.take().release()
    _ = s^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
