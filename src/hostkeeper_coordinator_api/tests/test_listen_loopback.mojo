# =============================================================================
# test_listen_loopback.mojo -- the listener on a loopback socket: a TLS connection with and without a client certificate, a request fed to a handler and its
# answer, the PROXY header before the handshake, the renewed certificate, and the count of open connections.
# =============================================================================
#
# The port of what crates/hostkeeper-coordinator/src/{listen_stop_tests,listen_tests,proxy_protocol_listen_tests}.rs and crates/hostkeeper-coordinator/tests/
# {lan_listen,health_listen,heartbeat_proxy_protocol}.rs pin that this package owns, on a real socket. The listener runs on the I/O lane (`serve_one` is called
# in a loop by a job there, so the test thread is the client); the client is komira's HTTP client over its TLS connector, and every wait is a count of tries:
# there is no clock and no sleep here.
#
#   listen_stop_tests.rs  serve_answers_a_connection_its_accept_yields                           -> same name
#   listen_tests.rs       a_request_carries_the_address_of_its_connection_when_it_has_one       -> same name (a TCP connection; the none case is in test_serve_http)
#                         a_tcp_stream_names_its_peer_and_a_pipe_names_none                      -> the TCP half is the address assertion of the test above; the pipe half is in test_serve_http
#   proxy_protocol_listen_tests.rs
#                         a_heartbeat_through_a_trusted_proxy_records_the_hosts_address_and_a_tunnel_dials_it
#                                                                                                -> a_request_through_a_trusted_proxy_carries_the_addresss_of_the_header
#                         a_header_from_a_source_the_flag_does_not_name_is_refused               -> same name
#                         a_connection_from_the_proxy_needs_a_header_and_one_naming_no_address_records_none -> same name
#                         without_the_flag_no_header_is_read_and_the_peer_is_recorded            -> same name
#   hostkeeper-tls client_auth.rs a_client_without_a_certificate_is_let_in_only_when_it_is_optional -> a_client_without_a_certificate_is_refused_only_when_the_listener_requires_one
#   hostkeeper-tls reload.rs  a_renewed_certificate_serves_new_handshakes (through the listener)  -> a_renewed_certificate_is_served_to_the_next_connection
#                         a_half_written_pair_keeps_the_old_one_until_it_is_whole (likewise)     -> a_pair_that_does_not_make_a_configuration_keeps_serving_the_old_one
#
# and tests of its own: the constants, that a connection is counted open while it is served and not after, that a listener with nobody waiting answers false, and
# that the body of a POST reaches the handler through the TLS.
#
# Not ported, and why (each is a difference stated in the design page, "What step H11 settled"):
#
# - The h2 and gRPC tests (`a_client_that_offers_h2_is_served_http2_for_json_routes_and_grpc_calls`, the idle and held HTTP/2 connections, `a_grpc_heartbeat_without_a_
#   certificate_is_refused_on_the_heartbeat_listener`, the held `WaitConverged` of the stop): komira's `HttpServer` serves no HTTP request over TLS and hands a gRPC method no
#   peer (gaps G1 to G3 and G7), so this package's listener speaks HTTP/1.1 and the gRPC dispatch is tested by calling it (test_grpc_route).
# - `a_proxy_that_sends_no_header_is_closed_after_the_patience` and the two handshake-patience log tests: the listener takes no clock, so there is no patience to pass; a header
#   that never arrives is the spin cap of the accept, and what a client that sends nothing is given is the closed connection of the second test below. The patience rule itself is
#   `Deadline` (test_deadline).
# - `an_open_connection_survives_a_reload`: komira's `ServerTls.swap` contract (see test_tls_source).
# - `a_listener_serves_no_more_connections_than_its_cap` (tests/patience.rs): a listener whose `serve_one` serves its connection to its end holds one connection at a time, so
#   the cap `ListenerConfig.max_connections` is H14's, with the lanes.
# - The log lines (`a connection from a trusted proxy was refused`, `a TLS handshake failed`) are not read: the logger has no capture here.
# - The Rust gRPC identity of the heartbeat (a client certificate of the farm CA) is not built here: the handler of these tests is a recorder that notes the leaf of the
#   certificate the connection presented; the identity is test_heartbeat_route's.
# =============================================================================

