# =============================================================================
# tls_getter.mojo -- the production `DocumentGetter`: one HTTPS GET over komira's `http_client`.
# =============================================================================
#
# The port of the networking half of `HttpsKeys` of crates/hostkeeper-oidc/src/https.rs (tokio, hyper and rustls there).
# One request is one connection (komira's `HttpClient` over `ClientTlsConnector`, which trusts komira's bundled public
# roots (`Roots.system()`) or the certificates of one given PEM file (`Roots.given`), and the host's own trust store is
# never read), no redirect is followed (a 3xx is a status that is not a success), `Connection: close` and `User-Agent:
# hostkeeper-oidc` are sent, and a body over `MAX_DOCUMENT_BYTES` is `length limit exceeded`, as the Rust `Limited` body
# said. The call blocks its thread: the client is driven on a reactor of its own.
#
# `timeout_secs` is `HttpClientConfig.request_timeout_us`: komira's client bounds the request from its sending to its
# response head, where the Rust `tokio::time::timeout` bounded the whole fetch (the connection and handshake and the
# body too). A request that exceeds it is `FetchCause.TIMED_OUT`, which `HttpsKeys` turns into `FetchError.TIMED_OUT`.
# =============================================================================

from std.sys.info import CompilationTarget

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.reactor import BACKEND_EPOLL, BACKEND_KQUEUE, Reactor
from async_rt.runtime.runtime import PerCoreAsyncRuntime
from http_client.client import HttpClient, HttpClientConfig, build_get_request
from http_client.client_tls import ClientTlsConnector, TlsTrust
from http_client.header_map import HeaderMap
from http_client.url import Url
from http_core.transport.kernel_tcp import KernelTcpConnector

from hostkeeper_oidc.fetch_error import FetchCause
from hostkeeper_oidc.https import DocumentGetter, KeySourceError, MAX_DOCUMENT_BYTES, Roots


def status_reason(code: Int) -> String:
    """The canonical reason phrase of the HTTP status `code`, as Rust's `StatusCode` writes it."""
    var codes: List[Int] = [
        100, 101, 200, 201, 202, 203, 204, 205, 206, 300, 301, 302, 303, 304, 305, 307, 308,
        400, 401, 402, 403, 404, 405, 406, 407, 408, 409, 410, 411, 412, 413, 414, 415, 416, 417, 418,
        421, 422, 423, 424, 426, 428, 429, 431, 451,
        500, 501, 502, 503, 504, 505, 506, 507, 508, 510, 511,
    ]
    var reasons: List[String] = [
        "Continue", "Switching Protocols", "OK", "Created", "Accepted", "Non-Authoritative Information",
        "No Content", "Reset Content", "Partial Content", "Multiple Choices", "Moved Permanently", "Found",
        "See Other", "Not Modified", "Use Proxy", "Temporary Redirect", "Permanent Redirect",
        "Bad Request", "Unauthorized", "Payment Required", "Forbidden", "Not Found", "Method Not Allowed",
        "Not Acceptable", "Proxy Authentication Required", "Request Timeout", "Conflict", "Gone",
        "Length Required", "Precondition Failed", "Payload Too Large", "URI Too Long",
        "Unsupported Media Type", "Range Not Satisfiable", "Expectation Failed", "I'm a teapot",
        "Misdirected Request", "Unprocessable Entity", "Locked", "Failed Dependency", "Upgrade Required",
        "Precondition Required", "Too Many Requests", "Request Header Fields Too Large",
        "Unavailable For Legal Reasons",
        "Internal Server Error", "Not Implemented", "Bad Gateway", "Service Unavailable", "Gateway Timeout",
        "HTTP Version Not Supported", "Variant Also Negotiates", "Insufficient Storage", "Loop Detected",
        "Not Extended", "Network Authentication Required",
    ]
    for i in range(len(codes)):
        if codes[i] == code:
            return reasons[i]
    return String("<unknown status code>")


