# =============================================================================
# conn_lane.mojo -- the listeners and the connection lane: the accept threads, the workers that serve a connection, and the health listener.
# =============================================================================
#
# The "Workers" row of the lane table (docs/design/mojo-hostkeeper.md, section 3.2) for the connections. One `AcceptThread` per listener (`hk-accept-hb`,
# `hk-accept-ctl`, `hk-accept-lan`, and `hk-health` for the plain-HTTP health listener) waits on its listening socket, takes each connection that waits, counts it
# open on its `Graceful` (so a stop that ends the accept leaves no accepted connection uncounted) and submits it to the `ConnLane`: komira's `FixedLane` named
# `hk-conn`, `workers` threads made at the start and never grown, a queue of 1024 (the smallest power of two that holds `MAX_CONNECTIONS`). A full queue is
# back-pressure: the accept thread keeps the connection it holds, tries again every `SUBMIT_RETRY_SECS`, and accepts no more meanwhile, so the kernel's backlog queues
# the rest and none is refused. A stop (`Graceful.stop`) ends each accept thread within `ACCEPT_POLL_MS` and closes its listening socket; a connection accepted
# before the stop is served to its end.
#
# A `ConnWork` is one accepted connection. For a TLS listener its `run` makes the connection's TLS from the listener's `ServerTls` (`Servers`: one lock guards the
# `ServerTls` of every listener, and a renewed pair a `TlsSource` applied is swapped in before each connection is made; the handshake runs outside the lock, since a
# connection co-owns the config it was made with), opens it with `open_made` (the PROXY header, the handshake within `CLIENT_PATIENCE`, the client's certificate, the
# refusal of `h2`), and serves its requests with `serve_upgrading` over a `LockedHandler` (every request is routed under the `SharedApi`'s lock). When the last
# answer carried an `Upgrade` the connection becomes a `StreamWork` of the stream lane (stream_lane.mojo) and the worker is free; a full stream lane ends what the
# route attached and closes the stream. For the health listener `run` serves one plain-HTTP request on the raw socket: `GET` or `HEAD` of `/healthz` or `/readyz`
# answered by `health_answer`, `404 not_found` for anything else, and the connection closes.
#
# `bind` makes a listening socket of a socket address text and names the address it got (port 0 resolved), as the Rust `bind_tcp` does.
#
# Differences from the Rust, stated:
#   * The Rust runs a task per connection under a semaphore of `max_connections`; here the cap is the lane's queue plus its workers (1024 waiting at most, as many
#     served as there are workers), shared by the listeners, and `ListenerConfig.max_connections` is not read.
#   * A handshake and a read spin on non-blocking calls up to `CLIENT_PATIENCE` (the api package's accept); a slow client holds a worker for that long. The
#     plain health connection and the back-pressure wait on `poll` and a short sleep instead.
#   * The health listener answers through the `SharedApi`'s lock (the `health` of `SharedApi`): the Rust reads its coordinator without one.
#   * A connection the full lane has not taken when the stop comes is closed by the accept thread that holds it (it was counted open, and is let go); the Rust's
#     accepted task is already running and finishes. A connection the lane has queued is served to its end.
#   * A listening socket that breaks (`EBADF`, `EINVAL`, ...) ends its accept thread and is written to a `ServeFailure` the program reads at its stop; the Rust's accept
#     loop returns the error to the task that joins it.
# =============================================================================

from std.memory import ArcPointer
from std.time import sleep

from async_rt.reactor.socket_io import errno_is_would_block, try_recv, try_send
from async_rt.reactor.socket_setup import shutdown_write as shutdown_socket_write, wait_readable
from async_rt.runtime.fixed_lane import FixedLane
from async_rt.runtime.io_lane import IoWork
from async_rt.runtime.named_thread import ThreadBody
from async_rt.runtime.tcp_stream import TcpListener
from clock import MonotonicClock
from containers.slab import Slab
from http_core.tls import ServerTls, TlsConnection
from log import ArgStr, Field, warn
from sync import SpinMutex

