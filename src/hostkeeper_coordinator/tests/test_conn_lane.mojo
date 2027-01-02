# =============================================================================
# test_conn_lane.mojo -- the listeners and the connection lane on loopback sockets: the accept thread, the workers, the stop, the health listener and `bind`.
# =============================================================================
#
# The port of what crates/hostkeeper-coordinator/src/listen_stop_tests.rs and crates/hostkeeper-coordinator/tests/health_listen.rs pin of the accept loop and of the
# health listener, for the threads of the Mojo program: a connection the accept thread takes is answered by a worker of the lane `hk-conn`; more clients than workers
# are queued, none refused, and the lane keeps the workers it was made with; a stop ends the accept (a connect after it is not served) while a connection open at
# the stop is finished; and the health listener answers `/healthz` and `/readyz` in plain HTTP with the verdicts of the api package and `404 not_found` for anything
# else. The TLS listener is the one of the api package's own loopback tests (a control-surface listener over `TestPki`'s certificate); the client is komira's HTTP
# client over its TLS connector through `TlsClient`, and the streaming client of test_listen_loopback for the connection that is open at the stop. The health
# client is the console's plain-TCP `Dial`. Every wait is a count of tries of a short sleep or the end of a thread: there is no clock and no elapsed-time bound here.
#
# A connection that asks for a console upgrade over TLS is handed to the stream lane and relayed there (the last test; the lane itself is test_stream_lane's over an
# in-memory stream).
#
# Not tested here: a listener whose socket breaks (`ServeFailure` is tested by calling it), and the IPv6 address of `bind`
# on a host with no IPv6 loopback (the test says so and ends).
# =============================================================================

from std.memory import ArcPointer
from std.os import makedirs
from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from std.time import sleep

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.reactor import Reactor
from async_rt.runtime.named_thread import NamedThread, ThreadBody
from async_rt.runtime.runtime import PerCoreAsyncRuntime
from atomic_alias import AtomicI64
from http_client.client_tls import ClientTlsConnector, TlsTrust
from http_core.tls import ServerTls, tls_init
from http_core.transport.io_stream import IoStream
from http_core.transport.kernel_tcp import KernelTcpConnector
from libc.at_calls import OpenFlags, at_cwd, openat
from libc.fd_write_all import write_all_fd
from net.dns import resolve_host_be
from runtime_paths import test_tmpdir

from hostkeeper_config.ip import IpAddr
from hostkeeper_coordinator_console.testing import MAC
from hostkeeper_coordinator_console.testing_stream import Frame, masked
from hostkeeper_console.address import Address
from hostkeeper_coordinator_console.dial import Dial
from hostkeeper_coordinator_fleet.clock import Time
from hostkeeper_coordinator_groups.testing import UNIX
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.unix_clock import UnixClock
from hostkeeper_oidc.testing import FakeKeys, SettableClock, SpentInMemory
from hostkeeper_testkit.loopback import SPIN_CAP, _find, _text as _span_text
from hostkeeper_testkit.tls_client import TlsClient, _reactor
from hostkeeper_testkit.tls_pki import ServerIdentity, TestPki

from hostkeeper_coordinator_api.accept import TlsStream
from hostkeeper_coordinator_api.enrolling import NoEnrolling
from hostkeeper_coordinator_api.login_testing import HOST
from hostkeeper_coordinator_api.graceful import Graceful
from hostkeeper_coordinator_api.listen import ListenerConfig
from hostkeeper_coordinator_api.proxy_protocol import Proxies
from hostkeeper_coordinator_api.testing import BareApi, FakeEnrolling, RigSetup, built_bare
from hostkeeper_coordinator_api.testing_upgrade import KEY, TOKEN, World, bearer_offer
from hostkeeper_coordinator_api.tls_source import Outcome, TlsSource
from hostkeeper_coordinator_api.types import Surface
from hostkeeper_coordinator_api.websocket_routes import CONSOLE_PREFIX

from hostkeeper_coordinator.conn_lane import (
    AcceptThread,
    ConnContext,
    ConnLane,
    ServeFailure,
    Servers,
    ACCEPT_CONTROL_NAME,
    HEALTH_NAME,
    bind,
)
from hostkeeper_coordinator.shared_api import SharedApi
from hostkeeper_coordinator.stream_lane import StreamLane

