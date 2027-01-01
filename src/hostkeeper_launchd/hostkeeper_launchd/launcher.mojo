# =============================================================================
# launcher.mojo -- the `StepLauncher` of a Mac: each step of a hook is a transient launchd job in the system domain, run as root,
# under the same contract as the systemd launcher. The job is there for the kill of the step's process group, and its output files
# for the capture; it confines nothing.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/src/launcher.rs. One run of a step is:
#
# 1. the call is checked (absolute executable and params file, a unit name that is a step unit, an executable file);
# 2. a job of the same label left loaded by an earlier run is booted out;
# 3. `<dir>/<label>/` (mode 0700) gets the step's plist (`step_plist`) and two empty output files, `stdout` and `stderr`, which
#    launchd appends to (mode 0600);
# 4. `launchctl bootstrap system <dir>/<label>/<label>.plist` loads the job, and `RunAtLoad` starts it;
# 5. `launchctl print system/<label>` is read every `POLL_MS` until the job has ended (no process, and a last exit code or a
#    terminating signal) or is no longer loaded (it was stopped). launchd has no counterpart of `RuntimeMaxSec=`: a bounded step
#    still running at its bound is booted out by the launcher and reported with no exit code, a failed step. An unbounded step is
#    never booted out by the launcher;
# 6. the last `RING_BYTES` of each output file is read into a `Ring`, the log is given them, the job is booted out and its directory
#    removed.
#
# `run_additive` (the hook's `uninstall`, a `[hook] boot` step, or a maintenance run's `drain` or `resume`) runs the same way:
# `<executable> <hook_args...> <step> --params <params>` as one job. `stop` is a boot-out: a label that is not loaded is stopped
# already. A failure of `launchctl` once the job is written is a `LaunchError.launcher`; before it is returned the job is booted
# out once more, its result not read, and its directory removed.
#
# Unlike a systemd unit, the job is not bounded by itself: if the updater dies while a bounded step runs, the job runs until the
# updater is back, finds the step `running` in its record and stops it by name.
#
# Time is read through `Pace`, so a test drives the polling with a clock that moves only when the launcher sleeps. The decisions
# on one read of a job are `poll` and `ended`, which are not generic.
#
# Deviations from the Rust: the launcher is generic in its `Launchctl`, `Pace` and `StepLog` (one that has no log holds a
# `NoLog`); a time is milliseconds; the files of a job are written with `write_private` (a temporary file renamed into place, mode
# 0600), and a job's directory is made with `mkdir_p` and then given mode 0700; the last bytes of an output file are read whole
# into a `Ring`; the executable is looked at through `real_path` and `lstat`; `system_launcher()` is the host's launcher, a
# function where Rust has `LaunchdLauncher::system()`. A launcher that has no tool runner gives `no_tool`.
# =============================================================================

from clock import now_ns

from hostkeeper_config.debug_text import debug_str
from hostkeeper_launchd.label import Label
from hostkeeper_launchd.launchctl import (
    JobInfo,
    JobState,
    JobStatus,
    Launchctl,
    LaunchctlOutput,
    LaunchctlProcess,
    bootout_args,
    bootout_job,
    bootstrap_args,
    print_job,
)
from hostkeeper_launchd.plist import StepJob, step_plist
from hostkeeper_steps._sys import IoError, chmod, join, lstat, mkdir_p, read_file, real_path, remove_tree, sleep_micros, write_private
from hostkeeper_steps.capture import Ring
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
from hostkeeper_steps.step_log import Captured, NoLog, StepLog
from libc.path_calls import FileKind

