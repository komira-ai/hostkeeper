# =============================================================================
# test_answers.mojo -- the answers every plain route builds: `json_answer`, `error_answer`, and the bearer of `authorization`.
# =============================================================================
#
# Proves that answers.mojo keeps what `json`, `error` and `bearer_in` of crates/hostkeeper-coordinator/src/http.rs do, as the tests of
# http_tests.rs and http_tests/ui.rs read them: the closed `{"error":"<code>"}` body, `content-type: application/json` and no
# `access-control-*` header on any answer, and the bearer taken only from an exact `Bearer ` prefix.
#
# Ports: the `{"error":"not_found"}` and `{"error":"unauthorized"}` bodies of `each_listener_serves_its_own_routes` and
# `the_status_is_served_to_the_operator_token_only` (the body of `error`), the bearer rule of
# `an_unreachable_issuer_is_503_and_an_unreadable_header_is_no_bearer`, and the `access-control-*` half of
# `no_route_sets_a_cors_header_and_an_options_request_is_refused` (the UI half is test_ui's).
# Differences: an `Authorization` value that is not text (the Rust test sends `Bearer \xff\xfe`) cannot be held by `Header.value`, a
# `String`; the transport refuses such a head before a route sees it, so no test here sends one. A token over 8192 bytes is dropped by
# `bearer_in` (the Rust gRPC front drops it; this package has one function for every surface), which is the `MAX_BEARER_BYTES` test below.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_api.answers import bearer_in, error_answer, json_answer
from hostkeeper_coordinator_api.limits import MAX_BEARER_BYTES
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Header, Surface


def _with(value: String) -> ApiRequest:
    var headers = List[Header]()
    headers.append(Header("authorization", value))
    return ApiRequest("GET", "/v1/status", Surface(Surface.CONTROL), List[UInt8](), headers^)


def _none_of(value: String) -> Bool:
    return not Bool(bearer_in(_with(value)))


def _x(count: Int) -> String:
    return String("x") * count


def _without_cors(response: ApiResponse) -> Bool:
    for i in range(len(response.headers)):
        if response.headers[i].name.startswith("access-control-"):
            return False
    return True


# Catches: an error body that carries more than the code (a path, a claim, an internal text), or the wrong content type.
def test_error_answer_is_the_status_and_one_code() raises:
    """Proves: `error_answer(404, "not_found")` is status 404, body exactly `{"error":"not_found"}`, `application/json`."""
    var response = error_answer(404, "not_found")
    assert_equal(response.status, 404)
    assert_equal(response.text(), '{"error":"not_found"}')
    assert_equal(response.header("content-type").value(), "application/json")


# Catches: a code of the closed set written with another spelling, or a status that is not the one given.
def test_every_code_of_the_closed_set_is_written_as_given() raises:
    """Proves: `error_answer` writes unauthorized 401, unavailable 503, forbidden 403, denied 403, bad_request 400, not_found 404, method_not_allowed 405 and internal 500 as `{"error":"<code>"}`."""
    var codes = List[String]()
    var statuses = List[Int]()
    codes.append("unauthorized")
    statuses.append(401)
    codes.append("unavailable")
    statuses.append(503)
    codes.append("forbidden")
    statuses.append(403)
    codes.append("denied")
    statuses.append(403)
    codes.append("bad_request")
    statuses.append(400)
    codes.append("not_found")
    statuses.append(404)
    codes.append("method_not_allowed")
    statuses.append(405)
    codes.append("internal")
    statuses.append(500)
    for i in range(len(codes)):
        var response = error_answer(statuses[i], codes[i])
        assert_equal(response.status, statuses[i])
        assert_equal(response.text(), String('{"error":"', codes[i], '"}'))


# Catches: a JSON answer whose body is altered (re-serialized, trimmed) or sent as another type.
def test_json_answer_sends_the_text_it_is_given_as_json() raises:
    """Proves: `json_answer(200, text)` carries the status, the text byte for byte, and `application/json`."""
    var text = '{"quiet":true,"hosts":[]}'
    var response = json_answer(200, text)
    assert_equal(response.status, 200)
    assert_equal(response.text(), text)
    assert_equal(response.header("content-type").value(), "application/json")
    assert_equal(json_answer(409, "{}").status, 409)


