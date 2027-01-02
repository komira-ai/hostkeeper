# =============================================================================
# route.mojo -- the router: one request in, one answer out, over the routes of both surfaces.
# =============================================================================
#
# The port of `route` of crates/hostkeeper-coordinator/src/grpc/mod.rs and `refresh_caches` of service_store.rs. The order is: the caches
# another coordinator made stale are read again; a gRPC call (HTTP/2 and a content type that begins `application/grpc`) is answered by the
# gRPC arm, its status in the headers `grpc-status` and `grpc-message`; on the control surface a POST of a path of the operator API is the
# JSON gateway and any other verb of such a path is 405 `method_not_allowed`; on the heartbeat surface a path under `/repositories/` is the
# repository route; a path under `/v1/xcode/` is not found (step H12); every other request is `handle`'s. After the answer every held wait
# is told to read again. No answer carries a CORS header.
#
# Differences from the Rust: the repository route has no origin client here (`NoOrigin`: 502 `origin_failed`), and a gRPC response is an
# `ApiResponse` whose headers hold the status the Rust sends as a trailer.
# =============================================================================

"""What this file holds: `route`, `refresh_caches` and `ApiHandler`, the `Handler` over an `Api`."""

from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_fleet.stream_port import PollStream
from hostkeeper_coordinator_groups.repository_origin import NoOrigin
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.edit import Part

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.gateway import gateway_answer
from hostkeeper_coordinator_api.gateway_methods import is_method
from hostkeeper_coordinator_api.grpc_route import grpc_call
from hostkeeper_coordinator_api.plain_routes import handle
from hostkeeper_coordinator_api.repository_route import PREFIX as REPOSITORY_PREFIX, repository_answer
from hostkeeper_coordinator_api.run_upgrade import run_upgrade
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Handler, Header, Surface, Upgrade

comptime GRPC_CONTENT_PREFIX: StaticString = "application/grpc"
"""What the content type of a gRPC call begins with."""

comptime XCODE_PREFIX: StaticString = "/v1/xcode/"
"""The path the Xcode routes are under (step H12)."""


def refresh_caches[B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](mut api: Api[B, E, K, S, C]):
    """Reads again each part of the state whose rows another coordinator changed since this one's copy was read."""
    var parts = api.accounts.stale()
    for i in range(len(parts)):
        var part = parts[i]
        if part == Part.DESIRED:
            api.coordinator.core.desired.refresh()
        elif part == Part.OPS:
            api.coordinator.core.ops.refresh()
        elif part == Part.ACCOUNTS:
            api.accounts.refresh()
        elif part == Part.LAYOUT:
            api.coordinator.layout.refresh()
        else:
            api.coordinator.core.verdicts.refresh()


def _is_grpc(request: ApiRequest) -> Bool:
    if not request.http2:
        return False
    var kind = request.header("content-type")
    return Bool(kind) and kind.value().startswith(String(GRPC_CONTENT_PREFIX))


def _error(status: Int, code: String) -> ApiResponse:
    return ApiResponse.json(status, String('{"error":"', code, '"}'))


def _answered[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], var request: ApiRequest) -> ApiResponse:
    if _is_grpc(request):
        var response = grpc_call(api, request)
        var headers = List[Header]()
        headers.append(Header("content-type", response.content_type))
        headers.append(Header("grpc-status", String(Int(response.grpc_status))))
        if response.grpc_message != "":
            headers.append(Header("grpc-message", response.grpc_message))
        return ApiResponse(Int(response.http_status), headers^, response.body.copy())
    if request.surface == Surface(Surface.CONTROL) and is_method(request.path):
        if request.method == "POST":
            return gateway_answer(api, request)
        return _error(405, "method_not_allowed")
    if request.surface == Surface(Surface.HEARTBEAT) and request.path.startswith(String(REPOSITORY_PREFIX)):
        var origin = NoOrigin()
        return repository_answer(api, origin, request)
    if request.path.startswith(String(XCODE_PREFIX)):
        return _error(404, "not_found")
    return handle(api, request)


def route[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], var request: ApiRequest) -> ApiResponse:
    """The answer to `request`, whichever route it is for."""
    refresh_caches(api)
    var answer = _answered(api, request^)
    api.coordinator.core.waits.changed()
    return answer^


struct ApiHandler[B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](Handler):
    """An `Api` as the `Handler` a listener serves requests with."""

    var api: Api[Self.B, Self.E, Self.K, Self.S, Self.C]

    def __init__(out self, var api: Api[Self.B, Self.E, Self.K, Self.S, Self.C]):
        self.api = api^

    def handle(mut self, var request: ApiRequest) -> ApiResponse:
        return route(self.api, request^)

    def upgraded[
        P: PollStream & Deinitable
    ](mut self, var stream: P, upgrade: Upgrade, var ahead: List[UInt8], written: Bool):
        run_upgrade(self.api, stream^, upgrade, ahead^, written)
