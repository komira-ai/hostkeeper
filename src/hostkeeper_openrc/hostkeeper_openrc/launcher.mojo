# =============================================================================
# launcher.mojo -- the `StepLauncher` of an OpenRC host: each step of a hook is a child process of the daemon, in a process
# group of its own, under the same contract as the systemd launcher (docs/design/two-programs.md, section 4.6). The process group
# is there for the kill of the step and everything it started, and the pipes for the capture; it confines nothing.
# =============================================================================
#
# The port of crates/hostkeeper-openrc/src/launcher.rs. systemd gives its launcher three things for free that OpenRC does not
# have: a transient unit with a name to stop it by, `RuntimeMaxSec=` to end a step at its bound, and the control group of the
# unit, which is killed whole at the unit's end. This launcher makes up for each:
#
# - The process group. A step is started as `<executable> <args...>` with an empty environment but `PATH` (what a systemd unit
#   gets by default), `/` as its directory, an input that is at its end, and both of its output streams read into a `Ring`
#   each. It leads a process group of its own, so that the whole group can be signalled by the leader's pid.
# - The bound. A step with a bound of seconds that is still running when that many seconds have passed on the injected clock
#   since it started gets SIGTERM to its process group, and SIGKILL to the group if the leader has not ended
#   `STOP_TIMEOUT_SECS` later on the clock. A step ended by its bound reports no exit code, whatever it exited with after the
#   SIGTERM. An unbounded step is never ended by the launcher. The clock is read once every `POLL_MS` of real time while a
#   step runs.
# - The group's end. When the leader has ended, however it ended, the rest of its process group gets SIGKILL, as systemd kills
#   the control group of a unit at its end; a group that is no longer there is not an error. The kill follows the reaping of
#   the leader, so a group that ended before it is signalled by a number that may have been given to another process; a
#   process id comes round only after the kernel has used all the others.
# - The pipes. A descendant that left the process group holds a pipe open for as long as it likes. After the leader ended and
#   its group was killed, the launcher reads the pipes to their end for at most the reader grace (`with_reader_grace()`), then
#   takes what it has and leaves the descendant.
# - The name. The units this launcher runs are kept in memory, and each run writes a file `<steps_dir>/<unit>` (the directory
#   made 0700 when missing) holding `<pid> <start time>`, the leader's process id and field 22 of its `/proc/<pid>/stat`, until
#   it ends. A run that cannot write it is killed and fails with a launcher error.
#
# `run_additive` (the hook's `uninstall`, a `[hook] boot` step, or a maintenance run's `drain` or `resume`) runs
# `<executable> <hook_args...> <step> --params <params>` as a step is run, bounded by its call's bound. The call of each is
# checked first, before anything is made: an absolute executable and params file (a launcher error otherwise), a unit that can
# be a file name, then an executable that is a file with an execute bit (not started otherwise); a process that cannot be
# started is not started too. The log is given the unit and what was captured after each run that got as far as starting.
#
# `stop` is called by the dead-man from its own thread while `run` waits: a unit this launcher is running gets SIGTERM to its
# process group, and SIGKILL at `STOP_TIMEOUT_SECS` on the clock, and `stop` returns once the run has ended; a run that a stop
# ended reports no exit code even if it exited 0, and a stop of an earlier run under the same name says nothing of a later one.
# A unit this launcher is not running is looked for in its file, which a daemon started again after a crash finds written by the
# daemon before it: if the process is there with the start time the file holds and is not a zombie, its group gets SIGTERM, and
# SIGKILL at `STOP_TIMEOUT_SECS`, and `stop` returns once the process is gone or a zombie, after one more SIGKILL to the rest of
# the group. A missing file, a process that is gone, a zombie, and one whose start time differs (its pid was given to another
# process) are a stop already done, and the file is removed. A file that cannot be read or does not hold a process id and a
# start time is a launcher error.
#
# What this launcher cannot do, and a systemd unit can: a descendant that leaves the process group does not get killed with it;
# and the step is not bounded by itself: if the daemon is killed while a bounded step runs, the step runs on until the daemon is
# back, finds the step running in its record and stops it by name.
#
# Deviations from the Rust: the launcher is generic in its clock and its log (`StepClock`, `StepLog`; the launcher with no log
# holds a `NoLog`) and is a handle (its copies share the runs); a time is milliseconds or seconds as the constants say; the loop
# is one thread for each run: it looks at the leader, reads both pipes without waiting, and waits for output for at most
# `POLL_MS`; the readers of Rust's threads and its channel are the `Capture`, and the reader grace is counted on komira's real
# monotonic clock, a bound that no test asserts; a step's steps directory is made 0700 and its parents with the default mode; the
# wait of `stop` for the end of a run is komira's `Condvar` with a deadline of `POLL_MS`; a spawn that fails is told by its errno
# in Rust's `io::Error` words.
# =============================================================================

