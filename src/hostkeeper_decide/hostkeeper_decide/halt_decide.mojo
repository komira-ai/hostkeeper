# =============================================================================
# halt_decide.mojo -- the decision of a host a halt holds.
# =============================================================================
#
# The port of `decide` of crates/hostkeeper-coordinator/src/halt.rs (the `HaltScope` is `marks.mojo`'s). It is
# `Gate.HALTED` for a host a standing halt of the service holds (every host while the desired version is one the halt
# was raised for, else the hosts that reported it); for a host that holds a halt of the service of its own (its beat's
# `local_halt`), `Gate.HALTED_HERE`, or `Gate.STALE_HALT_HERE` when the generation it holds is above the service's (the
# one this coordinator issued last, which only grows) and `decide_marked` (which holds the versions marked bad) for the
# rest. A halt is checked first, so that a halted host is told nothing: not an order, and not the reason a version is
# bad. What the Rust function reads of the ops store under one lock (the standing halt's scope, the generation issued,
# the versions marked bad) is passed in.
# =============================================================================

from hostkeeper_wire import HostId, Version

from hostkeeper_decide.decide import decide_marked
from hostkeeper_decide.decide_types import Decision, Gate
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.marks import HaltScope
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import Services


def decide(
    scope: Optional[HaltScope],
    issued: UInt64,
    bad: List[Version],
    services: Services,
    wants: SMap[Desired],
    service: String,
    fleet: Fleet,
    id: HostId,
    now: Int,
) -> Decision:
    """The decision for the host `id` about `service` at `now` under the halt of the service. `scope` is whom the
    standing halt holds (none: no halt stands), `issued` the generation of the halts this coordinator has issued for
    the service, `bad` the versions of the service marked bad, `wants` the desired state of every service by name."""
    var wanted = Optional[Version]()
    var want = wants.get(service)
    if want:
        wanted = Optional[Version](want.value().version.copy())
    if scope and scope.value().holds(wanted, id.as_str()):
        return Decision.gate(Gate.HALTED)
    var host = fleet.occupant(service, id)
    if host and host.value().beat.local_halt:
        if host.value().beat.local_halt.value().generation > issued:
            return Decision.gate(Gate.STALE_HALT_HERE)
        return Decision.gate(Gate.HALTED_HERE)
    return decide_marked(services, wants, bad, service, fleet, id, now)
