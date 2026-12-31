# =============================================================================
# json_stand_in.mojo -- a stand-in coordinator for the JSON heartbeat route:
# an HTTPS server on 127.0.0.1 that asks its clients for a certificate.
# =============================================================================
#
# The port of crates/hostkeeper-link/tests/heartbeat/tls.rs (`Request`, `Close`, `serve`, `http`) on the structure of
# hostkeeper_hk's testing module `StandIn`: an I/O lane thread serves one connection per scripted reply, in order: the TLS
# handshake with the identity it is given, one HTTP/1.1 request read whole (its head, and the body its Content-Length
# gives), recorded as a `JsonSeen` with the client's certificate chain and the name the client sent in SNI, then the
# reply, then the close the reply names.
#
# With a `client_ca_file` the client's certificate is OPTIONAL under komira's TLS (s2n asks, and a client may give none):
# a client with no certificate is served and recorded with an empty chain, and one whose certificate does not chain to
# the CA fails the handshake and is recorded as not having shaken hands. A test that wants mutual TLS asserts the chain
# is not empty, or scripts a refusing reply.
#
# A connection whose handshake fails still uses up its reply, so the number of connections the server serves is exact.
# Nothing here reads a clock: a server nobody calls ends at its spin cap, or when the test cancels it.
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.io_lane import IoTicket, IoWork, submit_blocking
from async_rt.runtime.runtime import PerCoreAsyncRuntime
from async_rt.runtime.tcp_stream import TcpListener, TcpStream
from http_core.tls import ServerTls, client_cert_chain, tls_init
from libc.fd_write_all import write_all_fd

from hostkeeper_testkit.loopback import (
    RawRequest,
    SPIN_CAP,
    Stop,
    accept_one,
    bind_loopback,
    handshake,
    read_request,
    send_all,
)
from hostkeeper_testkit.tls_pki import ServerIdentity

comptime CLOSE_NOTIFY: Int = 0
"""End the connection with the TLS close (close_notify), then close it."""

comptime CLOSE_DROP: Int = 1
"""End the connection by closing the socket, with no TLS close."""

comptime CLOSE_GARBAGE: Int = 2
"""End the connection by writing a record the client cannot open under the TLS, then closing the socket."""

comptime GARBAGE_TEXT = "not a record the client can open"
"""The 32 bytes `CLOSE_GARBAGE` writes after a TLS application-data header that announces 32 bytes."""


def garbage_record() -> List[UInt8]:
    """What `CLOSE_GARBAGE` writes: the header of a TLS application-data record of 32 bytes, and 32 bytes that are no
    record."""
    var out: List[UInt8] = [0x17, 0x03, 0x03, 0x00, 0x20]
    var words = String(GARBAGE_TEXT)
    var text = words.as_bytes()
    for i in range(len(text)):
        out.append(text[i])
    return out^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var src = text.as_bytes()
    for i in range(len(src)):
        out.append(src[i])
    return out^


@fieldwise_init
struct JsonReply(Copyable, Movable):
    """What the stand-in answers one connection with: the bytes it writes after it read the request, and how it ends
    the connection; or, with `hang_up`, nothing (it reads the request and closes)."""

    var bytes: List[UInt8]
    var close: Int
    var hang_up: Bool

    @staticmethod
    def http(status: Int, body: String, close: Int = CLOSE_NOTIFY) -> JsonReply:
        """An HTTP/1.1 answer of `status` with the JSON `body` and its length."""
        var text = (
            "HTTP/1.1 "
            + String(status)
            + " X\r\ncontent-type: application/json\r\ncontent-length: "
            + String(body.byte_length())
            + "\r\n\r\n"
            + body
        )
        return JsonReply(_bytes(text), close, False)

    @staticmethod
    def raw(var bytes: List[UInt8], close: Int = CLOSE_NOTIFY) -> JsonReply:
        """These bytes, exactly."""
        return JsonReply(bytes^, close, False)

    @staticmethod
    def no_answer() -> JsonReply:
        """No answer: the stand-in reads the request and closes the connection."""
        return JsonReply(List[UInt8](), CLOSE_DROP, True)


