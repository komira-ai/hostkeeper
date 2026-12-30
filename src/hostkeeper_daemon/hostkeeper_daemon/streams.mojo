# =============================================================================
# streams.mojo -- where the command line's text goes: standard output and error, or two buffers a test reads back.
# =============================================================================
#
# The Rust `hostkeeper` functions take `&mut dyn Write` for standard output and error (`local.rs`, `cli.rs`) and print with
# `eprintln!`. Here a `Stream` is a small handle: the process's descriptor 1 or 2, or a buffer. Copies of a buffer stream share
# its text (an `ArcPointer` over a `SpinMutex`), so the test that made the stream reads what the command wrote to a copy.
#
# Deviations from the Rust:
#   * `Write` is not a trait here: a stream is one struct with a `kind`, as every Rust enum of this package is.
#   * `put` drops a write error, as the Rust code does (`drop(writeln!(..))`, `eprintln!`).
#   * The descriptor constructor is `Stream.fd(fd)` as the API names it; the field holding the number is `descriptor`.
# =============================================================================

from std.memory import ArcPointer

from libc.fd_write_all import write_all_fd
from sync import SpinMutex


struct _Buffer(Movable):
    """What the copies of one buffer stream share: the text so far, and the lock that guards it."""

    var lock: SpinMutex
    var text: String

    def __init__(out self):
        self.lock = SpinMutex()
        self.text = String()


struct Stream(Copyable, Movable):
    """Where text goes: a file descriptor, or a buffer a test reads back. A handle: copies share the buffer."""

    comptime FD: Int = 0
    """Text is written to a file descriptor of the process."""
    comptime BUFFER: Int = 1
    """Text is kept, for `text()`."""

    var kind: Int
    """`FD` or `BUFFER`."""
    var descriptor: Int32
    """`FD`: the descriptor (1 is standard output, 2 standard error)."""
    var _buffer: Optional[ArcPointer[_Buffer]]
    """`BUFFER`: the text so far."""

    def __init__(out self, kind: Int, descriptor: Int32, var shared: Optional[ArcPointer[_Buffer]]):
        self.kind = kind
        self.descriptor = descriptor
        self._buffer = shared^

    @staticmethod
    def fd(fd: Int32) -> Self:
        """The stream that writes to the descriptor `fd`."""
        return Self(Self.FD, fd, Optional[ArcPointer[_Buffer]]())

    @staticmethod
    def buffer() -> Self:
        """A stream that keeps what is written to it."""
        return Self(Self.BUFFER, Int32(-1), Optional[ArcPointer[_Buffer]](ArcPointer[_Buffer](_Buffer())))

    def put(self, text: String):
        """Writes `text` as it is (the caller ends its lines). A write error is dropped."""
        if self.kind == Self.BUFFER:
            ref shared = self._buffer.value()
            shared[].lock.lock()
            shared[].text += text
            shared[].lock.unlock()
            return
        try:
            _ = write_all_fd(self.descriptor, text.as_bytes(), "hostkeeper")
        except:
            pass

    def text(self) -> String:
        """Everything put so far into a buffer stream; the empty text for a descriptor."""
        if self.kind != Self.BUFFER:
            return String()
        ref shared = self._buffer.value()
        shared[].lock.lock()
        var seen = shared[].text.copy()
        shared[].lock.unlock()
        return seen^


struct Streams(Copyable, Movable):
    """The pair a process-level function writes to: standard output and standard error."""

    var out: Stream
    """Standard output."""
    var err: Stream
    """Standard error."""

    def __init__(out self, var out_: Stream, var err: Stream):
        self.out = out_^
        self.err = err^

    @staticmethod
    def process() -> Self:
        """The process's own descriptors 1 and 2."""
        return Self(Stream.fd(Int32(1)), Stream.fd(Int32(2)))

    @staticmethod
    def captured() -> Self:
        """Two buffers: what a test reads back."""
        return Self(Stream.buffer(), Stream.buffer())
