# =============================================================================
# test_abort.mojo -- the runner's abort and the record's close of an aborted update: an abort is read before any step is
# launched and when a step returns, nothing more is launched, the update is closed `Halt` with the reason the design names, a
# record the abort already closed is kept as it is, and an abort never ends another update.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/abort.rs: every test of it is here. The closure the Rust tests hang on the fake
# launcher (`on_run`, holding the runner in an `Arc<OnceLock>`) is a `RunHook` holding the runner's `AbortHandle`, which the
# runner is given back with `with_abort` (the hook holds what it needs of the runner, never the runner); the dead-man the Rust
# test holds in the closure is a `DeadMan` the hook holds, over the `Watch` given back with `with_watch`. What a Rust closure
# asserts inside the run, the hook notes (`Notes`) and the test asserts after the run.
#
# Files read, staged from //crates/hostkeeper-steps:tests/fixtures/aborted under golden/aborted: finished.json.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step, Verdict

from hostkeeper_steps._sys import join, lstat, read_text
from hostkeeper_steps.deadman import DeadMan, Watch
from hostkeeper_steps.fakes import FAIL, FakeClock, FakeLauncher, Notes, Reply, RunHook, scratch
from hostkeeper_steps.launcher import StepCall
from hostkeeper_steps.order import AbortHandle, REASON_ABORTED, REASON_HALT_CLEARED, REASON_UNSTOPPABLE, RunError
from hostkeeper_steps.record import Finished, Loaded, RECORD_FILE, State
from hostkeeper_steps.record_store import RecordStore
from hostkeeper_steps.rig import (
    Rig,
    check_finished,
    expect_steps,
    fin_why,
    put,
    run_error,
    say,
    strings_text,
)


def _rig(name: String) raises -> Rig:
    return Rig.new(test_tmpdir(), "abort_" + name)


def _halt_state(reason: String) -> State:
    return State.finished(Verdict.halt(), Optional[String](reason.copy()))


def _halt(reason: String) -> Finished:
    return fin_why(Verdict.halt(), reason)


struct _AskAt(RunHook, Copyable, Movable):
    """Asks the runner to end the update when `step` is run, and notes what the ask gave back (`asked running` for the record as
    it stood, running). When `close` is set, closes the record `Halt` `unstoppable` right after, as an abort that could not
    stop the unit does."""

    var step: Step
    var handle: AbortHandle
    var store: RecordStore
    var notes: Notes
    var close: Bool

    def __init__(out self, step: Step, handle: AbortHandle, store: RecordStore, notes: Notes, close: Bool = False):
        self.step = step
        self.handle = handle.copy()
        self.store = store.copy()
        self.notes = notes.copy()
        self.close = close

    def on_run(self, call: StepCall, run: Int):
        if call.invocation.step != self.step:
            return
        try:
            var asked = self.handle.ask(self.store)
            if asked and asked.value().state.kind == State.RUNNING:
                self.notes.add("asked running")
            else:
                self.notes.add("asked other")
        except:
            self.notes.add("ask failed")
        if self.close:
            try:
                _ = self.store.close_halted(REASON_UNSTOPPABLE)
                self.notes.add("closed")
            except:
                self.notes.add("close failed")

    def decide(self, step: Step) -> Optional[Reply]:
        return None


struct _TickThenAsk(RunHook, Copyable, Movable):
    """When `prepare` is run, the clock moves past its bound and the dead-man ticks (its stop fails), and then the runner is asked
    to end the update."""

    var man: DeadMan[FakeLauncher, FakeClock]
    var clock: FakeClock
    var handle: AbortHandle
    var store: RecordStore
    var notes: Notes

    def __init__(
        out self,
        var man: DeadMan[FakeLauncher, FakeClock],
        clock: FakeClock,
        handle: AbortHandle,
        store: RecordStore,
        notes: Notes,
    ):
        self.man = man^
        self.clock = clock.copy()
        self.handle = handle.copy()
        self.store = store.copy()
        self.notes = notes.copy()

    def on_run(self, call: StepCall, run: Int):
        if call.invocation.step != Step.PREPARE:
            return
        self.clock.advance(601)
        try:
            _ = self.man.tick()
            self.notes.add("tick stopped")
        except:
            self.notes.add("tick failed")
        try:
            _ = self.handle.ask(self.store)
            self.notes.add("asked")
        except:
            self.notes.add("ask failed")

    def decide(self, step: Step) -> Optional[Reply]:
        return None


# Proves the two reasons are the exact wire tokens of the design. Catches either spelling renamed: coordinators and operators
# match on them.
def test_abort_reasons_are_the_exact_tokens_in_the_design() raises:
    assert_equal(String(REASON_ABORTED), "aborted_by_operator")
    assert_equal(String(REASON_UNSTOPPABLE), "unstoppable")


