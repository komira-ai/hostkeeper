# =============================================================================
# operator_admit.mojo -- who calls an operator method, found before any of the request is read.
# =============================================================================
#
# The port of `Admitted`, `admit` and `admit_via` of crates/hostkeeper-coordinator/src/grpc/mod.rs for the operator API (the agent's
# service is admitted by agent.mojo). The order is the Rust's: a pending method, then a path the listener does not serve, are
# `UNIMPLEMENTED` with an empty message whatever the credentials; on the gateway a request with no `Authorization` header and the
# cookie of a live session is the session's call (`csrf` and `password_change_required` refuse it, a session is never checked
# against the session-only list); the four CI methods take the operator's token first (it spends no CI token) and CI's token next;
# every other method takes the operator's token, refuses CI's `forbidden` and anything else `unauthorized`.
#
# Differences from the Rust:
# - the Rust `Admitted` has one variant per listener's credential; this one holds what an operator method needs: the caller (an
#   operator, `Caller.ci()` or none), the session a gateway call was made with, whether it came over the gateway, and, for CI's token
#   on a CI method, the verified token (`Releases.SetDesired` audits and checks it; the Rust `Admitted::Ci(verified)`). It holds no
#   bearer, so nothing it prints can show one;
# - an `Api` always holds sessions, so "a coordinator with no sign-in reads no cookie" is "a cookie that names no session is no
#   credential" (the same answer);
# - the gateway's authority is the `Host` header of the request (login.mojo), the Rust `Transport::Gateway { authority }`.
# =============================================================================

from hostkeeper_oidc import Clock, KeySource, SpentJtis, Verified

from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_fleet.caller import Caller, Operator, TokenName
from hostkeeper_coordinator_groups.service_ci import ci as check_ci
from hostkeeper_coordinator_groups.service_errors import CiRefused

from hostkeeper_coordinator_api.answers import bearer_in
from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.bearer import operator_of
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.gateway_methods import is_method, method_at
from hostkeeper_coordinator_api.grpc_status import (
    GRPC_PERMISSION_DENIED,
    GRPC_UNAUTHENTICATED,
    GRPC_UNAVAILABLE,
    GRPC_UNIMPLEMENTED,
    GrpcStatus,
)
from hostkeeper_coordinator_api.login import session_of, session_request_ok
from hostkeeper_coordinator_api.operator_pending import is_pending
from hostkeeper_coordinator_api.sessions import SessionView
from hostkeeper_coordinator_api.types import ApiRequest, Surface

comptime SET_DESIRED: StaticString = "/hostkeeper.operator.v1.Releases/SetDesired"
"""The path of `Releases.SetDesired`, which takes CI's token or the operator's."""
comptime CONVERGE: StaticString = "/hostkeeper.operator.v1.Releases/Converge"
"""The path of `Releases.Converge`, which takes CI's token or the operator's: it changes nothing."""
comptime WAIT_CONVERGED: StaticString = "/hostkeeper.operator.v1.Releases/WaitConverged"
"""The path of `Releases.WaitConverged`, which takes CI's token or the operator's, as `Converge`."""
comptime GET_RELEASE: StaticString = "/hostkeeper.operator.v1.Releases/GetRelease"
"""The path of `Releases.GetRelease`, which takes CI's token or the operator's: it changes nothing."""


struct Admitted(Copyable, Movable):
    """What the router learned of a caller before it read the request."""

    var caller: Caller
    """Who calls: an operator, CI (`Caller.ci()`) or no one."""
    var session: Optional[SessionView]
    """The session of a gateway call made as a signed-in user; none for a call made with a token."""
    var via_gateway: Bool
    """Whether the call came over the JSON gateway and not over gRPC."""
    var verified: Optional[Verified]
    """CI's verified token, when the caller is CI; none otherwise."""

    def __init__(
        out self,
        var caller: Caller,
        var session: Optional[SessionView],
        via_gateway: Bool,
        var verified: Optional[Verified] = Optional[Verified](),
    ):
        self.caller = caller^
        self.session = session^
        self.via_gateway = via_gateway
        self.verified = verified^


def session_only_paths() -> List[String]:
    """The methods only a signed-in person's session may call: a bearer is refused them `session_required`. None is, now that the
    `Mdm` service, whose credential writes were the ones, is no longer served (the Rust `SESSION_ONLY` is empty)."""
    return List[String]()


def is_ci_method(path: String) -> Bool:
    """Whether `path` is one of the four methods that take CI's token beside the operator's."""
    return path == SET_DESIRED or path == CONVERGE or path == WAIT_CONVERGED or path == GET_RELEASE


