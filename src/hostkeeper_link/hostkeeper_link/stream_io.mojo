# =============================================================================
# stream_io.mojo -- blocking reads and writes on a raw stream, each bounded by a deadline on the link's own clock.
# =============================================================================
#
# The port of the bounded connection of crates/hostkeeper-link/src/dial.rs (`Bounded`, `left_of`, the staged connection) and
# of the `share_of` of mtls.rs. komira's streams are non-blocking: a read or a write that cannot go on answers `pending`, and
# `park_on_pending` waits for the descriptor for one slice (50 ms here). The deadline is read on the link's `StepClock`
# between two slices, so a clock a test moves reaches it by being read, not by waiting; a call whose time is out is
# `TIMED_OUT` before it touches the stream, as `left_of` was.
#
# `Deadline` and `Staged` are the arithmetic of the staged connection: the connect and the handshake of one address have a
# share of what is left of the call, and the request and the reply of the address that answered have the rest of it. komira's
# connector bounds a handshake by its own real-time budget (`connect_tls` gives it the share), and these loops bound the
# transfer by the whole.
#
# Deviation from the Rust: the error of a TLS read or write is an s2n error number, not an operating-system one, so a read
# that fails after some bytes were read ends the data (the reply is judged by its length, as the Rust judged a connection
# closed without the TLS close), and a failure with nothing read is `UNEXPECTED_EOF`, the kind an empty reply has.
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.reactor import BACKEND_EPOLL, BACKEND_KQUEUE, Reactor
from async_rt.runtime.runtime import PerCoreAsyncRuntime
from http_core.transport.io_stream import IoStream, StreamIo
from http_core.transport.stream_park import park_on_pending
from std.sys.info import CompilationTarget

from hostkeeper_steps.clock import StepClock

from hostkeeper_link._errors import ErrorKind, kind_of_failure
from hostkeeper_link.ports import LinkError

comptime LinkRuntime = PerCoreAsyncRuntime[NoopSink]
"""The runtime type the link drives komira's streams under."""

comptime _PARK_US: Int32 = 50_000
"""How long one wait on a descriptor lasts."""

comptime _CHUNK: Int = 4096
"""How many bytes one read asks for."""


def new_reactor() raises LinkError -> Reactor[NoopSink]:
    """A reactor to drive one call on: epoll on Linux, kqueue on a Mac."""
    try:
        comptime if CompilationTarget.is_linux():
            return Reactor[NoopSink](NoopSink(_placeholder=UInt8(0)), BACKEND_EPOLL)
        return Reactor[NoopSink](NoopSink(_placeholder=UInt8(0)), BACKEND_KQUEUE)
    except e:
        raise LinkError.transport(kind_of_failure(String(e)))


def share_of(secs: UInt64, count: Int) -> UInt64:
    """The seconds each of `count` addresses has of a call's `secs` for its connect and its handshake: an equal share, and at
    least one."""
    var parts = UInt64(count)
    if parts < 1:
        parts = 1
    var share = secs // parts
    if share < 1:
        return 1
    return share


def left_of[C: StepClock](clock: C, deadline: UInt64) -> UInt64:
    """The seconds before `deadline` on `clock`; none once it is reached."""
    var now = clock.mono_secs()
    if now >= deadline:
        return 0
    return deadline - now


struct Deadline(Copyable, Movable):
    """The two deadlines of a staged connection, in seconds of the link's clock: `first` holds its connect and its handshake,
    `last` the request and the reply after it."""

    var first: UInt64
    var last: UInt64

    def __init__(out self, first: UInt64, last: UInt64):
        self.first = first
        self.last = last

    @staticmethod
    def staged(now: UInt64, share: UInt64, secs: UInt64) -> Self:
        """The deadlines of a connection made at `now` with `share` seconds until its handshake and `secs` in all; the share
        is never more than the whole."""
        var shorter = share
        if secs < shorter:
            shorter = secs
        return Self(now + shorter, now + secs)

    def at(self, handshook: Bool) -> UInt64:
        """The deadline that holds now: the first until the handshake completed, the last after it."""
        if handshook:
            return self.last
        return self.first


def _failure(res_errno: Int64) -> LinkError:
    """The link's error of a stream that failed with the number `res_errno`."""
    return LinkError.transport(ErrorKind.from_errno(Int(res_errno)))


def write_all[
    S: IoStream, C: StepClock
](mut stream: S, mut reactor: Reactor[NoopSink], clock: C, deadline: UInt64, data: Span[UInt8, _]) raises LinkError:
    """Writes all of `data` to `stream`; the call ends `TIMED_OUT` once `deadline` is reached on `clock`."""
    var sent = 0
    var total = len(data)
    while sent < total:
        if left_of(clock, deadline) == 0:
            raise LinkError.transport(ErrorKind.TIMED_OUT)
        var res: StreamIo
        try:
            res = stream.try_write[LinkRuntime](reactor, data[sent:total])
        except e:
            raise LinkError.transport(kind_of_failure(String(e)))
        if res.is_ready():
            sent += Int(res.n_bytes())
        elif res.is_pending():
            try:
                _ = park_on_pending[S, LinkRuntime](stream, reactor, res.pending_token(), True, _PARK_US)
            except e:
                raise LinkError.transport(kind_of_failure(String(e)))
        else:
            raise _failure(res.errno())


def read_to_end[
    S: IoStream, C: StepClock
](mut stream: S, mut reactor: Reactor[NoopSink], clock: C, deadline: UInt64, cap: Int) raises LinkError -> List[UInt8]:
    """Reads `stream` until its end or until `cap` bytes are read, whichever is first; `TIMED_OUT` once `deadline` is
    reached on `clock`. A read that fails after some bytes were read is the end of them; one that fails with none read is
    `UNEXPECTED_EOF`."""
    var got = List[UInt8]()
    var chunk = List[UInt8](length=_CHUNK, fill=UInt8(0))
    while len(got) < cap:
        if left_of(clock, deadline) == 0:
            raise LinkError.transport(ErrorKind.TIMED_OUT)
        var res: StreamIo
        try:
            res = stream.try_read[LinkRuntime](reactor, Span[UInt8](chunk))
        except e:
            if len(got) > 0:
                break
            raise LinkError.transport(kind_of_failure(String(e)))
        if res.is_ready():
            var n = Int(res.n_bytes())
            if n > cap - len(got):
                n = cap - len(got)
            for i in range(n):
                got.append(chunk[i])
        elif res.is_pending():
            try:
                _ = park_on_pending[S, LinkRuntime](stream, reactor, res.pending_token(), False, _PARK_US)
            except e:
                raise LinkError.transport(kind_of_failure(String(e)))
        elif res.is_eof():
            break
        else:
            if len(got) > 0:
                break
            raise LinkError.transport(ErrorKind.UNEXPECTED_EOF)
    return got^
