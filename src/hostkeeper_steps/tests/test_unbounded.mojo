# =============================================================================
# test_unbounded.mojo -- a `prepare` declared unbounded in its manifest (`prepare = 0`): launched under the updater's ceiling
# (`PREPARE_CEILING_SECS`), stopped there by the dead-man, and read as a deferral with the reason `prepare_ceiling`; resumed
# after a crash by stopping its unit first. Every other step keeps its bound, and a `prepare` with a bound of its own keeps it.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/unbounded.rs: every test of it is here. The closures the Rust tests hang on the
# fake launcher are `RunHook`s (the dead-man the Rust closure holds in an `Arc` is a `DeadMan` the hook holds, over the `Watch`
# given back to the runner with `with_watch`); what a closure asserts inside the run, the hook notes (`Notes`) and the test
# asserts after the run. The record the Rust test reads as a `serde_json::Value` while `prepare` runs is read through the store,
# and the member `unbounded`, which is not written when it is false, is looked for in the file's text.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict

from hostkeeper_steps._sys import join, read_text
from hostkeeper_steps.ceiling import PREPARE_CEILING_SECS, REASON_PREPARE_CEILING
from hostkeeper_steps.deadman import DeadMan, Watch
from hostkeeper_steps.fakes import Event, FAIL, FakeClock, FakeLauncher, Flag, Notes, Reply, RunHook
from hostkeeper_steps.launcher import Bound, LaunchError, StepCall
from hostkeeper_steps.order import Bounds, RunError, UpdateOrder
from hostkeeper_steps.record import Finished, RECORD_FILE, State
from hostkeeper_steps.record_store import RecordStore
from hostkeeper_steps.rig import Rig, check_finished, expect_steps, run_error, say, strings_text


def _rig(name: String) raises -> Rig:
    return Rig.new(test_tmpdir(), "unb_" + name)


def _at_ceiling() -> Finished:
    """The end of an update whose `prepare` reached the ceiling."""
    return Finished(Verdict.deferred(None), Optional[String](String(REASON_PREPARE_CEILING)))


def _bounds_run(rig: Rig) -> String:
    """The bound each step was run with, in order: `<step> <seconds>` (`unbounded` for none), separated by a bar."""
    var runs = rig.fake.runs()
    var out = String()
    for i in range(len(runs)):
        if i > 0:
            out += "|"
        out += String(runs[i].step.name()) + " "
        if runs[i].bound.is_unbounded:
            out += "unbounded"
        else:
            out += String(runs[i].bound.secs)
    return out^


def _ceiling_order(rig: Rig) raises -> UpdateOrder:
    """The rig's order with `prepare = 0`."""
    var order = rig.order()
    order.bounds.prepare_secs = 0
    return order^


struct _ReadRecord(RunHook, Copyable, Movable):
    """When `prepare` runs, notes what the record on disk says: that its state is `running`, that `unbounded` is not written,
    and that its deadline is the start plus the ceiling."""

    var state_dir: String
    var notes: Notes

    def __init__(out self, state_dir: String, notes: Notes):
        self.state_dir = state_dir.copy()
        self.notes = notes.copy()

    def on_run(self, call: StepCall, run: Int):
        if call.invocation.step != Step.PREPARE:
            return
        try:
            var text = read_text(join(self.state_dir, String(RECORD_FILE)))
            if '"unbounded"' in text:
                self.notes.add("unbounded written")
            else:
                self.notes.add("unbounded absent")
        except e:
            self.notes.add("unreadable: " + String(e))
        try:
            var loaded = RecordStore(self.state_dir).load()
            ref state = loaded.record.value().state
            if state.kind == State.RUNNING:
                self.notes.add("running")
            else:
                self.notes.add("not running")
            if state.deadline_secs == state.started.mono_secs + PREPARE_CEILING_SECS:
                self.notes.add("deadline at the ceiling")
            else:
                self.notes.add("deadline " + String(state.deadline_secs))
        except e:
            self.notes.add("unreadable: " + String(e))

    def decide(self, step: Step) -> Optional[Reply]:
        return None


