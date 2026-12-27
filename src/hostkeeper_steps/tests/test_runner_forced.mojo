# =============================================================================
# test_runner_forced.mojo -- a record a `force` flagged `forced`, and the key `updater.after_force` the update after a force
# carries.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/runner_forced.rs, every test of it (it reads no fixture). A record a `force` flagged
# `forced` (design section 5.6, steps 4 to 6; section 8.7): the runner reads the flag before it launches any step and after every
# step returns, closes the update `Failed`, `forced_over`, and launches nothing more. And `updater.after_force`: a hookless force
# stops whatever update the hook's own record holds, and no step of that update runs again, so the hook's record can keep an update
# that is over. The next update tells the hook, by that key in its params file on every step, until the hook has run one of its
# steps to an exit; an update with no force before it carries no key.
#
# New in the Mojo port: the closures Rust hangs on the fake launcher are `RunHook`s of the runner (`_Flagger` flags the record when
# a step starts, `_Replies` answers the steps in place of the script), so the runner of a test that needs one is
# `Rig.runner_hooked`; a flag that a closure asserted on is a note (`Notes`) the test asserts; the rows of the first test are
# indexes into `_arm`, `_steps_of` and `_phase_of`, as Mojo has no closure a table can hold; the params file is read as text
# (`_told_value`), as komira's `Params` has no reader; the check faults are `CheckFault.mark_forced` and `CheckFault.remove_file`.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict

from hostkeeper_steps._sys import join, lstat, read_text
from hostkeeper_steps.fakes import FAIL, IRREVERSIBLE_OK, OK, Event, Notes, Reply, RunHook
from hostkeeper_steps.force import ForceFailure, ForcePhase, ForceRecord, ForceVerdict
from hostkeeper_steps.launcher import StepCall
from hostkeeper_steps.order import CheckFault, UpdateOrder
from hostkeeper_steps.record import REASON_FORCED_OVER, RECORD_FILE, CrashPoint, Finished, Record, State
from hostkeeper_steps.record_store import CrashGate, RecordLock, RecordStore, WriteFault
from hostkeeper_steps.rig import (
    Rig,
    check_finished,
    expect_steps,
    fin_why,
    put,
    repeat,
    run_error,
    say,
    steps_text,
    strings_text,
)


def _rig(name: String) raises -> Rig:
    return Rig.new(test_tmpdir(), "rfo_" + name)


def _forced_over(phase: Phase) -> Finished:
    return fin_why(Verdict.failed(phase, Class.ENVIRONMENT), String(REASON_FORCED_OVER))


struct _Flagger(RunHook, Copyable, Movable):
    """Flags the record of the state directory when `step` starts, as a force does while the step runs, when it is armed; notes
    `flagged` when an unfinished update was flagged, `not flagged` when none was."""

    var armed: Bool
    var step: Step
    var state: String
    var notes: Notes

    def __init__(out self, armed: Bool, step: Step, state: String, notes: Notes):
        self.armed = armed
        self.step = step
        self.state = state.copy()
        self.notes = notes.copy()

    def on_run(self, call: StepCall, run: Int):
        if not self.armed or call.invocation.step != self.step:
            return
        try:
            var flagged = RecordStore(self.state).mark_forced()
            self.notes.add("flagged" if Bool(flagged) else "not flagged")
        except:
            self.notes.add("the flag failed")

    def decide(self, step: Step) -> Optional[Reply]:
        return None


struct _Replies(RunHook, Copyable, Movable):
    """Answers the steps in place of the script: `KILLED` every step is killed, `PREPARE_FAILS` the `prepare` fails, `ALL_OK`
    every step succeeds."""

    comptime KILLED = 0
    comptime PREPARE_FAILS = 1
    comptime ALL_OK = 2
    var mode: Int

    def __init__(out self, mode: Int):
        self.mode = mode

    def on_run(self, call: StepCall, run: Int):
        pass

    def decide(self, step: Step) -> Optional[Reply]:
        if self.mode == Self.KILLED:
            return Optional[Reply](Reply.killed())
        if self.mode == Self.ALL_OK:
            return Optional[Reply](OK())
        if step == Step.PREPARE:
            return Optional[Reply](FAIL())
        return None


# The rows of the first test: where the flag is set, how the rig is scripted for it, and the steps launched.
comptime _ROWS = 6


def _name_of(row: Int) -> String:
    if row == 0:
        return "before any step"
    if row == 1:
        return "after prepare"
    if row == 2:
        return "after cutover"
    if row == 3:
        return "after a failed cutover"
    if row == 4:
        return "after a committed cutover"
    return "on resume"


