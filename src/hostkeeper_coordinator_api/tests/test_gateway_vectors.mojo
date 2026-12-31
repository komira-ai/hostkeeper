# =============================================================================
# test_gateway_vectors.mojo -- the HTTP/JSON gateway of the operator API, request by request, through the router.
# =============================================================================
#
# Owned by group G10. What this file proves: a POST of `/<package>.<Service>/<Method>` on the private surface is the operator
# service's call and answers the exact bytes of gateway.md 5.1 (status, `content-type`, body); nothing but a POST of a unary
# method is a gateway path; no answer carries a CORS header; the caller is judged before the body is read; the body limit is
# exactly 4096 bytes; every refusal is `{"code":"<NAME>","reason":"<token>"}`.
#
# Ports `crates/hostkeeper-coordinator/src/grpc/tests/gateway.rs`, tests 1, 2, 4, 5, 6, 7, 8 and 9 under their Rust names
# (`gateway_maps_post_package_service_method_to_the_rpc`, `gateway_has_no_other_route`,
# `gateway_sends_no_cors_headers_and_refuses_options`, `gateway_serves_host_groups_and_checks_the_token_first`,
# `gateway_refuses_a_missing_or_wrong_bearer`, `gateway_refuses_bad_json_and_unknown_fields`, `gateway_body_is_bounded`,
# `gateway_answer_refuses_a_path_that_is_no_method`). Tests 3, 12, 14 and 15 are `test_gateway_status`'s, 10 and 11
# `test_gateway_methods`'s, 8 and 13 of the Rust file `test_gateway_request`'s and `test_gateway_response`'s.
#
# Differences from the Rust: the Rust compares the bytes of `desired.json` and `desired.json.ops` before and after; the Mojo
# coordinator keeps its state in the backend, so "unchanged" is the number of commits of the fake and the length of its audit.
# The gRPC twin of test 1 is `grpc_call` called with the message `request_message` writes from the same JSON.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_testkit.oidc_issuer import NOW, STATIC_ISSUER, TestKey, config_text, good_claims, jwks_of, mint, test_keys

from hostkeeper_oidc import AllowList

from hostkeeper_coordinator_groups.trusted_match import import_allow_list

from hostkeeper_coordinator_api.gateway import gateway_answer
from hostkeeper_coordinator_api.gateway_methods import is_method
from hostkeeper_coordinator_api.gateway_request import request_message
from hostkeeper_coordinator_api.grpc_reply import frame
from hostkeeper_coordinator_api.grpc_route import grpc_call
from hostkeeper_coordinator_api.limits import MAX_BEARER_BYTES
from hostkeeper_coordinator_api.route import route
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup
from hostkeeper_coordinator_api.tokens import OperatorTokens
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Header, Peer, Surface

comptime OPERATOR: StaticString = "operator-token-0123456789abcdef0123456789"
comptime EXCLUDE: StaticString = "/hostkeeper.operator.v1.Hosts/Exclude"
comptime INCLUDE: StaticString = "/hostkeeper.operator.v1.Hosts/Include"
comptime SET_DESIRED: StaticString = "/hostkeeper.operator.v1.Releases/SetDesired"
comptime EXCLUDE_BODY: StaticString = '{"service":"kbf","nodeId":"h1","reason":"gone"}'
comptime SET_BODY: StaticString = '{"service":"kbf","desired":{"version":"2.0","minUp":{"storage":1,"frontend":0}}}'
comptime KBF: StaticString = '[[service]]\nname = "kbf"\nroles = ["frontend", "storage", "daemon", "mac-daemon"]\n'


def kbf_rig() raises -> ApiRig:
    """The Rust `Rig::start`: the recorded kbf service, the legacy service `kbf`, kbf's certificate namespaces, CI's allow-list of
    the testkit's issuer with its first key, the operator token `OPERATOR`; the coordinator's clock reads 1000."""
    var setup = RigSetup()
    setup.services_text = String(KBF)
    setup.legacy = Optional[String]("kbf")
    setup.role_prefix = String("urn:kbf:role:")
    setup.host_role_prefix = String("urn:kbf:host-role:")
    setup.allow_text = config_text(STATIC_ISSUER)
    var keys = List[TestKey]()
    keys.append(test_keys()[0].copy())
    setup.jwks_text = jwks_of(keys)
    setup.ci_now = NOW
    var rig = ApiRig(setup^)
    rig.api.tokens = OperatorTokens.single(String(OPERATOR))
    rig.api.coordinator.listed_publishers = import_allow_list(
        AllowList.parse(config_text(STATIC_ISSUER)), Optional[String]("kbf")
    )
    return rig^