comptime STEP_JOBS_DIR = "/var/run/hostkeeper/steps"
"""Where the jobs of the steps are kept while they run: one directory per label."""
comptime POLL_MS: UInt64 = 500
"""How often a running step's job is read."""
comptime STDOUT_FILE = "stdout"
"""The name of the file a job's standard output goes to, in the job's directory."""
comptime STDERR_FILE = "stderr"
"""The name of the file a job's standard error goes to, in the job's directory."""
comptime HOOK = "the hook executable"
"""What the executable of a step or an additive step is, as a refusal names it."""
comptime LAUNCHCTL_DEADLINE_MS: UInt64 = 60_000
"""The deadline of one `launchctl` command the host's launcher runs: `bootout` waits for the job to end, which takes up to launchd's
exit timeout before its `SIGKILL`."""


trait Pace(Copyable, Deinitable, Movable):
    """Time as an input: the launcher reads how long a step has run, and waits between two reads of its job, through this. A pace is
    a handle: its copies read, and move, one time."""

    def elapsed_ms(self) -> UInt64:
        """The time on a monotonic clock since an origin of the pace's own."""
        ...

    def sleep_ms(self, ms: UInt64):
        """Waits for `ms` milliseconds."""
        ...


struct SystemPace(Pace, Copyable, Movable):
    """The host's monotonic clock and its sleep."""

    var _origin_ns: UInt64

    def __init__(out self):
        self._origin_ns = UInt64(now_ns())

    def elapsed_ms(self) -> UInt64:
        return (UInt64(now_ns()) - self._origin_ns) // 1_000_000

    def sleep_ms(self, ms: UInt64):
        var left = ms
        while left > 0:
            var part = left if left < 500 else UInt64(500)
            sleep_micros(UInt32(part * 1000))
            left -= part


struct Poll(Copyable, Movable):
    """What one read of a running step's job decides."""

    comptime ENDED: Int = 0
    """The step has ended, with `code`."""
    comptime OVERRAN: Int = 1
    """The step is still running past its bound: it is to be booted out."""
    comptime RUNNING: Int = 2
    """The step is running within its bound: read again after `POLL_MS`."""
    var kind: Int
    var code: Optional[Int32]

    def __init__(out self, kind: Int, code: Optional[Int32]):
        self.kind = kind
        self.code = code.copy()


def ended(info: JobInfo) -> Bool:
    """Whether a loaded job has run and ended: no process, and an exit code or a signal."""
    var busy = info.state == JobState.RUNNING or info.state == JobState.SPAWN_SCHEDULED or info.state == JobState.SPAWNING
    var done = Bool(info.last_exit_status) or Bool(info.last_terminating_signal)
    return not busy and done


def poll(status: JobStatus, bound: Bound, ran_ms: UInt64) -> Poll:
    """What `status`, read after the step has run for `ran_ms`, decides. A job that is no longer loaded was stopped: no code. A job
    that has no process and has a last exit code or a terminating signal has ended: its code, or none for a signal."""
    if not status.is_loaded:
        return Poll(Poll.ENDED, Optional[Int32]())
    if ended(status.info):
        if status.info.last_terminating_signal:
            return Poll(Poll.ENDED, Optional[Int32]())
        return Poll(Poll.ENDED, status.info.last_exit_status)
    if not bound.is_unbounded and ran_ms >= bound.secs * 1000:
        return Poll(Poll.OVERRAN, Optional[Int32]())
    return Poll(Poll.RUNNING, Optional[Int32]())


struct _Run(Copyable, Movable):
    """One run of a program as a job: what a `StepCall` and an `AdditiveCall` have in common."""

    var unit: String
    var executable: String
    var args: List[String]
    var params: Optional[String]
    var bound: Bound

    def __init__(
        out self, unit: String, executable: String, var args: List[String], var params: Optional[String], bound: Bound
    ):
        self.unit = unit.copy()
        self.executable = executable.copy()
        self.args = args^
        self.params = params^
        self.bound = bound

    @staticmethod
    def step(call: StepCall) -> Self:
        """`<hook_args...> <step> [<artifact>] [--params <params>]`."""
        var args = call.hook_args.copy()
        args.append(String(call.invocation.step.name()))
        if call.invocation.artifact:
            args.append(call.invocation.artifact.value().copy())
        if call.invocation.params:
            args.append("--params")
            args.append(call.invocation.params.value().copy())
        return Self(call.unit, call.executable, args^, call.invocation.params.copy(), call.bound)

    @staticmethod
    def additive(call: AdditiveCall) -> Self:
        """`<hook_args...> <step> --params <params>`."""
        var args = call.hook_args.copy()
        args.append(call.step.copy())
        args.append("--params")
        args.append(call.params.copy())
        return Self(call.unit, call.executable, args^, Optional[String](call.params.copy()), call.bound)