from std.memory import ArcPointer
from std.os import makedirs
from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.reactor import Reactor
from async_rt.runtime.io_lane import IoTicket, IoWork, submit_blocking
from async_rt.runtime.runtime import PerCoreAsyncRuntime
from async_rt.runtime.runtime_trait import Runtime
from async_rt.runtime.tcp_stream import TcpListener
from http_client.client import HttpClient, build_get_request
from http_client.client_tls import ClientIdentity, ClientTlsConnector, TlsTrust
from http_client.header_map import HeaderMap
from http_client.url import Url
from http_core.tls import ServerTls, tls_init
from http_core.transport.io_stream import Connector, TRANSPORT_KIND_KERNEL_TCP
from http_core.transport.kernel_tcp import KernelTcpConnector, TcpIoStream
from runtime_paths import test_tmpdir
from sync import SpinMutex

from hostkeeper_testkit.loopback import SPIN_CAP, Stop, bind_loopback, lane
from hostkeeper_testkit.tls_client import TlsClient, _reactor, _text as _body_text
from hostkeeper_testkit.tls_pki import ServerIdentity, TestPki

from hostkeeper_coordinator_fleet.stream_port import PollStream

from hostkeeper_coordinator_api.graceful import Graceful
from hostkeeper_coordinator_api.listen import (
    CLIENT_PATIENCE,
    Listener,
    ListenerConfig,
    MAX_CONNECTIONS,
    MAX_STREAMS,
)
from hostkeeper_coordinator_api.proxy_protocol import Proxies, ProxySource
from hostkeeper_coordinator_api.tls_source import Outcome, TlsSource
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Handler, Header, Surface, Upgrade

comptime _RT = PerCoreAsyncRuntime[NoopSink]


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var src = text.as_bytes()
    for i in range(len(src)):
        out.append(src[i])
    return out^


def _localhost() -> List[String]:
    var out = List[String]()
    out.append("localhost")
    return out^


def _scratch(name: String) raises -> String:
    var dir = test_tmpdir() + "/listen_" + name
    makedirs(dir, exist_ok=True)
    return dir^


def _ip_of(address: String) -> String:
    """The address of an `ip` or `ip:port` text: what stands before the one colon of an IPv4 address with a port, else the whole text."""
    var parts = address.split(":")
    if len(parts) == 2:
        return String(parts[0])
    return address.copy()


# ---- the handler and the job ------------------------------------------------------------------------------------------


struct Seen(Copyable, Movable):
    """One request the listener handed the handler."""

    var method: String
    var path: String
    var body: String
    var address: Optional[String]
    var der: Optional[List[UInt8]]
    var open_connections: Int

    def __init__(out self, request: ApiRequest, open_connections: Int):
        self.method = request.method.copy()
        self.path = request.path.copy()
        self.body = _body_text(request.body)
        self.address = request.peer.address.copy()
        self.der = request.peer.der.copy()
        self.open_connections = open_connections


struct _Cell(Movable):
    var lock: SpinMutex
    var seen: List[Seen]
    var upgrades: List[UInt64]
    var written: List[Bool]

    def __init__(out self):
        self.lock = SpinMutex()
        self.seen = List[Seen]()
        self.upgrades = List[UInt64]()
        self.written = List[Bool]()


struct Recorder(Handler, Copyable, Movable):
    """A handler that notes each request, with how many connections the listener counted open while it was served, and answers `200 {"ok":true}`."""

    var _cell: ArcPointer[_Cell]
    var _graceful: Graceful

    def __init__(out self, graceful: Graceful):
        self._cell = ArcPointer[_Cell](_Cell())
        self._graceful = graceful.copy()

    def handle(mut self, var request: ApiRequest) -> ApiResponse:
        self._cell[].lock.lock()
        self._cell[].seen.append(Seen(request, self._graceful.count()))
        self._cell[].lock.unlock()
        if request.path == "/upgrade":
            var switching = ApiResponse(101, List[Header](), List[UInt8](), Optional[Upgrade](Upgrade(Upgrade.CONSOLE, 7)))
            switching.headers.append(Header("upgrade", "websocket"))
            switching.headers.append(Header("connection", "Upgrade"))
            return switching^
        var answer = ApiResponse.json(200, '{"ok":true}')
        answer.headers.append(Header("connection", "close"))
        return answer^

    def upgraded[
        P: PollStream & Deinitable
    ](mut self, var stream: P, upgrade: Upgrade, var ahead: List[UInt8], written: Bool):
        self._cell[].lock.lock()
        self._cell[].upgrades.append(upgrade.ticket)
        self._cell[].written.append(written)
        self._cell[].lock.unlock()

    def upgrades(self) -> List[UInt64]:
        self._cell[].lock.lock()
        var out = self._cell[].upgrades.copy()
        self._cell[].lock.unlock()
        return out^

    def writes(self) -> List[Bool]:
        self._cell[].lock.lock()
        var out = self._cell[].written.copy()
        self._cell[].lock.unlock()
        return out^

    def seen(self) -> List[Seen]:
        self._cell[].lock.lock()
        var out = self._cell[].seen.copy()
        self._cell[].lock.unlock()
        return out^


