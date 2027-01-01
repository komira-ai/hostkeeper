# =============================================================================
# test_operator_admit.mojo -- who an operator call must be, checked before its message is read (operator_admit.mojo).
# =============================================================================
#
# What this file proves: `admit_via` admits an operator method by the operator's token (and the four CI methods by CI's token too),
# refuses everything else with the status and the exact token the Rust router answers, never reads a session cookie on a gRPC call,
# reads it on the gateway beside no `Authorization` header only, refuses a forged or stale session, and refuses a bearer on a
# session-only method.
#
# Ports (crates/hostkeeper-coordinator/src/grpc/tests/, by file and test name):
#   credentials.rs: operator_methods_refuse_a_host_certificate_and_no_token, an_oversize_bearer_counts_as_absent,
#                   an_authorization_header_that_is_not_a_bearer_is_no_token (the router half: `admit_via`).
#   sessions.rs:    a_grpc_call_with_a_live_session_cookie_is_refused, a_session_only_method_refuses_a_bearer_and_serves_a_session.
#   cookie_separation.rs (the gRPC half): a_grpc_call_with_only_a_session_cookie_is_refused_on_every_operator_method,
#                   a_cookie_beside_a_bearer_changes_neither_the_refusal_nor_the_answer (its gRPC call is `admit_via` here).
#   operator.rs:    a_call_is_from_the_operator_the_router_admitted_and_from_no_one_otherwise.
# Differences, each tested below (T7: nothing is dropped silently):
#   - credentials.rs:admitted_debug_never_prints_the_bearer: the Rust `Admitted` has Peer/Host/Ci/Operator variants with a `Debug`; the
#     Mojo `Admitted` holds a `Caller`, a session and a transport flag. `an_admitted_call_names_its_caller_and_never_prints_the_bearer`
#     asserts that the bearer is in no text the admitted caller prints.
#   - `Bearer \xff\xfe` (a header that is not text) cannot be built: a `Header.value` is a String. The header with a doubled space
#     after `Bearer` stands for the malformed value in `an_authorization_header_that_is_not_a_bearer_is_no_token`.
#   - sessions.rs:a_coordinator_without_a_sign_in_reads_no_cookie: every `Api` holds sessions, so there is no coordinator without a
#     sign-in; `a_cookie_with_no_session_open_is_no_credential` asserts that a cookie that names no session is no credential.
# Not here, the gateway wire (`test_gateway_sessions`): the HTTP answers (401 and 403 bodies) of the session tests of sessions.rs;
# the credential matrix over every method is `test_operator_credentials`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_oidc import AllowList
from hostkeeper_testkit.oidc_issuer import NOW, STATIC_ISSUER, config_text, good_claims, jwks_of, mint, test_keys

from hostkeeper_coordinator_fleet.caller import Caller, Denied
from hostkeeper_coordinator_groups.trusted_match import import_allow_list
from hostkeeper_decide.testing import KBF_ENTRY, LEGACY

from hostkeeper_coordinator_api.gateway_methods import method_at, method_count
from hostkeeper_coordinator_api.limits import COOKIE_NAME, CSRF_HEADER, MAX_BEARER_BYTES
from hostkeeper_coordinator_api.operator_admit import Admitted, admit_via
from hostkeeper_coordinator_api.operator_table import is_pending
from hostkeeper_coordinator_api.sessions import OpenedSession, SessionView
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup, TestApi
from hostkeeper_coordinator_api.tokens import OperatorTokens
from hostkeeper_coordinator_api.types import ApiRequest, Header, Peer, Surface

comptime OPERATOR: StaticString = "operator-token-0123456789abcdef0123456789"
"""The one operator token of the rig (the Rust `testutil::OPERATOR`)."""
comptime AUTHORITY: StaticString = "hk.test"
"""The host of the page a session call is made from."""
comptime STATUS: StaticString = "/hostkeeper.operator.v1.Releases/Status"
comptime LIST: StaticString = "/hostkeeper.operator.v1.Hosts/List"
comptime INCLUDE: StaticString = "/hostkeeper.operator.v1.Hosts/Include"
comptime EXCLUDE: StaticString = "/hostkeeper.operator.v1.Hosts/Exclude"
comptime SET_DESIRED: StaticString = "/hostkeeper.operator.v1.Releases/SetDesired"
comptime CONVERGE: StaticString = "/hostkeeper.operator.v1.Releases/Converge"
comptime WAIT_CONVERGED: StaticString = "/hostkeeper.operator.v1.Releases/WaitConverged"
comptime GET_RELEASE: StaticString = "/hostkeeper.operator.v1.Releases/GetRelease"