@fieldwise_init
struct JsonSeen(Copyable, Movable):
    """One connection the stand-in served: the request it read, the chain of certificates the client presented (leaf
    first, DER), and the name the client sent in SNI. A handshake the client refused, or that failed, is recorded with
    `handshook` false and nothing else."""

    var handshook: Bool
    var head: List[UInt8]
    var body: List[UInt8]
    var client_chain: List[List[UInt8]]
    var sni: String

    @staticmethod
    def unshaken() -> JsonSeen:
        """A connection whose handshake did not complete."""
        return JsonSeen(False, List[UInt8](), List[UInt8](), List[List[UInt8]](), String())

    def _request(self) -> RawRequest:
        return RawRequest(self.head.copy(), self.body.copy())

    def request_line(self) -> String:
        """The first line: `POST /path HTTP/1.1`."""
        return self._request().request_line()

    def header(self, name: String) -> String:
        """The value of the request header `name` (compared without case), or an empty string."""
        return self._request().header(name)

    def head_text(self) -> String:
        """The request line and headers, as text."""
        return self._request().head_text()

    def peer_leaf(self) -> List[UInt8]:
        """The client's own certificate, DER; empty when it presented none."""
        if len(self.client_chain) == 0:
            return List[UInt8]()
        return self.client_chain[0].copy()


struct JsonStandIn(IoWork):
    """The stand-in coordinator's job: one connection per reply, in order."""

    var listener: TcpListener
    var tls: ServerTls
    var replies: List[JsonReply]
    var stop: Stop
    var spin_cap: Int
    var seen: List[JsonSeen]

    def __init__(
        out self,
        var listener: TcpListener,
        var tls: ServerTls,
        var replies: List[JsonReply],
        stop: Stop,
        spin_cap: Int,
    ):
        self.listener = listener^
        self.tls = tls^
        self.replies = replies^
        self.stop = stop.copy()
        self.spin_cap = spin_cap
        self.seen = List[JsonSeen]()

    def run(mut self) raises:
        for i in range(len(self.replies)):
            var accepted = accept_one(self.listener, self.stop, self.spin_cap)
            if not accepted:
                return
            var fd = accepted.value()
            var socket = TcpStream(fd)
            var conn = self.tls.connection()
            conn.bind_fd(fd)
            if not handshake(conn, self.spin_cap):
                self.seen.append(JsonSeen.unshaken())
                _ = conn^
                _ = socket^
                continue
            var chain = client_cert_chain(conn)
            var sni = String()
            var name = conn.sni_hostname()
            if name:
                sni = name.value()
            var request = read_request(conn, self.spin_cap)
            self.seen.append(JsonSeen(True, request.head.copy(), request.body.copy(), chain^, sni^))
            ref reply = self.replies[i]
            if not reply.hang_up:
                send_all(conn, Span(reply.bytes), self.spin_cap)
                if reply.close == CLOSE_NOTIFY:
                    _ = conn.shutdown()
                elif reply.close == CLOSE_GARBAGE:
                    var garbage = garbage_record()
                    _ = write_all_fd(
                        fd,
                        Span(garbage),
                        "stand-in: the reply bytes could not be written under the TLS",
                    )
            _ = conn^
            _ = socket^


struct JsonServing(Movable):
    """A JSON stand-in at work: its port, its stop flag and the ticket of its job."""

    var port: Int
    var _stop: Stop
    var _ticket: Optional[IoTicket[JsonStandIn]]

    def __init__(out self, port: Int, stop: Stop, var ticket: IoTicket[JsonStandIn]):
        self.port = port
        self._stop = stop.copy()
        self._ticket = ticket^

    def endpoint(self) -> String:
        """`https://localhost:<port>`, which a certificate of `localhost` names."""
        return "https://localhost:" + String(self.port)

    def finish(mut self) raises -> List[JsonSeen]:
        """Waits for the job to serve every scripted connection, and gives what it read; once."""
        var ticket = self._ticket.take()
        var server = ticket^.wait()
        return server.seen.copy()

    def cancel(mut self) raises -> List[JsonSeen]:
        """Raises the stop flag, waits for the job, and gives what it served so far; once. For a stand-in a client was
        never to dial."""
        self._stop.set()
        return self.finish()


def serve_json(
    mut rt: PerCoreAsyncRuntime[NoopSink],
    identity: ServerIdentity,
    client_ca_file: Optional[String],
    var replies: List[JsonReply],
    spin_cap: Int = SPIN_CAP,
) raises -> JsonServing:
    """Starts a stand-in presenting `identity`, answering one connection per reply. With `client_ca_file`, a client may
    present a certificate chaining to the CA certificates of that file, which the stand-in records."""
    tls_init()
    var bound = bind_loopback()
    var port = bound.port
    var listener = bound^.into_listener()
    var alpn: List[String] = ["http/1.1"]
    var tls = ServerTls(identity.cert_pem, identity.key_pem, alpn, client_ca_file)
    var stop = Stop()
    var sub = submit_blocking(
        rt.dispatcher(), JsonStandIn(listener^, tls^, replies^, stop, spin_cap)
    )
    return JsonServing(port, stop, sub.take_ticket())