struct _Job(IoWork):
    """Serves connections: calls `serve_one` until the stop flag is raised or the tries are spent (a count, never a clock)."""

    var listener: Listener[Recorder]
    var stop: Stop

    def __init__(out self, var listener: Listener[Recorder], stop: Stop):
        self.listener = listener^
        self.stop = stop.copy()

    def run(mut self) raises:
        var tries = 0
        while not self.stop.is_set() and tries < SPIN_CAP:
            tries += 1
            _ = self.listener.serve_one()

    def into_listener(deinit self) -> Listener[Recorder]:
        return self.listener^


struct Running(Movable):
    """A listener on the lane: its port, what it records, and the ticket of the job that serves it."""

    var rt: _RT
    var port: Int
    var recorder: Recorder
    var graceful: Graceful
    var ticket: Optional[IoTicket[_Job]]
    var listener: Optional[Listener[Recorder]]
    var stop: Stop

    def __init__(
        out self,
        identity: ServerIdentity,
        client_ca_file: Optional[String],
        var config: ListenerConfig,
        var source: Optional[TlsSource] = Optional[TlsSource](),
    ) raises:
        tls_init()
        self.rt = lane()
        var bound = bind_loopback()
        self.port = bound.port
        self.graceful = Graceful()
        self.recorder = Recorder(self.graceful)
        var alpn: List[String] = ["h2", "http/1.1"]
        var tls = ServerTls(identity.cert_pem, identity.key_pem, alpn, client_ca_file)
        self.ticket = Optional[IoTicket[_Job]]()
        self.stop = Stop()
        self.listener = Optional[Listener[Recorder]](
            Listener[Recorder](tls^, bound^.into_listener(), config^, self.recorder.copy(), self.graceful.copy(), source^)
        )

    def begin(mut self) raises:
        """Starts serving: the job takes every connection that comes until `end`."""
        var listener = self.listener.take()
        self.stop = Stop()
        var sub = submit_blocking(self.rt.dispatcher(), _Job(listener^, self.stop))
        self.ticket = Optional[IoTicket[_Job]](sub.take_ticket())

    def end(mut self) raises:
        """Stops the phase after the connection it is on, and waits for it."""
        self.stop.set()
        var ticket = self.ticket.take()
        var job = ticket^.wait()
        self.listener = Optional[Listener[Recorder]](job^.into_listener())

    def url(self, path: String = "/v1/status") -> String:
        return "https://localhost:" + String(self.port) + path

    def finish(mut self) raises:
        self.rt.shutdown()


def _config(require_client_cert: Bool, var proxies: Proxies = Proxies()) -> ListenerConfig:
    return ListenerConfig(Surface(Surface.CONTROL), require_client_cert, proxies^, 8)


def _status(trust_pem: String, url: String, identity: Optional[ClientIdentity] = None) -> Int:
    """The status a GET of `url` gets from a client that trusts `trust_pem` (and presents `identity`); 0 when the exchange fails."""
    try:
        var client = TlsClient(trust_pem, identity.copy())
        return client.get(url).status
    except:
        return 0


def _identity(files_cert: String, files_key: String) -> Optional[ClientIdentity]:
    return Optional[ClientIdentity](ClientIdentity(files_cert.copy(), files_key.copy()))


# ---- a client that sends bytes before its handshake -------------------------------------------------------------------


