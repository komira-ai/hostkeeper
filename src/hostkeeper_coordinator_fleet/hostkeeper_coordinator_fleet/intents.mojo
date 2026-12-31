# =============================================================================
# intents.mojo -- the uninstall intents at a host's heartbeat.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/intents.rs. An intent an operator's `Unassign` recorded stands until the
# host reports the service gone from the services it lists, or until the service is assigned to the host again. Either way
# the coordinator clears it, as its own change in the ops file and the audit (`uninstalled`, `uninstall_cancelled`). Only an
# agent that lists every service it runs (`heartbeat-v2`) can report a service gone. An intent whose clear cannot be written
# stands, and is cleared at the host's next heartbeat; the rollout gate orders no uninstall meanwhile, since the host no
# longer lists the service or is assigned it again.
#
# Differences from the Rust: a change is the open and land pair of `OpsStore` where the Rust takes a closure; `settle`
# takes the `FleetState` and changes its fleet.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_wire import HostId

from hostkeeper_coordinator_store.assignment import ServiceAssignments
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.ops_store import OpsStore, Write

from hostkeeper_decide.consts import HEARTBEAT_V2
from hostkeeper_decide.services import Services

from hostkeeper_coordinator_fleet.bridge import marks_of
from hostkeeper_coordinator_fleet.consts import COORDINATOR
from hostkeeper_coordinator_fleet.fleet_state import FleetState

comptime UNINSTALLED: StaticString = "uninstalled"
"""The audit action of an intent cleared because the host reported the service gone."""
comptime CANCELLED: StaticString = "uninstall_cancelled"
"""The audit action of an intent cleared because the service is assigned to the host again."""


struct _Ended(Copyable, Movable):
    """An intent that ends: its service and the audit action."""

    var service: String
    var action: String

    def __init__(out self, var service: String, var action: String):
        self.service = service^
        self.action = action^


def _clear[B: Backend](ops: OpsStore[B], service: String, id: HostId, entry: AuditEntry) raises OpsError:
    """The change that clears the intent of the host `id` for `service`."""
    var open = ops.open_change(Write.BEFORE_MEMORY)
    var held = open.state.assignments.get(service)
    var entries = ServiceAssignments()
    if held:
        entries = held.take()
    _ = entries.uninstall.remove(id.as_str())
    _ = open.state.assignments.insert(service, entries^)
    var keys = open.state.assignments.keys()
    for i in range(len(keys)):
        if open.state.assignments.get(keys[i]).value().is_empty():
            _ = open.state.assignments.remove(keys[i])
    _ = ops.land(open^, entry.copy())


def settle[B: Backend](ops: OpsStore[B], services: Services, mut state: FleetState, id: HostId):
    """Clears the uninstall intents of the host `id` that its heartbeat, just noted in `state`, ends, and forgets the host
    for each service it reported gone (`Fleet.drop_in`), so that nothing of it holds a slot. Called under the fleet's lock,
    after the heartbeat is noted and before any decision; the fleet's marks are refreshed after."""
    var lists_all = state.fleet.announced(id, String(HEARTBEAT_V2))
    var ended = List[_Ended]()
    var current = ops.state()
    for i in range(len(current.assignments)):
        var service = current.assignments.key_at(i)
        if not current.assignments.value_at(i).uninstall.contains(id.as_str()):
            continue
        var def_ = services.get(service)
        if def_ and state.fleet.is_assigned(def_.value(), id):
            ended.append(_Ended(service^, String(CANCELLED)))
        elif lists_all and not state.fleet.lists(id, service):
            ended.append(_Ended(service^, String(UNINSTALLED)))
    for i in range(len(ended)):
        var audit = AuditEntry.new(String(COORDINATOR), ended[i].action)
        audit.service = Optional[String](ended[i].service.copy())
        audit.node_id = Optional[String](id.as_str())
        var group = services.group()
        if group:
            audit.host_group = Optional[String](group.value().as_str())
        try:
            _clear(ops, ended[i].service, id, audit)
            if ended[i].action == String(UNINSTALLED):
                state.fleet.drop_in(ended[i].service, id)
        except why:
            error[
                "an uninstall intent could not be cleared: it stands, and is cleared at the host's next heartbeat",
                "hostkeeper_coordinator_fleet.intents",
            ](
                Field("why", ArgStr(String(why))),
                Field("service", ArgStr(ended[i].service.copy())),
                Field("node_id", ArgStr(id.as_str())),
            )
    state.fleet.set_marks(marks_of(ops.state()))
