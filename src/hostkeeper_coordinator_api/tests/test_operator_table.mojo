# =============================================================================
# test_operator_table.mojo -- the method table of the operator API and its dispatch (operator_table.mojo).
# =============================================================================
#
# What this file proves: every method of the table that this branch serves answers something other than UNIMPLEMENTED; the methods of steps
# H12 (and the retired `Mdm`) answer UNIMPLEMENTED with an empty message and no response message, with and without a credential;
# a method the listener does not serve answers the same; every served method refuses a call admitted for no one and a CI caller as the
# credential rules say; and a served method answers its message.
#
# Ports (crates/hostkeeper-coordinator/src/grpc/tests/pending.rs, all seven tests):
#   no_method_is_pending_and_the_served_methods_are_in_the_descriptor_set
#       -> the_pending_table_lists_exactly_the_methods_of_step_h12_and_the_retired_mdm (decision 5: Rust's `PENDING` is empty,
#          Mojo's is the transitional list of the methods of step H12, which that step shrinks; the methods of Ssh and Console left it in step H13),
#   every_rpc_answers_something_other_than_unimplemented (the operator methods; the agent's are in test_grpc_route),
#   every_method_of_the_retired_mdm_service_answers_unimplemented, every_pending_method_answers_unimplemented,
#   a_method_the_listener_does_not_serve_answers_unimplemented_with_nothing_else, the_check_finds_a_method_the_table_does_not_know,
#   a_served_method_answers_its_message.
# Not portable, with the reason (T7: the difference is tested, not dropped): grpc/tests/readme_status.rs (5 tests:
#   readme_unimplemented_methods_match_pending, only_methods_of_marked_sentences_are_read, unmarked_readme_names_nothing_and_last_sentence_counts,
#   pending_paths_read_as_service_dot_method, comparison_fails_on_either_side_with_both_sets). The Rust README names as `UNIMPLEMENTED` exactly
#   `PENDING`, which is empty in Rust (grpc/mod.rs:127), and the Rust test reads the repository README at compile time; the Mojo table is a
#   superset the later step (H12) shrinks, and the test that keeps the table honest is
#   the_pending_table_lists_exactly_the_methods_of_step_h12_and_the_retired_mdm, which names every method.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import decode_proto

from hostkeeper_oidc import AllowList, Verified
from hostkeeper_testkit.oidc_issuer import NOW, STATIC_ISSUER, config_text, good_claims, jwks_of, mint, test_keys

from hostkeeper_proto.operator import StatusResponse

from hostkeeper_coordinator_fleet.caller import Caller, Operator, TokenName
from hostkeeper_coordinator_groups.trusted_match import import_allow_list
from hostkeeper_decide.testing import KBF_ENTRY, LEGACY

from hostkeeper_coordinator_api.gateway_methods import is_method, method_at, method_count
from hostkeeper_coordinator_api.grpc_reply import frame
from hostkeeper_coordinator_api.grpc_route import grpc_call
from hostkeeper_coordinator_api.grpc_status import (
    GRPC_OK,
    GRPC_PERMISSION_DENIED,
    GRPC_UNAUTHENTICATED,
    GRPC_UNIMPLEMENTED,
    GrpcAnswer,
)
from hostkeeper_coordinator_api.operator_admit import Admitted
from hostkeeper_coordinator_api.operator_table import is_pending, operator_call, operator_grpc, pending_paths
from hostkeeper_coordinator_api.sessions import SessionView
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup, TestApi
from hostkeeper_coordinator_api.tokens import OperatorTokens
from hostkeeper_coordinator_api.types import ApiRequest, Header, Peer, Surface

comptime OPERATOR: StaticString = "operator-token-0123456789abcdef0123456789"
comptime STATUS: StaticString = "/hostkeeper.operator.v1.Releases/Status"
comptime PREFIX: StaticString = "/hostkeeper.operator.v1."


def _rig() raises -> ApiRig:
    """A coordinator that manages kbf (the legacy service), has the operator token `OPERATOR` and trusts CI's token."""
    var setup = RigSetup()
    setup.services_text = String(KBF_ENTRY)
    setup.legacy = Optional[String](String(LEGACY))
    setup.allow_text = config_text(String(STATIC_ISSUER))
    setup.jwks_text = jwks_of(test_keys())
    setup.ci_now = NOW
    var rig = ApiRig(setup^)
    rig.api.tokens = OperatorTokens.single(String(OPERATOR))
    rig.api.coordinator.listed_publishers = import_allow_list(
        AllowList.parse(config_text(String(STATIC_ISSUER))), Optional[String](String(LEGACY))
    )
    return rig^


def _operator() -> Optional[String]:
    return Optional[String](String(OPERATOR))


