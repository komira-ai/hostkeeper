# =============================================================================
# listen.mojo -- a listener: the accept, the PROXY header, the TLS handshake, and the requests of a connection fed to a handler.
# =============================================================================
#
# The port of the connection half of crates/hostkeeper-coordinator/src/listen.rs, over HTTP/1.1. `Listener.serve_one` takes the connection that waits (none:
# false, at once), counts it open, reads the PROXY header from the raw socket when its peer is one of the proxies the listener trusts, drives the TLS handshake
# (one deadline of `CLIENT_PATIENCE` for the header and the handshake together), reads the leaf of the client's certificate (a listener that requires one closes
# a connection that gave none) and hands every request of the connection to the `Handler` through `serve_upgrading` until the stream ends, a request is refused, an
# answer says `connection: close` or an answer is a `101` with an `Upgrade` (the connection then goes to `Handler.upgraded`). The caller loops `while not graceful.is_stopped(): listener.serve_one()` on its lane and sleeps nowhere. Before each accept
# the listener swaps the pair its `TlsSource` applied into its `ServerTls` (a renewed certificate is served to the next connection; an open one keeps its own).
#
# Differences from the Rust, stated:
#   * HTTP/1.1 only. komira's `HttpServer` hands an HTTP request over TLS to no dispatcher and a gRPC method no peer (the design page, "What step H11 settled", gaps G1 to G7), so a connection
#     that negotiates `h2` is closed, the gRPC dispatch functions are tested by calling them, and the h2 rules (16 streams, the age of a connection, a held
#     `WaitConverged`) are not ported; `MAX_STREAMS` is named and unused.
#   * One connection is served at a time by the thread that calls `serve_one`; the cap `ListenerConfig.max_connections`, the lanes that serve several and the
#     drain delay are step H14's.
#   * An answer of `101` carrying an `Upgrade` ends the connection's requests: the listener writes it and hands the connection (a `PollStream`, the TLS stream
#     with its reads and writes that never wait) and the bytes it read past the request to `Handler.upgraded`, which returns when the stream is over; the
#     connection is counted open until then, as the Rust's `Hold` keeps the slot, and it has no write deadline (`Patience.release`).
#   * The patience is komira's monotonic clock read by the accept (the Rust reads tokio's), so a test never waits on it: the cases of the tests end by the peer's
#     own act (a refusal, a close), and the rule of the write is `Deadline` over a manual clock in test_deadline.
# =============================================================================

from async_rt.runtime.tcp_stream import TcpListener
from clock import MonotonicClock
from http_core.tls import ServerTls, TlsConnection
from log import ArgStr, Field, debug, warn
from net.dns import SockAddr

from hostkeeper_coordinator_api.accept import (
    Accepted,
    ByteStream,
    FdBytes,
    TlsStream,
    accept_tcp,
    handshake_tls,
    peer_of,
)
from hostkeeper_coordinator_api.graceful import Graceful
from hostkeeper_coordinator_api.proxy_protocol import Proxies, ProxyRefused, address_text, read_header
from hostkeeper_coordinator_api.serve_http import ReadRefused, read_request_buffered, write_response
from hostkeeper_coordinator_api.tls_source import TlsSource
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Handler, Header, Peer, Surface, Upgrade

comptime CLIENT_PATIENCE: UInt64 = 10_000_000_000
"""How long a client has to send its PROXY header and finish its handshake, and to send the next byte of a request, and how long a response may wait unread:
10 seconds, in nanoseconds of komira's monotonic clock."""

comptime MAX_STREAMS: Int = 16
"""The streams of an HTTP/2 connection the Rust allows at once; named and unused here (the listener speaks HTTP/1.1)."""

comptime MAX_CONNECTIONS: Int = 1024
"""The connections a listener of the Rust serves at once; the cap is step H14's."""

comptime _MODULE = "hostkeeper_coordinator_api.listen"


struct ListenError(Copyable, Equatable, Movable, Writable):
    """The listening socket is broken: nothing more will be accepted."""

    var message: String

    def __init__(out self, message: String):
        self.message = message.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