comptime _Shared = SharedApi[Fake, NoEnrolling, FakeKeys, SpentInMemory, SettableClock]
comptime _Streams = StreamLane[TlsStream, Fake, NoEnrolling, FakeKeys, SpentInMemory, SettableClock]
comptime _Lane = ConnLane[Fake, NoEnrolling, FakeKeys, SpentInMemory, SettableClock]
comptime _Context = ConnContext[Fake, NoEnrolling, FakeKeys, SpentInMemory, SettableClock]
comptime _Accept = AcceptThread[Fake, NoEnrolling, FakeKeys, SpentInMemory, SettableClock]
comptime _RT = PerCoreAsyncRuntime[NoopSink]

comptime _TRIES = 24000
comptime _TRY_SECS = 0.005
comptime _VERSION_PREFIX = '{"version":"0.0.0-test"'


def _localhost() -> List[String]:
    var out = List[String]()
    out.append("localhost")
    return out^


def _api() raises -> BareApi:
    var time = Time.manual(UNIX)
    time.advance_secs(1000)
    var setup = RigSetup()
    return built_bare(Fake(), time, UnixClock.fixed(UNIX + 1000), SettableClock(setup.ci_now), setup)


# ---- a running listener -----------------------------------------------------------------------------------------------------


struct _Up(Movable):
    """A listener on a loopback port: its accept thread, its lane and what they share."""

    var port: Int
    var graceful: Graceful
    var lane: _Lane
    var shared: _Shared
    var servers: ArcPointer[Servers]
    var failure: ServeFailure
    var thread: Optional[NamedThread[_Accept]]

    def __init__(
        out self,
        workers: Int,
        plain: Bool,
        identity: ServerIdentity,
        var source: Optional[TlsSource] = Optional[TlsSource](),
    ) raises:
        tls_init()
        var shared = _Shared(_api())
        var servers = ArcPointer[Servers](Servers())
        var graceful = Graceful()
        var lane = _Lane(workers)
        var failure = ServeFailure()
        var alpn: List[String] = ["h2", "http/1.1"]
        var tls = ServerTls(identity.cert_pem, identity.key_pem, alpn)
        var which = servers[].add(tls^, ListenerConfig(Surface(Surface.CONTROL), False, Proxies(), 1024), source^)
        var bound = bind("127.0.0.1:0")
        var port = bound.port
        var context = _Context(servers, shared.copy(), _Streams(1))
        var name = String(HEALTH_NAME) if plain else String(ACCEPT_CONTROL_NAME)
        var body = _Accept(bound^.into_listener(), graceful, lane, context, which, plain, failure)
        self.thread = Optional[NamedThread[_Accept]](NamedThread[_Accept](name, body^))
        self.port = port
        self.graceful = graceful^
        self.lane = lane^
        self.shared = shared^
        self.servers = servers^
        self.failure = failure^

    def url(self, path: String) -> String:
        return "https://localhost:" + String(self.port) + path

    def stop(mut self) raises:
        """Stops the accept and waits for its thread to end: its listening socket is closed when it has."""
        self.graceful.stop()
        var thread = self.thread.take()
        var body = thread.join()
        _ = body^


def _status(trust_pem: String, url: String) -> Int:
    """The status a GET of `url` gets from a client that trusts `trust_pem`; 0 when the exchange fails."""
    try:
        var client = TlsClient(trust_pem)
        return client.get(url).status
    except:
        return 0


def _let_go(graceful: Graceful) -> Bool:
    """Whether every connection counted on `graceful` was let go, looking up to `_TRIES` times."""
    for _ in range(_TRIES):
        if graceful.count() == 0:
            return True
        sleep(_TRY_SECS)
    return False


def _counted(graceful: Graceful, want: Int) -> Bool:
    """Whether `want` connections are counted open on `graceful`, looking up to `_TRIES` times."""
    for _ in range(_TRIES):
        if graceful.count() == want:
            return True
        sleep(_TRY_SECS)
    return False


# ---- the plain client of the health listener -----------------------------------------------------------------------------------


struct _Reply(Movable):
    """What a plain-HTTP request got: the status, the head and the body."""

    var status: Int
    var head: String
    var body: String

    def __init__(out self, status: Int, head: String, body: String):
        self.status = status
        self.head = head.copy()
        self.body = body.copy()


