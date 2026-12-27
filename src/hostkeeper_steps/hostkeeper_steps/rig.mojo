# =============================================================================
# rig.mojo -- what the tests of the runner stand on: two staged releases, a state directory, a clock and a launcher, and the
# helpers the tests share.
# =============================================================================
#
# The port of the `Rig` of crates/hostkeeper-steps/tests/support/mod.rs (its `FakeClock`, `Reply`, `Event` and `Fake` are in
# `fakes`). `Rig.new(base, name)` stages `new/` and `old/` (each with a `hook` of `#!hook new`, `#!hook old` and a `lib/data` of
# `new`, `old`) and a state directory `state/` at mode 0700, in a fresh directory `rig_<name>` below `base`, which a test takes
# from `runtime_paths.test_tmpdir()` (the library does not import it; the tests and the README's examples do).
#
# Deviations from the Rust: the rig's runners are generic (`StepRunner` takes its four ports as parameters), so `runner()` is the
# runner with no switch and no built-in port over the rig's clock and fake launcher, and `runner_switched`, `runner_built`,
# `runner_hooked` and `runner_hooked_switched` are the ones with a port or a hook (`fakes.RunHook`); `Rig.place_is_open` says
# when the place the rig stands in is one `Staged.check` refuses by itself (as `test_artifact` does), so that a test says why and
# stops; a list of steps, units or seconds is compared as text (`steps_text`, `strings_text`, `secs_text`); `say` and `say_n`
# script the replies of a step without a list literal.
# =============================================================================

from libc.path_calls import FileKind
from std.testing import assert_equal

from hostkeeper_hook import Class, Params, Phase, Scalar, Step, Verdict

from hostkeeper_steps._sys import chmod, geteuid, join, lstat, mkdir, real_path, write_atomic
from hostkeeper_steps.artifact import Staged
from hostkeeper_steps.clock import StepClock
from hostkeeper_steps.fakes import Event, FakeClock, FakeLauncher, Flag, HookedFake, Notes, Reply, RunHook, scratch
from hostkeeper_steps.launcher import Bound, StepCall, StepExit, StepLauncher, builtin_exit
from hostkeeper_steps.order import Bounds, RunError, UpdateOrder
from hostkeeper_steps.record import Finished, Loaded, Record, State
from hostkeeper_steps.record_store import CrashGate, RecordStore
from hostkeeper_steps.runner import StepRunner, step_runner
from hostkeeper_hook import Step
from hostkeeper_steps.switch import BuiltinPort, NoBuiltin, NoSwitch, SwitchError, SwitchPort, Toward


def put(dir: String, name: String, text: String) raises:
    """Writes the file `name` of `dir` with `text`, at 0644."""
    write_atomic(dir, name, text.as_bytes())
    chmod(join(dir, name), 0o644)


def repeat(text: String, times: Int) -> String:
    """`text` written `times` times."""
    var out = String()
    for _ in range(times):
        out += text
    return out^


def _stage(dir: String, text: String) raises:
    """A release of the rig: a `hook` and a `lib/data`, in directories at 0755."""
    mkdir(dir)
    chmod(dir, 0o755)
    var lib = join(dir, "lib")
    mkdir(lib)
    chmod(lib, 0o755)
    put(dir, "hook", "#!hook " + text + "\n")
    put(lib, "data", text)