struct PrefixConnector(Connector, Movable):
    """Dials through the kernel's TCP and writes `prefix` before anything else: a proxy that sends its header first."""

    comptime Stream = TcpIoStream

    var _inner: KernelTcpConnector
    var _prefix: List[UInt8]

    def __init__(out self, var prefix: List[UInt8]):
        self._inner = KernelTcpConnector.new()
        self._prefix = prefix^

    def connect[RT: Runtime](mut self, mut reactor: Reactor[RT.Sink], ip_be: UInt32, port: UInt16) raises -> TcpIoStream:
        var stream = self._inner.connect[RT](reactor, ip_be, port)
        if len(self._prefix) > 0:
            _ = stream.try_write[RT](reactor, Span(self._prefix))
        return stream^

    def transport_kind(self) -> UInt8:
        return TRANSPORT_KIND_KERNEL_TCP

    def is_tls(self) -> Bool:
        return False

    def set_dial_host(mut self, var host: String):
        self._inner.set_dial_host(host^)


def _status_after(prefix: List[UInt8], trust_pem: String, url: String) -> Int:
    """The status of a GET of `url` by a client that sends `prefix` on its connection before it starts its handshake; 0 when the exchange fails."""
    try:
        tls_init()
        var connector = ClientTlsConnector[PrefixConnector](PrefixConnector(prefix.copy()), TlsTrust(pem=trust_pem.copy()))
        var client = HttpClient[ClientTlsConnector[PrefixConnector]].with_defaults(connector^)
        var reactor = _reactor()
        var request = build_get_request(Url.parse(url), HeaderMap())
        var response = client.send_buffered[_RT](request^, reactor)
        return Int(response.status)
    except:
        return 0


def _v2(version_command: UInt8, family: UInt8, addresses: List[UInt8]) -> List[UInt8]:
    var out: List[UInt8] = [0x0D, 0x0A, 0x0D, 0x0A, 0x00, 0x0D, 0x0A, 0x51, 0x55, 0x49, 0x54, 0x0A]
    out.append(version_command)
    out.append(family)
    out.append(UInt8((len(addresses) >> 8) & 0xFF))
    out.append(UInt8(len(addresses) & 0xFF))
    out.extend(addresses.copy())
    return out^


def _tcp4(a: UInt8, b: UInt8, c: UInt8, d: UInt8, source_port: Int) -> List[UInt8]:
    """The addresses of a version 2 header of TCP over IPv4 from `a.b.c.d:source_port` to 192.0.2.10:443."""
    return [
        a, b, c, d, 192, 0, 2, 10, UInt8((source_port >> 8) & 0xFF), UInt8(source_port & 0xFF), 0x01, 0xBB,
    ]


def _proxies(source: String) raises -> Proxies:
    var sources = List[ProxySource]()
    sources.append(ProxySource.parse(source))
    return Proxies(sources^)


# ---- the constants ---------------------------------------------------------------------------------------------------


# Catches: a constant that drifts from the one the coordinator's operators were told.
def test_the_constants_are_the_rust_ones() raises:
    """Proves: the listener's constants are the Rust's: a patience of 10 seconds (in nanoseconds of a clock), 16 streams, 1024 connections."""
    assert_equal(CLIENT_PATIENCE, 10_000_000_000)
    assert_equal(MAX_STREAMS, 16)
    assert_equal(MAX_CONNECTIONS, 1024)


# ---- a plain connection ----------------------------------------------------------------------------------------------


# Catches: the public `serve` left behind when the coordinator's own listeners moved to the stopping variant, so a caller of it serves nothing.
def test_serve_answers_a_connection_its_accept_yields() raises:
    """Proves: the listener accepts a TLS connection and answers the status route over HTTP/1.1 (`200`, a JSON body), and the handler is handed the method and the path."""
    var pki = TestPki()
    var running = Running(pki.server_identity(_localhost()), Optional[String](), _config(False))
    running.begin()
    var client = TlsClient(pki.ca_pem())
    var answer = client.get(running.url())
    running.end()
    running.finish()
    assert_equal(answer.status, 200)
    assert_true(answer.body.startswith("{"), answer.body)
    var seen = running.recorder.seen()
    assert_equal(len(seen), 1)
    assert_equal(seen[0].method, "GET")
    assert_equal(seen[0].path, "/v1/status")


# Catches: an upgraded connection that the listener serves to its end as a plain request, or one it never hands to the handler.
def test_a_connection_the_handler_upgrades_is_handed_to_it_after_the_101() raises:
    """Proves: the handler's `101` carrying an upgrade is written, and the handler is then given the connection with the ticket and `written` true."""
    var pki = TestPki()
    var running = Running(pki.server_identity(_localhost()), Optional[String](), _config(False))
    running.begin()
    var client = TlsClient(pki.ca_pem())
    try:
        _ = client.get(running.url("/upgrade"))
    except:
        pass
    running.end()
    running.finish()
    var tickets = running.recorder.upgrades()
    assert_equal(len(tickets), 1)
    assert_equal(tickets[0], 7)
    assert_true(running.recorder.writes()[0])


