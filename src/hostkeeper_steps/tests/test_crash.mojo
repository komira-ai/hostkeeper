# =============================================================================
# test_crash.mojo -- the updater killed at every boundary of a full update, and resumed: the end is the same.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/crash.rs, every test of it. The boundaries are every point of every write of the step
# record (before it touched the disk, after it was durable: the record store's `CrashGate`) and every run of a step the updater
# dies in the middle of, with the step's unit left alive (`FakeLauncher.lose`). Each scenario is played once uninterrupted, then
# once per boundary.
#
# Changes from the Rust: the effect the Rust hangs on the fake launcher (`on_run`, which reads the record at each run) and the
# decision of the world about a `verify` that is pending until it is cleaned up (`reply_with`) are one `RunHook`, `_Watch`, which
# every runner of a scenario is given (the Rust hangs them on the one fake, which every runner shares); what it sees it notes
# (`Notes`) and the test asserts after the run, as a hook cannot fail a test itself. The gate that stops at a point (or at none) is
# `CrashGate.at()` (`CrashGate.never()` for none), the highest write number of the uninterrupted play is the gate's `before_writes`,
# and a step run twice for the same attempt and watcher is found by comparing the notes of the runs pairwise. A scenario's rigs
# reuse one directory (`Rig.new()` removes what an earlier one left), so a sweep does not leave a directory for each boundary.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite

from hostkeeper_hook import Step

from hostkeeper_steps.fakes import DEFER, FAIL, IRREVERSIBLE_OK, OK, PENDING, FakeClock, Flag, HookedFake, Notes, Reply, RunHook
from hostkeeper_steps.launcher import StepCall
from hostkeeper_steps.record import CrashPoint, Finished, Loaded, State
from hostkeeper_steps.record_store import CrashGate, RecordStore
from hostkeeper_steps.rig import Rig, say, say_n, steps_text
from hostkeeper_steps.runner import StepRunner
from hostkeeper_steps.switch import NoBuiltin, NoSwitch


comptime _SUCCESS = 0
comptime _VERIFY_FAILS = 1
comptime _COMMIT_THEN_VERIFY_FAILS = 2
comptime _DEFERRED_VERIFY = 3
comptime _PENDING_PROMOTION = 4


def _kind_name(kind: Int) -> String:
    """The scenario as Rust's `Debug` writes it."""
    if kind == _SUCCESS:
        return "Success"
    if kind == _VERIFY_FAILS:
        return "VerifyFails"
    if kind == _COMMIT_THEN_VERIFY_FAILS:
        return "CommitThenVerifyFails"
    if kind == _DEFERRED_VERIFY:
        return "DeferredVerify"
    return "PendingPromotion"


struct _Watch(RunHook, Copyable, Movable):
    """Watches every run start: the record must say the step is `running`, and what it says of the step (its name, its attempt,
    whether a watcher is on) is noted in `keys`; what is wrong is noted in `bad`. In the scenario of a promotion pending until it
    is cleaned up, it answers `verify` as pending until a `cleanup` has been run."""

    var state: String
    var pending_until_cleaned: Bool
    var cleaned: Flag
    var keys: Notes
    var bad: Notes

    def __init__(out self, state: String, pending_until_cleaned: Bool):
        self.state = state.copy()
        self.pending_until_cleaned = pending_until_cleaned
        self.cleaned = Flag()
        self.keys = Notes()
        self.bad = Notes()

    def on_run(self, call: StepCall, run: Int):
        if call.invocation.step == Step.CLEANUP:
            self.cleaned.set(True)
        try:
            var loaded = RecordStore(self.state).load()
            if loaded.kind != Loaded.CURRENT:
                self.bad.add("run " + String(run) + ": the record is not one the runner reads")
                return
            ref rec = loaded.record.value()
            if rec.state.kind != State.RUNNING:
                self.bad.add("run " + String(run) + ": the record does not say the step is running")
            var watching = 0
            if rec.progress.watching:
                watching = 1
            self.keys.add(String(call.invocation.step.name()) + " " + String(Int(rec.attempt)) + " " + String(watching))
        except e:
            self.bad.add("run " + String(run) + ": " + String(e))

    def decide(self, step: Step) -> Optional[Reply]:
        if self.pending_until_cleaned and step == Step.VERIFY and not self.cleaned.get():
            return Optional[Reply](PENDING())
        return None


def _arm(rig: Rig, kind: Int) -> _Watch:
    """Plays the scenario on the rig's fake, and gives what watches every run start."""
    if kind == _VERIFY_FAILS:
        say_n(rig.fake, Step.VERIFY, FAIL(), 4)
    elif kind == _COMMIT_THEN_VERIFY_FAILS:
        say_n(rig.fake, Step.CUTOVER, IRREVERSIBLE_OK(), 3)
        say_n(rig.fake, Step.VERIFY, FAIL(), 4)
    elif kind == _DEFERRED_VERIFY:
        say(rig.fake, Step.VERIFY, DEFER(), OK())
    return _Watch(rig.state, kind == _PENDING_PROMOTION)


def _plain(rig: Rig, watch: _Watch) -> StepRunner[HookedFake[_Watch], FakeClock, NoSwitch, NoBuiltin]:
    """A runner of the rig's launcher with the watch hung on it, and a store with no gate."""
    return rig.runner_hooked(watch.copy())


