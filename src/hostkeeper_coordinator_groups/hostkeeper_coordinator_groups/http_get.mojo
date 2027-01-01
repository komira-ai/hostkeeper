# =============================================================================
# http_get.mojo -- one blocking GET over komira's `http_client`, bounded in bytes and in time.
# =============================================================================
#
# The networking half of crates/hostkeeper-coordinator/src/job_server.rs (`fetch`, over hyper) and of origin_https.rs, as the
# one engine both reads share: `ClientGet[C]`, generic over komira's `Connector` so that a test runs it over a scripted
# connection and the coordinator over TCP (`KernelTcpConnector`) or TLS. One request is one connection (`Connection: close`),
# no redirect is followed (a 3xx is a status that is not 200), nothing but the request is sent, and the body of a 200 is read
# up to `max_bytes` (one more is `TOO_LARGE`). `ClientFetch` is the `Fetch` seam over it (the job server's metrics, plain
# HTTP, no token); `ClientOrigin` of origin_https.mojo is the `Origin` seam.
#
# An origin's read (`fetch` with `need_length`) also sends the `Authorization` header of a private repository, judges the length
# the origin gives before a byte of its body is read, and is given the time its caller names (repository_origin.mojo).
#
# Differences from the Rust: komira's request timeout bounds the request to the response head, where the Rust bounded the whole
# fetch with `tokio::time::timeout` (the same documented difference as the OIDC key fetch's `TlsDocumentGetter`); and a failure
# of komira's client is sorted into a `ReadError` by the text of its error kind (`classify_failure`).
# =============================================================================

from async_rt.cancellation.token import CancellationToken
from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime

from http_client.body import EmptyBody
from http_client.client import HttpClient, HttpClientConfig, build_get_request
from http_client.header_map import HeaderMap
from http_client.url import Url
from http_core.transport.io_stream import Connector

from hostkeeper_coordinator_groups.seams import Fetch, READ_WITHIN_SECS, ReadError

comptime _Rt = BlockingRuntime[NoopSink]
"""The runtime a request is driven on: blocking, one reactor per request."""

comptime USER_AGENT: StaticString = "hostkeeper-coordinator"
"""The `User-Agent` of every read."""

comptime MAX_BODY_BYTES: Int = 1 << 40
"""The client's own cap on a body; a read's `max_bytes` is checked here instead, so that a body of exactly `max_bytes` is read."""


def classify_failure(failure: String, max_bytes: Int) -> ReadError:
    """The `ReadError` a failure of komira's `http_client` is, by the text of its error kind (`HttpError[<KIND>]`): a timeout of
    either kind is `TIMED_OUT`, a connection that could not be made or a handshake that failed is `CONNECT`, a body over the
    most is `TOO_LARGE`, and any other failure of the exchange is `HTTP`."""
    if "HttpError[TIMEOUT]" in failure or "HttpError[CONNECT_TIMEOUT]" in failure:
        return ReadError(ReadError.TIMED_OUT)
    if "HttpError[BODY_TOO_LARGE]" in failure:
        return ReadError.too_large(max_bytes)
    if "HttpError[CONNECT_FAILED]" in failure or "TcpStream.connect" in failure:
        return ReadError(ReadError.CONNECT)
    if "handshake failed" in failure or "HttpError[TLS_" in failure:
        return ReadError(ReadError.CONNECT)
    return ReadError(ReadError.HTTP)


struct ClientGet[C: Connector](Movable):
    """A blocking GET over komira's `HttpClient` on the connector `C` (see the module)."""

    var _client: HttpClient[Self.C]
    var _agent: String

    def __init__(out self, var connector: Self.C, user_agent: String):
        """A client that dials with `connector`, sends `user_agent`, and gives a request `READ_WITHIN_SECS` seconds."""
        var config = HttpClientConfig.defaults()
        config.max_response_body_bytes = MAX_BODY_BYTES
        config.request_timeout_us = READ_WITHIN_SECS * 1_000_000
        self._client = HttpClient[Self.C](config=config, connector=connector^)
        self._agent = user_agent.copy()

    def get(mut self, url: String, max_bytes: Int) raises ReadError -> List[UInt8]:
        """The body of the 200 `url` answers, of at most `max_bytes` bytes. Raises `ReadError`: a status other than 200 is
        `STATUS` (nothing of its body is read), a body over `max_bytes` is `TOO_LARGE`, a body cut short is `HTTP`."""
        return self.fetch(url, Optional[String](), False, max_bytes, READ_WITHIN_SECS)

    def fetch(
        mut self,
        url: String,
        authorization: Optional[String],
        need_length: Bool,
        max_bytes: Int,
        within_secs: Int,
    ) raises ReadError -> List[UInt8]:
        """`get`, with `authorization` as the header of that name when there is one, and, with `need_length`, the origin's
        reading of the answer: a 200 whose `Content-Length` is no number is `NO_LENGTH`, and one whose length is over
        `max_bytes` is `TOO_LARGE` before a byte of its body is read. The request is given `within_secs` seconds to reach the
        answer's head, or `READ_WITHIN_SECS` when that is more."""
        if authorization:
            # A header value holds no control character but a tab (`HeaderValue::from_str`): a line break would be a second header.
            var credential = authorization.value().as_bytes()
            for i in range(len(credential)):
                var b = Int(credential[i])
                if (b < 32 and b != 9) or b == 127:
                    raise ReadError(ReadError.HTTP)
        var status = 0
        var body = List[UInt8]()
        var too_large = False
        var no_length = False
        var failure = String()
        try:
            var headers = HeaderMap()
            headers.append(String("User-Agent"), self._agent.copy())
            headers.append(String("Connection"), String("close"))
            if authorization:
                headers.append(String("Authorization"), authorization.value().copy())
            var req = build_get_request(Url.parse(url), headers^)
            if within_secs < READ_WITHIN_SECS:
                req.set_request_budget_us(within_secs * 1_000_000)
            var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
            ref reactor = rt.reactor()
            var resp = self._client.send[_Rt, EmptyBody](req^, reactor)
            status = Int(resp.status)
            if status == 200 and need_length:
                var length = resp.headers.get_int64(String("Content-Length"))
                if not length:
                    no_length = True
                elif Int(length.value()) > max_bytes:
                    too_large = True
            if status == 200 and not no_length and not too_large:
                var token = CancellationToken.never()
                var total = 0
                while True:
                    var frame = resp.body.poll_frame[_Rt](reactor, token)
                    if frame.is_end():
                        break
                    if frame.is_error():
                        raise Error(String("the body was cut short: ") + frame.error_detail())
                    if frame.is_data():
                        var chunk = frame.take_data_chunk()
                        total += len(chunk)
                        if total > max_bytes:
                            too_large = True
                            break
                        for i in range(len(chunk)):
                            body.append(chunk[i])
        except e:
            failure = String(e)
        if failure.byte_length() > 0:
            raise classify_failure(failure, max_bytes)
        if status != 200:
            raise ReadError.status(status)
        if no_length:
            raise ReadError(ReadError.NO_LENGTH)
        if too_large:
            raise ReadError.too_large(max_bytes)
        return body^


struct ClientFetch[C: Connector](Fetch, Movable):
    """The `Fetch` seam over komira's client: the job server's metrics, read as `hostkeeper-coordinator`."""

    var _get: ClientGet[Self.C]

    def __init__(out self, var connector: Self.C):
        self._get = ClientGet[Self.C](connector^, String(USER_AGENT))

    def get(mut self, url: String, max_bytes: Int) raises ReadError -> List[UInt8]:
        return self._get.get(url, max_bytes)