def _steps_of(row: Int) -> String:
    if row == 0:
        return ""
    if row == 1:
        return "prepare"
    if row == 4:
        return "prepare cutover verify"
    return "prepare cutover"


def _phase_of(row: Int) -> Phase:
    if row == 4:
        return Phase.AFTER_COMMIT
    return Phase.BEFORE_COMMIT


def _flag_step(row: Int) -> Optional[Step]:
    """The step during which the row's runner flags the record, none when the row flags it before the runner."""
    if row == 1:
        return Optional[Step](Step.PREPARE)
    if row == 2 or row == 3:
        return Optional[Step](Step.CUTOVER)
    if row == 4:
        return Optional[Step](Step.VERIFY)
    return None


def _arm(rig: Rig, row: Int) raises -> Bool:
    """Scripts the rig for the row; whether the record is flagged before the runner is run."""
    if row == 0:
        var points = List[CrashPoint]()
        points.append(CrashPoint.after_write(1))
        _ = run_error(rig.runner_gated(CrashGate.at(points)), rig.order())
        return True
    if row == 3:
        say(rig.fake, Step.CUTOVER, FAIL())
    elif row == 4:
        say(rig.fake, Step.CUTOVER, IRREVERSIBLE_OK())
    elif row == 5:
        rig.fake.lose(2)
        _ = run_error(rig.runner(), rig.order())
        return True
    return False


def _phase_verdict(row: Int) -> Verdict:
    return Verdict.failed(_phase_of(row), Class.ENVIRONMENT)


def _has_rollback_or_cleanup(rig: Rig) -> Bool:
    var events = rig.fake.events()
    for i in range(len(events)):
        if events[i].kind == Event.RUN and (events[i].step == Step.ROLLBACK or events[i].step == Step.CLEANUP):
            return True
    return False


# Proves the runner checks the forced flag before launching a step: with the flag set before any step, after `prepare`, after
# `cutover`, after a failed `cutover` that would run `rollback`, after a committed `cutover`, and on a resume of a step left
# running, the update ends `Failed`, `forced_over` (after the commit once a step committed), its record final and flagged, its
# params file gone, and no step launched after the flag; the same order again is answered from the record. Catches a runner that
# reads the flag only after a step returns, or launches `rollback` for a closed update.
def test_the_runner_checks_the_forced_flag_before_launching_a_step() raises:
    for row in range(_ROWS):
        var name = _name_of(row)
        var rig = _rig("forced_" + String(row))
        if rig.place_is_open():
            return
        var flag_first = _arm(rig, row)
        if flag_first:
            assert_true(Bool(rig.store().mark_forced()), name)
        var events = len(rig.fake.events())
        var notes = Notes()
        var step = _flag_step(row)
        var flag_step = Step.PREPARE
        if step:
            flag_step = step.value()
        var flagger = _Flagger(Bool(step), flag_step, rig.state, notes)
        var ended = rig.runner_hooked(flagger^).run(rig.order())
        check_finished(ended, _forced_over(_phase_of(row)))
        expect_steps(rig.fake, _steps_of(row))
        if flag_first:
            assert_equal(len(rig.fake.events()), events, name + ": nothing after the flag")
        else:
            assert_equal(strings_text(notes.lines()), "flagged", name)
        var rec = rig.record()
        assert_true(rec.forced, name)
        assert_true(
            rec.state == State.finished(_phase_verdict(row), Optional[String](String(REASON_FORCED_OVER))),
            name,
        )
        assert_false(Bool(lstat(rig.store().params_path())), name)
        var again = rig.runner().run(rig.order())
        check_finished(again, _forced_over(_phase_of(row)))
        expect_steps(rig.fake, _steps_of(row))
        assert_false(_has_rollback_or_cleanup(rig), name)


# Proves a flag is not written where no hooked update runs, written twice, or written over a record that is not the runner's to
# close: no record, a finished one, a force's journal and one of a newer schema are left as they are; an unfinished update is
# flagged once, and flagging it again writes nothing. Catches a flag written where no hooked update runs, or written over a record
# that is not the runner's to close.
def test_only_an_unfinished_hooked_update_is_flagged() raises:
    var rig = _rig("mark")
    if rig.place_is_open():
        return
    var store = rig.store().with_lock(RecordLock())
    assert_false(Bool(store.mark_forced()))

    rig.fake.lose(1)
    _ = run_error(rig.runner(), rig.order())
    var flagged = store.mark_forced()
    assert_true(Bool(flagged))
    assert_true(flagged.value().forced)
    assert_true(rig.record().forced)
    var no_writes = RecordStore(rig.state).with_write_fault(WriteFault.every_write(5))
    assert_true(Bool(no_writes.mark_forced()))

    var path = join(rig.state, RECORD_FILE)
    var finished = rig.record()
    finished.forced = False
    finished.state = State.finished(Verdict.succeeded(False), None)
    var journal = finished.copy()
    journal.state = State.pending()
    journal.force = Optional[ForceRecord](
        ForceRecord(
            "2.0.0",
            repeat("ab", 32),
            None,
            ForcePhase.STARTED,
            1,
            0,
            None,
            None,
        )
    )
    var records = List[Record]()
    records.append(finished^)
    records.append(journal^)
    for i in range(len(records)):
        rig.store().save(records[i])
        var bytes = read_text(path)
        assert_false(Bool(store.mark_forced()), String(i))
        assert_equal(read_text(path), bytes)
    put(rig.state, RECORD_FILE, '{"schema": 2}')
    assert_false(Bool(store.mark_forced()))
    assert_equal(read_text(path), '{"schema": 2}')