struct Rig(Copyable, Movable):
    """Two staged releases, a state directory, a clock and a launcher."""

    var root: String
    """The directory of the rig, at its real path."""
    var new_dir: String
    """The staged release the order names."""
    var old_dir: String
    """The release being replaced."""
    var state: String
    """The state directory, at 0700."""
    var clock: FakeClock
    var fake: FakeLauncher

    def __init__(out self, root: String, new_dir: String, old_dir: String, state: String):
        self.root = root.copy()
        self.new_dir = new_dir.copy()
        self.old_dir = old_dir.copy()
        self.state = state.copy()
        self.clock = FakeClock()
        self.fake = FakeLauncher()

    @staticmethod
    def new(base: String, name: String) raises -> Rig:
        """A new rig in the directory `rig_<name>` below `base`, which an earlier run's is removed from first."""
        var root = real_path(scratch(base, "rig_" + name))
        chmod(root, 0o755)
        var new_dir = join(root, "new")
        var old_dir = join(root, "old")
        var state = join(root, "state")
        _stage(new_dir, "new")
        _stage(old_dir, "old")
        mkdir(state)
        chmod(state, 0o700)
        return Rig(root, new_dir, old_dir, state)

    def place_is_open(self) raises -> Bool:
        """Whether the rig, or a directory above it, is not a directory closed to group and others and owned by this user or
        root: `Staged.check` refuses such a place by itself, so the tests that pass it cannot pass there. Says why, as a
        skip does."""
        var me = geteuid()
        var parts = List[String]()
        for piece in self.root.split("/"):
            var part = String(piece)
            if part.byte_length() > 0:
                parts.append(part^)
        var at = String("/")
        var i = 0
        while True:
            var found = lstat(at)
            var closed = False
            if found:
                var st = found.value()
                closed = st.kind == FileKind.DIRECTORY and (st.mode & 0o022) == 0 and (st.uid == me or st.uid == 0)
            if not closed:
                print("skipped: " + at + " is not a directory closed to group and others and owned by this user or root")
                return True
            if i == len(parts):
                return False
            at = join(at, parts[i])
            i += 1

    @staticmethod
    def bounds() -> Bounds:
        """The bounds of the rig's order."""
        return Bounds(600, 300, 1000, 600, 1300, 1600, 3600, 3, 600)

    def order(self) raises -> UpdateOrder:
        """The update of `svc` to `2.0.0` from `1.0.0`: the new release sealed, the old one the previous."""
        var declared = Params()
        declared.insert("promotion_bound_secs", Scalar.integer(900))
        return UpdateOrder(
            "svc",
            "2.0.0",
            Optional[String]("1.0.0"),
            repeat("ab", 32),
            Staged.seal(self.new_dir),
            Optional[Staged](Staged.seal(self.old_dir)),
            "hook",
            List[String](),
            None,
            Rig.bounds(),
            declared^,
            None,
            None,
            False,
        )

    def first_install(self) raises -> UpdateOrder:
        """The order of the rig as a first install: no release to go back to."""
        var order = self.order()
        order.previous = None
        order.previous_version = None
        return order^

    def store(self) -> RecordStore:
        """The record store of the rig's state directory."""
        return RecordStore(self.state)

    def runner(self) -> StepRunner[FakeLauncher, FakeClock, NoSwitch, NoBuiltin]:
        """A runner of the rig's launcher and clock, with no switch and no built-in port."""
        return step_runner(self.fake.copy(), self.clock.copy(), self.store())

    def runner_gated(self, gate: CrashGate) -> StepRunner[FakeLauncher, FakeClock, NoSwitch, NoBuiltin]:
        """A runner whose store stops where `gate` says."""
        return step_runner(self.fake.copy(), self.clock.copy(), self.store().with_crash_gate(gate))

    def runner_switched[S: SwitchPort](self, var switch: S) -> StepRunner[FakeLauncher, FakeClock, S, NoBuiltin]:
        """A runner whose switch is `switch`."""
        return StepRunner(self.fake.copy(), self.clock.copy(), self.store(), switch^, NoBuiltin())

    def runner_built[B: BuiltinPort](self, var builtin: B) -> StepRunner[FakeLauncher, FakeClock, NoSwitch, B]:
        """A runner whose built-in port is `builtin`."""
        return StepRunner(self.fake.copy(), self.clock.copy(), self.store(), NoSwitch(), builtin^)

    def runner_hooked[H: RunHook](self, var hook: H) -> StepRunner[HookedFake[H], FakeClock, NoSwitch, NoBuiltin]:
        """A runner whose launcher is the rig's fake with `hook` hung on its runs."""
        return StepRunner(HookedFake(self.fake, hook^), self.clock.copy(), self.store(), NoSwitch(), NoBuiltin())

    def runner_hooked_switched[
        H: RunHook, S: SwitchPort
    ](self, var hook: H, var switch: S) -> StepRunner[HookedFake[H], FakeClock, S, NoBuiltin]:
        """A runner whose launcher is the rig's fake with `hook` hung on its runs, and whose switch is `switch`."""
        return StepRunner(HookedFake(self.fake, hook^), self.clock.copy(), self.store(), switch^, NoBuiltin())

    def record(self) raises -> Record:
        """The record the state directory holds; raises when there is none the runner reads."""
        var loaded = self.store().load()
        if loaded.kind != Loaded.CURRENT:
            raise Error("no record in " + self.state)
        return loaded.record.take()


