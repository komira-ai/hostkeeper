# =============================================================================
# test_resume.mojo -- the resume table of the daemon's start (design section
# 6.5): every cell of it, the rewrite of a record for each, and the record's
# write-fault seam. The port of the pure parts of crates/hostkeeper-steps/tests/
# resume.rs.
# =============================================================================
#
# Ported: the_resume_table_has_one_action_per_cell, resume_rewrites_each_reboot_cell_
# for_the_runner, resume_reads_an_unknown_boot_as_after_a_boot,
# resume_leaves_what_the_runner_does_itself and a_write_fault_fails_the_write_before_it_
# touches_the_disk.
#
# Ported in test_runner_resume.mojo (they run the runner on the fake launcher):
# the_reboot_cells_reach_their_verdict_through_the_runner and
# run_until_watching_leaves_the_watcher_to_a_later_run. Not here:
# a_launcher_runs_no_additive_step_by_default (it is a test of the launcher, in
# test_fakes.mojo: test_the_fake_refuses_a_run_without_params_and_runs_nothing_else, and
# the defaults it stands on in test_launcher.mojo).
#
# New in the Mojo port: a record that waits for the restart of the updater or for its
# package's `activate` has nothing to resume in any state (the Rust table has that row
# and no test of it); a count of attempts at its largest value stays; a stamp of the
# running `rollback`'s deferral of another boot begins again; and the debug text of every
# cell.
#
# Changes from the Rust: the table's rows and the expected cell are data and code of the
# test (`_Row`, `_expected`), written independently of the code under test; `resume`
# gives a `Resumed` where Rust gives a pair; the Rig's clock is a `FakeClock` rebooted
# to the boot the case names, its time moved to the second the case names.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict

from hostkeeper_steps.clock import BootId, Stamp
from hostkeeper_steps.fakes import FakeClock, scratch
from hostkeeper_steps.record import (
    AwaitingRestart,
    Deferrals,
    HookSel,
    Loaded,
    PendingActivate,
    Progress,
    Record,
    State,
)
from hostkeeper_steps.record_store import RecordError, RecordStore, WriteFault
from hostkeeper_steps.resume import REASON_REBOOTED, ResumeAction, resume, resume_action


def _stamp(boot: String, secs: UInt64) -> Stamp:
    """A stamp of the boot `boot`; an empty one is a boot that cannot be read."""
    var id = Optional[BootId]()
    try:
        id = Optional[BootId](BootId.new("a test", boot))
    except:
        pass
    return Stamp(id^, secs)


def _repeat(pair: String, times: Int) -> String:
    var out = String()
    for _ in range(times):
        out += pair
    return out^


def _record(step: Step, var state: State, committed: Bool, watching: Bool) -> Record:
    """A record of `step` in `state`, committed or not, in the watcher or not, written in boot `a`."""
    var progress = Progress()
    progress.committed = committed
    progress.verify_started = Optional[Stamp](_stamp("boot-a", 100))
    if watching:
        progress.watching = Optional[Stamp](_stamp("boot-a", 200))
    var rec = Record(
        1,
        "svc",
        "2.0.0",
        _repeat("cd", 32),
        _repeat("ab", 32),
        None,
        3,
        "/state/svc/params.toml",
        step,
        2,
        state^,
        HookSel.NEW,
        progress^,
    )
    rec.order_try = Optional[UInt64](UInt64(1))
    return rec^


def _running(boot: String) -> State:
    return State.running(_stamp(boot, 300), 900)


def _states() -> List[State]:
    """Every state a record can hold."""
    var all = List[State]()
    all.append(State.pending())
    all.append(_running("boot-a"))
    all.append(State.done(Optional[Int32](Int32(0)), Optional[String]()))
    all.append(State.finished(Verdict.succeeded(False), Optional[String]()))
    return all^


def _deferred() -> ResumeAction:
    return ResumeAction.rollback_then_deferred(String(REASON_REBOOTED))


def _before_commit() -> ResumeAction:
    return ResumeAction.rollback_then_failed(Phase.BEFORE_COMMIT)


def _gate_release() -> ResumeAction:
    return ResumeAction.rollback_then_failed(Phase.GATE_RELEASE)


