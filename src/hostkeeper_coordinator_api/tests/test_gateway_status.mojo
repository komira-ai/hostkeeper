# =============================================================================
# test_gateway_status.mojo -- the gateway's answers: the table of gRPC codes and HTTP statuses, the refusal body, the doc's table of
# them, and the framing of a gRPC message that carries an answer between the typed handlers and the gateway.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/grpc/tests/gateway.rs, test by test (numbered in the order of gateway.rs):
#
#   3  gateway_error_body_maps_every_grpc_code (the 17 rows, the quoted reason)
#         -> test_gateway_error_body_maps_every_grpc_code
#   12 gateway_frames_and_unframes_one_grpc_message
#         -> test_gateway_frames_and_unframes_one_grpc_message
#   14 gateway_reply_reads_the_status_from_trailers_then_headers
#         -> test_gateway_reply_reads_the_status_of_the_call_and_the_message_of_an_ok_one
#   15 the_gateway_doc_status_table_equals_the_code
#         -> test_the_gateway_doc_status_table_equals_the_code
#
# What differs from the Rust file, and why:
#
# - The end-to-end rows of Rust test 3 (`POST Hosts/Exclude` of an unknown service is 404 `unknown_service`, `Hosts/Get` of a ghost is 404
#   `unknown_host`) run through `route` and the handlers; they are asserted once, in `test_gateway_vectors` (G10), not here.
# - Rust test 14 reads the status from the trailers of a tonic response, then from its headers. A komira `GrpcResponse` has ONE carrier
#   of the status (`grpc_status`, `grpc_message`), so "trailers win over headers", "data and no status anywhere" and "a body stream that
#   fails" have no Mojo form. What is asserted instead is what `answer_of` does with that one carrier (a status that is not OK is the
#   answer whatever the body holds, an OK one with no whole frame is INTERNAL with no message, the message is percent-decoded).
# - The gateway does not frame requests and responses between itself and a tonic server, but the typed handlers answer as `GrpcAnswer`
#   and `grpc_response` is how the gRPC dispatch writes one, so test 12's `frame`/`unframe` and test 14's reading are kept.
#
# New tests: the builders `respond` and `success`, the escapes of the refusal body, a negative case of the doc-table comparison.
#
# Files read, staged from //:docs/gateway.md under docs/gateway.md.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from connect import GRPC_CONTENT_TYPE_PROTO, grpc_encode_unary, grpc_percent_encode_message
from http_core.transport.grpc_emit import GrpcResponse

from hostkeeper_coordinator_api.gateway_status import http_of, name_of, refusal, respond, success
from hostkeeper_coordinator_api.grpc_reply import answer_of, frame, grpc_response, unframe
from hostkeeper_coordinator_api.grpc_status import (
    GRPC_DATA_LOSS,
    GRPC_INVALID_ARGUMENT,
    GRPC_NOT_FOUND,
    GRPC_OK,
    GRPC_PERMISSION_DENIED,
    GrpcAnswer,
    GrpcStatus,
)

comptime DOC = "docs/gateway.md"
"""The doc whose table of statuses the code must equal."""


def _names() -> List[String]:
    """The 17 gRPC code names in the order of the numbers, as docs/gateway.md writes them (not read from the code under test)."""
    var out = List[String]()
    out.append("OK")
    out.append("CANCELLED")
    out.append("UNKNOWN")
    out.append("INVALID_ARGUMENT")
    out.append("DEADLINE_EXCEEDED")
    out.append("NOT_FOUND")
    out.append("ALREADY_EXISTS")
    out.append("PERMISSION_DENIED")
    out.append("RESOURCE_EXHAUSTED")
    out.append("FAILED_PRECONDITION")
    out.append("ABORTED")
    out.append("OUT_OF_RANGE")
    out.append("UNIMPLEMENTED")
    out.append("INTERNAL")
    out.append("UNAVAILABLE")
    out.append("DATA_LOSS")
    out.append("UNAUTHENTICATED")
    return out^


