# =============================================================================
# test_runner_faults.mojo -- the runner when the staged release cannot be read for a moment, when it is not what was verified,
# and when the dead-man could not stop a step.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/runner_faults.rs, every test of it but for one part of one test, which is not ported:
#
#   * the unix socket of `a_changed_untrusted_or_unsupported_release_still_halts`: the file is made by binding a socket at a path
#     inside the release, and the path of a unix socket is at most 107 bytes, which the scratch directory of a test (a path under
#     the build's own tree) does not promise to keep to. A fifo is the other file that is neither a regular file nor a directory,
#     and the test holds that the check refuses it as `Unsupported` and the runner halts, which is the branch the socket takes.
#
# `a_stop_that_fails_after_the_step_ended_still_stops_the_runner` runs on three threads of komira's `fork_join` (the runner, the
# dead-man's tick and the one that lets the held stop end), as test_deadman's `a_stop_under_way_when_the_step_ends_is_waited_for`
# does: the channels of the Rust are atomics the threads wait on with `yield_now`, and nothing waits for a time.
#
# New in the Mojo port: the faults of a check that Rust gives as closures are data (`CheckFault`), each run once here
# (`with_check_fault` with an I/O error, a force flagged at the moment of the check, a record removed at it); the abort the
# runner takes through `AbortHandle`; and the `decide` seam of `RunHook`, which a test uses to answer a step in place of the
# fake's script.
# =============================================================================

from runtime_paths import test_tmpdir
from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict, VerdictKind

from atomic_alias import AtomicI32
from fork_join import ForkJoinBody, fork_join

from hostkeeper_steps._sys import join, mkfifo, real_path, symlink, chmod, yield_now
from hostkeeper_steps.artifact import ArtifactError, Staged
from hostkeeper_steps.deadman import DeadMan, Watch
from hostkeeper_steps.fakes import FAIL, FakeClock, FakeLauncher, Flag, Notes, Reply, RunHook
from hostkeeper_steps.launcher import (
    AdditiveCall,
    LaunchError,
    StepCall,
    StepExit,
    StepLauncher,
    ToolCall,
    ToolExit,
    no_additive,
    no_tool,
)
from hostkeeper_steps.runner import StepRunner, step_runner
from hostkeeper_steps.switch import NoBuiltin, NoSwitch
from hostkeeper_steps.order import AbortHandle, CheckFault, RunError, UpdateOrder
from hostkeeper_steps.record import REASON_FORCED_OVER, Record, State
from hostkeeper_steps.record_store import RecordStore
from hostkeeper_steps.record import Finished
from hostkeeper_steps.rig import (
    Rig,
    check_finished,
    expect_steps,
    failed,
    fin_why,
    ok_finished,
    put,
    run_error,
    steps_text,
    strings_text,
)


def _rig(name: String) raises -> Rig:
    return Rig.new(test_tmpdir(), "runf_" + name)


def _halted() -> Finished:
    return fin_why(Verdict.halt(), "artifact_changed")


def _at(rig: Rig) raises -> Record:
    """The record the state directory holds."""
    return rig.record()


# Proves a release that cannot be read for a moment (out of descriptors) does not halt the service: the runner stops with
# `Unreadable`, writes no verdict, leaves the step pending with nothing run, and the next run checks again and goes on. Catches
# a release that cannot be read being halted for good as `artifact_changed`.
def test_a_release_that_cannot_be_read_is_tried_again_and_never_halts() raises:
    var rig = _rig("io")
    if rig.place_is_open():
        return
    var order = rig.order()
    var runner = rig.runner().with_check_fault(CheckFault.io_once(Step.CUTOVER, 24))
    var err = run_error(runner, order)
    assert_equal(err.kind, RunError.UNREADABLE)
    assert_equal(err.artifact.kind, ArtifactError.IO)
    assert_true("still pending" in String(err))
    assert_false(Bool(runner.last_result()))
    var rec = _at(rig)
    assert_equal(String(rec.step.name()), "cutover")
    assert_equal(rec.state.kind, State.PENDING)
    expect_steps(rig.fake, "prepare")
    assert_equal(len(rig.fake.stops()), 0)

    check_finished(runner.run(order), ok_finished())
    expect_steps(rig.fake, "prepare cutover verify cleanup")