def classify_failure(failure: String) -> FetchCause:
    """The cause an error of komira's `http_client` (its text starts `HttpError[<KIND>]`) is."""
    if "HttpError[TIMEOUT]" in failure or "HttpError[CONNECT_TIMEOUT]" in failure:
        return FetchCause(FetchCause.TIMED_OUT, failure)
    if "HttpError[BODY_TOO_LARGE]" in failure:
        return FetchCause(FetchCause.BODY, "length limit exceeded")
    if "HttpError[URL_INVALID]" in failure:
        return FetchCause(FetchCause.URI, failure)
    if "HttpError[CONNECT_FAILED]" in failure or "TcpStream.connect" in failure:
        return FetchCause(FetchCause.CONNECT, failure)
    if "handshake failed" in failure or "HttpError[TLS_" in failure:
        return FetchCause(FetchCause.TLS, failure)
    return FetchCause(FetchCause.HTTP, failure)


def _trust_of(roots: Roots) raises -> TlsTrust:
    """The trust `roots` names; raises when a given file cannot be read or holds no certificate."""
    if roots.is_system:
        return TlsTrust.bundled()
    return TlsTrust.from_pem_file(roots.pem_path)


def _reactor() raises -> Reactor[NoopSink]:
    """The reactor a request is driven on."""
    comptime if CompilationTarget.is_linux():
        return Reactor[NoopSink](NoopSink(_placeholder=UInt8(0)), BACKEND_EPOLL)
    return Reactor[NoopSink](NoopSink(_placeholder=UInt8(0)), BACKEND_KQUEUE)


struct TlsDocumentGetter(DocumentGetter, Movable, Deinitable):
    """One HTTPS GET of a URL, over komira's `http_client`."""

    var _client: HttpClient[ClientTlsConnector[KernelTcpConnector]]
    var _reactor: Reactor[NoopSink]

    def __init__(
        out self,
        var client: HttpClient[ClientTlsConnector[KernelTcpConnector]],
        var reactor: Reactor[NoopSink],
    ):
        self._client = client^
        self._reactor = reactor^

    @staticmethod
    def open(roots: Roots, timeout_secs: UInt64) raises KeySourceError -> Self:
        """A getter that trusts `roots` and gives a request `timeout_secs` to be answered. Raises
        `KeySourceError.NO_ROOTS` when the roots hold no certificate, and `KeySourceError.TLS` when the TLS client
        cannot be made from them."""
        var trust: TlsTrust
        try:
            trust = _trust_of(roots)
        except:
            raise KeySourceError(KeySourceError.NO_ROOTS, "")
        try:
            var connector = ClientTlsConnector[KernelTcpConnector](KernelTcpConnector.new(), trust^)
            var config = HttpClientConfig.defaults()
            config.request_timeout_us = Int(timeout_secs) * 1000000
            config.max_response_body_bytes = MAX_DOCUMENT_BYTES
            return Self(
                HttpClient[ClientTlsConnector[KernelTcpConnector]](config, connector^),
                _reactor(),
            )
        except e:
            raise KeySourceError(KeySourceError.TLS, String(e))

    def get(mut self, url: String) raises FetchCause -> List[UInt8]:
        """The body of `url`: raises `FetchCause.STATUS` for a status that is not a success, `FetchCause.BODY` for a body
        over `MAX_DOCUMENT_BYTES`, `FetchCause.TIMED_OUT` for a request not answered in time, and the cause of any other
        failure."""
        var body = List[UInt8]()
        var status = 0
        var failure = String()
        try:
            var headers = HeaderMap()
            headers.append("User-Agent", "hostkeeper-oidc")
            headers.append("Connection", "close")
            var request = build_get_request(Url.parse(url), headers^)
            var response = self._client.send_buffered[PerCoreAsyncRuntime[NoopSink]](request^, self._reactor)
            status = Int(response.status)
            body = response.body.bytes_ref().copy()
        except e:
            failure = String(e)
        if failure.byte_length() > 0:
            raise classify_failure(failure)
        if status < 200 or status > 299:
            raise FetchCause(FetchCause.STATUS, String("status ", status, " ", status_reason(status)))
        return body^
