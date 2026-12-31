# =============================================================================
# fake_io.mojo -- the fakes of the two ports that touch the operating system: a command runner that answers what it is told,
# and an in-memory transport for the health probe.
# =============================================================================
#
# The port of `FakeCommandRunner`, `Chunk` and `FakeConnect` of crates/hostkeeper-observe/src/fake.rs (the other fakes of
# that file are in fake.mojo). A fake is a handle: its copies share one state behind an `ArcPointer` and a spin lock of
# komira's `sync`, so a test keeps one copy and gives the other to the code under test.
#
# Deviations from the Rust:
# - `FakeCommandRunner.then` takes a `CommandOutput` and `then_error` a `RunError` (the Rust `then` takes a `Result`);
#   `calls` gives a `RunCall` of the argv and the deadline in milliseconds for each run.
# - A `Chunk` fails with an operating-system error number (`Chunk.fail(errno)`), where the Rust fails with an `io::ErrorKind`;
#   `FakeConnect.refuse` and `FakeConnect.fail_writes` take a number too. The error is `IoError.os(errno)`, so its text is
#   the text of the system followed by `(os error N)`. A transport with no connection scripted refuses with ECONNREFUSED.
# - A connection is a list of chunks and the place of the next one, where the Rust holds a queue.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_observe.error import RunError
from hostkeeper_observe.health import Connect, Duplex, errno_econnrefused
from hostkeeper_observe.ports import CommandOutput, CommandRunner, Deadline
from hostkeeper_observe.url import HealthAddr
from hostkeeper_steps._sys import IoError


@fieldwise_init
struct RunCall(Copyable, Movable):
    """One run a `FakeCommandRunner` was asked for."""

    var argv: List[String]
    """The program and its arguments."""
    var deadline_ms: UInt64
    """The deadline of the run, in milliseconds."""


struct _Answer(Movable):
    """What one run answers: an output or an error."""

    var output: Optional[CommandOutput]
    """The output, when the run is to give one."""
    var error: Optional[RunError]
    """The error, when the run is to fail."""

    def __init__(out self, var output: Optional[CommandOutput], var error: Optional[RunError]):
        self.output = output^
        self.error = error^


struct _RunnerState(Movable):
    """The script and the record of a `FakeCommandRunner`."""

    var lock: SpinMutex
    """Held while the state is read or written."""
    var answers: List[_Answer]
    """The answers, in the order they were given."""
    var next: Int
    """The place in `answers` of the answer the next run gives."""
    var calls: List[RunCall]
    """Every run, in order."""

    def __init__(out self):
        self.lock = SpinMutex()
        self.answers = List[_Answer]()
        self.next = 0
        self.calls = List[RunCall]()


struct FakeCommandRunner(CommandRunner, Copyable, Movable):
    """A command runner that answers what it is told, in order, and records every argv and deadline. With nothing left to
    answer it fails with `RunError.empty()`."""

    var _state: ArcPointer[_RunnerState]

    def __init__(out self):
        self._state = ArcPointer[_RunnerState](_RunnerState())

    def then(self, var output: CommandOutput):
        """The next run answers `output`."""
        self._state[].lock.lock()
        self._state[].answers.append(_Answer(Optional[CommandOutput](output^), Optional[RunError]()))
        self._state[].lock.unlock()

    def then_error(self, var error: RunError):
        """The next run fails with `error`."""
        self._state[].lock.lock()
        self._state[].answers.append(_Answer(Optional[CommandOutput](), Optional[RunError](error^)))
        self._state[].lock.unlock()

    def calls(self) -> List[RunCall]:
        """Every run, in order: its argv and its deadline."""
        self._state[].lock.lock()
        var out = self._state[].calls.copy()
        self._state[].lock.unlock()
        return out^

    def run(self, argv: List[String], deadline_ms: UInt64) raises RunError -> CommandOutput:
        self._state[].lock.lock()
        self._state[].calls.append(RunCall(argv.copy(), deadline_ms))
        var at = self._state[].next
        if at >= len(self._state[].answers):
            self._state[].lock.unlock()
            raise RunError.empty()
        self._state[].next = at + 1
        var failure = Optional[RunError]()
        var output = Optional[CommandOutput]()
        if self._state[].answers[at].error:
            failure = self._state[].answers[at].error.take()
        else:
            output = self._state[].answers[at].output.take()
        self._state[].lock.unlock()
        if failure:
            raise failure.take()
        return output.take()


struct Chunk(Copyable, Movable):
    """One step of what a fake peer does when read: give bytes, or fail."""

    comptime BYTES: Int = 0
    """Gives the bytes."""
    comptime FAIL: Int = 1
    """Fails with an operating-system error."""
    var kind: Int
    """`BYTES` or `FAIL`."""
    var data: List[UInt8]
    """The bytes of a `BYTES` chunk."""
    var errno: Int
    """The error number of a `FAIL` chunk."""

    def __init__(out self, kind: Int, var data: List[UInt8], errno: Int):
        self.kind = kind
        self.data = data^
        self.errno = errno

    @staticmethod
    def bytes(var data: List[UInt8]) -> Chunk:
        """A chunk that gives `data`."""
        return Chunk(Chunk.BYTES, data^, 0)

    @staticmethod
    def fail(errno: Int) -> Chunk:
        """A chunk that fails with the operating-system error `errno`."""
        return Chunk(Chunk.FAIL, List[UInt8](), errno)