# Proves a tree that changed, that sits in a place others can write, or that holds what is neither a regular file nor a
# directory still halts with `artifact_changed` and runs nothing. Catches a retry that is too wide.
def test_a_changed_untrusted_or_unsupported_release_still_halts() raises:
    var rig = _rig("changed")
    if rig.place_is_open():
        return
    var order = rig.order()
    put(join(rig.new_dir, "lib"), "data", "tampered")
    var raised_order = False
    var kind_order = -1
    try:
        _ = order.staged.check("hook")
    except e:
        raised_order = True
        kind_order = Int(e.kind)
    assert_true(raised_order, "check passed a changed tree")
    assert_equal(kind_order, Int(ArtifactError.CHANGED))
    check_finished(rig.runner().run(order), _halted())
    assert_equal(len(rig.fake.events()), 0)

    var rig2 = _rig("untrusted")
    var order2 = rig2.order()
    chmod(rig2.new_dir, 0o775)
    var raised_order2 = False
    var kind_order2 = -1
    try:
        _ = order2.staged.check("hook")
    except e:
        raised_order2 = True
        kind_order2 = Int(e.kind)
    assert_true(raised_order2, "check passed an open tree")
    assert_equal(kind_order2, Int(ArtifactError.UNTRUSTED))
    check_finished(rig2.runner().run(order2), _halted())
    assert_equal(len(rig2.fake.events()), 0)

    var rig3 = _rig("unsupported")
    var order3 = rig3.order()
    var fifo = join(join(rig3.new_dir, "lib"), "pipe")
    mkfifo(fifo, 0o755)
    chmod(fifo, 0o755)
    var raised_order3 = False
    var kind_order3 = -1
    try:
        _ = order3.staged.check("hook")
    except e:
        raised_order3 = True
        kind_order3 = Int(e.kind)
    assert_true(raised_order3, "check passed a fifo")
    assert_equal(kind_order3, Int(ArtifactError.UNSUPPORTED))
    check_finished(rig3.runner().run(order3), _halted())
    assert_equal(len(rig3.fake.events()), 0)


# Proves a release reached through a link above it is not halted as `artifact_changed`: both releases sealed through a linked
# parent run every step to `Succeeded`, each hook run from the real path and `prepare` given the real path as its artifact; the
# same release with one byte of a file changed still halts with nothing run. Catches a link above the release being taken for a
# change, as every package was on macOS, where `/var` is a link to `/private/var`.
def test_a_release_behind_a_linked_parent_runs_and_a_changed_one_still_halts() raises:
    var rig = _rig("linked")
    if rig.place_is_open():
        return
    var linked = join(rig.root, "var")
    symlink(rig.root, linked)
    var order = rig.order()
    order.staged = Staged.seal(join(linked, "new"))
    order.previous = Optional[Staged](Staged.seal(join(linked, "old")))
    assert_equal(order.staged.dir(), join(rig.root, "new"))
    check_finished(rig.runner().run(order), ok_finished())
    expect_steps(rig.fake, "prepare cutover verify cleanup")
    var runs = rig.fake.runs()
    for i in range(len(runs)):
        assert_equal(runs[i].executable, join(join(rig.root, "new"), "hook"))
        if runs[i].step == Step.PREPARE:
            assert_equal(runs[i].artifact.value(), join(rig.root, "new"))
        else:
            assert_false(Bool(runs[i].artifact))

    var rig2 = _rig("linked_changed")
    var linked2 = join(rig2.root, "var")
    symlink(rig2.root, linked2)
    var order2 = rig2.order()
    order2.staged = Staged.seal(join(linked2, "new"))
    put(join(rig2.new_dir, "lib"), "data", "nex")
    var raised_order2 = False
    var kind_order2 = -1
    try:
        _ = order2.staged.check("hook")
    except e:
        raised_order2 = True
        kind_order2 = Int(e.kind)
    assert_true(raised_order2, "check passed a changed tree")
    assert_equal(kind_order2, Int(ArtifactError.CHANGED))
    check_finished(rig2.runner().run(order2), _halted())
    assert_equal(len(rig2.fake.events()), 0)


