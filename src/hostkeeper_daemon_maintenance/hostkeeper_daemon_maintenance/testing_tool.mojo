# =============================================================================
# testing_tool.mojo -- the tool fakes of the tests of the maintenance look: tools that answer by program and argument list, and a
# lock wait that records and never sleeps.
# =============================================================================
#
# Test support; it counts toward the coverage of the package. `KeyedToolRunner` is a `ToolRunner` that answers by program and exact
# argument list (the port of `FakeLaunchctl` of crates/hostkeeper-launchd/src/fake.rs, lines 30-73), for the tests whose several
# programs or several argument lists cannot be scripted in call order (`FakeToolRunner`, in tool_runner.mojo, answers in call order
# and is used where order suffices). `RecordedWaits` is a `LockWaiter` that records each wait and never sleeps (testing.rs, lines
# 853-876 of the daemon's Rust), `BoundedWaits` a `LockWait` over one, and `args`, `success` and `exited` are small makers.
# Nothing here sleeps or reads a clock.
#
# Deviations from the Rust: the Rust fake keys its answers by the argument list alone (it holds one program); this one keys by the
# program too. A runner and a waiter are handles (an `ArcPointer` to the state under a `SpinMutex`): copies share the script, the calls
# and the waits.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from hostkeeper_daemon_maintenance.collect_listing import LockWait, LockWaiter
from hostkeeper_daemon_maintenance.tool_runner import ToolCall, ToolFailure, ToolOutput, ToolRunner


struct _Reply(Copyable, Movable):
    """One answer: an output or a failure."""

    var output: Optional[ToolOutput]
    var failure: Optional[ToolFailure]

    def __init__(out self, var output: Optional[ToolOutput], var failure: Optional[ToolFailure]):
        self.output = output^
        self.failure = failure^


struct _Entry(Copyable, Movable):
    """The script of one program and argument list: the answers used once, in order, and the one used after them."""

    var program: String
    var args: List[String]
    var queued: List[_Reply]
    var steady: Optional[_Reply]

    def __init__(out self, program: String, var args: List[String]):
        self.program = program.copy()
        self.args = args^
        self.queued = List[_Reply]()
        self.steady = None


struct _KeyedState(Movable):
    var lock: SpinMutex
    var entries: List[_Entry]
    var calls: List[ToolCall]

    def __init__(out self):
        self.lock = SpinMutex()
        self.entries = List[_Entry]()
        self.calls = List[ToolCall]()


def _same_key(entry: _Entry, program: String, args: List[String]) -> Bool:
    return entry.program == program and entry.args == args


def _find(state: _KeyedState, program: String, args: List[String]) -> Int:
    """The place of the entry of the key, or -1."""
    for i in range(len(state.entries)):
        if _same_key(state.entries[i], program, args):
            return i
    return -1