def _statuses() -> List[Int]:
    """The HTTP status of each code, in the order of the numbers (the `EXPECTED` table of the Rust test)."""
    var out = List[Int]()
    out.append(200)
    out.append(499)
    out.append(500)
    out.append(400)
    out.append(504)
    out.append(404)
    out.append(409)
    out.append(403)
    out.append(429)
    out.append(400)
    out.append(409)
    out.append(400)
    out.append(501)
    out.append(500)
    out.append(503)
    out.append(500)
    out.append(401)
    return out^


def _refused_text(code_name: String, reason: String) -> String:
    """The exact text of a gateway refusal whose reason needs no escape."""
    return String('{"code":"', code_name, '","reason":"', reason, '"}')


def _refusal_text(code: UInt8, reason: String) -> String:
    """The body `refusal` writes for the status `code` with `reason`."""
    return refusal(GrpcStatus(code, reason)).text()


def _show(bytes: List[UInt8]) -> String:
    """The bytes as decimal numbers joined by commas."""
    var out = String()
    for i in range(len(bytes)):
        if i > 0:
            out += ","
        out += String(Int(bytes[i]))
    return out^


# Catches: a code mapped to another HTTP status (a store failure shown as a client error), a name the web app does not read, a content
# type with a charset, or an answer with a header besides its content type.
def test_gateway_error_body_maps_every_grpc_code() raises:
    """Proves: for each of the 17 gRPC codes, in the order of their numbers, a refusal is the HTTP status of the table, `content-type: application/json` alone, and the body `{"code":"<NAME>","reason":"reason_<n>"}` exactly; the quoted reason keeps its backslashes."""
    var names = _names()
    var statuses = _statuses()
    assert_equal(len(names), 17)
    assert_equal(len(statuses), 17)
    for n in range(17):
        var code = UInt8(n)
        var reason = String("reason_", n)
        assert_equal(name_of(code), names[n])
        assert_equal(http_of(code), statuses[n], names[n])
        var answered = refusal(GrpcStatus(code, reason))
        assert_equal(answered.status, statuses[n], names[n])
        assert_equal(answered.header("content-type").value(), "application/json")
        assert_equal(len(answered.headers), 1, names[n])
        assert_equal(answered.text(), _refused_text(names[n], reason))
    var quoted = refusal(GrpcStatus(10, 'say "x"'))
    assert_equal(quoted.text(), '{"code":"ABORTED","reason":"say \\"x\\""}')
    assert_equal(quoted.status, 409)


# Catches: a refusal body that does not escape its reason (a quote breaks the JSON), escapes what serde_json leaves raw (`/`, DEL, non-ASCII),
# or writes a control character in the short form where the long form belongs.
def test_a_refusal_reason_is_escaped_as_serde_json_writes_it() raises:
    """Proves: the reason is a JSON string written as serde_json does: `"` and `\\` escaped, `\\n \\r \\t \\b \\f` in the short form, any other control character below 0x20 as `\\u00xx` in lower case, and `/`, DEL and non-ASCII text raw; an empty reason is `"reason":""`."""
    assert_equal(_refusal_text(GRPC_NOT_FOUND, ""), '{"code":"NOT_FOUND","reason":""}')
    assert_equal(_refusal_text(10, 'say "x"'), '{"code":"ABORTED","reason":"say \\"x\\""}')
    assert_equal(_refusal_text(10, "a\\b"), '{"code":"ABORTED","reason":"a\\\\b"}')
    assert_equal(_refusal_text(3, "a\nb\rc\td"), '{"code":"INVALID_ARGUMENT","reason":"a\\nb\\rc\\td"}')
    assert_equal(_refusal_text(3, "a" + chr(8) + "b" + chr(12) + "c"), '{"code":"INVALID_ARGUMENT","reason":"a\\bb\\fc"}')
    assert_equal(_refusal_text(3, chr(1) + chr(31)), '{"code":"INVALID_ARGUMENT","reason":"\\u0001\\u001f"}')
    assert_equal(_refusal_text(3, "a/b" + chr(0x7F) + "é日本"), '{"code":"INVALID_ARGUMENT","reason":"a/b' + chr(0x7F) + 'é日本"}')


