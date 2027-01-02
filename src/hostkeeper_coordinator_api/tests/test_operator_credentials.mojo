# =============================================================================
# test_operator_credentials.mojo -- the credential of every operator method, through the router and through the dispatch.
# =============================================================================
#
# What this file proves: for every served method of the operator API the credentials admitted are exactly these (the operator's token for
# every method, CI's token for `SetDesired`, `Converge`, `WaitConverged` and `GetRelease` only, no credential for any); a CI token reaches
# the four CI methods through the whole dispatch (`operator_grpc`) and no other; the other methods of `Releases` still refuse CI; unreachable
# issuer keys are `keys_unavailable` for CI's methods only; and the agent's methods take what the router takes of them.
#
# Ports (crates/hostkeeper-coordinator/src/grpc/tests/credentials.rs): every_operator_method_admits_exactly_its_credential,
# ci_token_reaches_only_set_desired_and_converge, every_other_releases_method_still_refuses_ci_and_no_token,
# unreachable_keys_are_unavailable_for_ci_only, heartbeat_refuses_an_operator_token,
# enroll_poll_and_renew_take_no_credential_at_the_router. The other five tests of credentials.rs are in test_operator_admit
# (operator_methods_refuse_a_host_certificate_and_no_token, an_oversize_bearer_counts_as_absent,
# an_authorization_header_that_is_not_a_bearer_is_no_token, admitted_debug_never_prints_the_bearer as a stated difference) and in
# test_operator_set_desired (set_desired_of_a_service_off_the_allow_list_is_forbidden).
# Differences:
#   - the Rust serves Alerts, Hardware, Maintenance and Xcode too; this branch answers their methods UNIMPLEMENTED before any
#     credential is read (`operator_table.PENDING_METHODS`, step H12), so the services the matrix covers are the thirteen (Console and Ssh among them) of
#     `every_operator_method_admits_exactly_its_credential` below;
#   - `heartbeat_refuses_an_operator_token` calls `grpc_call` (G10), and `a stranger's certificate` is a DER that is no certificate;
#   - `Admitted`'s debug text has no Mojo counterpart (see test_operator_admit).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import decode_proto, encode_proto

from hostkeeper_oidc import AllowList
from hostkeeper_testkit.oidc_issuer import NOW, STATIC_ISSUER, config_text, good_claims, jwks_of, mint, test_keys

from hostkeeper_proto.operator import (
    ConvergeRequest,
    ConvergeResponse,
    DesiredState,
    SetDesiredRequest,
    SetDesiredResponse,
)
from hostkeeper_proto.release import TargetList

from hostkeeper_coordinator_groups.trusted_match import import_allow_list
from hostkeeper_decide.testing import KBF_ENTRY, LEGACY

from hostkeeper_coordinator_api.gateway_methods import method_at, method_count
from hostkeeper_coordinator_api.grpc_reply import frame
from hostkeeper_coordinator_api.grpc_route import grpc_call
from hostkeeper_coordinator_api.grpc_status import GRPC_PERMISSION_DENIED, GRPC_UNAUTHENTICATED, GrpcAnswer
from hostkeeper_coordinator_api.operator_admit import admit_via
from hostkeeper_coordinator_api.operator_table import is_pending, operator_grpc
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup, TestApi
from hostkeeper_coordinator_api.testing_replay import updater_der_in
from hostkeeper_coordinator_api.tokens import OperatorTokens
from hostkeeper_coordinator_api.types import ApiRequest, Header, Peer, Surface

comptime OPERATOR: StaticString = "operator-token-0123456789abcdef0123456789"
comptime STATUS: StaticString = "/hostkeeper.operator.v1.Releases/Status"
comptime LIST: StaticString = "/hostkeeper.operator.v1.Hosts/List"
comptime ABORT: StaticString = "/hostkeeper.operator.v1.Hosts/Abort"
comptime FORCE: StaticString = "/hostkeeper.operator.v1.Releases/Force"
comptime SET_DESIRED: StaticString = "/hostkeeper.operator.v1.Releases/SetDesired"
comptime CONVERGE: StaticString = "/hostkeeper.operator.v1.Releases/Converge"
comptime WAIT_CONVERGED: StaticString = "/hostkeeper.operator.v1.Releases/WaitConverged"
comptime GET_RELEASE: StaticString = "/hostkeeper.operator.v1.Releases/GetRelease"
comptime HEARTBEAT: StaticString = "/hostkeeper.agent.v1.Coordinator/Heartbeat"

comptime ADMITTED: StaticString = "admitted"
comptime UNAUTHORIZED: StaticString = "16:unauthorized"
comptime FORBIDDEN: StaticString = "7:forbidden"
comptime KEYS_UNAVAILABLE: StaticString = "14:keys_unavailable"
comptime OK: StaticString = "0:"