def _action(kind: Int) -> ResumeAction:
    return ResumeAction(kind)


struct _Row(Copyable, Movable):
    """One line of the table for a step that is pending or running and not in the watcher: the action when it is pending, and
    the action when it is running."""

    var step: Step
    var committed: Bool
    var rebooted: Bool
    var pending: ResumeAction
    var running: ResumeAction

    def __init__(
        out self,
        step: Step,
        committed: Bool,
        rebooted: Bool,
        var pending: ResumeAction,
        var running: ResumeAction,
    ):
        self.step = step
        self.committed = committed
        self.rebooted = rebooted
        self.pending = pending^
        self.running = running^


def _live() -> List[_Row]:
    """The table for a step that is pending or running and not in the watcher, one line per cell."""
    var rerun = ResumeAction.RERUN_STEP
    var stop = ResumeAction.STOP_UNIT_AND_RERUN
    var restart = ResumeAction.RESTART_NEW_RELEASE_CONTINUE_NEXT
    var fresh = ResumeAction.CONTINUE_VERIFY_FRESH_WINDOW
    var rows = List[_Row]()
    # | `prepare` pending or running | stop the unit by name, run `prepare` again | run `rollback`, then report Deferred
    # `rebooted` |
    rows.append(_Row(Step.PREPARE, False, False, _action(rerun), _action(stop)))
    rows.append(_Row(Step.PREPARE, False, True, _deferred(), _deferred()))
    rows.append(_Row(Step.PREPARE, True, False, _action(rerun), _action(stop)))
    rows.append(_Row(Step.PREPARE, True, True, _deferred(), _deferred()))
    # | `cutover` pending or running, nothing committed | stop the unit, run `cutover` again | run `rollback` before any unit
    # starts, then Failed `before_commit` |
    rows.append(_Row(Step.CUTOVER, False, False, _action(rerun), _action(stop)))
    rows.append(_Row(Step.CUTOVER, False, True, _before_commit(), _before_commit()))
    # | `cutover` or later, a step has committed | run the step again | restart of the new release; continue with the next
    # step |
    rows.append(_Row(Step.CUTOVER, True, False, _action(rerun), _action(stop)))
    rows.append(_Row(Step.CUTOVER, True, True, _action(restart), _action(restart)))
    # | `verify` running | run `verify` again | nothing committed: `rollback`, Failed `gate_release`; committed: continue
    # `verify` with a fresh window |
    rows.append(_Row(Step.VERIFY, False, False, _action(rerun), _action(stop)))
    rows.append(_Row(Step.VERIFY, False, True, _gate_release(), _gate_release()))
    rows.append(_Row(Step.VERIFY, True, False, _action(rerun), _action(stop)))
    rows.append(_Row(Step.VERIFY, True, True, _action(fresh), _action(fresh)))
    # | `rollback` or `cleanup` running | run it again | run it again |
    rows.append(_Row(Step.ROLLBACK, False, False, _action(rerun), _action(stop)))
    rows.append(_Row(Step.ROLLBACK, False, True, _action(rerun), _action(rerun)))
    rows.append(_Row(Step.ROLLBACK, True, False, _action(rerun), _action(stop)))
    rows.append(_Row(Step.ROLLBACK, True, True, _action(rerun), _action(rerun)))
    rows.append(_Row(Step.CLEANUP, False, False, _action(rerun), _action(stop)))
    rows.append(_Row(Step.CLEANUP, False, True, _action(rerun), _action(rerun)))
    rows.append(_Row(Step.CLEANUP, True, False, _action(rerun), _action(stop)))
    rows.append(_Row(Step.CLEANUP, True, True, _action(rerun), _action(rerun)))
    return rows^


def _expected(
    rows: List[_Row], step: Step, state: State, committed: Bool, watching: Bool, rebooted: Bool
) raises -> ResumeAction:
    """The expected cell: the table above for a live step, `done` recomputes, a finished update has nothing to resume, and the
    watcher restarts whatever its step."""
    if state.kind == State.FINISHED:
        return _action(ResumeAction.NOTHING_FINISHED)
    if watching:
        return _action(ResumeAction.WATCHER_RESTART)
    if state.kind == State.DONE:
        return _action(ResumeAction.RECOMPUTE_NEXT)
    for i in range(len(rows)):
        if rows[i].step == step and rows[i].committed == committed and rows[i].rebooted == rebooted:
            if state.kind == State.RUNNING:
                return rows[i].running.copy()
            return rows[i].pending.copy()
    raise Error("every live cell has a row")


