# =============================================================================
# systemd_launcher.mojo -- the `StepLauncher` of the host: one transient systemd unit per step, through a `Spawner`.
# =============================================================================
#
# The port of `SystemdLauncher` and the functions around it of crates/hostkeeper-steps/src/systemd.rs (lines 330-540); the command
# lines are `systemd_command`'s, the real spawner `systemd_spawn`'s.
#
# A step (or an additive step, or a tool) that `stop` stopped is reported with no exit code, whatever `systemd-run` exited with.
# systemd counts the end of a service's main process by the `SIGTERM` of a stop as a clean end (result `success`), so
# `systemd-run --wait` exits `0` for a hook that does not handle the signal; without this, a step the dead-man stopped at its
# bound would read as a step that succeeded. A step ended by `RuntimeMaxSec=` needs no such rule: its result is `timeout`, and
# `systemd-run --wait` exits `1`. A stop of an earlier run under a name (a resume, or an uninstall, stops the unit it may find
# running before it runs it again) says nothing of a later run; a stop made while the run is under way does.
#
# Deviations from the Rust:
#   * The launcher is generic in its spawner and its log (`StepLog`; the launcher with no log holds a `NoLog`) and is a handle: its
#     copies share the set of the units a stop was asked for (`Stops`, where Rust has a `Mutex<BTreeSet<String>>`).
#   * `new(spawner)` is the Rust `SystemdLauncher::new`; `with_log` leaves the launcher it is called on as it was and answers a
#     launcher that shares its stops.
#   * The decisions of the launcher are the free functions below, as in Rust, which are not generic: every spawner (the host's
#     and a test's) runs the same code.
#   * `ended` takes the unit the run was of and does not use it: the log is given the unit by the launcher; the answer is the
#     `StepExit` of a step (its code is what a tool reads too).
#   * `executable` is `hostkeeper_openrc.launcher_parts.executable` (one text for both launchers) and takes no `what`.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from hostkeeper_steps._sys import IoError
from hostkeeper_steps._text import trim, utf8_lossy
from hostkeeper_steps.launcher import (
    AdditiveCall,
    LaunchError,
    StepCall,
    StepExit,
    StepLauncher,
    ToolCall,
    ToolExit,
)
from hostkeeper_steps.step_log import Captured, NoLog, StepLog
from hostkeeper_openrc.launcher_parts import executable as _executable

from hostkeeper_daemon.systemd_command import (
    EXIT_NOT_LOADED,
    Program,
    Spawner,
    additive_command,
    command,
    stop_command,
    tool_command,
)
from hostkeeper_daemon.systemd_spawn import SystemdRunProcess


struct _StopSet(Movable):
    """The units `stop` was asked to stop since the last run of a step under that name started, with the lock that guards them."""

    var lock: SpinMutex
    """Held while the list is read or changed."""
    var units: List[String]
    """The units, each at most once (the Rust's set)."""

    def __init__(out self):
        self.lock = SpinMutex()
        self.units = List[String]()


struct Stops(Copyable, Movable):
    """The units a launcher was asked to stop, a handle: its copies are the one set."""

    var cell: ArcPointer[_StopSet]
    """The shared state."""

    def __init__(out self):
        self.cell = ArcPointer[_StopSet](_StopSet())

    def insert(self, unit: String):
        """Marks `unit` as stopped; a unit already marked stays marked once."""
        self.cell[].lock.lock()
        var there = False
        for i in range(len(self.cell[].units)):
            if self.cell[].units[i] == unit:
                there = True
        if not there:
            self.cell[].units.append(unit.copy())
        self.cell[].lock.unlock()

    def remove(self, unit: String) -> Bool:
        """Takes the mark of `unit` away; whether it was marked."""
        var found = False
        self.cell[].lock.lock()
        for i in range(len(self.cell[].units)):
            if self.cell[].units[i] == unit:
                _ = self.cell[].units.pop(i)
                found = True
                break
        self.cell[].lock.unlock()
        return found


def spawned(program: Program, error: IoError) -> LaunchError:
    """A spawn that failed is the launcher's failure, not the hook's: `<Program> could not be run: <error>`."""
    return LaunchError.launcher(String(program) + " could not be run: " + String(error))


def _exit_code(captured: Captured, was_stopped: Bool) -> Optional[Int]:
    """The exit code a run reads as: none for a run that `stop` stopped while it ran, the program's own otherwise."""
    if was_stopped:
        return Optional[Int]()
    return captured.code.copy()


def ended(captured: Captured, unit: String, was_stopped: Bool) -> StepExit:
    """How a run of a step ended: its exit code (none when `stop` stopped it while it ran, whatever `systemd-run` exited with,
    and a step stopped at its bound failed), the last line of its standard output and the end of its standard error."""
    return StepExit(_exit_code(captured, was_stopped), captured.stdout.last_line(), captured.stderr.tail_lines())


def _debug_code(code: Optional[Int]) -> String:
    """An exit code as Rust's `Debug` writes it: `Some(1)` or `None`."""
    if code:
        return "Some(" + String(code.value()) + ")"
    return "None"


