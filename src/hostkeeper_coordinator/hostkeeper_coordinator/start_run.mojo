# =============================================================================
# start_run.mojo -- serving: the listeners bound, the start line, the lanes, the periodic threads, and the stop.
# =============================================================================
#
# The port of `run_as`, `run_listeners` and `start_on` of crates/hostkeeper-coordinator/src/config.rs, config_bound.rs and config_clocked.rs. `run(parts, io)`:
#
#   1. binds the health listener first (`--health-listen`), then the heartbeat, the private and the LAN listeners (`--lan-listen`), each on the address it got (port 0
#      resolved); a socket that cannot be bound is an io `StartError`;
#   2. makes the lanes: the stream lane (`hk-stream`), the connection lane (`hk-conn`) of `service_worker_count()` workers, and one accept thread per listener
#      (`hk-accept-hb`, `hk-accept-ctl`, `hk-accept-lan`, `hk-health`);
#   3. prints the start line once every listener is bound, with the lane sizes (`start_line`), sets `serving` (`/readyz` answers 200) and starts the periodic threads
#      (`hk-instance`, `hk-reload`, `hk-jobs`);
#   4. waits for the stop (`io.stop`, and the SIGTERM and SIGINT flag in the program, looked at every 100 ms), then runs the `Drain` on the coordinator's clock
#      (`io.time`): `/readyz` answers `503 draining` at once, the listeners serve on for `--drain-delay-secs`, then accept no more, the waits are answered, the console and
#      the tunnels end, and the stop is over when no connection is open; the periodic threads end last;
#   5. returns 0. A listener whose socket broke ends the stop at once with an io `StartError`. Every way out, a refusal's too, stops every listener (the health
#      listener's included) and joins the accept threads (`_wind_down`).
#
# Differences from the Rust, stated:
#   * The listeners are threads of lanes (conn_lane.mojo), not tasks of a runtime, and the stop is polled: a `Stop` (a test's, ticks.mojo) or `shutdown_requested()`.
#   * The TLS listeners offer `http/1.1` only (the h2 of the Rust is not served by this build: listen.mojo closes a connection that negotiates it), so a client that offers
#     `h2` and `http/1.1` is served HTTP/1.1.
#   * The LAN listener has a `ServerTls` and a `TlsSource` of its own over the heartbeat listener's files (it serves the heartbeat listener's surface and TLS), since a
#     `TlsSource` hands a renewed pair to one listener only; no PROXY header is read on it.
#   * The heartbeat listener asks for a client certificate and accepts none when there is enrollment (an unenrolled updater is answered by `Enroll`); without enrollment it
#     requires one. The private listener asks for none.
#   * The periodic threads run on komira's monotonic clock; the drain's delay is counted on `io.time`, which a test advances.
# =============================================================================

from std.memory import ArcPointer
from std.time import sleep

from async_rt.reactor.graceful_shutdown import install_sigterm_handler, shutdown_requested
from async_rt.runtime.named_thread import NamedThread
from async_rt.runtime.tcp_stream import TcpListener
from clock import MonotonicClock
from host_probe.service_workers import service_worker_count
from http_core.tls import ServerTls

from hostkeeper_coordinator_api.accept import TlsStream
from hostkeeper_coordinator_api.graceful import Graceful
from hostkeeper_coordinator_api.health import Serving
from hostkeeper_coordinator_api.listen import ListenerConfig, MAX_CONNECTIONS
from hostkeeper_coordinator_api.proxy_protocol import Proxies
from hostkeeper_coordinator_api.reload import ReloadReport
from hostkeeper_coordinator_api.tls_source import TlsSource, chain_pem_of, key_pem_of
from hostkeeper_coordinator_api.types import Surface
from hostkeeper_steps._sys import read_text

