# =============================================================================
# test_repository_origin.mojo -- the coordinator's read of a repository origin: the request it makes and why a read fails.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/repository_origin_tests.rs, without the streamed body:
# a_200_is_streamed_with_its_length_and_carries_the_credential (the request and the bytes), a_port_and_a_base_path_are_kept_and_a_404_is_not_found,
# another_status_is_an_error_and_a_redirect_is_not_followed, an_answer_without_a_length_is_an_error, every_way_a_read_fails_has_its_own_error
# and a_small_file_is_read_whole_with_no_credential_and_within_its_bound. The client is `ClientOrigin` over komira's scripted
# connector, as test_origin_https.mojo runs it; `read_file` is judged over it and over the fake origin.
#
# Not ported: a_client_needs_a_root (test_origin_https.mojo's: `a_tls_client_with_no_usable_root_is_refused`); the cases of
# every_way_a_read_fails_has_its_own_error that need a TLS server (a certificate no root trusts, an origin that never completes the
# handshake or the headers: the deadline of the Rust is komira's request budget here, a connect failure and a timeout of the
# seam, which `origin_error_of` is tested for below); a_body_that_stalls_or_breaks_ends_with_an_error and the `Found` answer with a
# streamed body (the streamed route is step H11's); the path `a b` of the last test (komira's client makes the request line).
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from http_core.transport.scripted import ScriptedConnector, ScriptedStream

from hostkeeper_coordinator_groups.origin_https import ClientOrigin
from hostkeeper_coordinator_groups.origin_url import OriginUrl
from hostkeeper_coordinator_groups.repository_origin import (
    BodyError,
    FileError,
    NoOrigin,
    OriginError,
    origin_error_of,
    read_file,
)
from hostkeeper_coordinator_groups.seams import ReadError

comptime URI: StaticString = "https://origin.example.com/apt"
comptime PATH: StaticString = "dists/web/InRelease"
comptime CREDENTIAL: StaticString = "Bearer s3cret-token-value"


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _text(bytes: List[UInt8]) -> String:
    var out = String()
    for i in range(len(bytes)):
        out += chr(Int(bytes[i]))
    return out^


def _reply(status: String, body: String) -> String:
    return "HTTP/1.1 " + status + "\r\ncontent-length: " + String(body.byte_length()) + "\r\nconnection: close\r\n\r\n" + body


def _over(
    answer: String, shared: ArcPointer[List[UInt8]], second: ArcPointer[List[UInt8]]
) -> ClientOrigin[ScriptedConnector]:
    """A client whose one connection is answered `answer` and whose next connection, if it is made, is the stream of `second`."""
    var stream = ScriptedStream.from_read_script_with_capture(_bytes(answer), shared)
    var connector = ScriptedConnector.with_stream_tls(stream^)
    connector.arm_next(ScriptedStream.from_read_script_with_capture(_bytes(_reply("200 OK", "other")), second))
    return ClientOrigin[ScriptedConnector](connector^)


def _failure(answer: String, credential: Optional[String]) raises -> FileError:
    """The error of a read of `PATH` under `URI` that must fail."""
    var shared = ArcPointer[List[UInt8]](List[UInt8]())
    var second = ArcPointer[List[UInt8]](List[UInt8]())
    var origin = _over(answer, shared, second)
    try:
        _ = read_file(origin, String(URI), String(PATH), credential, 1000, 30)
    except why:
        return why.copy()
    raise Error("the read succeeded")


# Proves: a 200 with a `Content-Length` is the body's exact bytes; the request is one GET of the path under the repository's `uri`
# carrying `Host`, `Connection: close`, the coordinator's user agent and the `Authorization` header with the credential's exact
# line, over the one connection.
# Catches: a credential not sent, sent under another name, or a path not joined to the `uri`'s.
def test_a_200_carries_the_credential_and_its_bytes() raises:
    var shared = ArcPointer[List[UInt8]](List[UInt8]())
    var second = ArcPointer[List[UInt8]](List[UInt8]())
    var origin = _over(_reply("200 OK", "Release bytes"), shared, second)
    var body = read_file(origin, String(URI), String(PATH), Optional[String](String(CREDENTIAL)), 1000, 30)
    assert_equal(_text(body), "Release bytes")
    var head = _text(shared[]).lower()
    assert_true(head.startswith("get /apt/dists/web/inrelease http/1.1\r\n"))
    assert_true("\r\nauthorization: bearer s3cret-token-value\r\n" in head)
    assert_true("\r\nhost: " + OriginUrl.parse(String(URI)).authority() + "\r\n" in head)
    assert_true("\r\nconnection: close\r\n" in head)
    assert_true("\r\nuser-agent: hostkeeper-coordinator\r\n" in head)
    assert_equal(len(second[]), 0)


