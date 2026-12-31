# =============================================================================
# status_json.mojo -- `GET /v1/status` as JSON: the exact bytes the serde types of the Rust write.
# =============================================================================
#
# The port of the serde shape of `Status`, `HostStatus`, `ServiceHostStatus`, `ServiceStatus` and `AgentStatus` of
# crates/hostkeeper-coordinator/src/status.rs. Top-level keys: `desired` (null for none), `services`, `quiet`, `services_dropped`,
# `extras_dropped` (only when not empty), `hosts`, `per_service`, `ops` (only when not empty), `commit`. A host is `node_id`, `agent`,
# `role`, `live`, `up`, `holds_slot`, `silent_secs` and then the members of its last heartbeat (which has no `agent`); in a service it
# ends with `hold` (null for none) and `held_on_bad_version` (only when true). `order`, `plan`, `unheard` and `groups` are never written.
#
# Differences from the Rust: `server_certificate` is not written (it is the enrollment's, step H14).
# =============================================================================

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis
from hostkeeper_wire import Agent

from hostkeeper_coordinator_api.answers import json_answer, json_quote
from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.convergence_json import convergence_json
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.status_build import NoExtras, status_of
from hostkeeper_coordinator_api.status_types import AgentStatus, HostStatus, ServiceHostStatus, ServiceStatus, Status
from hostkeeper_coordinator_api.types import ApiResponse


def _agent_json(agent: AgentStatus) -> String:
    var out = String('{"name":', json_quote(agent.name))
    if agent.version:
        out += String(',"version":', json_quote(agent.version.value()))
    out += "}"
    return out^


def _host_members(host: HostStatus) -> String:
    """The members of a host without the braces: its own, then those of its last heartbeat."""
    var out = String(
        '"node_id":',
        json_quote(host.node_id),
        ',"agent":',
        _agent_json(host.agent),
        ',"role":',
        json_quote(host.role),
        ',"live":',
        "true" if host.live else "false",
        ',"up":',
        "true" if host.up else "false",
        ',"holds_slot":',
        "true" if host.holds_slot else "false",
        ',"silent_secs":',
        host.silent_secs,
    )
    var beat = host.beat.copy()
    beat.agent = Optional[Agent]()
    var text = beat.write()
    out += ","
    out += String(text[byte = 1 : len(text.as_bytes()) - 1])
    return out^


def _host_json(host: HostStatus) -> String:
    return String("{", _host_members(host), "}")


def _service_host_json(one: ServiceHostStatus) -> String:
    var out = String("{", _host_members(one.host), ',"hold":')
    if one.hold:
        out += json_quote(one.hold.value())
    else:
        out += "null"
    if one.held_on_bad_version:
        out += ',"held_on_bad_version":true'
    out += "}"
    return out^


def _desired_json(text: Optional[String]) -> String:
    if text:
        return text.value()
    return String("null")


def _service_json(one: ServiceStatus) -> String:
    var out = String('{"desired":', _desired_json(one.desired_json), ',"roles":[')
    for i in range(len(one.roles)):
        if i > 0:
            out += ","
        ref r = one.roles[i]
        out += String(
            '{"role":', json_quote(r.role), ',"at_desired":', r.at_desired, ',"updating":', r.updating, ',"failed":', r.failed, ',"down":', r.down, "}"
        )
    out += '],"hosts":['
    for i in range(len(one.hosts)):
        if i > 0:
            out += ","
        out += _service_host_json(one.hosts[i])
    out += "]"
    if len(one.members) > 0:
        out += ',"members":['
        for i in range(len(one.members)):
            if i > 0:
                out += ","
            ref m = one.members[i]
            out += String('{"node_id":', json_quote(m.node_id), ',"role":', json_quote(m.role), ',"membership":', json_quote(m.membership.as_str()))
            if m.reason:
                out += String(',"reason":', json_quote(m.reason.value()))
            out += "}"
        out += "]"
    out += String(',"up":', one.up, ',"slots_held":', one.slots_held, ',"convergence":', convergence_json(one.convergence), "}")
    return out^


def status_json(status: Status) -> String:
    """`status` as the JSON text serde writes."""
    var out = String('{"desired":', _desired_json(status.desired_json), ',"services":{')
    for i in range(len(status.services_json)):
        if i > 0:
            out += ","
        out += String(json_quote(status.services_json.key_at(i)), ":", status.services_json.value_at(i))
    out += String('},"quiet":', "true" if status.quiet else "false", ',"services_dropped":', status.services_dropped)
    if len(status.extras_dropped) > 0:
        out += ',"extras_dropped":{'
        for i in range(len(status.extras_dropped)):
            if i > 0:
                out += ","
            out += String(json_quote(status.extras_dropped.key_at(i)), ":", status.extras_dropped.value_at(i))
        out += "}"
    out += ',"hosts":['
    for i in range(len(status.hosts)):
        if i > 0:
            out += ","
        out += _host_json(status.hosts[i])
    out += '],"per_service":{'
    for i in range(len(status.per_service)):
        if i > 0:
            out += ","
        out += String(json_quote(status.per_service.key_at(i)), ":", _service_json(status.per_service.value_at(i)))
    out += "}"
    if not status.ops.is_empty():
        out += String(',"ops":', status.ops.to_json().serialize())
    out += String(',"commit":', json_quote(status.commit), "}")
    return out^


def status_answer[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C]) -> ApiResponse:
    """200 and the status of the coordinator as JSON."""
    var extras = NoExtras()
    return json_answer(200, status_json(status_of(api, extras)))
