# =============================================================================
# test_verbs_abort_faults.mojo -- `abort` where the step record or the runner fails: an update that is not under way, a record that
# cannot be read, a record that is gone, and the answer of an order whose abort left the update unfinished.
# =============================================================================
#
# The Rust crates/hostkeeper-daemon/tests/abort.rs (test_abort.mojo) runs the aborts of a running step and of one that could not be
# stopped, and the refusal of a service with nothing running; it has no test for a runner that finds no update to end, a record that
# cannot be read or written while the abort runs, or for `Reply::Running` that `run` answers for an update the abort left
# unfinished. These tests are written for the Mojo port (the coverage gate of the package).
#
# Not ported: none (nothing here is a port of a Rust test).
#
# Deviations from the Rust: the service's lock is held by the test itself (`take_for`, as a `clear_halt` holds it), so no order
# runs on a thread and no abort waits: each case raises before the abort would wait for the lock to be let go. The text of a store's
# refusal is compared with the text the same call gives when it is made directly (`RecordStore.load`, `RunError.from_record`).
# =============================================================================

from hostkeeper_hook import Verdict
from hostkeeper_steps._sys import join, write_private
from hostkeeper_steps.order import REASON_ABORTED, RunError
from hostkeeper_steps.record import RECORD_FILE, State
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon.locks import Holder
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Refused, Reply
from hostkeeper_daemon.testing_assert import halt_state, name, succeeded
from hostkeeper_daemon.testing_host import StdHost, TestDaemon
from hostkeeper_daemon.testing_selfupdate import record_of
from hostkeeper_daemon.verbs_abort import Aborted, close, current, reply_of


# `web` updated to 2.0.0 and finished, so its runner is made and its record is finished.
def _updated(rig: StdHost) raises -> TestDaemon:
    rig.add("web", "2.0.0")
    var daemon = rig.daemon()
    assert_equal(daemon.order(rig.update("web", "2.0.0", 1)), succeeded())
    return daemon^


# The refusal of the abort of `web`; an abort that is not refused is an error of the test.
def _refusal_of_abort(daemon: TestDaemon) raises -> Refused:
    try:
        _ = daemon.abort(name("web"))
    except e:
        return e.copy()
    raise Error("the abort of web was not refused")


# Corrupts the step record of `web`: it holds text that is no record.
def _corrupt(rig: StdHost) raises:
    write_private(join(join(rig.state, "web"), String(RECORD_FILE)), "{".as_bytes())


# The text of the error `RecordStore.load` gives for the record of `web`, which must be one that cannot be read.
def _load_error(daemon: TestDaemon) raises -> String:
    var text = String()
    try:
        _ = daemon.ctx.store(name("web")).load()
    except e:
        text = String(e)
    if text.byte_length() == 0:
        raise Error("the record was read")
    return text^


# Proves an abort that finds the service's lock held, and the runner with no update to end (its record is finished), is refused
# `nothing_running` and writes nothing. Catches an abort that waits for a lock whose order has no step, or ends a finished update.
def test_an_abort_of_a_runner_with_no_update_to_end_is_refused_nothing_running() raises:
    var rig = StdHost.new("abort-faults-nothing")
    var daemon = _updated(rig)
    var guard = daemon.ctx.locks.take_for(name("web"), Holder.clear_halt())
    var refused = _refusal_of_abort(daemon)
    guard^.release()
    assert_equal(refused, Refused(Refusal.NOTHING_RUNNING, "no step of web is running"))
    assert_equal(len(rig.launcher.stops()), 0, "nothing is stopped")


# Proves an abort whose runner cannot read the record is refused `store_failed` with the runner's text of it, and stops nothing.
# Catches a record that cannot be read taken for no update, which would answer `nothing_running` of an update that may be under way.
def test_an_abort_that_cannot_read_the_record_is_refused_store_failed() raises:
    var rig = StdHost.new("abort-faults-unreadable")
    var daemon = _updated(rig)
    _corrupt(rig)
    var text = String()
    try:
        _ = daemon.ctx.store(name("web")).load()
    except e:
        text = String(RunError.from_record(e))
    assert_true(text.byte_length() > 0, "the record does not read")
    var guard = daemon.ctx.locks.take_for(name("web"), Holder.clear_halt())
    var refused = _refusal_of_abort(daemon)
    guard^.release()
    assert_equal(refused, Refused(Refusal.STORE_FAILED, text))
    assert_equal(len(rig.launcher.stops()), 0, "nothing is stopped")