def _plain(port: Int, method: String, path: String) raises -> _Reply:
    """One request of `method` for `path` on the plain-HTTP listener at `port`, read until the server closes."""
    var dial = Dial.tcp(port, 5000)
    var conn = dial.connect(Address(ip=IpAddr.v4(127, 0, 0, 1)))
    var request = List[UInt8]((method + " " + path + " HTTP/1.1\r\nhost: health\r\nconnection: close\r\n\r\n").as_bytes())
    var sent = 0
    for _ in range(_TRIES):
        if sent >= len(request):
            break
        var n = conn.try_write(Span(request)[sent:])
        if n > 0:
            sent += n
        else:
            sleep(_TRY_SECS)
    assert_equal(sent, len(request))
    var got = List[UInt8]()
    var ended = False
    for _ in range(_TRIES):
        var n = conn.try_read(got, 4096)
        if n == 0:
            ended = True
            break
        if n < 0:
            sleep(_TRY_SECS)
    assert_true(ended, "the server closed the connection")
    var text = String(unsafe_from_utf8=Span(got))
    var split = text.find("\r\n\r\n")
    assert_true(split.__bool__(), text)
    var head = String(unsafe_from_utf8=text.as_bytes()[: split.value()])
    var body = String(unsafe_from_utf8=text.as_bytes()[split.value() + 4 :])
    var status = Int(String(unsafe_from_utf8=text.as_bytes()[9:12]))
    conn.close()
    return _Reply(status, head, body)


# ---- the tests: the accept thread and the lane --------------------------------------------------------------------------------


def test_a_connection_is_accepted_and_answered_by_a_worker_of_the_lane() raises:
    """Proves: a client of the listener gets the version's JSON with status 200 from the accept thread and the lane, its connection is let go afterwards, and the
    lane has the two workers it was made with."""
    var pki = TestPki()
    var up = _Up(2, False, pki.server_identity(_localhost()))
    var client = TlsClient(pki.ca_pem())
    var answer = client.get(up.url("/v1/version"))
    assert_equal(answer.status, 200)
    assert_true(answer.body.startswith(_VERSION_PREFIX), answer.body)
    assert_true(_let_go(up.graceful), "the connection was let go")
    assert_equal(up.lane.thread_count(), 2)
    up.stop()


struct _Cell(Movable):
    """The status a client thread got: minus one until it has one, and the status plus one added to it after."""

    var status: AtomicI64

    def __init__(out self):
        self.status = AtomicI64(Int64(-1))


struct _Getter(ThreadBody):
    """A client on a thread of its own: one GET of `url` whose status goes into the cell."""

    var ca: String
    var url: String
    var cell: ArcPointer[_Cell]

    def __init__(out self, ca: String, url: String, cell: ArcPointer[_Cell]):
        self.ca = ca.copy()
        self.url = url.copy()
        self.cell = cell.copy()

    def run(mut self) raises:
        # The cell starts at -1, so adding `status + 1` leaves `status`.
        _ = self.cell[].status.fetch_add(Int64(_status(self.ca, self.url) + 1))


def test_more_clients_than_workers_are_queued_and_every_one_is_answered() raises:
    """Proves: with both workers held by connections that have not begun their handshake, three clients that connect after them are accepted and counted, not
    answered and not refused; once the held connections close, every one of the three is answered 200; and the lane has two workers before, during and after."""
    var pki = TestPki()
    var up = _Up(2, False, pki.server_identity(_localhost()))
    var ca = pki.ca_pem()
    var dial = Dial.tcp(up.port, 5000)
    var held_first = dial.connect(Address(ip=IpAddr.v4(127, 0, 0, 1)))
    var held_second = dial.connect(Address(ip=IpAddr.v4(127, 0, 0, 1)))
    assert_true(_counted(up.graceful, 2), "the two held connections were accepted")
    assert_equal(up.lane.thread_count(), 2)
    var cells = List[ArcPointer[_Cell]]()
    var threads = List[NamedThread[_Getter]]()
    for i in range(3):
        cells.append(ArcPointer[_Cell](_Cell()))
        threads.append(NamedThread[_Getter](String("hk-test-client"), _Getter(ca, up.url("/v1/version"), cells[i])))
    assert_true(_counted(up.graceful, 5), "the three clients were accepted behind the held ones")
    for i in range(3):
        assert_equal(Int(cells[i][].status.load()), -1)
    assert_equal(up.lane.thread_count(), 2)
    held_first.close()
    held_second.close()
    for i in range(3):
        var body = threads[i].join()
        _ = body^
        assert_equal(Int(cells[i][].status.load()), 200)
    assert_true(_let_go(up.graceful), "every connection was let go")
    assert_equal(up.lane.thread_count(), 2)
    up.stop()