# Proves the table of design section 6.5: every step, state, commit, watcher and reboot is asked, and each answer is the
# table's, written here as rows that do not share a line with the code. Catches a cell of the table changed or missing.
def test_the_resume_table_has_one_action_per_cell() raises:
    var steps = Step.all()
    assert_equal(len(steps), 5, "a new step needs its rows in _live")
    var rows = _live()
    var states = _states()
    var cells = 0
    for step in steps:
        for state in states:
            for committed in [False, True]:
                for watching in [False, True]:
                    for rebooted in [False, True]:
                        var rec = _record(step, state.copy(), committed, watching)
                        var want = _expected(rows, step, state, committed, watching, rebooted)
                        var what = (
                            String(step)
                            + " state "
                            + String(state.kind)
                            + " committed "
                            + String(committed)
                            + " watching "
                            + String(watching)
                            + " rebooted "
                            + String(rebooted)
                        )
                        assert_equal(resume_action(rec, rebooted), want, what)
                        cells += 1
    assert_equal(cells, 5 * 4 * 2 * 2 * 2)


# Proves a record that waits for the restart of the updater, or for its package's `activate`, has nothing to resume in any
# state, watched or not, rebooted or not: it is settled before the start pass. Catches such a record resumed as an unfinished
# update, which would run its steps again over the new binary.
def test_a_record_that_waits_for_its_own_restart_has_nothing_to_resume() raises:
    var states = _states()
    for state in states:
        for watching in [False, True]:
            for rebooted in [False, True]:
                var awaiting = _record(Step.CLEANUP, state.copy(), True, watching)
                awaiting.progress.awaiting_restart = Optional[AwaitingRestart](
                    AwaitingRestart("1.5.0", False, None, None, None)
                )
                assert_equal(resume_action(awaiting, rebooted), _action(ResumeAction.NOTHING_FINISHED))
                var activating = _record(Step.CLEANUP, state.copy(), True, watching)
                activating.progress.activate = Optional[PendingActivate](PendingActivate("1.5.0", True, None))
                assert_equal(resume_action(activating, rebooted), _action(ResumeAction.NOTHING_FINISHED))
    var waiting = _record(Step.CLEANUP, State.done(Optional[Int32](Int32(0)), Optional[String]()), True, False)
    waiting.progress.awaiting_restart = Optional[AwaitingRestart](AwaitingRestart("1.5.0", False, None, None, None))
    var before = waiting.copy()
    var clock = FakeClock()
    clock.reboot("boot-b")
    var got = resume(waiting, True, clock)
    assert_equal(got.action, _action(ResumeAction.NOTHING_FINISHED))
    assert_false(got.changed)
    assert_true(waiting == before)


struct _Rewritten(Movable):
    var action: ResumeAction
    var changed: Bool
    var rec: Record

    def __init__(out self, var action: ResumeAction, changed: Bool, var rec: Record):
        self.action = action^
        self.changed = changed
        self.rec = rec^


def _rewrite(var rec: Record, rebooted: Bool, boot: String, now: UInt64) -> _Rewritten:
    """A rewrite of `rec` at second `now` of boot `boot`, the host having booted or not."""
    var clock = FakeClock()
    clock.reboot(boot)
    clock.advance(now - 1000)
    var got = resume(rec, rebooted, clock)
    return _Rewritten(got.action.copy(), got.changed, rec^)


def _is(rewritten: _Rewritten, action: ResumeAction, changed: Bool) -> Bool:
    return rewritten.action == action and rewritten.changed == changed