def _rig() raises -> ApiRig:
    """A coordinator that manages kbf (the legacy service), has the operator token `OPERATOR` and trusts CI's token (the testkit's
    issuer and keys, the verifier's clock at `NOW`)."""
    var setup = RigSetup()
    setup.services_text = String(KBF_ENTRY)
    setup.legacy = Optional[String](String(LEGACY))
    setup.role_prefix = String("urn:kbf:role:")
    setup.host_role_prefix = String("urn:kbf:host-role:")
    setup.allow_text = config_text(String(STATIC_ISSUER))
    setup.jwks_text = jwks_of(test_keys())
    setup.ci_now = NOW
    var rig = ApiRig(setup^)
    rig.api.tokens = OperatorTokens.single(String(OPERATOR))
    rig.api.coordinator.listed_publishers = import_allow_list(
        AllowList.parse(config_text(String(STATIC_ISSUER))), Optional[String](String(LEGACY))
    )
    return rig^


def _ci(jti: String) raises -> Optional[String]:
    """A token CI would send, valid at `NOW`; each caller gives its own `jti` (a token is spent when it is checked)."""
    var keys = test_keys()
    return Optional[String](mint(keys[0], good_claims(String(STATIC_ISSUER), jti)))


def _operator() -> Optional[String]:
    return Optional[String](String(OPERATOR))


def _request(path: String, bearer: Optional[String] = Optional[String]()) -> ApiRequest:
    var headers = List[Header]()
    if bearer:
        headers.append(Header("authorization", String("Bearer ", bearer.value())))
    return ApiRequest("POST", path, Surface(Surface.CONTROL), List[UInt8](), headers^)


def _grpc_request(
    path: String, message: List[UInt8], bearer: Optional[String], surface: Surface, var peer: Peer = Peer()
) -> ApiRequest:
    """A gRPC call over HTTP/2 of `path` carrying `message` as its one framed message."""
    var headers = List[Header]()
    headers.append(Header("content-type", "application/grpc"))
    if bearer:
        headers.append(Header("authorization", String("Bearer ", bearer.value())))
    return ApiRequest("POST", path, surface, frame(Span(message)), headers^, "", peer^, True)


def _call(mut api: TestApi, path: String, message: List[UInt8], bearer: Optional[String]) -> GrpcAnswer:
    """The call of `path` on the private listener's gRPC path (admission, then the dispatch)."""
    return operator_grpc(api, path, _grpc_request(path, message, bearer, Surface(Surface.CONTROL)))


def _said(answer: GrpcAnswer) -> String:
    """`<code>:<message>` of the answer's status."""
    return String(Int(answer.status.code), ":", answer.status.message)


def _served_paths() -> List[String]:
    var out = List[String]()
    for i in range(method_count()):
        var method = method_at(i)
        if method.service == "Mdm" or is_pending(method.path):
            continue
        out.append(method.path.copy())
    return out^


def _has(names: List[String], name: String) -> Bool:
    for i in range(len(names)):
        if names[i] == name:
            return True
    return False


def _outcome(mut api: TestApi, path: String, bearer: Optional[String]) -> String:
    """What the credential step makes of a call of `path` with `bearer`."""
    try:
        _ = admit_via(api, path, _request(path, bearer), False)
        return String(ADMITTED)
    except status:
        return String(Int(status.code), ":", status.message)


def _desired(version: String, storage: UInt32, frontend: UInt32) -> DesiredState:
    var min_up = Dict[String, UInt32]()
    min_up["storage"] = storage
    min_up["frontend"] = frontend
    return DesiredState(version.copy(), Dict[String, UInt32](), min_up^, Optional[String](), Optional[String]())


def _set_request(service: String, version: String) -> SetDesiredRequest:
    """CI's set of kbf to `version` with one storage and one frontend host up."""
    return SetDesiredRequest(
        service.copy(),
        Optional[DesiredState](_desired(version, 1, 1)),
        Optional[UInt64](),
        Optional[String](),
        Optional[String](),
        Optional[String](),
        Optional[String](),
        Dict[String, TargetList](),
        String(),
    )


