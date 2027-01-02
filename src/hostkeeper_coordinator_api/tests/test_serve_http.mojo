# =============================================================================
# test_serve_http.mojo -- the HTTP/1.1 request reader and response writer of the listener, and the loop that serves one connection with them.
# =============================================================================
#
# No Rust test covers this layer: hyper reads and writes the requests of the Rust coordinator and has its own tests. What the Rust pins and this layer has to
# keep is tested here, over `ScriptedStream` (a `ByteStream` that hands its bytes in the chunks a test names and keeps what is written; no socket):
#
#   - a request read whole: its method, path, query, headers (names in lower case, values trimmed) and body; the surface and the peer that ride on it;
#   - the bounds: a head over `MAX_HEAD_BYTES` is refused 431, a body whose `Content-Length` is over `MAX_BODY_BYTES` is refused 413 before one byte of it is
#     read, a body that ends before its length, a head that is no head and a body not sent with a `Content-Length` (chunked) are refused 400;
#   - a repeated header keeps every value (komira folds repeated headers; the cookie reader splits what it finds, decision 9);
#   - the response: the status line and reason, a `content-length` of the body, and the one a response already carries (the file server's `HEAD` answer says
#     the length of a body it does not send) kept;
#   - `serve_connection`: requests answered in order, the peer and the surface handed to the handler, a refusal answered and the connection closed, a stream that
#     ends or fails between requests ending the loop quietly, and the count it returns;
#   - `serve_upgrading`: an answer of `101` that carries an upgrade is written, ends the loop, and gives the caller the upgrade and the bytes read past the
#     request (the client's first WebSocket frames), or says it could not be written.
#
# Differences from the Rust, stated: the Rust bounds are hyper's (its default head limit, and each route's own `read_body` limit, which answers `400 bad_request`
# when the body is too long); here the reader has one head cap and one body cap for the whole listener (`MAX_HEAD_BYTES`, `MAX_BODY_BYTES`) and a route's own
# smaller cap stays the route's (test_plain_routes holds those). The codes of the three refusals (`bad_request`, `payload_too_large`,
# `request_header_fields_too_large`) are this layer's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_api.accept import ByteStream, StreamError
from hostkeeper_coordinator_fleet.stream_port import PollStream

from hostkeeper_coordinator_api.listen import serve_connection, serve_upgrading
from hostkeeper_coordinator_api.serve_http import MAX_BODY_BYTES, MAX_HEAD_BYTES, ReadRefused, read_request, write_response
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Handler, Header, Peer, Surface, Upgrade


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var src = text.as_bytes()
    for i in range(len(src)):
        out.append(src[i])
    return out^


def _text(bytes: List[UInt8]) -> String:
    var out = String()
    for i in range(len(bytes)):
        out += chr(Int(bytes[i]))
    return out^


struct ScriptedStream(ByteStream, Movable):
    """A connection whose reads hand over one scripted chunk each, then end (or fail, when `fails_when_dry`), and whose writes are kept."""

    var chunks: List[List[UInt8]]
    var next: Int
    var fails_when_dry: Bool
    var write_fails: Bool
    var written: List[UInt8]

    def __init__(out self, var chunks: List[List[UInt8]], fails_when_dry: Bool = False, write_fails: Bool = False):
        self.chunks = chunks^
        self.next = 0
        self.fails_when_dry = fails_when_dry
        self.write_fails = write_fails
        self.written = List[UInt8]()

    @staticmethod
    def of(text: String) -> ScriptedStream:
        """A stream that hands `text` in one chunk."""
        var chunks = List[List[UInt8]]()
        chunks.append(_bytes(text))
        return ScriptedStream(chunks^)

    @staticmethod
    def one_byte_at_a_time(text: String) -> ScriptedStream:
        var chunks = List[List[UInt8]]()
        var src = text.as_bytes()
        for i in range(len(src)):
            chunks.append([src[i]])
        return ScriptedStream(chunks^)

    def read_some(mut self, mut dst: List[UInt8]) raises StreamError -> Int:
        if self.next >= len(self.chunks):
            if self.fails_when_dry:
                raise StreamError("the peer reset the connection")
            return 0
        var chunk = self.chunks[self.next].copy()
        self.next += 1
        dst.extend(chunk.copy())
        return len(chunk)

    def write_all(mut self, data: Span[UInt8, _]) raises StreamError:
        if self.write_fails:
            raise StreamError("the peer reset the connection")
        for i in range(len(data)):
            self.written.append(data[i])

    def written_text(self) -> String:
        return _text(self.written)