# Proves each cell that needs a rewrite is rewritten into what the runner then does as the table says: a `prepare` cut off by a
# boot is moved to `rollback` with the verdict `Deferred rebooted` waiting; a `cutover` or a `verify` before the commit is read
# as killed; a committed `cutover` moves on to `verify` with its window begun now; a committed `verify` runs again with a fresh
# window, which keeps none of the deferrals of the window before; a `rollback` cut off runs again as its next attempt. Catches
# a cell whose record is not rewritten into what the table says.
def test_resume_rewrites_each_reboot_cell_for_the_runner() raises:
    var got = _rewrite(_record(Step.PREPARE, _running("boot-a"), False, False), True, "boot-b", 1500)
    assert_true(_is(got, _deferred(), True))
    assert_true(got.rec.step == Step.ROLLBACK)
    assert_equal(got.rec.attempt, UInt32(1))
    assert_true(got.rec.state == State.pending())
    assert_true(got.rec.hook == HookSel.NEW)
    assert_true(got.rec.progress.then.value() == Verdict.deferred(Optional[UInt64]()))
    assert_equal(got.rec.progress.reason.value(), "rebooted")
    assert_equal(got.rec.progress.retry, UInt32(0))

    for step in [Step.CUTOVER, Step.VERIFY]:
        var cut = _rewrite(_record(step, State.pending(), False, False), True, "boot-b", 1500)
        assert_equal(cut.action.kind, ResumeAction.ROLLBACK_THEN_FAILED, String(step))
        assert_true(cut.changed)
        assert_true(cut.rec.state == State.done(Optional[Int32](), Optional[String]()), String(step))
    var cutover = _rewrite(_record(Step.CUTOVER, State.pending(), False, False), True, "boot-b", 1500)
    assert_equal(cutover.action, _before_commit())
    var verify = _rewrite(_record(Step.VERIFY, State.pending(), False, False), True, "boot-b", 1500)
    assert_equal(verify.action, _gate_release())

    var committed = _rewrite(_record(Step.CUTOVER, _running("boot-a"), True, False), True, "boot-b", 1500)
    assert_true(_is(committed, _action(ResumeAction.RESTART_NEW_RELEASE_CONTINUE_NEXT), True))
    assert_true(committed.rec.step == Step.VERIFY)
    assert_equal(committed.rec.attempt, UInt32(1))
    assert_true(committed.rec.state == State.pending())
    assert_true(committed.rec.progress.verify_started.value() == _stamp("boot-b", 1500))

    # A window begun again counts its own deferrals, none of the window before the boot.
    var deferring = _record(Step.VERIFY, _running("boot-a"), True, False)
    deferring.progress.deferrals = Optional[Deferrals](
        Deferrals(5, _stamp("boot-a", 100), Class.ENVIRONMENT, Optional[String]("provider_busy"), None, 2)
    )
    var fresh = _rewrite(deferring^, True, "boot-b", 1500)
    assert_true(_is(fresh, _action(ResumeAction.CONTINUE_VERIFY_FRESH_WINDOW), True))
    assert_true(fresh.rec.step == Step.VERIFY)
    assert_equal(fresh.rec.attempt, UInt32(3))
    assert_true(fresh.rec.state == State.pending())
    assert_true(fresh.rec.progress.verify_started.value() == _stamp("boot-b", 1500))
    assert_false(Bool(fresh.rec.progress.deferrals))

    var pending_window = _rewrite(_record(Step.VERIFY, State.pending(), True, False), True, "boot-b", 1500)
    assert_equal(pending_window.action, _action(ResumeAction.CONTINUE_VERIFY_FRESH_WINDOW))
    assert_equal(pending_window.rec.attempt, UInt32(2))
    assert_true(pending_window.rec.state == State.pending())

    var rolled = _rewrite(_record(Step.ROLLBACK, _running("boot-a"), False, False), True, "boot-b", 1500)
    assert_true(_is(rolled, _action(ResumeAction.RERUN_STEP), True))
    assert_true(rolled.rec.step == Step.ROLLBACK)
    assert_equal(rolled.rec.attempt, UInt32(3))
    assert_true(rolled.rec.state == State.pending())


