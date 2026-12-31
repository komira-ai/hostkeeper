# =============================================================================
# net.mojo -- the real `Fetcher`: one HTTPS GET, read in chunks into the sink.
# =============================================================================
#
# The port of crates/hostkeeper-package/src/net.rs. `NetFetcher` holds the adapter's own rules over a `Transport` that sends
# the request and returns the response head and a body reader: a status other than 2xx is `NetError.status` (a redirect too:
# `get` follows none); the announced length goes to the sink before the first byte; a body that ends before that length is
# `NetError.truncated`; and the deadline, a point on the injected clock, is turned into the transport's total timeout and
# checked again before each read. The tests drive it with an in-memory transport.
#
# A store's request (`Fetcher.get_request`) adds three rules, all in `NetFetcher` so that an in-memory transport drives them: a
# redirect (301, 302, 303, 307, 308) is followed up to the request's count, each target `https://` (a relative `Location` is
# resolved against the URL it came from; any other scheme is `NetError.connect`, and a redirect past the count is the status);
# the credential is sent to the request's origin only, dropped at the first redirect to another origin and never added back;
# and a `401` with a `Bearer` challenge is answered when the request allows it, the URL and the realm are on the request's
# origin and no `Bearer` credential was sent: one GET of the realm with `service` and `scope` (and the `Basic` credential, if
# any), at most 64 KiB of JSON with a `token` or an `access_token`, then the first request again with `Authorization: Bearer
# <token>`, once.
#
# `HttpsTransport` is the transport of a host: komira's `http_client` over TLS, HTTPS only, which follows no redirect (or, made
# with `HttpsTransport.following_redirects`, a bounded number of `https://` redirects), uses no proxy, keeps no cookies, sends
# no credentials of its own and asks for no compression. Its trusted roots are given to it (DER certificates, as in Rust): the
# channel's TLS is the web's (design section 5.1), and the bytes are trusted only once their digest and attestation are
# checked. Its body, `BufferedBody`, is read as it arrives, a chunk at a time, holding the connection: a body of any size
# reaches the sink without being held whole.
#
# Deviations from the Rust: `Box<dyn Read>` is the `BodyReader` trait, `Transport` has an associated `Body` type, and a trait
# object (`Arc<dyn Clock>`) is a type parameter (`NetFetcher[T, C]`); `std::io::Error` of a body read is `ReadError`, a kind
# only (`read_error` is the adapter's reading of it); `ureq`'s errors are the text of komira's `HttpError[<KIND>]`
# (`call_error`); a durations is a count of seconds; `Timeouts.connect` bounds the TLS handshake (komira's TCP connect has its
# own fixed bound); a transport that follows redirects asks each hop for the whole `total` of `Timeouts`; whitespace of a
# `WWW-Authenticate` value is ASCII whitespace; a token response that is not UTF-8 is not JSON.
#
# FFI-BOUNDARY: none of its own; komira's `http_client` and `http_core.tls` own the sockets and the TLS state, and
# `BufferedBody` owns the connection (the client, its runtime and the response) until it is destroyed.
# =============================================================================

from async_rt.cancellation.token import CancellationToken
from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from encoding import pem_encode
from http_client.body import EmptyBody
from http_client.body_frame import BodyFrame
from http_client.client import HttpClient, HttpClientConfig, build_get_request
from http_client.header_map import HeaderMap
from http_client.pool import VERIFY_PEER
from http_client.response_body import RecvRingBody
from http_client.state_machine import ClientResponse
from http_client.tls_connector import TlsConnector
from http_client.url import Url as HttpUrl
from http_core.tls import TlsConfig
from http_core.transport.kernel_tcp import KernelTcpConnector
from json import JSON_OBJECT, JSON_STRING, JsonValue, parse_json_value

from hostkeeper_package._text import is_utf8
from hostkeeper_package.ports import Fetcher, Got, Limit, NetError, Request, Sink, Url, remaining_secs, url_origin
from hostkeeper_steps.clock import StepClock

comptime CHUNK_BYTES: Int = 64 * 1024
"""The most bytes read from the body at once."""

comptime MAX_TRANSPORT_SECS: UInt64 = 7 * 24 * 60 * 60
"""The longest total timeout handed to the transport: seven days. A deadline further away is still enforced by the checks
between reads, and a duration this size cannot overflow the transport's own clock arithmetic."""

