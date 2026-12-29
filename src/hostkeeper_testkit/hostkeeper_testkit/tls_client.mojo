# =============================================================================
# tls_client.mojo -- the HTTPS client the testkit's own tests dial its stand-in
# servers with.
# =============================================================================
#
# komira's `HttpClient` over its `ClientTlsConnector`: the classes hostkeeper's own code dials with, trusting exactly
# the PEM it is given and, with an identity, presenting the certificate and key files it names, which the connector
# reads again before each request. A server that answers without `Connection: close` may be dialled again over the same
# connection or over a new one, so a test that counts connections makes a new `TlsClient` per request, or has its
# server say `connection: close`.
# =============================================================================

from std.sys.info import CompilationTarget

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.reactor import BACKEND_EPOLL, BACKEND_KQUEUE, Reactor
from async_rt.runtime.runtime import PerCoreAsyncRuntime
from http_client.body import BytesBody
from http_client.client import HttpClient, build_get_request, build_request_with_body
from http_client.client_tls import ClientIdentity, ClientTlsConnector, TlsTrust
from http_client.header_map import HeaderMap
from http_client.url import Url
from http_core.codec.types import HttpMethod
from http_core.tls import tls_init
from http_core.transport.kernel_tcp import KernelTcpConnector

comptime _RT = PerCoreAsyncRuntime[NoopSink]


@fieldwise_init
struct Answer(Copyable, Movable):
    """What a request got back: the status and the body."""

    var status: Int
    var body: String


def _reactor() raises -> Reactor[NoopSink]:
    comptime if CompilationTarget.is_linux():
        return Reactor[NoopSink](NoopSink(_placeholder=UInt8(0)), BACKEND_EPOLL)
    return Reactor[NoopSink](NoopSink(_placeholder=UInt8(0)), BACKEND_KQUEUE)


def _text(bytes: List[UInt8]) -> String:
    var out = String()
    for i in range(len(bytes)):
        out += chr(Int(bytes[i]))
    return out^


struct TlsClient(Movable):
    """A client that trusts the certificates of one PEM text and nobody else."""

    var _client: HttpClient[ClientTlsConnector[KernelTcpConnector]]

    def __init__(
        out self, trust_pem: String, identity: Optional[ClientIdentity] = None, alpn_h2: Bool = False
    ) raises:
        """A client trusting `trust_pem`; with `identity`, it presents that certificate and key (read again before each
        request), which raises when the files cannot be read or do not go together. With `alpn_h2` it offers h2."""
        tls_init()
        var connector = ClientTlsConnector[KernelTcpConnector](
            KernelTcpConnector.new(), TlsTrust(pem=trust_pem.copy()), identity.copy(), alpn_h2
        )
        self._client = HttpClient[ClientTlsConnector[KernelTcpConnector]].with_defaults(connector^)

    def get(mut self, url: String) raises -> Answer:
        """A GET of `url`."""
        var reactor = _reactor()
        var req = build_get_request(Url.parse(url), HeaderMap())
        var resp = self._client.send_buffered[_RT](req^, reactor)
        return Answer(Int(resp.status), _text(resp.body.take_bytes()))

    def post(mut self, url: String, body: String) raises -> Answer:
        """A POST of the JSON `body` to `url`."""
        var reactor = _reactor()
        var headers = HeaderMap()
        headers.insert("Content-Type", "application/json")
        var bytes = List[UInt8]()
        var src = body.as_bytes()
        for i in range(len(src)):
            bytes.append(src[i])
        var req = build_request_with_body[BytesBody](
            HttpMethod.post(), Url.parse(url), headers^, BytesBody.from_bytes(bytes^)
        )
        var resp = self._client.send_buffered[_RT](req^, reactor)
        return Answer(Int(resp.status), _text(resp.body.take_bytes()))
