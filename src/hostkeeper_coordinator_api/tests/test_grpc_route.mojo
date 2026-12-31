# =============================================================================
# test_grpc_route.mojo -- what each listener serves, how the router tells a gRPC call from the JSON routes, and the size limits.
# =============================================================================
#
# What this file proves: the heartbeat surface serves the agent's service only, the control surface the operator API
# only, the daemon's local service neither (each answers UNIMPLEMENTED with no message); a gRPC content type over HTTP/1.1 is a JSON
# route, and only `application/grpc...` over HTTP/2 is a gRPC call; only a POST of an operator method is a gateway path; a body that does
# not arrive whole is refused and never waited for; the heartbeat's service limit is one number on both transports, a list over it is
# handled alike, a gRPC message over the limit of its route is refused `OUT_OF_RANGE` with the limit in the message and one at the limit is
# read.
#
# Ports `grpc/tests/listeners.rs` (the_heartbeat_listener_serves_no_operator_method, the_private_listener_serves_no_agent_method,
# the_daemons_local_service_is_served_on_neither_listener, a_grpc_call_over_http_1_1_goes_to_the_json_routes,
# a_grpc_call_over_http_1_1_on_the_private_listener_is_the_gateways, only_a_grpc_content_type_over_http_2_is_a_grpc_call,
# only_a_post_of_an_operator_method_is_a_gateway_path, a_gateway_body_that_never_finishes_is_an_invalid_request) and `grpc/tests/limits.rs`
# (the_wire_and_proto_service_limits_are_one_constant, a_service_list_over_the_limit_is_refused_on_grpc_and_json_alike,
# oversize_grpc_messages_are_refused_at_the_json_limits, enrollment_messages_are_refused_over_eight_kib), and the pending.rs rows that go
# through `grpc_call` (every_method_of_the_retired_mdm_service_answers_unimplemented,
# a_method_the_listener_does_not_serve_answers_unimplemented_with_nothing_else, a_served_method_answers_its_message).
#
# Differences from the Rust: there is no socket and no tokio clock (decision 1), so `a_grpc_body_that_never_finishes_is_deadline_exceeded`
# becomes `a_grpc_body_cut_short_is_refused_and_a_refused_caller_is_judged_first` (a frame that promises ten bytes and carries two is
# refused as it stands; the caller is judged before the body), `a_gateway_body_that_never_finishes_is_an_invalid_request` gives the
# gateway a body the reader delivered short, and `the_in_process_server_has_no_service_the_listeners_do_not_serve` becomes
# `a_service_nobody_serves_is_unimplemented_for_a_caller_with_no_credential`. The gRPC messages that carry facts are written by hand in
# protobuf wire form (`beat_message`), so no message struct is built here.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_testkit.oidc_issuer import NOW, STATIC_ISSUER, TestKey, config_text, good_claims, jwks_of, mint, test_keys
from hostkeeper_wire.identity import SanPrefixes
from hostkeeper_wire.wire import HEARTBEAT_PATH, MAX_HEARTBEAT_BYTES
from hostkeeper_wire.wire_report import MAX_SERVICES
from hostkeeper_coordinator_enrollment.rpc import MAX_MESSAGE_BYTES
from hostkeeper_coordinator_enrollment.enrollment import Enrollment
from hostkeeper_coordinator_enrollment.ops import MemoryOps
from hostkeeper_coordinator_enrollment.random import FixedRandom
from hostkeeper_coordinator_enrollment.testing import enroll_request
from hostkeeper_coordinator_fleet.clock import Time
from hostkeeper_coordinator_groups.testing import UNIX
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.unix_clock import UnixClock
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.testing import HostKey, NOW as ENROLLMENT_NOW, SettableClock as EnrollmentClock, fixture_ca
from hostkeeper_oidc.testing import SettableClock
from hostkeeper_proto.agent import EnrollResponse
from proto_codec import decode_proto, encode_proto

from hostkeeper_coordinator_api.gateway_methods import method_at, method_count
from hostkeeper_coordinator_api.grpc_reply import frame, unframe
from hostkeeper_coordinator_api.enrollment_port import EnrollmentPort
from hostkeeper_coordinator_api.grpc_route import grpc_call
from hostkeeper_coordinator_api.limits import MAX_OPERATOR_BYTES
from hostkeeper_coordinator_api.route import route
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup, built_with
from hostkeeper_coordinator_api.testing_replay import updater_der_in
from hostkeeper_coordinator_api.tokens import OperatorTokens
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Header, Peer, Surface

