# =============================================================================
# testing.mojo -- what the tests of the OpenRC step launcher stand on: a clock that moves only when it is read, a log that
# keeps what the launcher gives it, a rig (a scratch directory and a launcher over it), shell scripts that are the steps,
# processes a crashed daemon left behind, and reads of the process table.
# =============================================================================
#
# The port of crates/hostkeeper-openrc/tests/launcher_support/mod.rs. A Mojo test cannot import another test, so the rig is a
# module of the package, as `fakes` and `rig` are of hostkeeper_steps.
#
# Deviations from the Rust: `StepClock` is `ReadClock` (the trait it implements is hostkeeper_steps' `StepClock`) and `Logged`
# is a handle that implements `StepLog` and keeps what it is given (Rust's is a vector behind a mutex that a closure fills);
# both are handles, so the rig and the launcher hold the one clock and the one log. The rig takes the base directory of its
# scratch directory from the test (`runtime_paths.test_tmpdir()`), as `hostkeeper_steps.rig` does. `Rig.with` of Rust, which
# takes a function from launcher to launcher, is the two optional arguments of `Rig.new_with` (the reader grace and the
# process table's root). The static that holds one test at a time in Rust is not needed: the tests of one file run one after
# the other, and a script is written before anything is started. The `Child` of Rust's `orphan` is `Orphan`, a child of its own
# process group that is started with no input or output. A thread of a test waits on progress (a file, a flag, the number of
# reads of the clock) and yields between two looks; nothing here sleeps.
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, openat
from std.memory import ArcPointer

from hostkeeper_hook import Step
from supervisor import ChildSpec, ChildStdio, Launch, LaunchedChild, SIGKILL
from sync import SpinMutex

from hostkeeper_config._text import parse_u64, rfind_byte, slice, tail
from hostkeeper_openrc.launcher import OpenrcLauncher, openrc_launcher
from hostkeeper_steps._sys import IoError, chmod, join, lstat, read_text, write_atomic, yield_now
from hostkeeper_steps._text import trim, utf8_lossy
from hostkeeper_steps.capture import Ring
from hostkeeper_steps.clock import BootId, BootIdError, StepClock
from hostkeeper_steps.fakes import Notes, scratch
from hostkeeper_steps.launcher import AdditiveCall, Bound, Invocation, LaunchError, StepCall, StepExit, StepLauncher
from hostkeeper_steps.step_log import Captured, NoLog, StepLog


comptime UNIT = "updater-web-cutover-7"
"""The unit of the steps the tests run."""
comptime PARAMS = "/var/lib/updater/state/web/params.toml"
"""The params file every call names."""


def exists(path: String) -> Bool:
    """Whether something is at `path` (a link counts, followed or not)."""
    try:
        return Bool(lstat(path))
    except:
        return False


def touch(path: String) raises IoError:
    """Makes the file `path`, empty."""
    var nothing = List[UInt8]()
    write_atomic(parent_of(path), name_of(path), Span(nothing))


def ends_with(text: String, suffix: String) -> Bool:
    """Whether `text` ends with `suffix`."""
    var n = text.byte_length()
    var m = suffix.byte_length()
    return n >= m and tail(text, n - m) == suffix


def lines_of(text: String) -> List[String]:
    """The lines of `text`, split at each line feed (a text that ends with one has an empty last part)."""
    var out = List[String]()
    for piece in text.split("\n"):
        out.append(String(piece))
    return out^


def parent_of(path: String) -> String:
    """The directory part of `path` (which holds a slash)."""
    var at = rfind_byte(path, ord("/"))
    if at <= 0:
        return "/"
    return slice(path, 0, at)


def name_of(path: String) -> String:
    """The last part of `path` (which holds a slash)."""
    return tail(path, rfind_byte(path, ord("/")) + 1)


# ----------------------------------------------------------------------------------------------------------------------
# The clock.
# ----------------------------------------------------------------------------------------------------------------------