# Proves an abort asked while `prepare` runs is read as the step returns: no other step runs, the update ends `Halt`
# `aborted_by_operator`, the record says so (at `prepare`), and the params file is gone. Catches an abort read only after the
# next step is launched, or a `rollback` or `cleanup` run for an aborted update.
def test_an_abort_asked_during_a_step_ends_the_update_as_the_step_returns() raises:
    var rig = _rig("during")
    if rig.place_is_open():
        return
    var handle = AbortHandle()
    var notes = Notes()
    var runner = rig.runner_hooked(_AskAt(Step.PREPARE, handle, rig.store(), notes)).with_abort(handle)
    check_finished(runner.run(rig.order()), _halt(String(REASON_ABORTED)))
    assert_equal(strings_text(notes.lines()), "asked running")
    expect_steps(rig.fake, "prepare")
    var rec = rig.record()
    assert_true(rec.state == _halt_state(String(REASON_ABORTED)))
    assert_equal(String(rec.step.name()), "prepare")
    assert_false(Bool(lstat(rig.store().params_path())))


# Proves an update left `running` by a launcher that failed and aborted between two runs is closed `Halt` by the next run before
# it stops or launches anything. Catches an abort of an update that is not running lost, or one that launches its step again.
def test_an_abort_asked_between_two_runs_is_read_before_anything_is_launched() raises:
    var rig = _rig("between_runs")
    if rig.place_is_open():
        return
    rig.fake.lose(1)
    var runner = rig.runner()
    assert_equal(run_error(runner, rig.order()).kind, RunError.LAUNCH)
    var events = len(rig.fake.events())
    var asked = runner.abort()
    assert_true(Bool(asked))
    assert_true(asked.value().state.kind == State.RUNNING)
    check_finished(runner.run(rig.order()), _halt(String(REASON_ABORTED)))
    assert_equal(len(rig.fake.events()), events)
    assert_true(rig.record().state == _halt_state(String(REASON_ABORTED)))


# Proves a record the abort closed `unstoppable` (its unit could not be stopped) is kept as the abort closed it, both when the
# step returns and when the runner next looks: the update ends `Halt` `unstoppable`, and the second time the bytes of the record
# are unchanged. Catches a runner that writes over the record an abort closed.
def test_a_record_the_abort_closed_unstoppable_is_kept_as_it_is() raises:
    var rig = _rig("kept_in_step")
    if rig.place_is_open():
        return
    var handle = AbortHandle()
    var notes = Notes()
    var runner = rig.runner_hooked(_AskAt(Step.PREPARE, handle, rig.store(), notes, True)).with_abort(handle)
    check_finished(runner.run(rig.order()), _halt(String(REASON_UNSTOPPABLE)))
    assert_equal(strings_text(notes.lines()), "asked running|closed")
    expect_steps(rig.fake, "prepare")
    assert_true(rig.record().state == _halt_state(String(REASON_UNSTOPPABLE)))

    var rig2 = _rig("kept_between")
    rig2.fake.lose(1)
    var runner2 = rig2.runner()
    _ = run_error(runner2, rig2.order())
    _ = runner2.abort()
    _ = rig2.store().close_halted(String(REASON_UNSTOPPABLE))
    var before = read_text(join(rig2.state, String(RECORD_FILE)))
    check_finished(runner2.run(rig2.order()), _halt(String(REASON_UNSTOPPABLE)))
    assert_equal(read_text(join(rig2.state, String(RECORD_FILE))), before)


# Proves an aborted step the dead-man could not stop ends `Halt` `aborted_by_operator`, not `Unstopped`: the dead-man's stop at
# the bound fails, the abort is asked, and the abort wins. Catches an abort lost to the dead-man's failed stop.
def test_an_aborted_step_the_dead_man_could_not_stop_ends_aborted_not_unstopped() raises:
    var rig = _rig("deadman")
    if rig.place_is_open():
        return
    var watch = Watch()
    var man = DeadMan(watch.copy(), rig.fake.copy(), rig.clock.copy())
    var handle = AbortHandle()
    var notes = Notes()
    rig.fake.fail_stops(1)
    var hook = _TickThenAsk(man^, rig.clock, handle, rig.store(), notes)
    var runner = rig.runner_hooked(hook^).with_watch(watch).with_abort(handle)
    check_finished(runner.run(rig.order()), _halt(String(REASON_ABORTED)))
    assert_equal(strings_text(notes.lines()), "tick failed|asked")
    expect_steps(rig.fake, "prepare")