comptime OPERATOR: StaticString = "operator-token-0123456789abcdef0123456789"
comptime HEARTBEAT: StaticString = "/hostkeeper.agent.v1.Coordinator/Heartbeat"
comptime ENROLL: StaticString = "/hostkeeper.agent.v1.Coordinator/Enroll"
comptime POLL: StaticString = "/hostkeeper.agent.v1.Coordinator/Poll"
comptime RENEW: StaticString = "/hostkeeper.agent.v1.Coordinator/Renew"
comptime ABORT: StaticString = "/hostkeeper.operator.v1.Hosts/Abort"
comptime AUDIT_LIST: StaticString = "/hostkeeper.operator.v1.Audit/List"
comptime KBF: StaticString = '[[service]]\nname = "kbf"\nroles = ["frontend", "storage", "daemon", "mac-daemon"]\n'
comptime GRPC_OK: UInt8 = 0
comptime GRPC_INVALID_ARGUMENT: UInt8 = 3
comptime GRPC_PERMISSION_DENIED: UInt8 = 7
comptime GRPC_OUT_OF_RANGE: UInt8 = 11
comptime GRPC_UNIMPLEMENTED: UInt8 = 12
comptime GRPC_UNAUTHENTICATED: UInt8 = 16


def kbf_rig() raises -> ApiRig:
    """The kbf coordinator of the Rust `served`: legacy service `kbf`, kbf's namespaces, the operator token `OPERATOR`."""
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
    return rig^


def updater(role: String, host: String) raises -> Peer:
    """The peer that holds the certificate of the farm's updater `host` of host role `role`."""
    var prefixes = SanPrefixes.new(String("urn:kbf:role:"), String("urn:kbf:host-role:"))
    return Peer(Optional[List[UInt8]](updater_der_in(role, host, prefixes)), Optional[String]())


def grpc_request(
    path: String,
    message: List[UInt8],
    bearer: Optional[String],
    surface: Surface,
    var peer: Peer = Peer(),
) -> ApiRequest:
    """A gRPC call of `path` over HTTP/2 carrying `message` as one frame."""
    var headers = List[Header]()
    headers.append(Header("content-type", "application/grpc"))
    headers.append(Header("te", "trailers"))
    if bearer:
        headers.append(Header("authorization", String("Bearer ", bearer.value())))
    return ApiRequest("POST", path, surface, frame(message), headers^, "", peer^, True)


def operator_token() -> Optional[String]:
    return Optional[String](String(OPERATOR))


def assert_not_served(mut rig: ApiRig, path: String, surface: Surface, peer: Peer, bearer: Optional[String]) raises:
    """The answer of a gRPC service that is not served where it was called: UNIMPLEMENTED, no message, no body."""
    var answer = grpc_call(rig.api, grpc_request(path, List[UInt8](), bearer, surface, peer.copy()))
    assert_equal(Int(answer.grpc_status), Int(GRPC_UNIMPLEMENTED), path)
    assert_equal(answer.grpc_message, "", path)
    assert_equal(len(answer.body), 0, path)


def json_request(rig: ApiRig, method: String, path: String, body: String, bearer: Optional[String], surface: Surface, grpc_type: Bool = False) -> ApiRequest:
    """An HTTP/1.1 request; `grpc_type` gives it the content type `application/grpc`."""
    var request = rig.request(method, path, surface, body, bearer)
    if grpc_type:
        var kept = List[Header]()
        for header in request.headers:
            if header.name != "content-type":
                kept.append(header.copy())
        kept.append(Header("content-type", "application/grpc"))
        request.headers = kept^
    return request^


def has_cors(response: ApiResponse) -> Bool:
    for header in response.headers:
        if header.name.startswith("access-control-"):
            return True
    return False


# ---- the protobuf of a heartbeat, by hand ---------------------------------------------------------------------------------

def varint(value: Int) -> List[UInt8]:
    var out = List[UInt8]()
    var rest = value
    while True:
        var low = UInt8(rest & 0x7F)
        rest >>= 7
        if rest == 0:
            out.append(low)
            return out^
        out.append(low | 0x80)


def length_delimited(number: Int, data: Span[UInt8, _]) -> List[UInt8]:
    """The field `number` of wire type 2 holding `data`."""
    var out = List[UInt8]()
    out.extend(varint(number * 8 + 2))
    out.extend(varint(len(data)))
    for byte in data:
        out.append(byte)
    return out^


def text_field(number: Int, text: String) -> List[UInt8]:
    return length_delimited(number, text.as_bytes())


def beat_message(names: List[String]) -> List[UInt8]:
    """A `HeartbeatRequest` of an agent that announced `order-v1`, `halt-v1`, `deferred-v1`, `target-v1` and lists a healthy `1.0` of each
    service of `names` (the Rust `proto_message`)."""
    var out = List[UInt8]()
    out.append(0x08)
    out.append(0x01)
    var agent = List[UInt8]()
    agent.extend(text_field(1, "hostkeeper-daemon"))
    agent.extend(text_field(2, "1.0"))
    out.extend(length_delimited(2, agent))
    for feature in ["order-v1", "halt-v1", "deferred-v1", "target-v1"]:
        out.extend(text_field(3, feature))
    for name in names:
        var service = List[UInt8]()
        service.extend(text_field(1, name))
        service.extend(text_field(2, "1.0"))
        service.append(0x18)
        service.append(0x01)
        out.extend(length_delimited(4, service))
    return out^