# Proves: a `uri` with a port and a trailing slash is read at that port with the path under it (no `//`); a 404 is `NOT_FOUND`.
# Catches: a repository on another port read on 443, or a path joined with `//`.
def test_a_port_and_a_base_path_are_kept_and_a_404_is_not_found() raises:
    var shared = ArcPointer[List[UInt8]](List[UInt8]())
    var second = ArcPointer[List[UInt8]](List[UInt8]())
    var origin = _over(_reply("404 Not Found", ""), shared, second)
    var number = -1
    try:
        _ = read_file(origin, "https://origin.example.com:8443/apt/", String(PATH), Optional[String](), 1000, 30)
    except why:
        assert_true(why == FileError.not_found())
        number = 404
    assert_equal(number, 404)
    var head = _text(shared[]).lower()
    assert_true(head.startswith("get /apt/dists/web/inrelease http/1.1\r\n"))
    assert_true("\r\nhost: " + OriginUrl.parse("https://origin.example.com:8443").authority() + "\r\n" in head)
    assert_false("authorization" in head)


# Proves: any status but 200 and 404 is `STATUS(n)`, a redirect included, which is not followed (one connection only).
# Catches: a redirect that sends the credential to another host.
def test_another_status_is_an_error_and_a_redirect_is_not_followed() raises:
    for code in range(3):
        var number = 500
        if code == 1:
            number = 403
        elif code == 2:
            number = 301
        var shared = ArcPointer[List[UInt8]](List[UInt8]())
        var second = ArcPointer[List[UInt8]](List[UInt8]())
        var origin = _over(_reply(String(number) + " Whatever", "x"), shared, second)
        var seen = Optional[FileError]()
        try:
            _ = read_file(origin, String(URI), String(PATH), Optional[String](String(CREDENTIAL)), 1000, 30)
        except why:
            seen = Optional[FileError](why.copy())
        assert_true(seen.value() == FileError.of_origin(OriginError.of_status(number)))
        assert_equal(len(second[]), 0)


# Proves: a 200 without a `Content-Length` (chunked, or ended by closing) is `NO_LENGTH`; bytes that are no HTTP are `HTTP`; and a
# credential that cannot be a header value (a line break) is `HTTP`, with nothing sent.
# Catches: a body the daemon cannot size streamed to it, or a credential that smuggles a second header.
def test_an_answer_without_a_length_or_with_no_http_is_an_error() raises:
    var chunked = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n"
    var closing = "HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nabc"
    assert_true(_failure(chunked, Optional[String]()) == FileError.of_origin(OriginError(OriginError.NO_LENGTH)))
    assert_true(_failure(closing, Optional[String]()) == FileError.of_origin(OriginError(OriginError.NO_LENGTH)))
    assert_true(
        _failure("not http at all\r\n\r\n", Optional[String]()) == FileError.of_origin(OriginError(OriginError.HTTP))
    )
    var shared = ArcPointer[List[UInt8]](List[UInt8]())
    var second = ArcPointer[List[UInt8]](List[UInt8]())
    var origin = _over(_reply("200 OK", "x"), shared, second)
    var seen = Optional[FileError]()
    try:
        _ = read_file(origin, String(URI), String(PATH), Optional[String]("Bearer a\nb"), 1000, 30)
    except why:
        seen = Optional[FileError](why.copy())
    assert_true(seen.value() == FileError.of_origin(OriginError(OriginError.HTTP)))
    assert_equal(len(shared[]), 0)


