# =============================================================================
# xcode_store.mojo -- the Xcode store, as the stage reads it: `GET /v1/xcode/<sha256>` from a byte on, its body given to a sink.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/xcode/store.rs (lines 1-60 and the trait): `StoreError`, the trait
# `Store`, and what the Rust takes from `hostkeeper_link` (`Got`, `GetError`, `Limit`). The Rust reads the coordinator's heartbeat
# surface over the host's mutual TLS, from a byte on so that a broken copy resumes (`CoordinatorGet::get_from`); a read that fails
# half-way has given its bytes to the sink already.
#
# Deviations from the Rust:
#   * `hostkeeper_link` (Mojo) has no client of the coordinator's `GET` paths yet, so `HostStore` (the config and pki directory it
#     reads, its address, its TCP transport) is not ported. `UnusableStore` stands in for it on a host: every read fails
#     `StoreError.unusable("...")`, which the stage defers `xcode_fetch_failed` for, and so neither the `xcode` kind's prepare
#     nor the probe's archive check can fetch an archive on this build. When the link has the client, `HostStore` is one more
#     `Store`, over the config and certificate the Rust names;
#   * `Limit` is two arguments, `max_bytes` and `deadline_secs`; the sink is a trait (`ChunkSink`) taken by `mut`, where the Rust
#     passed a `FnMut` closure;
#   * `GetError` is one struct over a tag, with the variants the stage tells apart (`TOO_LONG`, `SINK`, `TRUNCATED`, `DEADLINE`,
#     `LINK`) and `OTHER` for the rest (`Path`, `NotEnrolled`, `Status`); each writes the Rust's text;
#   * `FakeStore` is new: it answers by scripted reads and keeps the path, start, bound and deadline of each.
#
# Not ported: `HostStore` (above), `impl Store for CoordinatorGet`.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from hostkeeper_steps._sys import IoError


struct GetError(Copyable, Equatable, Movable, Writable):
    """Why a call got no body."""

    comptime LINK: Int = 0
    """The coordinator could not be reached, was not the coordinator, or answered with a head that is no answer this call reads."""
    comptime TOO_LONG: Int = 1
    """The body is longer than the call takes."""
    comptime TRUNCATED: Int = 2
    """The connection ended before the whole body came."""
    comptime DEADLINE: Int = 3
    """The call took longer than its bound."""
    comptime SINK: Int = 4
    """The caller's sink refused a chunk."""
    comptime OTHER: Int = 5
    """Any other failure: the text says which."""
    var kind: Int
    var text: String
    """`LINK`, `SINK` and `OTHER`: what happened."""
    var length: UInt64
    """`TOO_LONG`: how long the body is."""
    var max: UInt64
    """`TOO_LONG`: how long the call takes."""

    def __init__(out self, kind: Int, text: String, length: UInt64, max: UInt64):
        self.kind = kind
        self.text = text.copy()
        self.length = length
        self.max = max

    @staticmethod
    def link(text: String) -> Self:
        return Self(Self.LINK, text, 0, 0)

    @staticmethod
    def too_long(length: UInt64, max: UInt64) -> Self:
        return Self(Self.TOO_LONG, String(), length, max)

    @staticmethod
    def truncated() -> Self:
        return Self(Self.TRUNCATED, String(), 0, 0)

    @staticmethod
    def deadline() -> Self:
        return Self(Self.DEADLINE, String(), 0, 0)

    @staticmethod
    def sink(text: String) -> Self:
        return Self(Self.SINK, text, 0, 0)

    @staticmethod
    def other(text: String) -> Self:
        return Self(Self.OTHER, text, 0, 0)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.text == other.text
            and self.length == other.length
            and self.max == other.max
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.TOO_LONG:
            writer.write("the body is ", self.length, " bytes, more than the ", self.max, " the call takes")
        elif self.kind == Self.TRUNCATED:
            writer.write("the connection ended before the whole body came")
        elif self.kind == Self.DEADLINE:
            writer.write("the call took longer than its bound")
        elif self.kind == Self.SINK:
            writer.write("the sink refused the body: ", self.text)
        else:
            writer.write(self.text)


struct StoreError(Copyable, Equatable, Movable, Writable):
    """Why the store gave no body."""

    comptime UNUSABLE: Int = 0
    """The client of the coordinator could not be made."""
    comptime GET: Int = 1
    """The read itself failed."""
    var kind: Int
    var text: String
    """`UNUSABLE`: why."""
    var get: GetError
    """`GET`: the read's failure."""

    def __init__(out self, kind: Int, text: String, var get: GetError):
        self.kind = kind
        self.text = text.copy()
        self.get = get^

    @staticmethod
    def unusable(text: String) -> Self:
        """The coordinator cannot be reached, for `text`."""
        return Self(Self.UNUSABLE, text, GetError.other(String()))

    @staticmethod
    def of_get(var get: GetError) -> Self:
        """The read failed with `get`."""
        return Self(Self.GET, String(), get^)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text and self.get == other.get

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """"the coordinator cannot be reached: {text}" / the read's own text."""
        if self.kind == Self.UNUSABLE:
            writer.write("the coordinator cannot be reached: ", self.text)
        else:
            writer.write(self.get)