def fin(verdict: Verdict) -> Finished:
    """`verdict` with no reason."""
    return Finished(verdict.copy(), None)


def fin_why(verdict: Verdict, reason: String) -> Finished:
    """`verdict` with `reason`."""
    return Finished(verdict.copy(), Optional[String](reason.copy()))


def failed(phase: Phase, class_: Class) -> Finished:
    """`Failed` in `phase` of `class_`, with no reason."""
    return fin(Verdict.failed(phase, class_))


def ok_finished() -> Finished:
    """`Succeeded` with no promotion pending and no reason."""
    return fin(Verdict.succeeded(False))


def check_finished(got: Finished, want: Finished) raises:
    """Raises, with both, when `got` is not `want`."""
    if got != want:
        raise Error("got " + String(got) + ", want " + String(want))


def steps_text(steps: List[Step]) -> String:
    """The names of `steps`, separated by a space."""
    var out = String()
    for i in range(len(steps)):
        if i > 0:
            out += " "
        out += String(steps[i].name())
    return out^


def strings_text(items: List[String]) -> String:
    """`items`, separated by a bar."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += "|"
        out += items[i]
    return out^


def secs_text(items: List[UInt64]) -> String:
    """`items`, separated by a space."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += " "
        out += String(items[i])
    return out^


def expect_steps(fake: FakeLauncher, want: String) raises:
    """Raises when the steps the fake ran are not `want` (their names, separated by a space)."""
    assert_equal(steps_text(fake.steps()), want)


def expect_slept(clock: FakeClock, want: String) raises:
    """Raises when the waits of the clock are not `want` (the seconds, separated by a space)."""
    assert_equal(secs_text(clock.slept()), want)


def run_once(rig: Rig) raises -> Finished:
    """Runs the rig's order on a new runner."""
    return rig.runner().run(rig.order())


def run_error[
    L: StepLauncher, C: StepClock, S: SwitchPort, B: BuiltinPort
](runner: StepRunner[L, C, S, B], order: UpdateOrder) raises -> RunError:
    """The error `run` of `order` stops with; raises when it ends with a verdict."""
    try:
        _ = runner.run(order)
    except e:
        return e.copy()
    raise Error("taken: the run ended with a verdict")


def _push(mut replies: List[Reply], reply: Reply):
    replies.append(reply.copy())


def say(fake: FakeLauncher, step: Step, a: Reply):
    """The replies of `step`: `a`, then success."""
    var replies = List[Reply]()
    _push(replies, a)
    fake.say(step, replies^)


def say(fake: FakeLauncher, step: Step, a: Reply, b: Reply):
    """The replies of `step`: `a`, `b`, then success."""
    var replies = List[Reply]()
    _push(replies, a)
    _push(replies, b)
    fake.say(step, replies^)


def say(fake: FakeLauncher, step: Step, a: Reply, b: Reply, c: Reply):
    """The replies of `step`: `a`, `b`, `c`, then success."""
    var replies = List[Reply]()
    _push(replies, a)
    _push(replies, b)
    _push(replies, c)
    fake.say(step, replies^)


def say(fake: FakeLauncher, step: Step, a: Reply, b: Reply, c: Reply, d: Reply):
    """The replies of `step`: `a`, `b`, `c`, `d`, then success."""
    var replies = List[Reply]()
    _push(replies, a)
    _push(replies, b)
    _push(replies, c)
    _push(replies, d)
    fake.say(step, replies^)


def say_n(fake: FakeLauncher, step: Step, reply: Reply, times: Int):
    """The replies of `step`: `reply` `times` times, then success."""
    var replies = List[Reply]()
    for _ in range(times):
        _push(replies, reply)
    fake.say(step, replies^)


def units_of(runs: List[Event]) -> List[String]:
    """The units the runs were made in."""
    var out = List[String]()
    for i in range(len(runs)):
        out.append(runs[i].unit.copy())
    return out^