# Catches: a builder that adds a header, a charset or a status of its own.
def test_respond_and_success_write_the_status_the_content_type_and_the_body_only() raises:
    """Proves: `respond` answers the status and the bytes it is given with `content-type: application/json` and no other header, `success` is a 200 of the JSON, and no answer has an `access-control-` header."""
    var body = List[UInt8](String('{"a":1}').as_bytes())
    var made = respond(201, body^)
    assert_equal(made.status, 201)
    assert_equal(made.text(), '{"a":1}')
    assert_equal(len(made.headers), 1)
    assert_equal(made.header("content-type").value(), "application/json")
    var ok = success('{"entry":{}}')
    assert_equal(ok.status, 200)
    assert_equal(ok.text(), '{"entry":{}}')
    assert_equal(ok.header("content-type").value(), "application/json")
    assert_equal(len(ok.headers), 1)
    assert_false(Bool(ok.header("access-control-allow-origin")))
    assert_false(Bool(refusal(GrpcStatus(GRPC_PERMISSION_DENIED, "forbidden")).header("access-control-allow-origin")))
    assert_equal(len(respond(204, List[UInt8]()).body), 0)


def _unframed(bytes: List[UInt8]) -> String:
    """`ok:` and the message of `bytes` as decimal numbers, or `refused` when `bytes` is not exactly one uncompressed message."""
    try:
        return String("ok:", _show(unframe(Span(bytes))))
    except e:
        return String("refused")


# Catches: an unframe that accepts a short header, a compressed message, a length that is not the bytes that follow (longer or shorter), or
# trailing bytes, and a frame whose flag or length is wrong.
def test_gateway_frames_and_unframes_one_grpc_message() raises:
    """Proves: `unframe` returns the message of exactly one uncompressed gRPC message and refuses fewer than five bytes, a set compression flag, and a length that is not the bytes that follow (longer or shorter); `frame` writes a zero flag, the length as four big-endian bytes and the message; `unframe` reads it back."""
    assert_equal(_unframed([0, 0, 0, 0, 1, 7]), "ok:7")
    assert_equal(_unframed([0, 0, 0, 0, 0]), "ok:")
    assert_equal(_unframed([0, 0, 0, 0]), "refused")
    assert_equal(_unframed([]), "refused")
    assert_equal(_unframed([1, 0, 0, 0, 1, 7]), "refused")
    assert_equal(_unframed([0, 0, 0, 0, 2, 7]), "refused")
    assert_equal(_unframed([0, 0, 0, 0, 0, 7]), "refused")
    assert_equal(_unframed([0, 0, 0, 1, 0, 7]), "refused")
    var message: List[UInt8] = [9, 8, 7]
    assert_equal(_show(frame(Span(message))), "0,0,0,0,3,9,8,7")
    assert_equal(_unframed(frame(Span(message))), "ok:9,8,7")
    var empty = List[UInt8]()
    assert_equal(_show(frame(Span(empty))), "0,0,0,0,0")
    var long = List[UInt8](length=300, fill=5)
    var framed = frame(Span(long))
    assert_equal(len(framed), 305)
    assert_equal(_show([framed[0], framed[1], framed[2], framed[3], framed[4]]), "0,0,0,1,44")
    assert_equal(_unframed(framed), "ok:" + _show(long))


def _answer(var response: GrpcResponse) -> String:
    """What `answer_of` makes of `response`: `<status>|<message bytes>`, the status being the answer's or the one it raises (a refusal
    is the same to the caller whichever way `answer_of` hands it over)."""
    try:
        var done = answer_of(response)
        return String(done.status, "|", _show(done.body))
    except e:
        return String(e, "|")