comptime MAX_TOKEN_BYTES: UInt64 = 64 * 1024
"""The most bytes of a token response that are read."""

comptime _MAX_BODY_BYTES: Int = 1 << 40
"""The client's own cap on a body: the sink's byte limit is the adapter's, not the client's."""


struct Timeouts(Copyable, Equatable, Movable, Writable):
    """The timeouts of one request, in seconds."""

    var connect: UInt64
    """The longest the transport waits to connect."""
    var total: UInt64
    """The longest the whole request may take, the body included."""

    def __init__(out self, connect: UInt64, total: UInt64):
        self.connect = connect
        self.total = total

    def __eq__(self, other: Self) -> Bool:
        return self.connect == other.connect and self.total == other.total

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Timeouts { connect: ", self.connect, ", total: ", self.total, " }")


struct ReadError(Copyable, Equatable, Movable, Writable):
    """Why a read of a body failed: the kind of Rust's `io::Error` the adapter tells apart."""

    comptime TIMED_OUT: Int = 0
    """`ErrorKind::TimedOut`."""
    comptime UNEXPECTED_EOF: Int = 1
    """`ErrorKind::UnexpectedEof`."""
    comptime CONNECTION_RESET: Int = 2
    """`ErrorKind::ConnectionReset`."""
    comptime OTHER: Int = 3
    """Any other kind."""
    var kind: Int
    """Which kind this is."""

    def __init__(out self, kind: Int):
        self.kind = kind

    @staticmethod
    def timed_out() -> Self:
        return Self(Self.TIMED_OUT)

    @staticmethod
    def unexpected_eof() -> Self:
        return Self(Self.UNEXPECTED_EOF)

    @staticmethod
    def connection_reset() -> Self:
        return Self(Self.CONNECTION_RESET)

    @staticmethod
    def other() -> Self:
        return Self(Self.OTHER)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.TIMED_OUT:
            writer.write("timed out")
        elif self.kind == Self.UNEXPECTED_EOF:
            writer.write("unexpected end of file")
        elif self.kind == Self.CONNECTION_RESET:
            writer.write("connection reset")
        else:
            writer.write("read failed")


def read_error(error: ReadError) -> NetError:
    """What a failed read of the body is: the deadline for a timeout, a short body for an end of file, an I/O failure
    otherwise."""
    if error.kind == ReadError.TIMED_OUT:
        return NetError.deadline_exceeded()
    if error.kind == ReadError.UNEXPECTED_EOF:
        return NetError.truncated()
    return NetError.io()


trait BodyReader(Deinitable, Movable):
    """The body of a response, read a piece at a time."""

    def read(mut self, max: Int) raises ReadError -> List[UInt8]:
        """At most `max` bytes of the body; an empty list at its end."""
        ...


struct Response[B: BodyReader](Movable):
    """A response: its status, the length it announced, the `Location` and `WWW-Authenticate` header values it carried (when
    they are text), and its body."""

    var status: UInt16
    """The status."""
    var content_length: Optional[UInt64]
    """The length the response announced, if it did."""
    var location: Optional[String]
    """The `Location` header."""
    var www_authenticate: Optional[String]
    """The `WWW-Authenticate` header."""
    var body: Self.B
    """The body."""

    def __init__(
        out self,
        status: UInt16,
        content_length: Optional[UInt64],
        var location: Optional[String],
        var www_authenticate: Optional[String],
        var body: Self.B,
    ):
        self.status = status
        self.content_length = content_length.copy()
        self.location = location^
        self.www_authenticate = www_authenticate^
        self.body = body^


trait Transport(Copyable, Deinitable, Movable):
    """Sends one GET and returns the response as it came, following no redirect."""

    comptime Body: BodyReader

    def open(self, url: String, timeouts: Timeouts) raises NetError -> Response[Self.Body]:
        """The response to a GET of `url`."""
        ...

    def open_with(
        self, url: String, authorization: Optional[String], timeouts: Timeouts
    ) raises NetError -> Response[Self.Body]:
        """`open` with the value of an `Authorization` header, and a redirect handed back whatever the transport follows
        otherwise (`NetFetcher.get_request` follows them itself, to drop the credential at another origin). The default
        sends no header."""
        return self.open(url, timeouts)


# ----- what the adapter reads of text ---------------------------------------


