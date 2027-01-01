# =============================================================================
# heartbeat_fold.mojo -- a beat of a host noted in the fleet: the node it makes and the services that count it.
# =============================================================================
#
# The port of `node_of`, `Hearing` and `Coordinator::fold` of crates/hostkeeper-coordinator/src/service_decide.rs. Each service
# that counts the host records its word, a service that no longer counts it forgets it (or keeps what an update it still runs
# occupies), as a heartbeat has always been noted. A package of a host group whose word is a failure the host can clear by
# itself is retried once its backoff has passed.
#
# Differences from the Rust: the node is the pure `Node` of hostkeeper_decide, which has no `sent_unix`, certificate, trusted
# root or maintenance fields: the certificate and clock fields are kept by `FleetState.note_cert`, and the maintenance turn is
# the seam's (seams.mojo); `fold` takes the `FleetState` where the Rust takes the `Fleet` that holds the rest.
# =============================================================================

from hostkeeper_wire import Heartbeat, HostId, ServiceBeat

from hostkeeper_coordinator_store.ops_state import OpsState

from hostkeeper_decide.host import Node

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.membership import Standing, standing
from hostkeeper_coordinator_fleet.seams import Basis


struct Hearing(Movable):
    """One beat of a host, to note in the fleet."""

    var host: HostId
    var role: String
    """The role its certificate names (in group mode, its group's name)."""
    var legacy: Optional[String]
    """The service its top level speaks for, if any."""
    var node: Node
    var beat: Heartbeat
    var announced: List[ServiceBeat]
    var own: Optional[ServiceBeat]
    """The agent's own entry, taken out of the beat's list (`own_beat`)."""

    def __init__(
        out self,
        var host: HostId,
        var role: String,
        var legacy: Optional[String],
        var node: Node,
        var beat: Heartbeat,
        var announced: List[ServiceBeat],
        var own: Optional[ServiceBeat],
    ):
        self.host = host^
        self.role = role^
        self.legacy = legacy^
        self.node = node^
        self.beat = beat^
        self.announced = announced^
        self.own = own^


def node_of(role: String, legacy: Optional[String], beat: Heartbeat, seen: Int) -> Node:
    """The node a beat of a host makes: what it runs from its certificate's `role`, by the services `beat` names, heard at
    `seen`."""
    var node = Node(role.copy(), beat.platform, seen)
    node.features = beat.agent_features.copy()
    node.agent = beat.agent.copy()
    if legacy:
        node.announced.put(legacy.value().copy(), beat.health)
    if beat.services:
        for i in range(len(beat.services.value())):
            node.announced.put(beat.services.value()[i].name.copy(), beat.services.value()[i].health)
    return node^


def fold(mut state: FleetState, basis: Basis, ops: OpsState, var hearing: Hearing, now: Int):
    """Notes `hearing`, a beat of a host decided over `basis` with the operations state `ops`, in `state` at `now`."""
    var host = hearing.host.copy()
    var platform = hearing.beat.platform
    var defs = basis.services.defs()
    for i in range(len(defs)):
        if standing(defs[i], host, hearing.node, ops, now) == Standing.DROPPED:
            state.fleet.forget_in(defs[i].name, host)
    if hearing.legacy:
        var name = hearing.legacy.value().copy()
        var def_ = basis.services.get(name)
        if def_ and standing(def_.value(), host, hearing.node, ops, now) == Standing.DROPPED:
            state.record_outside_in(name, host.copy(), hearing.role, hearing.beat.copy(), now)
        elif not def_ or standing(def_.value(), host, hearing.node, ops, now) == Standing.COUNTED:
            state.record_named_in(name, host.copy(), hearing.role, hearing.beat.copy(), now)
    var entries = hearing.announced.copy()
    if hearing.own:
        entries.append(hearing.own.value().copy())
    for i in range(len(entries)):
        var one = entries[i].copy()
        var def_ = basis.services.get(one.name)
        if not def_:
            continue
        var how = standing(def_.value(), host, hearing.node, ops, now)
        if how == Standing.COUNTED:
            state.record_named_in(one.name, host.copy(), hearing.role, one.as_heartbeat(platform), now)
            # A package of a host group: a failure the host can clear by itself is ordered again once the group's
            # `defer_backoff` has passed.
            if def_.value().scope:
                _ = state.retry_by_itself(def_.value().name, host, def_.value().defer_backoff, now)
            continue
        # A host taken off the service while it ran an update of it says when that ends.
        var uninstalling = False
        var assigned = ops.assignments.get(def_.value().name)
        if assigned:
            uninstalling = assigned.value().uninstall.contains(host.as_str())
        var unheld = not state.fleet.get_in(one.name, host) and Bool(state.fleet.occupant(one.name, host))
        if how == Standing.DROPPED or uninstalling or unheld:
            state.record_outside_in(one.name, host.copy(), hearing.role, one.as_heartbeat(platform), now)