def beat_json(names: List[String]) -> String:
    """The same heartbeat as the daemon's JSON link sends it: the agent is the top level."""
    var listed = String()
    for n in range(len(names)):
        if n > 0:
            listed += ","
        listed += String('{"name":"', names[n], '","version":"1.0","health":"healthy"}')
    return String(
        '{"platform":"linux-x86_64","version":"1.0","health":"healthy","services":[',
        listed,
        '],"agent_features":["order-v1","halt-v1","deferred-v1","target-v1"],"agent":{"name":"hostkeeper-daemon","version":"1.0"}}',
    )


def services_of(count: Int) -> List[String]:
    """`kbf`, then `s01`, `s02`, ... up to `count` services."""
    var out = List[String]()
    out.append("kbf")
    for n in range(1, count):
        out.append(String("s") + (String("0") if n < 10 else String("")) + String(n))
    return out^


def padded(var message: List[UInt8], total: Int) -> List[UInt8]:
    """`message` with a length-delimited field the message does not define (field 2047), as long as it takes to make the encoding `total`
    bytes."""
    var need = total - len(message)
    if need == 0:
        return message^
    var length = 0
    while 2 + len(varint(length)) + length != need:
        length += 1
    message.append(0xFA)
    message.append(0x7F)
    message.extend(varint(length))
    for _ in range(length):
        message.append(0)
    return message^


# Proves: the heartbeat surface answers UNIMPLEMENTED with no message and no body to every method of the operator API, to a caller that holds
# both an updater's certificate and the operator token.
# Catches: an operator method served where the hosts connect.
def test_the_heartbeat_listener_serves_no_operator_method() raises:
    """Proves: every operator path is not served on the heartbeat surface."""
    var rig = kbf_rig()
    var host = updater("storage", "host-1")
    assert_true(method_count() > 0)
    for i in range(method_count()):
        assert_not_served(rig, method_at(i).path, Surface(Surface.HEARTBEAT), host, operator_token())


# Proves: the control surface answers UNIMPLEMENTED with no message to every method of the agent's service, Heartbeat included, for a caller
# holding both an updater's certificate and the operator token.
# Catches: an agent method served on the operators' listener.
def test_the_private_listener_serves_no_agent_method() raises:
    """Proves: Heartbeat, Enroll, Poll and Renew are not served on the control surface."""
    var rig = kbf_rig()
    var host = updater("storage", "host-1")
    var paths = List[String]()
    paths.append(String(HEARTBEAT))
    paths.append(String(ENROLL))
    paths.append(String(POLL))
    paths.append(String(RENEW))
    for path in paths:
        assert_not_served(rig, path, Surface(Surface.CONTROL), host, operator_token())


# Proves: the daemon's local service is served on neither surface, and neither is a service that does not exist or a path with no method
# (one with no slash at all, and the operator API's service path with no method after it).
# Catches: the local admin service reachable over the network.
def test_the_daemons_local_service_is_served_on_neither_listener() raises:
    """Proves: each path, on both surfaces, is UNIMPLEMENTED with no message."""
    var rig = kbf_rig()
    var host = updater("storage", "host-1")
    var paths = List[String]()
    paths.append("/hostkeeper.local.v1.Admin/Status")
    paths.append("/hostkeeper.local.v1.Admin/Abort")
    paths.append("/hostkeeper.local.v1.Admin/ClearRecord")
    paths.append("/no.such.v1.Service/Method")
    paths.append("/nomethod")
    paths.append("/hostkeeper.operator.v1.Releases")
    paths.append("/")
    for path in paths:
        assert_not_served(rig, path, Surface(Surface.HEARTBEAT), host, operator_token())
        assert_not_served(rig, path, Surface(Surface.CONTROL), host, operator_token())


# Proves: all 15 methods of the retired Mdm service answer UNIMPLEMENTED with an empty message on the control surface, with the operator
# token and with none (the refusal comes before any credential is looked at).
# Catches: a method of Mdm served again, or an answer that differs by credential.
def test_every_method_of_the_retired_mdm_service_answers_unimplemented() raises:
    """Proves: the table holds 15 Mdm methods and each is UNIMPLEMENTED with and without the token."""
    var rig = kbf_rig()
    var found = 0
    for i in range(method_count()):
        var method = method_at(i)
        if method.service != "Mdm":
            continue
        found += 1
        assert_not_served(rig, method.path, Surface(Surface.CONTROL), Peer(), operator_token())
        assert_not_served(rig, method.path, Surface(Surface.CONTROL), Peer(), Optional[String]())
    assert_equal(found, 15)


