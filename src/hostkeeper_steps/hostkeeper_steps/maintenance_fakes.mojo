# =============================================================================
# maintenance_fakes.mojo -- what the tests of `run_maintenance_step` stand on: a launcher that plays one additive run.
# =============================================================================
#
# The port of the `Seen` and `Scripted` of crates/hostkeeper-steps/tests/maintenance.rs (and its `exit`, `run` and `run_with`
# helpers). `ScriptedAdditive` is a handle (copies share one state behind an `ArcPointer` and a spin lock, as `fakes.FakeLauncher`
# does): each `run_additive` appends what it was asked, moves the shared `FakeClock` by a scripted number of seconds, and answers the
# one scripted result, an exit or a `LaunchError`. A second launch raises `LaunchError.launcher("one launch per script")` where the
# Rust `expect`s. `run` raises `LaunchError.launcher` naming the rule ("a maintenance step is an additive step: `run` is never
# called") and counts the call, so a test asserts `runs() == 0` (the Rust panics); `run_tool` raises `no_tool(call)`.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_steps.fakes import FakeClock
from hostkeeper_steps.launcher import (
    AdditiveCall,
    Bound,
    LaunchError,
    StepCall,
    StepExit,
    StepLauncher,
    ToolCall,
    ToolExit,
    no_tool,
)
from hostkeeper_steps.maintenance_step import MaintenanceCall, MaintenanceExit, MaintenanceStep, run_maintenance_step


comptime YEAR: UInt64 = 365 * 24 * 3600
"""A year, in seconds."""