comptime ADMITTED: StaticString = "admitted"
comptime UNAUTHORIZED: StaticString = "16:unauthorized"
"""UNAUTHENTICATED with the token `unauthorized`."""
comptime FORBIDDEN: StaticString = "7:forbidden"
"""PERMISSION_DENIED with the token `forbidden`."""
comptime KEYS_UNAVAILABLE: StaticString = "14:keys_unavailable"
"""UNAVAILABLE with the token `keys_unavailable`."""
comptime SESSION_REQUIRED: StaticString = "7:session_required"
comptime CSRF: StaticString = "7:csrf"
comptime MUST_CHANGE: StaticString = "7:password_change_required"


def _rig() raises -> ApiRig:
    """A coordinator that manages kbf (the legacy service), has the operator token `OPERATOR`, and trusts CI's token (the testkit's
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
    """A call of `path` on the private listener with `bearer` as its token."""
    var headers = List[Header]()
    if bearer:
        headers.append(Header("authorization", String("Bearer ", bearer.value())))
    return ApiRequest("POST", path, Surface(Surface.CONTROL), List[UInt8](), headers^)


def _served_paths() -> List[String]:
    """The path of each method of the operator API that has a handler: every one but the pending ones and the retired `Mdm`."""
    var out = List[String]()
    for i in range(method_count()):
        var method = method_at(i)
        if method.service == "Mdm" or is_pending(method.path):
            continue
        out.append(method.path.copy())
    return out^


def _outcome(
    mut api: TestApi,
    path: String,
    request: ApiRequest,
    via_gateway: Bool = False,
    session_only: List[String] = List[String](),
) -> String:
    """What the credential step makes of `request` for `path`: `admitted`, or `<grpc code>:<message>` of its refusal."""
    try:
        _ = admit_via(api, path, request, via_gateway, session_only)
        return String(ADMITTED)
    except status:
        return String(Int(status.code), ":", status.message)


def _is_ci_method(path: String) -> Bool:
    return path == String(SET_DESIRED) or path == String(CONVERGE) or path == String(WAIT_CONVERGED) or path == String(GET_RELEASE)


def _sign_in(mut rig: ApiRig, user: String, must_change: Bool = False) raises -> OpenedSession:
    """The user `user` signs in: a session is opened at the wall clock now (the page that holds its cookie is `_page`)."""
    var now = rig.api.unix_now()
    var until = Optional[UInt64]()
    if must_change:
        until = Optional[UInt64](now + 3600)
    return rig.api.sessions.open(user, must_change, until^, now, rig.api.random)


def _page(path: String, id: String, csrf: String) -> ApiRequest:
    """The call a page of the private listener makes with the session whose cookie value is `id`: the cookie, the CSRF header, the
    page's own origin, the same-origin fetch metadata and a JSON body type (what a browser sends)."""
    var headers = List[Header]()
    headers.append(Header("cookie", String(COOKIE_NAME, "=", id)))
    headers.append(Header(String(CSRF_HEADER), csrf))
    headers.append(Header("origin", String("https://", String(AUTHORITY))))
    headers.append(Header("host", String(AUTHORITY)))
    headers.append(Header("sec-fetch-site", "same-origin"))
    headers.append(Header("content-type", "application/json"))
    return ApiRequest("POST", path, Surface(Surface.CONTROL), List[UInt8](), headers^)


def _without(var request: ApiRequest, name: String) -> ApiRequest:
    """`request` with every header called `name` taken out."""
    var kept = List[Header]()
    for i in range(len(request.headers)):
        if request.headers[i].name != name:
            kept.append(request.headers[i].copy())
    request.headers = kept^
    return request^


def _with(var request: ApiRequest, name: String, value: String) -> ApiRequest:
    """`request` with its header `name` set to `value`."""
    request = _without(request^, name)
    request.headers.append(Header(name, value))
    return request^