def stopped(unit: String, captured: Captured) raises LaunchError:
    """Nothing when `systemctl stop` stopped the unit: exit `0`, or `EXIT_NOT_LOADED` (nothing to stop)."""
    if captured.code and (captured.code.value() == 0 or captured.code.value() == EXIT_NOT_LOADED):
        return
    var bytes = captured.stderr.bytes()
    raise LaunchError.launcher(
        "systemctl stop " + unit + " exited with " + _debug_code(captured.code) + ": " + trim(utf8_lossy(Span(bytes)))
    )


def executable(path: String) raises LaunchError:
    """Nothing when `path` is a file that can be executed: what is missing, or is not an executable file, is a hook that cannot
    start (`<path>: <error>`, `<path> is not an executable file`)."""
    _executable(path)


struct _Ran(Movable):
    """What a run of `systemd-run` gave: what was captured, and the exit code it reads as."""

    var captured: Captured
    var code: Optional[Int]

    def __init__(out self, var captured: Captured, var code: Optional[Int]):
        self.captured = captured^
        self.code = code^


struct SystemdLauncher[S: Spawner, L: StepLog](StepLauncher, Copyable, Movable):
    """The `StepLauncher` of the host: one transient unit per step, through a `Spawner`. A handle: its copies share the stops."""

    var spawner: Self.S
    """Starts `systemd-run` and `systemctl`."""
    var log: Self.L
    """Given the unit and what was captured after each run of a step (the kept standard error is the hook's log)."""
    var stops: Stops
    """The units `stop` was asked to stop since the last run of a step under that name started: the run that is under way reports
    no exit code."""

    def __init__(out self, spawner: Self.S, log: Self.L):
        self.spawner = spawner.copy()
        self.log = log.copy()
        self.stops = Stops()

    def __init__(out self, spawner: Self.S, log: Self.L, stops: Stops):
        self.spawner = spawner.copy()
        self.log = log.copy()
        self.stops = stops.copy()

    @staticmethod
    def system() -> SystemdLauncher[SystemdRunProcess, NoLog]:
        """The launcher over the host's `systemd-run` and `systemctl`, with no log."""
        return SystemdLauncher[SystemdRunProcess, NoLog](SystemdRunProcess.system(), NoLog())

    @staticmethod
    def new(spawner: Self.S) -> SystemdLauncher[Self.S, NoLog]:
        """A launcher over `spawner`, with no log."""
        return SystemdLauncher[Self.S, NoLog](spawner, NoLog())

    def with_log[L2: StepLog](self, log: L2) -> SystemdLauncher[Self.S, L2]:
        """The same launcher, giving `log` the output of every step it ran (the kept standard error is the hook's log)."""
        return SystemdLauncher[Self.S, L2](self.spawner, log, self.stops)

    def _spawn(self, program: Program, args: List[String]) raises LaunchError -> Captured:
        """Starts `program` through the spawner; a spawn that failed is the launcher's failure."""
        var captured: Captured
        try:
            captured = self.spawner.spawn(program, args)
        except e:
            raise spawned(program, e)
        return captured^

    def _run_captured(self, unit: String, args: List[String]) raises LaunchError -> _Ran:
        """Runs `systemd-run` with `args`, the line of a step, an additive step or a tool in the unit `unit`, and reads how it
        ended. A stop of an earlier run under this name says nothing of this run; a stop made while it runs does. The log is
        given what was captured."""
        _ = self.stops.remove(unit)
        var captured = self._spawn(Program.SYSTEMD_RUN, args)
        var was_stopped = self.stops.remove(unit)
        self.log.log(unit, captured)
        var code = _exit_code(captured, was_stopped)
        return _Ran(captured^, code^)

    def _run_unit(self, unit: String, args: List[String]) raises LaunchError -> StepExit:
        """Runs the line of a step or an additive step and reads how it ended."""
        var ran = self._run_captured(unit, args)
        return StepExit(ran.code.copy(), ran.captured.stdout.last_line(), ran.captured.stderr.tail_lines())

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        var args = command(call)
        executable(call.executable)
        return self._run_unit(call.unit, args)

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        """Runs `<executable> <hook_args...> <step> --params <params>` (`additive_command`) as `run` runs a step."""
        var args = additive_command(call)
        executable(call.executable)
        return self._run_unit(call.unit, args)

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        """Runs the tool as `run` runs a step, in the unit `tool_command` makes, and answers the kept bytes of both its
        streams."""
        var args = tool_command(call)
        executable(call.program)
        var ran = self._run_captured(call.unit, args)
        var cut = ran.captured.stdout.cut() or ran.captured.stderr.cut()
        return ToolExit(ran.code.copy(), ran.captured.stdout.bytes(), ran.captured.stderr.bytes(), cut)

    def stop(self, unit: String) raises LaunchError:
        # Marked before the stop starts, so that the run it ends finds the mark when `systemd-run` returns.
        self.stops.insert(unit)
        var captured = self._spawn(Program.SYSTEMCTL, stop_command(unit))
        stopped(unit, captured)
