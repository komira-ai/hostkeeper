# =============================================================================
# web.mojo -- the machine's `Web`: HTTPS GET over komira's http_client, trusting
# only the roots it is given.
# =============================================================================
#
# The port of `UreqWeb` of crates/xtask/src/coordinator_update/public.rs. A
# blocking client, HTTPS only, no proxy, no cookies, no credentials, that
# trusts the PEM text it is given and nothing else (`wipe_trust`, then
# `add_trust_pem`: the system's roots and `SSL_CERT_FILE` decide nothing).
# It follows at most `MAX_REDIRECTS` redirects by hand, each to an `https://`
# URL; a request is bounded to 30 minutes, its TLS handshake to 30 seconds. The
# body of a 200 is streamed into memory, or into the new file `to_file`, and
# is read up to `limit` bytes (`limit` bytes are accepted, one more is an
# error).
#
# `ClientWeb[C]` is generic over komira's `Connector` so that a test can run it
# over a scripted connection (tests/test_https.mojo); `HttpsWeb` is its
# instance over TLS on TCP, made by `https_web`.
#
# Where Rust's text of a failure is ureq's or rustls's, the text here is
# komira's: the `PortError` keeps Rust's `GET <url>` as what.
# =============================================================================

from async_rt.cancellation.token import CancellationToken
from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime

from http_client.body import EmptyBody
from http_client.client import HttpClient, HttpClientConfig, build_get_request
from http_client.header_map import HeaderMap
from http_client.pool import VERIFY_PEER
from http_client.redirect_policy import (
    REDIRECT_REFUSED_PLAINTEXT,
    is_redirect_status,
    resolve_redirect_location,
)
from http_client.tls_connector import TlsConnector
from http_client.url import Url
from http_core.tls import TlsConfig
from http_core.transport.io_stream import Connector
from http_core.transport.kernel_tcp import KernelTcpConnector
from libc.posix_io import RawWriteFd

from hostkeeper_config import debug_str

from hostkeeper_coordinator_update.ports import Answer, Get, Head, PortError, Web
from hostkeeper_coordinator_update.public import BEGIN_CERTIFICATE, MAX_REDIRECTS, NO_CERTIFICATE, USER_AGENT

comptime _Rt = BlockingRuntime[NoopSink]
"""The runtime a request is driven on: blocking, one reactor per request."""

comptime REQUEST_TIMEOUT_US: Int = 30 * 60 * 1_000_000
"""The longest one request may take, its body included (an image tarball)."""

comptime HANDSHAKE_DEADLINE_US: Int64 = 30_000_000
"""The longest a TLS handshake waits."""

comptime MAX_BODY_BYTES: Int = 1 << 40
"""The client's own cap on a body; the request's `limit` is checked here
instead, so that a body of exactly `limit` bytes is read."""


@fieldwise_init
struct _Hop(Movable):
    """What one request of a redirect chain got."""

    var head: Head
    """The status and the headers read."""
    var authority: String
    """The `host[:port]` that was asked, to resolve a relative `Location`."""
    var location: Optional[String]
    """The `Location` of a redirect status."""
    var body: List[UInt8]
    """The body of a 200 asked for in memory."""