# Proves an abort asked for the update of generation 1 and never read (its record was closed for it) does not end the update of
# generation 2 that runs after the halt is cleared. Catches an abort that reaches another update.
def test_an_abort_never_ends_another_update() raises:
    var rig = _rig("other")
    if rig.place_is_open():
        return
    rig.fake.lose(1)
    var runner = rig.runner()
    _ = run_error(runner, rig.order())
    _ = runner.abort()
    _ = rig.store().close_halted(String(REASON_UNSTOPPABLE))
    assert_true(runner.clear_halt())
    var want = State.finished(Verdict.deferred(None), Optional[String](String(REASON_HALT_CLEARED)))
    assert_true(rig.record().state == want)
    var ended = runner.run(rig.order())
    assert_true(ended.verdict == Verdict.succeeded(False))
    assert_equal(rig.record().generation, UInt64(2))


# Proves an abort asks nothing of an update that is not there to end: no record, a finished one and one of a newer schema each
# ask nothing, one that does not read is an error, and a later update runs to its end. Catches an abort of nothing that asks
# something, or one that hides a record that does not read.
def test_an_abort_with_no_unfinished_update_asks_nothing() raises:
    var rig = _rig("nothing")
    if rig.place_is_open():
        return
    var runner = rig.runner()
    assert_false(Bool(runner.abort()))
    var ended = runner.run(rig.order())
    assert_true(ended.verdict == Verdict.succeeded(False))
    assert_false(Bool(runner.abort()))
    put(rig.state, String(RECORD_FILE), '{"schema": 9}')
    assert_false(Bool(runner.abort()))
    put(rig.state, String(RECORD_FILE), "{")
    var raised = False
    try:
        _ = runner.abort()
    except e:
        raised = True
        assert_equal(e.kind, RunError.RECORD)
    assert_true(raised)


# Proves a close only closes an unfinished update: an absent record closes nothing; an unfinished one is closed `Halt` with the
# reason given and nothing else of it changes; one already finished is returned as it is, byte for byte; a newer one is left.
# Catches a close that rewrites an ended update or one a newer daemon wrote.
def test_close_halted_closes_only_an_unfinished_update() raises:
    var rig = _rig("close_halted")
    if rig.place_is_open():
        return
    var store = rig.store()
    assert_false(Bool(store.close_halted(String(REASON_ABORTED))))
    rig.fake.lose(1)
    _ = run_error(rig.runner(), rig.order())
    var running = rig.record()
    var made = store.close_halted(String(REASON_ABORTED))
    assert_true(Bool(made))
    var closed = made.take()
    assert_true(closed.state == _halt_state(String(REASON_ABORTED)))
    assert_equal(closed.generation, running.generation)
    assert_true(closed.step == running.step)
    assert_true(rig.record() == closed)
    var before = read_text(join(rig.state, String(RECORD_FILE)))
    var again = store.close_halted(String(REASON_UNSTOPPABLE))
    assert_true(Bool(again))
    assert_true(again.value().state == _halt_state(String(REASON_ABORTED)))
    assert_equal(read_text(join(rig.state, String(RECORD_FILE))), before)

    var dir = scratch(test_tmpdir(), "abort_close_halted_newer")
    put(dir, String(RECORD_FILE), '{"schema": 9}')
    assert_false(Bool(RecordStore(dir).close_halted(String(REASON_ABORTED))))
    assert_equal(read_text(join(dir, String(RECORD_FILE))), '{"schema": 9}')


# Proves the report of an aborted step is not read: the step's exit (a failure, which would run `rollback`) is ignored, and no
# step follows it. Catches an abort that reads a step's report.
def test_an_aborted_steps_report_is_not_read() raises:
    var rig = _rig("report")
    if rig.place_is_open():
        return
    var handle = AbortHandle()
    var notes = Notes()
    say(rig.fake, Step.PREPARE, FAIL())
    var runner = rig.runner_hooked(_AskAt(Step.PREPARE, handle, rig.store(), notes)).with_abort(handle)
    check_finished(runner.run(rig.order()), _halt(String(REASON_ABORTED)))
    assert_equal(len(rig.fake.runs()), 1)


# Proves a record closed `Halt` with the reason `aborted_by_operator`, as an earlier release wrote it (a committed fixture of
# schema 1, never regenerated), loads with the record reader and is written back as it was, so that a reader of schema 1 written
# before the abort existed reads it too. Catches the abort's reason made a field of its own or a value an older reader refuses.
def test_a_record_with_the_abort_reason_loads_under_the_previous_reader() raises:
    var dir = scratch(test_tmpdir(), "abort_fixture")
    var text = read_text("golden/aborted/finished.json")
    put(dir, String(RECORD_FILE), text)
    var loaded = RecordStore(dir).load()
    assert_equal(loaded.kind, Loaded.CURRENT)
    var rec = loaded.record.take()
    assert_equal(rec.schema, UInt32(1))
    assert_true(rec.state == _halt_state(String(REASON_ABORTED)))
    var out = scratch(test_tmpdir(), "abort_fixture_out")
    RecordStore(out).save(rec)
    var written = read_text(join(out, String(RECORD_FILE)))
    assert_true(written == text or written + "\n" == text)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