struct RunLog(RunHook, Copyable, Movable):
    """Notes `run <step>` for each run of a step; when it has a trip, sets the flag as that step is run."""

    var notes: Notes
    var has_trip: Bool
    var trip_step: Step
    var trip: Flag

    def __init__(out self, notes: Notes):
        self.notes = notes.copy()
        self.has_trip = False
        self.trip_step = Step.PREPARE
        self.trip = Flag()

    def __init__(out self, notes: Notes, trip_step: Step, trip: Flag):
        self.notes = notes.copy()
        self.has_trip = True
        self.trip_step = trip_step
        self.trip = trip.copy()

    def on_run(self, call: StepCall, run: Int):
        self.notes.add("run " + String(call.invocation.step.name()))
        if self.has_trip and call.invocation.step == self.trip_step:
            self.trip.set(True)

    def decide(self, step: Step) -> Optional[Reply]:
        return None


struct ScriptedSwitch(SwitchPort, Copyable, Movable):
    """A switch that notes each call as `switch <toward>` (with the target version when `with_target`), and does what it is told:
    fails, with `fail_text`, while `failing` is set (for one direction only when `fail_only` is set); ends the step with
    `end_exit` for the direction `end_toward` (once only when `end_once`); and on `Toward.CONFIRMED` notes the step of the
    record the state directory holds and whether it is `done` (`record_dir`)."""

    var log: Notes
    var failing: Flag
    var fail_text: String
    var fail_only: Optional[Toward]
    var end_toward: Optional[Toward]
    var end_exit: StepExit
    var end_once: Bool
    var end_armed: Flag
    var record_dir: Optional[String]
    var with_target: Bool

    def __init__(out self, log: Notes, failing: Flag, with_target: Bool = False):
        self.log = log.copy()
        self.failing = failing.copy()
        self.fail_text = "the link could not be made"
        self.fail_only = None
        self.end_toward = None
        self.end_exit = StepExit(None, None, List[String]())
        self.end_once = False
        self.end_armed = Flag(True)
        self.record_dir = None
        self.with_target = with_target

    def ending(var self, toward: Toward, code: Optional[Int], line: Optional[String], once: Bool = False) -> Self:
        """The same switch, ending the step with `code` and `line` when called toward `toward`."""
        self.end_toward = Optional[Toward](toward)
        self.end_exit = StepExit(code, line.copy(), List[String]())
        self.end_once = once
        return self^

    def failing_only(var self, toward: Toward, text: String) -> Self:
        """The same switch, failing with `text` for `toward` alone."""
        self.fail_only = Optional[Toward](toward)
        self.fail_text = text.copy()
        return self^

    def recording(var self, state_dir: String) -> Self:
        """The same switch, noting the record on `Toward.CONFIRMED`."""
        self.record_dir = Optional[String](state_dir.copy())
        return self^

    def call(self, toward: Toward, order: UpdateOrder) raises SwitchError:
        var line = "switch " + String(toward)
        if self.with_target:
            line += " " + order.target_version
        self.log.add(line)
        if self.record_dir and toward == Toward.CONFIRMED:
            try:
                var loaded = RecordStore(self.record_dir.value()).load()
                if loaded.kind == Loaded.CURRENT:
                    ref rec = loaded.record.value()
                    var kind = "done" if rec.state.kind == State.DONE else "other"
                    self.log.add("record " + String(rec.step.name()) + " " + kind)
                else:
                    self.log.add("record none")
            except:
                self.log.add("record unreadable")
        if self.end_toward and toward == self.end_toward.value():
            if not self.end_once or self.end_armed.swap(False):
                raise SwitchError.ended(self.end_exit)
        if self.failing.get() and (not self.fail_only or toward == self.fail_only.value()):
            raise SwitchError.failed(self.fail_text)


struct ScriptedBuiltin(BuiltinPort, Copyable, Movable):
    """A built-in port that notes `<step> <service> <bound secs>` for each call and answers a code and a last line of the
    step named (`answer_step`), the built-in exit for every other."""

    var calls: Notes
    var answer_step: Optional[Step]
    var answer: StepExit

    def __init__(out self, calls: Notes):
        self.calls = calls.copy()
        self.answer_step = None
        self.answer = builtin_exit()

    def answering(var self, step: Step, code: Int, line: String) -> Self:
        """The same port, answering `step` with `code` and `line`."""
        self.answer_step = Optional[Step](step)
        self.answer = StepExit(Optional[Int](code), Optional[String](line.copy()), List[String]())
        return self^

    def run(self, step: Step, order: UpdateOrder, bound: Bound) -> StepExit:
        self.calls.add(String(step.name()) + " " + order.service + " " + String(bound.secs))
        if self.answer_step and step == self.answer_step.value():
            return self.answer.copy()
        return builtin_exit()