def _unimplemented() -> GrpcStatus:
    """UNIMPLEMENTED with an empty message: what a method this listener does not serve answers."""
    return GrpcStatus(GRPC_UNIMPLEMENTED, "")


def _token_status(code: UInt8, token: String) -> GrpcStatus:
    """The status of a refusal the router makes: `code` with exactly `token` as its message."""
    return GrpcStatus(code, token)


def _ci_verified[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], bearer: Optional[String]) raises GrpcStatus -> Verified:
    """CI's token in `bearer`, verified: the keys' outage is `UNAVAILABLE` `keys_unavailable`, every other refusal `unauthorized`."""
    try:
        return check_ci(api.coordinator, api.ci, bearer)
    except refused:
        if refused.kind == CiRefused.UNAVAILABLE:
            raise _token_status(GRPC_UNAVAILABLE, "keys_unavailable")
        raise _token_status(GRPC_UNAUTHENTICATED, "unauthorized")


def _operator_or_ci[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], bearer: Optional[String]) raises GrpcStatus -> Admitted:
    """The caller of a CI method: the operator's token is told first, so it spends no CI token; else CI's token, verified."""
    try:
        var operator = operator_of(api, bearer)
        return Admitted(Caller.of_operator(operator^), Optional[SessionView](), False)
    except _:
        pass
    var verified = _ci_verified(api, bearer)
    return Admitted(Caller.ci(), Optional[SessionView](), False, Optional[Verified](verified^))


def _operator_only[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], bearer: Optional[String]) raises GrpcStatus -> Admitted:
    """The caller of every other method: the operator's token, else `forbidden` for a CI token (it is verified, and spent, as
    the Rust `Coordinator::caller` does), else `unauthorized`."""
    try:
        var operator = operator_of(api, bearer)
        return Admitted(Caller.of_operator(operator^), Optional[SessionView](), False)
    except _:
        pass
    var is_ci = True
    try:
        _ = check_ci(api.coordinator, api.ci, bearer)
    except _:
        is_ci = False
    if is_ci:
        raise _token_status(GRPC_PERMISSION_DENIED, "forbidden")
    raise _token_status(GRPC_UNAUTHENTICATED, "unauthorized")


def _session_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], request: ApiRequest) raises GrpcStatus -> Optional[Admitted]:
    """The call of the session `request`'s cookie names, if the request is a session's: it has no `Authorization` header and
    its cookie names a live session. Refused `csrf` when it fails the checks of a session's call and `password_change_required`
    while its user must choose a new password; none when the cookie names no live session or the user's name is no token name."""
    var found = session_of(api, request)
    if not found:
        return Optional[Admitted]()
    var view = found.take()
    if not session_request_ok(request, view.csrf):
        raise _token_status(GRPC_PERMISSION_DENIED, "csrf")
    if view.must_change:
        raise _token_status(GRPC_PERMISSION_DENIED, "password_change_required")
    var name = Optional[TokenName]()
    try:
        name = Optional[TokenName](TokenName.parse(view.username))
    except _:
        return Optional[Admitted]()
    return Optional[Admitted](
        Admitted(Caller.of_operator(Operator.named(name.take())), Optional[SessionView](view^), True)
    )


def admit_via[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](
    mut api: Api[B, E, K, S, C],
    path: String,
    request: ApiRequest,
    via_gateway: Bool,
    session_only: List[String] = List[String](),
) raises GrpcStatus -> Admitted:
    """The credential step of a call of the operator method `path`, before the request's message is read. `via_gateway` is the
    JSON gateway, the one place the session cookie is read; the methods of `session_only` refuse a bearer `session_required`.
    Raises `UNIMPLEMENTED` (empty message) for a pending method and for a path the private listener does not serve (the retired
    `Mdm`, an unknown method, another listener's); otherwise the refusal of the credential: `unauthorized`, `forbidden`,
    `keys_unavailable`, `session_required`, `csrf`, `password_change_required`, each the token alone as the message."""
    if is_pending(path):
        raise _unimplemented()
    if request.surface != Surface(Surface.CONTROL):
        raise _unimplemented()
    var found = is_method(path)
    if not found or method_at(found.value()).service == "Mdm":
        raise _unimplemented()
    if via_gateway:
        var session = _session_call(api, request)
        if session:
            return session.take()
    var bearer = bearer_in(request)
    var admitted: Admitted
    if is_ci_method(path):
        admitted = _operator_or_ci(api, bearer)
    else:
        admitted = _operator_only(api, bearer)
    for i in range(len(session_only)):
        if session_only[i] == path:
            raise _token_status(GRPC_PERMISSION_DENIED, "session_required")
    admitted.via_gateway = via_gateway
    return admitted^