# Proves the write that marks a step running reads the flag: the release check before a step is the last thing before the record
# is written `running`. A flag set there stops the step from being launched; a record removed there is written again, and the step
# runs. Catches a runner that checks the flag only at the top of its loop, or that refuses to write a record a step removed.
def test_the_write_that_marks_a_step_running_reads_the_flag() raises:
    var rig = _rig("at_launch")
    if rig.place_is_open():
        return
    var runner = rig.runner().with_check_fault(CheckFault.mark_forced(Step.CUTOVER, rig.state))
    var ended = runner.run(rig.order())
    check_finished(ended, _forced_over(Phase.BEFORE_COMMIT))
    expect_steps(rig.fake, "prepare")
    assert_true(rig.record().forced)

    var rig2 = _rig("record_gone")
    var gone = rig2.runner().with_check_fault(CheckFault.remove_file(Step.CUTOVER, join(rig2.state, RECORD_FILE)))
    var ended2 = gone.run(rig2.order())
    assert_true(ended2.verdict == Verdict.succeeded(False))
    assert_true("cutover" in steps_text(rig2.fake.steps()))


def _order(rig: Rig, order_try: UInt64) raises -> UpdateOrder:
    """The order of `rig` with the coordinator's try `order_try`: each try is a new update."""
    var order = rig.order()
    order.order_try = Optional[UInt64](order_try)
    return order^


def _forced(rig: Rig, verdict: ForceVerdict) raises:
    """Leaves the record of `rig` as the journal of a force that ended with `verdict`, after an update that succeeded, as the
    daemon's force writes it."""
    _ = rig.runner().run(_order(rig, 1))
    var rec = rig.record()
    rec.order_try = Optional[UInt64](2)
    rec.state = State.finished(Verdict.succeeded(False), None)
    rec.force = Optional[ForceRecord](
        ForceRecord(
            "2.0.0",
            repeat("ab", 32),
            Optional[String]("1.0.0"),
            ForcePhase.VERDICTED,
            2,
            0,
            None,
            Optional[ForceVerdict](verdict.copy()),
        )
    )
    rig.store().save(rec)
    rig.fake.clear()


def _told_value(params: String) -> String:
    """The value of `updater.after_force` in a params file: `true`, `false`, `other`, or `-` where the key is absent."""
    if '"updater.after_force" = true\n' in params:
        return "true"
    if '"updater.after_force" = false\n' in params:
        return "false"
    if "updater.after_force" in params:
        return "other"
    return "-"


def _told(rig: Rig) -> List[String]:
    """`<step>=<value>` of `updater.after_force` in the params file of each step run since the fake was last cleared, in order."""
    var out = List[String]()
    var runs = rig.fake.runs()
    for i in range(len(runs)):
        out.append(String(runs[i].step.name()) + "=" + _told_value(runs[i].params))
    return out^


def _all(value: String) -> String:
    """What `_told` is, as text, when each of the four steps of an update read `value`."""
    return (
        "prepare=" + value + "|cutover=" + value + "|verify=" + value + "|cleanup=" + value
    )


# Proves the key is told on every step after a force: after the journal of a force, whether the force succeeded or failed, every
# step of the next update reads `"updater.after_force" = true`; its hook ran each step to an exit, so its record no longer owes
# the key, and the update after it carries none. Catches the key left out after a force, written on some steps and not others,
# written as anything but `true`, or carried past the update whose hook read it.
def test_the_update_after_a_force_tells_the_hook_on_every_step() raises:
    var verdicts = List[ForceVerdict]()
    verdicts.append(ForceVerdict.succeeded())
    verdicts.append(ForceVerdict.failed(ForceFailure.START_FAILED))
    for i in range(len(verdicts)):
        var rig = _rig("told_" + String(i))
        if rig.place_is_open():
            return
        _forced(rig, verdicts[i])
        _ = rig.runner().run(_order(rig, 3))
        assert_equal(strings_text(_told(rig)), _all("true"), String(verdicts[i]))
        var runs = rig.fake.runs()
        assert_true('"updater.after_force" = true\n' in runs[0].params, String(verdicts[i]))
        assert_false(rig.record().after_force_untold, String(verdicts[i]))

        rig.fake.clear()
        _ = rig.runner().run(_order(rig, 4))
        assert_equal(strings_text(_told(rig)), _all("-"), String(verdicts[i]))