# Catches: a body cut at the first TLS record, or a certificate invented for a client that presented none.
def test_the_body_of_a_post_reaches_the_handler_through_the_tls() raises:
    """Proves: the body of a POST reaches the handler whole through the TLS, and a client with no certificate hands the handler none."""
    var pki = TestPki()
    var running = Running(pki.server_identity(_localhost()), Optional[String](), _config(False))
    running.begin()
    var client = TlsClient(pki.ca_pem())
    var body = '{"version":"2.0","pad":"' + String("p") * 40000 + '"}'
    var answer = client.post(running.url("/v1/desired"), body)
    running.end()
    running.finish()
    assert_equal(answer.status, 200)
    var seen = running.recorder.seen()
    assert_equal(len(seen), 1)
    assert_equal(seen[0].method, "POST")
    assert_equal(seen[0].body, body)
    assert_false(Bool(seen[0].der))


# Catches: an address dropped on the way to the request, a connection that is never counted (so a stop would not wait for it), one that is never uncounted.
def test_a_request_carries_the_address_of_its_connection_when_it_has_one() raises:
    """Proves: a request carries the address of its connection (a TCP one names its peer: here the loopback), the listener counts the connection open while the handler runs and not after, and the count is back to zero when the connection has ended."""
    var pki = TestPki()
    var running = Running(pki.server_identity(_localhost()), Optional[String](), _config(False))
    running.begin()
    var client = TlsClient(pki.ca_pem())
    var answer = client.get(running.url())
    running.end()
    running.finish()
    assert_equal(answer.status, 200)
    var seen = running.recorder.seen()
    assert_true(Bool(seen[0].address))
    assert_equal(_ip_of(seen[0].address.value()), "127.0.0.1")
    assert_equal(seen[0].open_connections, 1)
    assert_equal(running.graceful.count(), 0)


# Catches: a `serve_one` that blocks on an empty accept, so the loop that polls the stop can never see it.
def test_a_listener_with_nobody_waiting_answers_false() raises:
    """Proves: a listener with nobody waiting answers false at once, without raising, and counts nothing."""
    var pki = TestPki()
    var running = Running(pki.server_identity(_localhost()), Optional[String](), _config(False))
    var listener = running.listener.take()
    assert_false(listener.serve_one())
    assert_false(listener.serve_one())
    assert_equal(running.graceful.count(), 0)
    running.finish()


# ---- the client certificate ------------------------------------------------------------------------------------------


# Catches: a heartbeat listener that lets in a client with no certificate, one that serves a certificate of an unknown CA, and one that loses the leaf on the way.
def test_a_client_without_a_certificate_is_refused_only_when_the_listener_requires_one() raises:
    """Proves: a listener that requires a client certificate closes a connection that presents none (its handshake succeeded: the CA file makes the certificate optional for komira, so the listener's own check is what refuses it), serves one of the CA, and hands the handler the leaf it presented; a listener that does not require one serves a client with none and hands the handler none; and a certificate that chains to no CA the file holds is refused by both."""
    var dir = _scratch("clientauth")
    var pki = TestPki()
    var clients = TestPki()
    var stranger = TestPki()
    var member = clients.host_pair("host-1")
    var member_files = clients.write_pair(member, dir, "member")
    var foreign_files = stranger.write_pair(stranger.host_pair("host-2"), dir, "foreign")
    var ca_file = clients.write_ca(dir, "client-ca.pem")
    var as_member = _identity(member_files.cert_path, member_files.key_path)
    var as_foreign = _identity(foreign_files.cert_path, foreign_files.key_path)
    var server = pki.server_identity(_localhost())

    var required = Running(server, Optional[String](ca_file), _config(True))
    required.begin()
    assert_equal(_status(pki.ca_pem(), required.url()), 0)
    assert_equal(_status(pki.ca_pem(), required.url(), as_foreign), 0)
    assert_equal(_status(pki.ca_pem(), required.url(), as_member), 200)
    required.end()
    required.finish()
    var seen = required.recorder.seen()
    assert_equal(len(seen), 1)
    assert_true(seen[0].der.value() == member.cert_der)

    var optional = Running(server, Optional[String](ca_file), _config(False))
    optional.begin()
    assert_equal(_status(pki.ca_pem(), optional.url()), 200)
    assert_equal(_status(pki.ca_pem(), optional.url(), as_foreign), 0)
    assert_equal(_status(pki.ca_pem(), optional.url(), as_member), 200)
    optional.end()
    optional.finish()
    var seen_optional = optional.recorder.seen()
    assert_equal(len(seen_optional), 2)
    assert_false(Bool(seen_optional[0].der))
    assert_true(seen_optional[1].der.value() == member.cert_der)