struct KeyedToolRunner(ToolRunner, Copyable, Movable):
    """A tool that answers by program and exact argument list, and keeps every call. A handle: copies share one script."""

    var _state: ArcPointer[_KeyedState]

    def __init__(out self):
        self._state = ArcPointer[_KeyedState](_KeyedState())

    def _entry_of(self, program: String, args: List[String]) -> Int:
        """The place of the entry of the key, made when there is none. The lock is held by the caller."""
        var at = _find(self._state[], program, args)
        if at < 0:
            self._state[].entries.append(_Entry(program, args.copy()))
            at = len(self._state[].entries) - 1
        return at

    def then(self, program: String, args: List[String], var output: ToolOutput):
        """The next call of exactly this program and arguments not yet answered ends with `output` (first in, first out)."""
        self._state[].lock.lock()
        var at = self._entry_of(program, args)
        self._state[].entries[at].queued.append(_Reply(Optional[ToolOutput](output^), Optional[ToolFailure]()))
        self._state[].lock.unlock()

    def then_failure(self, program: String, args: List[String], var failure: ToolFailure):
        """The next call of exactly this program and arguments not yet answered fails with `failure`."""
        self._state[].lock.lock()
        var at = self._entry_of(program, args)
        self._state[].entries[at].queued.append(_Reply(Optional[ToolOutput](), Optional[ToolFailure](failure^)))
        self._state[].lock.unlock()

    def always(self, program: String, args: List[String], var output: ToolOutput):
        """Every call of this key after its queue is used up ends with `output`; a later `always` for the key replaces this."""
        self._state[].lock.lock()
        var at = self._entry_of(program, args)
        self._state[].entries[at].steady = Optional[_Reply](_Reply(Optional[ToolOutput](output^), Optional[ToolFailure]()))
        self._state[].lock.unlock()

    def always_failure(self, program: String, args: List[String], var failure: ToolFailure):
        """Every call of this key after its queue is used up fails with `failure`; a later `always` for the key replaces this."""
        self._state[].lock.lock()
        var at = self._entry_of(program, args)
        self._state[].entries[at].steady = Optional[_Reply](_Reply(Optional[ToolOutput](), Optional[ToolFailure](failure^)))
        self._state[].lock.unlock()

    def calls(self) -> List[ToolCall]:
        """Every call, in order: program, arguments and deadline."""
        self._state[].lock.lock()
        var out = self._state[].calls.copy()
        self._state[].lock.unlock()
        return out^

    def calls_of(self, program: String) -> List[ToolCall]:
        """The calls of one program, in order."""
        var out = List[ToolCall]()
        var all = self.calls()
        for i in range(len(all)):
            if all[i].program == program:
                out.append(all[i].copy())
        return out^

    def run(self, program: String, args: List[String], deadline_secs: UInt64) raises ToolFailure -> ToolOutput:
        self._state[].lock.lock()
        self._state[].calls.append(ToolCall(program, args.copy(), deadline_secs))
        var reply = Optional[_Reply]()
        var at = _find(self._state[], program, args)
        if at >= 0:
            if len(self._state[].entries[at].queued) > 0:
                reply = Optional[_Reply](self._state[].entries[at].queued.pop(0))
            elif self._state[].entries[at].steady:
                reply = Optional[_Reply](self._state[].entries[at].steady.value().copy())
        self._state[].lock.unlock()
        if not reply:
            raise ToolFailure.spawn("the fake has no answer")
        var taken = reply.take()
        if taken.failure:
            raise taken.failure.take()
        return taken.output.take()


struct _WaitsState(Movable):
    var lock: SpinMutex
    var waits: List[UInt64]

    def __init__(out self):
        self.lock = SpinMutex()
        self.waits = List[UInt64]()


struct RecordedWaits(LockWaiter, Copyable, Movable):
    """A lock wait that waits for nothing and records each wait it was asked for, in seconds. A handle: copies share one record."""

    var _state: ArcPointer[_WaitsState]

    def __init__(out self):
        self._state = ArcPointer[_WaitsState](_WaitsState())

    def wait(self, secs: UInt64):
        """Records `secs`; never sleeps."""
        self._state[].lock.lock()
        self._state[].waits.append(secs)
        self._state[].lock.unlock()

    def waits(self) -> List[UInt64]:
        """The seconds of every wait asked for, in order."""
        self._state[].lock.lock()
        var out = self._state[].waits.copy()
        self._state[].lock.unlock()
        return out^


struct BoundedWaits(Copyable, Movable):
    """A `LockWait` of at most `bound_secs` made by a new `RecordedWaits`, and that record."""

    var lock: LockWait[RecordedWaits]
    var waits: RecordedWaits

    def __init__(out self, bound_secs: UInt64):
        var waits = RecordedWaits()
        self.lock = LockWait[RecordedWaits](waits.copy(), bound_secs)
        self.waits = waits^


def args(*words: String) -> List[String]:
    """An argument list."""
    var out = List[String]()
    for i in range(len(words)):
        out.append(words[i])
    return out^


def success(text: String) -> ToolOutput:
    """A tool that exited 0 with standard output `text`."""
    return ToolOutput.success(text)


def exited(code: Int, stdout: String, stderr: String) -> ToolOutput:
    """A tool that exited with `code`, writing `stdout` and `stderr`."""
    var out = ToolOutput.success(stdout)
    out.code = Optional[Int](code)
    out.stderr = ToolOutput.exit(code, stderr).stderr.copy()
    return out^