struct ListenerConfig(Copyable, Movable):
    """What a listener is, beyond its sockets: which listener it is, whether it requires a client certificate, which proxies it reads a header from."""

    var surface: Surface
    """The surface its requests are handed to the handler on."""
    var require_client_cert: Bool
    """Whether a connection that presents no client certificate is closed (the heartbeat listener of a coordinator without enrollment)."""
    var proxies: Proxies
    """The proxies whose connections start with a PROXY protocol header; none for a listener that reads none."""
    var max_connections: Int
    """The most connections served at once (step H14's lanes enforce it; this listener serves one)."""

    def __init__(out self, surface: Surface, require_client_cert: Bool, var proxies: Proxies, max_connections: Int):
        self.surface = surface
        self.require_client_cert = require_client_cert
        self.proxies = proxies^
        self.max_connections = max_connections


def _refusal_answer(refused: ReadRefused) -> List[UInt8]:
    """The bytes of the answer to a request that was refused: its status and `{"error":"<code>"}`, and the end of the connection."""
    var answer = ApiResponse.json(refused.status, '{"error":"' + refused.code + '"}')
    answer.headers.append(Header("connection", "close"))
    return write_response(answer)


def _says_close(value: Optional[String]) -> Bool:
    return Bool(value) and value.value().lower() == "close"


struct Served(Movable):
    """How a connection was served: the requests answered and, when the last answer was a `101`, the upgrade it carried, the bytes read past
    its request and whether the answer could be written."""

    var answered: Int
    var upgrade: Optional[Upgrade]
    var ahead: List[UInt8]
    var written: Bool

    def __init__(out self, answered: Int, var upgrade: Optional[Upgrade], var ahead: List[UInt8], written: Bool):
        self.answered = answered
        self.upgrade = upgrade^
        self.ahead = ahead^
        self.written = written


def serve_connection[H: Handler, S: ByteStream](mut handler: H, mut stream: S, peer: Peer, surface: Surface) -> Int:
    """`serve_upgrading`, for a caller that hands no connection over: how many requests were answered."""
    return serve_upgrading(handler, stream, peer, surface).answered


def serve_upgrading[H: Handler, S: ByteStream](mut handler: H, mut stream: S, peer: Peer, surface: Surface) -> Served:
    """Reads requests from `stream` and hands each to `handler` with `peer` and `surface`, writing its answer, until the stream ends or fails, a request is
    refused (answered with its status and `{"error":"<code>"}`, then the connection is closed: its framing is lost), or an answer or a request says
    `connection: close`. The answer of an upgrade (`101` with its `Upgrade`) ends the loop too: it is written, and the caller is given the upgrade and the
    bytes already read past the request, to hand the connection over. Whether the peer presented the client certificate a listener requires is the caller's
    to check."""
    var answered = 0
    var pending = List[UInt8]()
    while True:
        var request = Optional[ApiRequest]()
        var refused = Optional[ReadRefused]()
        try:
            request = Optional[ApiRequest](read_request_buffered(stream, pending, surface, peer.copy()))
        except e:
            refused = Optional[ReadRefused](e.copy())
        if refused:
            if refused.value().status != 0:
                var refusal = _refusal_answer(refused.value())
                try:
                    stream.write_all(Span(refusal))
                except:
                    pass
            break
        var close = _says_close(request.value().header("connection"))
        var response = handler.handle(request.take())
        close = close or _says_close(response.header("connection"))
        var bytes = write_response(response)
        var written = True
        try:
            stream.write_all(Span(bytes))
        except:
            written = False
        if response.upgrade:
            if written:
                answered += 1
            return Served(answered, response.upgrade.copy(), pending^, written)
        if not written:
            break
        answered += 1
        if close:
            break
    return Served(answered, Optional[Upgrade](), List[UInt8](), True)


