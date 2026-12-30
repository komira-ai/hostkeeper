# =============================================================================
# test_runs.mojo -- what the daemon keeps of maintenance turns while it runs: the one sequencer's hold, the drain deadline's clock,
# the crash seam, and where a run of the sequencer stopped (`Driven`).
# =============================================================================
#
# The port of the `MaintenanceRuns` rows of crates/hostkeeper-daemon/tests/maintain_orders.rs (a resend while the turn runs, another
# order while a turn runs) and of the crash seam of maintain_resume.rs, below the daemon: no rig, no launcher. The hold is taken and
# let go by hand (`RunHold.release`): Mojo ends a value at its last use.
#
# Tests:
#   * test_a_second_hold_is_refused_with_the_holders_order_id -- while one turn holds the host a second `hold` raises
#     `SequencerBusy` carrying the first turn's order id, `holder` names it, and the refusal's text is that id. Catches two sequencers on
#     one host, and a refusal that does not say who holds it (the daemon's `busy` detail names the order).
#   * test_a_released_hold_lets_the_next_turn_in -- after `release` the host is free: `holder` is none and the next order takes it.
#     Catches a hold never let go, which would refuse every later order.
#   * test_a_copy_of_the_runs_shares_the_hold -- a copy of `MaintenanceRuns` (as the daemon's copied context holds) sees the hold of
#     the original, and a hold released through a hold made by the copy frees the original. Catches a copy that holds the host a
#     second time.
#   * test_a_store_made_per_run_counts_that_runs_writes_under_the_crash_gate -- with a gate that stops at the second write, each store
#     `store` makes stops at its own second write, and the gate set on one copy reaches the other; with a counting gate the writes of
#     every store are seen. Catches a write count shared between runs (a later run stopped at its first write), a gate that reaches no
#     store, and a store with no gate once none was set.
#   * test_the_unix_clock_set_is_the_one_read -- `unix_secs` reads the source given, `set_unix_clock` replaces it for every copy, and
#     a manual source moved by its owner is read as moved. Catches a drain deadline told in a clock other than the one set.
#   * test_params_path_joins_the_file_name -- `params_path` is the directory and `maintain-params.json`, and the two constants have
#     their words. Catches a params file written where the hook does not look.
#   * test_the_refusals_kept_are_shared_by_every_copy -- a refusal noted through one copy is read through another. Catches a report
#     that does not carry the refusal of the verb.
#   * test_driven_says_where_a_run_stopped -- the three kinds of `Driven` compare by value and say `Ended(Done)`,
#     `Ended(Halted("..."))`, `Waiting(linux)` and `Stopped("...")`. Catches a stop compared equal to an end, or a kind written as its
#     number.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_steps._sys import join, mkdir_p
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.maintenance_machine import Ending
from hostkeeper_steps.maintenance_record import Kind, MAINTENANCE_DIR
from hostkeeper_steps.maintenance_rig import kinds_of, record
from hostkeeper_steps.record import CrashPoint
from hostkeeper_steps.record_store import CrashGate

from hostkeeper_daemon_maintenance.run_state import RefusalText
from hostkeeper_daemon_maintenance.runs import (
    ALERT_MAINTENANCE_STOPPED,
    Driven,
    MaintenanceRuns,
    PARAMS_FILE,
    SequencerBusy,
    params_path,
)
from hostkeeper_daemon_maintenance.unix_source import UnixSource


def _holder(runs: MaintenanceRuns) -> String:
    var held = runs.holder()
    if held:
        return held.value().copy()
    return String("(none)")


def _refused_by(runs: MaintenanceRuns, order_id: String) -> String:
    """The order id that refused `order_id` the host, or `(taken)` when it was free (and is free again)."""
    try:
        var hold = runs.hold(order_id)
        hold^.release()
        return String("(taken)")
    except busy:
        return busy.holder.copy()


def test_a_second_hold_is_refused_with_the_holders_order_id() raises:
    var runs = MaintenanceRuns(UnixSource.manual(1000))
    assert_equal(_holder(runs), "(none)")
    var first = runs.hold("order-1")
    assert_equal(_holder(runs), "order-1")
    assert_equal(_refused_by(runs, "order-2"), "order-1")
    assert_equal(_refused_by(runs, "order-1"), "order-1")
    var refusal = SequencerBusy("order-1")
    assert_equal(String(refusal), "order-1")
    assert_true(refusal == SequencerBusy("order-1"))
    assert_true(refusal != SequencerBusy("order-2"))
    assert_equal(_holder(runs), "order-1")
    first^.release()


def test_a_released_hold_lets_the_next_turn_in() raises:
    var runs = MaintenanceRuns(UnixSource.manual(1000))
    var first = runs.hold("order-1")
    first^.release()
    assert_equal(_holder(runs), "(none)")
    var second = runs.hold("order-2")
    assert_equal(_holder(runs), "order-2")
    assert_equal(_refused_by(runs, "order-1"), "order-2")
    second^.release()
    assert_equal(_refused_by(runs, "order-1"), "(taken)")


def test_a_copy_of_the_runs_shares_the_hold() raises:
    var runs = MaintenanceRuns(UnixSource.manual(1000))
    var copy = runs.copy()
    var first = runs.hold("order-1")
    assert_equal(_holder(copy), "order-1")
    assert_equal(_refused_by(copy, "order-2"), "order-1")
    first^.release()
    assert_equal(_holder(copy), "(none)")
    var second = copy.hold("order-2")
    assert_equal(_holder(runs), "order-2")
    assert_equal(_refused_by(runs, "order-3"), "order-2")
    second^.release()
    assert_equal(_holder(runs), "(none)")


