# =============================================================================
# test_runner_interrupts.mojo -- what stops or ends the runner between two looks at the record: a force, an abort, a record or a
# params file that cannot be read or written, a launcher or a switch that fails, and the watcher a start pass leaves to a later run.
# =============================================================================
#
# Held here beside their own files: the two tests of crates/hostkeeper-steps/tests/abort.rs that run the runner between two runs
# (`an_abort_asked_between_two_runs_is_read_before_anything_is_launched` and
# `a_record_the_abort_closed_unstoppable_is_kept_as_it_is`, which test_abort.mojo holds too), the handing off of the watcher of
# crates/hostkeeper-steps/tests/runner.rs, and the tests of the rig's own helpers. A force flagged before any step is the row
# "before any step" of the flag's table of runner_forced.rs, whose every row is in test_runner_forced.mojo
# (`the_runner_checks_the_forced_flag_before_launching_a_step`); `only_an_unfinished_hooked_update_is_flagged` is there too, and
# `close_halted_closes_only_an_unfinished_update` is in test_abort.mojo and test_record_ops.mojo.
#
# New in the Mojo port: the faults of the record store the runner meets (a record that is not readable, a write that fails, a
# params file that is a directory) and of the switch of a first install's removal are each one test, and the clock that flags a
# force at the one moment a test can reach between the end of a step and the wait before its next run is in
# `test_runner_window`.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict

from hostkeeper_steps._sys import chmod, mkdir, lstat
from hostkeeper_steps.fakes import FAIL, OK, PENDING, Flag, Notes, Reply, RunHook
from hostkeeper_steps.launcher import StepCall
from hostkeeper_steps.order import AbortHandle, REASON_ABORTED, REASON_UNSTOPPABLE, RunError
from hostkeeper_steps.record import CrashPoint, Loaded, PARAMS_FILE, REASON_FORCED_OVER, RECORD_FILE, State
from hostkeeper_steps.record_store import CrashGate, RecordStore, WriteFault
from hostkeeper_steps.rig import (
    Rig,
    ScriptedSwitch,
    check_finished,
    expect_steps,
    fin,
    fin_why,
    ok_finished,
    put,
    run_error,
    say,
    strings_text,
)
from hostkeeper_steps.runner import step_runner
from hostkeeper_steps.switch import Toward


def _rig(name: String) raises -> Rig:
    return Rig.new(test_tmpdir(), "runi_" + name)


def _forced_over() -> Verdict:
    return Verdict.failed(Phase.BEFORE_COMMIT, Class.ENVIRONMENT)


# Proves a record that cannot be read stops a run with the record's error (and its text), and an abort asked of it with the same,
# and no step is launched. Catches a record that does not read taken for none.
def test_a_record_that_cannot_be_read_stops_the_run_and_the_abort() raises:
    var rig = _rig("unreadable")
    if rig.place_is_open():
        return
    put(rig.state, String(RECORD_FILE), "{")
    var err = run_error(rig.runner(), rig.order())
    assert_equal(err.kind, RunError.RECORD)
    assert_true("the step record is not readable: " in String(err))
    var kind = -1
    try:
        _ = rig.runner().abort()
    except e:
        kind = e.kind
    assert_equal(kind, RunError.RECORD)
    assert_equal(len(rig.fake.events()), 0)


# Proves a record that cannot be written stops the run with the store's error: the first write fails as a full disk would, and
# nothing is launched. Catches a failed write swallowed.
def test_a_record_that_cannot_be_written_stops_the_run() raises:
    var rig = _rig("unwritable")
    if rig.place_is_open():
        return
    var runner = step_runner(rig.fake.copy(), rig.clock.copy(), rig.store().with_write_fault(WriteFault.at(1, 28)))
    var err = run_error(runner, rig.order())
    assert_equal(err.kind, RunError.RECORD)
    assert_true("cannot use the state directory: " in String(err))
    assert_equal(len(rig.fake.events()), 0)


# Proves a params file that cannot be written stops the run before any record is made, and one that cannot be removed stops the
# answer of a verdict that stands. Catches a params file that fails to write or to go taken for done.
def test_a_params_file_that_cannot_be_written_or_removed_stops_the_run() raises:
    var rig = _rig("params_dir")
    if rig.place_is_open():
        return
    mkdir(rig.store().params_path())
    var err = run_error(rig.runner(), rig.order())
    assert_equal(err.kind, RunError.RECORD)
    assert_true(rig.store().load().kind == Loaded.ABSENT)
    assert_equal(len(rig.fake.events()), 0)

    var rig2 = _rig("params_stays")
    check_finished(rig2.runner().run(rig2.order()), ok_finished())
    mkdir(rig2.store().params_path())
    var again = run_error(rig2.runner(), rig2.order())
    assert_equal(again.kind, RunError.RECORD)