# Proves: every served operator method refuses a caller that has only a host certificate, only a bad token, or nothing:
# UNAUTHENTICATED `unauthorized`, before the method runs.
# Catches: a method that admits a client certificate as a credential, or a bad token that falls through to the anonymous caller.
def test_operator_methods_refuse_a_host_certificate_and_no_token() raises:
    """Proves: a host certificate alone, a bad token and no token are each `unauthorized` on every served operator method."""
    var rig = _rig()
    var der = List[UInt8]()
    der.append(0x30)
    der.append(0x00)
    var paths = _served_paths()
    assert_true(len(paths) > 0)
    for p in range(len(paths)):
        var path = paths[p]
        for idx in range(3):
            var bearer = Optional[String]()
            if idx == 2:
                bearer = Optional[String](String("not-a-token"))
            var request = _request(path, bearer)
            if idx != 1:
                request.peer = Peer(Optional[List[UInt8]](der.copy()), Optional[String]())
            assert_equal(_outcome(rig.api, path, request), String(UNAUTHORIZED), String(path, " case ", idx))


# Proves: a token of exactly `MAX_BEARER_BYTES` is admitted and one a byte longer is `unauthorized`, though it is the operator's.
# Catches: a bearer length bound off by one at either end, or one that is not applied.
def test_an_oversize_bearer_counts_as_absent() raises:
    """Proves: a bearer of 8192 bytes is admitted and one of 8193 bytes is `unauthorized`."""
    assert_equal(MAX_BEARER_BYTES, 8192)
    var longest = String("t") * MAX_BEARER_BYTES
    var rig = _rig()
    rig.api.tokens = OperatorTokens.single(longest)
    assert_equal(_outcome(rig.api, String(STATUS), _request(String(STATUS), Optional[String](longest))), String(ADMITTED))
    var oversize = String("t") * (MAX_BEARER_BYTES + 1)
    rig.api.tokens = OperatorTokens.single(oversize)
    assert_equal(_outcome(rig.api, String(STATUS), _request(String(STATUS), Optional[String](oversize))), String(UNAUTHORIZED))


# Proves: only `Authorization: Bearer <token>` is a bearer: another scheme, a lower-case scheme, a token with no scheme, a scheme with no
# token and a doubled space are no token, each `unauthorized`; the same token after `Bearer ` is admitted.
# Catches: a reader that accepts `bearer` in lower case, a bare token, or trims what follows the scheme.
def test_an_authorization_header_that_is_not_a_bearer_is_no_token() raises:
    """Proves: five malformed `authorization` values are `unauthorized` and the well formed one is admitted."""
    var rig = _rig()
    var token = String(OPERATOR)
    var wrong = List[String]()
    wrong.append(String("Basic b3BlcmF0b3I6c2VjcmV0"))
    wrong.append(String("bearer ", token))
    wrong.append(token.copy())
    wrong.append(String("Bearer"))
    wrong.append(String("Bearer "))
    wrong.append(String("Bearer  ", token))
    for i in range(len(wrong)):
        var request = _request(String(STATUS))
        request.headers.append(Header("authorization", wrong[i]))
        assert_equal(_outcome(rig.api, String(STATUS), request), String(UNAUTHORIZED), wrong[i])
    assert_equal(_outcome(rig.api, String(STATUS), _request(String(STATUS), _operator())), String(ADMITTED))


# Proves: an admitted call is who the credential names: the operator's token is the operator named `operator`, CI's token on a CI method is
# the CI caller, a call admitted for no one has no operator; the bearer is in no text the admitted operator prints; a call over gRPC
# is not a gateway call and carries no session.
# Catches: an `Admitted` that keeps the bearer in a field a log line would print, or a gRPC call marked as the gateway's.
def test_an_admitted_call_names_its_caller_and_never_prints_the_bearer() raises:
    """Proves: the admitted caller of each credential, and that the operator's token appears in none of its text."""
    var rig = _rig()
    var operator = admit_via(rig.api, String(STATUS), _request(String(STATUS), _operator()), False)
    assert_equal(operator.caller.kind, Caller.OPERATOR)
    assert_equal(operator.caller.operator().name(), "operator")
    assert_false(Bool(operator.session))
    assert_false(operator.via_gateway)
    var text = String(operator.caller.operator())
    assert_equal(text, "operator")
    assert_equal(text.find(String(OPERATOR)).or_else(-1), -1)
    var ci = admit_via(rig.api, String(CONVERGE), _request(String(CONVERGE), _ci("jti-admitted")), False)
    assert_equal(ci.caller.kind, Caller.CI)
    var raised = False
    try:
        _ = ci.caller.operator()
    except denied:
        raised = True
        assert_equal(denied.kind, Denied.FORBIDDEN)
    assert_true(raised)