# ---- the tests: the stop -----------------------------------------------------------------------------------------------------


def _push[S: IoStream](mut stream: S, mut reactor: Reactor[NoopSink], data: List[UInt8]) raises:
    """Writes all of `data` on the client's stream, trying again while it takes none."""
    var sent = 0
    for _ in range(SPIN_CAP):
        if sent >= len(data):
            return
        var res = stream.try_write[_RT](reactor, Span(data)[sent:])
        if res.is_ready():
            sent += Int(res.n_bytes())
        elif res.is_error():
            raise Error("the client could not write, errno " + String(Int(res.errno())))
    raise Error("the client could not write all")


def _read_to_end[S: IoStream](mut stream: S, mut reactor: Reactor[NoopSink]) raises -> List[UInt8]:
    """Everything the server sends on the client's stream until it ends it."""
    var got = List[UInt8]()
    var chunk = List[UInt8](length=4096, fill=UInt8(0))
    for _ in range(SPIN_CAP):
        var res = stream.try_read[_RT](reactor, Span[UInt8](chunk))
        if res.is_ready():
            for i in range(Int(res.n_bytes())):
                got.append(chunk[i])
        elif res.is_eof():
            return got^
        elif res.is_error():
            raise Error("the client could not read, errno " + String(Int(res.errno())))
    raise Error("the stream did not end")


def test_a_stop_ends_the_accept_and_a_connection_open_at_the_stop_finishes() raises:
    """Proves: a connection open when the stop comes is still answered 200 with the version's JSON, the listener accepts no new connection after it (a connect is
    refused and the client gets no answer), and the accepted connection is let go."""
    var pki = TestPki()
    var up = _Up(2, False, pki.server_identity(_localhost()))
    var connector = ClientTlsConnector[KernelTcpConnector](KernelTcpConnector.new(), TlsTrust(pem=pki.ca_pem()))
    connector.set_dial_host(String("localhost"))
    var reactor = _reactor()
    var stream = connector.connect[_RT](reactor, resolve_host_be("localhost", UInt16(up.port)), UInt16(up.port))
    assert_true(_counted(up.graceful, 1), "the connection was accepted")
    up.stop()
    assert_equal(_status(pki.ca_pem(), up.url("/v1/version")), 0)
    var request = List[UInt8]("GET /v1/version HTTP/1.1\r\nhost: localhost\r\nconnection: close\r\n\r\n".as_bytes())
    _push(stream, reactor, request)
    var answer = _read_to_end(stream, reactor)
    stream^.close()
    _ = connector^
    var text = _span_text(Span(answer))
    assert_true(text.startswith("HTTP/1.1 200"), text)
    assert_true(_find(Span(answer), _VERSION_PREFIX) >= 0, text)
    assert_true(_let_go(up.graceful), "the connection was let go")
    assert_equal(up.lane.thread_count(), 2)


# ---- the tests: the health listener --------------------------------------------------------------------------------------------


def test_the_health_listener_answers_the_probes_with_the_verdicts_and_closes() raises:
    """Proves: `/healthz` and `/readyz` are 503 `starting` (plain text, `no-store`, `connection: close`) before the coordinator serves; after `set` both are 200 `ok`;
    after `drain` `/readyz` is 503 `draining` and `/healthz` stays 200 `ok`."""
    var pki = TestPki()
    var up = _Up(1, True, pki.server_identity(_localhost()))
    var live = _plain(up.port, "GET", "/healthz")
    assert_equal(live.status, 503)
    assert_equal(live.body, "starting")
    assert_true(live.head.find("content-type: text/plain; charset=utf-8").__bool__(), live.head)
    assert_true(live.head.find("cache-control: no-store").__bool__(), live.head)
    assert_true(live.head.find("connection: close").__bool__(), live.head)
    var ready = _plain(up.port, "GET", "/readyz")
    assert_equal(ready.status, 503)
    assert_equal(ready.body, "starting")
    up.shared.serving().set()
    var live_set = _plain(up.port, "GET", "/healthz")
    assert_equal(live_set.status, 200)
    assert_equal(live_set.body, "ok")
    var ready_set = _plain(up.port, "GET", "/readyz")
    assert_equal(ready_set.status, 200)
    assert_equal(ready_set.body, "ok")
    up.shared.serving().drain()
    var draining = _plain(up.port, "GET", "/readyz")
    assert_equal(draining.status, 503)
    assert_equal(draining.body, "draining")
    var still_live = _plain(up.port, "GET", "/healthz")
    assert_equal(still_live.status, 200)
    assert_equal(still_live.body, "ok")
    assert_true(_let_go(up.graceful), "the probes' connections were let go")
    up.stop()