# Proves a boot id that cannot be read is taken as another boot: a step running in a known boot, read on a clock whose boot id
# is lost, and a step running in an unknown boot, read on any clock, are both cut off by a boot (a `prepare` is rolled back,
# `Deferred` `rebooted`), where the same boot read as such is a death of the daemon; a verify window of an unknown boot begins
# again now. Catches a boot id that cannot be read taken as the same boot.
def test_resume_reads_an_unknown_boot_as_after_a_boot() raises:
    var same = _rewrite(_record(Step.PREPARE, _running("boot-a"), False, False), True, "boot-a", 1500)
    assert_true(_is(same, _action(ResumeAction.STOP_UNIT_AND_RERUN), False))
    var started: List[String] = ["boot-a", "", ""]
    var now: List[String] = ["", "boot-a", ""]
    for i in range(len(started)):
        var got = _rewrite(_record(Step.PREPARE, _running(started[i]), False, False), True, now[i], 1500)
        assert_true(_is(got, _deferred(), True), started[i] + "/" + now[i])
        assert_true(got.rec.step == Step.ROLLBACK, started[i] + "/" + now[i])

    var rec = _record(Step.VERIFY, State.pending(), True, False)
    rec.progress.verify_started = Optional[Stamp](_stamp("", 300))
    var again = _rewrite(rec^, False, "boot-a", 1500)
    assert_true(_is(again, _action(ResumeAction.RERUN_STEP), True))
    assert_true(again.rec.progress.verify_started.value() == _stamp("boot-a", 1500))


# Proves a rewrite leaves what the table leaves to the runner, and a finished record: a step running in the same boot (the
# daemon died) is left for the runner to stop and run again, a pending one to run, a `done` one to decide from; a finished
# record is never changed, not even its stamps; a step that started in this boot is read as after a death of the daemon even
# when the boot id says the host booted; and a watcher's ceiling and a verify window of another boot begin again now. Catches
# a rewrite of a record that the runner is to read as it is.
def test_resume_leaves_what_the_runner_does_itself() raises:
    var states = List[State]()
    states.append(_running("boot-a"))
    states.append(State.pending())
    states.append(State.done(Optional[Int32](Int32(1)), Optional[String]()))
    var wants: List[Int] = [
        ResumeAction.STOP_UNIT_AND_RERUN,
        ResumeAction.RERUN_STEP,
        ResumeAction.RECOMPUTE_NEXT,
    ]
    for i in range(len(states)):
        var before = _record(Step.CLEANUP, states[i].copy(), True, False)
        var got = _rewrite(before.copy(), False, "boot-a", 1500)
        assert_true(_is(got, _action(wants[i]), False), String(i))
        assert_true(got.rec == before, String(i))

    var finished = _record(Step.CLEANUP, State.finished(Verdict.halt(), Optional[String]()), False, True)
    var kept = finished.copy()
    var clock = FakeClock()
    clock.reboot("boot-b")
    var done = resume(finished, True, clock)
    assert_equal(done.action, _action(ResumeAction.NOTHING_FINISHED))
    assert_false(done.changed)
    assert_true(finished == kept)

    # Only the verify window stamped in boot `a` changed.
    var started_now = _rewrite(_record(Step.PREPARE, _running("boot-b"), False, False), True, "boot-b", 1500)
    assert_true(_is(started_now, _action(ResumeAction.STOP_UNIT_AND_RERUN), True))
    assert_true(started_now.rec.step == Step.PREPARE)
    assert_true(started_now.rec.state == _running("boot-b"))

    var watched = _rewrite(_record(Step.VERIFY, _running("boot-a"), True, True), True, "boot-b", 1500)
    assert_true(_is(watched, _action(ResumeAction.WATCHER_RESTART), True))
    assert_true(watched.rec.progress.watching.value() == _stamp("boot-b", 1500))
    assert_true(watched.rec.progress.verify_started.value() == _stamp("boot-b", 1500))
    assert_true(watched.rec.state == _running("boot-a"))