# Proves: the methods of HostGroups on the heartbeat surface and a method of a service that does not exist on the control surface answer
# UNIMPLEMENTED with an empty message and no body, with the operator token and with none.
# Catches: a service that is served on the wrong listener, or one that answers a caller with no credential differently.
def test_a_method_the_listener_does_not_serve_answers_unimplemented_with_nothing_else() raises:
    """Proves: five HostGroups paths on the heartbeat surface and an invented service on the control one, each credential."""
    var rig = kbf_rig()
    var paths = List[String]()
    for name in ["List", "Get", "Put", "Remove", "Move"]:
        paths.append(String("/hostkeeper.operator.v1.HostGroups/", name))
    for path in paths:
        assert_not_served(rig, path, Surface(Surface.HEARTBEAT), Peer(), operator_token())
        assert_not_served(rig, path, Surface(Surface.HEARTBEAT), Peer(), Optional[String]())
    var invented = String("/hostkeeper.operator.v1.NoSuchService/List")
    assert_not_served(rig, invented, Surface(Surface.CONTROL), Peer(), operator_token())
    assert_not_served(rig, invented, Surface(Surface.CONTROL), Peer(), Optional[String]())


# Proves: a served method answers its message, so UNIMPLEMENTED above is not what an empty request gets everywhere: Releases.Status with the
# operator token is OK with a message body.
# Catches: a dispatch that answers every operator path UNIMPLEMENTED.
def test_a_served_method_answers_its_message() raises:
    """Proves: `Releases.Status` is gRPC status 0 with a framed body."""
    var rig = kbf_rig()
    var answer = grpc_call(rig.api, grpc_request("/hostkeeper.operator.v1.Releases/Status", List[UInt8](), operator_token(), Surface(Surface.CONTROL)))
    assert_equal(Int(answer.grpc_status), Int(GRPC_OK))
    assert_equal(answer.grpc_message, "")
    assert_true(len(answer.body) >= 5)


# Proves: a gRPC content type over HTTP/1.1 does not make a gRPC call: on the heartbeat surface the heartbeat's gRPC path is a path the JSON
# routes do not have (404 `{"error":"not_found"}` as `application/json`, no `grpc-status`), and the same request over HTTP/2 is a gRPC call and
# gets the gRPC refusal PERMISSION_DENIED `forbidden`.
# Catches: an HTTP/1.1 request taken for gRPC.
def test_a_grpc_call_over_http_1_1_goes_to_the_json_routes() raises:
    """Proves: HTTP/1.1 is JSON (404), HTTP/2 is gRPC (PERMISSION_DENIED `forbidden`)."""
    var rig = kbf_rig()
    var over_h1 = json_request(rig, "POST", HEARTBEAT, "", Optional[String](), Surface(Surface.HEARTBEAT), True)
    over_h1.body = frame(List[UInt8]())
    var answer = route(rig.api, over_h1^)
    assert_equal(answer.status, 404)
    assert_equal(answer.header("content-type").value(), "application/json")
    assert_false(Bool(answer.header("grpc-status")))
    assert_equal(answer.text(), '{"error":"not_found"}')

    var over_h2 = grpc_call(rig.api, grpc_request(HEARTBEAT, List[UInt8](), Optional[String](), Surface(Surface.HEARTBEAT)))
    assert_equal(Int(over_h2.grpc_status), Int(GRPC_PERMISSION_DENIED))
    assert_equal(over_h2.grpc_message, "forbidden")


# Proves: on the control surface a gRPC content type over HTTP/1.1 is read by the JSON gateway: the framed body is not the method's request as
# JSON, so with the token the answer is 400 `invalid_request` as JSON (no `grpc-status`), without it 401 `unauthorized`, and `GET /v1/status`
# with that content type answers as it always did.
# Catches: an HTTP/1.1 gRPC-typed request served as gRPC, or a frozen route that changes with the content type.
def test_a_grpc_call_over_http_1_1_on_the_private_listener_is_the_gateways() raises:
    """Proves: 400 `invalid_request`, 401 `unauthorized`, and 200 for the status route."""
    var rig = kbf_rig()
    var with_token = json_request(rig, "POST", ABORT, "", operator_token(), Surface(Surface.CONTROL), True)
    with_token.body = frame(List[UInt8]())
    var answered = route(rig.api, with_token^)
    assert_equal(answered.status, 400)
    assert_equal(answered.header("content-type").value(), "application/json")
    assert_false(Bool(answered.header("grpc-status")))
    assert_equal(answered.text(), '{"code":"INVALID_ARGUMENT","reason":"invalid_request"}')

    var without = json_request(rig, "POST", ABORT, "", Optional[String](), Surface(Surface.CONTROL), True)
    without.body = frame(List[UInt8]())
    var refused = route(rig.api, without^)
    assert_equal(refused.status, 401)
    assert_equal(refused.text(), '{"code":"UNAUTHENTICATED","reason":"unauthorized"}')

    var status = route(rig.api, json_request(rig, "GET", "/v1/status", "", operator_token(), Surface(Surface.CONTROL), True))
    assert_equal(status.status, 200)
    assert_equal(status.header("content-type").value(), "application/json")


