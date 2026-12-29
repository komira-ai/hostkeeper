# =============================================================================
# facts_state.mojo -- the generation of the facts each host reported.
# =============================================================================
#
# The port of `Reported`, `FEATURE` and `Coordinator::facts_asked` / `hear_facts` of crates/hostkeeper-coordinator/src/facts.rs
# (docs/design/hostgroups.md, sections 6.4 and 9). A daemon that announces `facts-v1` reports, in `facts_generation`, the
# generation of the facts it last wrote; the fleet keeps the one it reported in its last heartbeat over gRPC, and a host
# that is moving into another group is ordered nothing until its heartbeat reports the generation its move raised. A daemon
# that did not announce the feature, one that beats over the JSON route and a coordinator that does not advertise the
# feature have no facts and are not held for them. The generations themselves (`Generations`) and the audit actions that raise
# one (`facts_raises`) are the store's (facts_generations.mojo, pg_edit.mojo); the facts a heartbeat's answer carries
# (`host_facts`, `approved_group`) need the enrollment, a later step's.
#
# Differences from the Rust: `hear_facts` is a function of the `Reported` and the facts of the request, where the Rust's is a
# method of the coordinator that takes the fleet's lock.
# =============================================================================

from hostkeeper_proto.agent import HeartbeatRequest
from hostkeeper_wire import HostId

from hostkeeper_decide.ordered import SMap

from hostkeeper_coordinator_fleet.consts import FACTS_FEATURE


struct Reported(Copyable, Movable):
    """The generation each host that announced `facts-v1` over gRPC reported in its last heartbeat: none while it has
    reported none. A host that did not announce it has no entry."""

    var _said: SMap[Optional[UInt64]]
    """Keyed by host id."""

    def __init__(out self):
        self._said = SMap[Optional[UInt64]]()

    def hear(mut self, id: HostId, announced: Bool, generation: Optional[UInt64]):
        """Notes what the last heartbeat of the host `id` said: the generation it reported, or, when it did not announce the
        feature (`announced` is false), nothing."""
        if announced:
            self._said.put(id.as_str(), generation.copy())
        else:
            _ = self._said.remove(id.as_str())

    def awaits(self, id: HostId, current: UInt64) -> Bool:
        """Whether the host `id` announced the feature and has not reported `current`."""
        var said = self._said.get(id.as_str())
        if not said:
            return False
        return not (said.value() and said.value().value() == current)


def facts_asked(request: HeartbeatRequest, features: List[String]) -> Bool:
    """Whether a heartbeat over gRPC announces `facts-v1` and the coordinator, which advertises `features`, advertises it."""
    var asked = False
    for i in range(len(request.features)):
        if request.features[i] == String(FACTS_FEATURE):
            asked = True
    var advertised = False
    for i in range(len(features)):
        if features[i] == String(FACTS_FEATURE):
            advertised = True
    return asked and advertised


def hear_facts(mut reported: Reported, id: HostId, request: HeartbeatRequest, features: List[String]):
    """Notes what a heartbeat over gRPC from `id` said of the host's facts, before the heartbeat is decided: whether its
    daemon announced `facts-v1` and the generation it reported. A move waits for it."""
    reported.hear(id, facts_asked(request, features), request.facts_generation.copy())
