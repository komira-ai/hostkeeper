# =============================================================================
# test_http_answer.mojo -- the bytes of the JSON route: the request the link writes and the answers it reads.
# =============================================================================
#
# The port of the 26-case table of crates/hostkeeper-link/tests/heartbeat/link.rs and of the request-bytes test of wire.rs. Pure:
# `answer_of` is called on bytes, with no network. Each test checks the whole `LinkError` by equality.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_link._errors import ErrorKind
from hostkeeper_link.http_answer import HEAD_MAX, REPLY_MAX, answer_of, request_bytes
from hostkeeper_link.names import Reason
from hostkeeper_link.ports import LinkError, ReplyFault


def _bytes(text: String) -> List[UInt8]:
    return List[UInt8](text.as_bytes())


def _http(status: String, body: String) -> List[UInt8]:
    return _bytes(
        "HTTP/1.1 " + status + "\r\nContent-Length: " + String(body.byte_length()) + "\r\nContent-Type: application/json\r\n\r\n" + body
    )


def _error_of(raw: List[UInt8]) -> LinkError:
    try:
        _ = answer_of(Span(raw))
    except e:
        return e^
    return LinkError.transport(ErrorKind.OTHER)


def _is_malformed(raw: List[UInt8]) -> Bool:
    return _error_of(raw) == LinkError.bad_reply(ReplyFault.MALFORMED)


def _text(error: LinkError) -> String:
    return String(error)


# Proves the request is the exact bytes of the Rust link: the request line, the five headers in order with the body's length,
# a blank line and the body. Catches a header renamed, reordered or missing, or a length that is not the body's.
def test_the_request_is_the_bytes_of_the_rust_link() raises:
    var body = _bytes("{\"a\":1}")
    var request = request_bytes("coordinator.example.com:8443", Span(body))
    var want = _bytes(
        "POST /v1/heartbeat HTTP/1.1\r\nHost: coordinator.example.com:8443\r\nAccept: application/json\r\n"
        "Content-Type: application/json\r\nContent-Length: 7\r\nConnection: close\r\n\r\n{\"a\":1}"
    )
    assert_true(request == want)


# Proves an answer of 200 with a reply and its features and acks is read, and those keys are known. Catches a known key refused.
def test_an_answer_with_known_keys_is_read() raises:
    var raw = _http("200 OK", "{\"reply\":\"nothing\",\"features\":[\"grpc-v1\"],\"halts\":{},\"acks\":[]}")
    _ = answer_of(Span(raw))


# Proves a key outside the answer's keys is an unknown key, whatever its value. Catches an unknown key ignored.
def test_an_unknown_key_is_refused() raises:
    assert_equal(_error_of(_http("200 OK", "{\"reply\":\"nothing\",\"extra\":1}")), LinkError.bad_reply(ReplyFault.UNKNOWN_KEY))
    assert_equal(_error_of(_http("200 OK", "{\"acked\":[]}")), LinkError.bad_reply(ReplyFault.UNKNOWN_KEY))


# Proves a body of REPLY_MAX is read to the end of the checks and one byte more is over the bound; a head over HEAD_MAX is over
# the bound too. Catches a bound off by one, or a head not bounded.
def test_a_reply_one_byte_over_the_bound_is_refused_and_one_at_it_is_not() raises:
    var at = _http("200 OK", String("{\"reply\":\"") + String("a") * (REPLY_MAX - 12) + "\"}")
    assert_equal(len(at) > REPLY_MAX, True)
    assert_true(_error_of(at) != LinkError.bad_reply(ReplyFault.OVER_BOUND))
    var over = _http("200 OK", String(" ") * (REPLY_MAX + 1))
    assert_equal(_error_of(over), LinkError.bad_reply(ReplyFault.OVER_BOUND))
    var head = _bytes("HTTP/1.1 200 OK\r\nX-Pad: " + String("p") * (HEAD_MAX + 1) + "\r\nContent-Length: 2\r\n\r\n{}")
    assert_equal(_error_of(head), LinkError.bad_reply(ReplyFault.OVER_BOUND))


# Proves a status other than 200 whose body is {"error": <token>} is the coordinator's refusal, whatever the status.
# Catches a refusal read as a transport error or a malformed reply.
def test_a_refusal_token_is_the_coordinators_refusal() raises:
    assert_equal(_error_of(_http("403 Forbidden", "{\"error\":\"forbidden\"}")), LinkError.refused(Reason.new("forbidden")))
    assert_equal(_error_of(_http("400 Bad Request", "{\"error\":\"bad_request\"}")), LinkError.refused(Reason.new("bad_request")))


