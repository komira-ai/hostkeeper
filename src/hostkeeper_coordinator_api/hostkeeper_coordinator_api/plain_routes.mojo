# =============================================================================
# plain_routes.mojo -- the routes of the JSON surfaces that are not gRPC, the gateway or the repository files.
# =============================================================================
#
# The port of `handle` of crates/hostkeeper-coordinator/src/http.rs, in its order: the web app's files (control surface, with a `--ui-dir`),
# the four sign-in routes (control surface), then by surface and verb: `POST /v1/heartbeat` on the heartbeat surface; `POST /v1/desired`,
# `POST /v1/operator`, `GET /v1/status`, `GET /v1/version` and `GET /v1/convergence` on the control surface. A known path with another
# verb is 405 `method_not_allowed`; every other request is 404 `not_found`. No answer carries a CORS header.
#
# `/v1/desired` takes CI's token and `/v1/convergence` too; `/v1/status` and `/v1/operator` take an operator's credential, and
# `/v1/operator` is judged before its body is read. A body past its limit (4096 bytes) is 400 `bad_request`.
#
# The web app's files come first; then, on the control surface, `GET /v1/ssh/terminal` and `GET /console/v1/stream/<session>`, the openings of
# the two WebSockets (websocket_routes.mojo; another verb is 405 `method_not_allowed`), before the sign-in routes.
#
# Differences from the Rust: `/healthz` and `/readyz` are not routes of either surface here (the Rust serves them on a listener of their
# own); the body is held whole in the request.
# =============================================================================

"""What this file holds: `handle`, the answer to a request that is neither gRPC, a gateway call nor a repository read."""

from hostkeeper_oidc import Clock, KeySource, SpentJtis
from hostkeeper_wire.wire import HEARTBEAT_PATH

from hostkeeper_coordinator_fleet.caller import Operator
from hostkeeper_coordinator_groups.group_seams import GroupSeams
from hostkeeper_coordinator_groups.operate import OperateError, operate_as
from hostkeeper_coordinator_groups.service_ci import ci, set_desired_noting
from hostkeeper_coordinator_groups.service_errors import CiRefused, SetError
from hostkeeper_coordinator_groups.service_set import Set
from hostkeeper_coordinator_store._json import ObjectWriter, json_strings, write_text
from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_api.answers import bearer_in, error_answer
from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.bearer import operator_of
from hostkeeper_coordinator_api.convergence_json import convergence_answer
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.heartbeat_route import heartbeat_answer
from hostkeeper_coordinator_api.limits import (
    CONVERGENCE_PATH,
    DESIRED_PATH,
    MAX_DESIRED_BYTES,
    MAX_OPERATOR_BYTES,
    OPERATOR_PATH,
    STATUS_PATH,
    VERSION_PATH,
)
from hostkeeper_coordinator_api.login_routes import is_route, login_route
from hostkeeper_coordinator_api.status_json import status_answer
from hostkeeper_coordinator_api.types import ApiRequest, ApiResponse, Surface
from hostkeeper_coordinator_api.ui import OsOpener, UiDir, ui_answer
from hostkeeper_coordinator_api.utf8 import is_utf8, text_of
from hostkeeper_coordinator_api.version_route import answer_for
from hostkeeper_coordinator_api.websocket_routes import (
    CONSOLE_PREFIX,
    TERMINAL_PATH,
    console_stream_answer,
    ssh_terminal_answer,
)

comptime _SERVICE_QUERY: StaticString = "service="


def _body_of(request: ApiRequest, limit: Int) -> Optional[String]:
    """The body as text, none when it is over `limit` bytes or is not UTF-8."""
    if len(request.body) > limit or not is_utf8(request.body):
        return Optional[String]()
    return Optional[String](text_of(request.body))


def _set_json(set: Set) -> String:
    """The answer to a set: the state as stored, then, only when there are any, the roles whose limits were dropped."""
    var writer = ObjectWriter(False)
    set.desired.put_members(writer)
    if len(set.dropped_roles) > 0:
        writer.put("dropped_roles", json_strings(set.dropped_roles))
    return write_text(writer^.build())


def _set_refused(why: SetError) -> ApiResponse:
    if why.kind == SetError.UNAUTHORIZED:
        return error_answer(401, "unauthorized")
    if why.kind == SetError.UNAVAILABLE:
        return error_answer(503, "unavailable")
    if why.kind == SetError.FORBIDDEN:
        return error_answer(403, "forbidden")
    if why.kind == SetError.STORE or why.kind == SetError.OPS:
        return error_answer(500, "internal")
    var reason = why.reason()
    if (
        why.kind == SetError.INVALID
        or why.kind == SetError.UNPARSEABLE_VERSION
        or why.kind == SetError.TARGET_INVALID
        or why.kind == SetError.LIMITS_IN_HOST_GROUP
    ):
        return error_answer(400, reason.value().copy() if reason else String("bad_request"))
    return error_answer(409, reason.value().copy() if reason else String("conflict"))