from hostkeeper_coordinator.conn_lane import (
    AcceptThread,
    ACCEPT_CONTROL_NAME,
    ACCEPT_HEARTBEAT_NAME,
    ACCEPT_LAN_NAME,
    ConnContext,
    ConnLane,
    HEALTH_NAME,
    ServeFailure,
    Servers,
    bind,
)
from hostkeeper_coordinator.drain import Drain, Stopping
from hostkeeper_coordinator.enrollment_ops import core_ops
from hostkeeper_coordinator.lanes import Bound, Lanes, start_line
from hostkeeper_coordinator.start_build import (
    Parts,
    ProdEnrolled,
    ProdKeys,
    ProdShared,
    ProdSpent,
    StartIo,
    TlsFiles,
)
from hostkeeper_coordinator.start_enroll import ExpirySweep, MaybeRenewal, ServerCertRenewal, Store
from hostkeeper_coordinator.start_error import StartError
from hostkeeper_coordinator.store_open import WallClock
from hostkeeper_coordinator.stream_lane import StreamLane
from hostkeeper_coordinator.ticks import InstanceBeat, Jobs, Reload, ReloadTarget, Stop, TickThreads, secs_ns, start_ticks
from hostkeeper_coordinator.version import VERSION

comptime _POLL_SECS = 0.02
"""How long the stop's loop sleeps between two looks at the drain (a poll of a state that moves by the clock a test advances, not a wait on time)."""
comptime _STOP_LOOK_NS: UInt64 = 100_000_000
"""How long the wait for the stop goes without looking at the SIGTERM flag: 100 ms."""

comptime Accept = AcceptThread[Store, ProdEnrolled, ProdKeys, ProdSpent, WallClock]
comptime Lane = ConnLane[Store, ProdEnrolled, ProdKeys, ProdSpent, WallClock]
comptime Context = ConnContext[Store, ProdEnrolled, ProdKeys, ProdSpent, WallClock]
comptime Streams = StreamLane[TlsStream, Store, ProdEnrolled, ProdKeys, ProdSpent, WallClock]
comptime ALPN_HTTP1: StaticString = "http/1.1"


struct ProgramStop(Stopping):
    """What the stop drives in the program: the health handle, the listeners' `Graceful`, the waits, the console and the tunnels of the shared Api."""

    var serving: Serving
    var graceful: Graceful
    var shared: ProdShared
    var failure: ServeFailure
    var _ssh_begun: Bool

    def __init__(out self, serving: Serving, graceful: Graceful, shared: ProdShared, failure: ServeFailure):
        self.serving = serving.copy()
        self.graceful = graceful.copy()
        self.shared = shared.copy()
        self.failure = failure.copy()
        self._ssh_begun = False

    def drain(mut self):
        self.serving.drain()

    def stop_accepting(mut self):
        self.graceful.stop()

    def stop_waits(mut self):
        self.shared.stop_waits()

    def console_drained(mut self) -> Bool:
        return self.shared.console_drain()

    def ssh_drained(mut self) -> Bool:
        if not self._ssh_begun:
            self.shared.ssh_drain()
            self._ssh_begun = True
        return self.shared.ssh_drain_step()

    def open_connections(self) -> Int:
        return self.graceful.count()

    def serving_failed(self) -> Optional[String]:
        return self.failure.failed()


struct ProgramReload(ReloadTarget):
    """What the reload tick looks at: the shared Api's TLS sources, tokens, operator keys, console files, host prerequisites and initial-admin file."""

    var shared: ProdShared

    def __init__(out self, shared: ProdShared):
        self.shared = shared.copy()

    def reload(self, mut sources: List[TlsSource]) -> ReloadReport:
        return self.shared.reload(sources)

    def reload_prerequisites(self):
        self.shared.reload_prerequisites()

    def look_at_initial_admin(self):
        self.shared.look_at_initial_admin()


def _stop_requested(io: StartIo) -> Bool:
    """Whether the stop was requested: by the test's `Stop`, or (the program) by SIGTERM or SIGINT."""
    if io.stop.requested():
        return True
    return io.signals and shutdown_requested()


def _server_tls(files: TlsFiles) raises StartError -> ServerTls:
    """The TLS of a listener, made from its files (read now; a renewed pair reaches it through its `TlsSource`)."""
    var cert: String
    var key: String
    try:
        cert = chain_pem_of(read_text(files.cert))
        key = key_pem_of(read_text(files.key))
    except e:
        raise StartError.tls(String(e))
    var alpn = List[String]()
    alpn.append(String(ALPN_HTTP1))
    try:
        return ServerTls(cert, key, alpn, files.client_ca.copy())
    except e:
        raise StartError.tls(String(e))


def _io_error(why: Error) -> StartError:
    return StartError.io(String(why))