def test_the_health_listener_answers_anything_else_not_found_and_a_head_without_a_body() raises:
    """Proves: a path that is no probe is 404 `not_found` (plain text, `no-store`), a POST of a probe's path too, and a HEAD of a probe has the status and a
    `content-length` of the body it leaves out."""
    var pki = TestPki()
    var up = _Up(1, True, pki.server_identity(_localhost()))
    up.shared.serving().set()
    var other = _plain(up.port, "GET", "/v1/version")
    assert_equal(other.status, 404)
    assert_equal(other.body, "not_found")
    assert_true(other.head.find("content-type: text/plain; charset=utf-8").__bool__(), other.head)
    assert_true(other.head.find("cache-control: no-store").__bool__(), other.head)
    var posted = _plain(up.port, "POST", "/healthz")
    assert_equal(posted.status, 404)
    assert_equal(posted.body, "not_found")
    var head = _plain(up.port, "HEAD", "/healthz")
    assert_equal(head.status, 200)
    assert_equal(head.body, "")
    assert_true(head.head.find("content-length: 2").__bool__(), head.head)
    up.stop()


# ---- the tests: the TLS of the listeners ---------------------------------------------------------------------------------------


def _scratch(name: String) raises -> String:
    var dir = test_tmpdir() + "/conn_lane_" + name
    makedirs(dir, exist_ok=True)
    return dir^


def _write(path: String, text: String, mode: Int) raises:
    """Writes `text` to `path` (created with `mode`), replacing what is there."""
    var flags = OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE
    var fd = openat(at_cwd(), path, flags, mode)
    _ = write_all_fd(fd.raw(), text.as_bytes(), "the test file")
    _ = fd^


struct _Pair(Movable):
    """The two files of a TLS source."""

    var cert: String
    var key: String

    def __init__(out self, dir: String, name: String, leaf: ServerIdentity) raises:
        self.cert = dir + "/" + name + ".pem"
        self.key = dir + "/" + name + ".key"
        self.install(leaf)

    def install(self, leaf: ServerIdentity) raises:
        _write(self.cert, leaf.cert_pem, 0o644)
        _write(self.key, leaf.key_pem, 0o600)

    def source(self, name: String) raises -> TlsSource:
        return TlsSource.files(name, self.cert, self.key, Optional[String](), True)


def test_a_renewed_pair_is_swapped_in_before_the_next_connection_is_made() raises:
    """Proves: a pair a source applied is taken by the listener's `ServerTls` when the next connection is made (the source holds none pending after), a second
    connection made with nothing new swaps nothing, and a listener that does not exist is refused by name."""
    var dir = _scratch("swap")
    var pki = TestPki()
    var pair = _Pair(dir, "one", pki.server_identity(_localhost()))
    var source = pair.source("control")
    var identity = pki.server_identity(_localhost())
    tls_init()
    var alpn: List[String] = ["h2", "http/1.1"]
    var servers = Servers()
    var which = servers.add(
        ServerTls(identity.cert_pem, identity.key_pem, alpn),
        ListenerConfig(Surface(Surface.CONTROL), False, Proxies(), 8),
        Optional[TlsSource](source.copy()),
    )
    assert_equal(which, 0)
    assert_equal(servers.count(), 1)
    pair.install(pki.server_identity(_localhost()))
    assert_equal(source.reload().kind, Outcome.APPLIED)
    _ = servers.connection(which)
    assert_false(Bool(source.take_pending()))
    assert_equal(source.reload().kind, Outcome.UNCHANGED)
    _ = servers.connection(which)
    assert_equal(servers.config_of(which).max_connections, 8)
    var refused = String()
    try:
        _ = servers.connection(3)
    except e:
        refused = String(e)
    assert_equal(refused, "no listener 3")


