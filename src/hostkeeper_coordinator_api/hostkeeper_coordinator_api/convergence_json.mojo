# =============================================================================
# convergence_json.mojo -- the convergence as JSON, and `GET /v1/convergence` for a service.
# =============================================================================
#
# The port of the serde shape of `Convergence` (crates/hostkeeper-coordinator/src/converge.rs) and of `Coordinator::convergence` of
# service_ci.rs once the CI token is checked. Key order: `desired` (null for none), `quiet`, `state`, `roles`, then `halt`, `hosts`,
# `picks` and `in_repair` when there is something to say (`in_repair` only when it is not empty), `commit`.
#
# The CI check and the choice of the service by the query are the router's (plain_routes.mojo): `convergence_answer` takes the name.
# =============================================================================

from hostkeeper_coordinator_fleet.converge_types import Convergence
from hostkeeper_coordinator_groups.group_converge import convergence_verified
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_api.answers import error_answer, json_answer, json_quote
from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.status_build import seams_of
from hostkeeper_coordinator_api.types import ApiResponse


def convergence_json(c: Convergence) -> String:
    """`c` as the JSON text serde writes."""
    var out = String('{"desired":')
    if c.desired:
        out += json_quote(c.desired.value().as_str())
    else:
        out += "null"
    out += String(',"quiet":', "true" if c.quiet else "false", ',"state":', json_quote(c.state.as_str()), ',"roles":[')
    for i in range(len(c.roles)):
        if i > 0:
            out += ","
        ref r = c.roles[i]
        out += String(
            '{"role":', json_quote(r.role), ',"at_desired":', r.at_desired, ',"updating":', r.updating, ',"failed":', r.failed, ',"down":', r.down, "}"
        )
    out += "]"
    if c.halt:
        ref h = c.halt.value()
        out += String(
            ',"halt":{"node_id":', json_quote(h.node_id), ',"check":', json_quote(h.check), ',"target":', json_quote(h.target.as_str()), "}"
        )
    if c.hosts:
        ref n = c.hosts.value()
        out += String(
            ',"hosts":{"missing":', n.missing, ',"absent":', n.absent, ',"excluded":', n.excluded, ',"unmanaged":', n.unmanaged, ',"deferred":', n.deferred, "}"
        )
    if c.picks:
        ref p = c.picks.value()
        out += String(
            ',"picks":{"picked":',
            p.picked,
            ',"no_target":',
            p.no_target,
            ',"no_build_for_host":',
            p.no_build_for_host,
            ',"installer_dropped":',
            p.installer_dropped,
            ',"dropped":[',
        )
        for i in range(len(p.dropped)):
            if i > 0:
                out += ","
            out += json_quote(p.dropped[i])
        out += "]}"
    if len(c.in_repair) > 0:
        out += ',"in_repair":['
        for i in range(len(c.in_repair)):
            if i > 0:
                out += ","
            out += json_quote(c.in_repair[i])
        out += "]"
    out += String(',"commit":', json_quote(c.commit), "}")
    return out^


def convergence_answer[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], service: String) -> ApiResponse:
    """Where the hosts of `service` stand: 200 with the convergence, or 404 `not_found` for a service the coordinator does not manage
    or a host group that does not list it."""
    var seams = seams_of(api)
    try:
        var c = convergence_verified(api.coordinator, seams, service)
        return json_answer(200, convergence_json(c))
    except:
        return error_answer(404, "not_found")