# ---- the renewed certificate ----------------------------------------------------------------------------------------


struct Files(Movable):
    var cert: String
    var key: String

    def __init__(out self, dir: String, leaf: ServerIdentity) raises:
        self.cert = dir + "/server.pem"
        self.key = dir + "/server.key"
        self.install(leaf)

    def install(self, leaf: ServerIdentity) raises:
        Path(self.cert).write_text(leaf.cert_pem)
        Path(self.key).write_text(leaf.key_pem)


# Catches: a listener that builds its TLS once at start, so a renewal waits for a restart.
def test_a_renewed_certificate_is_served_to_the_next_connection() raises:
    """Proves: a certificate renewed on disk is served to the next connection of the listener once the source has looked at the files: before the look the old one, after it the new one (a client that trusts only the new CA is served, one that trusts only the old is refused), through the listener's own swap at the top of its next round."""
    var old_pki = TestPki()
    var new_pki = TestPki()
    var old = old_pki.server_identity(_localhost())
    var new = new_pki.server_identity(_localhost())
    var files = Files(_scratch("renewed"), old)
    var source = TlsSource.files("control", files.cert, files.key, Optional[String](), True)
    var running = Running(old, Optional[String](), _config(False), Optional[TlsSource](source^))
    running.begin()
    assert_equal(_status(old_pki.ca_pem(), running.url()), 200)
    running.end()

    files.install(new)
    assert_equal(running.listener.value().source.value().reload().kind, Outcome.APPLIED)
    running.begin()
    assert_equal(_status(new_pki.ca_pem(), running.url()), 200)
    assert_equal(_status(old_pki.ca_pem(), running.url()), 0)
    running.end()
    running.finish()
    assert_equal(len(running.recorder.seen()), 2)


# Catches: a mismatched pair put in service, which would fail every handshake until the second file is written.
def test_a_pair_that_does_not_make_a_configuration_keeps_serving_the_old_one() raises:
    """Proves: a renewal written in two steps (certificate, then key) is a mismatch in between and the listener goes on serving the old pair: the look rejects it, the next connection is served by the old certificate, and the whole pair is served once the second file lands."""
    var old_pki = TestPki()
    var new_pki = TestPki()
    var old = old_pki.server_identity(_localhost())
    var new = new_pki.server_identity(_localhost())
    var files = Files(_scratch("half"), old)
    var source = TlsSource.files("control", files.cert, files.key, Optional[String](), True)
    var running = Running(old, Optional[String](), _config(False), Optional[TlsSource](source^))

    Path(files.cert).write_text(new.cert_pem)
    assert_equal(running.listener.value().source.value().reload().kind, Outcome.REJECTED)
    running.begin()
    assert_equal(_status(old_pki.ca_pem(), running.url()), 200)
    running.end()

    Path(files.key).write_text(new.key_pem)
    assert_equal(running.listener.value().source.value().reload().kind, Outcome.APPLIED)
    running.begin()
    assert_equal(_status(new_pki.ca_pem(), running.url()), 200)
    running.end()
    running.finish()


# ---- the PROXY header ------------------------------------------------------------------------------------------------


# Catches: the tunnels of every host behind a TCP passthrough dialling the passthrough, as they did when the listener recorded the TCP peer.
def test_a_request_through_a_trusted_proxy_carries_the_addresss_of_the_header() raises:
    """Proves: with a source naming the proxy (here the loopback, which is where the test's client connects from), a connection that sends a version 2 header first is served, and the address of its request is the header's source and not the proxy's."""
    var pki = TestPki()
    var running = Running(pki.server_identity(_localhost()), Optional[String](), _config(False, _proxies("127.0.0.1")))
    running.begin()
    var header = _v2(0x21, 0x11, _tcp4(203, 0, 113, 5, 40000))
    assert_equal(_status_after(header, pki.ca_pem(), running.url()), 200)
    running.end()
    running.finish()
    var seen = running.recorder.seen()
    assert_equal(len(seen), 1)
    assert_equal(_ip_of(seen[0].address.value()), "203.0.113.5")