# Proves: the operator an admitted call carries is the one the router admitted; a CI caller is `forbidden` and a caller admitted for no
# one is `unauthorized` when an operator is asked of it.
# Catches: a caller that is an operator when nothing admitted it, which would make an unauthenticated call an operator's.
def test_a_call_is_from_the_operator_the_router_admitted_and_from_no_one_otherwise() raises:
    """Proves: an `Admitted` of the operator names it, one of CI is forbidden an operator, one of no one is unauthorized one."""
    var rig = _rig()
    var admitted = admit_via(rig.api, String(STATUS), _request(String(STATUS), _operator()), False)
    assert_equal(admitted.caller.operator().name(), "operator")
    var nobody = Admitted(Caller.anonymous(), Optional[SessionView](), False)
    var unauthorized = False
    try:
        _ = nobody.caller.operator()
    except denied:
        unauthorized = denied.kind == Denied.UNAUTHORIZED
    assert_true(unauthorized)
    var ci = Admitted(Caller.ci(), Optional[SessionView](), False)
    var forbidden = False
    try:
        _ = ci.caller.operator()
    except denied:
        forbidden = denied.kind == Denied.FORBIDDEN
    assert_true(forbidden)


# Proves: a gRPC call (not the gateway) with the cookie, the CSRF header, the origin and the fetch metadata of a live session and no
# `Authorization` header is `unauthorized` on every served operator method, and changes nothing (the audit holds no entry).
# Catches: a gRPC path that reads the cookie, which is ambient authority a bearer header is not.
def test_a_grpc_call_with_a_live_session_cookie_is_refused() raises:
    """Proves: a live session's page headers over gRPC are no credential on any served method."""
    var rig = _rig()
    var alice = _sign_in(rig, "alice")
    var paths = _served_paths()
    for p in range(len(paths)):
        var request = _page(paths[p], alice.id, alice.csrf)
        assert_equal(_outcome(rig.api, paths[p], request, False), String(UNAUTHORIZED), paths[p])
    assert_equal(len(rig.api.coordinator.core.ops.audit_after(0)), 0)


# Proves: a gRPC call that carries a session cookie and no `Authorization` header is refused as a call with no credential on every method
# of the operator API: the cookie is not read on this path (even a cookie of a session that does not exist).
# Catches: a cookie that is read for some method only.
def test_a_grpc_call_with_only_a_session_cookie_is_refused_on_every_operator_method() raises:
    """Proves: a bare `__Host-hk_session` cookie over gRPC is `unauthorized` on every served method."""
    var rig = _rig()
    var paths = _served_paths()
    for p in range(len(paths)):
        var request = _request(paths[p])
        request.headers.append(Header("cookie", String(COOKIE_NAME, "=", "A" * 43)))
        assert_equal(_outcome(rig.api, paths[p], request, False), String(UNAUTHORIZED), paths[p])


# Proves: a cookie beside a wrong bearer changes nothing (refused as the wrong bearer is), and beside the operator's token the call is the
# token's, made as `operator` and not as the cookie's user, on the gateway as on gRPC.
# Catches: a cookie that overrides or rescues a bearer.
def test_a_cookie_beside_a_bearer_changes_neither_the_refusal_nor_the_answer() raises:
    """Proves: a bearer beside a live cookie is the bearer's call alone, over gRPC and over the gateway."""
    var rig = _rig()
    var alice = _sign_in(rig, "alice")
    for via_gateway in range(2):
        var gateway = via_gateway == 1
        var wrong = _with(_page(String(LIST), alice.id, alice.csrf), "authorization", "Bearer not-a-token")
        assert_equal(_outcome(rig.api, String(LIST), wrong, gateway), String(UNAUTHORIZED))
        var right = _with(_page(String(LIST), alice.id, alice.csrf), "authorization", String("Bearer ", String(OPERATOR)))
        var admitted = admit_via(rig.api, String(LIST), right, gateway)
        assert_equal(admitted.caller.operator().name(), "operator")
        assert_false(Bool(admitted.session))
        var ci = _with(_page(String(INCLUDE), alice.id, alice.csrf), "authorization", String("Bearer ", _ci(String("jti-beside-", via_gateway)).value()))
        assert_equal(_outcome(rig.api, String(INCLUDE), ci, gateway), String(FORBIDDEN))