# Proves: a `uri` that is not https is `URI`, and each failure of the seam has its own error: a failed connection, a read that is too
# slow (the connect deadline), an exchange that fails, an answer with no length, a coordinator with no origin client, a status, a
# 404 and a body over the most; and the text of each, which names the kind and never the request.
# Catches: a failure reported as another, or a text that carries the credential.
def test_every_way_a_read_fails_has_its_own_error() raises:
    var none = NoOrigin()
    var seen = Optional[FileError]()
    try:
        _ = read_file(none, "http://origin.example.com/apt", String(PATH), Optional[String](), 1000, 30)
    except why:
        seen = Optional[FileError](why.copy())
    assert_true(seen.value() == FileError.of_origin(OriginError(OriginError.URI)))
    assert_equal(String(seen.value()), "the uri cannot be read from")
    var expected = List[FileError]()
    var reads = List[ReadError]()
    reads.append(ReadError(ReadError.CONNECT))
    expected.append(FileError.of_origin(OriginError(OriginError.CONNECT)))
    reads.append(ReadError(ReadError.TIMED_OUT))
    expected.append(FileError.of_origin(OriginError(OriginError.CONNECT_TIMED_OUT)))
    reads.append(ReadError(ReadError.HTTP))
    expected.append(FileError.of_origin(OriginError(OriginError.HTTP)))
    reads.append(ReadError(ReadError.NO_LENGTH))
    expected.append(FileError.of_origin(OriginError(OriginError.NO_LENGTH)))
    reads.append(ReadError(ReadError.NO_CLIENT))
    expected.append(FileError.of_origin(OriginError(OriginError.NO_CLIENT)))
    reads.append(ReadError.status(500))
    expected.append(FileError.of_origin(OriginError.of_status(500)))
    reads.append(ReadError.status(404))
    expected.append(FileError.not_found())
    reads.append(ReadError.too_large(11))
    expected.append(FileError.too_large(11))
    var texts = names("the connection failed", "the connection timed out", "the HTTP exchange failed", "the origin gave no Content-Length", "the coordinator has no origin client", "the origin answered 500", "the origin has no such file", "the file is longer than 11 bytes")
    for i in range(len(reads)):
        assert_true(origin_error_of(reads[i]) == expected[i])
        assert_equal(String(expected[i]), texts[i])
    assert_equal(String(BodyError(BodyError.IDLE)), "the origin gave no data for 30 seconds")
    assert_equal(String(BodyError(BodyError.BROKEN)), "the connection to the origin broke")
    assert_equal(String(FileError.of_body(BodyError(BodyError.BROKEN))), "the connection to the origin broke")
    assert_equal(String(FileError.timed_out()), "the read took longer than allowed")
    assert_false(FileError.timed_out() == FileError.not_found())
    assert_true(BodyError(BodyError.IDLE) != BodyError(BodyError.BROKEN))
    assert_true(FileError.of_body(BodyError(BodyError.IDLE)) == FileError.of_body(BodyError(BodyError.IDLE)))
    assert_false(FileError.of_body(BodyError(BodyError.IDLE)) == FileError.of_body(BodyError(BodyError.BROKEN)))
    assert_equal(String(ReadError(ReadError.NO_LENGTH)), "the origin gave no Content-Length")
    assert_equal(String(ReadError(ReadError.NO_CLIENT)), "the coordinator has no origin client")


def names(*of: String) -> List[String]:
    var out = List[String]()
    for name in of:
        out.append(String(name))
    return out^


# Proves: a read of a small file with no credential sends no `Authorization` header and answers the exact bytes; a file longer
# than the bound is `TOO_LARGE` before its body is read; a 404 is `NOT_FOUND` and any other status is the origin's error.
# Catches: a credential sent to a public read, or a body read past its bound.
def test_a_small_file_is_read_whole_with_no_credential_and_within_its_bound() raises:
    var shared = ArcPointer[List[UInt8]](List[UInt8]())
    var second = ArcPointer[List[UInt8]](List[UInt8]())
    var origin = _over(_reply("200 OK", "twelve bytes"), shared, second)
    var bytes = read_file(origin, String(URI), String(PATH), Optional[String](), 12, 5)
    assert_equal(_text(bytes), "twelve bytes")
    assert_false("authorization" in _text(shared[]).lower())
    var two = ArcPointer[List[UInt8]](List[UInt8]())
    var third = ArcPointer[List[UInt8]](List[UInt8]())
    var short = _over(_reply("200 OK", "twelve bytes"), two, third)
    var seen = Optional[FileError]()
    try:
        _ = read_file(short, String(URI), String(PATH), Optional[String](), 11, 5)
    except why:
        seen = Optional[FileError](why.copy())
    assert_true(seen.value() == FileError.too_large(11))
    assert_equal(String(seen.value()), "the file is longer than 11 bytes")
    assert_true(_failure(_reply("404 Not Found", ""), Optional[String]()) == FileError.not_found())
    assert_true(
        _failure(_reply("500 Oops", ""), Optional[String]()) == FileError.of_origin(OriginError.of_status(500))
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
