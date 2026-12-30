# =============================================================================
# tool_runner.mojo -- a program run to its end under a deadline, with its output, and the reasons a run is judged by.
# =============================================================================
#
# The port of the `Launchctl` seam of crates/hostkeeper-launchd (the trait, `LaunchctlOutput`, `LaunchctlError`, the
# process-backed runner and `FakeLaunchctl`) and of `run`, `run_ok`, `run_ok_named`, `exit_failure` and `run_failure` of
# crates/hostkeeper-daemon/src/login_account.rs, which `apt_packages` calls from `hostkeeper_daemon` (and `identity_group`, step
# H18, and `ssh`, step H23, will); the package sits below the daemon because every look, stage, upgrader and rebooter of step H22
# runs tools. The daemon runs a tool through `ToolRunner`; the program is an argument here where the Rust trait is made for one.
#
# Deviations from the Rust:
#   * `ToolRunner.run()` takes the program and the deadline (seconds) with the arguments; the Rust `Launchctl` holds the program and
#     the deadline in the runner. `run_ok` and `run_ok_named` take the deadline last, `RUN_DEADLINE_SECS` by default.
#   * `ProcessToolRunner` runs the child through komira's `supervisor.run_with_timeout`, with the environment of `child_env`
#     (the daemon's less the variables the service manager sets for the daemon alone), not an empty one: komira reads an empty
#     environment as "inherit". Standard input is at its end at once. A tool that exceeds its deadline is killed with its whole
#     process group. `ProcessToolRunner.in_c_locale()` is the runner every program of the maintenance package runs on (the
#     Rust's empty environment cannot be passed): the same environment as `ProcessToolRunner()` with `LC_ALL=C` set (an inherited `LC_ALL` replaced) and
#     `LANGUAGE` removed. This stands in for the Rust's empty environment, in which the parsers' English output was the only
#     output a tool could give; komira reads an empty environment as "inherit", so an empty one cannot be passed. The apt
#     install's four variables still ride on `/usr/bin/env`.
#   * `ProcessToolRunner.run_capped` is new: `run` with the bound of each stream given, which refuses a standard output that
#     reached the bound (the look's listing must not be parsed from half an output) where `run` returns the cut output.
#   * `FakeToolRunner` is a handle (copies share one script): `then`/`then_failure` queue an answer used once, in order;
#     `always`/`always_failure` give the answer of every call after the queue is used up; a call with no answer is a `Spawn`
#     failure `the fake has no answer`. Rust's fake keys its answers by argument list; this one answers in order of the calls,
#     which every test of the daemon's callers can script.
#   * `run_ok`'s reason names the first line of the standard error only when it is not blank, as the Rust `lines().next()`
#     does (a blank first line gives none, even when a later line holds text).
# =============================================================================

from std.memory import ArcPointer

from supervisor import ChildSpec, run_with_timeout
from supervisor.supervisor import process_environ
from sync import SpinMutex

from hostkeeper_install._text import lines, trim, utf8_lossy
from hostkeeper_observe.command import _why, child_env

comptime RUN_DEADLINE_SECS: UInt64 = 30
"""The deadline `run_ok` gives a tool unless told another."""

comptime OUTPUT_MAX: Int = 64 * 1024
"""How many bytes of each of a tool's standard output and standard error are kept (`OUTPUT_MAX` of the launchctl runner)."""

comptime _MAX_DEADLINE_SECS: UInt64 = 31_536_000_000
"""The longest deadline passed to komira: a thousand years."""


