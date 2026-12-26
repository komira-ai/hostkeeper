# =============================================================================
# testing.mojo -- what the tests of `hk` share.
# =============================================================================
#
# The port of the rig of crates/hostkeeper-hk/tests/cli/rig.rs that the
# gateway calls need, kept in the package as the Mojo hello keeps its fakes
# (examples/hello/mojo/hello/fakes.mojo):
#
#   * `StandIn`: a stand-in coordinator, an HTTPS server on 127.0.0.1 at a
#     port the kernel picks, on an I/O lane thread. It serves one connection
#     per scripted `Reply`, in order: the TLS handshake with the certificate
#     and key it is given, one HTTP/1.1 request read whole (its head, and the
#     body its Content-Length gives), recorded as a `Seen`, then the reply's
#     answer, or no answer at all for a reply that hangs up. A handshake the
#     client refuses is recorded as an empty `Seen`.
#   * `run_in`: one run of `hk` against a `World` whose streams are files of
#     a directory the test gives, and what it printed and exited with.
#
# Every wait of the server spins on a non-blocking call a bounded number of
# times, so a client that never comes ends its job with an error instead of a
# hang. Nothing here reads a clock.
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.reactor import BACKEND_MOCK
from async_rt.reactor.socket_setup import inet_loopback_be
from async_rt.runtime.io_lane import IoTicket, IoWork, submit_blocking
from async_rt.runtime.runtime import PLACEMENT_FIXED, PerCoreAsyncRuntime
from async_rt.runtime.tcp_stream import TcpListener, TcpStream
from http_core.tls import (
    ServerTls,
    TLS_OUTCOME_BLOCKED_ON_READ,
    TLS_OUTCOME_BLOCKED_ON_WRITE,
    TLS_OUTCOME_DONE,
    TlsConnection,
    tls_init,
)
from libc.at_calls import OpenFlags, at_cwd, openat

from hostkeeper_hk.command import Command
from hostkeeper_hk.dispatch import run
from hostkeeper_hk.text import find_bytes, slice_text, text_of, trim
from hostkeeper_hk.world import World


comptime _SPIN_CAP = 1 << 26


@fieldwise_init
struct Reply(Copyable, Movable):
    """What the stand-in answers one request with: `status` and `body`, or,
    when `hang_up`, nothing (it closes the connection)."""

    var status: Int
    var body: String
    var hang_up: Bool

    @staticmethod
    def answer(status: Int, var body: String) -> Reply:
        """An answer of `status` with `body`."""
        return Reply(status, body^, False)

    @staticmethod
    def no_answer() -> Reply:
        """A reply that is no answer: the server hangs up."""
        return Reply(0, String(), True)


@fieldwise_init
struct Seen(Copyable, Movable):
    """One request the stand-in read: its head (the request line and the
    headers, as sent) and its body."""

    var head: String
    var body: String

    def request_line(self) -> String:
        """The first line: `POST /path HTTP/1.1`."""
        var end = find_bytes(self.head.as_bytes(), "\r\n")
        return slice_text(self.head, 0, end)

    def header(self, name: String) -> String:
        """The value of the header `name` (compared without case), or an
        empty string."""
        var lines = self.head.split("\r\n")
        var want = name.lower()
        for i in range(1, len(lines)):
            var line = String(lines[i])
            var colon = find_bytes(line.as_bytes(), ":")
            if colon > 0 and slice_text(line, 0, colon).lower() == want:
                return trim(slice_text(line, colon + 1, line.byte_length()))
        return String()


def _accept(listener: TcpListener) raises -> Int32:
    for _ in range(_SPIN_CAP):
        var r = listener.try_accept()
        if r.is_ready():
            return Int32(r.value())
        if r.is_error():
            raise Error("stand-in: accept failed, errno " + String(r.value()))
    raise Error("stand-in: no client connected")


def _handshake(mut conn: TlsConnection) -> Bool:
    for _ in range(_SPIN_CAP):
        var outcome = conn.handshake()
        if outcome == TLS_OUTCOME_DONE:
            return True
        if (
            outcome != TLS_OUTCOME_BLOCKED_ON_READ
            and outcome != TLS_OUTCOME_BLOCKED_ON_WRITE
        ):
            return False
    return False


def _content_length(head: String) -> Int:
    """The Content-Length of a request head; 0 when it has none."""
    var seen = Seen(head, String())
    var text = seen.header("content-length")
    var n = 0
    for b in text.as_bytes():
        n = n * 10 + (Int(b) - ord("0"))
    return n


def _read_request(mut conn: TlsConnection) raises -> Seen:
    """One request: its head, and the body its Content-Length gives."""
    var got = List[UInt8]()
    var head_end = -1
    var want = -1
    for _ in range(_SPIN_CAP):
        if head_end < 0:
            head_end = find_bytes(Span(got), "\r\n\r\n")
            if head_end >= 0:
                want = head_end + 4 + _content_length(
                    text_of(Span(got)[0:head_end])
                )
        if want >= 0 and len(got) >= want:
            return Seen(
                text_of(Span(got)[0:head_end]),
                text_of(Span(got)[head_end + 4 : want]),
            )
        var buf = List[UInt8](capacity=4096)
        var r = conn.recv(buf, 4096)
        if r[0] == TLS_OUTCOME_DONE:
            if r[1] == 0:
                raise Error("stand-in: the client closed before its request")
            for i in range(r[1]):
                got.append(buf[i])
        elif r[0] != TLS_OUTCOME_BLOCKED_ON_READ:
            raise Error("stand-in: the request could not be read")
    raise Error("stand-in: the request never ended")