def _is_absolute(path: String) -> Bool:
    return path.byte_length() > 0 and path.as_bytes()[0] == UInt8(ord("/"))


def _executable(path: String) raises LaunchError:
    """Nothing when `path` is a file that can be executed: what is missing, or is not an executable file, is a hook that cannot
    start."""
    var regular = False
    var mode = 0
    try:
        var found = lstat(real_path(path))
        if not found:
            raise IoError.os(2)
        regular = found.value().kind == FileKind.REGULAR
        mode = found.value().mode
    except e:
        raise LaunchError.no_start(path + ": " + String(e))
    if regular and (mode & 0o111) != 0:
        return
    raise LaunchError.no_start(path + " is not an executable file")


def _tail(path: String) -> Ring:
    """The last `RING_BYTES` of the file at `path`. A file that cannot be read keeps nothing: the step's report is then `{}`, and
    its exit code decides."""
    var ring = Ring()
    try:
        ring.push(Span(read_file(path)))
    except:
        pass
    return ring^


def _step_exit(captured: Captured) -> StepExit:
    return StepExit(captured.code.copy(), captured.stdout.last_line(), captured.stderr.tail_lines())


struct LaunchdLauncher[L: Launchctl, P: Pace, G: StepLog](StepLauncher, Copyable, Movable):
    """The `StepLauncher` of a Mac: one transient launchd job per step, through a `Launchctl`."""

    var _launchctl: Self.L
    var _pace: Self.P
    var _jobs_dir: String
    var _log: Self.G

    def __init__(out self, launchctl: Self.L, pace: Self.P, jobs_dir: String, log: Self.G):
        """A launcher that runs `launchctl` through `launchctl`, reads time through `pace`, keeps the jobs of the steps in
        `jobs_dir` (made when missing) and gives `log` the output of every step it ran."""
        self._launchctl = launchctl.copy()
        self._pace = pace.copy()
        self._jobs_dir = jobs_dir.copy()
        self._log = log.copy()

    def _boot_out(self, label: Label) raises LaunchError:
        """Boots `label` out; a label that is not loaded is done."""
        try:
            bootout_job(self._launchctl, label)
        except e:
            raise LaunchError.launcher("cannot stop the job " + label.as_str() + ": " + String(e))

    def _bootstrap(self, label: Label, plist: String) raises LaunchError:
        """Loads the job of `plist`."""
        var out: LaunchctlOutput
        try:
            out = self._launchctl.run(bootstrap_args(plist))
        except e:
            raise LaunchError.launcher("cannot load the job " + label.as_str() + ": " + String(e))
        if out.code and out.code.value() == 0:
            return
        var code = "None"
        if out.code:
            code = "Some(" + String(out.code.value()) + ")"
        raise LaunchError.launcher(
            "launchctl bootstrap of the job " + label.as_str() + " exited with " + code + ": " + _trim(out.stderr_text())
        )

    def _wait(self, label: Label, bound: Bound) raises LaunchError -> Optional[Int32]:
        """Reads the job until it has ended or is gone, booting it out at the bound. The exit code of the step: none when it was
        stopped, by the bound or by `stop`, or ended by a signal."""
        var started = self._pace.elapsed_ms()
        while True:
            var status: JobStatus
            try:
                status = print_job(self._launchctl, label)
            except e:
                raise LaunchError.launcher("cannot read the job " + label.as_str() + ": " + String(e))
            var now = self._pace.elapsed_ms()
            var ran = now - started if now > started else UInt64(0)
            var decided = poll(status, bound, ran)
            if decided.kind == Poll.ENDED:
                return decided.code
            if decided.kind == Poll.OVERRAN:
                self._boot_out(label)
                return Optional[Int32]()
            self._pace.sleep_ms(POLL_MS)

    def _run_job(self, run: _Run) raises LaunchError -> Captured:
        """Runs `run` as one job under its step label and waits for its end; gives what was captured, after the log was given it."""
        var label: Label
        try:
            label = Label.from_unit(run.unit)
        except e:
            raise LaunchError.launcher(String(e))
        var dir = join(self._jobs_dir, label.as_str())
        var plist_path = join(dir, label.as_str() + ".plist")
        var stdout_path = join(dir, STDOUT_FILE)
        var stderr_path = join(dir, STDERR_FILE)
        if not _is_absolute(run.executable):
            raise LaunchError.launcher(String(HOOK) + " " + debug_str(run.executable) + " is not an absolute path")
        if run.params and not _is_absolute(run.params.value()):
            raise LaunchError.launcher("the params file " + debug_str(run.params.value()) + " is not an absolute path")
        _executable(run.executable)
        var plist: String
        try:
            plist = step_plist(StepJob(label.copy(), run.executable, run.args.copy(), stdout_path, stderr_path))
        except e:
            raise LaunchError.launcher(String(e))
        self._boot_out(label)
        try:
            mkdir_p(dir)
            chmod(dir, 0o700)
            var empty = List[UInt8]()
            write_private(stdout_path, Span(empty))
            write_private(stderr_path, Span(empty))
            write_private(plist_path, plist.as_bytes())
        except e:
            raise LaunchError.launcher("cannot write the job " + dir + ": " + String(e))
        var code = Optional[Int32]()
        try:
            self._bootstrap(label, plist_path)
            code = self._wait(label, run.bound)
        except e:
            # The step's end is unknown, and nothing else would bound a job the launcher can no longer read: it is booted out,
            # once, as is, and its files go. What this does not stop, resume stops by name.
            self._leave(label, dir)
            raise e^
        var kept_code = Optional[Int]()
        if code:
            kept_code = Optional[Int](Int(code.value()))
        var captured = Captured(kept_code^, _tail(stdout_path), _tail(stderr_path))
        # The step has ended and what it wrote is read: the job is unloaded so that its label can be loaded again, and its files
        # go. Neither changes how the step ended.
        self._leave(label, dir)
        self._log.log(run.unit, captured)
        return captured^

    def _leave(self, label: Label, dir: String):
        """Boots the job out once, its result not read, and removes its directory."""
        try:
            _ = self._launchctl.run(bootout_args(label))
        except:
            pass
        try:
            remove_tree(dir)
        except:
            pass

    def _run_step(self, run: _Run) raises LaunchError -> StepExit:
        var captured = self._run_job(run)
        return _step_exit(captured)

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        return self._run_step(_Run.step(call))

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        """Runs `<executable> <hook_args...> <step> --params <params>` as `run` runs a step, bounded by the call's bound."""
        return self._run_step(_Run.additive(call))

    def stop(self, unit: String) raises LaunchError:
        var label: Label
        try:
            label = Label.from_unit(unit)
        except e:
            raise LaunchError.launcher(String(e))
        self._boot_out(label)

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        raise no_tool(call)


def _trim(text: String) -> String:
    """`text` without the white space at either end."""
    from hostkeeper_steps._text import trim

    return trim(text)


def system_launcher() -> LaunchdLauncher[LaunchctlProcess, SystemPace, NoLog]:
    """The launcher of the host: the system's `launchctl`, its clock and `STEP_JOBS_DIR`."""
    return LaunchdLauncher[LaunchctlProcess, SystemPace, NoLog](
        LaunchctlProcess.system(LAUNCHCTL_DEADLINE_MS), SystemPace(), String(STEP_JOBS_DIR), NoLog()
    )