def is_header_text(text: String) -> Bool:
    """Whether `text` can be the value of a header: non-empty visible ASCII."""
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        return False
    for b in bytes:
        if b < UInt8(0x21) or b > UInt8(0x7E):
            return False
    return True


def encode(text: String) -> String:
    """Percent-encodes everything but the unreserved characters of RFC 3986."""
    var out = String()
    var digits = String("0123456789ABCDEF")
    var hex = digits.as_bytes()
    for b in text.as_bytes():
        var alnum = (
            (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
            or (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
            or (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
        )
        if alnum or b == UInt8(ord("-")) or b == UInt8(ord(".")) or b == UInt8(ord("_")) or b == UInt8(ord("~")):
            out += chr(Int(b))
        else:
            out += "%"
            out += chr(Int(hex[Int(b) >> 4]))
            out += chr(Int(hex[Int(b) & 15]))
    return out^


struct TokenRequest(Copyable, Equatable, Movable, Writable):
    """What a `Bearer` challenge asks for."""

    var realm: String
    """Where to ask for a token."""
    var service: Optional[String]
    """The `service` parameter."""
    var scope: Optional[String]
    """The `scope` parameter."""

    def __init__(out self, realm: String, service: Optional[String], scope: Optional[String]):
        self.realm = realm.copy()
        self.service = service.copy()
        self.scope = scope.copy()

    def url(self) -> String:
        """The realm with `service` and `scope` as a percent-encoded query."""
        var query = List[String]()
        if self.service:
            query.append("service=" + encode(self.service.value()))
        if self.scope:
            query.append("scope=" + encode(self.scope.value()))
        if len(query) == 0:
            return self.realm.copy()
        var separator = "&" if "?" in self.realm else "?"
        var out = self.realm + separator
        for i in range(len(query)):
            if i > 0:
                out += "&"
            out += query[i]
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self.realm == other.realm and self.service == other.service and self.scope == other.scope

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("TokenRequest { realm: ", self.realm, " }")


def _is_space(b: UInt8) -> Bool:
    return b == UInt8(0x20) or (b >= UInt8(0x09) and b <= UInt8(0x0D))


def _trim(text: String) -> String:
    """`text` without the ASCII whitespace at either end."""
    var bytes = text.as_bytes()
    var start = 0
    var end = len(bytes)
    while start < end and _is_space(bytes[start]):
        start += 1
    while end > start and _is_space(bytes[end - 1]):
        end -= 1
    return String(text[byte=start:end])


def _quoted_value(text: String) -> Tuple[String, String]:
    """The text of a quoted string whose opening quote is gone, with `\\x` read as `x`, and what follows its closing quote."""
    var bytes = text.as_bytes()
    var value = List[UInt8]()
    var escaped = False
    for at in range(len(bytes)):
        var c = bytes[at]
        if not escaped and c == UInt8(ord("\\")):
            escaped = True
        elif not escaped and c == UInt8(ord('"')):
            return (String(unsafe_from_utf8=Span(value)), String(text[byte = at + 1 :]))
        else:
            value.append(c)
            escaped = False
    return (String(unsafe_from_utf8=Span(value)), String())


def token_request(header: String) -> Optional[TokenRequest]:
    """The `realm`, `service` and `scope` of a `WWW-Authenticate: Bearer` value; none for another scheme or a challenge without
    a realm. Values are quoted strings (with `\\` escapes) or bare tokens, separated by commas."""
    var trimmed = _trim(header)
    var bytes = trimmed.as_bytes()
    var split = 0
    while split < len(bytes) and not _is_space(bytes[split]):
        split += 1
    if split >= len(bytes):
        return None
    if String(trimmed[byte=0:split]).lower() != "bearer":
        return None
    var rest = String(trimmed[byte = split + 1 :])
    var realm = String()
    var service = Optional[String]()
    var scope = Optional[String]()
    while True:
        var rb = rest.as_bytes()
        var skip = 0
        while skip < len(rb) and (_is_space(rb[skip]) or rb[skip] == UInt8(ord(","))):
            skip += 1
        var tail = String(rest[byte=skip:])
        rest = tail^
        var eq = rest.find("=").or_else(-1)
        if eq < 0:
            break
        var key = String(rest[byte=0:eq]).strip().lower()
        var after = String(rest[byte = eq + 1 :])
        var value: String
        var remainder: String
        if after.startswith('"'):
            var parts = _quoted_value(String(after[byte=1:]))
            value = parts[0].copy()
            remainder = parts[1].copy()
        else:
            var comma = after.find(",").or_else(-1)
            if comma < 0:
                value = after.copy()
                remainder = String()
            else:
                value = String(after[byte=0:comma])
                remainder = String(after[byte = comma + 1 :])
        value = _trim(value)
        if key == "realm":
            realm = value^
        elif key == "service":
            service = Optional[String](value^)
        elif key == "scope":
            scope = Optional[String](value^)
        rest = remainder^
    if realm.byte_length() == 0:
        return None
    return Optional[TokenRequest](TokenRequest(realm, service, scope))


def resolve(base: String, location: String) -> Optional[String]:
    """The URL a `Location` names, from the URL `base` it came with: an absolute `https://` URL, a scheme-relative one, an
    absolute path or a path relative to `base`'s directory. The fragment is dropped. None when the result is not an `https://`
    URL."""
    var cut = location.find("#").or_else(-1)
    var text = location.copy()
    if cut >= 0:
        text = String(location[byte=0:cut])
    var absolute = False
    var scheme_end = text.find("://").or_else(-1)
    if scheme_end >= 0:
        absolute = True
        var tb = text.as_bytes()
        for k in range(scheme_end):
            var b = tb[k]
            var alnum = (
                (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
                or (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
                or (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
            )
            if not (alnum or b == UInt8(ord("+")) or b == UInt8(ord("-")) or b == UInt8(ord("."))):
                absolute = False
    var target: String
    if absolute:
        target = text.copy()
    elif text.startswith("//"):
        target = "https://" + String(text[byte=2:])
    else:
        var at = base.find("://").or_else(-1)
        if at <= 0:
            return None
        var bb = base.as_bytes()
        var start = at + 3
        var end = start
        while end < len(bb) and bb[end] != UInt8(ord("/")) and bb[end] != UInt8(ord("?")) and bb[end] != UInt8(ord("#")):
            end += 1
        if end == start:
            return None
        var authority = String(base[byte=start:end])
        var path_end = end
        while path_end < len(bb) and bb[path_end] != UInt8(ord("?")) and bb[path_end] != UInt8(ord("#")):
            path_end += 1
        var path = String(base[byte=end:path_end])
        var directory = String()
        var slash = path.rfind("/").or_else(-1)
        if slash >= 0:
            directory = String(path[byte=0:slash])
        if text.startswith("/"):
            target = "https://" + authority + text
        else:
            target = "https://" + authority + directory + "/" + text
    if not url_origin(target):
        return None
    return Optional[String](target^)


def _is_redirect(status: UInt16) -> Bool:
    return status == 301 or status == 302 or status == 303 or status == 307 or status == 308


def _success(status: UInt16) -> Bool:
    return status >= 200 and status < 300


# ----- the adapter ----------------------------------------------------------


struct NetFetcher[T: Transport, C: StepClock](Fetcher, Copyable, Movable):
    """The `Fetcher` over a `Transport`, with the deadline read on `clock`."""

    var transport: Self.T
    var clock: Self.C

    def __init__(out self, var transport: Self.T, var clock: Self.C):
        self.transport = transport^
        self.clock = clock^

    def _timeouts(self, limit: Limit) raises NetError -> Timeouts:
        """The timeouts of a request sent now, or the deadline error when none is left."""
        var left = remaining_secs(limit.deadline, self.clock)
        if left == 0:
            raise NetError.deadline_exceeded()
        if left > MAX_TRANSPORT_SECS:
            left = MAX_TRANSPORT_SECS
        return Timeouts(limit.connect_timeout_secs, left)

    def _deliver[S: Sink](self, mut response: Response[Self.T.Body], mut sink: S, limit: Limit) raises NetError -> Got:
        """Gives a response that is the answer to `sink`: a status other than 2xx is the error, and otherwise the body is
        delivered."""
        if not _success(response.status):
            raise NetError.status(response.status)
        var announced = response.content_length.copy()
        try:
            sink.begin(announced.copy())
        except:
            return Got.stopped()
        var received = UInt64(0)
        while True:
            if remaining_secs(limit.deadline, self.clock) == 0:
                raise NetError.deadline_exceeded()
            # Nothing past the announced length is read.
            var ask = UInt64(CHUNK_BYTES)
            if announced:
                var length = announced.value()
                var left = UInt64(0)
                if received < length:
                    left = length - received
                if left < ask:
                    ask = left
            if ask == 0:
                break
            var chunk: List[UInt8]
            try:
                chunk = response.body.read(Int(ask))
            except e:
                raise read_error(e)
            if len(chunk) == 0:
                break
            received += UInt64(len(chunk))
            try:
                sink.chunk(chunk)
            except:
                return Got.stopped()
        if announced and received < announced.value():
            raise NetError.truncated()
        return Got.complete()

    def _token(self, realm_url: String, basic: Optional[String], limit: Limit) raises NetError -> String:
        """The token a registry's realm gives for a challenge, asked with `basic` (the `Basic` credential, if the request has
        one). Anything but a 2xx with a small JSON body holding a usable `token` or `access_token` leaves the `401` standing."""
        var timeouts = self._timeouts(limit)
        var response = self.transport.open_with(realm_url, basic.copy(), timeouts)
        if not _success(response.status):
            raise NetError.status(401)
        var bytes = List[UInt8]()
        var cap = Int(MAX_TOKEN_BYTES) + 1
        while len(bytes) < cap:
            var ask = cap - len(bytes)
            if ask > CHUNK_BYTES:
                ask = CHUNK_BYTES
            var chunk: List[UInt8]
            try:
                chunk = response.body.read(ask)
            except e:
                raise read_error(e)
            if len(chunk) == 0:
                break
            bytes.extend(chunk^)
        if UInt64(len(bytes)) > MAX_TOKEN_BYTES or not is_utf8(Span(bytes)):
            raise NetError.status(401)
        var json: JsonValue
        try:
            json = parse_json_value(String(unsafe_from_utf8=Span(bytes)))
        except:
            raise NetError.status(401)
        if json.kind != JSON_OBJECT:
            raise NetError.status(401)
        var keys = List[String]()
        keys.append("token")
        keys.append("access_token")
        for k in range(len(keys)):
            for i in range(len(json.obj_keys)):
                if json.obj_keys[i] == keys[k]:
                    var member = json.children[i].copy()
                    if member.kind == JSON_STRING and is_header_text(member.text):
                        return member.text.copy()
        raise NetError.status(401)

    def get[S: Sink](self, url: Url, mut sink: S, limit: Limit) raises NetError -> Got:
        """One GET of `url`, no redirect followed, no credential sent."""
        var timeouts = self._timeouts(limit)
        var response = self.transport.open(url.as_str(), timeouts)
        return self._deliver(response, sink, limit)

    def get_request[S: Sink](self, request: Request, mut sink: S, limit: Limit) raises NetError -> Got:
        """A store's request: redirects, the credential to its own origin only, and the answer to a token challenge."""
        var url = request.url.as_str()
        var authorization = request.authorization.copy()
        var redirects = request.redirects
        var challenged = False
        while True:
            var timeouts = self._timeouts(limit)
            var response = self.transport.open_with(url, authorization.copy(), timeouts)
            var status = response.status
            if _is_redirect(status):
                if redirects == 0 or not response.location:
                    raise NetError.status(status)
                var next = resolve(url, response.location.value())
                if not next:
                    raise NetError.connect()
                redirects -= 1
                var origin = url_origin(next.value())
                if not origin or origin.value() != request.origin:
                    authorization = None
                url = next.take()
                continue
            var answerable = status == 401 and request.answer_challenge and not challenged
            if answerable and authorization:
                answerable = authorization.value().startswith("Basic ")
            if answerable:
                var here = url_origin(url)
                answerable = Bool(here) and here.value() == request.origin
            var asked = Optional[TokenRequest]()
            if answerable and response.www_authenticate:
                asked = token_request(response.www_authenticate.value())
            if asked:
                var realm_origin = url_origin(asked.value().realm)
                if not realm_origin or realm_origin.value() != request.origin:
                    asked = None
            if not asked:
                return self._deliver(response, sink, limit)
            var token = self._token(asked.value().url(), authorization.copy(), limit)
            authorization = Optional[String]("Bearer " + token)
            challenged = True


# ----- the transport of a host ----------------------------------------------


def call_error(text: String) -> NetError:
    """What a request that got no response is, from the text of komira's failure (it starts `HttpError[<KIND>]`): the deadline
    when the whole request timed out, and no connection otherwise (a connect timeout, a refused connection, a failed TLS
    verification or handshake included)."""
    if "HttpError[TIMEOUT]" in text:
        return NetError.deadline_exceeded()
    return NetError.connect()


def _body_error(text: String) -> ReadError:
    """What a failure of a body's read is, from komira's text: a timeout, a body that ended short, or anything else."""
    if "HttpError[TIMEOUT]" in text or "TIMEOUT" in text:
        return ReadError.timed_out()
    if "EOF_MID_RESPONSE" in text:
        return ReadError.unexpected_eof()
    return ReadError.other()


comptime _Rt = BlockingRuntime[NoopSink]
"""The runtime a request is driven on: blocking, one reactor per request."""
comptime _Connector = TlsConnector[KernelTcpConnector]
comptime _Client = HttpClient[_Connector]
comptime _Resp = ClientResponse[RecvRingBody[_Connector.Stream]]

comptime _SPIN_BUDGET: Int = 4
"""How many empty polls of the body are made in a row before the read parks on the socket."""
comptime _PARK_US: Int32 = 50_000
"""The longest one park lasts, in microseconds."""


struct BufferedBody(BodyReader, Movable):
    """The body of a response of `HttpsTransport`, read as it arrives. It owns the connection: the response, the client whose
    TLS configuration the connection stands on, and the runtime the connection is driven on."""

    var _resp: Optional[_Resp]
    var _rt: _Rt
    var _client: _Client
    var _token: CancellationToken
    var _pending: List[UInt8]
    var _at: Int
    var _done: Bool

    def __init__(out self, var resp: _Resp, var rt: _Rt, var client: _Client):
        self._resp = Optional[_Resp](resp^)
        self._rt = rt^
        self._client = client^
        self._token = CancellationToken.never()
        self._pending = List[UInt8]()
        self._at = 0
        self._done = False

    def __deinit__(deinit self):
        # The connection goes before the configuration it stands on.
        _ = self._resp^

    def _poll(mut self) raises -> BodyFrame:
        ref reactor = self._rt.reactor()
        return self._resp.value().body.poll_frame[_Rt](reactor, self._token)

    def _park(mut self) raises:
        """Waits for the socket to be readable, at most `_PARK_US` and never past the body's deadline."""
        ref body = self._resp.value().body
        if body.stream_has_buffered_readable():
            return
        var fds = List[Int32]()
        fds.append(body.stream_fd())
        var wait = _PARK_US
        var left = body.remaining_deadline_us()
        if left >= 0:
            if left == 0:
                wait = 1
            elif Int(wait) > left:
                wait = Int32(left)
        ref reactor = self._rt.reactor()
        _ = reactor.park_on_fds(fds, wait)

    def _fill(mut self) raises ReadError:
        """Takes the next chunk of the body into `_pending`, or marks the end."""
        var empty_polls = 0
        while True:
            var frame: BodyFrame
            try:
                frame = self._poll()
            except e:
                raise _body_error(String(e))
            if frame.is_end():
                self._done = True
                return
            if frame.is_error():
                raise _body_error("HttpError[" + frame.error_detail() + "]")
            if frame.is_data():
                self._pending = frame.take_data_chunk()
                self._at = 0
                if len(self._pending) > 0:
                    return
                continue
            if frame.is_pending():
                empty_polls += 1
                if empty_polls >= _SPIN_BUDGET:
                    empty_polls = 0
                    try:
                        self._park()
                    except e:
                        raise _body_error(String(e))

    def read(mut self, max: Int) raises ReadError -> List[UInt8]:
        var out = List[UInt8]()
        if max <= 0:
            return out^
        if self._at >= len(self._pending):
            self._pending = List[UInt8]()
            self._at = 0
            if self._done:
                return out^
            self._fill()
            if len(self._pending) == 0:
                return out^
        var take = len(self._pending) - self._at
        if take > max:
            take = max
        out.extend(Span(self._pending)[self._at : self._at + take])
        self._at += take
        return out^


def _pem_of(roots: List[List[UInt8]]) -> String:
    """The PEM text of the roots that can be read; one that cannot is skipped."""
    var pem = String()
    for i in range(len(roots)):
        try:
            var one = pem_encode("CERTIFICATE", Span(roots[i]))
            var probe = TlsConfig()
            probe.wipe_trust()
            probe.add_trust_pem(one)
            pem += one
        except:
            pass
    return pem^


struct HttpsTransport(Transport, Copyable, Movable):
    """The `Transport` of a host: HTTPS over komira's `http_client`, trusting the roots it was made with and no others."""

    comptime Body = BufferedBody

    var _pem: String
    var _redirects: UInt32

    def __init__(out self, var pem: String, redirects: UInt32):
        self._pem = pem^
        self._redirects = redirects

    @staticmethod
    def new(roots: List[List[UInt8]]) -> Self:
        """A client that trusts exactly `roots`, each a DER certificate (a root that cannot be read is skipped), and follows no
        redirect."""
        return Self(_pem_of(roots), 0)

    @staticmethod
    def following_redirects(roots: List[List[UInt8]], redirects: UInt32) -> Self:
        """`new`, but following up to `redirects` redirects, each to an `https://` URL only (a redirect to another scheme is no
        connection). The response after the last redirect it follows is returned as it came, a further redirect included.
        `open_with` follows none."""
        return Self(_pem_of(roots), redirects)

    def _send(self, url: String, authorization: Optional[String], timeouts: Timeouts) raises -> Response[BufferedBody]:
        var parsed = HttpUrl.parse(url)
        if not parsed.is_https() or parsed.userinfo.byte_length() > 0:
            raise Error("HttpError[URL_INVALID]: only https:// URLs without credentials are fetched")
        var config = TlsConfig()
        config.set_cipher_preferences(String("default_tls13"))
        config.wipe_trust()
        if self._pem.byte_length() > 0:
            config.add_trust_pem(self._pem)
        config.enable_verify_default()
        var alpn = List[String]()
        alpn.append(String("http/1.1"))
        config.set_alpn_protocols(alpn^)
        var connector = _Connector(config^, KernelTcpConnector.new(), VERIFY_PEER)
        connector.set_handshake_deadline_us(Int64(timeouts.connect) * 1_000_000)
        var settings = HttpClientConfig.defaults()
        settings.max_response_body_bytes = _MAX_BODY_BYTES
        settings.request_timeout_us = Int(timeouts.total) * 1_000_000
        var client = _Client(settings, connector^)
        var headers = HeaderMap()
        headers.append(String("User-Agent"), String("hostkeeper"))
        headers.append(String("Accept"), String("*/*"))
        headers.append(String("Accept-Encoding"), String("identity"))
        headers.append(String("Connection"), String("close"))
        if authorization:
            headers.append(String("Authorization"), authorization.value().copy())
        var request = build_get_request(parsed^, headers^)
        var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
        ref reactor = rt.reactor()
        var resp = client.send[_Rt, EmptyBody](request^, reactor)
        var status = UInt16(Int(resp.status))
        var length = Optional[UInt64]()
        var announced = resp.headers.get(String("content-length"))
        if announced:
            var value = UInt64(0)
            var digits = announced.value().strip().as_bytes()
            var valid = len(digits) > 0
            for b in digits:
                if b < UInt8(ord("0")) or b > UInt8(ord("9")) or value > UInt64(1) << 56:
                    valid = False
                    break
                value = value * 10 + UInt64(Int(b) - ord("0"))
            if valid:
                length = Optional[UInt64](value)
        var location = resp.headers.get(String("location"))
        var www = resp.headers.get(String("www-authenticate"))
        return Response(status, length, location^, www^, BufferedBody(resp^, rt^, client^))

    def _once(
        self, url: String, authorization: Optional[String], timeouts: Timeouts
    ) raises NetError -> Response[BufferedBody]:
        try:
            return self._send(url, authorization, timeouts)
        except e:
            raise call_error(String(e))

    def open(self, url: String, timeouts: Timeouts) raises NetError -> Response[BufferedBody]:
        var at = url.copy()
        var hops = self._redirects
        while True:
            var response = self._once(at, Optional[String](), timeouts)
            if hops > 0 and _is_redirect(response.status) and response.location:
                var next = resolve(at, response.location.value())
                if not next:
                    raise NetError.connect()
                hops -= 1
                at = next.take()
                continue
            return response^

    def open_with(
        self, url: String, authorization: Optional[String], timeouts: Timeouts
    ) raises NetError -> Response[BufferedBody]:
        return self._once(url, authorization, timeouts)