struct ClientWeb[C: Connector](Web, Movable):
    """A `Web` over komira's `HttpClient` on the connector `C` (see the
    module)."""

    var _client: HttpClient[Self.C]

    def __init__(out self, var connector: Self.C):
        """A client that dials with `connector`, with the request bound of
        `REQUEST_TIMEOUT_US`."""
        var config = HttpClientConfig.defaults()
        config.max_response_body_bytes = MAX_BODY_BYTES
        config.request_timeout_us = REQUEST_TIMEOUT_US
        self._client = HttpClient[Self.C](config=config, connector=connector^)

    def _fetch(
        mut self, url: String, get: Get, to_file: Optional[String], what: String
    ) raises PortError -> _Hop:
        """One request, without following its redirect. The body of a 200 is
        read; nothing else is."""
        if not url.startswith("https://"):
            raise PortError(what, "only https:// URLs are fetched, not " + debug_str(url))
        var head = Head.of(0)
        var authority = String()
        var location = Optional[String]()
        var body = List[UInt8]()
        var too_long = False
        var has_credentials = False
        try:
            var parsed = Url.parse(url)
            authority = parsed.authority()
            has_credentials = parsed.userinfo.byte_length() > 0
            if not has_credentials:
                var headers = HeaderMap()
                headers.append(String("User-Agent"), String(USER_AGENT))
                headers.append(String("Accept"), get.accept.copy())
                if get.if_none_match:
                    headers.append(String("If-None-Match"), get.if_none_match.value().copy())
                var req = build_get_request(parsed^, headers^)
                var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
                ref reactor = rt.reactor()
                var resp = self._client.send[_Rt, EmptyBody](req^, reactor)
                var status = Int(resp.status)
                head = Head(
                    status,
                    resp.headers.get(String("etag")),
                    resp.headers.get(String("x-ratelimit-remaining")),
                    resp.headers.get(String("x-ratelimit-reset")),
                    resp.headers.get(String("retry-after")),
                )
                if is_redirect_status(status):
                    location = resp.headers.get(String("location"))
                if status == 200:
                    var token = CancellationToken.never()
                    var to_disk = Bool(to_file)
                    var out = RawWriteFd()
                    if to_disk:
                        out = RawWriteFd.open_create_exclusive(to_file.value())
                    var total = UInt64(0)
                    while True:
                        var frame = resp.body.poll_frame[_Rt](reactor, token)
                        if frame.is_end():
                            break
                        if frame.is_error():
                            raise Error(String("the body was cut short: ") + frame.error_detail())
                        if frame.is_data():
                            var chunk = frame.take_data_chunk()
                            total += UInt64(len(chunk))
                            if Bool(get.limit) and total > get.limit.value():
                                too_long = True
                                break
                            if to_disk:
                                out.write_bytes(Span(chunk))
                            else:
                                for i in range(len(chunk)):
                                    body.append(chunk[i])
                    out.close()
        except e:
            raise PortError(what, String(e))
        if has_credentials:
            raise PortError(what, "a URL with credentials is not fetched")
        if too_long:
            raise PortError(what, "the body is longer than " + String(get.limit.value()) + " bytes")
        return _Hop(head^, authority^, location^, body^)

    def get(mut self, get: Get, to_file: Optional[String]) raises PortError -> Answer:
        """The final answer of `get`, after at most `MAX_REDIRECTS`
        redirects, each to an `https://` URL. A redirect with no `Location`
        is the answer. The body of a 200 goes to `to_file` when given, else
        into the answer."""
        var what = String("GET ") + get.url
        var url = get.url.copy()
        var hops = 0
        while True:
            var hop = self._fetch(url, get, to_file, what)
            if not is_redirect_status(hop.head.status) or not hop.location:
                # Copies: a field cannot be moved out of the middle of `hop`.
                return Answer(hop.head.copy(), hop.body.copy())
            if hops >= MAX_REDIRECTS:
                raise PortError(what, "too many redirects")
            hops += 1
            var to = hop.location.value().copy()
            var target = resolve_redirect_location(hop.authority, to)
            if not target.is_resolved():
                if target.kind == REDIRECT_REFUSED_PLAINTEXT:
                    raise PortError(what, "redirected to " + debug_str(to) + ", which is not https://")
                raise PortError(what, "cannot follow the redirect to " + debug_str(to))
            url = String("https://") + target.host + target.path


comptime HttpsWeb = ClientWeb[TlsConnector[KernelTcpConnector]]
"""The `Web` of a host: HTTPS over TCP, trusting the roots it was made with."""


def roots_config(pem: String) raises PortError -> TlsConfig:
    """The TLS configuration of the client: it trusts the certificates of the
    PEM text `pem` and nothing else (the system's roots are wiped), with the
    TLS 1.3 and 1.2 suite and ALPN `http/1.1`. A text with no certificate,
    or one TLS cannot read, is refused."""
    if pem.find(BEGIN_CERTIFICATE).or_else(-1) < 0:
        raise PortError("TLS roots", NO_CERTIFICATE)
    try:
        var config = TlsConfig()
        config.set_cipher_preferences(String("default_tls13"))
        config.wipe_trust()
        config.add_trust_pem(pem)
        config.enable_verify_default()
        var alpn = List[String]()
        alpn.append(String("http/1.1"))
        config.set_alpn_protocols(alpn^)
        return config^
    except e:
        raise PortError("TLS roots", String(e))


def https_web(pem: String) raises PortError -> HttpsWeb:
    """A client over `roots_config(pem)`, with the server name taken from
    each URL and the handshake bounded by `HANDSHAKE_DEADLINE_US`."""
    var config = roots_config(pem)
    try:
        var connector = TlsConnector[KernelTcpConnector](config^, KernelTcpConnector.new(), VERIFY_PEER)
        connector.set_handshake_deadline_us(HANDSHAKE_DEADLINE_US)
        return HttpsWeb(connector^)
    except e:
        raise PortError("TLS roots", String(e))
