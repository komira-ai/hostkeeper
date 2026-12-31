# =============================================================================
# testing_stage.mojo -- the fake host the stage's tests drive: one handle that is the stage's programs, its disk, its lock waiter and its own packages.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/linux/testing.rs (lines 1-325): `Way`, `Call`, `Answer`, `TIMED_OUT`, `FakeHost` (`then`, `always`,
# `free`, `make_fails`, `own`, `calls`, `arg_lists`, `waits`, `made`, `measured`, `stage`), `host_with`, `params`, `params_scoped`. Copies of a `FakeHost` share one
# script, so a test keeps one copy to script answers and to read what the stage did after it gave the others away. A program's answer is scripted per exact
# argument list (any program): queued (given once, in order, before the steady one) or steady; asked something with no answer, a program cannot be run ("the
# fake has no answer"). The fake is also a `ToolRunner`, so the reboot kind's collectors can run "programs" of it. Nothing here sleeps or reads a clock: a wait is
# recorded and returns at once.
#
# Deviations from the Rust: `FakeProgram` is gone (program and deadline are arguments of the call); an `Answer` is a struct (output or failure text);
# `Result<u64, String>` of the free space is `free(bytes)` / `free_fails(why)`, the own packages `own(names)` / `own_fails(why)`; the scratch directory is
# `testing_look.scratch`, a `String` path; `args` is `testing_tool.args`.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true
from sync import SpinMutex

from hostkeeper_install._text import lines as split_lines
from hostkeeper_proto.agent_maintenance import LinuxScope as WireScope, MaintenanceKind as WireKind
from hostkeeper_daemon_maintenance.collect_listing import LockWaiter
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.hook_params import MaintainParams, ParamsError, maintain_of
from hostkeeper_daemon_maintenance.own import OwnPackages
from hostkeeper_daemon_maintenance.stage import Stage
from hostkeeper_daemon_maintenance.stage_programs import Disk, Programs
from hostkeeper_daemon_maintenance.testing_look import put_empty, scratch
from hostkeeper_daemon_maintenance.texts import name_set
from hostkeeper_daemon_maintenance.tool_runner import ToolFailure, ToolOutput, ToolRunner

comptime TIMED_OUT: String = "timed out"
"""An `Answer.failing(TIMED_OUT)` is a command that did not finish (`ToolFailure.timed_out()`) and the listing error text "timed out"."""