struct _TickAtBound(RunHook, Copyable, Movable):
    """When `cutover` is first run, the clock moves to its bound and the dead-man ticks: its stop fails."""

    var man: DeadMan[FakeLauncher, FakeClock]
    var clock: FakeClock
    var first: Flag
    var ticked_with_error: Flag

    def __init__(out self, var man: DeadMan[FakeLauncher, FakeClock], clock: FakeClock, first: Flag, errored: Flag):
        self.man = man^
        self.clock = clock.copy()
        self.first = first.copy()
        self.ticked_with_error = errored.copy()

    def on_run(self, call: StepCall, run: Int):
        if call.invocation.step == Step.CUTOVER and self.first.swap(False):
            self.clock.advance(call.bound.secs)
            try:
                _ = self.man.tick()
            except:
                self.ticked_with_error.set(True)

    def decide(self, step: Step) -> Optional[Reply]:
        return None


# Proves a stop that failed is not dropped: when the dead-man cannot stop a step at its bound and the step then ends, the runner
# stops with `Unstopped` and does not read the step's exit, the record still holds the step as running, and the next run stops
# the unit by name and runs the step again. Catches a failed stop being dropped.
def test_a_step_the_dead_man_could_not_stop_is_left_running() raises:
    var rig = _rig("unstopped")
    if rig.place_is_open():
        return
    var watch = Watch()
    var man = DeadMan(watch.copy(), rig.fake.copy(), rig.clock.copy())
    var first = Flag(True)
    var errored = Flag(False)
    var runner = rig.runner_hooked(_TickAtBound(man^, rig.clock, first, errored)).with_watch(watch)
    rig.fake.fail_stops(1)
    var err = run_error(runner, rig.order())
    assert_equal(err.kind, RunError.UNSTOPPED)
    assert_equal(err.text, "updater-svc-cutover-1")
    assert_true("could not stop" in String(err))
    assert_false(first.get())
    assert_true(errored.get())
    var rec = _at(rig)
    assert_equal(String(rec.step.name()), "cutover")
    assert_equal(rec.state.kind, State.RUNNING)
    assert_equal(strings_text(rig.fake.stops()), "updater-svc-cutover-1")

    check_finished(runner.run(rig.order()), ok_finished())
    assert_equal(strings_text(rig.fake.stops()), "updater-svc-cutover-1|updater-svc-cutover-1")
    expect_steps(rig.fake, "prepare cutover cutover verify cleanup")


# Proves a force flagged at the moment the release of a step is checked closes the update `Failed`, `forced_over`, and launches
# nothing from that step on. Catches a check made after the flag that goes on to launch.
def test_a_force_flagged_at_the_check_closes_the_update_before_the_step() raises:
    var rig = _rig("forced_at_check")
    if rig.place_is_open():
        return
    var runner = rig.runner().with_check_fault(CheckFault.mark_forced(Step.CUTOVER, rig.state))
    var got = runner.run(rig.order())
    assert_equal(got.verdict.kind, VerdictKind.FAILED)
    assert_equal(got.reason.value(), REASON_FORCED_OVER)
    expect_steps(rig.fake, "prepare")


# Proves a record removed at the moment of a check is written again from the runner's memory by the next write, and the update
# goes on to its verdict. Catches a vanished record being read as a flag or as an error.
def test_a_record_removed_at_the_check_is_written_again() raises:
    var rig = _rig("removed_at_check")
    if rig.place_is_open():
        return
    var path = join(rig.state, "step-record.json")
    var runner = rig.runner().with_check_fault(CheckFault.remove_file(Step.CUTOVER, path))
    check_finished(runner.run(rig.order()), ok_finished())
    expect_steps(rig.fake, "prepare cutover verify cleanup")


struct _AbortAt(RunHook, Copyable, Movable):
    """Asks the runner to end the update when `step` is run."""

    var step: Step
    var handle: AbortHandle
    var store: RecordStore
    var asked: Flag

    def __init__(out self, step: Step, handle: AbortHandle, store: RecordStore, asked: Flag):
        self.step = step
        self.handle = handle.copy()
        self.store = store.copy()
        self.asked = asked.copy()

    def on_run(self, call: StepCall, run: Int):
        if call.invocation.step == self.step:
            try:
                if self.handle.ask(self.store):
                    self.asked.set(True)
            except:
                pass

    def decide(self, step: Step) -> Optional[Reply]:
        return None


