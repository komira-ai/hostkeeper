# =============================================================================
# http_answer.mojo -- the bytes of the JSON route: the request the link writes and the answer it reads.
# =============================================================================
#
# The port of `request` bytes of `JsonMtlsLink::exchange` and of `answer_of` of crates/hostkeeper-link/src/mtls.rs. One POST
# per connection, HTTP/1.1, `Connection: close`: the bytes kbf's agent speaks. The answer is read strictly, in the order the
# Rust read it: nothing at all is a connection that ended (`UNEXPECTED_EOF`); a head that never ends, is not text, has no
# `HTTP/1.1` status, has a line with no colon or a `Transfer-Encoding`, or does not say its length once, is malformed; a head
# over `HEAD_MAX` or a body over `REPLY_MAX` is over the bound; a body that is not as long as it says is malformed; a status
# other than 200 is the coordinator's refusal when its body is `{"error": <token>}`, and malformed otherwise; a 200 whose body
# is not one JSON object is malformed, one with a key an answer has not is an unknown key, and one the wire's `Answer` does
# not read is malformed (a key named twice among them).
# =============================================================================

from json import JsonValue, parse_json_bytes
from hostkeeper_steps._text import is_utf8, trim
from hostkeeper_wire.answer import Answer
from hostkeeper_wire.wire import HEARTBEAT_PATH

from hostkeeper_link._errors import ErrorKind
from hostkeeper_link.names import Reason
from hostkeeper_link.ports import LinkError, ReplyFault

comptime REPLY_MAX: Int = 16 * 1024
"""The most bytes of a reply's body that are read: kbf's `REPLY_MAX`."""

comptime HEAD_MAX: Int = 8 * 1024
"""The most bytes of a reply's status line and headers that are read."""

comptime _U64_MAX: UInt64 = 18446744073709551615


def answer_keys() -> List[String]:
    """The keys of an answer of the JSON route."""
    var keys: List[String] = [
        "reply", "service", "version", "order_id", "order_try", "package_digest", "features", "halts", "acks",
    ]
    return keys^


def request_bytes(authority: String, body: Span[UInt8, _]) -> List[UInt8]:
    """The request of one heartbeat: the head the Rust link writes, then `body`. `authority` is the `Host` the URL spells."""
    var head = (
        String("POST ")
        + String(HEARTBEAT_PATH)
        + " HTTP/1.1\r\nHost: "
        + authority
        + "\r\nAccept: application/json\r\nContent-Type: application/json\r\nContent-Length: "
        + String(len(body))
        + "\r\nConnection: close\r\n\r\n"
    )
    var out = List[UInt8]()
    var bytes = head.as_bytes()
    for i in range(len(bytes)):
        out.append(bytes[i])
    for i in range(len(body)):
        out.append(body[i])
    return out^


def _malformed() -> LinkError:
    return LinkError.bad_reply(ReplyFault.MALFORMED)


def _over_bound() -> LinkError:
    return LinkError.bad_reply(ReplyFault.OVER_BOUND)


def _blank_line_at(raw: Span[UInt8, _]) -> Int:
    """The index of the first `\\r\\n\\r\\n` of `raw`, or -1."""
    var i = 0
    while i + 4 <= len(raw):
        if (
            raw[i] == UInt8(13)
            and raw[i + 1] == UInt8(10)
            and raw[i + 2] == UInt8(13)
            and raw[i + 3] == UInt8(10)
        ):
            return i
        i += 1
    return -1


def _lines(head: String) -> List[String]:
    """The lines of `head`, split at each `\\r\\n`, empty ones kept."""
    var out = List[String]()
    var bytes = head.as_bytes()
    var start = 0
    var i = 0
    while i + 1 < len(bytes):
        if bytes[i] == UInt8(13) and bytes[i + 1] == UInt8(10):
            out.append(String(head[byte = start : i]))
            start = i + 2
            i += 2
        else:
            i += 1
    out.append(String(head[byte = start : len(bytes)]))
    return out^