struct ToolOutput(Copyable, Movable):
    """How a tool ended: its exit code and what it wrote (`LaunchctlOutput`)."""

    var code: Optional[Int]
    """The exit code; `None` when the tool was ended by a signal."""
    var stdout: List[UInt8]
    var stderr: List[UInt8]

    def __init__(out self, code: Optional[Int], var stdout: List[UInt8], var stderr: List[UInt8]):
        self.code = code
        self.stdout = stdout^
        self.stderr = stderr^

    @staticmethod
    def success(stdout: String) -> Self:
        """Exit code 0 with `stdout` (`LaunchctlOutput::success`)."""
        return Self(Optional[Int](0), _bytes(stdout), List[UInt8]())

    @staticmethod
    def exit(code: Int, stderr: String) -> Self:
        """Exit code `code` with `stderr` and no standard output (`LaunchctlOutput::exit`)."""
        return Self(Optional[Int](code), List[UInt8](), _bytes(stderr))

    @staticmethod
    def signaled() -> Self:
        """A tool ended by a signal: no exit code and no output."""
        return Self(Optional[Int](), List[UInt8](), List[UInt8]())

    def stdout_text(self) -> String:
        """The standard output as text, ill-formed runs replaced."""
        return utf8_lossy(Span(self.stdout))

    def stderr_text(self) -> String:
        """The standard error as text, ill-formed runs replaced."""
        return utf8_lossy(Span(self.stderr))


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