# Proves: a method of the session-only list refuses a bearer PERMISSION_DENIED `session_required` (the operator's token and CI's alike) and
# serves a session; a method not on the list serves the bearer. The shipped list is empty (the Rust `SESSION_ONLY`): the mechanism is
# tested with a list given to `admit_via`.
# Catches: a session-only list that is not consulted for bearers, or one that refuses the session it exists for.
def test_a_session_only_method_refuses_a_bearer_and_serves_a_session() raises:
    """Proves: a session-only method is `session_required` for the operator's and CI's bearer, admitted for a session."""
    var rig = _rig()
    var alice = _sign_in(rig, "alice")
    var only = List[String]()
    only.append(String(LIST))
    assert_equal(_outcome(rig.api, String(LIST), _request(String(LIST), _operator()), True, only), String(SESSION_REQUIRED))
    var served = admit_via(rig.api, String(LIST), _page(String(LIST), alice.id, alice.csrf), True, only)
    assert_equal(served.caller.operator().name(), "alice")
    assert_equal(_outcome(rig.api, String(INCLUDE), _request(String(INCLUDE), _operator()), True, only), String(ADMITTED))
    var converge_only = List[String]()
    converge_only.append(String(CONVERGE))
    assert_equal(
        _outcome(rig.api, String(CONVERGE), _request(String(CONVERGE), _ci("jti-session-only")), True, converge_only), String(SESSION_REQUIRED)
    )
    assert_equal(_outcome(rig.api, String(LIST), _request(String(LIST), _operator()), True), String(ADMITTED))


# Proves: on the gateway a call with the cookie of a live session and its CSRF header is made as the signed-in user on every kind of
# operator method (the operator's methods and the CI ones alike, the session first), with the session in the admitted call.
# Catches: a gateway that reads the cookie only for some methods, or one that admits a session as the CI caller.
def test_a_gateway_call_with_a_session_is_made_as_the_user_at_the_router() raises:
    """Proves: a session page is admitted as `alice` with its session on five methods of three services."""
    var rig = _rig()
    var alice = _sign_in(rig, "alice")
    var paths = List[String]()
    paths.append(String(LIST))
    paths.append(String(STATUS))
    paths.append(String(INCLUDE))
    paths.append(String(EXCLUDE))
    paths.append(String(CONVERGE))
    for p in range(len(paths)):
        var admitted = admit_via(rig.api, paths[p], _page(paths[p], alice.id, alice.csrf), True)
        assert_equal(admitted.caller.operator().name(), "alice", paths[p])
        assert_true(Bool(admitted.session))
        assert_equal(admitted.session.value().username, "alice")
        assert_true(admitted.via_gateway)


# Proves: a gateway call with a live cookie that fails a check of a session's call is PERMISSION_DENIED `csrf`: no CSRF header, a wrong
# one, another `Origin`, `Origin: null`, `Sec-Fetch-Site: cross-site` and a body not said to be JSON; the session is not ended by it.
# Catches: a check of the session's call that is skipped for one header, which a forged cross-site request would use.
def test_a_forged_session_call_is_refused_at_the_router() raises:
    """Proves: each of the six forgeries is `csrf`, and the unforged call is admitted after them."""
    var rig = _rig()
    var alice = _sign_in(rig, "alice")
    var no_csrf = _without(_page(String(INCLUDE), alice.id, alice.csrf), String(CSRF_HEADER))
    var wrong_csrf = _with(_page(String(INCLUDE), alice.id, alice.csrf), String(CSRF_HEADER), "wrong")
    var evil = _with(_page(String(INCLUDE), alice.id, alice.csrf), "origin", "https://evil.test")
    var null = _with(_page(String(INCLUDE), alice.id, alice.csrf), "origin", "null")
    var cross = _with(_page(String(INCLUDE), alice.id, alice.csrf), "sec-fetch-site", "cross-site")
    var plain = _with(_page(String(INCLUDE), alice.id, alice.csrf), "content-type", "text/plain")
    assert_equal(_outcome(rig.api, String(INCLUDE), no_csrf, True), String(CSRF))
    assert_equal(_outcome(rig.api, String(INCLUDE), wrong_csrf, True), String(CSRF))
    assert_equal(_outcome(rig.api, String(INCLUDE), evil, True), String(CSRF))
    assert_equal(_outcome(rig.api, String(INCLUDE), null, True), String(CSRF))
    assert_equal(_outcome(rig.api, String(INCLUDE), cross, True), String(CSRF))
    assert_equal(_outcome(rig.api, String(INCLUDE), plain, True), String(CSRF))
    assert_equal(_outcome(rig.api, String(INCLUDE), _page(String(INCLUDE), alice.id, alice.csrf), True), String(ADMITTED))


