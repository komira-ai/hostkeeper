# =============================================================================
# stream_port.mojo -- the non-blocking byte stream a WebSocket runs on after its `101`, and an in-memory pair of them for tests.
# =============================================================================
#
# What the Rust does on a hyper `Upgraded` connection under tokio (`AsyncRead` and `AsyncWrite`, woken when it is ready) is, here,
# a stream whose reads and writes never wait: the console's stream and the SSH terminal are step functions the caller drives, and
# they ask the stream what is there now (design: no threads, no async runtime). `PollStream` is that stream; the api package
# implements it over its TLS stream (after it wrote the `101`), and `DuplexConn` is its in-memory double.
#
# Reads: `try_read` appends what has arrived to `dst` and answers how many bytes it appended (at least one), `POLL_WOULD_BLOCK`
# (-1) when nothing has arrived and the peer may still send, or 0 when the peer will send no more (it closed, or shut down its
# writing) and every byte it sent was read. Writes: `try_write` answers how many bytes of `data` it took, which may be fewer than
# `len(data)` (the caller offers the rest again) and is 0 when the stream took none because it is full. A stream that is closed
# here, or whose peer closed it, raises `PollError` on a write; a read after the end is 0, and after `close` raises.
#
# `DuplexConn` is one end of a pair of bounded byte queues: each direction holds at most `capacity` bytes, fixed when the pair is
# made, and a write that does not fit is taken in part. The ends share their state through an `ArcPointer`. Closing one end is seen
# by the other as the end of the stream once the bytes sent before it are read, as a TCP close is.
#
# Differences from the Rust: none of tokio's wake-ups: a caller that would block tries again at its next step.
# =============================================================================

from std.memory import ArcPointer

comptime POLL_WOULD_BLOCK: Int = -1
"""What `try_read` answers when nothing has arrived and the peer may still send."""


struct PollError(Copyable, Equatable, Movable, Writable):
    """Why a stream could not be read or written: its text says which."""

    var why: String

    def __init__(out self, why: String):
        self.why = why.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.why)


trait PollStream(Movable):
    """A byte stream that never waits: what a WebSocket's two sides run on once the connection is upgraded."""

    def try_read(mut self, mut dst: List[UInt8], max: Int) raises PollError -> Int:
        """Appends at most `max` (at least 1) of the bytes that have arrived to `dst` and says how many it appended;
        `POLL_WOULD_BLOCK` when none has arrived and the peer may send more; 0 when the peer has ended its side and every byte
        it sent was read. Raises when the stream was closed here or cannot be read."""
        ...

    def try_write(mut self, data: Span[UInt8, _]) raises PollError -> Int:
        """Takes some of the first bytes of `data` and says how many (0 when the stream is full): the caller offers the rest
        later. Raises when the stream was closed here or by its peer, or its writing was shut down."""
        ...

    def shutdown_write(mut self):
        """Ends this side's writing: the peer reads what was sent, then the end of the stream. Reading stays possible."""
        ...

    def close(mut self):
        """Closes the stream: nothing is read or written on it again, and the peer reads the end of the stream (its writes
        raise)."""
        ...


struct _Duplex(Movable):
    """What the two ends of a `DuplexConn` pair share: by side (0 and 1), the bytes waiting to be read on that side, and whether
    that side was closed and whether it shut down its writing."""

    var waiting: List[List[UInt8]]
    var closed: List[Bool]
    var shut: List[Bool]
    var capacity: Int

    def __init__(out self, capacity: Int):
        self.waiting = List[List[UInt8]]()
        self.waiting.append(List[UInt8]())
        self.waiting.append(List[UInt8]())
        self.closed = List[Bool]()
        self.closed.append(False)
        self.closed.append(False)
        self.shut = List[Bool]()
        self.shut.append(False)
        self.shut.append(False)
        self.capacity = capacity


struct DuplexConn(PollStream, Movable):
    """One end of an in-memory pair of bounded byte queues: `DuplexConn(capacity)` is the first end and `peer()` the other."""

    var _state: ArcPointer[_Duplex]
    var _side: Int

    def __init__(out self, capacity: Int):
        """The first end of a new pair, each direction holding at most `capacity` bytes (at least 1)."""
        self._state = ArcPointer[_Duplex](_Duplex(max(capacity, 1)))
        self._side = 0

    def __init__(out self, *, _state: ArcPointer[_Duplex], _side: Int):
        """For `peer` alone."""
        self._state = _state
        self._side = _side

    def peer(self) -> DuplexConn:
        """The other end of the pair; it shares every byte and every close with this one."""
        return DuplexConn(_state=self._state, _side=1 - self._side)

    def capacity(self) -> Int:
        """How many bytes each direction holds."""
        return self._state[].capacity

    def unread(self) -> Int:
        """How many bytes wait to be read on this end."""
        return len(self._state[].waiting[self._side])

    def try_read(mut self, mut dst: List[UInt8], max: Int) raises PollError -> Int:
        if max < 1:
            raise PollError("a read must ask for at least one byte")
        if self._state[].closed[self._side]:
            raise PollError("the stream is closed")
        var have = len(self._state[].waiting[self._side])
        if have > 0:
            var n = min(have, max)
            for i in range(n):
                dst.append(self._state[].waiting[self._side][i])
            var rest = List[UInt8]()
            for i in range(n, have):
                rest.append(self._state[].waiting[self._side][i])
            self._state[].waiting[self._side] = rest^
            return n
        var other = 1 - self._side
        if self._state[].closed[other] or self._state[].shut[other]:
            return 0
        return POLL_WOULD_BLOCK

    def try_write(mut self, data: Span[UInt8, _]) raises PollError -> Int:
        if self._state[].closed[self._side]:
            raise PollError("the stream is closed")
        if self._state[].shut[self._side]:
            raise PollError("the stream's writing was shut down")
        var other = 1 - self._side
        if self._state[].closed[other]:
            raise PollError("the peer closed the stream")
        var room = self._state[].capacity - len(self._state[].waiting[other])
        var n = min(room, len(data))
        for i in range(n):
            self._state[].waiting[other].append(data[i])
        return n

    def shutdown_write(mut self):
        self._state[].shut[self._side] = True

    def close(mut self):
        self._state[].closed[self._side] = True
        self._state[].waiting[self._side] = List[UInt8]()