def ci_token(jti: String = "jti-0") raises -> String:
    """A CI token the allow-list of `kbf_rig` admits, once (a token id is spent by its first use)."""
    return mint(test_keys()[0], good_claims(STATIC_ISSUER, jti))


def refused(code: String, reason: String) -> String:
    """The exact text of a gateway refusal."""
    return String('{"code":"', code, '","reason":"', reason, '"}')


def padded(text: String, size: Int) -> String:
    """`text` padded on the right with spaces to `size` bytes (the Rust `format!("{text:<size$}")`)."""
    return text + String(" ") * (size - text.byte_length())


def send(
    mut rig: ApiRig,
    method: String,
    path: String,
    body: String,
    bearer: Optional[String],
    surface: Surface = Surface(Surface.CONTROL),
) -> ApiResponse:
    """The answer of the router to the request the gateway's client would send."""
    return route(rig.api, rig.request(method, path, surface, body, bearer))


def operator(mut rig: ApiRig, path: String, body: String) -> ApiResponse:
    """A gateway call with the operator's token."""
    return send(rig, "POST", path, body, Optional[String](String(OPERATOR)))


def commits(rig: ApiRig) -> UInt64:
    """How many commits the backend took: a refused call leaves it as it was."""
    return rig.fake.commits()


def lines(rig: ApiRig) -> Int:
    """How many lines the audit holds."""
    return len(rig.fake.audit())


def has_cors(response: ApiResponse) -> Bool:
    """Whether any header of the answer starts with `access-control-`."""
    for header in response.headers:
        if header.name.startswith("access-control-"):
            return True
    return False


def grpc_request(rig: ApiRig, path: String, json: String, bearer: String) raises -> ApiRequest:
    """The gRPC call of `path` with the message `request_message` writes from `json`, as an HTTP/2 client sends it."""
    var index = is_method(path).value()
    var message = request_message(index, json.as_bytes())
    var headers = List[Header]()
    headers.append(Header("content-type", "application/grpc"))
    headers.append(Header("te", "trailers"))
    headers.append(Header("authorization", String("Bearer ", bearer)))
    return ApiRequest("POST", path, Surface(Surface.CONTROL), frame(message), headers^, "", Peer(), True)


# Proves: a POST of SetDesired with CI's token answers 200 `application/json` with the stored state as JSON, and the stored state
# equals that of a twin coordinator given the same message over gRPC; the operator methods Exclude and Include answer 200 with the
# entry naming the action, the service and the host.
# Catches: a gateway that maps the path to another rpc, answers another content type, or stores what the gRPC call does not.
def test_gateway_maps_post_package_service_method_to_the_rpc() raises:
    """Proves: SetDesired and the operator methods are the rpc of their path, as the gRPC twin gives them."""
    var over_http = kbf_rig()
    var set = send(over_http, "POST", SET_DESIRED, SET_BODY, Optional[String](ci_token()))
    assert_equal(set.status, 200)
    assert_equal(set.header("content-type").value(), "application/json")
    var body = set.text()
    assert_true('"version":"2.0"' in body)
    # The map's keys come in role-name order (a Rust `Value` compare is order-free), so the members are checked, not their order.
    assert_true('"minUp":{' in body)
    assert_true('"storage":1' in body)
    assert_true('"frontend":0' in body)

    var over_grpc = kbf_rig()
    var answer = grpc_call(over_grpc.api, grpc_request(over_grpc, SET_DESIRED, SET_BODY, ci_token()))
    assert_equal(Int(answer.grpc_status), 0)
    var written = send(over_http, "GET", "/v1/status", "", Optional[String](String(OPERATOR)))
    assert_true("2.0" in written.text())
    assert_equal(written.text(), send(over_grpc, "GET", "/v1/status", "", Optional[String](String(OPERATOR))).text())
    assert_equal(commits(over_http), commits(over_grpc))

    var excluding = kbf_rig()
    var excluded = operator(excluding, EXCLUDE, EXCLUDE_BODY)
    assert_equal(excluded.status, 200)
    assert_true('"action":"exclude"' in excluded.text())
    assert_true('"service":"kbf"' in excluded.text())
    assert_true('"nodeId":"h1"' in excluded.text())
    var included = operator(excluding, INCLUDE, '{"service":"kbf","nodeId":"h1"}')
    assert_equal(included.status, 200)
    assert_true('"action":"include"' in included.text())