def _spawn(name: StaticString, var body: Accept) raises StartError -> NamedThread[Accept]:
    try:
        return NamedThread[Accept](String(name), body^)
    except e:
        raise _io_error(e)


def run(var parts: Parts, io: StartIo) raises StartError -> Int:
    """Serves until the stop, drains, and returns 0 (the exit status of a coordinator that stopped).

    Raises an io `StartError` for a socket that cannot be bound or a lane that cannot be made, and with the reason of a listener whose socket broke."""
    if io.signals:
        _ = install_sigterm_handler()
    var flags = parts.flags.copy()
    var has_enrollment = Bool(parts.server_cert)

    # The listeners, in the order of the Rust: the health listener first, which answers `starting` until the rest are bound.
    var health_socket = Optional[TcpListener]()
    var health_address = Optional[String]()
    if flags.health_listen:
        try:
            var listening = bind(flags.health_listen.value())
            health_address = Optional[String](listening.address.copy())
            health_socket = Optional[TcpListener](listening^.into_listener())
        except e:
            raise _io_error(e)
    var heartbeat_address: String
    var heartbeat_socket: TcpListener
    try:
        var listening = bind(flags.heartbeat_listen)
        heartbeat_address = listening.address.copy()
        heartbeat_socket = listening^.into_listener()
    except e:
        raise _io_error(e)
    var control_address: String
    var control_socket: TcpListener
    try:
        var listening = bind(flags.private_listen)
        control_address = listening.address.copy()
        control_socket = listening^.into_listener()
    except e:
        raise _io_error(e)
    var lan_address = Optional[String]()
    var lan_socket = Optional[TcpListener]()
    if flags.lan_listen:
        try:
            var listening = bind(flags.lan_listen.value())
            lan_address = Optional[String](listening.address.copy())
            lan_socket = Optional[TcpListener](listening^.into_listener())
        except e:
            raise _io_error(e)

    # The lanes.
    var workers: Int
    try:
        workers = service_worker_count()
    except e:
        raise _io_error(e)
    var lanes = Lanes.of(flags, workers)
    var streams: Streams
    var lane: Lane
    try:
        streams = Streams(max(lanes.streams, 1))
        lane = Lane(lanes.workers)
    except e:
        raise _io_error(e)

    # The TLS of the listeners: the heartbeat's, the private one's and the LAN's (the heartbeat's files again).
    var servers = Servers()
    var heartbeat_tls = parts.heartbeat_tls.copy()
    var control_tls = parts.control_tls.copy()
    var lan_tls = Optional[TlsSource]()
    var heartbeat_config = ListenerConfig(Surface(Surface.HEARTBEAT), not has_enrollment, parts.proxies.copy(), MAX_CONNECTIONS)
    var control_config = ListenerConfig(Surface(Surface.CONTROL), False, Proxies(), MAX_CONNECTIONS)
    var heartbeat_index = servers.add(_server_tls(parts.heartbeat_files), heartbeat_config^, Optional[TlsSource](heartbeat_tls.copy()))
    var control_index = servers.add(_server_tls(parts.control_files), control_config^, Optional[TlsSource](control_tls.copy()))
    var lan_index = -1
    if lan_socket:
        try:
            lan_tls = Optional[TlsSource](
                TlsSource.files(
                    "lan", parts.heartbeat_files.cert, parts.heartbeat_files.key, parts.heartbeat_files.client_ca.copy(), True
                )
            )
        except e:
            raise StartError.tls(String(e))
        lan_index = servers.add(
            _server_tls(parts.heartbeat_files),
            ListenerConfig(Surface(Surface.HEARTBEAT), False, Proxies(), MAX_CONNECTIONS),
            lan_tls.copy(),
        )

    # The accept threads. The listeners the stop ends share `graceful`; the health listener's is nobody's to stop until the run is over.
    var graceful = Graceful()
    var health_graceful = Graceful()
    var failure = ServeFailure()
    var context = Context(ArcPointer[Servers](servers^), parts.api.copy(), streams^)
    var threads = List[NamedThread[Accept]]()
    var health_threads = List[NamedThread[Accept]]()
    try:
        if health_socket:
            health_threads.append(
                _spawn(HEALTH_NAME, Accept(health_socket.take(), health_graceful, lane, context, -1, True, failure))
            )
        threads.append(_spawn(ACCEPT_HEARTBEAT_NAME, Accept(heartbeat_socket^, graceful, lane, context, heartbeat_index, False, failure)))
        threads.append(_spawn(ACCEPT_CONTROL_NAME, Accept(control_socket^, graceful, lane, context, control_index, False, failure)))
        if lan_socket:
            threads.append(_spawn(ACCEPT_LAN_NAME, Accept(lan_socket.take(), graceful, lane, context, lan_index, False, failure)))
    except e:
        _wind_down(graceful, health_graceful, threads, health_threads)
        raise e^

    # Every listener is bound and accepting: the line, then serving.
    io.line(start_line(String(VERSION), Bound(heartbeat_address, control_address, lan_address.copy(), health_address.copy()), lanes))
    parts.serving.set()

    # The periodic threads: the instance beat, the reload (the server certificate first, then every TLS source, the tokens, the keys, the files) and the jobs.
    var sources = List[TlsSource]()
    sources.append(heartbeat_tls.copy())
    sources.append(control_tls.copy())
    if lan_tls:
        sources.append(lan_tls.value().copy())
    var renewal = MaybeRenewal()
    var expiry = ExpirySweep()
    if parts.server_cert:
        var cert = parts.server_cert.value().copy()
        renewal = MaybeRenewal(ServerCertRenewal(parts.store, cert.ca_key.copy(), cert.path.copy(), cert.names.copy(), cert.ips.copy()))
        try:
            expiry = ExpirySweep(parts.store, core_ops(parts.store), flags.enrollment_request_ttl)
        except e:
            _wind_down(graceful, health_graceful, threads, health_threads)
            raise StartError.enrollment(String(e))
    var ticks_stop = Stop()
    var ticks: TickThreads[
        InstanceBeat[WallClock], Reload[ProgramReload, MaybeRenewal], Jobs[WallClock, ExpirySweep], MonotonicClock
    ]
    try:
        ticks = start_ticks(
            ticks_stop,
            InstanceBeat[WallClock](parts.store),
            secs_ns(UInt64(flags.instance_beat_secs)),
            Reload[ProgramReload, MaybeRenewal](ProgramReload(parts.api), sources^, renewal^),
            secs_ns(flags.tls_reload_secs),
            Jobs[WallClock, ExpirySweep](parts.jobs.copy(), expiry^, has_enrollment),
            secs_ns(flags.job_tick_secs),
            MonotonicClock(),
        )
    except e:
        _wind_down(graceful, health_graceful, threads, health_threads)
        raise StartError.io(String(e))

    # Serve until the stop; the wait looks at the flag every 100 ms.
    var clock = MonotonicClock()
    while not _stop_requested(io):
        var broke = failure.failed()
        if broke:
            ticks.finish()
            _wind_down(graceful, health_graceful, threads, health_threads)
            raise StartError.io(broke.value())
        _ = io.stop.wait_until(clock, clock.now_ns() + _STOP_LOOK_NS)

    # The stop: the drain, stepped on the coordinator's clock until it is over.
    var drain = Drain[ProgramStop](
        ProgramStop(parts.serving, graceful, parts.api.copy(), failure), flags.drain_delay_secs
    )
    drain.signalled(_seconds(io))
    var over = False
    var failed = Optional[StartError]()
    while not over:
        try:
            over = drain.step(_seconds(io))
        except e:
            failed = Optional[StartError](e^)
            break
        if not over:
            sleep(_POLL_SECS)
    ticks.finish()
    _wind_down(graceful, health_graceful, threads, health_threads)
    if failed:
        raise failed.take()
    return 0


def _wind_down(
    graceful: Graceful, health_graceful: Graceful, mut threads: List[NamedThread[Accept]], mut health_threads: List[NamedThread[Accept]]
):
    """Stops every listener, the health listener too, and joins their accept threads: the end of every way out of `run`, a refusal's
    included, so no accept thread outlives it."""
    graceful.stop()
    health_graceful.stop()
    for i in range(len(threads)):
        try:
            _ = threads[i].join()
        except:
            pass
    for i in range(len(health_threads)):
        try:
            _ = health_threads[i].join()
        except:
            pass


def _seconds(io: StartIo) -> UInt64:
    """The coordinator's seconds on `io`'s clock."""
    var secs = io.time.elapsed_secs()
    if secs < 0:
        return 0
    return UInt64(secs)