# Proves an update flagged `forced` after its first record was written is closed `Failed`, `forced_over`, before any step is
# launched when the runner next looks, its record is final and flagged, its params file is gone, and the same order again is
# answered from the record. Catches a runner that launches a step for an update a force closed.
def test_a_force_flagged_before_any_step_closes_the_update_on_resume() raises:
    var rig = _rig("forced_resume")
    if rig.place_is_open():
        return
    var points = List[CrashPoint]()
    points.append(CrashPoint.after_write(1))
    assert_equal(run_error(rig.runner_gated(CrashGate.at(points)), rig.order()).kind, RunError.RECORD)
    assert_true(Bool(rig.store().mark_forced()))
    check_finished(rig.runner().run(rig.order()), fin_why(_forced_over(), String(REASON_FORCED_OVER)))
    expect_steps(rig.fake, "")
    var rec = rig.record()
    assert_true(rec.forced)
    assert_true(rec.state.kind == State.FINISHED)
    assert_false(Bool(lstat(rig.store().params_path())))
    check_finished(rig.runner().run(rig.order()), fin_why(_forced_over(), String(REASON_FORCED_OVER)))
    expect_steps(rig.fake, "")


# Proves an abort asked of an update left running between two runs is read before anything is launched: the next run closes it
# `Halt`, `aborted_by_operator`, with no stop and no step. Catches an aborted update whose step is launched again.
def test_an_abort_asked_between_two_runs_is_read_before_anything_is_launched() raises:
    var rig = _rig("abort_between")
    if rig.place_is_open():
        return
    rig.fake.lose(1)
    var runner = rig.runner()
    assert_equal(run_error(runner, rig.order()).kind, RunError.LAUNCH)
    var events = len(rig.fake.events())
    var asked = runner.abort()
    assert_true(Bool(asked))
    assert_true(asked.value().state.kind == State.RUNNING)
    check_finished(runner.run(rig.order()), fin_why(Verdict.halt(), String(REASON_ABORTED)))
    assert_equal(len(rig.fake.events()), events)
    var rec = rig.record()
    assert_true(rec.state.kind == State.FINISHED)
    assert_equal(rec.state.reason.value(), String(REASON_ABORTED))


struct _AbortAndClose(RunHook, Copyable, Movable):
    """Asks the runner to end the update when `step` runs, and closes the record `Halt` as an abort that could not stop the unit
    does (`RecordStore.close_halted`)."""

    var step: Step
    var handle: AbortHandle
    var store: RecordStore

    def __init__(out self, step: Step, handle: AbortHandle, store: RecordStore):
        self.step = step
        self.handle = handle.copy()
        self.store = store.copy()

    def on_run(self, call: StepCall, run: Int):
        if call.invocation.step == self.step:
            try:
                _ = self.handle.ask(self.store)
            except:
                pass
            try:
                _ = self.store.close_halted(REASON_UNSTOPPABLE)
            except:
                pass

    def decide(self, step: Step) -> Optional[Reply]:
        return None


# Proves a record the abort already closed `unstoppable` (its unit could not be stopped) is kept as the abort closed it when the
# step returns, and the update ends `Halt` `unstoppable`, not `aborted_by_operator`. Catches a runner that writes over the record
# an abort closed.
def test_a_record_the_abort_closed_unstoppable_is_kept_as_it_is() raises:
    var rig = _rig("abort_kept")
    if rig.place_is_open():
        return
    var handle = AbortHandle()
    var runner = rig.runner_hooked(_AbortAndClose(Step.PREPARE, handle, rig.store())).with_abort(handle)
    check_finished(runner.run(rig.order()), fin_why(Verdict.halt(), String(REASON_UNSTOPPABLE)))
    expect_steps(rig.fake, "prepare")
    assert_equal(rig.record().state.reason.value(), String(REASON_UNSTOPPABLE))
    assert_false(handle.aborting(1))