# Proves a count of attempts at its largest value stays there when a step is run again, and the deferral stamp of a running
# `rollback` of another boot begins again now, one of this boot is kept. Catches an attempt count that wraps to zero, and a
# rollback window that outlives a boot.
def test_resume_keeps_the_largest_attempt_and_restamps_a_rollbacks_deferral() raises:
    var rec = _record(Step.ROLLBACK, _running("boot-a"), False, False)
    rec.attempt = UInt32(4294967295)
    rec.progress.rollback_deferred = Optional[Stamp](_stamp("boot-a", 150))
    var got = _rewrite(rec^, True, "boot-b", 1500)
    assert_equal(got.action, _action(ResumeAction.RERUN_STEP))
    assert_equal(got.rec.attempt, UInt32(4294967295))
    assert_true(got.rec.state == State.pending())
    assert_true(got.rec.progress.rollback_deferred.value() == _stamp("boot-b", 1500))

    var kept = _record(Step.ROLLBACK, _running("boot-a"), False, False)
    kept.progress.rollback_deferred = Optional[Stamp](_stamp("boot-a", 150))
    var same = _rewrite(kept^, False, "boot-a", 1500)
    assert_equal(same.action, _action(ResumeAction.STOP_UNIT_AND_RERUN))
    assert_false(same.changed)
    assert_true(same.rec.progress.rollback_deferred.value() == _stamp("boot-a", 150))

    var prepare = _record(Step.PREPARE, _running("boot-a"), False, False)
    prepare.progress.rollback_deferred = Optional[Stamp](_stamp("boot-a", 150))
    var moved = _rewrite(prepare^, True, "boot-b", 1500)
    assert_false(Bool(moved.rec.progress.rollback_deferred))


# Proves every cell has its debug text and cells compare by their data. Catches a cell that reads as another in a failure
# message, or two `Deferred` cells with different reasons that compare equal.
def test_a_cell_writes_as_rust_writes_it_and_compares_by_its_data() raises:
    assert_equal(String(_action(ResumeAction.STOP_UNIT_AND_RERUN)), "StopUnitAndRerun")
    assert_equal(String(_deferred()), 'RollbackThenDeferred { reason: "rebooted" }')
    assert_equal(String(_before_commit()), "RollbackThenFailed { phase: BeforeCommit }")
    assert_equal(String(_gate_release()), "RollbackThenFailed { phase: GateRelease }")
    assert_equal(String(ResumeAction.rollback_then_failed(Phase.GATE_ENVIRONMENT)), "RollbackThenFailed { phase: GateEnvironment }")
    assert_equal(String(ResumeAction.rollback_then_failed(Phase.AFTER_COMMIT)), "RollbackThenFailed { phase: AfterCommit }")
    assert_equal(String(ResumeAction.rollback_then_failed(Phase.HALT)), "RollbackThenFailed { phase: Halt }")
    assert_equal(String(_action(ResumeAction.RESTART_NEW_RELEASE_CONTINUE_NEXT)), "RestartNewReleaseContinueNext")
    assert_equal(String(_action(ResumeAction.CONTINUE_VERIFY_FRESH_WINDOW)), "ContinueVerifyFreshWindow")
    assert_equal(String(_action(ResumeAction.RERUN_STEP)), "RerunStep")
    assert_equal(String(_action(ResumeAction.RECOMPUTE_NEXT)), "RecomputeNext")
    assert_equal(String(_action(ResumeAction.NOTHING_FINISHED)), "NothingFinished")
    assert_equal(String(_action(ResumeAction.WATCHER_RESTART)), "WatcherRestart")
    assert_true(_deferred() != ResumeAction.rollback_then_deferred("another"))
    assert_true(_before_commit() != _gate_release())
    assert_true(_deferred() != _before_commit())
    assert_true(_deferred() == _deferred())


# Proves the write fault fails the write it names before it touches the disk: the second write fails with the injected error
# (its errno kept) and the record on disk is still the first. Catches a write fault that touches the disk or fails the wrong
# write.
def test_a_write_fault_fails_the_write_before_it_touches_the_disk() raises:
    var dir = scratch(test_tmpdir(), "resume_write_fault")
    var store = RecordStore(dir).with_write_fault(WriteFault.at(2, 28))
    var first = _record(Step.PREPARE, State.pending(), False, False)
    store.save(first)
    var second = first.copy()
    second.attempt = 9
    var failure = Optional[RecordError]()
    try:
        store.save(second)
    except e:
        failure = Optional[RecordError](e^)
    assert_true(Bool(failure), "the second write fails")
    assert_equal(failure.value().kind, RecordError.IO)
    assert_equal(failure.value().io.errno, 28)
    assert_true(RecordStore(dir).load() == Loaded.current(first.copy()))
    store.save(second)
    assert_true(RecordStore(dir).load() == Loaded.current(second.copy()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
