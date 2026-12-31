# =============================================================================
# test_api_types.mojo -- the shared types: requests, answers, statuses, refusals.
# =============================================================================
#
# Owned by the foundation (group G1). No Rust test covers these types (the Rust has `http::Request` and `tonic::Status`); the tests
# pin what the other modules of this package rely on.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_api.grpc_status import GRPC_INTERNAL, GRPC_OK, GRPC_UNAUTHENTICATED, GrpcAnswer, GrpcStatus
from hostkeeper_coordinator_api.limits import COOKIE_NAME, CSRF_HEADER, MAX_SET_DESIRED_BYTES
from hostkeeper_coordinator_api.refusal import Refusal
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Header, Peer, Surface, ascii_lower


# Proves: a header name is kept in lower case, and a lookup ignores the case of the name asked for.
# Catches: a request built by hand with `Authorization` that the routes then do not find.
def test_header_names_are_lower_case() raises:
    var headers = List[Header]()
    headers.append(Header("Authorization", "Bearer abc"))
    headers.append(Header("X-Hk-Csrf", "one"))
    headers.append(Header("x-hk-csrf", "two"))
    var req = ApiRequest("GET", "/v1/status", Surface(Surface.CONTROL), List[UInt8](), headers^)
    assert_equal(req.header("AUTHORIZATION").value(), "Bearer abc")
    assert_equal(req.header("x-hk-csrf").value(), "one")
    var all = req.headers_named("X-HK-CSRF")
    assert_equal(len(all), 2)
    assert_equal(all[1], "two")
    assert_false(Bool(req.header("cookie")))
    assert_equal(ascii_lower("AbC-1"), "abc-1")


# Proves: a request keeps its method, path, query, body, surface and peer, and the surfaces print as the Rust names them.
# Catches: a field swapped by the constructor's positional order.
def test_request_keeps_its_parts() raises:
    var der = List[UInt8]()
    der.append(7)
    var peer = Peer(Optional[List[UInt8]](der^), Optional[String]("192.0.2.1:5000"))
    var req = ApiRequest(
        "POST", "/v1/heartbeat", Surface(Surface.HEARTBEAT), List[UInt8](String("{}").as_bytes()),
        List[Header](), "service=kbf", peer^, True,
    )
    assert_equal(req.method, "POST")
    assert_equal(req.path, "/v1/heartbeat")
    assert_equal(req.query, "service=kbf")
    assert_equal(len(req.body), 2)
    assert_true(req.http2)
    assert_equal(req.peer.der.value()[0], UInt8(7))
    assert_equal(req.peer.address.value(), "192.0.2.1:5000")
    assert_equal(String(req.surface), "heartbeat")
    assert_equal(String(Surface(Surface.CONTROL)), "control")
    assert_true(Surface(Surface.CONTROL) != Surface(Surface.HEARTBEAT))
    assert_false(Bool(Peer().der))
    assert_false(Bool(Peer().address))


# Proves: a JSON answer carries its status, its content type and its body, and reads back as text.
# Catches: an answer whose content type is lost, which a browser then refuses to parse.
def test_json_answer() raises:
    var answer = ApiResponse.json(404, '{"error":"not_found"}')
    assert_equal(answer.status, 404)
    assert_equal(answer.header("Content-Type").value(), "application/json")
    assert_equal(answer.text(), '{"error":"not_found"}')
    assert_false(Bool(answer.header("etag")))
    assert_equal(len(ApiResponse(204).body), 0)


# Proves: a gRPC status prints its code and message, an OK status is OK, and an answer carries the status and the message.
# Catches: a refusal that loses its message on the way to the trailer.
def test_grpc_status_and_answer() raises:
    assert_true(GrpcStatus.ok().is_ok())
    assert_equal(String(GrpcStatus(GRPC_UNAUTHENTICATED, "unauthorized")), "grpc-status 16: unauthorized")
    assert_equal(String(GrpcStatus(GRPC_OK)), "grpc-status 0")
    assert_true(GrpcStatus(3, "x") == GrpcStatus(3, "x"))
    assert_true(GrpcStatus(3, "x") != GrpcStatus(3, "y"))
    var done = GrpcAnswer.of(List[UInt8](String("ab").as_bytes()))
    assert_true(done.status.is_ok())
    assert_equal(len(done.body), 2)
    var failed = GrpcAnswer.refused(GrpcStatus(GRPC_INTERNAL, "unspecified"))
    assert_equal(failed.status.code, GRPC_INTERNAL)
    assert_equal(len(failed.body), 0)


# Proves: a refusal is a code and a token, the unspecified one is INTERNAL `unspecified`, and its status carries the token as the message.
# Catches: an unknown refusal number that answers OK.
def test_refusal() raises:
    var unknown = Refusal.unspecified()
    assert_equal(unknown.code, GRPC_INTERNAL)
    assert_equal(unknown.token, "unspecified")
    assert_equal(unknown.status(), GrpcStatus(GRPC_INTERNAL, "unspecified"))
    assert_equal(String(Refusal(16, "unauthorized")), "unauthorized (code 16)")
    assert_true(Refusal(16, "a") != Refusal(16, "b"))


# Proves: the constants the cookie and the CSRF check name are the Rust ones.
# Catches: a cookie name that is not `__Host-` prefixed, which a browser would then send to subdomains.
def test_limits_names() raises:
    assert_equal(String(COOKIE_NAME), "__Host-hk_session")
    assert_equal(String(CSRF_HEADER), "x-hk-csrf")
    assert_equal(MAX_SET_DESIRED_BYTES, 262144)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