# Proves: over HTTP/2 only a content type that begins `application/grpc` makes a gRPC call: `application/grpc+proto` does, and no content type
# or `application/json` leaves the request to the JSON routes (the heartbeat route's 403 `{"error":"forbidden"}` for a caller with no
# certificate, no `grpc-status`).
# Catches: a content-type match that is too loose or too strict.
def test_only_a_grpc_content_type_over_http_2_is_a_grpc_call() raises:
    """Proves: `+proto` is gRPC, no type and JSON are the JSON route's 403."""
    var rig = kbf_rig()
    var proto = grpc_request(HEARTBEAT, List[UInt8](), Optional[String](), Surface(Surface.HEARTBEAT))
    proto.headers = List[Header]()
    proto.headers.append(Header("content-type", "application/grpc+proto"))
    var answer = grpc_call(rig.api, proto^)
    assert_equal(Int(answer.grpc_status), Int(GRPC_PERMISSION_DENIED))
    assert_equal(answer.grpc_message, "forbidden")

    var types = List[Optional[String]]()
    types.append(Optional[String]())
    types.append(Optional[String]("application/json"))
    for content_type in types:
        var json = ApiRequest("POST", HEARTBEAT_PATH, Surface(Surface.HEARTBEAT), List[UInt8](), List[Header](), "", Peer(), True)
        if content_type:
            json.headers.append(Header("content-type", content_type.value()))
        var got = route(rig.api, json^)
        assert_equal(got.status, 403)
        assert_false(Bool(got.header("grpc-status")))
        assert_equal(got.text(), '{"error":"forbidden"}')


# Proves: on the control surface a method of the operator API other than POST is 405 `method_not_allowed` with no CORS header, a path of the
# agent's or the local package is no gateway path (404 `not_found`), and on the heartbeat surface no path of the operator API is a route (404).
# Catches: a gateway that answers GET or serves another package.
def test_only_a_post_of_an_operator_method_is_a_gateway_path() raises:
    """Proves: GET and OPTIONS are 405 without CORS; the other packages and the other surface are 404."""
    var rig = kbf_rig()
    for method in ["GET", "OPTIONS"]:
        var got = route(rig.api, json_request(rig, method, ABORT, "", operator_token(), Surface(Surface.CONTROL)))
        assert_equal(got.status, 405, method)
        assert_false(has_cors(got), method)
        assert_equal(got.text(), '{"error":"method_not_allowed"}', method)
    var cases = List[Tuple[Surface, String]]()
    cases.append((Surface(Surface.CONTROL), String(HEARTBEAT)))
    cases.append((Surface(Surface.CONTROL), String("/hostkeeper.local.v1.Admin/Status")))
    cases.append((Surface(Surface.HEARTBEAT), String(ABORT)))
    for entry in cases:
        var got = route(rig.api, json_request(rig, "POST", entry[1], "", operator_token(), entry[0]))
        assert_equal(got.status, 404, entry[1])
        assert_equal(got.text(), '{"error":"not_found"}', entry[1])


# Proves: a gateway body the reader delivered short (`{` and no more) is 400 `invalid_request`, not a wait.
# Catches: a gateway that parses what it has as if it were whole, or hangs for the rest.
def test_a_gateway_body_that_never_finishes_is_an_invalid_request() raises:
    """Proves: the one-byte body `{` is 400 `invalid_request` with the operator token."""
    var rig = kbf_rig()
    var got = route(rig.api, json_request(rig, "POST", ABORT, "{", operator_token(), Surface(Surface.CONTROL)))
    assert_equal(got.status, 400)
    assert_equal(got.text(), '{"code":"INVALID_ARGUMENT","reason":"invalid_request"}')