# Catches: a CORS header on an answer, which would let a page of another origin read the operator API.
def test_no_answer_carries_an_access_control_header() raises:
    """Proves: neither a JSON answer nor an error answer sets an `access-control-*` header."""
    assert_true(_without_cors(json_answer(200, "{}")))
    assert_true(_without_cors(error_answer(405, "method_not_allowed")))
    assert_true(_without_cors(error_answer(404, "not_found")))
    assert_true(_without_cors(error_answer(401, "unauthorized")))


# Catches: a bearer read from a scheme that is not Bearer, or from a text that only resembles the prefix.
def test_a_bearer_is_taken_from_the_exact_prefix_only() raises:
    """Proves: `Bearer x` gives `x`; `Basic x`, `bearer x`, `BEARER x`, `Bearer` and `Bearerx` give none."""
    assert_equal(bearer_in(_with("Bearer x")).value(), "x")
    assert_equal(bearer_in(_with("Bearer abc.def.ghi")).value(), "abc.def.ghi")
    assert_true(_none_of("Basic x"))
    assert_true(_none_of("bearer x"))
    assert_true(_none_of("BEARER x"))
    assert_true(_none_of("Bearer"))
    assert_true(_none_of("Bearerx"))
    assert_true(_none_of(" Bearer x"))


# Catches: a missing or empty header that is read as a token.
def test_no_header_and_an_empty_value_are_no_bearer() raises:
    """Proves: a request with no `authorization` header, and one whose value is empty, give none; `Bearer ` (the prefix and nothing) gives the empty token, as the Rust `strip_prefix` does."""
    var bare = ApiRequest("GET", "/v1/status", Surface(Surface.CONTROL))
    assert_false(Bool(bearer_in(bare)))
    assert_true(_none_of(""))
    assert_equal(bearer_in(_with("Bearer ")).value(), "")


# Catches: a bearer taken from the wrong one of two headers, so a request can smuggle a second credential past a front that reads the first.
def test_the_first_authorization_header_is_the_one_read() raises:
    """Proves: with two `authorization` headers the first decides, whether the first is a bearer or not."""
    var headers = List[Header]()
    headers.append(Header("authorization", "Bearer first"))
    headers.append(Header("authorization", "Bearer second"))
    var two = ApiRequest("GET", "/v1/status", Surface(Surface.CONTROL), List[UInt8](), headers^)
    assert_equal(bearer_in(two).value(), "first")
    var other = List[Header]()
    other.append(Header("authorization", "Basic x"))
    other.append(Header("authorization", "Bearer second"))
    var basic_first = ApiRequest("GET", "/v1/status", Surface(Surface.CONTROL), List[UInt8](), other^)
    assert_false(Bool(bearer_in(basic_first)))


# Catches: a bound off by one, or none, which would let a megabyte of header be hashed for every request.
def test_a_token_over_the_bearer_bound_is_none() raises:
    """Proves: a token of exactly `MAX_BEARER_BYTES` (8192) is read and one of 8193 bytes is none."""
    assert_equal(MAX_BEARER_BYTES, 8192)
    assert_equal(bearer_in(_with(String("Bearer ", _x(8192)))).value().byte_length(), 8192)
    assert_true(_none_of(String("Bearer ", _x(8193))))


# Catches: a lookup that is case-sensitive in the header's name, so `Authorization` and `authorization` are two credentials.
def test_the_header_name_is_matched_without_case() raises:
    """Proves: a header built as `Authorization` through `ApiRequest.header` lookups is found by `bearer_in`."""
    var headers = List[Header]()
    headers.append(Header(String("Authorization").lower(), "Bearer tok"))
    var request = ApiRequest("GET", "/v1/status", Surface(Surface.CONTROL), List[UInt8](), headers^)
    assert_equal(bearer_in(request).value(), "tok")
    assert_equal(request.header("Authorization").value(), "Bearer tok")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