def _gated(
    rig: Rig, watch: _Watch, gate: CrashGate
) -> StepRunner[HookedFake[_Watch], FakeClock, NoSwitch, NoBuiltin]:
    """A runner of the rig's launcher with the watch hung on it, and a store the gate stops."""
    return StepRunner(
        HookedFake(rig.fake, watch.copy()), rig.clock.copy(), rig.store().with_crash_gate(gate), NoSwitch(), NoBuiltin()
    )


def _sequence(rig: Rig) -> String:
    """The steps run, a step run again straight after itself counted once."""
    var steps = rig.fake.steps()
    var out = List[Step]()
    for i in range(len(steps)):
        if i == 0 or steps[i] != steps[i - 1]:
            out.append(steps[i])
    return steps_text(out)


struct _Baseline(Movable):
    """What an uninterrupted play ended as, and went through."""

    var done: Finished
    var writes: Int
    var runs: Int
    var steps: String

    def __init__(out self, var done: Finished, writes: Int, runs: Int, var steps: String):
        self.done = done^
        self.writes = writes
        self.runs = runs
        self.steps = steps^


def _rig(kind: Int) raises -> Rig:
    return Rig.new(test_tmpdir(), "crash_" + _kind_name(kind))


def _baseline(rig: Rig, kind: Int) raises -> _Baseline:
    """The scenario played once, with a gate that stops nowhere and counts the writes."""
    var watch = _arm(rig, kind)
    var gate = CrashGate.never()
    var done = _gated(rig, watch, gate).run(rig.order())
    if len(watch.bad.lines()) > 0:
        raise Error(_kind_name(kind) + " uninterrupted: " + watch.bad.lines()[0])
    return _Baseline(done^, gate.before_writes(), len(rig.fake.runs()), _sequence(rig))


def _crash_once(kind: Int, at: Optional[CrashPoint], lose_run: Int, want: _Baseline) raises:
    """The scenario played with the updater killed at `at` (a point of a write) or in its run number `lose_run` (when it is not
    0), then restarted: the end is the baseline's."""
    var rig = _rig(kind)
    var watch = _arm(rig, kind)
    rig.fake.lose(lose_run)
    var order = rig.order()
    var what = _kind_name(kind) + " killed at "
    if at:
        what += String(at.value())
    else:
        what += "no point"
    what += " / run " + String(lose_run)
    var points = List[CrashPoint]()
    if at:
        points.append(at.value())
    var got = Optional[Finished](None)
    try:
        got = Optional[Finished](_gated(rig, watch, CrashGate.at(points)).run(order))
    except:
        # The updater died. A restart asks what the last update ended as, and runs the order again only when it did not end.
        got = _plain(rig, watch).last_result()
        if not got:
            got = Optional[Finished](_plain(rig, watch).run(order))
    if got.value() != want.done:
        raise Error(what + ": ended as " + String(got.value()) + ", want " + String(want.done))
    var steps = _sequence(rig)
    if steps != want.steps:
        raise Error(what + ": ran " + steps + ", want " + want.steps)
    if len(watch.bad.lines()) > 0:
        raise Error(what + ": " + watch.bad.lines()[0])
    var keys = watch.keys.lines()
    for i in range(len(keys)):
        for j in range(i + 1, len(keys)):
            if keys[i] == keys[j]:
                raise Error("a step recorded done ran again: " + what + " (" + keys[i] + ")")
    if lose_run != 0:
        # The step the updater died in had its unit stopped by name before anything went on.
        if len(rig.fake.stops()) != 1:
            raise Error(what + ": " + String(len(rig.fake.stops())) + " stops, want 1")


def _sweep(kind: Int) raises:
    """The scenario uninterrupted, then killed before and after every write of the record and in every run."""
    var base = _rig(kind)
    if base.place_is_open():
        return
    var want = _baseline(base, kind)
    if want.writes < 8 or want.runs < 4:
        raise Error(_kind_name(kind) + ": " + String(want.writes) + " writes, " + String(want.runs) + " runs")
    for n in range(1, want.writes + 1):
        _crash_once(kind, Optional[CrashPoint](CrashPoint.before_write(UInt64(n))), 0, want)
        _crash_once(kind, Optional[CrashPoint](CrashPoint.after_write(UInt64(n))), 0, want)
    for run in range(1, want.runs + 1):
        _crash_once(kind, None, run, want)


# Proves a clean update killed at any boundary ends as it would have: the verdict, the steps run and the runs of a step each
# once for an attempt and a watcher are those of the uninterrupted update. Catches a resume that goes somewhere an uninterrupted
# update does not.
def test_a_successful_update_resumes_from_every_boundary() raises:
    _sweep(_SUCCESS)


# Proves killed at any boundary of an update whose `verify` fails, the update still rolls back and ends `Failed`. Catches a
# resume that loses a rollback.
def test_a_rolled_back_update_resumes_from_every_boundary() raises:
    _sweep(_VERIFY_FAILS)


# Proves killed at any boundary after `cutover` said `reversible: false`, the verdict is still `after_commit`. Catches a resume
# that forgets the commit.
def test_a_committed_update_resumes_from_every_boundary() raises:
    _sweep(_COMMIT_THEN_VERIFY_FAILS)


# Proves a `verify` that defers once, and one that reports a pending promotion, end as they would have after a kill at any
# boundary. Catches a resume that loses a deferral or a watcher.
def test_deferred_and_watched_updates_resume_from_every_boundary() raises:
    _sweep(_DEFERRED_VERIFY)
    _sweep(_PENDING_PROMOTION)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
