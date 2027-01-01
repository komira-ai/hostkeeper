# =============================================================================
# repository_route.mojo -- `GET /repositories/...` on the heartbeat surface: a private repository served to the hosts of one group.
# =============================================================================
#
# The port of the route of crates/hostkeeper-coordinator/src/repository_serve.rs (`serve`, `caller`, `plain`). The caller is a host: its
# client certificate names one, first as a farm-CA updater (`identity_of` under the coordinator's namespaces), then as a host the
# enrollment issued a certificate to (`Enrolling.admit`). No certificate and a certificate that names no host are 403 `forbidden`; a
# denied or retiring host is 403 `denied`; a method other than `GET` is 405 `method_not_allowed`. The rest (what the path asks for, the
# group of the host, the origin) is `hostkeeper_coordinator_groups.repository_serve`.
#
# Differences from the Rust: the origin's file is held whole (the groups' seam answers bytes), so the answer is a plain `ApiResponse`.
# =============================================================================

"""What this file holds: `repository_answer`, the route of the repository files, and its path prefix."""

from hostkeeper_oidc import Clock, KeySource, SpentJtis
from hostkeeper_wire.identity import Identity, identity_of

from hostkeeper_coordinator_enrollment.identity import Admission
from hostkeeper_coordinator_groups.repository_serve import Served, Wanted, answer_for, group_of
from hostkeeper_coordinator_groups.seams import Origin
from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Header

comptime PREFIX: StaticString = "/repositories/"
"""The path every route of this module is under."""

comptime _DENIED: StaticString = "denied"
comptime _OCTET_STREAM: StaticString = "application/octet-stream"


def _error(status: Int, code: String) -> ApiResponse:
    return ApiResponse.json(status, String('{"error":"', code, '"}'))


def _identified[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], der: List[UInt8]) -> Optional[Identity]:
    """The host `der` names: a farm-CA updater first, else a host the enrollment issued a certificate to."""
    try:
        return Optional[Identity](identity_of(der, api.coordinator.core.prefixes))
    except:
        pass
    try:
        var admission = api.enrolled.admit(Span(der))
        return admission.identity.copy()
    except:
        return Optional[Identity]()


def repository_answer[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock, O: Origin
](mut api: Api[B, E, K, S, C], mut origin: O, request: ApiRequest) -> ApiResponse:
    """The answer to `request`, a request for a path under `PREFIX` on the heartbeat surface, with `origin` the reader of the
    repository's host."""
    if request.method != "GET":
        return _error(405, "method_not_allowed")
    if not request.peer.der:
        return _error(403, "forbidden")
    var found = _identified(api, request.peer.der.value())
    if not found:
        return _error(403, "forbidden")
    ref identity = found.value()
    if api.enrolled.admission(identity.host_id.copy()).kind != Admission.ADMITTED:
        return _error(403, String(_DENIED))
    if not Wanted.of(request.path):
        return _error(404, "not_found")
    var group = group_of(api.coordinator, api.enrolled, identity.host_id, identity.role.name())
    var served = answer_for(api.coordinator, origin, identity.host_id, group, request.path)
    if served.kind == Served.FOUND:
        var headers = List[Header]()
        headers.append(Header("content-length", String(len(served.body))))
        headers.append(Header("content-type", String(_OCTET_STREAM)))
        return ApiResponse(200, headers^, served.body.copy())
    if served.kind == Served.NOT_FOUND:
        return _error(404, "not_found")
    return _error(502, "origin_failed")