# Proves a refusal that is not exactly one token under one key is malformed. Catches a refusal read leniently.
def test_a_refusal_that_is_not_one_token_is_malformed() raises:
    assert_true(_is_malformed(_http("500 Internal Server Error", "{\"error\":\"Not Ok\"}")))
    assert_true(_is_malformed(_http("500 Internal Server Error", "oops")))
    assert_true(_is_malformed(_http("403 Forbidden", "{\"error\":\"forbidden\",\"more\":1}")))
    assert_true(_is_malformed(_http("403 Forbidden", "{\"error\":3}")))
    assert_true(_is_malformed(_http("403 Forbidden", "{\"error\":\"a\",\"error\":\"b\"}")))


# Proves a head without its blank line, a status line that is not HTTP/1.1 or whose code is not three digits, and a head that is
# not text are all malformed. Catches a head read by guesswork.
def test_a_head_that_is_not_a_head_is_malformed() raises:
    assert_true(_is_malformed(_bytes("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n")))
    assert_true(_is_malformed(_bytes("HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\n{}")))
    assert_true(_is_malformed(_bytes("HTTP/1.1 2x0 OK\r\nContent-Length: 2\r\n\r\n{}")))
    var bad = _bytes("HTTP/1.1 200 OK\r\nX: ")
    bad.append(UInt8(0xFF))
    for b in _bytes("\r\nContent-Length: 2\r\n\r\n{}"):
        bad.append(b)
    assert_true(_is_malformed(bad))


# Proves a header line without a colon, a chunked body, two lengths, no length, a length that is not a number and a body shorter
# or longer than its length are malformed. Catches a body read without its length.
def test_a_body_that_is_not_whole_is_malformed() raises:
    assert_true(_is_malformed(_bytes("HTTP/1.1 200 OK\r\nNo colon here\r\nContent-Length: 2\r\n\r\n{}")))
    assert_true(_is_malformed(_bytes("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\n{}\r\n0\r\n\r\n")))
    assert_true(_is_malformed(_bytes("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nContent-Length: 2\r\n\r\n{}")))
    assert_true(_is_malformed(_bytes("HTTP/1.1 200 OK\r\n\r\n{}")))
    assert_true(_is_malformed(_bytes("HTTP/1.1 200 OK\r\nContent-Length: two\r\n\r\n{}")))
    assert_true(_is_malformed(_bytes("HTTP/1.1 200 OK\r\nContent-Length: 99999999999999999999999\r\n\r\n{}")))
    assert_true(_is_malformed(_bytes("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n{}")))
    assert_true(_is_malformed(_bytes("HTTP/1.1 200 OK\r\nContent-Length: 1\r\n\r\n{}")))


# Proves a 200 whose body is not JSON, is not an object, holds a key twice or is not a reply the wire reads is malformed.
# Catches a lenient JSON read.
def test_a_body_that_is_not_an_answer_is_malformed() raises:
    assert_true(_is_malformed(_http("200 OK", "not json")))
    assert_true(_is_malformed(_http("200 OK", "[]")))
    assert_true(_is_malformed(_http("200 OK", "{\"reply\":\"nothing\",\"reply\":\"nothing\"}")))
    assert_true(_is_malformed(_http("200 OK", "{\"reply\":\"maybe\"}")))


# Proves an empty answer is a connection that ended: the transport error of an unexpected end. Catches an empty answer read as
# malformed.
def test_an_empty_answer_is_an_unexpected_end() raises:
    assert_equal(_error_of(List[UInt8]()), LinkError.transport(ErrorKind.UNEXPECTED_EOF))


# Proves the header names are read without regard to case, and the length's spaces are trimmed. Catches a case-sensitive read.
def test_header_names_are_read_in_any_case() raises:
    var raw = _bytes("HTTP/1.1 200 OK\r\ncontent-LENGTH:  19 \r\n\r\n{\"reply\":\"nothing\"}")
    _ = answer_of(Span(raw))


# Proves a refusal may be an array of one string, and an array of anything else is malformed, as a body that is not an object is
# read; a status line too short for a code, and a length that is a sign alone, are malformed. Catches a refusal read from an array
# of a number, or an empty one, or a head read past its end.
def test_a_refusal_in_an_array_of_one_string_is_a_refusal() raises:
    assert_equal(_error_of(_http("403 Forbidden", "[\"forbidden\"]")), LinkError.refused(Reason.new("forbidden")))
    assert_true(_is_malformed(_http("403 Forbidden", "[1]")))
    assert_true(_is_malformed(_http("403 Forbidden", "[]")))
    assert_true(_is_malformed(_http("403 Forbidden", "[\"a\",\"b\"]")))
    assert_true(_is_malformed(_http("403 Forbidden", "3")))
    assert_true(_is_malformed(_http("403 Forbidden", "{\"other\":\"forbidden\"}")))
    assert_true(_is_malformed(_bytes("HTTP/1.1 20\r\nContent-Length: 2\r\n\r\n{}")))
    assert_true(_is_malformed(_bytes("HTTP/1.1 200 OK\r\nContent-Length: +\r\n\r\n{}")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