def _head(method: String, path: String, headers: String = "", length: Int = -1) -> String:
    var out = method + " " + path + " HTTP/1.1\r\nhost: coordinator\r\n" + headers
    if length >= 0:
        out += "content-length: " + String(length) + "\r\n"
    return out + "\r\n"


def _read(var stream: ScriptedStream, var peer: Peer = Peer()) raises ReadRefused -> ApiRequest:
    return read_request(stream, Surface(Surface.CONTROL), peer^)


def _refusal(var stream: ScriptedStream) raises -> ReadRefused:
    """What the reader refuses the stream with; raises when it is read."""
    var caught = Optional[ReadRefused]()
    try:
        _ = read_request(stream, Surface(Surface.CONTROL), Peer())
    except e:
        caught = Optional[ReadRefused](e.copy())
    if not caught:
        raise Error("the request was read")
    return caught.take()


# Catches: a request line split at the wrong place, a header name that keeps its case so a route does not find it, a body cut short or read past.
def test_a_request_is_read_whole() raises:
    """Proves: a request is read whole: its method, path, query, header names in lower case with their values trimmed, and the body its `Content-Length` gives, on the surface and with the peer it was given."""
    var body = '{"version":"2.0"}'
    var text = (
        "POST /v1/desired?service=kbf HTTP/1.1\r\nHost: coordinator\r\nAuthorization:   Bearer abc  \r\nContent-Type: application/json\r\nContent-Length: "
        + String(body.byte_length())
        + "\r\n\r\n"
        + body
    )
    var der = List[UInt8]()
    der.append(7)
    var peer = Peer(Optional[List[UInt8]](der^), Optional[String]("192.0.2.7:4433"))
    var request = _read(ScriptedStream.of(text), peer^)
    assert_equal(request.method, "POST")
    assert_equal(request.path, "/v1/desired")
    assert_equal(request.query, "service=kbf")
    assert_equal(_text(request.body), body)
    assert_equal(request.header("authorization").value(), "Bearer abc")
    assert_equal(request.header("content-type").value(), "application/json")
    assert_equal(request.header("HOST").value(), "coordinator")
    assert_true(request.surface == Surface(Surface.CONTROL))
    assert_equal(request.peer.address.value(), "192.0.2.7:4433")
    assert_equal(request.peer.der.value()[0], UInt8(7))
    assert_false(request.http2)


# Catches: a reader that assumes the head arrives in one read, so a slow client is refused.
def test_a_request_that_arrives_a_byte_at_a_time_is_read_the_same() raises:
    """Proves: a request that arrives one byte at a time is read the same as one that arrives whole, and a request with no body and no query reads with an empty one."""
    var text = _head("GET", "/v1/status", "authorization: Bearer abc\r\n")
    var whole = _read(ScriptedStream.of(text))
    var slow = _read(ScriptedStream.one_byte_at_a_time(text))
    assert_equal(slow.method, whole.method)
    assert_equal(slow.path, "/v1/status")
    assert_equal(slow.query, "")
    assert_equal(len(slow.body), 0)
    assert_equal(slow.header("authorization").value(), "Bearer abc")
    var post = _head("POST", "/v1/operator", "", 4) + "abcd"
    var posted = _read(ScriptedStream.one_byte_at_a_time(post))
    assert_equal(_text(posted.body), "abcd")


# Catches: a second `cookie` line that replaces the first, which would sign a caller out of the session its other cookie holds.
def test_a_repeated_header_keeps_every_value() raises:
    """Proves: a header that is sent twice keeps both its values (what a cookie reader splits on `;` and `,` afterwards), and a header with no value is an empty string, not a refusal."""
    var text = _head("GET", "/v1/session", "cookie: __Host-hk_session=abc\r\ncookie: other=1\r\nx-empty:\r\n")
    var request = _read(ScriptedStream.of(text))
    var joined = String()
    for value in request.headers_named("cookie"):
        joined += String(value) + "|"
    assert_true(joined.find("__Host-hk_session=abc").or_else(-1) >= 0, joined)
    assert_true(joined.find("other=1").or_else(-1) >= 0, joined)
    assert_equal(request.header("x-empty").value(), "")