struct Seen(Copyable, Equatable, Movable, Writable):
    """What the launcher was asked in one additive run."""

    var service: String
    var step: String
    var hook_args: List[String]
    var params: String
    var executable: String
    var unit: String
    var bound: Bound

    def __init__(
        out self,
        service: String,
        step: String,
        var hook_args: List[String],
        params: String,
        executable: String,
        unit: String,
        bound: Bound,
    ):
        self.service = service.copy()
        self.step = step.copy()
        self.hook_args = hook_args^
        self.params = params.copy()
        self.executable = executable.copy()
        self.unit = unit.copy()
        self.bound = bound

    def __eq__(self, other: Self) -> Bool:
        if len(self.hook_args) != len(other.hook_args):
            return False
        for i in range(len(self.hook_args)):
            if self.hook_args[i] != other.hook_args[i]:
                return False
        return (
            self.service == other.service
            and self.step == other.step
            and self.params == other.params
            and self.executable == other.executable
            and self.unit == other.unit
            and self.bound == other.bound
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Seen { service: ", self.service, ", step: ", self.step, ", hook_args: [")
        for i in range(len(self.hook_args)):
            if i > 0:
                writer.write(", ")
            writer.write('"', self.hook_args[i], '"')
        writer.write("], params: ", self.params, ", executable: ", self.executable, ", unit: ", self.unit)
        writer.write(", bound: ", self.bound, " }")


def exit_of(code: Optional[Int]) -> StepExit:
    """An exit with `code`, no last line and no standard error (the Rust `exit`)."""
    return StepExit(code, None, List[String]())


def exit_with_line(code: Int, var line: String) -> StepExit:
    """An exit with `code` whose last line is `line`."""
    return StepExit(Optional[Int](code), Optional[String](line^), List[String]())


struct _Scripted(Movable):
    var lock: SpinMutex
    var clock: FakeClock
    var advance: UInt64
    var answer: Optional[StepExit]
    var error: Optional[LaunchError]
    var seen: List[Seen]
    var stops: List[String]
    var runs: Int
    var launched: Bool

    def __init__(out self, clock: FakeClock, advance: UInt64, var answer: Optional[StepExit], var error: Optional[LaunchError]):
        self.lock = SpinMutex()
        self.clock = clock.copy()
        self.advance = advance
        self.answer = answer^
        self.error = error^
        self.seen = List[Seen]()
        self.stops = List[String]()
        self.runs = 0
        self.launched = False


struct ScriptedAdditive(StepLauncher, Copyable, Movable):
    """A launcher that records additive runs, moves a shared clock during each and answers one scripted result."""

    var _state: ArcPointer[_Scripted]

    def __init__(out self, clock: FakeClock, advance: UInt64, var answer: StepExit):
        """Answers `answer` after moving `clock` by `advance` seconds."""
        self._state = ArcPointer[_Scripted](_Scripted(clock, advance, Optional[StepExit](answer^), None))

    @staticmethod
    def failing(clock: FakeClock, advance: UInt64, var error: LaunchError) -> ScriptedAdditive:
        """Answers `error` (raised) after moving `clock` by `advance` seconds."""
        var launcher = ScriptedAdditive(clock, advance, exit_of(None))
        launcher._state[].answer = None
        launcher._state[].error = Optional[LaunchError](error^)
        return launcher^

    def seen(self) -> List[Seen]:
        """Every additive run asked, in order."""
        self._state[].lock.lock()
        var out = self._state[].seen.copy()
        self._state[].lock.unlock()
        return out^

    def stops(self) -> List[String]:
        """The units `stop` was asked for."""
        self._state[].lock.lock()
        var out = self._state[].stops.copy()
        self._state[].lock.unlock()
        return out^

    def runs(self) -> Int:
        """How many times `run` was called (a maintenance step never calls it: 0)."""
        self._state[].lock.lock()
        var out = self._state[].runs
        self._state[].lock.unlock()
        return out

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        self._state[].lock.lock()
        self._state[].runs += 1
        self._state[].lock.unlock()
        raise LaunchError.launcher("a maintenance step is an additive step: `run` is never called")

    def stop(self, unit: String) raises LaunchError:
        self._state[].lock.lock()
        self._state[].stops.append(unit.copy())
        self._state[].lock.unlock()

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        self._state[].lock.lock()
        self._state[].seen.append(
            Seen(call.service, call.step, call.hook_args.copy(), call.params, call.executable, call.unit, call.bound)
        )
        var again = self._state[].launched
        self._state[].launched = True
        var clock = self._state[].clock.copy()
        var advance = self._state[].advance
        self._state[].lock.unlock()
        clock.advance(advance)
        if again:
            raise LaunchError.launcher("one launch per script")
        if self._state[].error:
            raise self._state[].error.value().copy()
        return self._state[].answer.value().copy()

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        raise no_tool(call)


def svc_call(step: MaintenanceStep, word: String, bound: Bound) -> MaintenanceCall:
    """The call of the Rust `run_with`: service `svc`, hook_args `["update-hook"]`, params `/state/svc/params.toml`, executable
    `/packages/svc/1.0.0/hook`, unit `updater-svc-drain-3`."""
    var args: List[String] = ["update-hook"]
    return MaintenanceCall(
        "svc", step, word, args^, "/state/svc/params.toml", "/packages/svc/1.0.0/hook", "updater-svc-drain-3", bound
    )


struct Ran(Copyable, Movable):
    """The launcher of one play and how the step ended (the Rust `(Scripted, Result)`)."""

    var launcher: ScriptedAdditive
    var exit: Optional[MaintenanceExit]
    """`None` when the launch raised."""
    var error: Optional[LaunchError]
    """The launch error, when it raised."""

    def __init__(
        out self, var launcher: ScriptedAdditive, var exit: Optional[MaintenanceExit], var error: Optional[LaunchError]
    ):
        self.launcher = launcher^
        self.exit = exit^
        self.error = error^


def _play_on(launcher: ScriptedAdditive, clock: FakeClock, step: MaintenanceStep, bound: Bound) -> Ran:
    try:
        var got = run_maintenance_step(launcher.copy(), clock.copy(), svc_call(step, "drain", bound))
        return Ran(launcher.copy(), Optional[MaintenanceExit](got^), None)
    except e:
        return Ran(launcher.copy(), None, Optional[LaunchError](e^))


def play(step: MaintenanceStep, bound: Bound, advance: UInt64, var answer: StepExit) -> Ran:
    """The Rust `run`: a new `FakeClock`, `ScriptedAdditive(clock, advance, answer)`, `run_maintenance_step` of `svc_call(step,
    "drain", bound)`; a `LaunchError` is kept in `Ran.error`."""
    var clock = FakeClock()
    var launcher = ScriptedAdditive(clock, advance, answer^)
    return _play_on(launcher, clock, step, bound)


def play_error(step: MaintenanceStep, bound: Bound, advance: UInt64, var error: LaunchError) -> Ran:
    """As `play` with a scripted `LaunchError`."""
    var clock = FakeClock()
    var launcher = ScriptedAdditive.failing(clock, advance, error^)
    return _play_on(launcher, clock, step, bound)


def play_with[
    L: StepLauncher
](launcher: L, clock: FakeClock, step: MaintenanceStep, word: String, bound: Bound) raises LaunchError -> MaintenanceExit:
    """The Rust `run_with`: `run_maintenance_step(launcher, clock, svc_call(step, word, bound))`."""
    return run_maintenance_step(launcher.copy(), clock.copy(), svc_call(step, word, bound))