struct _ClockState(Movable):
    var lock: SpinMutex
    var now: UInt64
    """The seconds of the clock."""
    var step: UInt64
    """The seconds the clock moves at each read."""
    var reads: UInt64
    """How many times the clock was read."""
    var gate: String
    """The file the clock stands still without; empty when there is none."""

    def __init__(out self, step: UInt64):
        self.lock = SpinMutex()
        self.now = 0
        self.step = step
        self.reads = 0
        self.gate = String()


struct ReadClock(StepClock, Copyable, Movable):
    """A clock that moves `step` seconds each time it is read, and when it is told to sleep, so that a bound or a stop timeout
    passes by reading it, never by waiting. With a gate, it stands still until the gate's file exists: a script that writes
    it once its trap is set is never signalled before. Its copies share one time."""

    var _state: ArcPointer[_ClockState]

    def __init__(out self, step: UInt64):
        self._state = ArcPointer[_ClockState](_ClockState(step))

    def gate_on(self, file: String):
        """From now on the clock stands still while `file` is not there."""
        self._state[].lock.lock()
        self._state[].gate = file.copy()
        self._state[].lock.unlock()

    def _open(self) -> Bool:
        """Whether the gate, if any, is open."""
        self._state[].lock.lock()
        var gate = self._state[].gate.copy()
        self._state[].lock.unlock()
        return gate.byte_length() == 0 or exists(gate)

    def reads(self) -> UInt64:
        """How many times the clock was read."""
        self._state[].lock.lock()
        var n = self._state[].reads
        self._state[].lock.unlock()
        return n

    def mono_secs(self) -> UInt64:
        var open = self._open()
        self._state[].lock.lock()
        self._state[].reads += 1
        var at = self._state[].now
        if open:
            self._state[].now += self._state[].step
        self._state[].lock.unlock()
        return at

    def boot_id(self) raises BootIdError -> BootId:
        return BootId.new("the test", "boot")

    def sleep_secs(self, secs: UInt64):
        """Moves the clock by `secs` without waiting."""
        self._state[].lock.lock()
        self._state[].now += secs
        self._state[].lock.unlock()


# ----------------------------------------------------------------------------------------------------------------------
# The log.
# ----------------------------------------------------------------------------------------------------------------------


struct _LoggedState(Movable):
    var lock: SpinMutex
    var units: List[String]
    var captured: List[Captured]

    def __init__(out self):
        self.lock = SpinMutex()
        self.units = List[String]()
        self.captured = List[Captured]()


struct Logged(StepLog, Copyable, Movable):
    """What the launcher's log was given: a handle, so that the rig keeps one and the launcher holds the other."""

    var _state: ArcPointer[_LoggedState]

    def __init__(out self):
        self._state = ArcPointer[_LoggedState](_LoggedState())

    def log(self, unit: String, captured: Captured):
        self._state[].lock.lock()
        self._state[].units.append(unit.copy())
        self._state[].captured.append(captured.copy())
        self._state[].lock.unlock()

    def len(self) -> Int:
        """How many runs were logged."""
        self._state[].lock.lock()
        var n = len(self._state[].units)
        self._state[].lock.unlock()
        return n

    def unit(self, at: Int) -> String:
        """The unit of the `at`th entry."""
        self._state[].lock.lock()
        var unit = self._state[].units[at].copy()
        self._state[].lock.unlock()
        return unit^

    def captured(self, at: Int) -> Captured:
        """What the `at`th entry captured."""
        self._state[].lock.lock()
        var captured = self._state[].captured[at].copy()
        self._state[].lock.unlock()
        return captured^


# ----------------------------------------------------------------------------------------------------------------------
# The rig.
# ----------------------------------------------------------------------------------------------------------------------


