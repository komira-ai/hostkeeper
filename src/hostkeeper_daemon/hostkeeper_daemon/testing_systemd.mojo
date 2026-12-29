# =============================================================================
# testing_systemd.mojo -- the spawner the tests of the systemd step launcher stand on: it records each program and its arguments
# and answers from a script, so that no `systemd-run` or `systemctl` is started.
# =============================================================================
#
# The port of the `Recorder` of crates/hostkeeper-steps/tests/systemd.rs and tests/systemd_additive.rs (the same struct, copied in
# both), and of their `captured` helper. It is library code because a Mojo test cannot share a helper file with another test; no
# production module imports it.
#
# Deviations from the Rust:
#   * A reply is a `Scripted`: a `Captured` (`Scripted.ok`) or an `IoError` (`Scripted.failed`, Rust's `Err(io::Error::other(..))`).
#     `Recorder.new(outcomes)` is the common case of captured answers only; `Recorder.answering(replies)` takes both kinds;
#     `Recorder()` has no reply (Rust's `Recorder::default()`), so a spawn is an error that says no reply is scripted (Rust's
#     `expect("a reply is scripted")` panics).
#   * `Recorder` is a handle: the launcher under test holds a copy and the test reads `calls()` from its own, as Rust passes
#     `&Recorder`.
#   * The arguments are `String`s, as `Spawner.spawn` takes them.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_steps._sys import IoError
from hostkeeper_steps.capture import Ring
from hostkeeper_steps.step_log import Captured

from hostkeeper_daemon.systemd_command import Program, Spawner


def captured(code: Optional[Int], stdout: String, stderr: String) -> Captured:
    """How a program ended: `code` (none when it was killed by a signal), and what it wrote to each stream."""
    var out = Ring()
    var err = Ring()
    out.push(stdout.as_bytes())
    err.push(stderr.as_bytes())
    return Captured(code.copy(), out^, err^)


struct Scripted(Copyable, Movable):
    """What the recorder answers to one spawn: how the program ended, or why it could not be run."""

    var ended: Optional[Captured]
    """The answer, when the program was run."""
    var error: Optional[IoError]
    """The error, when it could not be."""

    def __init__(out self, var ended: Optional[Captured], var error: Optional[IoError]):
        self.ended = ended^
        self.error = error^

    @staticmethod
    def ok(var ended: Captured) -> Self:
        """The program was run and ended as `ended` says."""
        return Self(Optional[Captured](ended^), Optional[IoError]())

    @staticmethod
    def failed(var error: IoError) -> Self:
        """The program could not be run."""
        return Self(Optional[Captured](), Optional[IoError](error^))


struct _RecorderState(Movable):
    var lock: SpinMutex
    var calls: List[Tuple[Program, List[String]]]
    var replies: List[Scripted]
    var next: Int

    def __init__(out self, var replies: List[Scripted]):
        self.lock = SpinMutex()
        self.calls = List[Tuple[Program, List[String]]]()
        self.replies = replies^
        self.next = 0


struct Recorder(Spawner, Copyable, Movable):
    """A spawner that records each program and its arguments, and answers from a script. Its copies are one recorder."""

    var _state: ArcPointer[_RecorderState]

    def __init__(out self):
        """A recorder with no reply scripted."""
        self._state = ArcPointer[_RecorderState](_RecorderState(List[Scripted]()))

    @staticmethod
    def new(var outcomes: List[Captured]) -> Self:
        """A recorder that answers each spawn with the next of `outcomes`, in order."""
        var replies = List[Scripted]()
        for k in range(len(outcomes)):
            replies.append(Scripted.ok(outcomes[k].copy()))
        return Self.answering(replies^)

    @staticmethod
    def answering(var replies: List[Scripted]) -> Self:
        """A recorder that answers each spawn with the next of `replies`, in order."""
        var made = Self()
        made._state = ArcPointer[_RecorderState](_RecorderState(replies^))
        return made^

    def calls(self) -> List[Tuple[Program, List[String]]]:
        """The programs started so far, each with its arguments, in order."""
        self._state[].lock.lock()
        var out = self._state[].calls.copy()
        self._state[].lock.unlock()
        return out^

    def spawn(self, program: Program, args: List[String]) raises IoError -> Captured:
        """Records the call and answers the next reply of the script; none left is an error."""
        self._state[].lock.lock()
        self._state[].calls.append(Tuple[Program, List[String]](program, args.copy()))
        var at = self._state[].next
        if at >= len(self._state[].replies):
            self._state[].lock.unlock()
            raise IoError.other("no reply is scripted")
        self._state[].next = at + 1
        var reply = self._state[].replies[at].copy()
        self._state[].lock.unlock()
        if reply.error:
            raise reply.error.take()
        return reply.ended.take()
