# =============================================================================
# fakes_tls.mojo -- a TLS server that looks at who dials it and hangs up.
# =============================================================================
#
# The loopback peek of the enroll tests (the `Loopback` of crates/hostkeeper-enroll/src/grpc/server.rs that records `client_certs`): an I/O lane thread
# serves `connections` connections, one after another; per connection it completes the TLS handshake (offering h2 as
# ALPN, and asking for a client certificate that chains to the CA file it is given, when it is given one), records the
# chain the client presented (leaf first, DER; empty when it presented none) and the name it sent in SNI, and closes
# with the TLS close. It reads no request and answers none, so the client's call fails after the handshake: a test
# asserts the recorded chains and that each call failed. A handshake that fails is recorded as not completed.
#
# The hang-up (`start_hang_up`) is a peer that does not speak TLS: it accepts each connection and closes it at once, reading and
# writing nothing, so a client's handshake fails on a connection that was taken.
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.io_lane import IoTicket, IoWork, submit_blocking
from async_rt.runtime.runtime import PerCoreAsyncRuntime
from async_rt.runtime.tcp_stream import TcpListener, TcpStream
from http_core.tls import ServerTls, client_cert_chain, tls_init

from hostkeeper_testkit.loopback import SPIN_CAP, Stop, accept_one, bind_loopback, handshake


@fieldwise_init
struct Peeked(Copyable, Movable):
    """One connection the peek served."""

    var handshook: Bool
    var chain: List[List[UInt8]]
    var sni: String


struct TlsPeek(IoWork):
    """The job: `connections` connections, each handshaken, looked at and closed."""

    var listener: TcpListener
    var tls: ServerTls
    var connections: Int
    var stop: Stop
    var spin_cap: Int
    var peeked: List[Peeked]

    def __init__(
        out self,
        var listener: TcpListener,
        var tls: ServerTls,
        connections: Int,
        stop: Stop,
        spin_cap: Int,
    ):
        self.listener = listener^
        self.tls = tls^
        self.connections = connections
        self.stop = stop.copy()
        self.spin_cap = spin_cap
        self.peeked = List[Peeked]()

    def run(mut self) raises:
        for _ in range(self.connections):
            var accepted = accept_one(self.listener, self.stop, self.spin_cap)
            if not accepted:
                return
            var fd = accepted.value()
            var socket = TcpStream(fd)
            var conn = self.tls.connection()
            conn.bind_fd(fd)
            if not handshake(conn, self.spin_cap):
                self.peeked.append(Peeked(False, List[List[UInt8]](), String()))
                _ = conn^
                _ = socket^
                continue
            var chain = client_cert_chain(conn)
            var sni = String()
            var name = conn.sni_hostname()
            if name:
                sni = name.value()
            self.peeked.append(Peeked(True, chain^, sni^))
            _ = conn.shutdown()
            _ = conn^
            _ = socket^


struct PeekServing(Movable):
    """A peek at work: its port and the ticket of its job."""

    var port: Int
    var _stop: Stop
    var _ticket: Optional[IoTicket[TlsPeek]]

    def __init__(out self, port: Int, stop: Stop, var ticket: IoTicket[TlsPeek]):
        self.port = port
        self._stop = stop.copy()
        self._ticket = ticket^

    def endpoint(self) -> String:
        """`https://localhost:<port>`, which a certificate of `localhost` names."""
        return "https://localhost:" + String(self.port)

    def finish(mut self) raises -> List[Peeked]:
        """Waits for the job to serve every connection, and gives what it saw; once."""
        var ticket = self._ticket.take()
        var server = ticket^.wait()
        return server.peeked.copy()

    def cancel(mut self) raises -> List[Peeked]:
        """Raises the stop flag, waits for the job, and gives what it saw so far; once."""
        self._stop.set()
        return self.finish()


def start_peek(
    mut rt: PerCoreAsyncRuntime[NoopSink],
    cert_pem: String,
    key_pem: String,
    client_ca_path: Optional[String],
    connections: Int,
    spin_cap: Int = SPIN_CAP,
) raises -> PeekServing:
    """Starts a peek presenting `cert_pem` with `key_pem` for `connections` connections; with `client_ca_path`, a
    client may present a certificate chaining to a CA certificate of that file."""
    tls_init()
    var bound = bind_loopback()
    var port = bound.port
    var listener = bound^.into_listener()
    var alpn: List[String] = ["h2"]
    var tls = ServerTls(cert_pem, key_pem, alpn, client_ca_path)
    var stop = Stop()
    var sub = submit_blocking(
        rt.dispatcher(), TlsPeek(listener^, tls^, connections, stop, spin_cap)
    )
    return PeekServing(port, stop, sub.take_ticket())


struct HangUp(IoWork):
    """The job: `connections` connections, each accepted and closed with nothing read or written."""

    var listener: TcpListener
    var connections: Int
    var stop: Stop
    var spin_cap: Int
    var accepted: Int

    def __init__(out self, var listener: TcpListener, connections: Int, stop: Stop, spin_cap: Int):
        self.listener = listener^
        self.connections = connections
        self.stop = stop.copy()
        self.spin_cap = spin_cap
        self.accepted = 0

    def run(mut self) raises:
        for _ in range(self.connections):
            var accepted = accept_one(self.listener, self.stop, self.spin_cap)
            if not accepted:
                return
            var socket = TcpStream(accepted.value())
            self.accepted += 1
            _ = socket^


struct HangUpServing(Movable):
    """A hang-up at work: its port and the ticket of its job."""

    var port: Int
    var _stop: Stop
    var _ticket: Optional[IoTicket[HangUp]]

    def __init__(out self, port: Int, stop: Stop, var ticket: IoTicket[HangUp]):
        self.port = port
        self._stop = stop.copy()
        self._ticket = ticket^

    def endpoint(self) -> String:
        """`https://localhost:<port>`."""
        return "https://localhost:" + String(self.port)

    def finish(mut self) raises -> Int:
        """Waits for the job to take every connection, and gives how many it took; once."""
        var ticket = self._ticket.take()
        var server = ticket^.wait()
        return server.accepted

    def cancel(mut self) raises -> Int:
        """Raises the stop flag, waits for the job, and gives how many connections it took so far; once."""
        self._stop.set()
        return self.finish()


def start_hang_up(
    mut rt: PerCoreAsyncRuntime[NoopSink], connections: Int, spin_cap: Int = SPIN_CAP
) raises -> HangUpServing:
    """Starts a hang-up for `connections` connections on a port of 127.0.0.1 the kernel picks."""
    var bound = bind_loopback()
    var port = bound.port
    var listener = bound^.into_listener()
    var stop = Stop()
    var sub = submit_blocking(rt.dispatcher(), HangUp(listener^, connections, stop, spin_cap))
    return HangUpServing(port, stop, sub.take_ticket())