struct Rig(Movable):
    """A scratch directory, a launcher whose files are in `<scratch>/steps` and whose clock moves `step` seconds a read, and
    the log it fills."""

    var dir: String
    """The scratch directory."""
    var clock: ReadClock
    """The launcher's clock."""
    var logged: Logged
    """What the launcher's log was given."""
    var launcher: OpenrcLauncher[ReadClock, Logged]
    """The launcher under test."""

    def __init__(
        out self, dir: String, clock: ReadClock, logged: Logged, var launcher: OpenrcLauncher[ReadClock, Logged]
    ):
        self.dir = dir.copy()
        self.clock = clock.copy()
        self.logged = logged.copy()
        self.launcher = launcher^

    @staticmethod
    def new(base: String, name: String, step: UInt64) raises -> Rig:
        """A rig `openrc_<name>` below `base`; an earlier run's directory of the name is removed first."""
        return Rig.new_with(base, name, step, Optional[UInt64](), Optional[String]())

    @staticmethod
    def new_with(
        base: String, name: String, step: UInt64, reader_grace_ms: Optional[UInt64], proc_root: Optional[String]
    ) raises -> Rig:
        """A rig whose launcher has the reader grace and the process table's root given, where they are."""
        var dir = scratch(base, "openrc_" + name)
        var clock = ReadClock(step)
        var logged = Logged()
        var launcher = openrc_launcher(join(dir, "steps"), clock.copy()).with_log(logged.copy())
        if reader_grace_ms:
            launcher = launcher.with_reader_grace(reader_grace_ms.value())
        if proc_root:
            launcher = launcher.with_proc_root(proc_root.value())
        return Rig(dir, clock, logged, launcher^)

    def steps_dir(self) -> String:
        """The directory of the launcher's files."""
        return join(self.dir, "steps")

    def launcher_over(self, proc_root: String) -> OpenrcLauncher[ReadClock, NoLog]:
        """A second launcher over the same files and clock, with no log, reading processes from `proc_root`: a daemon that was
        started again, and sees a fake process table."""
        return openrc_launcher(self.steps_dir(), self.clock.copy()).with_proc_root(proc_root)

    def path(self, name: String) -> String:
        """A path in the scratch directory."""
        return join(self.dir, name)

    def write(self, name: String, text: String, mode: Int) raises -> String:
        """The file `name` with exactly `text`, at `mode`."""
        write_atomic(self.dir, name, text.as_bytes())
        chmod(self.path(name), mode)
        return self.path(name)

    def script(self, name: String, body: String) raises -> String:
        """An executable shell script `name` with `body`."""
        return self.write(name, "#!/bin/sh\n" + body + "\n", 0o755)


# ----------------------------------------------------------------------------------------------------------------------
# Calls and what they give.
# ----------------------------------------------------------------------------------------------------------------------


def secs(n: UInt64) raises -> Bound:
    """A bound of `n` seconds."""
    return Bound.seconds(n)


def step_call(executable: String, unit: String, bound: Bound) -> StepCall:
    """A `cutover` of `web` through `executable` in `unit`."""
    return StepCall(
        "web",
        Invocation(Step.CUTOVER, Optional[String](), Optional[String](String(PARAMS))),
        List[String](),
        executable,
        unit,
        bound,
    )


def additive_call(
    executable: String, hook_args: List[String], params: String, bound: Bound, step: String = "uninstall"
) -> AdditiveCall:
    """A step `step` (`uninstall` unless told) of `web` through `executable` in `UNIT`."""
    return AdditiveCall("web", step, hook_args, params, executable, String(UNIT), bound)


def exit_of(code: Optional[Int], last_line: Optional[String]) -> StepExit:
    """The exit of a step that ended with `code` after printing `last_line`, and wrote nothing to its standard error."""
    return StepExit(code.copy(), last_line.copy(), List[String]())


def failed() -> StepExit:
    """The exit of a step that failed with no code and printed nothing."""
    return exit_of(Optional[Int](), Optional[String]())


def text(ring: Ring) -> String:
    """The text of what a captured stream holds."""
    var bytes = ring.bytes()
    return utf8_lossy(Span(bytes))


def run_error[L: StepLauncher](launcher: L, call: StepCall) raises -> LaunchError:
    """The error `launcher.run(call)` gives; a run that succeeds is an error of the test."""
    var error = LaunchError.launcher("no error")
    var did_fail = False
    try:
        _ = launcher.run(call)
    except e:
        did_fail = True
        error = e.copy()
    if not did_fail:
        raise Error("the run did not fail")
    return error^