def _carrier(status: UInt8, message: String, var body: List[UInt8]) -> GrpcResponse:
    """A response of komira's gRPC runtime as the dispatch seam returns it: HTTP 200, the status and its message in the trailer."""
    return GrpcResponse(body^, UInt16(200), status, message.copy(), String(GRPC_CONTENT_TYPE_PROTO), True)


# Catches: a reply that answers OK for a call that was refused, drops the message of a refusal, reads a half-framed body as a message,
# or lets a refusal's body through.
def test_gateway_reply_reads_the_status_of_the_call_and_the_message_of_an_ok_one() raises:
    """Proves: `answer_of` gives an OK call the one message of its frame; a status that is not OK is the answer whatever the body holds (NOT_FOUND `unknown_service` with a data frame in it, PERMISSION_DENIED `forbidden` with none, DATA_LOSS `cut off`); an OK call whose body is no whole frame, is empty, or holds two frames is INTERNAL with no message; an empty message in a frame is OK."""
    var message: List[UInt8] = [9, 8, 7]
    assert_equal(_answer(_carrier(GRPC_OK, "", frame(Span(message)))), "grpc-status 0|9,8,7")
    var nothing = List[UInt8]()
    assert_equal(_answer(_carrier(GRPC_OK, "", frame(Span(nothing)))), "grpc-status 0|")
    assert_equal(
        _answer(_carrier(GRPC_NOT_FOUND, "unknown_service", frame(Span(message)))),
        "grpc-status 5: unknown_service|",
    )
    assert_equal(_answer(_carrier(GRPC_PERMISSION_DENIED, "forbidden", List[UInt8]())), "grpc-status 7: forbidden|")
    assert_equal(_answer(_carrier(GRPC_DATA_LOSS, "cut off", List[UInt8]())), "grpc-status 15: cut off|")
    var garbled: List[UInt8] = [0xFF]
    assert_equal(_answer(_carrier(GRPC_OK, "", garbled^)), "grpc-status 13|")
    assert_equal(_answer(_carrier(GRPC_OK, "", List[UInt8]())), "grpc-status 13|")
    var twice = frame(Span(message))
    twice.extend(frame(Span(message)))
    assert_equal(_answer(_carrier(GRPC_OK, "", twice^)), "grpc-status 13|")


# Catches: an answer written with the wrong status, a message left unframed, a refusal that carries a body, or a refusal text a client
# cannot read back (unencoded line feed, quote or percent sign).
def test_a_grpc_answer_is_written_as_the_dispatch_seam_wants_it_and_reads_back() raises:
    """Proves: `grpc_response` of an OK answer is HTTP 200 with the message in one frame, status 0 and a trailer; of a refusal it is HTTP 200 with no body, the status and the percent-encoded message in the trailer; and `answer_of` reads each back to the same status and message, a message with a quote, a percent sign, a line feed and non-ASCII text included."""
    var body: List[UInt8] = [1, 2, 3]
    var ok = grpc_response(GrpcAnswer.of(body.copy()))
    assert_equal(Int(ok.http_status), 200)
    assert_equal(Int(ok.grpc_status), 0)
    assert_equal(ok.grpc_message, "")
    assert_true(ok.emit_trailer)
    assert_true(ok.content_type.startswith("application/grpc"))
    assert_equal(_show(ok.body), "0,0,0,0,3,1,2,3")
    assert_equal(_show(ok.body), _show(grpc_encode_unary(Span(body))))
    assert_equal(_answer(ok^), "grpc-status 0|1,2,3")

    var refused = grpc_response(GrpcAnswer.refused(GrpcStatus(GRPC_INVALID_ARGUMENT, "invalid_request")))
    assert_equal(Int(refused.http_status), 200)
    assert_equal(Int(refused.grpc_status), 3)
    assert_equal(refused.grpc_message, "invalid_request")
    assert_equal(len(refused.body), 0)
    assert_true(refused.emit_trailer)
    assert_equal(_answer(refused^), "grpc-status 3: invalid_request|")

    var awkward = String('say "x" 100%') + chr(10) + "é"
    var carried = grpc_response(GrpcAnswer.refused(GrpcStatus(GRPC_NOT_FOUND, awkward)))
    assert_equal(carried.grpc_message, grpc_percent_encode_message(awkward))
    assert_true(carried.grpc_message != awkward)
    assert_equal(_answer(carried^), String("grpc-status 5: ", awkward, "|"))