# Proves: nothing but a POST of a unary method of the operator package is served: the other HTTP methods of a method path are
# 405 `method_not_allowed`; a path that names no method (the agent's Heartbeat, the daemon's local service, a method that does
# not exist, `/`, `/index.html`, any other path), with POST and with GET, is 404 `not_found`; the heartbeat surface never serves a
# method path; no state changes.
# Catches: a gateway that serves a GET, an agent method, or a path with trailing segments.
def test_gateway_has_no_other_route() raises:
    """Proves: 405 for the other verbs of a method path, 404 for every path that is no method, and no commit."""
    var rig = kbf_rig()
    var before = commits(rig)
    var audited = lines(rig)
    var operator_token = Optional[String](String(OPERATOR))
    for method in ["GET", "PUT", "DELETE", "PATCH", "OPTIONS"]:
        var got = send(rig, method, EXCLUDE, EXCLUDE_BODY, operator_token)
        assert_equal(got.status, 405, method)
        assert_equal(got.text(), '{"error":"method_not_allowed"}', method)
    var paths = List[String]()
    paths.append("/hostkeeper.agent.v1.Coordinator/Heartbeat")
    paths.append("/hostkeeper.local.v1.Admin/Status")
    paths.append("/hostkeeper.operator.v1.Hosts/Nope")
    paths.append("/hostkeeper.operator.v1.Nope/Exclude")
    paths.append("/hostkeeper.operator.v1.Hosts/Exclude/extra")
    paths.append("/hostkeeper.operator.v1.Hosts")
    paths.append("/")
    paths.append("/index.html")
    paths.append("/v1/anything-else")
    for path in paths:
        for method in ["POST", "GET"]:
            var got = send(rig, method, path, EXCLUDE_BODY, operator_token)
            assert_equal(got.status, 404, method + " " + path)
            assert_equal(got.text(), '{"error":"not_found"}', method + " " + path)
    var on_heartbeat = send(rig, "POST", EXCLUDE, EXCLUDE_BODY, operator_token, Surface(Surface.HEARTBEAT))
    assert_equal(on_heartbeat.status, 404)
    assert_equal(commits(rig), before)
    assert_equal(lines(rig), audited)


# Proves: an OPTIONS pre-flight with `Origin` and `Access-Control-Request-Method` is a 405, and no answer (a success, a refusal of the
# credential, a refusal of the body, a 405) carries a header that starts with `access-control-`.
# Catches: a gateway that answers CORS and lets a page of another origin call it.
def test_gateway_sends_no_cors_headers_and_refuses_options() raises:
    """Proves: statuses 405, 200, 401, 400, 405 for the five requests, and no CORS header on any."""
    var rig = kbf_rig()
    var preflight = rig.request("OPTIONS", EXCLUDE, Surface(Surface.CONTROL))
    preflight.headers.append(Header("origin", "https://example.org"))
    preflight.headers.append(Header("access-control-request-method", "POST"))
    preflight.headers.append(Header("access-control-request-headers", "authorization"))
    var options = route(rig.api, preflight^)
    assert_equal(options.status, 405)

    var statuses = List[Int]()
    var cors = has_cors(options)
    statuses.append(options.status)
    var token = Optional[String](String(OPERATOR))
    var none = Optional[String]()
    var sends = List[Tuple[String, String, Optional[String]]]()
    sends.append((String("POST"), String(EXCLUDE_BODY), token.copy()))
    sends.append((String("POST"), String(EXCLUDE_BODY), none.copy()))
    sends.append((String("POST"), String("{"), token.copy()))
    sends.append((String("GET"), String(""), token.copy()))
    for entry in sends:
        var request = rig.request(entry[0], EXCLUDE, Surface(Surface.CONTROL), entry[1], entry[2])
        request.headers.append(Header("origin", "https://example.org"))
        var answer = route(rig.api, request^)
        statuses.append(answer.status)
        cors = cors or has_cors(answer)
    assert_equal(len(statuses), 5)
    assert_equal(statuses[0], 405)
    assert_equal(statuses[1], 200)
    assert_equal(statuses[2], 401)
    assert_equal(statuses[3], 400)
    assert_equal(statuses[4], 405)
    assert_false(cors)