def _desired[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], request: ApiRequest) -> ApiResponse:
    var token = bearer_in(request)
    var body = _body_of(request, MAX_DESIRED_BYTES)
    if not body:
        return error_answer(400, "bad_request")
    var seams = GroupSeams[E](
        api.enrolled.copy(),
        api.coordinator.core.desired.held_copy(),
        api.coordinator.core.ops.state(),
        api.coordinator.core.services.copy(),
    )
    try:
        var set = set_desired_noting(api.coordinator, seams, api.ci, token, body.value())
        return ApiResponse.json(200, _set_json(set))
    except why:
        return _set_refused(why)


def _operator[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], request: ApiRequest) -> ApiResponse:
    var by: Operator
    try:
        by = operator_of(api, bearer_in(request))
    except _denied:
        return error_answer(401, "unauthorized")
    var body = _body_of(request, MAX_OPERATOR_BYTES)
    if not body:
        return error_answer(400, "bad_request")
    var seams = GroupSeams[E](
        api.enrolled.copy(),
        api.coordinator.core.desired.held_copy(),
        api.coordinator.core.ops.state(),
        api.coordinator.core.services.copy(),
    )
    try:
        var entry = operate_as(api.coordinator, seams, by, body.value())
        return ApiResponse.json(200, write_text(entry.to_json()))
    except why:
        if why.kind == OperateError.STORE:
            return error_answer(500, "internal")
        return error_answer(400, "bad_request")


def _status[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], request: ApiRequest) -> ApiResponse:
    try:
        _ = operator_of(api, bearer_in(request))
    except _denied:
        return error_answer(401, "unauthorized")
    return status_answer(api)


def _service_of(query: String, legacy: Optional[String]) -> Optional[String]:
    """The service a convergence read asks for: the legacy service with no query (none if there is none), else the query must be
    exactly `service=<name>`."""
    if query == "":
        return legacy.copy()
    var prefix = String(_SERVICE_QUERY)
    if not query.startswith(prefix):
        return Optional[String]()
    var name = String(query[byte = prefix.byte_length() : query.byte_length()])
    if "&" in name:
        return Optional[String]()
    return Optional[String](name^)


def _convergence[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], request: ApiRequest) -> ApiResponse:
    var service = _service_of(request.query, api.coordinator.core.legacy)
    if not service:
        return error_answer(400, "bad_request")
    try:
        _ = ci(api.coordinator, api.ci, bearer_in(request))
    except refused:
        if refused.kind == CiRefused.UNAVAILABLE:
            return error_answer(503, "unavailable")
        return error_answer(401, "unauthorized")
    return convergence_answer(api, service.value())


def _files[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](api: Api[B, E, K, S, C], request: ApiRequest) -> Optional[ApiResponse]:
    """The web app's answer, when the coordinator has a directory of files and the path is below its prefix."""
    if not api.config.ui_dir:
        return Optional[ApiResponse]()
    try:
        var ui = UiDir(api.config.ui_dir.value())
        var opener = OsOpener()
        return ui_answer(ui, opener, request.method, request.path)
    except:
        return Optional[ApiResponse]()


def handle[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], request: ApiRequest) -> ApiResponse:
    """The answer to `request`, which no other route took."""
    var control = request.surface == Surface(Surface.CONTROL)
    var path = request.path
    if control:
        var file = _files(api, request)
        if file:
            return file.take()
        if path == String(TERMINAL_PATH):
            return ssh_terminal_answer(api, request) if request.method == "GET" else error_answer(405, "method_not_allowed")
        if path.startswith(String(CONSOLE_PREFIX)):
            if request.method != "GET":
                return error_answer(405, "method_not_allowed")
            return console_stream_answer(api, request, String(path[byte = String(CONSOLE_PREFIX).byte_length() :]))
        if is_route(path):
            return login_route(api, request)
    if request.surface == Surface(Surface.HEARTBEAT) and path == String(HEARTBEAT_PATH):
        if request.method == "POST":
            return heartbeat_answer(api, request.copy())
        return error_answer(405, "method_not_allowed")
    if control:
        var post = request.method == "POST"
        var get = request.method == "GET"
        if path == String(DESIRED_PATH):
            return _desired(api, request) if post else error_answer(405, "method_not_allowed")
        if path == String(OPERATOR_PATH):
            return _operator(api, request) if post else error_answer(405, "method_not_allowed")
        if path == String(STATUS_PATH):
            return _status(api, request) if get else error_answer(405, "method_not_allowed")
        if path == String(VERSION_PATH):
            if get:
                return answer_for(api.config.version, api.coordinator.core.commit, request.query)
            return error_answer(405, "method_not_allowed")
        if path == String(CONVERGENCE_PATH):
            return _convergence(api, request) if get else error_answer(405, "method_not_allowed")
    return error_answer(404, "not_found")