def additive_error[L: StepLauncher](launcher: L, call: AdditiveCall) raises -> LaunchError:
    """The error `launcher.run_additive(call)` gives; a run that succeeds is an error of the test."""
    var error = LaunchError.launcher("no error")
    var did_fail = False
    try:
        _ = launcher.run_additive(call)
    except e:
        did_fail = True
        error = e.copy()
    if not did_fail:
        raise Error("the run did not fail")
    return error^


def stop_error[L: StepLauncher](launcher: L, unit: String) raises -> LaunchError:
    """The error `launcher.stop(unit)` gives; a stop that succeeds is an error of the test."""
    var error = LaunchError.launcher("no error")
    var did_fail = False
    try:
        launcher.stop(unit)
    except e:
        did_fail = True
        error = e.copy()
    if not did_fail:
        raise Error("the stop did not fail")
    return error^


# ----------------------------------------------------------------------------------------------------------------------
# A run on a thread of its own.
# ----------------------------------------------------------------------------------------------------------------------


struct _SlotState(Movable):
    var lock: SpinMutex
    var done: Bool
    var exit: StepExit
    var error: Optional[LaunchError]

    def __init__(out self):
        self.lock = SpinMutex()
        self.done = False
        self.exit = failed()
        self.error = Optional[LaunchError]()


struct RunSlot(Copyable, Movable):
    """Where a run on a thread of its own leaves its end: the exit, or the error. A handle: the thread keeps one, the test the
    other."""

    var _state: ArcPointer[_SlotState]

    def __init__(out self):
        self._state = ArcPointer[_SlotState](_SlotState())

    def is_done(self) -> Bool:
        """Whether the run ended, either way."""
        self._state[].lock.lock()
        var done = self._state[].done
        self._state[].lock.unlock()
        return done

    def exit(self) raises -> StepExit:
        """The exit of the run; an error of the test when it ended in a launch error or has not ended."""
        self._state[].lock.lock()
        var done = self._state[].done
        var error = self._state[].error.copy()
        var exit = self._state[].exit.copy()
        self._state[].lock.unlock()
        if not done:
            raise Error("the run has not ended")
        if error:
            raise Error("the run failed: " + String(error.value()))
        return exit^

    def finish(self, exit: StepExit):
        """The run ended with `exit`."""
        self._state[].lock.lock()
        self._state[].exit = exit.copy()
        self._state[].done = True
        self._state[].lock.unlock()

    def fail(self, error: LaunchError):
        """The run ended in `error`."""
        self._state[].lock.lock()
        self._state[].error = Optional[LaunchError](error.copy())
        self._state[].done = True
        self._state[].lock.unlock()


def run_into[L: StepLauncher](launcher: L, call: StepCall, slot: RunSlot):
    """Runs `call` and leaves its end in `slot`. Never raises, so that a thread that runs it always ends."""
    try:
        slot.finish(launcher.run(call))
    except e:
        slot.fail(e)


def additive_into[L: StepLauncher](launcher: L, call: AdditiveCall, slot: RunSlot):
    """Runs the additive `call` and leaves its end in `slot`. Never raises."""
    try:
        slot.finish(launcher.run_additive(call))
    except e:
        slot.fail(e)


def stop_into[L: StepLauncher](launcher: L, unit: String, notes: Notes):
    """Stops `unit` and notes the error of the stop, if it has one. Never raises."""
    try:
        launcher.stop(unit)
    except e:
        notes.add(String(e))


def wait_for(path: String):
    """Waits until `path` exists. The step that makes it is under way, so this ends; it waits for an event and does not race a
    time."""
    while not exists(path):
        yield_now()


def wait_for_or_end(path: String, slot: RunSlot):
    """Waits until `path` exists or the run of `slot` ends (a run that failed to start never makes the file)."""
    while not exists(path) and not slot.is_done():
        yield_now()


# ----------------------------------------------------------------------------------------------------------------------
# Processes: the real process table, and the processes a crashed daemon left.
# ----------------------------------------------------------------------------------------------------------------------