# Proves: a gateway POST of each method of HostGroups is served, not UNIMPLEMENTED: with the operator token List is 200 `{}` and Get,
# Put, Remove and Move are 400 `invalid_request`; with no token and a body that is not JSON all five are 401 `unauthorized` (the
# credential is judged before the body is read). No refusal commits anything.
# Catches: a method missing from the gateway's table, or a credential judged after the body.
def test_gateway_serves_host_groups_and_checks_the_token_first() raises:
    """Proves: the five HostGroups methods answer by their handlers and refuse the anonymous caller first."""
    var rig = kbf_rig()
    var before = commits(rig)
    var audited = lines(rig)
    var unauthorized = refused("UNAUTHENTICATED", "unauthorized")
    var invalid = refused("INVALID_ARGUMENT", "invalid_request")
    var names = List[String]()
    names.append("List")
    names.append("Get")
    names.append("Put")
    names.append("Remove")
    names.append("Move")
    for name in names:
        var path = String("/hostkeeper.operator.v1.HostGroups/", name)
        var with_token = operator(rig, path, "{}")
        if name == "List":
            assert_equal(with_token.status, 200, path)
            assert_equal(with_token.text(), "{}", path)
        else:
            assert_equal(with_token.status, 400, path)
            assert_equal(with_token.text(), invalid, path)
        var without = send(rig, "POST", path, "{", Optional[String]())
        assert_equal(without.status, 401, path)
        assert_equal(without.text(), unauthorized, path)
    assert_equal(commits(rig), before)
    assert_equal(lines(rig), audited)


# Proves: the caller is judged before the body is read and by the rule of the method: no bearer, a wrong one, one of 8193 bytes and
# one of another scheme are 401 `unauthorized`, with a good body and a bad one, on Exclude and on SetDesired (which takes CI's token or
# the operator's); CI's token on an operator method is 403 `forbidden`. No refusal commits anything.
# Catches: a bearer read past its bound, a Basic header taken for a bearer, or CI's token that opens an operator method.
def test_gateway_refuses_a_missing_or_wrong_bearer() raises:
    """Proves: eight kinds of missing or wrong credential are 401 and CI's token on Exclude is 403."""
    var rig = kbf_rig()
    var before = commits(rig)
    var audited = lines(rig)
    var unauthorized = refused("UNAUTHENTICATED", "unauthorized")
    var long = String("x") * (MAX_BEARER_BYTES + 1)
    var cases = List[ApiRequest]()
    cases.append(rig.request("POST", EXCLUDE, Surface(Surface.CONTROL), EXCLUDE_BODY))
    cases.append(rig.request("POST", EXCLUDE, Surface(Surface.CONTROL), EXCLUDE_BODY, Optional[String]("wrong")))
    cases.append(rig.request("POST", EXCLUDE, Surface(Surface.CONTROL), EXCLUDE_BODY, Optional[String](long)))
    var basic = rig.request("POST", EXCLUDE, Surface(Surface.CONTROL), EXCLUDE_BODY)
    basic.headers.append(Header("authorization", "Basic abc"))
    cases.append(basic^)
    cases.append(rig.request("POST", EXCLUDE, Surface(Surface.CONTROL), "not json", Optional[String]("wrong")))
    cases.append(rig.request("POST", SET_DESIRED, Surface(Surface.CONTROL), SET_BODY, Optional[String]("wrong")))
    cases.append(rig.request("POST", SET_DESIRED, Surface(Surface.CONTROL), "not json", Optional[String]("wrong")))
    cases.append(rig.request("POST", SET_DESIRED, Surface(Surface.CONTROL), SET_BODY))
    for n in range(len(cases)):
        var got = route(rig.api, cases[n].copy())
        assert_equal(got.status, 401, String("case ", n))
        assert_equal(got.text(), unauthorized, String("case ", n))
    var ci_on_operator = send(rig, "POST", EXCLUDE, EXCLUDE_BODY, Optional[String](ci_token()))
    assert_equal(ci_on_operator.status, 403)
    assert_equal(ci_on_operator.text(), refused("PERMISSION_DENIED", "forbidden"))
    assert_equal(commits(rig), before)
    assert_equal(lines(rig), audited)


