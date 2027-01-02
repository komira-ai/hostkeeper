# =============================================================================
# serve_http.mojo -- the HTTP/1.1 request reader and response writer of the listener.
# =============================================================================
#
# What hyper does for the Rust coordinator, over komira's TLS (which dispatches no HTTP request over a connection with a client certificate: the design page, "What step H11
# settled", gaps G1 to G3): `read_request` reads one request from a `ByteStream` (the head up to its blank line, then the body its `Content-Length` gives) into the `ApiRequest`
# that `route` takes, and `write_response` writes an `ApiResponse` as the bytes of its status line, headers and body. Both are bounded: a head over
# `MAX_HEAD_BYTES` and a body over `MAX_BODY_BYTES` are refused before more of them is read, and what is not a request is refused with the status the Rust
# answers (400, 413, 431) and a code from the closed set `bad_request`, `payload_too_large`, `request_header_fields_too_large`.
#
# A `ReadRefused` of status 0 is not an answer: the peer ended or failed the connection, so there is nobody to answer and the serve loop ends quietly.
#
# Differences from the Rust, stated:
#   * hyper's bounds are its own; the reader has one head cap and one body cap for the whole listener, and a route's own smaller cap stays the route's.
#   * `Content-Length` is the only framing: a body sent with `Transfer-Encoding` is refused 400, as is a request with two different lengths.
#   * A header value that is not UTF-8 is read with each byte of it that is not ASCII replaced by U+FFFD, so a bearer made of such bytes is no bearer, as in the Rust.
#   * A request is read from the bytes the stream gave, and what follows it in them (a pipelined request) stays in `pending` for the next read.
# =============================================================================

from hostkeeper_coordinator_api.accept import ByteStream, StreamError
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Header, Peer, Surface
from hostkeeper_coordinator_api.utf8 import is_utf8, text_of

comptime MAX_HEAD_BYTES: Int = 16 * 1024
"""The most a request's head (its request line, its headers and the blank line) may hold."""

comptime MAX_BODY_BYTES: Int = 1024 * 1024
"""The most a request's body may hold; a route's own cap is smaller (`limits.mojo`)."""


struct ReadRefused(Copyable, Equatable, Movable, Writable):
    """Why a request was not read: the status to answer and the code of `{"error":"<code>"}`. Status 0 says the peer is gone and nothing is answered."""

    var status: Int
    var code: String

    def __init__(out self, status: Int, code: String):
        self.status = status
        self.code = code.copy()

    @staticmethod
    def gone() -> Self:
        """The peer ended or failed the connection."""
        return Self(0, String())

    @staticmethod
    def bad_request() -> Self:
        return Self(400, "bad_request")

    def __eq__(self, other: Self) -> Bool:
        return self.status == other.status and self.code == other.code

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.status == 0:
            writer.write("the peer is gone")
        else:
            writer.write(self.status, " ", self.code)


def _find_blank(bytes: List[UInt8], from_: Int) -> Int:
    """The offset of the first `\\r\\n\\r\\n` at or after `from_`, or -1."""
    var i = from_
    while i + 3 < len(bytes):
        if bytes[i] == 13 and bytes[i + 1] == 10 and bytes[i + 2] == 13 and bytes[i + 3] == 10:
            return i
        i += 1
    return -1


def _lossy(bytes: Span[UInt8, _]) -> String:
    """The head as text: itself when it is UTF-8, else with every byte past ASCII replaced by U+FFFD."""
    if is_utf8(bytes):
        return text_of(bytes)
    var out = List[UInt8]()
    for i in range(len(bytes)):
        if bytes[i] < 0x80:
            out.append(bytes[i])
        else:
            out.append(0xEF)
            out.append(0xBF)
            out.append(0xBD)
    return text_of(Span(out))