# Proves no key is written with no force before the update: a first update, and one after a hooked update that ended (whichever
# way), carry no `updater.after_force`. Catches a key written with no force before the update.
def test_an_update_with_no_force_before_it_does_not_tell_the_hook() raises:
    var rig = _rig("none")
    if rig.place_is_open():
        return
    _ = rig.runner().run(_order(rig, 1))
    assert_equal(strings_text(_told(rig)), _all("-"))
    assert_false(rig.record().after_force_untold)

    rig.fake.clear()
    say(rig.fake, Step.CUTOVER, FAIL())
    _ = rig.runner().run(_order(rig, 2))
    rig.fake.clear()
    _ = rig.runner().run(_order(rig, 3))
    assert_equal(strings_text(_told(rig)), _all("-"))


# Proves the key carries past an update whose hook never started: after a force, an update whose hook path leads out of the
# release (no step starts) halts, with its record still owing the key; once the halt is cleared, the next update carries it on
# every step. Catches the key dropped by an update whose hook never read it.
def test_the_key_carries_past_an_update_whose_hook_never_started() raises:
    var rig = _rig("nostart")
    if rig.place_is_open():
        return
    _forced(rig, ForceVerdict.succeeded())
    var broken = _order(rig, 3)
    broken.hook_binary = "../old/hook"
    var ended = rig.runner().run(broken)
    assert_true(ended.verdict == Verdict.halt())
    assert_equal(len(rig.fake.events()), 0)
    assert_true(rig.record().after_force_untold)

    assert_true(rig.runner().clear_halt())
    assert_true(rig.record().after_force_untold)
    _ = rig.runner().run(_order(rig, 4))
    assert_equal(strings_text(_told(rig)), _all("true"))
    assert_false(rig.record().after_force_untold)


# Proves a step killed before its exit does not pay the key: after a force, an update whose every step is killed (no exit code)
# still owes the key, and the next update carries it; a run whose hook exits, whatever the code, pays it. Catches a step killed at
# its bound counted as one the hook ran to its exit.
def test_a_step_killed_before_its_exit_does_not_pay_the_key() raises:
    var rig = _rig("killed")
    if rig.place_is_open():
        return
    _forced(rig, ForceVerdict.succeeded())
    _ = rig.runner_hooked(_Replies(_Replies.KILLED)).run(_order(rig, 3))
    assert_true(len(rig.fake.runs()) > 0)
    assert_true(rig.record().after_force_untold)

    var failing = rig.runner_hooked(_Replies(_Replies.PREPARE_FAILS))
    var rec = rig.record()
    if rec.state.kind == State.FINISHED and rec.state.verdict == Verdict.halt():
        assert_true(failing.clear_halt())
    rig.fake.clear()
    _ = failing.run(_order(rig, 4))
    var steps = _told(rig)
    assert_equal(steps[0], "prepare=true")
    for i in range(len(steps)):
        assert_true(steps[i].endswith("=true"), strings_text(steps))
    assert_false(rig.record().after_force_untold)

    rig.fake.clear()
    _ = rig.runner_hooked(_Replies(_Replies.ALL_OK)).run(_order(rig, 5))
    assert_equal(strings_text(_told(rig)), _all("-"))


# Proves the record writes `after_force_untold` only when set: a record that owes nothing has no `after_force_untold` key, a
# record written before the field existed reads as owing nothing, and one that owes the key reads back the same. Catches the field
# written where it is not set, so that a record of an earlier release would change its bytes, or not read back.
def test_the_record_writes_after_force_untold_only_when_set() raises:
    var rig = _rig("record")
    if rig.place_is_open():
        return
    _ = rig.runner().run(_order(rig, 1))
    var path = join(rig.state, RECORD_FILE)
    var text = read_text(path)
    assert_false("after_force_untold" in text, text)
    assert_false(rig.record().after_force_untold)

    var owing = rig.record()
    owing.after_force_untold = True
    rig.store().save(owing)
    var written = read_text(path)
    assert_true('"after_force_untold": true' in written, written)
    assert_true(rig.record() == owing)
    assert_true(owing.after_force_next())
    owing.after_force_untold = False
    assert_false(owing.after_force_next())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