# Proves an abort asked while a step runs closes the update `Halt`, `aborted_by_operator`, and launches nothing after that step;
# an abort with no update under way asks nothing. Catches an abort that runs `rollback` or `cleanup`, or one that is lost.
def test_an_abort_asked_during_a_step_halts_the_update_after_it() raises:
    var rig = _rig("abort")
    if rig.place_is_open():
        return
    var handle = AbortHandle()
    assert_false(Bool(rig.runner().with_abort(handle).abort()))
    var asked = Flag(False)
    var runner = rig.runner_hooked(_AbortAt(Step.CUTOVER, handle, rig.store(), asked)).with_abort(handle)
    check_finished(runner.run(rig.order()), fin_why(Verdict.halt(), "aborted_by_operator"))
    assert_true(asked.get())
    expect_steps(rig.fake, "prepare cutover")
    assert_false(handle.aborting(1))
    assert_false(Bool(runner.abort()))


struct _Decide(RunHook, Copyable, Movable):
    """Answers `step` with a failure in place of the fake's script, and notes each step run."""

    var step: Step
    var notes: Notes

    def __init__(out self, step: Step, notes: Notes):
        self.step = step
        self.notes = notes.copy()

    def on_run(self, call: StepCall, run: Int):
        self.notes.add("run " + String(call.invocation.step.name()) + " " + String(run))

    def decide(self, step: Step) -> Optional[Reply]:
        if step == self.step:
            return Optional[Reply](FAIL())
        return None


# Proves the hook seam: the hook is told of each run in order with its number, and its answer takes the place of the fake's
# script (here a failing `verify`, which rolls back). Catches a hook that is not called, or whose answer is ignored.
def test_a_hook_sees_every_run_and_may_answer_a_step() raises:
    var rig = _rig("hook")
    if rig.place_is_open():
        return
    var notes = Notes()
    var runner = rig.runner_hooked(_Decide(Step.VERIFY, notes))
    check_finished(runner.run(rig.order()), failed(Phase.GATE_RELEASE, Class.RELEASE))
    assert_equal(strings_text(notes.lines()), "run prepare 1|run cutover 2|run verify 3|run rollback 4")
    expect_steps(rig.fake, "prepare cutover verify rollback")


# Proves the shared flag and notes are handles: a copy sees what another sets and adds, and `swap` returns what was there.
# Catches a copy that has its own state.
def test_a_flag_and_notes_are_shared_by_their_copies() raises:
    var flag = Flag(False)
    var other = flag.copy()
    other.set(True)
    assert_true(flag.get())
    assert_true(flag.swap(False))
    assert_false(other.get())
    var notes = Notes()
    var more = notes.copy()
    more.add("a")
    notes.add("b")
    assert_equal(strings_text(notes.lines()), "a|b")



struct _HeldCells(Movable):
    """What the three threads of `_HeldRunBody` tell each other: `tick` is what the dead-man's tick said (-1 not yet, 0 stopped
    nothing, 1 stopped, 2 failed); the others are 0 until the thing they name has happened."""

    var go: AtomicI32
    var begun: AtomicI32
    var released: AtomicI32
    var tick: AtomicI32

    def __init__(out self):
        self.go = AtomicI32(Int32(0))
        self.begun = AtomicI32(Int32(0))
        self.released = AtomicI32(Int32(0))
        self.tick = AtomicI32(Int32(-1))


struct _HeldFirstStop(StepLauncher, Copyable, Movable):
    """The rig's launcher, but the first run of `cutover` moves the clock to its bound, lets the dead-man tick and waits until the
    stop has begun, and the first stop says when it has begun and ends, with `systemd refused`, only when it is let."""

    var fake: FakeLauncher
    var clock: FakeClock
    var first: Flag
    var held: Flag
    var cells: ArcPointer[_HeldCells]

    def __init__(out self, fake: FakeLauncher, clock: FakeClock, cells: ArcPointer[_HeldCells]):
        self.fake = fake.copy()
        self.clock = clock.copy()
        self.first = Flag(True)
        self.held = Flag(True)
        self.cells = cells.copy()

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        if call.invocation.step == Step.CUTOVER and self.first.swap(False):
            self.clock.advance(call.bound.secs)
            self.cells[].go.store(Int32(1))
            while self.cells[].begun.load() == Int32(0):
                yield_now()
        return self.fake.run(call)

    def stop(self, unit: String) raises LaunchError:
        if self.held.swap(False):
            self.cells[].begun.store(Int32(1))
            while self.cells[].released.load() == Int32(0):
                yield_now()
            raise LaunchError.launcher("systemd refused")
        self.fake.stop(unit)

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        raise no_additive(call)

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        raise no_tool(call)