def test_the_first_listener_that_broke_is_the_one_kept() raises:
    """Proves: a failure is absent until one is recorded, and the first one recorded stays when a second comes, whichever handle reads it."""
    var failure = ServeFailure()
    var copy = failure.copy()
    assert_false(Bool(copy.failed()))
    failure.record("the first socket broke")
    copy.record("the second socket broke")
    assert_equal(failure.failed().value(), "the first socket broke")
    assert_equal(copy.failed().value(), "the first socket broke")


# ---- the tests: bind ---------------------------------------------------------------------------------------------------------


def test_bind_resolves_port_zero_and_names_the_address_it_got() raises:
    """Proves: binding `127.0.0.1:0` gives a listening socket on a port the kernel chose, and the address text is `127.0.0.1:` and that port."""
    var bound = bind("127.0.0.1:0")
    assert_true(bound.port > 0)
    assert_equal(bound.address, "127.0.0.1:" + String(bound.port))
    assert_equal(Int(bound.listener.local_port()), bound.port)


def test_bind_takes_an_ipv6_address_in_brackets() raises:
    """Proves: binding `[::1]:0` gives a listening socket whose address text is `[::1]:` and the port the kernel chose. A host with no IPv6 loopback says so and ends."""
    var table = String()
    try:
        table = Path("/proc/net/if_inet6").read_text()
    except:
        print("skipped: this host has no /proc/net/if_inet6, so no IPv6 loopback to bind")
        return
    if not table.find("00000000000000000000000000000001").__bool__():
        print("skipped: this host has no ::1 on any interface, so no IPv6 loopback to bind")
        return
    var bound = bind("[::1]:0")
    assert_true(bound.port > 0)
    assert_equal(bound.address, "[::1]:" + String(bound.port))


def _refuses(addr: String) raises:
    var refused = String()
    try:
        _ = bind(addr)
    except e:
        refused = String(e)
    assert_equal(refused, "not a socket address: " + addr)


def test_bind_refuses_what_is_no_socket_address() raises:
    """Proves: an address with no port, an empty port, a port past 65535, a name, brackets round an IPv4 address or no brackets round an IPv6 one is refused with
    the text that names it."""
    _refuses("127.0.0.1")
    _refuses("127.0.0.1:")
    _refuses("127.0.0.1:99999")
    _refuses("127.0.0.1:80x")
    _refuses("localhost:80")
    _refuses("[127.0.0.1]:80")
    _refuses("::1:80")
    _refuses("[::1")
    _refuses("[::1]80")
    _refuses("")


# ---- the tests: an upgrade over TLS ------------------------------------------------------------------------------------------


def _pull[S: IoStream](mut stream: S, mut reactor: Reactor[NoopSink], mut got: List[UInt8]) raises:
    """Reads what the client's stream has now onto `got`, or sleeps a try when it has nothing."""
    var chunk = List[UInt8](length=4096, fill=UInt8(0))
    var res = stream.try_read[_RT](reactor, Span[UInt8](chunk))
    if res.is_ready():
        for i in range(Int(res.n_bytes())):
            got.append(chunk[i])
    elif res.is_error():
        raise Error("the client could not read, errno " + String(Int(res.errno())))
    else:
        sleep(_TRY_SECS)


def _whole_frames(mut seen: List[UInt8]) -> List[Frame]:
    """The whole server frames (payloads of under 126 bytes) at the start of `seen`, which loses them."""
    var out = List[Frame]()
    while len(seen) >= 2:
        var length = Int(seen[1] & 0x7F)
        if len(seen) < 2 + length:
            break
        var payload = List[UInt8]()
        for i in range(2, 2 + length):
            payload.append(seen[i])
        out.append(Frame(seen[0] & 0x0F, payload^))
        var rest = List[UInt8]()
        for i in range(2 + length, len(seen)):
            rest.append(seen[i])
        seen = rest^
    return out^