struct _NeverReturns(RunHook, Copyable, Movable):
    """Makes the first `prepare` a hook that never returns: while it runs, the clock moves to one second before the ceiling,
    where the dead-man stops nothing, and then to the ceiling, where it stops the step's unit. Notes what each tick said."""

    var man: DeadMan[FakeLauncher, FakeClock]
    var clock: FakeClock
    var first: Flag
    var notes: Notes

    def __init__(out self, var man: DeadMan[FakeLauncher, FakeClock], clock: FakeClock, notes: Notes):
        self.man = man^
        self.clock = clock.copy()
        self.first = Flag(True)
        self.notes = notes.copy()

    def on_run(self, call: StepCall, run: Int):
        if call.invocation.step != Step.PREPARE or not self.first.swap(False):
            return
        self.clock.advance(PREPARE_CEILING_SECS - 1)
        try:
            self.notes.add("one second before the ceiling: " + String(self.man.tick()))
        except:
            self.notes.add("tick failed")
        self.clock.advance(1)
        try:
            self.notes.add("at the ceiling: " + String(self.man.tick()))
        except:
            self.notes.add("tick failed")

    def decide(self, step: Step) -> Optional[Reply]:
        return None


struct _Advance(RunHook, Copyable, Movable):
    """Moves the clock by `secs` while `prepare` runs."""

    var clock: FakeClock
    var secs: UInt64

    def __init__(out self, clock: FakeClock, secs: UInt64):
        self.clock = clock.copy()
        self.secs = secs

    def on_run(self, call: StepCall, run: Int):
        if call.invocation.step == Step.PREPARE:
            self.clock.advance(self.secs)

    def decide(self, step: Step) -> Optional[Reply]:
        return None


# Proves 0 is the ceiling for `prepare` alone: the ceiling is an hour, a `prepare` of 0 is bound by it, a step of 0 that is
# none is not started, and a bound of its own is kept. Catches a ceiling other than the hour the PR states, the unbounded form
# left for `prepare`, or a 0 of another step read as the ceiling.
def test_only_a_prepare_of_zero_takes_the_ceiling() raises:
    assert_equal(PREPARE_CEILING_SECS, UInt64(3600))
    var base = Rig.bounds()
    var zero = Bounds(
        0,
        0,
        0,
        0,
        0,
        base.verify_deadline_secs,
        base.promotion_ceiling_secs,
        base.cleanup_retries,
        base.rollback_defer_secs,
    )
    var ceiling = zero.bound(Step.PREPARE)
    assert_true(Bool(ceiling))
    assert_true(ceiling.value() == Bound(False, 3600))
    var others = List[Step]()
    others.append(Step.CUTOVER)
    others.append(Step.VERIFY)
    others.append(Step.ROLLBACK)
    others.append(Step.CLEANUP)
    for i in range(len(others)):
        assert_false(Bool(zero.bound(others[i])), String(others[i].name()))
    assert_true(base.bound(Step.PREPARE).value() == Bound(False, 600))
    assert_true(base.bound(Step.CLEANUP).value() == Bound(False, 1300))


# Proves a `prepare = 0` is run once under the ceiling, recorded `running` with `unbounded` false (not written) and its start
# plus the ceiling as the deadline, and every later step keeps its own bound. Catches a `prepare = 0` launched with no bound
# (`RuntimeMaxSec=infinity`, the dead-man not armed), or recorded as unbounded.
def test_a_prepare_of_zero_is_launched_and_recorded_under_the_ceiling() raises:
    var rig = _rig("launch")
    if rig.place_is_open():
        return
    var notes = Notes()
    var runner = rig.runner_hooked(_ReadRecord(rig.state, notes))
    var got = runner.run(_ceiling_order(rig))
    assert_true(got.verdict == Verdict.succeeded(False))
    assert_equal(strings_text(notes.lines()), "unbounded absent|running|deadline at the ceiling")
    assert_equal(_bounds_run(rig), "prepare 3600|cutover 300|verify 1000|cleanup 1300")