struct Got(Copyable, Equatable, Movable, Writable):
    """What a read that gave no error found."""

    var found: Bool
    """A 200: its body, `bytes` long, went to the sink; false for a 404."""
    var bytes: UInt64

    def __init__(out self, found: Bool, bytes: UInt64):
        self.found = found
        self.bytes = bytes

    @staticmethod
    def body(bytes: UInt64) -> Self:
        """A 200 whose body of `bytes` bytes went to the sink."""
        return Self(True, bytes)

    @staticmethod
    def not_found() -> Self:
        """A 404: the coordinator has no such file for this host."""
        return Self(False, 0)

    def __eq__(self, other: Self) -> Bool:
        return self.found == other.found and self.bytes == other.bytes

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.found:
            writer.write("Body(", self.bytes, ")")
        else:
            writer.write("NotFound")


trait ChunkSink:
    """Where a read's body goes, a chunk at a time."""

    def put(mut self, chunk: List[UInt8]) raises IoError:
        """Takes the next chunk of the body; raises when it cannot, which ends the read."""
        ...


trait Store(Copyable, Deinitable, Movable):
    """The coordinator's store, read from a byte on."""

    def get_from[
        K: ChunkSink
    ](self, path: String, first: UInt64, max_bytes: UInt64, deadline_secs: UInt64, mut sink: K) raises StoreError -> Got:
        """Reads `path` from its byte `first` on, at most `max_bytes` bytes, within `deadline_secs`, giving the bytes to `sink`:
        what it found, or why the store gave no body."""
        ...


struct UnusableStore(Store, Copyable, Movable):
    """The store of a build that has no client of the coordinator's store: every read fails `StoreError.unusable`."""

    def __init__(out self):
        pass

    def get_from[
        K: ChunkSink
    ](self, path: String, first: UInt64, max_bytes: UInt64, deadline_secs: UInt64, mut sink: K) raises StoreError -> Got:
        raise StoreError.unusable("this build has no client of the coordinator's Xcode store")


struct StoreRead(Copyable, Equatable, Movable):
    """One read of a `FakeStore`: the path, its first byte, the most bytes it took and its deadline."""

    var path: String
    var first: UInt64
    var max_bytes: UInt64
    var deadline_secs: UInt64

    def __init__(out self, path: String, first: UInt64, max_bytes: UInt64, deadline_secs: UInt64):
        self.path = path.copy()
        self.first = first
        self.max_bytes = max_bytes
        self.deadline_secs = deadline_secs

    def __eq__(self, other: Self) -> Bool:
        return (
            self.path == other.path
            and self.first == other.first
            and self.max_bytes == other.max_bytes
            and self.deadline_secs == other.deadline_secs
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct _Reply(Copyable, Movable):
    var chunks: List[List[UInt8]]
    var failure: Optional[StoreError]
    var not_found: Bool

    def __init__(out self, var chunks: List[List[UInt8]], var failure: Optional[StoreError], not_found: Bool):
        self.chunks = chunks^
        self.failure = failure^
        self.not_found = not_found


struct _FakeState(Movable):
    var lock: SpinMutex
    var replies: List[_Reply]
    var reads: List[StoreRead]

    def __init__(out self):
        self.lock = SpinMutex()
        self.replies = List[_Reply]()
        self.reads = List[StoreRead]()


struct FakeStore(Store, Copyable, Movable):
    """A store that answers its scripted reads in order, one per call: some chunks, then a 200, a 404 or a failure. A read with no
    answer left fails as an unusable store. A handle: copies share one script and one record."""

    var _state: ArcPointer[_FakeState]

    def __init__(out self):
        self._state = ArcPointer[_FakeState](_FakeState())

    def then_body(self, var chunks: List[List[UInt8]]):
        """The next read gives `chunks` to the sink and ends with a 200 of their bytes."""
        self._state[].lock.lock()
        self._state[].replies.append(_Reply(chunks^, Optional[StoreError](), False))
        self._state[].lock.unlock()

    def then_not_found(self):
        """The next read ends with a 404."""
        self._state[].lock.lock()
        self._state[].replies.append(_Reply(List[List[UInt8]](), Optional[StoreError](), True))
        self._state[].lock.unlock()

    def then_failure(self, var chunks: List[List[UInt8]], var failure: StoreError):
        """The next read gives `chunks` to the sink and then fails with `failure`."""
        self._state[].lock.lock()
        self._state[].replies.append(_Reply(chunks^, Optional[StoreError](failure^), False))
        self._state[].lock.unlock()

    def reads(self) -> List[StoreRead]:
        """Every read, in order."""
        self._state[].lock.lock()
        var out = self._state[].reads.copy()
        self._state[].lock.unlock()
        return out^

    def get_from[
        K: ChunkSink
    ](self, path: String, first: UInt64, max_bytes: UInt64, deadline_secs: UInt64, mut sink: K) raises StoreError -> Got:
        self._state[].lock.lock()
        self._state[].reads.append(StoreRead(path, first, max_bytes, deadline_secs))
        var reply = Optional[_Reply]()
        if len(self._state[].replies) > 0:
            reply = Optional[_Reply](self._state[].replies.pop(0))
        self._state[].lock.unlock()
        if not reply:
            raise StoreError.unusable("the fake has no answer")
        var taken = reply.take()
        var given: UInt64 = 0
        for i in range(len(taken.chunks)):
            try:
                sink.put(taken.chunks[i])
            except e:
                raise StoreError.of_get(GetError.sink(e.message))
            given += UInt64(len(taken.chunks[i]))
        if taken.failure:
            raise taken.failure.take()
        if taken.not_found:
            return Got.not_found()
        return Got.body(given)