def _send_all(mut conn: TlsConnection, text: String) raises:
    var data = text.as_bytes()
    var sent = 0
    for _ in range(_SPIN_CAP):
        if sent == len(data):
            return
        var r = conn.send(data[sent:])
        if r[0] == TLS_OUTCOME_DONE:
            sent += r[1]
        elif r[0] != TLS_OUTCOME_BLOCKED_ON_WRITE:
            raise Error("stand-in: the answer could not be sent")
    raise Error("stand-in: the answer was never sent")


struct StandIn(IoWork):
    """The stand-in coordinator: one connection per reply, in order."""

    var listener: TcpListener
    var tls: ServerTls
    var replies: List[Reply]
    var seen: List[Seen]

    def __init__(
        out self, var listener: TcpListener, var tls: ServerTls, var replies: List[Reply]
    ):
        self.listener = listener^
        self.tls = tls^
        self.replies = replies^
        self.seen = List[Seen]()

    def run(mut self) raises:
        for i in range(len(self.replies)):
            var fd = _accept(self.listener)
            var socket = TcpStream(fd)
            var conn = self.tls.connection()
            conn.bind_fd(fd)
            if not _handshake(conn):
                # A client that refused the certificate: no request.
                self.seen.append(Seen(String(), String()))
                _ = conn^
                _ = socket^
                continue
            self.seen.append(_read_request(conn))
            ref reply = self.replies[i]
            if not reply.hang_up:
                _send_all(
                    conn,
                    "HTTP/1.1 "
                    + String(reply.status)
                    + " Stand-in\r\nContent-Type: application/json\r\nContent-Length: "
                    + String(reply.body.byte_length())
                    + "\r\nConnection: close\r\n\r\n"
                    + reply.body,
                )
                _ = conn.shutdown()
            _ = conn^
            _ = socket^


def _noop_sink_factory() -> NoopSink:
    return NoopSink(_placeholder=UInt8(0))


def lane() raises -> PerCoreAsyncRuntime[NoopSink]:
    """The runtime whose I/O lane the stand-in runs on; `shutdown` it at the
    end of the test."""
    var rt = PerCoreAsyncRuntime[NoopSink](placement=PLACEMENT_FIXED)
    rt.attach_workers(1, _noop_sink_factory, BACKEND_MOCK)
    rt.attach_io_workers(1, _noop_sink_factory, BACKEND_MOCK)
    rt.start()
    return rt^


struct Serving(Movable):
    """A stand-in at work: its port, and the ticket of its job."""

    var port: Int
    var ticket: Optional[IoTicket[StandIn]]

    def __init__(out self, port: Int, var ticket: IoTicket[StandIn]):
        self.port = port
        self.ticket = ticket^

    def endpoint(self) -> String:
        """`https://localhost:<port>`, which the test certificate names."""
        return "https://localhost:" + String(self.port)

    def finish(mut self) raises -> List[Seen]:
        """Waits for the stand-in's job, and what it read; once."""
        var ticket = self.ticket.take()
        var server = ticket^.wait()
        return server.seen.copy()


def serve(
    mut rt: PerCoreAsyncRuntime[NoopSink],
    cert_pem: String,
    key_pem: String,
    var replies: List[Reply],
) raises -> Serving:
    """Starts a stand-in presenting `cert_pem` with `key_pem`, answering one
    connection per reply."""
    tls_init()
    var listener = TcpListener.bind(inet_loopback_be(), UInt16(0), Int32(8))
    var port = Int(listener.local_port())
    var alpn: List[String] = ["http/1.1"]
    var tls = ServerTls(cert_pem, key_pem, alpn)
    var sub = submit_blocking(rt.dispatcher(), StandIn(listener^, tls^, replies^))
    return Serving(port, sub.take_ticket())


def closed_port() raises -> Int:
    """A port of 127.0.0.1 nothing listens on: one the kernel gave a listener
    that is closed again."""
    var listener = TcpListener.bind(inet_loopback_be(), UInt16(0), Int32(1))
    var port = Int(listener.local_port())
    _ = listener^
    return port


@fieldwise_init
struct Ran(Copyable, Movable):
    """What one run printed and exited with."""

    var code: Int
    var stdout: String
    var stderr: String


def _read(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def run_in(
    dir: String,
    table: List[Command],
    stamp: String,
    args: List[String],
    stdin: String = "",
    home: String = "",
    uid: UInt32 = 0,
    oidc_url: String = "",
    oidc_token: String = "",
    web_trust: String = "",
) raises -> Ran:
    """Runs `hk` with `args` in a world of the files `stdin`, `stdout` and
    `stderr` of the existing directory `dir`, `stdin` holding `stdin`."""
    var stdin_path = dir + "/stdin"
    with open(stdin_path, "w") as f:
        f.write(stdin)
    var flags = OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE
    var out = openat(at_cwd(), dir + "/stdout", flags)
    var err = openat(at_cwd(), dir + "/stderr", flags)
    var world = World(
        table.copy(),
        stamp,
        stdin_path,
        out.raw(),
        err.raw(),
        home,
        uid,
        oidc_url,
        oidc_token,
        web_trust,
    )
    var code = run(world, args)
    _ = out^
    _ = err^
    return Ran(code, _read(dir + "/stdout"), _read(dir + "/stderr"))