def _lines(text: String) -> List[String]:
    """`text` split at each `\\r\\n`."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var from_ = 0
    var i = 0
    while i < len(bytes):
        if bytes[i] == 13 and i + 1 < len(bytes) and bytes[i + 1] == 10:
            out.append(text_of(bytes[from_:i]))
            i += 2
            from_ = i
        else:
            i += 1
    out.append(text_of(bytes[from_:len(bytes)]))
    return out^


def _trim(text: String) -> String:
    var bytes = text.as_bytes()
    var start = 0
    var end = len(bytes)
    while start < end and (bytes[start] == 32 or bytes[start] == 9):
        start += 1
    while end > start and (bytes[end - 1] == 32 or bytes[end - 1] == 9):
        end -= 1
    return text_of(bytes[start:end])


def _is_token(text: String) -> Bool:
    """Whether `text` is a non-empty run of visible ASCII with no separator a method or a header name may not hold."""
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        return False
    for i in range(len(bytes)):
        var c = Int(bytes[i])
        if c <= 32 or c >= 127 or c == 58 or c == 34 or c == 40 or c == 41 or c == 44 or c == 47 or c == 59 or c == 60 or c == 61 or c == 62:
            return False
        if c == 63 or c == 64 or c == 91 or c == 92 or c == 93 or c == 123 or c == 125:
            return False
    return True


def _digits(text: String) -> Optional[Int]:
    """The number `text` spells when it is decimal digits only, none when it holds anything else, is empty or is above the body cap's twice."""
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        return Optional[Int]()
    var value = 0
    for i in range(len(bytes)):
        var c = Int(bytes[i])
        if c < 48 or c > 57:
            return Optional[Int]()
        value = value * 10 + (c - 48)
        if value > 2 * MAX_BODY_BYTES:
            return Optional[Int](2 * MAX_BODY_BYTES)
    return Optional[Int](value)


def _read_more[S: ByteStream](mut stream: S, mut pending: List[UInt8]) raises ReadRefused -> Int:
    """Appends what the stream hands over to `pending`; the number of bytes, or the refusal that says the peer is gone (ended or failed)."""
    var n = 0
    try:
        n = stream.read_some(pending)
    except:
        raise ReadRefused.gone()
    if n == 0:
        raise ReadRefused.gone()
    return n


def read_request_buffered[S: ByteStream](mut stream: S, mut pending: List[UInt8], surface: Surface, var peer: Peer) raises ReadRefused -> ApiRequest:
    """One request from `stream`, starting with the bytes already in `pending` (what an earlier read took past the request before it); the bytes of the
    request are removed from `pending`, what follows them stays."""
    var blank = -1
    var scanned = 0
    while True:
        blank = _find_blank(pending, scanned)
        if blank >= 0:
            break
        if len(pending) > MAX_HEAD_BYTES:
            raise ReadRefused(431, "request_header_fields_too_large")
        scanned = len(pending) - 3 if len(pending) > 3 else 0
        _ = _read_more(stream, pending)
    if blank + 4 > MAX_HEAD_BYTES:
        raise ReadRefused(431, "request_header_fields_too_large")
    var lines = _lines(_lossy(Span(pending)[0:blank]))
    var request_line = lines[0].split(" ")
    if len(request_line) != 3:
        raise ReadRefused.bad_request()
    var method = String(request_line[0])
    var target = String(request_line[1])
    var version = String(request_line[2])
    if not _is_token(method) or target.byte_length() == 0 or (version != "HTTP/1.1" and version != "HTTP/1.0"):
        raise ReadRefused.bad_request()
    var path = target.copy()
    var query = String()
    var found = target.find("?")
    if found:
        var question = found.value()
        path = text_of(target.as_bytes()[0:question])
        query = text_of(target.as_bytes()[question + 1 : target.byte_length()])
    var headers = List[Header]()
    var length = Optional[Int]()
    for i in range(1, len(lines)):
        var at = lines[i].find(":")
        if not at or at.value() == 0:
            raise ReadRefused.bad_request()
        var colon = at.value()
        var name = text_of(lines[i].as_bytes()[0:colon])
        if not _is_token(name):
            raise ReadRefused.bad_request()
        var value = _trim(text_of(lines[i].as_bytes()[colon + 1 : lines[i].byte_length()]))
        var header = Header(name, value)
        if header.name == "transfer-encoding":
            raise ReadRefused.bad_request()
        if header.name == "content-length":
            var parsed = _digits(value)
            if not parsed or (length and length.value() != parsed.value()):
                raise ReadRefused.bad_request()
            length = parsed
        headers.append(header^)
    var want = 0
    if length:
        want = length.value()
    if want > MAX_BODY_BYTES:
        raise ReadRefused(413, "payload_too_large")
    var body_at = blank + 4
    while len(pending) < body_at + want:
        try:
            _ = _read_more(stream, pending)
        except:
            raise ReadRefused.bad_request()
    var body = List[UInt8](capacity=want)
    for i in range(body_at, body_at + want):
        body.append(pending[i])
    var rest = List[UInt8](capacity=len(pending) - body_at - want)
    for i in range(body_at + want, len(pending)):
        rest.append(pending[i])
    pending = rest^
    return ApiRequest(method, path, surface, body^, headers^, query, peer^, False)