def _grpc_request(path: String, bearer: Optional[String], surface: Surface) -> ApiRequest:
    """A gRPC call over HTTP/2 of `path` carrying the empty message."""
    var headers = List[Header]()
    headers.append(Header("content-type", "application/grpc"))
    if bearer:
        headers.append(Header("authorization", String("Bearer ", bearer.value())))
    var empty = List[UInt8]()
    return ApiRequest("POST", path, surface, frame(Span(empty)), headers^, "", Peer(), True)


def _call(mut api: TestApi, path: String, bearer: Optional[String]) -> GrpcAnswer:
    """The empty-message call of `path` on the private listener's gRPC path."""
    return operator_grpc(api, path, _grpc_request(path, bearer, Surface(Surface.CONTROL)))


def _has(names: List[String], name: String) -> Bool:
    for i in range(len(names)):
        if names[i] == name:
            return True
    return False


def _served_paths() -> List[String]:
    var out = List[String]()
    for i in range(method_count()):
        var method = method_at(i)
        if method.service == "Mdm" or is_pending(method.path):
            continue
        out.append(method.path.copy())
    return out^


def _is_unimplemented_alone(answer: GrpcAnswer) -> Bool:
    """UNIMPLEMENTED with an empty message and no response message."""
    return answer.status.code == GRPC_UNIMPLEMENTED and answer.status.message == "" and len(answer.body) == 0


def _unserved(mut api: TestApi, paths: List[String], excused: List[String]) -> List[String]:
    """The path of each of `paths` that answers UNIMPLEMENTED to an empty request with the operator's token and is not `excused`."""
    var found = List[String]()
    for i in range(len(paths)):
        var answer = _call(api, paths[i], _operator())
        if answer.status.code == GRPC_UNIMPLEMENTED and not _has(excused, paths[i]):
            found.append(paths[i].copy())
    return found^