def _tick_code(man: DeadMan[_HeldFirstStop, FakeClock]) -> Int32:
    try:
        if man.tick():
            return Int32(1)
        return Int32(0)
    except:
        return Int32(2)


struct _HeldRunBody(ForkJoinBody):
    """Three threads: 0 runs the order twice (what it saw it notes), 1 ticks the dead-man once the step is at its bound, and 2
    lets the held stop fail once the runner is seen waiting for it in `Watch.disarm`."""

    var rig: Rig
    var order: UpdateOrder
    var cells: ArcPointer[_HeldCells]
    var watch: Watch
    var notes: Notes
    var runner: StepRunner[_HeldFirstStop, FakeClock, NoSwitch, NoBuiltin]
    var man: DeadMan[_HeldFirstStop, FakeClock]

    def __init__(out self, rig: Rig, var order: UpdateOrder, cells: ArcPointer[_HeldCells], notes: Notes):
        var launcher = _HeldFirstStop(rig.fake, rig.clock, cells)
        var runner = step_runner(launcher.copy(), rig.clock.copy(), rig.store())
        var watch = runner.watch()
        self.man = DeadMan(watch, launcher^, rig.clock.copy())
        self.watch = watch^
        self.runner = runner^
        self.rig = rig.copy()
        self.order = order^
        self.cells = cells.copy()
        self.notes = notes.copy()

    def _between(self):
        try:
            var rec = self.rig.record()
            var running = String("not running")
            if rec.state.kind == State.RUNNING:
                running = "running"
            self.notes.add(
                "between: "
                + String(rec.step.name())
                + " "
                + running
                + " | "
                + steps_text(self.rig.fake.steps())
                + " | stops "
                + String(len(self.rig.fake.stops()))
            )
        except e:
            self.notes.add("between: no record: " + String(e))

    def run(self, tid: Int) raises:
        if tid == 0:
            try:
                _ = self.runner.run(self.order)
                self.notes.add("first: ended with a verdict")
            except e:
                self.notes.add(
                    "first: kind "
                    + String(e.kind)
                    + " unit "
                    + e.text
                    + " refused "
                    + String(e.launch == LaunchError.launcher("systemd refused"))
                )
            self._between()
            var second = String("not succeeded")
            try:
                var got = self.runner.run(self.order)
                if got == ok_finished():
                    second = "succeeded"
            except e:
                second = "error " + String(e)
            self.notes.add("second: " + second)
            self.notes.add(
                "after: " + steps_text(self.rig.fake.steps()) + " | stops " + strings_text(self.rig.fake.stops())
            )
        elif tid == 1:
            while self.cells[].go.load() == Int32(0):
                yield_now()
            self.cells[].tick.store(_tick_code(self.man))
        else:
            while not self.watch.disarm_waiting():
                yield_now()
            self.cells[].released.store(Int32(1))


# Proves the outcome of a stop that is under way when the step ends is not lost: the dead-man is in its stop of `cutover` when the
# step's run returns, the runner waits for that stop (it is let fail only once the runner is seen waiting in `Watch.disarm`) and
# stops with `Unstopped` carrying `systemd refused`, the record still holds `cutover` as running with nothing stopped by name, the
# dead-man's tick failed, and the next run stops the unit by name and runs `cutover` again to `Succeeded`. Nothing waits for a
# time, and a runner that does not wait never lets the stop end. Catches the outcome of a stop under way lost when the step ends
# meanwhile.
def test_a_stop_that_fails_after_the_step_ended_still_stops_the_runner() raises:
    var rig = _rig("stop_under_way")
    if rig.place_is_open():
        return
    var cells = ArcPointer[_HeldCells](_HeldCells())
    var notes = Notes()
    var body = _HeldRunBody(rig, rig.order(), cells, notes)
    fork_join(body, 3)
    assert_equal(cells[].tick.load(), Int32(2))
    var lines = notes.lines()
    assert_equal(len(lines), 4)
    assert_equal(lines[0], "first: kind 8 unit updater-svc-cutover-1 refused True")
    assert_equal(lines[1], "between: cutover running | prepare cutover | stops 0")
    assert_equal(lines[2], "second: succeeded")
    assert_equal(
        lines[3], "after: prepare cutover cutover verify cleanup | stops updater-svc-cutover-1"
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