# Proves a runner started for a start pass (`run_until_watching`) returns `Succeeded` with the promotion pending as soon as the
# update has reached the watcher, leaves the record in it, answers the same at once when asked again, and a later `run` of the
# same order watches to the end. Catches a start pass held up by a watcher that may run for as long as the promotion ceiling.
def test_a_start_pass_leaves_the_watcher_to_a_later_run() raises:
    var rig = _rig("handoff")
    if rig.place_is_open():
        return
    say(rig.fake, Step.VERIFY, PENDING())
    check_finished(rig.runner().run_until_watching(rig.order()), fin(Verdict.succeeded(True)))
    expect_steps(rig.fake, "prepare cutover verify cleanup")
    assert_true(Bool(rig.record().progress.watching))
    check_finished(rig.runner().run_until_watching(rig.order()), fin(Verdict.succeeded(True)))
    expect_steps(rig.fake, "prepare cutover verify cleanup")
    check_finished(rig.runner().run(rig.order()), ok_finished())
    expect_steps(rig.fake, "prepare cutover verify cleanup verify")


# Proves a watcher whose live `verify` cannot be stopped when another order comes stops the runner with the launcher's error and
# leaves the record as it was, and the order is run once the stop works. Catches a new order that starts beside a `verify` that
# could not be stopped.
def test_a_watcher_that_cannot_be_stopped_stops_the_new_order() raises:
    var rig = _rig("watcher_stop")
    if rig.place_is_open():
        return
    say(rig.fake, Step.VERIFY, PENDING(), PENDING())
    # Run 5 is the first `verify` of the watcher: the updater dies there.
    rig.fake.lose(5)
    assert_equal(run_error(rig.runner(), rig.order()).kind, RunError.LAUNCH)
    var next = rig.order()
    next.target_version = "3.0.0"
    rig.fake.fail_stops(1)
    var err = run_error(rig.runner(), next)
    assert_equal(err.kind, RunError.LAUNCH)
    assert_true("systemd refused" in String(err))
    assert_equal(rig.record().target_version, "2.0.0")
    check_finished(rig.runner().run(next), ok_finished())
    assert_equal(rig.record().target_version, "3.0.0")


# Proves a first install whose hook `rollback` cannot be started and whose package cannot be removed stops the runner with the
# switch's text, and the update is left unfinished at the `rollback`. Catches a failed removal read as a rollback that ended.
def test_a_removal_that_fails_when_the_rollback_cannot_start_stops_the_runner() raises:
    var rig = _rig("removal_unstarted")
    if rig.place_is_open():
        return
    var log = Notes()
    var switch = ScriptedSwitch(log, Flag(True)).failing_only(Toward.BACK, "the package manager is busy")
    var runner = rig.runner_switched(switch^)
    say(rig.fake, Step.VERIFY, FAIL())
    say(rig.fake, Step.ROLLBACK, Reply.no_start())
    var err = run_error(runner, rig.first_install())
    assert_equal(err.kind, RunError.SWITCH)
    assert_equal(err.text, "the package manager is busy")
    assert_equal(
        String(err),
        "the switch before the step failed; nothing ran and the step is still pending: the package manager is busy",
    )
    var rec = rig.record()
    assert_equal(String(rec.step.name()), "rollback")
    assert_false(rec.state.is_finished())


# Proves the rig says why it stops where the place it stands in is open to group or others, where there is no record, where a
# verdict is not the one wanted, and where a run that was to stop ends with a verdict. Catches a helper that passes where the
# test it serves cannot say anything.
def test_the_rig_says_what_it_found() raises:
    var rig = _rig("helpers")
    chmod(rig.root, 0o777)
    assert_true(rig.place_is_open())
    chmod(rig.root, 0o755)

    var none = String()
    try:
        _ = rig.record()
    except e:
        none = String(e)
    assert_equal(none, "no record in " + rig.state)

    var wrong = String()
    try:
        check_finished(ok_finished(), fin(Verdict.halt()))
    except e:
        wrong = String(e)
    assert_true(wrong.startswith("got "))
    assert_true(", want " in wrong)

    var taken = String()
    try:
        _ = run_error(rig.runner(), rig.order())
    except e:
        taken = String(e)
    assert_equal(taken, "taken: the run ended with a verdict")


# Proves the scripted switch notes the record it finds on the confirming call: `record none` where there is no record, `record
# unreadable` where the record does not read. Catches a note that is missing for a record the switch could not read.
def test_the_scripted_switch_notes_a_record_that_is_missing_or_unreadable() raises:
    var rig = _rig("switch_notes")
    var log = Notes()
    var switch = ScriptedSwitch(log, Flag(False)).recording(rig.state)
    try:
        switch.call(Toward.CONFIRMED, rig.order())
    except e:
        assert_true(False, "a switch that is not told to fail does not")
    assert_true("record none" in strings_text(log.lines()))
    put(rig.state, String(RECORD_FILE), "{")
    try:
        switch.call(Toward.CONFIRMED, rig.order())
    except e:
        assert_true(False, "a switch that is not told to fail does not")
    assert_true("record unreadable" in strings_text(log.lines()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