# Proves closing the record of an update whose record cannot be read is the refusal `store_failed` with the store's text, and the
# record of a service that has none is the refusal `store_failed` that the record is gone. Catches a record that is lost without a
# word, or an update closed over a record that could not be read.
def test_closing_a_record_that_cannot_be_read_or_is_gone_is_a_store_failure() raises:
    var rig = StdHost.new("abort-faults-close")
    var daemon = _updated(rig)
    var gone = Refused(Refusal.STORE_FAILED, "the step record of the aborted update is gone")
    var no_record = Optional[Refused]()
    try:
        _ = close(daemon.ctx, name("ghost"), String(REASON_ABORTED))
    except e:
        no_record = Optional[Refused](e.copy())
    assert_true(Bool(no_record), "a service with no record is refused")
    assert_equal(no_record.value(), gone)

    _corrupt(rig)
    var text = _load_error(daemon)
    var unreadable = Optional[Refused]()
    try:
        _ = close(daemon.ctx, name("web"), String(REASON_ABORTED))
    except e:
        unreadable = Optional[Refused](e.copy())
    assert_true(Bool(unreadable), "an unreadable record is refused")
    assert_equal(unreadable.value(), Refused(Refusal.STORE_FAILED, text))
    # The rig's scratch directory goes with the rig, after its last use: the record must be there when it is read.
    assert_equal(len(rig.launcher.stops()), 0, "nothing is stopped")


# Proves the record a running or unstopped update has is the refusal `store_failed` with the store's text when it cannot be read,
# and the one that the record is gone when the service has none. Catches an unreadable record taken for the current one.
def test_the_current_record_that_cannot_be_read_or_is_gone_is_a_store_failure() raises:
    var rig = StdHost.new("abort-faults-current")
    var daemon = _updated(rig)
    var no_record = Optional[Refused]()
    try:
        _ = current(daemon.ctx, name("ghost"))
    except e:
        no_record = Optional[Refused](e.copy())
    assert_true(Bool(no_record), "a service with no record is refused")
    assert_equal(
        no_record.value(), Refused(Refusal.STORE_FAILED, "the step record of the aborted update is gone")
    )

    _corrupt(rig)
    var text = _load_error(daemon)
    var unreadable = Optional[Refused]()
    try:
        _ = current(daemon.ctx, name("web"))
    except e:
        unreadable = Optional[Refused](e.copy())
    assert_true(Bool(unreadable), "an unreadable record is refused")
    assert_equal(unreadable.value(), Refused(Refusal.STORE_FAILED, text))
    # The rig's scratch directory goes with the rig, after its last use: the record must be there when it is read.
    assert_equal(len(rig.launcher.stops()), 0, "nothing is stopped")


# Proves the answer of an order whose abort ended with the update's record finished is that record's verdict and reason, not marked
# resent, and with the record not finished (the runner stopped for another reason before it looked again) is `Running`, so that a
# second abort ends it. Catches an abort of an update still under way answered with a verdict it does not have.
def test_the_answer_of_an_abort_is_the_verdict_or_running_for_an_unfinished_update() raises:
    var halted = Aborted(Optional[String]("updater-web-prepare-1"), record_of("web", halt_state(String(REASON_ABORTED))))
    assert_equal(
        reply_of(halted),
        Reply.finished(Verdict.halt(), Optional[String](String(REASON_ABORTED)), False),
    )
    var under_way = Aborted(
        Optional[String](), record_of("web", State.done(Optional[Int32](Int32(0)), Optional[String]()))
    )
    assert_equal(reply_of(under_way), Reply.running())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