# Proves: a gRPC frame that promises ten bytes and carries two is refused as it stands (never waited for): with the operator token the call is
# not OK, and with no token it is UNAUTHENTICATED `unauthorized` (the caller is judged before the body is looked at); a call that arrives whole is answered.
# Catches: a call that hangs on a short body, or one that tells a caller with no token about its body. The Rust test holds the connection on the
# clock; the Mojo core has no socket and no clock to hold it with (decision 1).
def test_a_grpc_body_cut_short_is_refused_and_a_refused_caller_is_judged_first() raises:
    """Proves: a promised-ten, carried-two frame is refused; the anonymous caller is `unauthorized` first; a whole call is answered."""
    var rig = kbf_rig()
    var cut = List[UInt8]()
    cut.append(0)
    cut.append(0)
    cut.append(0)
    cut.append(0)
    cut.append(10)
    cut.append(1)
    cut.append(2)
    var with_token = grpc_request(ABORT, List[UInt8](), operator_token(), Surface(Surface.CONTROL))
    with_token.body = cut.copy()
    var answer = grpc_call(rig.api, with_token^)
    assert_true(answer.grpc_status != GRPC_OK)
    var without = grpc_request(ABORT, List[UInt8](), Optional[String](), Surface(Surface.CONTROL))
    without.body = cut^
    var refused = grpc_call(rig.api, without^)
    assert_equal(Int(refused.grpc_status), Int(GRPC_UNAUTHENTICATED))
    assert_equal(refused.grpc_message, "unauthorized")
    var whole = grpc_call(rig.api, grpc_request(ABORT, List[UInt8](), operator_token(), Surface(Surface.CONTROL)))
    assert_true(whole.grpc_status != 4)


# Proves: a service nobody serves is UNIMPLEMENTED with no message even for a caller with no credential at all and no certificate (the Rust
# in-process server has no such service; the Mojo core has no in-process server, only the dispatch).
# Catches: a dispatch that answers a path of a service it does not have by a credential check.
def test_a_service_nobody_serves_is_unimplemented_for_a_caller_with_no_credential() raises:
    """Proves: `/hostkeeper.local.v1.Admin/Status` with nothing is UNIMPLEMENTED."""
    var rig = kbf_rig()
    assert_not_served(rig, "/hostkeeper.local.v1.Admin/Status", Surface(Surface.CONTROL), Peer(), Optional[String]())


# Proves: the service limit of a heartbeat is one number on both transports: the wire's MAX_SERVICES is 16, a list of that many services is
# answered over JSON and over gRPC alike, and one more is refused on both (JSON 400 `bad_request`, gRPC INVALID_ARGUMENT `invalid_heartbeat`).
# Catches: a limit that is 16 on one transport and 17 on the other.
def test_the_wire_and_proto_service_limits_are_one_constant() raises:
    """Proves: 16 services are answered both ways and 17 are refused both ways."""
    assert_equal(MAX_SERVICES, 16)
    var json_rig = kbf_rig()
    var grpc_rig = kbf_rig()
    var who = updater("daemon", "d1")
    var at_the_limit = services_of(MAX_SERVICES)
    var json_at = route(json_rig.api, ApiRequest("POST", HEARTBEAT_PATH, Surface(Surface.HEARTBEAT), List[UInt8](beat_json(at_the_limit).as_bytes()), List[Header](), "", who.copy(), False))
    assert_equal(json_at.status, 200, json_at.text())
    var grpc_at = grpc_call(grpc_rig.api, grpc_request(HEARTBEAT, beat_message(at_the_limit), Optional[String](), Surface(Surface.HEARTBEAT), who.copy()))
    assert_equal(Int(grpc_at.grpc_status), Int(GRPC_OK), grpc_at.grpc_message)

    var over = services_of(MAX_SERVICES + 1)
    var json_over = route(json_rig.api, ApiRequest("POST", HEARTBEAT_PATH, Surface(Surface.HEARTBEAT), List[UInt8](beat_json(over).as_bytes()), List[Header](), "", who.copy(), False))
    assert_equal(json_over.status, 400)
    assert_equal(json_over.text(), '{"error":"bad_request"}')
    var grpc_over = grpc_call(grpc_rig.api, grpc_request(HEARTBEAT, beat_message(over), Optional[String](), Surface(Surface.HEARTBEAT), who.copy()))
    assert_equal(Int(grpc_over.grpc_status), Int(GRPC_INVALID_ARGUMENT))
    assert_equal(grpc_over.grpc_message, "invalid_heartbeat")