# Proves: a body that is not the method's request as JSON is 400 `INVALID_ARGUMENT` `invalid_request` and commits nothing: text that is
# not JSON, a document followed by anything, two documents, a field the message does not have, a value of the wrong type, a wrong shape
# and an empty body.
# Catches: a lenient reader that drops an unknown field or ignores trailing data.
def test_gateway_refuses_bad_json_and_unknown_fields() raises:
    """Proves: seven malformed bodies are each 400 `invalid_request`."""
    var rig = kbf_rig()
    var before = commits(rig)
    var audited = lines(rig)
    var bodies = List[String]()
    bodies.append("this is not json")
    bodies.append('{"service":"kbf","nodeId":"h1","reason":"gone"} x')
    bodies.append('{"service":"kbf"}{"service":"kbf"}')
    bodies.append('{"service":"kbf","nodeId":"h1","reason":"gone","bogus":1}')
    bodies.append('{"service":5,"nodeId":"h1","reason":"gone"}')
    bodies.append('["kbf"]')
    bodies.append("")
    for body in bodies:
        var got = operator(rig, EXCLUDE, body)
        assert_equal(got.status, 400, body)
        assert_equal(got.text(), refused("INVALID_ARGUMENT", "invalid_request"), body)
    assert_equal(commits(rig), before)
    assert_equal(lines(rig), audited)


# Proves: a request body of 4096 bytes is read and answered, and the same request padded to 4097 bytes is refused `invalid_request`
# before anything is done, so the bound is exactly 4 KiB.
# Catches: an off-by-one in the body limit (4095 or 4098 read).
def test_gateway_body_is_bounded() raises:
    """Proves: 4097 bytes are 400 and change nothing, 4096 bytes are 200 and commit."""
    var rig = kbf_rig()
    var before = commits(rig)
    assert_equal(padded(EXCLUDE_BODY, 4097).byte_length(), 4097)
    var over = operator(rig, EXCLUDE, padded(EXCLUDE_BODY, 4097))
    assert_equal(over.status, 400)
    assert_equal(over.text(), refused("INVALID_ARGUMENT", "invalid_request"))
    assert_equal(commits(rig), before)
    var at = operator(rig, EXCLUDE, padded(EXCLUDE_BODY, 4096))
    assert_equal(at.status, 200, at.text())
    assert_true('"action":"exclude"' in at.text())
    assert_true(commits(rig) != before)


# Proves: `gateway_answer` given a path that names no method answers NOT_FOUND with an empty reason, and neither reads the body nor
# judges a caller (a body that is not JSON and no bearer give the same answer).
# Catches: a gateway that judges the credential of a path it does not serve.
def test_gateway_answer_refuses_a_path_that_is_no_method() raises:
    """Proves: 404 `{"code":"NOT_FOUND","reason":""}` for `POST /`, with the operator token and with none."""
    var rig = kbf_rig()
    var got = gateway_answer(rig.api, rig.request("POST", "/", Surface(Surface.CONTROL), "{}", Optional[String](String(OPERATOR))))
    assert_equal(got.status, 404)
    assert_equal(got.text(), refused("NOT_FOUND", ""))
    var anonymous = gateway_answer(rig.api, rig.request("POST", "/", Surface(Surface.CONTROL), "{", Optional[String]()))
    assert_equal(anonymous.status, 404)
    assert_equal(anonymous.text(), refused("NOT_FOUND", ""))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