def read_request[S: ByteStream](mut stream: S, surface: Surface, var peer: Peer) raises ReadRefused -> ApiRequest:
    """One request from `stream`: its head, and the body its `Content-Length` gives. Refused with the status to answer (400, 413, 431), or with status 0 when
    the peer ended or failed the connection."""
    var pending = List[UInt8]()
    return read_request_buffered(stream, pending, surface, peer^)


# ---- the response ----------------------------------------------------------------------------------------------------------------


def _reason(status: Int) -> String:
    """The reason phrase of a status the routes answer."""
    if status == 101:
        return "Switching Protocols"
    if status == 200:
        return "OK"
    if status == 201:
        return "Created"
    if status == 202:
        return "Accepted"
    if status == 204:
        return "No Content"
    if status == 301:
        return "Moved Permanently"
    if status == 302:
        return "Found"
    if status == 304:
        return "Not Modified"
    if status == 400:
        return "Bad Request"
    if status == 401:
        return "Unauthorized"
    if status == 403:
        return "Forbidden"
    if status == 404:
        return "Not Found"
    if status == 405:
        return "Method Not Allowed"
    if status == 408:
        return "Request Timeout"
    if status == 409:
        return "Conflict"
    if status == 410:
        return "Gone"
    if status == 413:
        return "Payload Too Large"
    if status == 415:
        return "Unsupported Media Type"
    if status == 422:
        return "Unprocessable Entity"
    if status == 429:
        return "Too Many Requests"
    if status == 431:
        return "Request Header Fields Too Large"
    if status == 500:
        return "Internal Server Error"
    if status == 501:
        return "Not Implemented"
    if status == 502:
        return "Bad Gateway"
    if status == 503:
        return "Service Unavailable"
    if status == 504:
        return "Gateway Timeout"
    return "Status"


def _plain(text: String) -> String:
    """`text` with each CR and LF replaced by a space, so a header value cannot end its line."""
    var out = List[UInt8]()
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        if bytes[i] == 13 or bytes[i] == 10:
            out.append(32)
        else:
            out.append(bytes[i])
    return text_of(Span(out))


def write_response(response: ApiResponse) -> List[UInt8]:
    """The bytes of `response` on the wire: the status line with its reason, its headers (a `content-length` of its body when it names none, as the file
    server's `HEAD` answer does for a body it does not send, but none on a `1xx` or a `204`, which RFC 9110 forbids it on, as hyper sends none), a blank line and the body."""
    var head = "HTTP/1.1 " + String(response.status) + " " + _reason(response.status) + "\r\n"
    var has_length = False
    for i in range(len(response.headers)):
        var name = _plain(response.headers[i].name)
        if name == "content-length":
            has_length = True
        head += name + ": " + _plain(response.headers[i].value) + "\r\n"
    if not has_length and response.status >= 200 and response.status != 204:
        head += "content-length: " + String(len(response.body)) + "\r\n"
    head += "\r\n"
    var out = List[UInt8](head.as_bytes())
    out.extend(response.body.copy())
    return out^