# Proves: a service list over the limit is handled the same way on both transports: a host that announced no `order-v1` (its `kbf` entry is the
# top level) is still recorded as a host of the legacy service with the same facts and each coordinator counts one dropped list; a host that
# announced `order-v1` is refused on each and each counts a second dropped list.
# Catches: a list that is dropped whole on one transport and cut at the limit on the other.
def test_a_service_list_over_the_limit_is_refused_on_grpc_and_json_alike() raises:
    """Proves: both coordinators hear d1 as a daemon, count one dropped list, then refuse the announced list and count two."""
    var json_rig = kbf_rig()
    var grpc_rig = kbf_rig()
    var who = updater("daemon", "d1")
    var others = List[String]()
    for n in range(1, MAX_SERVICES + 2):
        others.append(String("s") + (String("0") if n < 10 else String("")) + String(n))
    var listed = String()
    for n in range(len(others)):
        if n > 0:
            listed += ","
        listed += String('{"name":"', others[n], '","version":"1.0","health":"healthy"}')
    var legacy_json = String('{"platform":"linux-x86_64","version":"1.0","health":"healthy","services":[', listed, "]}")
    var json_answer = route(json_rig.api, ApiRequest("POST", HEARTBEAT_PATH, Surface(Surface.HEARTBEAT), List[UInt8](legacy_json.as_bytes()), List[Header](), "", who.copy(), False))
    assert_equal(json_answer.status, 200, "the heartbeat is answered")
    var message = List[UInt8]()
    message.append(0x08)
    message.append(0x01)
    var kbf = List[UInt8]()
    kbf.extend(text_field(1, "kbf"))
    kbf.extend(text_field(2, "1.0"))
    kbf.append(0x18)
    kbf.append(0x01)
    message.extend(length_delimited(4, kbf))
    for name in others:
        var one = List[UInt8]()
        one.extend(text_field(1, name))
        one.extend(text_field(2, "1.0"))
        one.append(0x18)
        one.append(0x01)
        message.extend(length_delimited(4, one))
    var grpc_answer = grpc_call(grpc_rig.api, grpc_request(HEARTBEAT, message, Optional[String](), Surface(Surface.HEARTBEAT), who.copy()))
    assert_equal(Int(grpc_answer.grpc_status), Int(GRPC_OK), "the heartbeat is answered")
    var json_status = route(json_rig.api, json_request(json_rig, "GET", "/v1/status", "", operator_token(), Surface(Surface.CONTROL))).text()
    var grpc_status = route(grpc_rig.api, json_request(grpc_rig, "GET", "/v1/status", "", operator_token(), Surface(Surface.CONTROL))).text()
    assert_true('"node_id":"d1"' in json_status)
    assert_true('"node_id":"d1"' in grpc_status)
    assert_true('"services_dropped":1' in json_status)
    assert_true('"services_dropped":1' in grpc_status)

    var announced = services_of(MAX_SERVICES + 1)
    var json_refused = route(json_rig.api, ApiRequest("POST", HEARTBEAT_PATH, Surface(Surface.HEARTBEAT), List[UInt8](beat_json(announced).as_bytes()), List[Header](), "", who.copy(), False))
    var grpc_refused = grpc_call(grpc_rig.api, grpc_request(HEARTBEAT, beat_message(announced), Optional[String](), Surface(Surface.HEARTBEAT), who.copy()))
    assert_equal(json_refused.status, 400)
    assert_equal(Int(grpc_refused.grpc_status), Int(GRPC_INVALID_ARGUMENT))
    var json_after = route(json_rig.api, json_request(json_rig, "GET", "/v1/status", "", operator_token(), Surface(Surface.CONTROL))).text()
    var grpc_after = route(grpc_rig.api, json_request(grpc_rig, "GET", "/v1/status", "", operator_token(), Surface(Surface.CONTROL))).text()
    assert_true('"services_dropped":2' in json_after)
    assert_true('"services_dropped":2' in grpc_after)


# Proves: the size of a message is the same on every method: a heartbeat of the limit (16 KiB) and one byte under are read, one over is refused
# OUT_OF_RANGE with "the limit is: 16384 bytes" in the message; an operator call (`Audit.List`) is read at 4096 and 4095 bytes and refused over,
# with "the limit is: 4096 bytes".
# Catches: a limit that is off by one, or a message that names no limit.
def test_oversize_grpc_messages_are_refused_at_the_json_limits() raises:
    """Proves: 16 KiB and 4 KiB are the limits of the heartbeat and the operator call, to the byte."""
    assert_equal(MAX_HEARTBEAT_BYTES, 16 * 1024)
    assert_equal(MAX_MESSAGE_BYTES, 8 * 1024)
    assert_equal(MAX_OPERATOR_BYTES, 4 * 1024)
    var rig = kbf_rig()
    var who = updater("daemon", "d1")
    var names = List[String]()
    names.append("kbf")
    var beat = beat_message(names)
    for under in [MAX_HEARTBEAT_BYTES - 1, MAX_HEARTBEAT_BYTES]:
        var message = padded(beat.copy(), under)
        assert_equal(len(message), under)
        var reply = grpc_call(rig.api, grpc_request(HEARTBEAT, message^, Optional[String](), Surface(Surface.HEARTBEAT), who.copy()))
        assert_equal(Int(reply.grpc_status), Int(GRPC_OK), String(under, " bytes"))
    var over = grpc_call(rig.api, grpc_request(HEARTBEAT, padded(beat^, MAX_HEARTBEAT_BYTES + 1), Optional[String](), Surface(Surface.HEARTBEAT), who.copy()))
    assert_equal(Int(over.grpc_status), Int(GRPC_OUT_OF_RANGE))
    assert_true("the limit is: 16384 bytes" in over.grpc_message, over.grpc_message)

    for under in [MAX_OPERATOR_BYTES - 1, MAX_OPERATOR_BYTES]:
        var reply = grpc_call(rig.api, grpc_request(AUDIT_LIST, padded(List[UInt8](), under), operator_token(), Surface(Surface.CONTROL)))
        assert_equal(Int(reply.grpc_status), Int(GRPC_OK), String(under, " bytes"))
    var audit_over = grpc_call(rig.api, grpc_request(AUDIT_LIST, padded(List[UInt8](), MAX_OPERATOR_BYTES + 1), operator_token(), Surface(Surface.CONTROL)))
    assert_equal(Int(audit_over.grpc_status), Int(GRPC_OUT_OF_RANGE))
    assert_true("the limit is: 4096 bytes" in audit_over.grpc_message, audit_over.grpc_message)