def _table_of(doc: String) raises -> List[String]:
    """The rows `| `NAME` | N |` between the markers of the doc, each as `NAME N`."""
    var open_at = doc.find("<!-- status-table -->").or_else(-1)
    if open_at < 0:
        raise Error("the opening marker is missing")
    var after = String(doc[byte = open_at + 21 : doc.byte_length()])
    var close_at = after.find("<!-- /status-table -->").or_else(-1)
    if close_at < 0:
        raise Error("the closing marker is missing")
    var table = String(after[byte=0:close_at])
    var rows = List[String]()
    for line in table.split("\n"):
        var cells = List[String]()
        var trimmed = String(String(line).strip())
        if not trimmed.startswith("|"):
            continue
        for cell in trimmed.split("|"):
            var text = String(String(cell).strip())
            if text != "":
                cells.append(text^)
        if len(cells) != 2:
            continue
        var name = cells[0].copy()
        if not (name.startswith("`") and name.endswith("`")):
            continue
        rows.append(String(name[byte=1 : name.byte_length() - 1], " ", cells[1]))
    return rows^


def _code_table() -> List[String]:
    """The same rows from the code: `name_of` and `http_of` of each number."""
    var rows = List[String]()
    for n in range(17):
        rows.append(String(name_of(UInt8(n)), " ", http_of(UInt8(n))))
    return rows^


def _read_doc() raises -> String:
    var doc = String()
    with open(DOC, "r") as f:
        doc = f.read()
    return doc^


# Catches: a status changed in the code and not in docs/gateway.md, or the other way (T19: the doc and the code move together).
def test_the_gateway_doc_status_table_equals_the_code() raises:
    """Proves: the table of docs/gateway.md between its markers lists the same code names with the same HTTP statuses, in the same order, as the code, and lists exactly 17."""
    var doc_rows = _table_of(_read_doc())
    var code_rows = _code_table()
    assert_equal(len(doc_rows), 17)
    assert_equal(len(code_rows), 17)
    for i in range(17):
        assert_equal(doc_rows[i], code_rows[i])
    assert_equal(code_rows[5], "NOT_FOUND 404")


# Catches: a comparison that cannot fail (a doc parser that reads nothing and a code table that is empty would agree).
def test_the_doc_table_comparison_sees_a_row_that_differs_and_a_missing_marker() raises:
    """Proves: the reading of the doc's table returns a row changed in the doc as the changed row, so the comparison with the code fails on it, and a doc without its markers is an error."""
    var doc = _read_doc()
    var changed = String(doc.replace("| `NOT_FOUND` | 404 |", "| `NOT_FOUND` | 403 |"))
    assert_true(changed != doc)
    var rows = _table_of(changed)
    assert_equal(len(rows), 17)
    assert_equal(rows[5], "NOT_FOUND 403")
    assert_true(rows[5] != _code_table()[5])
    var without = String(doc.replace("<!-- /status-table -->", ""))
    var raised = False
    try:
        _ = _table_of(without)
    except e:
        raised = True
        assert_equal(String(e), "the closing marker is missing")
    assert_true(raised)
    var other = String("| `A` | 1 |\n")
    var none = False
    try:
        _ = _table_of(other)
    except e:
        none = True
    assert_true(none)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