from std.memory import ArcPointer

from clock import MonotonicClock, now_ns
from supervisor import ChildSpec, Supervisor, SIGKILL, SIGTERM
from supervisor.proc_ffi import proc_kill_group
from sync import Condvar, SpinMutex

from hostkeeper_openrc.launcher_parts import (
    Capture,
    POLL_MS as _POLL_MS,
    Program,
    Proc,
    STOP_TIMEOUT_SECS as _STOP_TIMEOUT_SECS,
    Watch,
    alive,
    parse_record,
    parse_stat,
    unit_file,
)
from hostkeeper_steps._sys import IoError, chmod, join, lstat, mkdir_p, read_text, sleep_micros, unlink_if_there, write_atomic
from hostkeeper_steps.clock import ProcBootId, StepClock, SystemClock
from hostkeeper_steps.launcher import (
    AdditiveCall,
    LaunchError,
    StepCall,
    StepExit,
    StepLauncher,
    ToolCall,
    ToolExit,
    no_tool,
)
from hostkeeper_steps.step_log import Captured, NoLog, StepLog

comptime STEPS_DIR = "/run/hostkeeper/steps"
"""Where the launcher keeps a file per running step: its process group, so that a daemon started again can stop a step an
earlier one left running."""
comptime STOP_TIMEOUT_SECS: UInt64 = _STOP_TIMEOUT_SECS
"""How long after a SIGTERM the launcher waits for the process to end, on its clock, before it sends SIGKILL: systemd's
`DefaultTimeoutStopSec=`."""
comptime READER_GRACE_MS: UInt64 = 5000
"""How long the launcher reads the output of a step to its end, after the step's process group ended, before it takes what was
read."""
comptime POLL_MS: UInt64 = _POLL_MS
"""How often the launcher looks at a running step, and at a process it stops, in real time."""
comptime STEP_PATH = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
"""The `PATH` of a step: what a systemd unit gets by default."""
comptime PROC = "/proc"
"""Where the kernel keeps what it knows of the processes."""
comptime _NS_PER_MS: UInt64 = 1_000_000


struct _Runs(Movable):
    """The runs of a launcher: the units being run and the process group of each, the units a stop was asked for, and what a run
    tells the stop that waits for it."""

    var lock: SpinMutex
    """Held while the lists are read or changed."""
    var ended: Condvar
    """Told whenever a run ends, for the stop that waits for it."""
    var units: List[String]
    """The units being run."""
    var groups: List[Int32]
    """The process group of each of `units`."""
    var stopped: List[String]
    """The units of `units` that `stop` was asked to stop, each at most once (the Rust's set): the run that is under way reports
    no exit code. A run takes its unit out of both lists when it ends, so a stop of one run says nothing of a later run under
    the same name."""

    def __init__(out self):
        self.lock = SpinMutex()
        self.ended = Condvar()
        self.units = List[String]()
        self.groups = List[Int32]()
        self.stopped = List[String]()

    def is_stopped(self, unit: String) -> Bool:
        """Whether `unit` is marked as stopped. The lock is held."""
        for i in range(len(self.stopped)):
            if self.stopped[i] == unit:
                return True
        return False

    def find(self, unit: String) -> Int:
        """The place of `unit` among the running units, -1 when it is not run. The lock is held."""
        for i in range(len(self.units)):
            if self.units[i] == unit:
                return i
        return -1


struct Runs(Copyable, Movable):
    """The runs of a launcher, a handle: its copies are the one set of runs."""

    var cell: ArcPointer[_Runs]
    """The shared state."""

    def __init__(out self):
        self.cell = ArcPointer[_Runs](_Runs())