def _methods_of(service: String, *names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(String(PREFIX, service, "/", name))
    return out^


# Proves: the pending table lists exactly the 12 methods of step H12 (Alerts, Maintenance, Xcode, Hardware), each a method of the table, the methods of Ssh and Console (served since step H13) are not listed,
# `Ssh/Tunnel` (a stream the h2 serve of step H14 carries) is in no table, none of the 15 methods of the retired `Mdm` is listed (they answer UNIMPLEMENTED as a service the listener does
# not serve), and the methods of `HostGroups` and `Hosts` are served, so a path misspelt here or a method the table drops cannot hide.
# Catches: a method of a later step that is served by accident, a served method listed as pending, or a pending path that is no method.
def test_the_pending_table_lists_exactly_the_methods_of_step_h12_and_the_retired_mdm() raises:
    """Proves: the 12 pending paths are exactly those of four services, all in the method table, and Mdm, HostGroups, Ssh and Console are not."""
    var expected = List[String]()
    for path in _methods_of("Alerts", "List", "Acknowledge", "Rebaseline"):
        expected.append(path.copy())
    for path in _methods_of("Maintenance", "Schedule", "List", "Get", "Cancel", "RetryHost", "PutBack"):
        expected.append(path.copy())
    for path in _methods_of("Xcode", "List", "Remove"):
        expected.append(path.copy())
    for path in _methods_of("Hardware", "Log"):
        expected.append(path.copy())
    assert_equal(len(expected), 12)
    var pending = pending_paths()
    assert_equal(len(pending), 12)
    for i in range(len(expected)):
        assert_true(_has(pending, expected[i]), expected[i])
        assert_true(Bool(is_method(expected[i])), expected[i])
        assert_true(is_pending(expected[i]), expected[i])
    for path in _methods_of("Ssh", "SignUserCert", "HostKeys", "PinHostKeys", "Revoke"):
        assert_true(Bool(is_method(path)), path)
        assert_false(is_pending(path), path)
    for path in _methods_of("Console", "Open", "Power", "SetBootDevice", "List", "Close", "Probe"):
        assert_true(Bool(is_method(path)), path)
        assert_false(is_pending(path), path)
    assert_false(Bool(is_method(String(PREFIX, "Ssh/Tunnel"))))
    assert_false(is_pending(String(PREFIX, "Ssh/Tunnel")))
    var mdm = 0
    for i in range(method_count()):
        var method = method_at(i)
        if method.service == "Mdm":
            mdm += 1
            assert_false(is_pending(method.path), method.path)
    assert_equal(mdm, 15)
    for path in _methods_of("HostGroups", "List", "Get", "Put", "Remove", "Move"):
        assert_true(Bool(is_method(path)), path)
        assert_false(is_pending(path), path)
    assert_false(is_pending(String(STATUS)))
    assert_false(is_pending(String(PREFIX, "NoSuchService/List")))
    assert_false(is_pending(String(PREFIX, "Hosts")))


# Proves: no served method of the table (the operator API but the pending ones and `Mdm`) answers UNIMPLEMENTED to an empty request with
# the operator's token, and the table is not empty, so the check called something.
# Catches: a method added to the table with no adapter behind it, which would answer UNIMPLEMENTED unnoticed.
def test_every_rpc_answers_something_other_than_unimplemented() raises:
    """Proves: no served path answers UNIMPLEMENTED, and there are served paths."""
    var rig = _rig()
    var paths = _served_paths()
    assert_true(len(paths) > 0)
    assert_equal(len(_unserved(rig.api, paths, pending_paths())), 0)


# Proves: every method of the retired `Mdm` service, which the table still lists (a service that shipped is never taken away) but no
# coordinator serves, answers UNIMPLEMENTED with an empty message and no response message, with the operator token and with none.
# Catches: a coordinator that serves a method of `Mdm` again, or one that answers a caller without a credential differently.
def test_every_method_of_the_retired_mdm_service_answers_unimplemented() raises:
    """Proves: 15 Mdm methods answer UNIMPLEMENTED alone with and without the operator token."""
    var rig = _rig()
    var methods = List[String]()
    for i in range(method_count()):
        var method = method_at(i)
        if method.service == "Mdm":
            methods.append(method.path.copy())
    assert_equal(len(methods), 15)
    for i in range(len(methods)):
        assert_true(_is_unimplemented_alone(_call(rig.api, methods[i], _operator())), methods[i])
        assert_true(_is_unimplemented_alone(_call(rig.api, methods[i], Optional[String]())), methods[i])


# Proves: every pending method answers UNIMPLEMENTED with an empty message and no response message on the private listener, with the
# operator token and with none (the refusal comes before any credential is looked at).
# Catches: a method served before its handler is listed out of the table, or one that answers a caller without a credential differently.
def test_every_pending_method_answers_unimplemented() raises:
    """Proves: each of the 12 pending methods is UNIMPLEMENTED alone with and without the operator token."""
    var rig = _rig()
    var pending = pending_paths()
    assert_equal(len(pending), 12)
    for i in range(len(pending)):
        assert_true(_is_unimplemented_alone(_call(rig.api, pending[i], _operator())), pending[i])
        assert_true(_is_unimplemented_alone(_call(rig.api, pending[i], Optional[String]())), pending[i])


# Proves: `Ssh/Tunnel`, a stream in no method table (its relay is `ssh_tunnel_open_call`, fed decoded frames; the h2 serve is step H14's), answers
# UNIMPLEMENTED alone with the operator token and with none.
# Catches: a tunnel answered as a unary call, or a caller without a credential told more than one with it.
def test_the_ssh_tunnel_stream_answers_unimplemented_on_the_unary_listener() raises:
    """Proves: `Ssh/Tunnel` is UNIMPLEMENTED alone with and without the operator token."""
    var rig = _rig()
    var path = String(PREFIX, "Ssh/Tunnel")
    assert_true(_is_unimplemented_alone(_call(rig.api, path, _operator())))
    assert_true(_is_unimplemented_alone(_call(rig.api, path, Optional[String]())))


# Proves: a method of a service its listener does not serve answers UNIMPLEMENTED with an empty message and no response message, with
# the operator token and with no token at all (the refusal comes before any caller check and changes nothing): the methods of `HostGroups`
# on the heartbeat listener, and a method of a service that does not exist on the private one.
# Catches: a listener that serves the other listener's methods, or one that tells an anonymous caller more than an authenticated one.
def test_a_method_the_listener_does_not_serve_answers_unimplemented_with_nothing_else() raises:
    """Proves: five HostGroups paths on the heartbeat surface and an invented service on the control surface answer UNIMPLEMENTED alone."""
    var rig = _rig()
    var cases = List[String]()
    for path in _methods_of("HostGroups", "List", "Get", "Put", "Remove", "Move"):
        cases.append(path.copy())
    cases.append(String(PREFIX, "NoSuchService/List"))
    for i in range(len(cases)):
        var surface = Surface(Surface.HEARTBEAT)
        if i == len(cases) - 1:
            surface = Surface(Surface.CONTROL)
        for with_token in range(2):
            var bearer = Optional[String]()
            if with_token == 1:
                bearer = _operator()
            var response = grpc_call(rig.api, _grpc_request(cases[i], bearer, surface))
            assert_equal(Int(response.grpc_status), Int(GRPC_UNIMPLEMENTED), cases[i])
            assert_equal(response.grpc_message, "", cases[i])
            assert_equal(len(response.body), 0, cases[i])


# Proves: the check above is not blind to an RPC with no handler: of `Hosts.List`, which is served, and `Hosts.NoSuchMethod`, a path of the
# same served service that has no method, it finds the second alone, and does not find it when it is excused.
# Catches: a check that cannot fail, which would let every method of the table go unserved.
def test_the_check_finds_a_method_the_table_does_not_know() raises:
    """Proves: `_unserved` finds only the invented method of a served service, and nothing once it is excused."""
    var rig = _rig()
    var invented = String(PREFIX, "Hosts/NoSuchMethod")
    var paths = List[String]()
    paths.append(String(PREFIX, "Hosts/List"))
    paths.append(invented.copy())
    var found = _unserved(rig.api, paths, List[String]())
    assert_equal(len(found), 1)
    assert_equal(found[0], invented)
    var excused = List[String]()
    excused.append(invented.copy())
    assert_equal(len(_unserved(rig.api, paths, excused)), 0)


# Proves: a served method answers with its message, so UNIMPLEMENTED above is not just what an empty request gets everywhere:
# `Releases.Status` with the operator token answers OK with the status of a coordinator in its quiet start.
# Catches: a table whose every served row answers a refusal, which the tests above would read as served.
def test_a_served_method_answers_its_message() raises:
    """Proves: Status with the operator token is OK and its message says the coordinator is quiet."""
    var rig = _rig()
    var answer = _call(rig.api, STATUS, _operator())
    assert_equal(Int(answer.status.code), Int(GRPC_OK))
    assert_equal(answer.status.message, "")
    var status = decode_proto[StatusResponse](answer.body.copy())
    assert_true(status.quiet)


# Proves: dispatched by index of the method table, every served method refuses a call admitted for no one `unauthorized`, refuses a CI
# caller `forbidden` unless it is one of the four CI methods, and does not refuse a CI caller on those four for its credential.
# Catches: an adapter that does not take the caller the router admitted, or that answers a caller by what the message says first.
def test_every_served_method_takes_the_caller_the_router_admitted() raises:
    """Proves: no-one is unauthorized and CI forbidden on each served index but the four CI methods."""
    var rig = _rig()
    var empty = List[UInt8]()
    var ci_methods = List[String]()
    for name in ["SetDesired", "Converge", "WaitConverged", "GetRelease"]:
        ci_methods.append(String(PREFIX, "Releases/", name))
    for i in range(method_count()):
        var method = method_at(i)
        if method.service == "Mdm" or is_pending(method.path):
            continue
        var nobody = Admitted(Caller.anonymous(), Optional[SessionView](), False)
        var refused = operator_call(rig.api, i, nobody, Span(empty))
        assert_equal(Int(refused.status.code), Int(GRPC_UNAUTHENTICATED), method.path)
        assert_equal(refused.status.message, "unauthorized", method.path)
        assert_equal(len(refused.body), 0, method.path)
        var token = Verified(
            String("jti"),
            String("wf"),
            Optional[String](),
            Optional[String](),
            Optional[String](),
            String("1"),
            Optional[String](),
            Optional[String](),
            0,
            Optional[List[String]](),
            Optional[List[String]](),
        )
        var ci = Admitted(Caller.ci(), Optional[SessionView](), False, Optional[Verified](token^))
        var answer = operator_call(rig.api, i, ci, Span(empty))
        if _has(ci_methods, method.path):
            assert_true(answer.status.message != "forbidden" and answer.status.message != "unauthorized", method.path)
        else:
            assert_equal(Int(answer.status.code), Int(GRPC_PERMISSION_DENIED), method.path)
            assert_equal(answer.status.message, "forbidden", method.path)


# Proves: `operator_grpc` is the whole gRPC arm for one operator call: it admits (an operator token on a method with no CI route is
# admitted as the operator, refused as `unauthorized` with none), then answers what the dispatch by index answers for the same message.
# Catches: a gRPC entry that dispatches by a different index than the gateway's (a method answered by another method's adapter).
def test_operator_grpc_answers_what_the_dispatch_by_index_answers() raises:
    """Proves: `operator_grpc` and `operator_call` agree on Releases/Status and Audit/List for the operator."""
    var rig = _rig()
    var empty = List[UInt8]()
    for name in ["Releases/Status", "Audit/List"]:
        var path = String(PREFIX, name)
        var index = is_method(path).value()
        var admitted = Admitted(
            Caller.of_operator(_operator_named()), Optional[SessionView](), False
        )
        var by_index = operator_call(rig.api, index, admitted, Span(empty))
        var by_path = _call(rig.api, path, _operator())
        assert_equal(Int(by_path.status.code), Int(by_index.status.code), path)
        assert_equal(by_path.status.message, by_index.status.message, path)
        assert_equal(len(by_path.body) > 0, len(by_index.body) > 0, path)


def _operator_named() raises -> Operator:
    return Operator.named(TokenName.parse("operator"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