from hostkeeper_config.ip import IpAddr
from hostkeeper_coordinator_fleet.stream_port import PollStream
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_api.accept import Accepted, ByteStream, StreamError, TlsStream, accept_tcp
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.graceful import Graceful, Open
from hostkeeper_coordinator_api.listen import (
    CLIENT_PATIENCE,
    ListenerConfig,
    MAX_CONNECTIONS,
    open_made,
    serve_upgrading,
)
from hostkeeper_coordinator_api.tls_source import TlsSource
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Handler, Header, Peer, Surface, Upgrade

from hostkeeper_coordinator.shared_api import LockedHandler, SharedApi
from hostkeeper_coordinator.stream_lane import StreamLane, StreamWork, queue_capacity

comptime _MODULE = "hostkeeper_coordinator.conn_lane"

comptime CONN_LANE_NAME: StaticString = "hk-conn"
"""The name every worker of the connection lane carries."""
comptime ACCEPT_HEARTBEAT_NAME: StaticString = "hk-accept-hb"
"""The accept thread of the heartbeat listener."""
comptime ACCEPT_CONTROL_NAME: StaticString = "hk-accept-ctl"
"""The accept thread of the private listener."""
comptime ACCEPT_LAN_NAME: StaticString = "hk-accept-lan"
"""The accept thread of the LAN listener."""
comptime HEALTH_NAME: StaticString = "hk-health"
"""The accept thread of the health listener."""

comptime ACCEPT_POLL_MS: Int = 100
"""How long an accept thread waits on its socket before it looks at the stop again."""
comptime SUBMIT_RETRY_SECS = 0.01
"""How long an accept thread that holds a connection the full lane refused waits before it offers it again."""
comptime BACKLOG: Int = 1024
"""The backlog of a listening socket: what the kernel queues while the lane is full."""
comptime READ_POLL_MS: Int = 50
"""How long the health connection waits on its socket before it looks at its patience again."""
comptime WRITE_RETRY_SECS = 0.001
"""How long the health connection waits before it offers the rest of its answer again."""
comptime _CHUNK: Int = 4096


# ---- the listening socket ------------------------------------------------------------------------------------------------------


struct Listening(Movable):
    """A bound listening socket and the address it got."""

    var listener: TcpListener
    var address: String
    """The socket address as Rust's `SocketAddr` Display writes it: `192.0.2.4:5`, `[::1]:5`."""
    var port: Int

    def __init__(out self, var listener: TcpListener, address: String, port: Int):
        self.listener = listener^
        self.address = address.copy()
        self.port = port

    def into_listener(deinit self) -> TcpListener:
        """The listening socket, consuming the pair."""
        return self.listener^


def _slice(text: String, start: Int, end: Int) -> String:
    return String(unsafe_from_utf8=text.as_bytes()[start:end])


def _port_of(text: String, whole: String) raises -> UInt16:
    var bytes = text.as_bytes()
    if len(bytes) == 0 or len(bytes) > 5:
        raise Error(String("not a socket address: ", whole))
    var value = 0
    for i in range(len(bytes)):
        var c = Int(bytes[i])
        if c < 48 or c > 57:
            raise Error(String("not a socket address: ", whole))
        value = value * 10 + (c - 48)
    if value > 65535:
        raise Error(String("not a socket address: ", whole))
    return UInt16(value)


def bind(addr: String) raises -> Listening:
    """The listening socket of the socket address `addr` (`<ipv4>:<port>` or `[<ipv6>]:<port>`), non-blocking, with a backlog of `BACKLOG`; port 0 takes the
    port the kernel gives, and `address` names the one it got. Raises when `addr` is no socket address or cannot be bound."""
    var bytes = addr.as_bytes()
    var host = String()
    var port_text = String()
    if len(bytes) > 0 and bytes[0] == 91:
        var close = addr.find("]")
        if not close or close.value() + 1 >= len(bytes) or bytes[close.value() + 1] != 58:
            raise Error(String("not a socket address: ", addr))
        host = _slice(addr, 1, close.value())
        port_text = _slice(addr, close.value() + 2, len(bytes))
    else:
        var colon = addr.find(":")
        if not colon:
            raise Error(String("not a socket address: ", addr))
        host = _slice(addr, 0, colon.value())
        port_text = _slice(addr, colon.value() + 1, len(bytes))
    var port = _port_of(port_text, addr)
    var v4 = IpAddr.parse_v4(host)
    var bracketed = len(bytes) > 0 and bytes[0] == 91
    if v4 and not bracketed:
        var octets = v4.value().octets()
        var ip_be = (
            UInt32(octets[0]) | (UInt32(octets[1]) << 8) | (UInt32(octets[2]) << 16) | (UInt32(octets[3]) << 24)
        )
        var listener = TcpListener.bind(ip_be, port, Int32(BACKLOG))
        var got = Int(listener.local_port())
        return Listening(listener^, String(host, ":", got), got)
    var v6 = IpAddr.parse_v6(host)
    if not v6 or not bracketed:
        raise Error(String("not a socket address: ", addr))
    var octets = v6.value().octets()
    var packed = SIMD[DType.uint8, 16](0)
    for i in range(16):
        packed[i] = octets[i]
    var listener = TcpListener.bind_v6(packed, port, Int32(BACKLOG))
    var got = Int(listener.local_port())
    return Listening(listener^, String("[", String(v6.value()), "]:", got), got)


