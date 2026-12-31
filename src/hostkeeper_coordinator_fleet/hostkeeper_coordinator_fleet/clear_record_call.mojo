# =============================================================================
# clear_record_call.mojo -- `Hosts.ClearRecord`: an operator orders a host to set aside its step record of a service.
# =============================================================================
#
# The port of `Coordinator::clear_record` of crates/hostkeeper-coordinator/src/clear_record.rs. The order goes only to a
# daemon that announced the feature (`clear_record.FEATURE`): the call is refused `daemon_too_old` for any other host and
# nothing is ordered. An accepted call writes the audit line `record_cleared` (the operator, the host, the service) before
# the order is queued, so a call refused `store_failed` or `audit_unavailable` orders nothing either. Asking again while
# the order waits answers the same order id and writes nothing. The queue is in memory only.
#
# Differences from the Rust: a free function over the fleet's state, the ops store and the services the caller resolved
# (`package_def`, whose host-group half is the caller's: it passes the `Services` that list the package); the request's
# two fields are arguments; a refusal is raised as a `ClearRefused`.
# =============================================================================

from hostkeeper_proto.operator import HostsRefusal
from hostkeeper_wire import HostId

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.ops_store import OpsStore, Write

from hostkeeper_decide.services import Services

from hostkeeper_coordinator_fleet.caller import Caller, Operator, hosts_refusal_of, refusal_of
from hostkeeper_coordinator_fleet.clear_record import ACTION, FEATURE, order_id
from hostkeeper_coordinator_fleet.fleet_state import FleetState


struct ClearRefused(Copyable, Movable, Writable):
    """Why `Hosts.ClearRecord` refused a call."""

    var refusal: HostsRefusal

    def __init__(out self, refusal: HostsRefusal):
        self.refusal = refusal

    def write_to(self, mut writer: Some[Writer]):
        writer.write("hosts refusal ", self.refusal.value)


def _refused(number: Int) -> ClearRefused:
    return ClearRefused(HostsRefusal(number))


def clear_record[
    B: Backend
](
    caller: Caller, ops: OpsStore[B], services: Services, mut state: FleetState, node_id: String, service: String
) raises ClearRefused -> String:
    """`Hosts.ClearRecord`: queues a `clear_record` of the service for the host's next heartbeat, after its `record_cleared`
    audit line is written, and answers the order's id. A second call while the first order waits answers that order's id
    and changes nothing. Refused: `unauthorized`, `forbidden`, `invalid_request` (the node id), `unknown_service`,
    `unknown_host` (not heard from since the coordinator started), `daemon_too_old`, `store_failed` and
    `audit_unavailable` (the audit line was not written). A refused call orders nothing and writes nothing."""
    var by: Operator
    try:
        by = caller.operator()
    except denied:
        raise ClearRefused(refusal_of[HostsRefusal](denied))
    var id: HostId
    try:
        id = HostId.parse(node_id)
    except _:
        raise _refused(HostsRefusal.HOSTS_REFUSAL_INVALID_REQUEST)
    var def_ = services.get(service)
    if not def_:
        raise _refused(HostsRefusal.HOSTS_REFUSAL_UNKNOWN_SERVICE)
    if not state.fleet.node(id):
        raise _refused(HostsRefusal.HOSTS_REFUSAL_UNKNOWN_HOST)
    if not state.fleet.announced(id, String(FEATURE)):
        raise _refused(HostsRefusal.HOSTS_REFUSAL_DAEMON_TOO_OLD)
    var waiting = state.clear_records.queued(id, def_.value().name)
    if waiting:
        return waiting.take()
    var audit = AuditEntry.by_operator(by.name(), by.api_token(), String(ACTION))
    audit.service = Optional[String](def_.value().name.copy())
    audit.node_id = Optional[String](id.as_str())
    var seq: UInt64
    try:
        var open = ops.open_change(Write.BEFORE_MEMORY)
        seq = ops.land(open^, audit^).seq
    except why:
        raise ClearRefused(hosts_refusal_of(why))
    var made = order_id(seq)
    state.clear_records.queue(id, def_.value().name, made)
    return made