# Proves: a session that must choose a new password calls no operator method (PERMISSION_DENIED `password_change_required`) and can once
# the session says it has (`clear_must_change`).
# Catches: a first-login session that is a full operator.
def test_a_session_that_must_change_its_password_calls_nothing_at_the_router() raises:
    """Proves: a must-change session is refused, and admitted after `clear_must_change`."""
    var rig = _rig()
    var newbie = _sign_in(rig, "newbie", True)
    assert_equal(_outcome(rig.api, String(LIST), _page(String(LIST), newbie.id, newbie.csrf), True), String(MUST_CHANGE))
    assert_true(Bool(rig.api.sessions.clear_must_change(newbie.id, rig.api.unix_now())))
    assert_equal(_outcome(rig.api, String(LIST), _page(String(LIST), newbie.id, newbie.csrf), True), String(ADMITTED))


# Proves: a cookie that names no live session is no credential: an id nobody was given, a session idle for its whole idle time (1800 s on
# the wall clock) and one that signed out are each `unauthorized`, as a call with no credential is.
# Catches: a stale or closed session that still admits, or an unknown id that is an error other than `unauthorized`.
def test_a_cookie_that_names_no_live_session_is_no_credential_at_the_router() raises:
    """Proves: unknown, idle and closed sessions are each `unauthorized` on the gateway."""
    var rig = _rig()
    var idle = _sign_in(rig, "alice")
    var gone = _sign_in(rig, "bob")
    assert_true(rig.api.sessions.close(gone.id))
    var y = String("y") * 43
    assert_equal(_outcome(rig.api, String(LIST), _page(String(LIST), y, y), True), String(UNAUTHORIZED))
    rig.at(1000 + 1800)
    assert_equal(_outcome(rig.api, String(LIST), _page(String(LIST), idle.id, idle.csrf), True), String(UNAUTHORIZED))
    assert_equal(_outcome(rig.api, String(LIST), _page(String(LIST), gone.id, gone.csrf), True), String(UNAUTHORIZED))


# Proves: a cookie with no session open (every session table starts empty) is no credential, on the gateway and over gRPC; the
# difference of sessions.rs:a_coordinator_without_a_sign_in_reads_no_cookie, whose "no sign-in" is not a state of an `Api`.
# Catches: a table that admits a cookie it holds no row for.
def test_a_cookie_with_no_session_open_is_no_credential() raises:
    """Proves: with no session open, a cookie page is `unauthorized` over both transports."""
    var rig = _rig()
    assert_equal(len(rig.api.sessions.rows), 0)
    var z = String("z") * 43
    assert_equal(_outcome(rig.api, String(LIST), _page(String(LIST), z, z), True), String(UNAUTHORIZED))
    assert_equal(_outcome(rig.api, String(LIST), _page(String(LIST), z, z), False), String(UNAUTHORIZED))


# Proves: a CI token on each of the four CI methods is admitted as the CI caller, an operator token is admitted there as the operator
# (told first, so it spends no CI token), and on every other method CI's token is `forbidden`.
# Catches: a CI token admitted on a method that takes the operator only, or an operator token that spends a CI token.
def test_ci_methods_admit_ci_and_the_operator_and_no_other_method_admits_ci() raises:
    """Proves: the four CI methods admit CI and the operator; Hosts/List and Releases/Force refuse CI as `forbidden`."""
    var rig = _rig()
    var ci_methods = List[String]()
    ci_methods.append(String(SET_DESIRED))
    ci_methods.append(String(CONVERGE))
    ci_methods.append(String(WAIT_CONVERGED))
    ci_methods.append(String(GET_RELEASE))
    for i in range(len(ci_methods)):
        var path = ci_methods[i]
        var as_ci = admit_via(rig.api, path, _request(path, _ci(String("jti-ci-", i))), False)
        assert_equal(as_ci.caller.kind, Caller.CI, path)
        var as_operator = admit_via(rig.api, path, _request(path, _operator()), False)
        assert_equal(as_operator.caller.kind, Caller.OPERATOR, path)
    assert_equal(_outcome(rig.api, String(LIST), _request(String(LIST), _ci(String("jti-list"))), False), String(FORBIDDEN))
    var force = String("/hostkeeper.operator.v1.Releases/Force")
    assert_equal(_outcome(rig.api, force, _request(force, _ci(String("jti-force"))), False), String(FORBIDDEN))
    assert_equal(_outcome(rig.api, String(LIST), _request(String(LIST), _operator()), False), String(ADMITTED))
    assert_false(_is_ci_method(String(LIST)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