# Proves a `prepare = 0` that never returns is stopped by the dead-man at the ceiling and not a second before, `rollback` runs to
# undo what it did, and the update ends `Deferred` with the reason `prepare_ceiling` and no wait of its own (the coordinator's
# back-off decides); nothing after `rollback` runs. Catches a hook that sleeps for ever holding the update for ever, and one
# stopped at the ceiling reported as a failure of the release.
def test_a_prepare_that_never_returns_ends_deferred_at_the_ceiling() raises:
    var rig = _rig("forever")
    if rig.place_is_open():
        return
    var watch = Watch()
    var man = DeadMan(watch.copy(), rig.fake.copy(), rig.clock.copy())
    var notes = Notes()
    say(rig.fake, Step.PREPARE, Reply.killed())
    var runner = rig.runner_hooked(_NeverReturns(man^, rig.clock, notes)).with_watch(watch)
    check_finished(runner.run(_ceiling_order(rig)), _at_ceiling())
    assert_equal(strings_text(notes.lines()), "one second before the ceiling: False|at the ceiling: True")
    assert_equal(strings_text(rig.fake.stops()), "updater-svc-prepare-1")
    expect_steps(rig.fake, "prepare rollback")


# Proves the ceiling's reading does not leak to a `prepare` that ended by itself, or to one with a bound of its own: a
# `prepare = 0` that fails (exit 1) before the ceiling is a failure; one killed before it (no code, a second early) is a failure
# too; a `prepare` of 600 s stopped at its own bound is a failure as before, not a deferral. Catches a deferral read where the
# ceiling was not reached.
def test_only_a_prepare_of_zero_stopped_at_the_ceiling_reads_as_deferred() raises:
    var failure = Verdict.failed(Phase.BEFORE_COMMIT, Class.RELEASE)
    var rig = _rig("fails")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, FAIL())
    var got = rig.runner().run(_ceiling_order(rig))
    assert_true(got.verdict == failure)
    assert_false(Bool(got.reason))

    var rig2 = _rig("early_kill")
    say(rig2.fake, Step.PREPARE, Reply.killed())
    var early = rig2.runner_hooked(_Advance(rig2.clock, PREPARE_CEILING_SECS - 1))
    var got2 = early.run(_ceiling_order(rig2))
    assert_true(got2.verdict == failure)
    assert_false(Bool(got2.reason))

    var rig3 = _rig("own_bound")
    say(rig3.fake, Step.PREPARE, Reply.killed())
    var own = rig3.runner_hooked(_Advance(rig3.clock, 600))
    var got3 = own.run(rig3.order())
    assert_true(got3.verdict == failure)
    assert_false(Bool(got3.reason))


# Proves a crash under the ceiling does not lose it: the updater dies while a `prepare = 0` runs (the record keeps it running,
# not unbounded, with the deadline at the ceiling, at its attempt 1), and the next run stops the unit by name once, runs
# `prepare` again under the same unit name and the ceiling again, and, when that one never returns either, ends deferred at the
# ceiling. Catches a crash under the ceiling that loses it.
def test_a_crashed_prepare_is_resumed_under_the_ceiling() raises:
    var rig = _rig("resume")
    if rig.place_is_open():
        return
    var order = _ceiling_order(rig)
    rig.fake.lose(1)
    var err = run_error(rig.runner(), order)
    assert_equal(err.kind, RunError.LAUNCH)
    assert_equal(err.launch.kind, LaunchError.LAUNCHER)
    assert_equal(err.launch.message, "the updater died")
    var rec = rig.record()
    assert_equal(rec.state.kind, State.RUNNING)
    assert_false(rec.state.unbounded)
    assert_equal(rec.state.deadline_secs, rec.state.started.mono_secs + PREPARE_CEILING_SECS)
    assert_true(rec.step == Step.PREPARE)
    assert_equal(rec.attempt, UInt32(1))

    rig.fake.clear()
    var watch = Watch()
    var man = DeadMan(watch.copy(), rig.fake.copy(), rig.clock.copy())
    var notes = Notes()
    say(rig.fake, Step.PREPARE, Reply.killed())
    var runner = rig.runner_hooked(_NeverReturns(man^, rig.clock, notes)).with_watch(watch)
    check_finished(runner.run(order), _at_ceiling())
    var events = rig.fake.events()
    assert_equal(events[0].kind, Event.STOP)
    assert_equal(events[0].unit, "updater-svc-prepare-1")
    assert_equal(events[1].kind, Event.RUN)
    assert_true(events[1].step == Step.PREPARE)
    assert_equal(events[1].unit, "updater-svc-prepare-1")
    assert_true(events[1].bound == Bound(False, PREPARE_CEILING_SECS))
    assert_equal(strings_text(rig.fake.stops()), "updater-svc-prepare-1|updater-svc-prepare-1")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