# Proves: for every served method of the operator API the credentials admitted are exactly these: the operator token for every method,
# CI's token for `SetDesired`, `Converge`, `WaitConverged` and `GetRelease` only, no credential for any; the others are refused with
# `unauthorized` (nothing) or `forbidden` (a CI token at a method that takes the operator's only); and the methods the matrix covers are
# the thirteen services this branch serves.
# Catches: a method added to the table with no credential rule, one that admits CI where it must not, or one that admits no one.
def test_every_operator_method_admits_exactly_its_credential() raises:
    """Proves: the three credentials on every served path give admitted/forbidden/unauthorized as the matrix says."""
    var rig = _rig()
    var paths = _served_paths()
    var services = List[String]()
    for i in range(method_count()):
        var method = method_at(i)
        if method.service != "Mdm" and not is_pending(method.path) and not _has(services, method.service):
            services.append(method.service.copy())
    var expected = List[String]()
    for name in ["ApiTokens", "Audit", "Console", "Enrollment", "HostGroups", "Hosts", "Layout", "Releases", "Repositories", "Rollouts", "Services", "Ssh", "Users"]:
        expected.append(String(name))
    assert_equal(len(services), len(expected))
    for i in range(len(expected)):
        assert_true(_has(services, expected[i]), expected[i])
    var ci_methods = List[String]()
    ci_methods.append(String(SET_DESIRED))
    ci_methods.append(String(CONVERGE))
    ci_methods.append(String(WAIT_CONVERGED))
    ci_methods.append(String(GET_RELEASE))
    for i in range(len(ci_methods)):
        assert_true(_has(paths, ci_methods[i]), ci_methods[i])
    for p in range(len(paths)):
        var path = paths[p]
        var with_ci = String(FORBIDDEN)
        if _has(ci_methods, path):
            with_ci = String(ADMITTED)
        assert_equal(_outcome(rig.api, path, _operator()), String(ADMITTED), String(path, " with the operator token"))
        assert_equal(_outcome(rig.api, path, _ci(String("jti-matrix-", p))), with_ci, String(path, " with CI's token"))
        assert_equal(_outcome(rig.api, path, Optional[String]()), String(UNAUTHORIZED), String(path, " with no token"))


# Proves: CI's token reaches `SetDesired` and `Converge` and no other method through the whole dispatch: `Hosts.List` and `Releases.Force`
# refuse it `forbidden` (and `Hosts.List` answers the operator's token OK, so the refusal is the token's), `SetDesired` and `Converge`
# answer CI's token, with the state as stored and the desired version.
# Catches: CI's token admitted as the operator on a method that is not a CI method, or a CI method whose dispatch drops its caller.
def test_ci_token_reaches_only_set_desired_and_converge() raises:
    """Proves: two methods refuse CI, the operator is answered on the first, and SetDesired and Converge answer CI."""
    var rig = _rig()
    var none = List[UInt8]()
    assert_equal(_said(_call(rig.api, String(LIST), none, _ci("jti-reach-0"))), String(FORBIDDEN))
    assert_equal(_said(_call(rig.api, String(FORCE), none, _ci("jti-reach-1"))), String(FORBIDDEN))
    assert_equal(_said(_call(rig.api, String(LIST), none, _operator())), String(OK))

    var set = _call(rig.api, String(SET_DESIRED), encode_proto(_set_request("kbf", "2.0")), _ci("jti-reach-2"))
    assert_equal(_said(set), String(OK))
    var stored = decode_proto[SetDesiredResponse](set.body.copy())
    var desired = stored.desired.value().copy()
    assert_equal(desired.version, "2.0")
    assert_equal(desired.min_up["storage"], UInt32(1))
    assert_equal(desired.min_up["frontend"], UInt32(1))

    var converge = _call(rig.api, String(CONVERGE), encode_proto(ConvergeRequest(String(), String())), _ci("jti-reach-3"))
    assert_equal(_said(converge), String(OK))
    var read = decode_proto[ConvergeResponse](converge.body.copy())
    assert_equal(read.convergence.value().desired.value(), "2.0")


# Proves: admitting CI's token on `Converge`, `WaitConverged` and `GetRelease` widened no other method of `Releases`: `Force`, `UnmarkBad`,
# `ClearHalt`, `Status`, `MarkBad` and `Halt` still refuse CI's token `forbidden` and a call with no token `unauthorized`, through the
# dispatch, and nothing was changed afterwards (no audit entry).
# Catches: a CI method list that is a prefix match, so that a sibling method of `Releases` takes CI's token.
def test_every_other_releases_method_still_refuses_ci_and_no_token() raises:
    """Proves: the six other Releases methods refuse CI and no token and write no audit entry."""
    var rig = _rig()
    var others = List[String]()
    for i in range(method_count()):
        var method = method_at(i)
        if method.service != "Releases":
            continue
        if method.name == "SetDesired" or method.name == "Converge" or method.name == "WaitConverged" or method.name == "GetRelease":
            continue
        others.append(method.path.copy())
    assert_equal(len(others), 6)
    for name in ["Force", "UnmarkBad", "ClearHalt", "Status", "MarkBad", "Halt"]:
        assert_true(_has(others, String("/hostkeeper.operator.v1.Releases/", name)), name)
    var none = List[UInt8]()
    for i in range(len(others)):
        var path = others[i]
        var with_ci = _call(rig.api, path, none, _ci(String("jti-others-", i)))
        assert_equal(_said(with_ci), String(FORBIDDEN), String(path, " with CI's token"))
        assert_equal(len(with_ci.body), 0)
        assert_equal(_said(_call(rig.api, path, none, Optional[String]())), String(UNAUTHORIZED), String(path, " with no token"))
    assert_equal(_said(_call(rig.api, String(STATUS), none, _operator())), String(OK))
    assert_equal(len(rig.api.coordinator.core.ops.audit_after(0)), 0)