# Catches: a listener that reads a header from every peer, which would let any client that reaches it name the address its tunnels dial.
def test_a_header_from_a_source_the_flag_does_not_name_is_refused() raises:
    """Proves: on a listener that reads a header from the proxy only, a version 1 header from the proxy is taken, and one of a network that holds the proxy likewise; the same header from a source the flag does not name fails the handshake: the connection is closed, nothing reaches the handler, and the next plain connection is recorded under its own address."""
    var pki = TestPki()
    var v1 = _bytes("PROXY TCP4 198.51.100.9 192.0.2.10 40000 443\r\n")

    var stranger = Running(pki.server_identity(_localhost()), Optional[String](), _config(False, _proxies("192.0.2.10")))
    stranger.begin()
    assert_equal(_status_after(v1, pki.ca_pem(), stranger.url()), 0)
    assert_equal(len(stranger.recorder.seen()), 0)
    assert_equal(_status(pki.ca_pem(), stranger.url()), 200)
    stranger.end()
    stranger.finish()
    assert_equal(_ip_of(stranger.recorder.seen()[0].address.value()), "127.0.0.1")

    var trusted = Running(pki.server_identity(_localhost()), Optional[String](), _config(False, _proxies("127.0.0.1")))
    trusted.begin()
    assert_equal(_status_after(v1, pki.ca_pem(), trusted.url()), 200)
    trusted.end()
    trusted.finish()
    assert_equal(_ip_of(trusted.recorder.seen()[0].address.value()), "198.51.100.9")

    var network = Running(pki.server_identity(_localhost()), Optional[String](), _config(False, _proxies("127.0.0.0/8")))
    network.begin()
    assert_equal(_status_after(v1, pki.ca_pem(), network.url()), 200)
    network.end()
    network.finish()
    assert_equal(_ip_of(network.recorder.seen()[0].address.value()), "198.51.100.9")


# Catches: a connection from the proxy that skips its header being heard from the proxy's address, which is the address every tunnel would then dial.
def test_a_connection_from_the_proxy_needs_a_header_and_one_naming_no_address_records_none() raises:
    """Proves: a connection from the proxy without a header, or with a malformed one, is closed before its handshake and reaches the handler with nothing; a header that names no address (`LOCAL`, the proxy's own connection) is taken and its request is served, with no address at all, so the proxy's address is never the host's."""
    var pki = TestPki()
    var running = Running(pki.server_identity(_localhost()), Optional[String](), _config(False, _proxies("127.0.0.1")))
    running.begin()
    assert_equal(_status(pki.ca_pem(), running.url()), 0)
    var malformed = _v2(0x21, 0x12, _tcp4(203, 0, 113, 5, 40000))
    assert_equal(_status_after(malformed, pki.ca_pem(), running.url()), 0)
    assert_equal(len(running.recorder.seen()), 0)
    var local = _v2(0x20, 0x00, List[UInt8]())
    assert_equal(_status_after(local, pki.ca_pem(), running.url()), 200)
    running.end()
    running.finish()
    var seen = running.recorder.seen()
    assert_equal(len(seen), 1)
    assert_false(Bool(seen[0].address))


# Catches: a listener that reads a header it was not told to expect, so a client could name its own address.
def test_without_the_flag_no_header_is_read_and_the_peer_is_recorded() raises:
    """Proves: without a source the listener reads no header: a plain connection from the address that would be a proxy is served under that address, as before, and a header from it fails the handshake."""
    var pki = TestPki()
    var running = Running(pki.server_identity(_localhost()), Optional[String](), _config(False))
    running.begin()
    assert_equal(_status(pki.ca_pem(), running.url()), 200)
    var header = _v2(0x21, 0x11, _tcp4(203, 0, 113, 5, 40000))
    assert_equal(_status_after(header, pki.ca_pem(), running.url()), 0)
    running.end()
    running.finish()
    var seen = running.recorder.seen()
    assert_equal(len(seen), 1)
    assert_equal(_ip_of(seen[0].address.value()), "127.0.0.1")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