struct Listener[H: Handler & Deinitable](Movable):
    """One listening socket with its TLS, its handler and the count of the connections it serves."""

    var server: ServerTls
    var listener: TcpListener
    var config: ListenerConfig
    var handler: Self.H
    var graceful: Graceful
    var source: Optional[TlsSource]
    """The files the TLS pair comes from, when it is renewed: the pair a look applied is swapped into `server` before the next accept."""

    def __init__(
        out self,
        var server: ServerTls,
        var listener: TcpListener,
        var config: ListenerConfig,
        var handler: Self.H,
        var graceful: Graceful,
        var source: Optional[TlsSource],
    ):
        self.server = server^
        self.listener = listener^
        self.config = config^
        self.handler = handler^
        self.graceful = graceful^
        self.source = source^

    def serve_one(mut self) raises ListenError -> Bool:
        """Serves the connection that waits, to its end: true. Nobody waiting: false, at once. A connection that is refused or fails is dealt with and is a
        true as well; what raises is a listening socket that is broken."""
        self._swap_pending()
        var accepted = Optional[Accepted]()
        try:
            accepted = accept_tcp(self.listener)
        except e:
            raise ListenError(String(e))
        if not accepted:
            return False
        var connection = accepted.take()
        var open = self.graceful.open()
        self._serve(connection)
        _ = connection^
        _ = open^
        return True

    def _swap_pending(mut self):
        """Swaps the pair the source applied into the TLS of the listener, for the connections made after."""
        if not self.source:
            return
        var pending = self.source.value().take_pending()
        if not pending:
            return
        try:
            self.server.swap(pending.value().cert_pem, pending.value().key_pem)
        except e:
            warn["the renewed TLS files could not be served; the previous ones stay", _MODULE](Field("error", ArgStr(String(e))))

    def _connect(self, fd: Int32) raises -> TlsConnection:
        var conn = self.server.connection()
        conn.bind_fd(fd)
        return conn^

    def _serve(mut self, mut connection: Accepted):
        """One accepted connection, from its PROXY header to its end."""
        var clock = MonotonicClock()
        var deadline = clock.now_ns() + CLIENT_PATIENCE
        var remote = connection.remote.copy()
        if self.config.proxies.trusts(remote):
            var bytes = FdBytes(connection.fd, deadline)
            var named = Optional[SockAddr]()
            var refused = Optional[ProxyRefused]()
            try:
                named = read_header(bytes)
            except e:
                refused = Optional[ProxyRefused](e.copy())
            if refused:
                warn["a connection from a trusted proxy was refused", _MODULE](
                    Field("why", ArgStr(refused.value().message())), Field("proxy", ArgStr(address_text(remote.value())))
                )
                return
            remote = named^
        var text = String()
        if remote:
            text = address_text(remote.value())
        var started = Optional[TlsConnection]()
        try:
            started = Optional[TlsConnection](self._connect(connection.fd))
        except e:
            warn["a TLS connection could not be made", _MODULE](Field("error", ArgStr(String(e))))
            return
        var conn = started.take()
        if not handshake_tls(conn, deadline):
            debug["a TLS handshake failed or did not finish in time", _MODULE](Field("remote", ArgStr(text)))
            return
        var peer = Peer()
        try:
            peer = peer_of(conn)
        except e:
            warn["the client's certificate could not be read", _MODULE](Field("error", ArgStr(String(e))))
            return
        if self.config.require_client_cert and not peer.der:
            return
        if remote:
            peer.address = Optional[String](text.copy())
        var stream = TlsStream(conn^, CLIENT_PATIENCE)
        var protocol = stream.protocol()
        if protocol and protocol.value() == "h2":
            warn["a client negotiated HTTP/2, which this listener does not speak; the connection is closed", _MODULE](Field("remote", ArgStr(text)))
            stream.shutdown()
            return
        var served = serve_upgrading(self.handler, stream, peer, self.config.surface)
        if served.upgrade:
            # The connection is the upgraded stream's from here: it closes it, and the listener counts it open until it does.
            self.handler.upgraded(stream^, served.upgrade.value(), served.ahead.copy(), served.written)
            return
        stream.shutdown()
        _ = stream^