# Proves: the size of an enrollment message: Enroll at 8 KiB is read and answered (the request id is the key's hash), Poll and Renew at 8 KiB are
# read (and refused for what they say, not their size: NOT_FOUND `unknown_request`, PERMISSION_DENIED `forbidden`), and each of the three one byte
# over is refused OUT_OF_RANGE with "the limit is: 8192 bytes".
# Catches: an enrollment message read past 8 KiB, or a limit applied before the certificate is judged.
def test_enrollment_messages_are_refused_over_eight_kib() raises:
    """Proves: 8192 bytes are read by Enroll, Poll and Renew and 8193 are OUT_OF_RANGE on each."""
    var enrollment_clock = EnrollmentClock(ENROLLMENT_NOW)
    var enrollment = Enrollment[MemoryRecords, EnrollmentClock, MemoryOps, FixedRandom](
        EnrollmentStore[MemoryRecords](MemoryRecords()),
        fixture_ca(enrollment_clock),
        enrollment_clock.copy(),
        MemoryOps(),
        FixedRandom(),
    )
    var setup = RigSetup()
    setup.services_text = String(KBF)
    setup.legacy = Optional[String]("kbf")
    setup.role_prefix = String("urn:kbf:role:")
    setup.host_role_prefix = String("urn:kbf:host-role:")
    var fake = Fake()
    var time = Time.manual(UNIX)
    time.advance_secs(2000)
    var unix = UnixClock.fixed(UNIX + 2000)
    var api = built_with(fake, time, unix, EnrollmentPort(enrollment^), SettableClock(setup.ci_now), setup)
    var key = HostKey.new()
    var enroll = encode_proto(enroll_request(key, "machine-1"))
    var poll = List[UInt8]()
    var renew = List[UInt8]()
    var at = grpc_call(api, grpc_request(ENROLL, padded(enroll.copy(), MAX_MESSAGE_BYTES), Optional[String](), Surface(Surface.HEARTBEAT)))
    assert_equal(Int(at.grpc_status), Int(GRPC_OK), at.grpc_message)
    var enrolled = decode_proto[EnrollResponse](unframe(at.body))
    assert_equal(enrolled.request_id, key.key_hash().to_hex())
    var polled = grpc_call(api, grpc_request(POLL, padded(poll.copy(), MAX_MESSAGE_BYTES), Optional[String](), Surface(Surface.HEARTBEAT)))
    assert_equal(Int(polled.grpc_status), 5)
    assert_equal(polled.grpc_message, "unknown_request")
    var renewed = grpc_call(api, grpc_request(RENEW, padded(renew.copy(), MAX_MESSAGE_BYTES), Optional[String](), Surface(Surface.HEARTBEAT)))
    assert_equal(Int(renewed.grpc_status), Int(GRPC_PERMISSION_DENIED))
    assert_equal(renewed.grpc_message, "forbidden")
    var paths = List[String]()
    paths.append(String(ENROLL))
    paths.append(String(POLL))
    paths.append(String(RENEW))
    var messages = List[List[UInt8]]()
    messages.append(enroll^)
    messages.append(poll^)
    messages.append(renew^)
    for n in range(3):
        var over = grpc_call(api, grpc_request(paths[n], padded(messages[n].copy(), MAX_MESSAGE_BYTES + 1), Optional[String](), Surface(Surface.HEARTBEAT)))
        assert_equal(Int(over.grpc_status), Int(GRPC_OUT_OF_RANGE), paths[n])
        assert_true("the limit is: 8192 bytes" in over.grpc_message, paths[n] + ": " + over.grpc_message)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