def _base(name: String) raises -> String:
    """A scratch directory with a state directory below it and the record's directory beside that, made; the scratch directory."""
    var base = scratch(test_tmpdir(), "dm_runs_" + name)
    mkdir_p(join(base, "state"))
    mkdir_p(join(base, MAINTENANCE_DIR))
    return base^


def test_a_store_made_per_run_counts_that_runs_writes_under_the_crash_gate() raises:
    var base = _base("gate")
    var state = join(base, "state")
    var runs = MaintenanceRuns(UnixSource.manual(1000))
    var turn = record(kinds_of(Kind.linux()), List[String]())

    # No gate: every write goes through.
    var free = runs.store(state)
    free.save(turn)
    free.save(turn)
    free.save(turn)

    # A gate that stops at the second write of a store: each store of the run stops at its own second write.
    var copy = runs.copy()
    copy.set_crash_gate(CrashGate.at([CrashPoint.before_write(2)]))
    var first = runs.store(state)
    first.save(turn)
    var stopped = String()
    try:
        first.save(turn)
    except e:
        stopped = String(e)
    assert_equal(stopped, "stopped at BeforeWrite(2)")
    var second = runs.store(state)
    second.save(turn)
    var again = String()
    try:
        second.save(turn)
    except e:
        again = String(e)
    assert_equal(again, "stopped at BeforeWrite(2)")
    assert_equal(second.dir(), join(base, MAINTENANCE_DIR))

    # A gate that only counts sees the writes of every store.
    var counting = CrashGate.never()
    runs.set_crash_gate(counting)
    var one = runs.store(state)
    one.save(turn)
    one.save(turn)
    var two = runs.store(state)
    two.save(turn)
    assert_equal(counting.before_writes(), 3)


def test_the_unix_clock_set_is_the_one_read() raises:
    var source = UnixSource.manual(1000)
    var runs = MaintenanceRuns(source)
    assert_equal(runs.unix_secs(), UInt64(1000))
    assert_equal(runs.unix().unix_secs(), UInt64(1000))
    source.advance(7)
    assert_equal(runs.unix_secs(), UInt64(1007))

    var copy = runs.copy()
    runs.set_unix_clock(UnixSource.manual(5000))
    assert_equal(runs.unix_secs(), UInt64(5000))
    assert_equal(copy.unix_secs(), UInt64(5000))
    assert_equal(source.unix_secs(), UInt64(1007))

    copy.set_unix_clock(UnixSource.manual(UInt64.MAX))
    assert_equal(runs.unix_secs(), UInt64.MAX)


def test_params_path_joins_the_file_name() raises:
    assert_equal(String(PARAMS_FILE), "maintain-params.json")
    assert_equal(String(ALERT_MAINTENANCE_STOPPED), "maintenance_stopped")
    assert_equal(params_path("/state/maintenance"), "/state/maintenance/maintain-params.json")
    assert_equal(params_path("run"), "run/maintain-params.json")


def test_the_refusals_kept_are_shared_by_every_copy() raises:
    var runs = MaintenanceRuns(UnixSource.manual(1000))
    var copy = runs.copy()
    assert_false(Bool(copy.refusals().last()))
    runs.refusals().answered("run-1", "order-1", 2, Optional[RefusalText](RefusalText("busy", "a turn runs")))
    var kept = copy.refusals().last()
    assert_true(Bool(kept))
    assert_equal(kept.value().refusal, "busy")
    assert_equal(kept.value().order_try, UInt64(2))
    copy.refusals().answered("run-1", "order-1", 3, Optional[RefusalText]())
    assert_false(Bool(runs.refusals().last()))


def test_driven_says_where_a_run_stopped() raises:
    var done = Driven.ended(Ending.done())
    var halted = Driven.ended(Ending.halted("apply linux: exit 1"))
    var waiting = Driven.waiting(Kind.linux())
    var stopped = Driven.stopped("maintenance run run-1: stopped at BeforeWrite(3)")
    assert_equal(String(done), "Ended(Done)")
    assert_equal(String(halted), 'Ended(Halted("apply linux: exit 1"))')
    assert_equal(String(Driven.ended(Ending.deferred("stage: exit 75"))), 'Ended(Deferred("stage: exit 75"))')
    assert_equal(String(waiting), "Waiting(linux)")
    assert_equal(String(Driven.waiting(Kind.reboot())), "Waiting(reboot)")
    assert_equal(String(stopped), 'Stopped("maintenance run run-1: stopped at BeforeWrite(3)")')

    assert_true(done == Driven.ended(Ending.done()))
    assert_true(halted == Driven.ended(Ending.halted("apply linux: exit 1")))
    assert_true(waiting == Driven.waiting(Kind.linux()))
    assert_true(stopped == Driven.stopped("maintenance run run-1: stopped at BeforeWrite(3)"))
    assert_true(done != halted)
    assert_true(halted != Driven.ended(Ending.halted("check: exit 1")))
    assert_true(halted != Driven.ended(Ending.deferred("apply linux: exit 1")))
    assert_true(waiting != Driven.waiting(Kind.macos()))
    assert_true(stopped != Driven.stopped("another"))
    assert_true(done != waiting)
    assert_true(waiting != stopped)
    assert_true(stopped != done)
    assert_equal(done.kind, Driven.ENDED)
    assert_equal(waiting.kind, Driven.WAITING)
    assert_equal(stopped.kind, Driven.STOPPED)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