struct _PeerScript(Movable):
    """The script and the record of a `FakeConnect`."""

    var lock: SpinMutex
    """Held while the state is read or written."""
    var connections: List[List[Chunk]]
    """What each connection plays, in the order they were given (a refused one is empty and listed in `refusals`)."""
    var refusals: List[Int]
    """For each connection: the error number it is refused with, 0 when it succeeds."""
    var next: Int
    """The place of the connection the next attempt takes."""
    var connected: List[Tuple[HealthAddr, Deadline]]
    """Every attempt: its address and deadline."""
    var written: List[UInt8]
    """Every byte written, over every connection."""
    var served: Int
    """How many bytes were read, over every connection."""
    var write_failure: Int
    """The error number every write fails with, 0 for none."""

    def __init__(out self):
        self.lock = SpinMutex()
        self.connections = List[List[Chunk]]()
        self.refusals = List[Int]()
        self.next = 0
        self.connected = List[Tuple[HealthAddr, Deadline]]()
        self.written = List[UInt8]()
        self.served = 0
        self.write_failure = 0


struct _FakeStream(Duplex, Movable):
    """One connection of `FakeConnect`."""

    var chunks: List[Chunk]
    """What the peer plays."""
    var at: Int
    """The place of the chunk the next read takes."""
    var script: ArcPointer[_PeerScript]
    """The state of the transport that opened this connection."""

    def __init__(out self, var chunks: List[Chunk], script: ArcPointer[_PeerScript]):
        self.chunks = chunks^
        self.at = 0
        self.script = script.copy()

    def read(mut self, mut buf: List[UInt8], cap: Int) raises IoError -> Int:
        if self.at >= len(self.chunks):
            return 0
        if self.chunks[self.at].kind == Chunk.FAIL:
            var errno = self.chunks[self.at].errno
            self.at += 1
            raise IoError.os(errno)
        var have = len(self.chunks[self.at].data)
        var n = min(have, cap)
        for i in range(n):
            buf.append(self.chunks[self.at].data[i])
        if n < have:
            var rest = List[UInt8]()
            for i in range(n, have):
                rest.append(self.chunks[self.at].data[i])
            self.chunks[self.at] = Chunk.bytes(rest^)
        else:
            self.at += 1
        self.script[].lock.lock()
        self.script[].served += n
        self.script[].lock.unlock()
        return n

    def write_all(mut self, data: List[UInt8]) raises IoError:
        self.script[].lock.lock()
        var failure = self.script[].write_failure
        if failure == 0:
            self.script[].written.extend(Span(data))
        self.script[].lock.unlock()
        if failure != 0:
            raise IoError.os(failure)


struct FakeConnect(Connect, Copyable, Movable):
    """An in-memory transport for the health probe: each connection plays the chunks it was given, then reports the end of
    the stream. It records every address connected to, every byte written, and how many bytes were read."""

    comptime Stream = _FakeStream
    """The connection this transport opens."""
    var _script: ArcPointer[_PeerScript]

    def __init__(out self):
        self._script = ArcPointer[_PeerScript](_PeerScript())

    def reply(self, var chunks: List[Chunk]):
        """The next connection succeeds and its peer plays `chunks`."""
        self._script[].lock.lock()
        self._script[].connections.append(chunks^)
        self._script[].refusals.append(0)
        self._script[].lock.unlock()

    def refuse(self, errno: Int):
        """The next connection fails with the operating-system error `errno`."""
        self._script[].lock.lock()
        self._script[].connections.append(List[Chunk]())
        self._script[].refusals.append(errno)
        self._script[].lock.unlock()

    def fail_writes(self, errno: Int):
        """Every write on a connection fails with `errno` from now on."""
        self._script[].lock.lock()
        self._script[].write_failure = errno
        self._script[].lock.unlock()

    def connected(self) -> List[Tuple[HealthAddr, Deadline]]:
        """Every connection attempt: its address and deadline."""
        self._script[].lock.lock()
        var out = self._script[].connected.copy()
        self._script[].lock.unlock()
        return out^

    def written(self) -> List[UInt8]:
        """Every byte written, over every connection."""
        self._script[].lock.lock()
        var out = self._script[].written.copy()
        self._script[].lock.unlock()
        return out^

    def served(self) -> Int:
        """How many bytes were read, over every connection."""
        self._script[].lock.lock()
        var out = self._script[].served
        self._script[].lock.unlock()
        return out

    def connect(self, addr: HealthAddr, deadline: Deadline) raises IoError -> _FakeStream:
        self._script[].lock.lock()
        self._script[].connected.append((addr.copy(), deadline.copy()))
        var at = self._script[].next
        var refusal = errno_econnrefused()
        var chunks = List[Chunk]()
        if at < len(self._script[].connections):
            self._script[].next = at + 1
            refusal = self._script[].refusals[at]
            chunks = self._script[].connections[at].copy()
        self._script[].lock.unlock()
        if refusal != 0:
            raise IoError.os(refusal)
        return _FakeStream(chunks^, self._script)