struct ProcStat(Copyable, Movable):
    """What the tests read of a `/proc/<pid>/stat` line, with a reader of the rig's own, not the launcher's `parse_stat`, so a
    test of what became of a process does not rest on the code it tests."""

    var state: String
    """The state letter."""
    var start: UInt64
    """The start time, field 22."""

    def __init__(out self, state: String, start: UInt64):
        self.state = state.copy()
        self.start = start


def _fields(text: String) -> List[String]:
    """The parts of `text` between white space."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var begin = -1
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        if b == 32 or (b >= 9 and b <= 13):
            if begin >= 0:
                out.append(slice(text, begin, i))
                begin = -1
        elif begin < 0:
            begin = i
    if begin >= 0:
        out.append(tail(text, begin))
    return out^


def parse_stat(stat: String) raises -> ProcStat:
    """The state and start time in the `/proc/<pid>/stat` text `stat`: the fields after the last closing parenthesis."""
    var close = rfind_byte(stat, ord(")"))
    if close < 0:
        raise Error("a closing parenthesis")
    var fields = _fields(tail(stat, close + 1))
    if len(fields) < 20:
        raise Error("a start time")
    var start = parse_u64(fields[19])
    if not start:
        raise Error("a number")
    return ProcStat(slice(fields[0], 0, 1), start.value())


def proc_stat(pid: Int) raises -> Optional[ProcStat]:
    """The state and start time of process `pid` in the real `/proc`; nothing when it is not there."""
    var stat: String
    try:
        stat = read_text("/proc/" + String(pid) + "/stat")
    except:
        return Optional[ProcStat]()
    return Optional[ProcStat](parse_stat(stat))


def gone(pid: Int) raises -> Bool:
    """Whether process `pid` is gone or a zombie (not yet reaped by its parent)."""
    var found = proc_stat(pid)
    return not found or found.value().state == "Z"


def wait_gone(pid: Int) raises:
    """Waits until process `pid` is gone or a zombie: a process killed with SIGKILL is, in the moments after the kill call
    returns, still on its way out."""
    while not gone(pid):
        yield_now()


def pid_in(path: String) raises -> Int:
    """The process id a script wrote to `path`."""
    var pid = parse_u64(trim(read_text(path)))
    if not pid:
        raise Error("a pid in " + path)
    return Int(pid.value())


def start_of(pid: Int) raises -> UInt64:
    """The start time of the live process `pid`."""
    var found = proc_stat(pid)
    if not found:
        raise Error("the process " + String(pid) + " is not there")
    return found.value().start


def stat_line(pid: Int, comm: String, state: String, start: UInt64) -> String:
    """A stat line of process `pid` named `comm` in state `state` that started at `start`."""
    var between = String()
    for i in range(18):
        if i > 0:
            between += " "
        between += "0"
    return String(pid) + " (" + comm + ") " + state + " " + between + " " + String(start) + " 0 0 0\n"


struct Orphan(Movable):
    """A script started as a process group leader of its own with no input or output, as a daemon that crashed left a step."""

    var _child: LaunchedChild

    def __init__(out self, script: String) raises:
        var spec = ChildSpec(script)
        spec.set_own_process_group()
        var from_null = openat(at_cwd(), "/dev/null", OpenFlags.READ_ONLY)
        var to_null = openat(at_cwd(), "/dev/null", OpenFlags.WRITE_ONLY)
        var launch = Launch(ChildStdio(from_null.raw(), to_null.raw(), to_null.raw()))
        self._child = LaunchedChild()
        var pid = self._child.spawn(spec, launch)
        # The two descriptors are used again here, so they stay open until the child has been started.
        _ = from_null.raw()
        _ = to_null.raw()
        if pid <= 0:
            raise Error("the script " + script + " did not start: " + String(Int(pid)))

    def pid(self) -> Int:
        """The process id."""
        return Int(self._child.pid())

    def kill(self):
        """Sends SIGKILL to the process."""
        _ = self._child.signal(SIGKILL)

    def wait(mut self):
        """Reaps the process, which must end by itself or have been killed."""
        _ = self._child.wait_exit()