struct _Ran(Movable):
    """What a run gave: what was captured, and whether a stop ended it."""

    var captured: Captured
    var was_stopped: Bool

    def __init__(out self, var captured: Captured, was_stopped: Bool):
        self.captured = captured^
        self.was_stopped = was_stopped


struct OpenrcLauncher[C: StepClock, L: StepLog](StepLauncher, Copyable, Movable):
    """The `StepLauncher` of an OpenRC host. A handle: its copies run, and stop, the same units."""

    var _steps_dir: String
    var _proc_root: String
    var _clock: Self.C
    var _log: Self.L
    var _reader_grace_ms: UInt64
    var _runs: Runs

    def __init__(
        out self,
        steps_dir: String,
        proc_root: String,
        clock: Self.C,
        log: Self.L,
        reader_grace_ms: UInt64,
        runs: Runs,
    ):
        self._steps_dir = steps_dir.copy()
        self._proc_root = proc_root.copy()
        self._clock = clock.copy()
        self._log = log.copy()
        self._reader_grace_ms = reader_grace_ms
        self._runs = runs.copy()

    @staticmethod
    def system() -> OpenrcLauncher[SystemClock[ProcBootId], NoLog]:
        """The host's launcher: its files in `STEPS_DIR`, its time the kernel's monotonic clock."""
        return OpenrcLauncher[SystemClock[ProcBootId], NoLog](
            String(STEPS_DIR),
            String(PROC),
            SystemClock(ProcBootId.host()),
            NoLog(),
            READER_GRACE_MS,
            Runs(),
        )

    def with_log[L2: StepLog](self, log: L2) -> OpenrcLauncher[Self.C, L2]:
        """The same launcher, giving `log` the output of every step it ran."""
        return OpenrcLauncher[Self.C, L2](
            self._steps_dir, self._proc_root, self._clock, log, self._reader_grace_ms, self._runs
        )

    def with_reader_grace(self, grace_ms: UInt64) -> Self:
        """The same launcher, reading the output of a step whose process group has ended for `grace_ms` milliseconds."""
        return Self(self._steps_dir, self._proc_root, self._clock, self._log, grace_ms, self._runs)

    def with_proc_root(self, proc_root: String) -> Self:
        """The same launcher, reading what it knows of a process from `<proc_root>/<pid>/stat` instead of `/proc`."""
        return Self(self._steps_dir, proc_root, self._clock, self._log, self._reader_grace_ms, self._runs)

    # --- the process table and the file of a run -------------------------------------------------------------------

    def _read_proc(self, pid: Int32) raises LaunchError -> Optional[Proc]:
        """What the process table says of the process `pid`; nothing when it is not there."""
        var path = join(join(self._proc_root, String(Int(pid))), "stat")
        var text: String
        try:
            text = read_text(path)
        except e:
            if e.kind == IoError.NOT_FOUND:
                return Optional[Proc]()
            raise LaunchError.launcher("cannot read " + path + ": " + String(e))
        var found = parse_stat(text)
        if not found:
            raise LaunchError.launcher(path + " is not a process's stat")
        return found^

    def _record(self, unit: String, pgid: Int32) raises LaunchError:
        """Writes the file of the run of `unit` whose leader is `pgid`."""
        var file = join(self._steps_dir, unit)
        var process = self._read_proc(pgid)
        if not process:
            raise LaunchError.launcher(
                "the step's process " + String(Int(pgid)) + " is not in " + self._proc_root
            )
        try:
            var there = Bool(lstat(self._steps_dir))
            if not there:
                mkdir_p(self._steps_dir)
                chmod(self._steps_dir, 0o700)
            var text = String(Int(pgid)) + " " + String(process.value().start) + "\n"
            write_atomic(self._steps_dir, unit, text.as_bytes())
        except e:
            raise LaunchError.launcher("cannot write " + file + ": " + String(e))

    # --- a run -------------------------------------------------------------------------------------------------------

    def _supervise(
        self, mut sup: Supervisor, mut cap: Capture, unit: String, bound_watch: Watch, pgid: Int32
    ) raises LaunchError -> Bool:
        """Looks at the leader every `POLL_MS` until it has ended, sending the signals the bound owes, and reads what it writes.
        Whether the bound was reached."""
        self._record(unit, pgid)
        var watch = bound_watch.copy()
        var last_look = now_ns()
        while not sup.try_wait().collected:
            var now = now_ns()
            if now - last_look >= UInt64(POLL_MS) * _NS_PER_MS:
                last_look = now
                var owed = watch.due(self._clock.mono_secs())
                if owed != Int32(0):
                    _ = proc_kill_group(pgid, owed)
            if cap.pump(sup):
                continue
            cap.wait(sup, Int(POLL_MS))
        return watch.bounded()

    def _collect(self, mut sup: Supervisor, mut cap: Capture):
        """Reads what is left of the pipes: to their end, or until the reader grace has passed."""
        var deadline = now_ns() + self._reader_grace_ms * _NS_PER_MS
        while True:
            _ = cap.pump(sup)
            if cap.finished():
                return
            var now = now_ns()
            if now >= deadline:
                return
            var left = Int((deadline - now) // _NS_PER_MS) + 1
            cap.wait(sup, min(left, Int(POLL_MS)))

    def _launch(self, program: Program) raises LaunchError -> _Ran:
        """Runs `program` as one process and waits for the end of its group and its output (the module's header). The log (if
        any) is given what was captured."""
        program.check()
        var unit = program.unit.copy()
        var spec = ChildSpec(program.executable)
        for i in range(len(program.args)):
            spec.with_arg(program.args[i])
        var env = List[String]()
        env.append("PATH=" + String(STEP_PATH))
        spec.set_env(env^)
        spec.set_cwd("/")
        spec.set_own_process_group()
        spec.set_default_signals()
        spec.set_stdin_pipe()
        var sup = Supervisor()
        self._runs.cell[].lock.lock()
        if self._runs.cell[].find(unit) >= 0:
            self._runs.cell[].lock.unlock()
            raise LaunchError.launcher(unit + " is already running")
        var pid = sup.spawn(spec)
        if pid <= Int32(0):
            self._runs.cell[].lock.unlock()
            raise LaunchError.no_start(program.executable + ": " + String(IoError.os(Int(-pid))))
        self._runs.cell[].units.append(unit.copy())
        self._runs.cell[].groups.append(pid)
        self._runs.cell[].lock.unlock()
        # The input is at its end: Rust's `Stdio::null()` reads as the end too.
        sup.close_stdin()
        _ = sup.set_nonblocking(sup.stdout_fd())
        _ = sup.set_nonblocking(sup.stderr_fd())
        var cap = Capture()
        var bounded = False
        var failure = Optional[LaunchError]()
        try:
            bounded = self._supervise(sup, cap, unit, Watch.new(self._clock.mono_secs(), program.bound), pid)
        except e:
            failure = Optional[LaunchError](e.copy())
        # The leader has ended or the run failed: what is left of its group goes, and the leader, when the run failed, is
        # reaped.
        _ = proc_kill_group(pid, SIGKILL)
        var info = sup.wait_exit()
        self._collect(sup, cap)
        sup.close()
        # The file is removed whatever happened; one left behind is harmless, as its start time names a process that is gone.
        try:
            _ = unlink_if_there(join(self._steps_dir, unit))
        except:
            pass
        var was_stopped = False
        self._runs.cell[].lock.lock()
        var at = self._runs.cell[].find(unit)
        if at >= 0:
            _ = self._runs.cell[].units.pop(at)
            _ = self._runs.cell[].groups.pop(at)
        for i in range(len(self._runs.cell[].stopped)):
            if self._runs.cell[].stopped[i] == unit:
                _ = self._runs.cell[].stopped.pop(i)
                was_stopped = True
                break
        self._runs.cell[].lock.unlock()
        self._runs.cell[].ended.notify()
        if failure:
            raise failure.take()
        var code = Optional[Int]()
        if info.signal == Int32(-1) and info.exit_code >= Int32(0) and not bounded:
            code = Optional[Int](Int(info.exit_code))
        var captured = Captured(code^, cap.out.copy(), cap.err.copy())
        self._log.log(unit, captured)
        return _Ran(captured^, was_stopped)

    def _run_step(self, program: Program) raises LaunchError -> StepExit:
        """Runs a step or an additive step."""
        var ran = self._launch(program)
        var code = ran.captured.code.copy()
        # A step that `stop` ended has no exit code, whatever it exited with; a step ended by its bound has none already.
        if ran.was_stopped:
            code = Optional[Int]()
        return StepExit(code^, ran.captured.stdout.last_line(), ran.captured.stderr.tail_lines())

    # --- stops -------------------------------------------------------------------------------------------------------

    def _is_running(self, unit: String, pgid: Int32) -> Bool:
        """Whether the run of `unit` in process group `pgid` is under way (a later run under the same name has another
        group)."""
        self._runs.cell[].lock.lock()
        var at = self._runs.cell[].find(unit)
        var running = at >= 0 and self._runs.cell[].groups[at] == pgid
        self._runs.cell[].lock.unlock()
        return running

    def _stop_running(self, unit: String, pgid: Int32):
        """Stops the run of `unit` whose process group is `pgid`: SIGTERM, and SIGKILL at the stop timeout, until the run has
        ended."""
        _ = proc_kill_group(pgid, SIGTERM)
        var watch = Watch.stopping(self._clock.mono_secs())
        var mono = MonotonicClock()
        while self._is_running(unit, pgid):
            var owed = watch.due(self._clock.mono_secs())
            if owed != Int32(0):
                _ = proc_kill_group(pgid, owed)
            _ = self._runs.cell[].ended.wait_until(mono, mono.now_ns() + UInt64(POLL_MS) * _NS_PER_MS)

    def _stop_recorded(self, unit: String) raises LaunchError:
        """Stops the process the file of `unit` names, if it is still running."""
        var file = join(self._steps_dir, unit)
        var text: String
        try:
            text = read_text(file)
        except e:
            if e.kind == IoError.NOT_FOUND:
                return
            raise LaunchError.launcher("cannot read " + file + ": " + String(e))
        var record = parse_record(text)
        if not record:
            raise LaunchError.launcher(file + " does not hold a process id and a start time")
        var pid = record.value().pid
        var start = record.value().start
        if alive(self._read_proc(pid), start):
            _ = proc_kill_group(pid, SIGTERM)
            var watch = Watch.stopping(self._clock.mono_secs())
            while alive(self._read_proc(pid), start):
                var owed = watch.due(self._clock.mono_secs())
                if owed != Int32(0):
                    _ = proc_kill_group(pid, owed)
                sleep_micros(UInt32(POLL_MS * 1000))
            # The leader is gone; what it started in its group goes with it.
            _ = proc_kill_group(pid, SIGKILL)
        # A file that cannot be removed is read again by the next stop, and names a process that is gone.
        try:
            _ = unlink_if_there(file)
        except:
            pass

    # --- the port ----------------------------------------------------------------------------------------------------

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        return self._run_step(Program.step(call))

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        """Runs `<executable> <hook_args...> <step> --params <params>` as `run` runs a step, bounded by the call's bound
        (unbounded: never ended by the launcher)."""
        return self._run_step(Program.additive(call))

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        raise no_tool(call)

    def stop(self, unit: String) raises LaunchError:
        unit_file(unit)
        var pgid = Int32(-1)
        self._runs.cell[].lock.lock()
        var at = self._runs.cell[].find(unit)
        if at >= 0:
            pgid = self._runs.cell[].groups[at]
            # Marked in the same hold of the lock that found the run, before the signal is sent, so that the run finds the mark
            # when it ends. Once per unit, as the Rust's set inserts: the end of the run takes the one mark away, and a second
            # stop of the same run leaves none for the next run of the unit.
            if not self._runs.cell[].is_stopped(unit):
                self._runs.cell[].stopped.append(unit.copy())
        self._runs.cell[].lock.unlock()
        if pgid > Int32(0):
            self._stop_running(unit, pgid)
        else:
            self._stop_recorded(unit)


def openrc_launcher[C: StepClock](steps_dir: String, clock: C) -> OpenrcLauncher[C, NoLog]:
    """A launcher that keeps its files in `steps_dir` and reads time on `clock`, with no log."""
    return OpenrcLauncher[C, NoLog](
        steps_dir, String(PROC), clock, NoLog(), READER_GRACE_MS, Runs()
    )
