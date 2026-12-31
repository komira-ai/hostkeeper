# =============================================================================
# send.mojo -- one HTTPS request.
# =============================================================================
#
# The port of crates/hostkeeper-hk/src/send.rs, on komira's `http_client` in
# place of `ureq`: HTTPS only (the URL is `https://`), the roots it is given
# and no other (a `TlsTrust` of those certificates, never the host's store),
# no redirect followed, no proxy, and a status that is never an error. The
# answer is read up to 256 MiB.
#
# Timeouts: `http_client` dials TCP within its own fixed bound; the TLS
# handshake is given `connect_secs`, at most a day (komira's handshake keeps its
# own budget for a longer one), and the whole request `total_secs`.
# =============================================================================

from std.sys.info import CompilationTarget

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.reactor import BACKEND_EPOLL, BACKEND_KQUEUE, Reactor
from async_rt.runtime.runtime import PerCoreAsyncRuntime
from http_client.body import BytesBody
from http_client.client import (
    HttpClient,
    HttpClientConfig,
    build_get_request,
    build_request_with_body,
)
from http_client.client_tls import ClientTlsConnector, TlsTrust
from http_client.header_map import HeaderMap
from http_client.url import Url
from http_core.codec.types import HttpMethod
from http_core.tls import tls_init
from http_core.transport.kernel_tcp import KernelTcpConnector

from hostkeeper_hk.text import bytes_of, one_line


comptime MAX_ANSWER_BYTES = 256 * 1024 * 1024
"""The most bytes of an answer that are read."""

comptime _RT = PerCoreAsyncRuntime[NoopSink]
comptime MAX_HANDSHAKE_SECS = 86400
"""The longest TLS handshake budget komira's connector takes, a day: a
longer `--timeout-secs` bounds the handshake by a day."""
comptime _SECOND_US = 1_000_000


@fieldwise_init
struct Answer(Copyable, Movable):
    """An answer: its status and its body."""

    var status: Int
    var body: List[UInt8]


@fieldwise_init
struct Request(Copyable, Movable):
    """What a request is: a GET with no body, or a POST of a JSON body; with a
    bearer token (visible ASCII) when `bearer` is not empty."""

    var post: Bool
    var body: String
    var bearer: String

    @staticmethod
    def get(var bearer: String) -> Request:
        """A GET, with a bearer token when `bearer` is not empty."""
        return Request(False, String(), bearer^)

    @staticmethod
    def post_json(var body: String, var bearer: String) -> Request:
        """A POST of `body` as `application/json`, with a bearer token."""
        return Request(True, body^, bearer^)


def _reactor() raises -> Reactor[NoopSink]:
    comptime if CompilationTarget.is_linux():
        return Reactor[NoopSink](NoopSink(_placeholder=UInt8(0)), BACKEND_EPOLL)
    return Reactor[NoopSink](NoopSink(_placeholder=UInt8(0)), BACKEND_KQUEUE)


def send(
    url: String,
    request: Request,
    roots: Optional[String],
    connect_secs: Int,
    total_secs: Int,
) raises -> Answer:
    """Sends `request` to `url`, trusting the PEM certificates of `roots`
    alone, or komira's bundled public roots when `roots` is `None`. The error
    is a line saying why there is no answer."""
    if roots and "-----BEGIN CERTIFICATE-----" not in roots.value():
        raise Error("no certificate to trust")
    try:
        tls_init()
        var trust = TlsTrust(pem=roots.value().copy()) if roots else TlsTrust.bundled()
        var connector = ClientTlsConnector[KernelTcpConnector](
            KernelTcpConnector.new(), trust^
        )
        connector.set_handshake_deadline_us(
            Int64(min(connect_secs, MAX_HANDSHAKE_SECS) * _SECOND_US)
        )
        var config = HttpClientConfig.defaults()
        config.request_timeout_us = total_secs * _SECOND_US
        config.max_response_body_bytes = MAX_ANSWER_BYTES
        var client = HttpClient[ClientTlsConnector[KernelTcpConnector]](
            config=config, connector=connector^
        )
        var headers = HeaderMap()
        if request.bearer.byte_length() > 0:
            headers.insert("Authorization", "Bearer " + request.bearer)
        var reactor = _reactor()
        if request.post:
            headers.insert("Content-Type", "application/json")
            var req = build_request_with_body[BytesBody](
                HttpMethod.post(),
                Url.parse(url),
                headers^,
                BytesBody.from_bytes(bytes_of(request.body)),
            )
            var resp = client.send_buffered[_RT](req^, reactor)
            return Answer(Int(resp.status), resp.body.take_bytes())
        var req = build_get_request(Url.parse(url), headers^)
        var resp = client.send_buffered[_RT](req^, reactor)
        return Answer(Int(resp.status), resp.body.take_bytes())
    except e:
        raise Error(one_line(String(e)))