def _status_of(line: String) -> Optional[Int]:
    """The status of the line `HTTP/1.1 <code> ...`: the three bytes after the version, read as a `u16` is read."""
    if not line.startswith("HTTP/1.1 "):
        return None
    var rest = line.as_bytes()
    var start = 9
    if len(rest) < start + 3:
        return None
    var i = start
    if rest[i] == UInt8(ord("+")):
        i += 1
    if i >= start + 3:
        return None
    var value = 0
    while i < start + 3:
        var b = rest[i]
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return None
        value = value * 10 + (Int(b) - ord("0"))
        i += 1
    return Optional[Int](value)


def _length_of(text: String) -> Optional[UInt64]:
    """`text` as a `usize` is read: digits, a leading `+` allowed, no more than a 64-bit number holds."""
    var bytes = text.as_bytes()
    var i = 0
    if len(bytes) > 0 and bytes[0] == UInt8(ord("+")):
        i = 1
    if i >= len(bytes):
        return None
    var value = UInt64(0)
    while i < len(bytes):
        var b = bytes[i]
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return None
        var digit = UInt64(Int(b) - ord("0"))
        if value > (_U64_MAX - digit) // 10:
            return None
        value = value * 10 + digit
        i += 1
    return Optional[UInt64](value)


def _refusal_of(body: Span[UInt8, _]) -> Optional[String]:
    """The token of the refusal `{"error": <token>}` in `body`: an object of that one key, or an array of that one string;
    nothing for any other body."""
    var value: JsonValue
    try:
        value = parse_json_bytes(List[UInt8](body))
    except:
        return None
    if value.is_object():
        if value.num_members() != 1:
            return None
        try:
            if value.key_at(0) != "error":
                return None
            var member = value.value_at(0)
            if not member.is_string():
                return None
            return Optional[String](member.as_string())
        except:
            return None
    if value.is_array() and value.array_len() == 1:
        try:
            var element = value.element_at(0)
            if not element.is_string():
                return None
            return Optional[String](element.as_string())
        except:
            return None
    return None


def answer_of(raw: Span[UInt8, _]) raises LinkError -> Answer:
    """The answer in the HTTP response `raw`: a status line, headers with one `Content-Length` and no `Transfer-Encoding`,
    and a body of exactly that length."""
    if len(raw) == 0:
        raise LinkError.transport(ErrorKind.UNEXPECTED_EOF)
    var end = _blank_line_at(raw)
    if end < 0:
        raise _malformed()
    if end > HEAD_MAX:
        raise _over_bound()
    if not is_utf8(raw[0:end]):
        raise _malformed()
    var head = String(unsafe_from_utf8=raw[0:end])
    var body = raw[end + 4 : len(raw)]
    var lines = _lines(head)
    var status = _status_of(lines[0])
    if not status:
        raise _malformed()
    var lengths = List[String]()
    for i in range(1, len(lines)):
        var colon = lines[i].find(":").or_else(-1)
        if colon < 0:
            raise _malformed()
        var name = String(lines[i][byte = 0 : colon]).lower()
        var value = String(lines[i][byte = colon + 1 : lines[i].byte_length()])
        if name == "transfer-encoding":
            raise _malformed()
        if name == "content-length":
            lengths.append(trim(value))
    if len(lengths) != 1:
        raise _malformed()
    var length = _length_of(lengths[0])
    if not length:
        raise _malformed()
    if length.value() > UInt64(REPLY_MAX):
        raise _over_bound()
    if UInt64(len(body)) != length.value():
        raise _malformed()
    if status.value() != 200:
        var token = _refusal_of(body)
        if not token:
            raise _malformed()
        var reason: Reason
        try:
            reason = Reason.new(token.value())
        except:
            raise _malformed()
        raise LinkError.refused(reason^)
    var value: JsonValue
    try:
        value = parse_json_bytes(List[UInt8](body))
    except:
        raise _malformed()
    if not value.is_object():
        raise _malformed()
    var keys = answer_keys()
    for i in range(value.num_members()):
        var key: String
        try:
            key = value.key_at(i)
        except:
            raise _malformed()
        var known = False
        for k in range(len(keys)):
            if keys[k] == key:
                known = True
        if not known:
            raise LinkError.bad_reply(ReplyFault.UNKNOWN_KEY)
    try:
        return Answer.from_json(value)
    except:
        raise _malformed()