struct ToolFailure(Copyable, Equatable, Movable, Writable):
    """A tool that did not end with an exit code (`RunFailure`): it could not be started, or it did not finish in time."""

    comptime SPAWN: Int = 0
    """The tool could not be started; `why` is the system's reason."""
    comptime TIMED_OUT: Int = 1
    """The tool's output had not ended by its deadline and it was killed."""

    var kind: Int
    var why: String

    def __init__(out self, kind: Int, why: String):
        self.kind = kind
        self.why = why.copy()

    @staticmethod
    def spawn(why: String) -> Self:
        """The tool could not be started, for `why`."""
        return Self(Self.SPAWN, why)

    @staticmethod
    def timed_out() -> Self:
        """The tool did not finish within its deadline."""
        return Self(Self.TIMED_OUT, String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.SPAWN:
            writer.write(self.why)
        else:
            writer.write("the tool did not finish within its deadline and was killed")


struct ToolCall(Copyable, Equatable, Movable):
    """One call a `FakeToolRunner` answered."""

    var program: String
    var args: List[String]
    var deadline_secs: UInt64

    def __init__(out self, program: String, var args: List[String], deadline_secs: UInt64):
        self.program = program.copy()
        self.args = args^
        self.deadline_secs = deadline_secs

    def __eq__(self, other: Self) -> Bool:
        return self.program == other.program and self.args == other.args and self.deadline_secs == other.deadline_secs

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


trait ToolRunner(Copyable, Deinitable, Movable):
    """Runs one program to its end (`Launchctl`). A handle: copies share what the runner holds."""

    def run(self, program: String, args: List[String], deadline_secs: UInt64) raises ToolFailure -> ToolOutput:
        """Runs `program` with `args`, waiting at most `deadline_secs` for it to end; how it ended, or why it did not."""
        ...


struct ProcessToolRunner(ToolRunner, Copyable, Movable):
    """Runs a program as a child process, its standard output and standard error each kept to `OUTPUT_MAX` bytes."""

    var _c_locale: Bool
    """True for the runner of `in_c_locale()`."""
    var _parent: Optional[List[String]]
    """The `KEY=VALUE` entries a child starts from when given; none means the daemon's own environment."""

    def __init__(out self):
        self._c_locale = False
        self._parent = None

    @staticmethod
    def with_environment(var parent: List[String], c_locale: Bool = False) -> Self:
        """A runner whose children start from the `KEY=VALUE` entries `parent` and not from the daemon's own environment;
        `c_locale` as for `in_c_locale()`."""
        var runner = Self()
        runner._c_locale = c_locale
        runner._parent = Optional[List[String]](parent^)
        return runner^

    @staticmethod
    def in_c_locale() -> Self:
        """The runner of every program of the maintenance package: the daemon's environment less the manager's, with `LC_ALL=C`
        and no `LANGUAGE`, so a tool writes the English text the parsers read."""
        var runner = Self()
        runner._c_locale = True
        return runner^

    def run(self, program: String, args: List[String], deadline_secs: UInt64) raises ToolFailure -> ToolOutput:
        return self._run_with(program, args, deadline_secs, OUTPUT_MAX, False)

    def run_capped(
        self, program: String, args: List[String], deadline_secs: UInt64, output_max: Int
    ) raises ToolFailure -> ToolOutput:
        """`run` with `output_max` the bound of each stream; a standard output that reached the bound is the spawn failure
        `the output was longer than <output_max> bytes`, not a cut output."""
        return self._run_with(program, args, deadline_secs, output_max, True)

    def _run_with(
        self, program: String, args: List[String], deadline_secs: UInt64, output_max: Int, refuse_full: Bool
    ) raises ToolFailure -> ToolOutput:
        var spec = ChildSpec(program)
        for i in range(len(args)):
            spec.with_arg(args[i])
        var env = List[String]()
        try:
            if self._parent:
                env = child_env(program, self._parent.value().copy())
            else:
                env = child_env(program, process_environ())
        except e:
            raise ToolFailure.spawn(String(e))
        if self._c_locale:
            env = _c_locale_env(env)
        spec.set_env(env^)
        var secs = min(deadline_secs, _MAX_DEADLINE_SECS)
        var limit = Int(secs * 1000)
        var code = Optional[Int]()
        var stdout = List[UInt8]()
        var stderr = List[UInt8]()
        var timed_out = False
        var failed = False
        var failure = String()
        try:
            var done = run_with_timeout(spec^, limit, output_max)
            timed_out = done.timed_out
            stdout = _bytes(done.stdout)
            stderr = _bytes(done.stderr)
            if done.exit.exit_code >= Int32(0):
                code = Optional[Int](Int(done.exit.exit_code))
        except e:
            failed = True
            failure = String(e)
        if failed:
            raise ToolFailure.spawn(_why(failure))
        if timed_out:
            raise ToolFailure.timed_out()
        if refuse_full and len(stdout) >= output_max:
            raise ToolFailure.spawn("the output was longer than " + String(output_max) + " bytes")
        return ToolOutput(code, stdout^, stderr^)


def _c_locale_env(env: List[String]) -> List[String]:
    """`env` without its `LC_ALL=` and `LANGUAGE=` entries, then `LC_ALL=C`."""
    var out = List[String]()
    for i in range(len(env)):
        var entry = env[i]
        if entry.startswith("LC_ALL=") or entry.startswith("LANGUAGE="):
            continue
        out.append(entry.copy())
    out.append("LC_ALL=C")
    return out^


struct _Answer(Copyable, Movable):
    var output: Optional[ToolOutput]
    var failure: Optional[ToolFailure]

    def __init__(out self, var output: Optional[ToolOutput], var failure: Optional[ToolFailure]):
        self.output = output^
        self.failure = failure^


struct _FakeState(Movable):
    var lock: SpinMutex
    var queued: List[_Answer]
    var steady: Optional[_Answer]
    var calls: List[ToolCall]

    def __init__(out self):
        self.lock = SpinMutex()
        self.queued = List[_Answer]()
        self.steady = None
        self.calls = List[ToolCall]()


struct FakeToolRunner(ToolRunner, Copyable, Movable):
    """A tool that answers what it is told, in the order of the calls, and keeps what it was asked. A handle: copies share one
    script and one list of calls."""

    var _state: ArcPointer[_FakeState]

    def __init__(out self):
        self._state = ArcPointer[_FakeState](_FakeState())

    def then(self, var output: ToolOutput):
        """The next call not yet answered ends with `output`."""
        self._state[].lock.lock()
        self._state[].queued.append(_Answer(Optional[ToolOutput](output^), Optional[ToolFailure]()))
        self._state[].lock.unlock()

    def then_failure(self, var failure: ToolFailure):
        """The next call not yet answered fails with `failure`."""
        self._state[].lock.lock()
        self._state[].queued.append(_Answer(Optional[ToolOutput](), Optional[ToolFailure](failure^)))
        self._state[].lock.unlock()

    def always(self, var output: ToolOutput):
        """Every call after the queued answers are used up ends with `output`."""
        self._state[].lock.lock()
        self._state[].steady = Optional[_Answer](_Answer(Optional[ToolOutput](output^), Optional[ToolFailure]()))
        self._state[].lock.unlock()

    def always_failure(self, var failure: ToolFailure):
        """Every call after the queued answers are used up fails with `failure`."""
        self._state[].lock.lock()
        self._state[].steady = Optional[_Answer](_Answer(Optional[ToolOutput](), Optional[ToolFailure](failure^)))
        self._state[].lock.unlock()

    def calls(self) -> List[ToolCall]:
        """Every call, in order."""
        self._state[].lock.lock()
        var out = self._state[].calls.copy()
        self._state[].lock.unlock()
        return out^

    def run(self, program: String, args: List[String], deadline_secs: UInt64) raises ToolFailure -> ToolOutput:
        self._state[].lock.lock()
        self._state[].calls.append(ToolCall(program, args.copy(), deadline_secs))
        var answer = Optional[_Answer]()
        if len(self._state[].queued) > 0:
            answer = Optional[_Answer](self._state[].queued.pop(0))
        elif self._state[].steady:
            answer = Optional[_Answer](self._state[].steady.value().copy())
        self._state[].lock.unlock()
        if not answer:
            raise ToolFailure.spawn("the fake has no answer")
        var taken = answer.take()
        if taken.failure:
            raise taken.failure.take()
        return taken.output.take()


def run_failure(what: String, failure: ToolFailure) -> String:
    """What a tool's failure to run says, as a reason that names the step and never the arguments (they may hold an account
    name): `what`, then why it did not run or did not finish."""
    if failure.kind == ToolFailure.SPAWN:
        return what + " could not be run: " + failure.why
    return what + " did not finish within its deadline"


def exit_failure(what: String, output: ToolOutput, with_stderr: Bool) -> String:
    """What a tool that did not exit 0 said: `what`, its exit code and, when `with_stderr`, the first line of its standard error;
    no arguments. `with_stderr` is false for a step whose arguments name an account, since what the tool writes may name it too."""
    if not output.code:
        return what + " was ended by a signal"
    var code = output.code.value()
    var all = lines(output.stderr_text())
    if with_stderr and len(all) > 0:
        var line = trim(all[0])
        if line.byte_length() > 0:
            return what + " failed with exit code " + String(code) + ": " + line
    return what + " failed with exit code " + String(code)


def run_tool[
    T: ToolRunner
](tool: T, what: String, program: String, args: List[String], deadline_secs: UInt64 = RUN_DEADLINE_SECS) raises String -> ToolOutput:
    """Runs `tool` with `args`; how it ended, or why it did not run (`run_failure`)."""
    try:
        return tool.run(program, args, deadline_secs)
    except failure:
        raise run_failure(what, failure)


def _run_checked[
    T: ToolRunner
](
    tool: T, what: String, program: String, args: List[String], deadline_secs: UInt64, with_stderr: Bool
) raises String -> String:
    var output = run_tool(tool, what, program, args, deadline_secs)
    if output.code and output.code.value() == 0:
        return output.stdout_text()
    raise exit_failure(what, output, with_stderr)


def run_ok[
    T: ToolRunner
](tool: T, what: String, program: String, args: List[String], deadline_secs: UInt64 = RUN_DEADLINE_SECS) raises String -> String:
    """`run_tool`, and the program's standard output when it exited 0, else why not (`exit_failure`, with the first line of its
    standard error): for a step whose arguments name no account."""
    return _run_checked(tool, what, program, args, deadline_secs, True)


def run_ok_named[
    T: ToolRunner
](tool: T, what: String, program: String, args: List[String], deadline_secs: UInt64 = RUN_DEADLINE_SECS) raises String -> String:
    """`run_ok` for a step whose arguments name an account: its reason is the step and the exit code alone."""
    return _run_checked(tool, what, program, args, deadline_secs, False)