struct Way(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """How a program was run: as a command (output kept) or as a listing (standard output read as lines)."""

    comptime COMMAND: Int = 0
    comptime LISTING: Int = 1

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    @staticmethod
    def command() -> Way:
        return Way(Way.COMMAND)

    @staticmethod
    def listing() -> Way:
        return Way(Way.LISTING)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Command" if self.kind == Way.COMMAND else "Listing")


struct Call(Copyable, Equatable, Movable, Writable):
    """One program run the fake was asked for: the program's path, how, its arguments and its deadline in seconds."""

    var program: String
    var way: Way
    var args: List[String]
    var deadline_secs: UInt64

    def __init__(out self, program: String, way: Way, var args: List[String], deadline_secs: UInt64):
        self.program = program
        self.way = way
        self.args = args^
        self.deadline_secs = deadline_secs

    def __eq__(self, other: Self) -> Bool:
        return (
            self.program == other.program
            and self.way == other.way
            and self.args == other.args
            and self.deadline_secs == other.deadline_secs
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Call { program: ", self.program, ", way: ", self.way, ", args: [")
        for i in range(len(self.args)):
            if i > 0:
                writer.write(", ")
            writer.write(self.args[i])
        writer.write("], deadline_secs: ", self.deadline_secs, " }")


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


struct Answer(Copyable, Movable):
    """What the fake answers to a program: an output, or why it could not be run."""

    var output: Optional[ToolOutput]
    var why: String
    """When `output` is none: why the program could not be run."""

    def __init__(out self, var output: Optional[ToolOutput], why: String):
        self.output = output^
        self.why = why

    @staticmethod
    def ran(code: Int, stdout: String, stderr: String) -> Answer:
        """A run that exited `code`, wrote `stdout` and `stderr`."""
        return Answer(Optional[ToolOutput](ToolOutput(Optional[Int](code), _bytes(stdout), _bytes(stderr))), "")

    @staticmethod
    def signalled() -> Answer:
        """A run ended by a signal."""
        return Answer(Optional[ToolOutput](ToolOutput.signaled()), "")

    @staticmethod
    def failing(why: String) -> Answer:
        """A run that could not be made; `failing(TIMED_OUT)` did not finish."""
        return Answer(Optional[ToolOutput](), why)

    @staticmethod
    def timed_out() -> Answer:
        return Answer.failing(TIMED_OUT)


struct _Entry(Copyable, Movable):
    var key: List[String]
    var queued: List[Answer]
    var steady: Optional[Answer]

    def __init__(out self, var key: List[String]):
        self.key = key^
        self.queued = List[Answer]()
        self.steady = None


struct _Script(Movable):
    var lock: SpinMutex
    var entries: List[_Entry]
    var calls: List[Call]
    var waits: List[UInt64]
    var made: List[String]
    var measured: List[String]
    var make_fails: Optional[String]
    var free_bytes: UInt64
    var free_error: Optional[String]
    var own_names: List[String]
    var own_error: Optional[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.entries = List[_Entry]()
        self.calls = List[Call]()
        self.waits = List[UInt64]()
        self.made = List[String]()
        self.measured = List[String]()
        self.make_fails = None
        self.free_bytes = UInt64.max
        self.free_error = None
        var names = List[String]()
        names.append("hostkeeper")
        names.append("nginx")
        self.own_names = names^
        self.own_error = None


def _slot(mut script: _Script, args: List[String]) -> Int:
    """The index of the entry of exactly `args`, made when there is none (the lock is held)."""
    for i in range(len(script.entries)):
        if script.entries[i].key == args:
            return i
    script.entries.append(_Entry(args.copy()))
    return len(script.entries) - 1


struct FakeHost(Programs, Disk, LockWaiter, OwnPackages, ToolRunner, Copyable, Movable):
    """The fake host: a handle, copies share the script."""

    var _state: ArcPointer[_Script]

    def __init__(out self):
        self._state = ArcPointer[_Script](_Script())

    def then(self, args: List[String], var answer: Answer):
        """The next run of exactly `args` answers `answer`, once (first in, first out per argument list)."""
        self._state[].lock.lock()
        var at = _slot(self._state[], args)
        self._state[].entries[at].queued.append(answer^)
        self._state[].lock.unlock()

    def always(self, args: List[String], var answer: Answer):
        """Every run of exactly `args` answers `answer` once its queued answers are used up; a later `always` replaces it."""
        self._state[].lock.lock()
        var at = _slot(self._state[], args)
        self._state[].entries[at].steady = Optional[Answer](answer^)
        self._state[].lock.unlock()

    def free(self, bytes: UInt64):
        """The disk has `bytes` free."""
        self._state[].lock.lock()
        self._state[].free_bytes = bytes
        self._state[].free_error = None
        self._state[].lock.unlock()

    def free_fails(self, why: String):
        """Reading the free space fails with `why`."""
        self._state[].lock.lock()
        self._state[].free_error = Optional[String](why)
        self._state[].lock.unlock()

    def make_fails(self, why: String):
        """Making a directory fails with `why` (after the directory is recorded)."""
        self._state[].lock.lock()
        self._state[].make_fails = Optional[String](why)
        self._state[].lock.unlock()

    def own(self, names: List[String]):
        """hostkeeper's own packages are `names`."""
        self._state[].lock.lock()
        self._state[].own_names = name_set(names)
        self._state[].own_error = None
        self._state[].lock.unlock()

    def own_fails(self, why: String):
        """hostkeeper's own packages cannot be read: `why`."""
        self._state[].lock.lock()
        self._state[].own_error = Optional[String](why)
        self._state[].lock.unlock()

    def calls(self) -> List[Call]:
        """Every program run asked for, in order."""
        self._state[].lock.lock()
        var out = self._state[].calls.copy()
        self._state[].lock.unlock()
        return out^

    def arg_lists(self) -> List[List[String]]:
        """The arguments of every program run asked for, in order."""
        var out = List[List[String]]()
        var all = self.calls()
        for i in range(len(all)):
            out.append(all[i].args.copy())
        return out^

    def waits(self) -> List[UInt64]:
        """The seconds of each wait for a held lock, in order."""
        self._state[].lock.lock()
        var out = self._state[].waits.copy()
        self._state[].lock.unlock()
        return out^

    def made(self) -> List[String]:
        """The directories `make_dir` was asked for, in order."""
        self._state[].lock.lock()
        var out = self._state[].made.copy()
        self._state[].lock.unlock()
        return out^

    def measured(self) -> List[String]:
        """The directories `free_bytes` was asked for, in order."""
        self._state[].lock.lock()
        var out = self._state[].measured.copy()
        self._state[].lock.unlock()
        return out^

    def _answer(self, program: String, way: Way, deadline_secs: UInt64, args: List[String]) -> Answer:
        """The answer to a run of `program` with `args`, recorded."""
        self._state[].lock.lock()
        self._state[].calls.append(Call(program, way, args.copy(), deadline_secs))
        var found = Optional[Answer]()
        for i in range(len(self._state[].entries)):
            if self._state[].entries[i].key == args:
                if len(self._state[].entries[i].queued) > 0:
                    found = Optional[Answer](self._state[].entries[i].queued.pop(0))
                elif self._state[].entries[i].steady:
                    found = Optional[Answer](self._state[].entries[i].steady.value().copy())
                break
        self._state[].lock.unlock()
        if found:
            return found.take()
        return Answer.failing("the fake has no answer")

    def command(self, program: String, args: List[String], deadline_secs: UInt64) raises ToolFailure -> ToolOutput:
        var answer = self._answer(program, Way.command(), deadline_secs, args)
        if answer.output:
            return answer.output.take()
        if answer.why == TIMED_OUT:
            raise ToolFailure.timed_out()
        raise ToolFailure.spawn(answer.why)

    def listing(self, program: String, args: List[String], deadline_secs: UInt64, mut lines: List[String]) raises String -> Optional[Int]:
        var answer = self._answer(program, Way.listing(), deadline_secs, args)
        if not answer.output:
            raise answer.why
        var output = answer.output.take()
        var cut = split_lines(output.stdout_text())
        for i in range(len(cut)):
            lines.append(cut[i].copy())
        return output.code

    def run(self, program: String, args: List[String], deadline_secs: UInt64) raises ToolFailure -> ToolOutput:
        return self.command(program, args, deadline_secs)

    def make_dir(self, dir: String) raises String:
        self._state[].lock.lock()
        self._state[].made.append(dir)
        var why = self._state[].make_fails.copy()
        self._state[].lock.unlock()
        if why:
            raise why.value()

    def free_bytes(self, dir: String) raises String -> UInt64:
        self._state[].lock.lock()
        self._state[].measured.append(dir)
        var why = self._state[].free_error.copy()
        var bytes = self._state[].free_bytes
        self._state[].lock.unlock()
        if why:
            raise why.value()
        return bytes

    def wait(self, secs: UInt64):
        """Records the wait; never sleeps."""
        self._state[].lock.lock()
        self._state[].waits.append(secs)
        self._state[].lock.unlock()

    def names(self) raises String -> List[String]:
        self._state[].lock.lock()
        var why = self._state[].own_error.copy()
        var names = self._state[].own_names.copy()
        self._state[].lock.unlock()
        if why:
            raise why.value()
        return names^

    def stage(self, root: String, lock_wait_secs: UInt64) -> Stage[FakeHost, FakeHost, FakeHost, FakeHost]:
        """The stage over `HostRoot.at(root)` and four copies of this fake."""
        return Stage[FakeHost, FakeHost, FakeHost, FakeHost](
            HostRoot.at(root), self.copy(), self.copy(), self.copy(), self.copy(), lock_wait_secs
        )


def host_with(name: String, program: String) raises -> String:
    """A scratch directory `name` holding an empty file at the host path `program` (its directories made); the directory."""
    var root = scratch(name)
    put_empty(root, program)
    return root


def params(scope: WireScope) raises ParamsError -> MaintainParams:
    """The parameters of a `linux` run under `scope`."""
    return params_scoped(scope.value)


def params_scoped(scope: Int) raises ParamsError -> MaintainParams:
    """The parameters of a `linux` run whose `linux_scope` is the wire number `scope` (0 and 9 are accepted by `MaintainParams.new()`)."""
    var kinds = List[WireKind]()
    kinds.append(WireKind(WireKind.MAINTENANCE_KIND_LINUX))
    var maintain = maintain_of("run-1", kinds^)
    maintain.linux_scope = WireScope(scope)
    return MaintainParams.new(maintain^)


def outcome_of(fake: FakeHost, root: String, lock_wait_secs: UInt64, params: MaintainParams) -> Optional[KindError]:
    """What the stage over `fake` and the files under `root` ends with: none when it succeeds, else its error."""
    try:
        fake.stage(root, lock_wait_secs).run(params)
    except e:
        return Optional[KindError](e^)
    return None


def assert_staged(outcome: Optional[KindError]) raises:
    """The stage succeeded."""
    if outcome:
        assert_true(False, "the stage did not succeed: " + String(outcome.value()))


def assert_deferred(outcome: Optional[KindError], reason: String, detail: String) raises:
    """The stage deferred (exit 75, nothing touched) with exactly `reason` and `detail`."""
    assert_true(Bool(outcome), "the stage succeeded; expected a deferral of " + reason)
    assert_true(outcome.value().is_deferred, "not a deferral: " + String(outcome.value()))
    assert_equal(outcome.value().reason, reason)
    assert_equal(outcome.value().detail, detail)


def joined(list: List[String]) -> String:
    """The words of `list` with a space between: a list of arguments made one comparable text."""
    var out = String()
    for i in range(len(list)):
        if i > 0:
            out += " "
        out += list[i]
    return out^


def joined_lists(lists: List[List[String]]) -> String:
    """Each list of `lists` as `joined`, with " | " between: the arguments of every call made one comparable text."""
    var out = String()
    for i in range(len(lists)):
        if i > 0:
            out += " | "
        out += joined(lists[i])
    return out^


def joined_calls(calls: List[Call]) -> String:
    """Each call of `calls` on a line of its own."""
    var out = String()
    for i in range(len(calls)):
        out += String(calls[i]) + "\n"
    return out^


def numbers(list: List[UInt64]) -> String:
    """The numbers of `list` with a comma between."""
    var out = String()
    for i in range(len(list)):
        if i > 0:
            out += ","
        out += String(list[i])
    return out^


def assert_size(got: Optional[UInt64], want: UInt64, label: String = "") raises:
    """`got` is some size, exactly `want`."""
    assert_true(Bool(got), "no size for " + label)
    assert_equal(got.value(), want, label)


def assert_no_size(got: Optional[UInt64], label: String = "") raises:
    """`got` is none."""
    if got:
        assert_true(False, "a size for " + label + ": " + String(got.value()))