def test_a_console_upgrade_over_tls_is_handed_to_the_stream_lane_and_relayed() raises:
    """Proves: a client that asks a TLS listener for a console stream with a valid ticket is answered `101`, its connection stays counted open while the stream runs,
    what the device sent reaches the client as a frame, what the client sent reaches the device, and the client's close ends the stream and lets the connection go.
    Catches: a connection handed to the stream lane that is dropped, let go at once, or never relayed."""
    var pki = TestPki()
    tls_init()
    var w = World("cl-console")
    var mac = w.rig.api.console.dial.expect_connection()
    _ = mac.try_write(Span(List[UInt8]("RFB 003.008\n".as_bytes())))
    var id = w.open("operator", String(MAC))
    var shared = SharedApi[Fake, FakeEnrolling, FakeKeys, SpentInMemory, SettableClock](w.rig.take_api())
    var servers = ArcPointer[Servers](Servers())
    var graceful = Graceful()
    var lane = ConnLane[Fake, FakeEnrolling, FakeKeys, SpentInMemory, SettableClock](1)
    var failure = ServeFailure()
    var alpn: List[String] = ["h2", "http/1.1"]
    var identity = pki.server_identity(_localhost())
    var tls = ServerTls(identity.cert_pem, identity.key_pem, alpn)
    var which = servers[].add(tls^, ListenerConfig(Surface(Surface.CONTROL), False, Proxies(), 1024), Optional[TlsSource]())
    var bound = bind("127.0.0.1:0")
    var port = bound.port
    var context = ConnContext[Fake, FakeEnrolling, FakeKeys, SpentInMemory, SettableClock](
        servers,
        shared.copy(),
        StreamLane[TlsStream, Fake, FakeEnrolling, FakeKeys, SpentInMemory, SettableClock](1),
    )
    var body = AcceptThread[Fake, FakeEnrolling, FakeKeys, SpentInMemory, SettableClock](
        bound^.into_listener(), graceful, lane, context, which, False, failure
    )
    var thread = NamedThread[AcceptThread[Fake, FakeEnrolling, FakeKeys, SpentInMemory, SettableClock]](String(ACCEPT_CONTROL_NAME), body^)
    var connector = ClientTlsConnector[KernelTcpConnector](KernelTcpConnector.new(), TlsTrust(pem=pki.ca_pem()))
    connector.set_dial_host(String("localhost"))
    var reactor = _reactor()
    var stream = connector.connect[_RT](reactor, resolve_host_be("localhost", UInt16(port)), UInt16(port))
    var request = String(
        "GET ", CONSOLE_PREFIX, id, " HTTP/1.1\r\nhost: ", HOST, "\r\norigin: https://", HOST, "\r\nupgrade: websocket\r\nconnection: Upgrade\r\n",
        "sec-websocket-version: 13\r\nsec-websocket-key: ", KEY, "\r\nsec-websocket-protocol: ", bearer_offer(String(TOKEN)), "\r\n\r\n",
    )
    _push(stream, reactor, List[UInt8](request.as_bytes()))
    var got = List[UInt8]()
    var head_end = -1
    for _ in range(_TRIES):
        head_end = _find(Span(got), "\r\n\r\n")
        if head_end >= 0:
            break
        _pull(stream, reactor, got)
    assert_true(head_end >= 0, "the client read the head of the answer")
    assert_true(_span_text(Span(got)).startswith("HTTP/1.1 101"), _span_text(Span(got)))
    var seen = List[UInt8]()
    for i in range(head_end + 4, len(got)):
        seen.append(got[i])
    var relayed = String()
    for _ in range(_TRIES):
        var frames = _whole_frames(seen)
        for i in range(len(frames)):
            relayed += String(unsafe_from_utf8=Span(frames[i].payload))
        if relayed.find("RFB 003.008").__bool__():
            break
        _pull(stream, reactor, seen)
    assert_true(relayed.find("RFB 003.008").__bool__(), "the device's bytes reached the client: " + relayed)
    assert_equal(graceful.count(), 1, "the open stream holds its connection")
    assert_equal(shared.upgrades_pending(), 0)
    _push(stream, reactor, masked(0x1, "hello device".as_bytes()))
    var closing = List[UInt8]()
    closing.append(0x03)
    closing.append(0xE8)
    _push(stream, reactor, masked(0x8, Span(closing)))
    assert_true(_let_go(graceful), "the client's close ended the stream and its connection was let go")
    var sent = List[UInt8]()
    _ = mac.try_read(sent, 4096)
    assert_equal(String(unsafe_from_utf8=Span(sent)), "hello device")
    stream^.close()
    _ = connector^
    graceful.stop()
    var joined = thread.join()
    _ = joined^
    _ = mac^
    _ = w^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