# ---- the TLS of every listener -------------------------------------------------------------------------------------------------


struct _Slot(Movable, Deinitable):
    var tls: ServerTls
    var config: ListenerConfig
    var source: Optional[TlsSource]

    def __init__(out self, var tls: ServerTls, var config: ListenerConfig, var source: Optional[TlsSource]):
        self.tls = tls^
        self.config = config^
        self.source = source^


struct Servers(Movable):
    """The `ServerTls` of every TLS listener, with its `ListenerConfig` and the `TlsSource` its renewed pairs come from, behind one lock: a `ServerTls` is not
    shared between threads, so the workers take a connection from it, and the swap of a renewed pair is made, under the lock. Share it as `ArcPointer[Servers]`."""

    var _lock: SpinMutex
    var _slots: Slab[_Slot]

    def __init__(out self):
        self._lock = SpinMutex()
        self._slots = Slab[_Slot]()

    def add(mut self, var tls: ServerTls, var config: ListenerConfig, var source: Optional[TlsSource]) -> Int:
        """Adds a listener (before any thread serves): the index the workers name it by."""
        self._slots.append(_Slot(tls^, config^, source^))
        return len(self._slots) - 1

    def count(self) -> Int:
        """How many listeners were added."""
        return len(self._slots)

    def _swap(mut self, which: Int):
        """Swaps the pair the source applied into the listener's `ServerTls`, for the connections made after (`Listener._swap_pending`)."""
        if not self._slots[which].source:
            return
        var pending = self._slots[which].source.value().take_pending()
        if not pending:
            return
        try:
            self._slots[which].tls.swap(pending.value().cert_pem, pending.value().key_pem)
        except e:
            warn["the renewed TLS files could not be served; the previous ones stay", _MODULE](Field("error", ArgStr(String(e))))

    def swap_pending(mut self, which: Int):
        """Swaps the pair the listener's source applied since the last swap into its `ServerTls`; a pair that makes no configuration keeps the old one."""
        self._lock.lock()
        if which >= 0 and which < len(self._slots):
            self._swap(which)
        self._lock.unlock()

    def connection(mut self, which: Int) raises -> TlsConnection:
        """A server-mode connection of listener `which` on its current pair (a renewed pair is swapped in first); the lock is held for this call only, and the
        handshake the caller drives runs outside it."""
        if which < 0 or which >= len(self._slots):
            raise Error(String("no listener ", which))
        self._lock.lock()
        self._swap(which)
        try:
            var conn = self._slots[which].tls.connection()
            self._lock.unlock()
            return conn^
        except e:
            self._lock.unlock()
            raise e^

    def config_of(mut self, which: Int) raises -> ListenerConfig:
        """A copy of the config of listener `which`."""
        if which < 0 or which >= len(self._slots):
            raise Error(String("no listener ", which))
        self._lock.lock()
        var config = self._slots[which].config.copy()
        self._lock.unlock()
        return config^


# ---- a broken listener ---------------------------------------------------------------------------------------------------------