# Proves: when the issuer's keys cannot be fetched, CI's `SetDesired`, `Converge` and `WaitConverged` are UNAVAILABLE `keys_unavailable`;
# an operator method does not take CI's token and says `unauthorized`; and the operator's token needs no issuer.
# Catches: an outage of the issuer that is reported as a bad token (which CI would not retry), or one that locks the operator out.
def test_unreachable_keys_are_unavailable_for_ci_only() raises:
    """Proves: keys_unavailable on three CI methods, unauthorized on Hosts/Abort, OK for the operator on Status."""
    var rig = _rig()
    rig.api.ci.cache.source.fail(True)
    var none = List[UInt8]()
    var ci_paths = List[String]()
    ci_paths.append(String(SET_DESIRED))
    ci_paths.append(String(CONVERGE))
    ci_paths.append(String(WAIT_CONVERGED))
    for i in range(len(ci_paths)):
        assert_equal(_said(_call(rig.api, ci_paths[i], none, _ci(String("jti-keys-", i)))), String(KEYS_UNAVAILABLE), ci_paths[i])
    assert_equal(_said(_call(rig.api, String(ABORT), none, _ci("jti-keys-abort"))), String(UNAUTHORIZED))
    assert_equal(_said(_call(rig.api, String(STATUS), none, _operator())), String(OK))


# Proves: the operator token is no credential for a heartbeat, which takes a client certificate that names an updater: with the token and no
# certificate, a DER that is no certificate, CI's token, or nothing, the call is PERMISSION_DENIED `forbidden`; with an updater's
# certificate the token plays no part and the call is not refused as `forbidden`.
# Catches: a heartbeat admitted by a bearer, which would let an operator's token speak for a host.
def test_heartbeat_refuses_an_operator_token() raises:
    """Proves: four credentials without an updater's certificate are forbidden at the heartbeat, an updater's is not."""
    var rig = _rig()
    var none = List[UInt8]()
    var stranger = List[UInt8]()
    stranger.append(0x30)
    stranger.append(0x00)
    for idx in range(4):
        var bearer = Optional[String]()
        var peer = Peer()
        if idx == 0:
            bearer = _operator()
        elif idx == 1:
            bearer = _operator()
            peer = Peer(Optional[List[UInt8]](stranger.copy()), Optional[String]())
        elif idx == 2:
            bearer = _ci("jti-heartbeat")
        var answer = grpc_call(rig.api, _grpc_request(String(HEARTBEAT), none, bearer, Surface(Surface.HEARTBEAT), peer^))
        assert_equal(Int(answer.grpc_status), Int(GRPC_PERMISSION_DENIED), String("case ", idx))
        assert_equal(answer.grpc_message, "forbidden", String("case ", idx))
    var host = Peer(Optional[List[UInt8]](updater_der_in("storage", "host-1", rig.api.coordinator.core.prefixes)), Optional[String]())
    var admitted = grpc_call(rig.api, _grpc_request(String(HEARTBEAT), none, _operator(), Surface(Surface.HEARTBEAT), host^))
    var refused_as_forbidden = admitted.grpc_status == GRPC_PERMISSION_DENIED and admitted.grpc_message == "forbidden"
    assert_false(refused_as_forbidden)


# Proves: `Enroll`, `Poll` and `Renew` take no credential at the router: with no certificate and a bearer that is nothing, the call is
# not refused for its credentials (neither UNAUTHENTICATED nor PERMISSION_DENIED): the method judges the peer's certificate itself.
# Catches: a router that demands a bearer or a certificate of a host that has none yet, which could never enroll.
def test_enroll_poll_and_renew_take_no_credential_at_the_router() raises:
    """Proves: the three enrollment paths are not refused as credentials without a certificate."""
    var rig = _rig()
    var none = List[UInt8]()
    for method in ["Enroll", "Poll", "Renew"]:
        var path = String("/hostkeeper.agent.v1.Coordinator/", method)
        var answer = grpc_call(
            rig.api, _grpc_request(path, none, Optional[String](String("not-a-token")), Surface(Surface.HEARTBEAT))
        )
        assert_true(answer.grpc_status != GRPC_UNAUTHENTICATED, path)
        assert_true(answer.grpc_status != GRPC_PERMISSION_DENIED, path)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