# Catches: a body cap that is off by one, and a reader that takes a body of any size into memory before it refuses it.
def test_the_body_cap_is_the_content_length_and_a_longer_one_is_refused_unread() raises:
    """Proves: a body is read to its `Content-Length` and not past it, a body of exactly `MAX_BODY_BYTES` is read, and a request whose length is `MAX_BODY_BYTES + 1` is refused 413 `payload_too_large` before one byte of its body is read (the stream holds none)."""
    var body = String("x") * MAX_BODY_BYTES
    var whole = _read(ScriptedStream.of(_head("POST", "/v1/desired", "", MAX_BODY_BYTES) + body))
    assert_equal(len(whole.body), MAX_BODY_BYTES)
    var refused = _refusal(ScriptedStream.of(_head("POST", "/v1/desired", "", MAX_BODY_BYTES + 1)))
    assert_equal(refused.status, 413)
    assert_equal(refused.code, "payload_too_large")


# Catches: a head that grows without bound in memory until a peer that never ends it exhausts it.
def test_a_head_over_its_cap_is_refused_431() raises:
    """Proves: a head over `MAX_HEAD_BYTES` is refused 431 `request_header_fields_too_large`, whether it is one long header or many, and the reader stops reading it."""
    var long_header = "x-pad: " + String("a") * (MAX_HEAD_BYTES + 100) + "\r\n"
    var one = _refusal(ScriptedStream.of(_head("GET", "/v1/status", long_header)))
    assert_equal(one.status, 431)
    assert_equal(one.code, "request_header_fields_too_large")
    var many = String()
    for i in range(MAX_HEAD_BYTES // 4 + 10):
        many += "x-" + String(i) + ": v\r\n"
    var by_count = _refusal(ScriptedStream.of(_head("GET", "/v1/status", many)))
    assert_equal(by_count.status, 431)
    var never_ends = List[List[UInt8]]()
    for _ in range(MAX_HEAD_BYTES // 64 + 10):
        never_ends.append(_bytes(String("x") * 64))
    var endless = _refusal(ScriptedStream(never_ends^))
    assert_equal(endless.status, 431)


# Catches: a reader that guesses at a malformed request and hands a route a body of the wrong length.
def test_a_malformed_request_is_refused_400() raises:
    """Proves: what is no request is refused 400 `bad_request`: a request line with no version, a version that is not HTTP/1, a header line with no colon or with nothing before it, a non-numeric `Content-Length`, two different `Content-Length` lines, a `transfer-encoding: chunked` body (the reader is `Content-Length` only), a body that ends before its length."""
    var bad = List[String]()
    bad.append("BROKEN\r\n\r\n")
    bad.append("GET /v1/status\r\n\r\n")
    bad.append("GET /v1/status HTTP/2.0\r\n\r\n")
    bad.append(_head("GET", "/v1/status", "no colon here\r\n"))
    bad.append(_head("GET", "/v1/status", ": no name\r\n"))
    bad.append(_head("POST", "/v1/desired", "content-length: twelve\r\n"))
    bad.append(_head("POST", "/v1/desired", "content-length: 4\r\ncontent-length: 5\r\n") + "abcde")
    bad.append(_head("POST", "/v1/desired", "transfer-encoding: chunked\r\n") + "4\r\nabcd\r\n0\r\n\r\n")
    bad.append(_head("POST", "/v1/desired", "", 10) + "abc")
    for i in range(len(bad)):
        var refused = _refusal(ScriptedStream.of(bad[i]))
        assert_equal(refused.status, 400, "case " + String(i))
        assert_equal(refused.code, "bad_request", "case " + String(i))


# Catches: a reader that hands a route an empty or half a request when the peer goes away.
def test_a_stream_that_ends_or_fails_before_a_request_is_whole_is_refused() raises:
    """Proves: a stream that ends before its first byte, or inside the head, is refused (there is no request to hand a route), and so is one whose read fails."""
    _ = _refusal(ScriptedStream.of(""))
    _ = _refusal(ScriptedStream.of("GET /v1/status HTTP/1.1\r\nhost: coor"))
    var failing = List[List[UInt8]]()
    failing.append(_bytes("GET /v1/status HTTP/1.1\r\n"))
    _ = _refusal(ScriptedStream(failing^, True))


# Catches: a reason phrase that is wrong or missing (a client that reads it), a length that is not the body's, a body that is not after the blank line.
def test_a_response_is_written_with_its_status_line_length_and_body() raises:
    """Proves: a response is written as a status line with its reason, its headers, a `content-length` of its body, a blank line and the body: the reasons of the statuses the routes answer, a body of text, a body of none."""
    var json = _text(write_response(ApiResponse.json(200, '{"a":1}')))
    assert_true(json.startswith("HTTP/1.1 200 OK\r\n"), json)
    assert_true(json.find("content-type: application/json\r\n").or_else(-1) >= 0, json)
    assert_true(json.find("content-length: 7\r\n").or_else(-1) >= 0, json)
    assert_true(json.endswith("\r\n\r\n" + '{"a":1}'), json)
    var reasons = List[Tuple[Int, String]]()
    reasons.append((400, "Bad Request"))
    reasons.append((401, "Unauthorized"))
    reasons.append((403, "Forbidden"))
    reasons.append((404, "Not Found"))
    reasons.append((405, "Method Not Allowed"))
    reasons.append((413, "Payload Too Large"))
    reasons.append((429, "Too Many Requests"))
    reasons.append((431, "Request Header Fields Too Large"))
    reasons.append((500, "Internal Server Error"))
    reasons.append((501, "Not Implemented"))
    reasons.append((503, "Service Unavailable"))
    for entry in reasons:
        var written = _text(write_response(ApiResponse.json(entry[0], "{}")))
        assert_true(written.startswith("HTTP/1.1 " + String(entry[0]) + " " + entry[1] + "\r\n"), written)
    var empty = _text(write_response(ApiResponse(204)))
    assert_true(empty.startswith("HTTP/1.1 204 "), empty)
    assert_equal(empty, "HTTP/1.1 204 No Content\r\n\r\n")
    var none = _text(write_response(ApiResponse(200)))
    assert_true(none.find("content-length: 0\r\n").or_else(-1) >= 0, none)


# Catches: a `101 Switching Protocols` or a `204` that carries a `content-length`, which RFC 9110 forbids on them (hyper sends none), so a strict client or proxy
# refuses the upgrade.
def test_an_answer_of_101_or_204_carries_no_content_length() raises:
    """Proves: the whole head of the `101` answer is the status line and the blank line, and a `204` the same with its own reason."""
    assert_equal(_text(write_response(ApiResponse(101))), "HTTP/1.1 101 Switching Protocols\r\n\r\n")
    assert_equal(_text(write_response(ApiResponse(204))), "HTTP/1.1 204 No Content\r\n\r\n")
    var headers = List[Header]()
    headers.append(Header("upgrade", "websocket"))
    headers.append(Header("connection", "Upgrade"))
    assert_equal(
        _text(write_response(ApiResponse(101, headers^))),
        "HTTP/1.1 101 Switching Protocols\r\nupgrade: websocket\r\nconnection: Upgrade\r\n\r\n",
    )


# Catches: a writer that writes `content-length: 0` for a `HEAD` answer, so a client that sizes its cache by it believes the file is empty.
def test_a_response_that_names_its_own_length_keeps_it() raises:
    """Proves: a response that carries its own `content-length` keeps it and the writer adds no second: the file server answers `HEAD` with the length of a body it does not send, and the bytes written are that head and no body."""
    var headers = List[Header]()
    headers.append(Header("content-length", "39"))
    headers.append(Header("content-type", "text/html; charset=utf-8"))
    var head = _text(write_response(ApiResponse(200, headers^)))
    assert_true(head.find("content-length: 39\r\n").or_else(-1) >= 0, head)
    assert_equal(head.count("content-length"), 1)
    assert_true(head.endswith("\r\n\r\n"), head)
    var own = List[Header]()
    own.append(Header("content-length", "5"))
    var with_body = _text(write_response(ApiResponse(200, own^, _bytes("hello"))))
    assert_equal(with_body.count("content-length"), 1)
    assert_true(with_body.endswith("\r\n\r\nhello"), with_body)


# ---- serve_connection -------------------------------------------------------------------------------------------------


struct Seen(Copyable, Movable):
    """One request a handler was handed."""

    var method: String
    var path: String
    var body: String
    var address: Optional[String]
    var has_der: Bool
    var surface: Surface

    def __init__(out self, request: ApiRequest):
        self.method = request.method.copy()
        self.path = request.path.copy()
        self.body = _text(request.body)
        self.address = request.peer.address.copy()
        self.has_der = Bool(request.peer.der)
        self.surface = Surface(request.surface.kind)


struct Recorder(Handler, Movable):
    """A handler that notes each request and answers `200 {"ok":true}`, `404` for `/missing`."""

    var seen: List[Seen]
    var handed: List[Upgrade]
    """The upgrades `upgraded` was called with, and for each the bytes it was given to read first and whether the answer was written."""
    var handed_ahead: List[List[UInt8]]
    var handed_written: List[Bool]

    def __init__(out self):
        self.seen = List[Seen]()
        self.handed = List[Upgrade]()
        self.handed_ahead = List[List[UInt8]]()
        self.handed_written = List[Bool]()

    def handle(mut self, var request: ApiRequest) -> ApiResponse:
        self.seen.append(Seen(request))
        if request.path == "/missing":
            return ApiResponse.json(404, '{"error":"not_found"}')
        if request.path == "/upgrade":
            return ApiResponse(101, List[Header](), List[UInt8](), Optional[Upgrade](Upgrade(Upgrade.CONSOLE, 7)))
        return ApiResponse.json(200, '{"ok":true}')

    def upgraded[
        P: PollStream & Deinitable
    ](mut self, var stream: P, upgrade: Upgrade, var ahead: List[UInt8], written: Bool):
        self.handed.append(upgrade.copy())
        self.handed_ahead.append(ahead^)
        self.handed_written.append(written)


def _serve(mut recorder: Recorder, mut stream: ScriptedStream, peer: Peer = Peer()) -> Int:
    return serve_connection(recorder, stream, peer, Surface(Surface.CONTROL))


def _answers(written: String, status: Int) -> Int:
    """How many times the bytes written hold a status line of `status`."""
    return written.count("HTTP/1.1 " + String(status) + " ")


# Catches: a loop that serves one request and closes, or answers the second with the first's answer.
def test_two_requests_on_one_connection_are_each_answered_in_order() raises:
    """Proves: a connection that sends two requests, the second after the first is answered, has each answered in order and the loop says 2; the stream ends the loop."""
    var chunks = List[List[UInt8]]()
    chunks.append(_bytes(_head("GET", "/v1/status")))
    chunks.append(_bytes(_head("GET", "/missing")))
    var stream = ScriptedStream(chunks^)
    var recorder = Recorder()
    assert_equal(_serve(recorder, stream), 2)
    assert_equal(len(recorder.seen), 2)
    assert_equal(recorder.seen[0].path, "/v1/status")
    assert_equal(recorder.seen[1].path, "/missing")
    var written = stream.written_text()
    assert_equal(_answers(written, 200), 1)
    assert_equal(_answers(written, 404), 1)
    assert_true(written.find("HTTP/1.1 200 ").or_else(-1) < written.find("HTTP/1.1 404 ").or_else(-1), written)


# Catches: an address dropped on the way to the request, or invented for a transport with none (the Rust `a_request_carries_the_address_of_its_connection_when_it_has_one`).
def test_a_request_carries_the_address_of_its_connection_when_it_has_one() raises:
    """Proves: each request is handed the surface of its connection and the peer it was given (the certificate and the address), and a connection with no address and no certificate hands none: it is not invented."""
    var der = List[UInt8]()
    der.append(0x30)
    var named = Peer(Optional[List[UInt8]](der^), Optional[String]("192.0.2.7:4433"))
    var stream = ScriptedStream.of(_head("GET", "/v1/status"))
    var recorder = Recorder()
    assert_equal(_serve(recorder, stream, named^), 1)
    assert_equal(recorder.seen[0].address.value(), "192.0.2.7:4433")
    assert_true(recorder.seen[0].has_der)
    assert_true(recorder.seen[0].surface == Surface(Surface.CONTROL))

    var nameless_stream = ScriptedStream.of(_head("GET", "/v1/status"))
    var nameless = Recorder()
    assert_equal(_serve(nameless, nameless_stream), 1)
    assert_false(Bool(nameless.seen[0].address))
    assert_false(nameless.seen[0].has_der)


# Catches: a refusal that is dropped silently, or answered and then followed by a second read on a stream whose framing is lost.
def test_a_refused_request_is_answered_and_closes_the_connection() raises:
    """Proves: a request that is refused (a head that is no head, a body that is too long) is answered with its status and `{"error":"<code>"}`, the handler never sees it, the connection is closed (a request scripted after it is not read) and the loop says how many were answered before it."""
    var chunks = List[List[UInt8]]()
    chunks.append(_bytes(_head("GET", "/v1/status")))
    chunks.append(_bytes("BROKEN\r\n\r\n"))
    chunks.append(_bytes(_head("GET", "/v1/status")))
    var stream = ScriptedStream(chunks^)
    var recorder = Recorder()
    assert_equal(_serve(recorder, stream), 1)
    assert_equal(len(recorder.seen), 1)
    var written = stream.written_text()
    assert_equal(_answers(written, 200), 1)
    assert_equal(_answers(written, 400), 1)
    assert_true(written.endswith('{"error":"bad_request"}'), written)

    var long_stream = ScriptedStream.of(_head("POST", "/v1/desired", "", MAX_BODY_BYTES + 1))
    var long_recorder = Recorder()
    assert_equal(_serve(long_recorder, long_stream), 0)
    assert_equal(len(long_recorder.seen), 0)
    assert_equal(_answers(long_stream.written_text(), 413), 1)
    assert_true(long_stream.written_text().endswith('{"error":"payload_too_large"}'), long_stream.written_text())


# Catches: a loop that writes an error answer to a peer that has gone, or that raises out of the connection.
def test_a_stream_that_ends_or_fails_between_requests_ends_the_loop_quietly() raises:
    """Proves: a stream that ends, or fails, between requests ends the loop quietly: the requests answered are counted and nothing more is written."""
    var ends = ScriptedStream.of(_head("GET", "/v1/status"))
    var recorder = Recorder()
    assert_equal(_serve(recorder, ends), 1)
    assert_equal(_answers(ends.written_text(), 200), 1)
    assert_false(ends.written_text().find("HTTP/1.1 4").or_else(-1) >= 0)

    var chunks = List[List[UInt8]]()
    chunks.append(_bytes(_head("GET", "/v1/status")))
    var fails = ScriptedStream(chunks^, True)
    var failing = Recorder()
    assert_equal(_serve(failing, fails), 1)
    assert_equal(_answers(fails.written_text(), 200), 1)

    var nothing = ScriptedStream.of("")
    var idle = Recorder()
    assert_equal(_serve(idle, nothing), 0)
    assert_equal(len(nothing.written), 0)


# Catches: an upgrade answer that is written as a plain one (the loop reading the WebSocket's frames as a request), and the client's first frames lost
# between the request and the stream.
def test_an_answer_that_upgrades_is_written_and_ends_the_loop_with_the_bytes_read_past_the_request() raises:
    """Proves: the answer of `101` that carries an upgrade is written with its reason, ends the loop (a request sent after it is not answered) and gives the
    caller the upgrade, the bytes read past the request and that it was written."""
    var stream = ScriptedStream.of(_head("GET", "/upgrade") + "abc" + _head("GET", "/v1/status"))
    var recorder = Recorder()
    var served = serve_upgrading(recorder, stream, Peer(), Surface(Surface.CONTROL))
    assert_equal(served.answered, 1)
    assert_true(served.written)
    assert_true(served.upgrade.value() == Upgrade(Upgrade.CONSOLE, 7))
    assert_equal(_text(served.ahead), "abc" + _head("GET", "/v1/status"))
    assert_true(stream.written_text().startswith("HTTP/1.1 101 Switching Protocols\r\n"), stream.written_text())
    assert_equal(len(recorder.seen), 1)


# Catches: an upgrade whose answer never reached the client handed over as a live connection, and a console session left attached to nothing.
def test_an_upgrade_whose_answer_cannot_be_written_is_handed_over_as_not_written() raises:
    """Proves: a stream that cannot take the `101` still gives the caller the upgrade, flagged as not written, and counts no answer."""
    var chunks = List[List[UInt8]]()
    chunks.append(_bytes(_head("GET", "/upgrade")))
    var stream = ScriptedStream(chunks^, False, True)
    var recorder = Recorder()
    var served = serve_upgrading(recorder, stream, Peer(), Surface(Surface.CONTROL))
    assert_equal(served.answered, 0)
    assert_false(served.written)
    assert_true(Bool(served.upgrade))
    assert_equal(len(served.ahead), 0)


# Catches: a loop that treats a connection that did not upgrade as one that did.
def test_a_connection_that_does_not_upgrade_gives_no_upgrade() raises:
    """Proves: a connection of plain requests gives no upgrade and the count of the requests answered."""
    var stream = ScriptedStream.of(_head("GET", "/v1/status") + _head("GET", "/missing"))
    var recorder = Recorder()
    var served = serve_upgrading(recorder, stream, Peer(), Surface(Surface.CONTROL))
    assert_equal(served.answered, 2)
    assert_false(Bool(served.upgrade))
    assert_true(served.written)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