struct _FailureCell(Movable):
    var lock: SpinMutex
    var why: Optional[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.why = Optional[String]()


struct ServeFailure(Copyable, Movable):
    """The first listener whose socket broke, for the program to read at its stop. A copy is another handle to the same."""

    var _cell: ArcPointer[_FailureCell]

    def __init__(out self):
        self._cell = ArcPointer[_FailureCell](_FailureCell())

    def record(self, why: String):
        """Notes `why`; the first one noted stays."""
        self._cell[].lock.lock()
        if not self._cell[].why:
            self._cell[].why = Optional[String](why.copy())
        self._cell[].lock.unlock()

    def failed(self) -> Optional[String]:
        """Why a listener broke, if one did."""
        self._cell[].lock.lock()
        var out = self._cell[].why.copy()
        self._cell[].lock.unlock()
        return out^


# ---- the plain connection of the health listener ------------------------------------------------------------------------------


struct FdStream(ByteStream, Movable):
    """The bytes of a raw socket for the HTTP reader: a read waits (on `poll`) at most `patience_ns` for a byte, a write gives up when the peer has taken none
    for `patience_ns`. The socket stays the caller's."""

    var _fd: Int32
    var _patience_ns: UInt64
    var _clock: MonotonicClock

    def __init__(out self, fd: Int32, patience_ns: UInt64):
        self._fd = fd
        self._patience_ns = patience_ns
        self._clock = MonotonicClock()

    def read_some(mut self, mut dst: List[UInt8]) raises StreamError -> Int:
        var started = self._clock.now_ns()
        while True:
            var chunk = List[UInt8](length=_CHUNK, fill=UInt8(0))
            var got = try_recv(self._fd, Span(chunk))
            if got > 0:
                for i in range(Int(got)):
                    dst.append(chunk[i])
                return Int(got)
            if got == 0:
                return 0
            if not errno_is_would_block(Int32(-got)):
                raise StreamError("the connection failed while it was read")
            if self._clock.now_ns() - started >= self._patience_ns:
                raise StreamError("the peer sent nothing in time")
            try:
                _ = wait_readable(self._fd, Int32(-1), READ_POLL_MS)
            except:
                sleep(WRITE_RETRY_SECS)

    def write_all(mut self, data: Span[UInt8, _]) raises StreamError:
        var started = self._clock.now_ns()
        var sent = 0
        while sent < len(data):
            var put = try_send(self._fd, data[sent:])
            if put > 0:
                sent += Int(put)
                started = self._clock.now_ns()
                continue
            if put == 0 or not errno_is_would_block(Int32(-put)):
                raise StreamError("the response could not be sent")
            if self._clock.now_ns() - started >= self._patience_ns:
                raise StreamError("the peer did not read its response in time")
            sleep(WRITE_RETRY_SECS)


struct HealthHandler[B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](Handler):
    """The handler of the health listener: the answer of `health_answer` to `GET` and `HEAD` of `/healthz` and `/readyz`, `404 not_found` for any other request, with
    `connection: close` (one request per connection). A `HEAD` is answered as a `GET` with its head alone."""

    var shared: SharedApi[Self.B, Self.E, Self.K, Self.S, Self.C]

    def __init__(out self, var shared: SharedApi[Self.B, Self.E, Self.K, Self.S, Self.C]):
        self.shared = shared^

    def handle(mut self, var request: ApiRequest) -> ApiResponse:
        var answered = self.shared.health(request.method, request.path)
        var response: ApiResponse
        if answered:
            response = answered.take()
        else:
            response = ApiResponse.of_text(404, "text/plain; charset=utf-8", "not_found")
            response.headers.append(Header("cache-control", "no-store"))
        if request.method == "HEAD":
            response.headers.append(Header("content-length", String(len(response.body))))
            response.body = List[UInt8]()
        response.headers.append(Header("connection", "close"))
        return response^

    def upgraded[
        P: PollStream & Deinitable
    ](mut self, var stream: P, upgrade: Upgrade, var ahead: List[UInt8], written: Bool):
        """Never reached: no probe carries an upgrade."""
        stream.close()


# ---- the connection lane -------------------------------------------------------------------------------------------------------


struct ConnContext[B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](Copyable, Movable):
    """What every connection of the lane shares: the TLS of the listeners, the `Api` behind its lock and the stream lane an upgraded connection goes to."""

    var servers: ArcPointer[Servers]
    var shared: SharedApi[Self.B, Self.E, Self.K, Self.S, Self.C]
    var streams: StreamLane[TlsStream, Self.B, Self.E, Self.K, Self.S, Self.C]

    def __init__(
        out self,
        servers: ArcPointer[Servers],
        var shared: SharedApi[Self.B, Self.E, Self.K, Self.S, Self.C],
        var streams: StreamLane[TlsStream, Self.B, Self.E, Self.K, Self.S, Self.C],
    ):
        self.servers = servers.copy()
        self.shared = shared^
        self.streams = streams^


struct ConnWork[B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](IoWork):
    """One accepted connection for a worker of the connection lane: its socket, the held_open that counts it open, the listener it came in on (its index in
    `Servers`, or the health listener, which is plain HTTP) and what the lane shares."""

    var accepted: Optional[Accepted]
    var held_open: Optional[Open]
    var which: Int
    var plain: Bool
    var context: ConnContext[Self.B, Self.E, Self.K, Self.S, Self.C]

    def __init__(
        out self,
        var accepted: Accepted,
        var held_open: Open,
        which: Int,
        plain: Bool,
        var context: ConnContext[Self.B, Self.E, Self.K, Self.S, Self.C],
    ):
        self.accepted = Optional[Accepted](accepted^)
        self.held_open = Optional[Open](held_open^)
        self.which = which
        self.plain = plain
        self.context = context^

    def run(mut self) raises:
        """Serves the connection to its end (or hands it to the stream lane) and lets go of it: the stream first, then the socket, then the count."""
        if self.plain:
            self._health()
        else:
            self._tls()

    def _health(mut self):
        var connection = self.accepted.take()
        var held_open = self.held_open.take()
        var stream = FdStream(connection.fd, CLIENT_PATIENCE)
        var handler = HealthHandler[Self.B, Self.E, Self.K, Self.S, Self.C](self.context.shared.copy())
        _ = serve_upgrading(handler, stream, Peer(), Surface(Surface.CONTROL))
        _ = stream^
        try:
            shutdown_socket_write(connection.fd)
        except:
            pass
        _ = connection^
        _ = held_open^

    def _tls(mut self):
        var connection = self.accepted.take()
        var held_open = self.held_open.take()
        var config = Optional[ListenerConfig]()
        var made = Optional[TlsConnection]()
        try:
            config = Optional[ListenerConfig](self.context.servers[].config_of(self.which))
            made = Optional[TlsConnection](self.context.servers[].connection(self.which))
        except e:
            warn["a TLS connection could not be made", _MODULE](Field("error", ArgStr(String(e))))
            _ = connection^
            _ = held_open^
            return
        var surface = config.value().surface
        var opened = open_made(made.take(), config.value(), connection)
        if not opened:
            _ = connection^
            _ = held_open^
            return
        var ready = opened.take()
        var handler = LockedHandler[Self.B, Self.E, Self.K, Self.S, Self.C](self.context.shared.copy())
        var served = serve_upgrading(handler, ready.stream, ready.peer, surface)
        if served.upgrade:
            var upgrade = served.upgrade.value().copy()
            var fd = connection.fd
            var ahead = served.ahead.copy()
            var work = StreamWork[TlsStream, Self.B, Self.E, Self.K, Self.S, Self.C](
                ready^.into_stream(),
                upgrade,
                ahead^,
                served.written,
                held_open^,
                Optional[Accepted](connection^),
                fd,
                self.context.shared.copy(),
            )
            var refused = self.context.streams.submit(work^)
            if refused:
                var back = refused.take()
                back.refuse()
            return
        ready.stream.shutdown()
        _ = ready^
        _ = connection^
        _ = held_open^


struct _ConnCell[B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](Movable):
    var lock: SpinMutex
    var lane: FixedLane[ConnWork[Self.B, Self.E, Self.K, Self.S, Self.C]]

    def __init__(out self, var lane: FixedLane[ConnWork[Self.B, Self.E, Self.K, Self.S, Self.C]]):
        self.lock = SpinMutex()
        self.lane = lane^


struct ConnLane[B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](Copyable, Movable):
    """The connection lane: a handle (its copies are the one lane) over `FixedLane` of `workers` threads named `hk-conn`. The accept threads all submit, so the
    lane is behind a lock."""

    var _cell: ArcPointer[_ConnCell[Self.B, Self.E, Self.K, Self.S, Self.C]]

    def __init__(out self, workers: Int) raises:
        """Starts the lane's `workers` threads and returns once they run; the queue holds `queue_capacity(MAX_CONNECTIONS)` (1024) connections. Raises
        (naming the lane) for fewer than one worker."""
        var lane = FixedLane[ConnWork[Self.B, Self.E, Self.K, Self.S, Self.C]](
            String(CONN_LANE_NAME), workers, queue_capacity(MAX_CONNECTIONS)
        )
        self._cell = ArcPointer[_ConnCell[Self.B, Self.E, Self.K, Self.S, Self.C]](
            _ConnCell[Self.B, Self.E, Self.K, Self.S, Self.C](lane^)
        )

    def thread_count(self) -> Int:
        """The workers the lane runs: the number it was made with, for as long as it lives."""
        return self._cell[].lane.thread_count()

    def submit(
        self, var work: ConnWork[Self.B, Self.E, Self.K, Self.S, Self.C]
    ) -> Optional[ConnWork[Self.B, Self.E, Self.K, Self.S, Self.C]]:
        """Queues `work` for the next free worker: none when the lane took it, the work itself when the queue is full."""
        self._cell[].lock.lock()
        var submitted = self._cell[].lane.submit(work^, UInt64(0))
        self._cell[].lock.unlock()
        if submitted.accepted():
            return Optional[ConnWork[Self.B, Self.E, Self.K, Self.S, Self.C]]()
        try:
            return Optional[ConnWork[Self.B, Self.E, Self.K, Self.S, Self.C]](submitted.take_work())
        except:
            # Unreachable: a refused submission always holds its work.
            return Optional[ConnWork[Self.B, Self.E, Self.K, Self.S, Self.C]]()


# ---- the accept thread ---------------------------------------------------------------------------------------------------------


struct AcceptThread[B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](ThreadBody):
    """The thread of one listener: waits on its socket, accepts, counts the connection open on `graceful` and submits it to the lane. It ends when `graceful`
    is stopped (the health listener's is never stopped: it answers until the process ends) or when its socket breaks, and closes the socket as it ends."""

    var listener: Optional[TcpListener]
    var graceful: Graceful
    var lane: ConnLane[Self.B, Self.E, Self.K, Self.S, Self.C]
    var context: ConnContext[Self.B, Self.E, Self.K, Self.S, Self.C]
    var which: Int
    var plain: Bool
    var failure: ServeFailure

    def __init__(
        out self,
        var listener: TcpListener,
        graceful: Graceful,
        lane: ConnLane[Self.B, Self.E, Self.K, Self.S, Self.C],
        context: ConnContext[Self.B, Self.E, Self.K, Self.S, Self.C],
        which: Int,
        plain: Bool,
        failure: ServeFailure,
    ):
        self.listener = Optional[TcpListener](listener^)
        self.graceful = graceful.copy()
        self.lane = lane.copy()
        self.context = context.copy()
        self.which = which
        self.plain = plain
        self.failure = failure.copy()

    def run(mut self) raises:
        while not self.graceful.is_stopped():
            var fd = self.listener.value().fd()
            try:
                _ = wait_readable(fd, Int32(-1), ACCEPT_POLL_MS)
            except:
                sleep(SUBMIT_RETRY_SECS)
            if self.graceful.is_stopped():
                break
            if not self._take():
                break
        self.listener = Optional[TcpListener]()

    def _take(mut self) -> Bool:
        """Accepts every connection that waits and hands each to the lane; false when the listening socket is broken."""
        while not self.graceful.is_stopped():
            var accepted = Optional[Accepted]()
            try:
                accepted = accept_tcp(self.listener.value())
            except e:
                self.failure.record(String(e))
                return False
            if not accepted:
                return True
            self._hand_over(accepted.take())
        return True

    def _hand_over(mut self, var accepted: Accepted):
        """Counts `accepted` open and submits it; a full lane keeps it here, offered again until the lane takes it or the stop closes it."""
        var held_open = self.graceful.open()
        var work = ConnWork[Self.B, Self.E, Self.K, Self.S, Self.C](
            accepted^, held_open^, self.which, self.plain, self.context.copy()
        )
        while True:
            var back = self.lane.submit(work^)
            if not back:
                return
            work = back.take()
            if self.graceful.is_stopped():
                return
            sleep(SUBMIT_RETRY_SECS)
