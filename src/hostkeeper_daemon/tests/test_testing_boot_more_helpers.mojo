# =============================================================================
# test_testing_boot_more_helpers.mojo -- the helpers of testing_boot_more that the sweeps of the start pass do not reach by
# themselves: the table's cell for a committed `cutover`, the verdict check that finds no verdict, the step search that finds a step,
# the watcher stop of a service that has no watcher, and the start killed at chosen writes of its own.
# =============================================================================
#
# Not a port of a Rust test: these are the helpers of crates/hostkeeper-daemon/tests/boot_sweep.rs, boot_watchers.rs and
# boot_unstopped.rs (see the header of testing_boot_more.mojo), tested for what they say and do where a sweep uses them only on the
# runs that pass. Each test asserts a text or a cell by equality.
#
# Not ported: none. `start_killed_at_each` is the inner loop of `crash_during_start`, which Rust spells inline; a start pass that
# writes nothing leaves that loop with no point to run, so this file runs it on two chosen points of its own, whatever the
# number of writes of a start pass.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step
from hostkeeper_steps.record import CrashPoint, Finished, HookSel, Progress, Record, State
from hostkeeper_steps.resume import ResumeAction

from hostkeeper_daemon.testing_boot_more import (
    SUCCESS,
    StopWatcher,
    baseline,
    expected_cell,
    first_crash,
    has_step,
    ok_finished,
    same_finished,
    start_killed_at_each,
)
from hostkeeper_daemon.testing_signal import Slot
from hostkeeper_daemon.watchers import WatchEnd, Watchers


# `text` repeated `n` times.
def _rep(text: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += text
    return out^


# The record of `web` at `step` of an update to 2.0.0, in the state `state`, whose `cutover` reported `reversible: false` when
# `committed` is set.
def _record(step: Step, var state: State, committed: Bool) -> Record:
    var progress = Progress()
    progress.committed = committed
    return Record(
        1,
        "web",
        "2.0.0",
        _rep("cd", 32),
        _rep("ab", 32),
        Optional[String](),
        1,
        "/state/web/params.toml",
        step,
        1,
        state^,
        HookSel.NEW,
        progress^,
    )


# Proves the table's cell for a record cut off at a `cutover` that had committed is a restart on the new release that goes on with
# the next step, for a step still pending and for one still running, and that a `cutover` that had not committed is rolled back
# before the commit instead. Catches a committed `cutover` being rolled back, which would undo a switch that cannot be undone.
def test_a_cutover_that_committed_is_restarted_on_the_new_release_and_goes_on() raises:
    var committed = _record(Step.CUTOVER, State(State.PENDING), True)
    assert_true(
        expected_cell(committed) == ResumeAction(ResumeAction.RESTART_NEW_RELEASE_CONTINUE_NEXT),
        "a pending committed cutover",
    )
    var running = _record(Step.CUTOVER, State(State.RUNNING), True)
    assert_true(
        expected_cell(running) == ResumeAction(ResumeAction.RESTART_NEW_RELEASE_CONTINUE_NEXT),
        "a running committed cutover",
    )
    var uncommitted = _record(Step.CUTOVER, State(State.PENDING), False)
    assert_false(
        expected_cell(uncommitted) == ResumeAction(ResumeAction.RESTART_NEW_RELEASE_CONTINUE_NEXT),
        "an uncommitted cutover is not restarted",
    )


# Proves `same_finished` raises, naming what was checked and the verdict that was wanted, when the update has no verdict yet, and
# passes on the verdict it was given. Catches a check that passes, or stops with no message, on an update that never ended.
def test_same_finished_names_the_verdict_it_wanted_when_there_is_none() raises:
    var said = String()
    try:
        same_finished(Optional[Finished](), ok_finished(), "the update of web")
    except e:
        said = String(e)
    assert_equal(said, "the update of web: no verdict, want " + String(ok_finished()))
    same_finished(Optional[Finished](ok_finished()), ok_finished(), "the update of web")


# Proves `has_step` finds a step among the steps that ran, and none that did not. Catches a search that is false for a step that ran,
# which would let a committed step run again unseen.
def test_has_step_finds_a_step_that_ran() raises:
    var ran = List[Step]()
    ran.append(Step.PREPARE)
    ran.append(Step.VERIFY)
    assert_true(has_step(ran, Step.VERIFY))
    assert_true(has_step(ran, Step.PREPARE))
    assert_false(has_step(ran, Step.CUTOVER))
    assert_false(has_step(List[Step](), Step.PREPARE))


# Proves the stop of a watcher of a service that has none raises `there was no watcher of <service>` and sets no end. Catches a stop
# of a watcher that never started being taken for one that ended.
def test_stopping_a_watcher_that_never_started_raises() raises:
    var ended = Slot[WatchEnd]()
    var stop = StopWatcher(Watchers(), "web", ended)
    var said = String()
    try:
        stop.run()
    except e:
        said = String(e)
    assert_equal(said, "there was no watcher of web")
    assert_false(ended.is_set())


# Proves a start killed at chosen writes of its own, after an update killed at its third record write and the host rebooted, still
# ends the update as the table says for the record the first start found, with no committed step run again: for the first write
# of the start, killed before and after. Catches a start that, killed, leaves the update where the table does not put it.
def test_a_start_killed_at_chosen_writes_still_ends_the_update_as_the_table_says() raises:
    var base = baseline(SUCCESS)
    var want = base[0].copy()
    var at = CrashPoint.after_write(3)
    var crashed = first_crash(SUCCESS, at, "tbm-first-crash")
    assert_true(Bool(crashed.found), "a record after three writes")
    var found = crashed.found.value().copy()
    var again = List[CrashPoint]()
    again.append(CrashPoint.before_write(1))
    again.append(CrashPoint.after_write(1))
    start_killed_at_each(SUCCESS, at, found, again, want)
    assert_true(crashed.before > 0, "the first crash ran steps")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
