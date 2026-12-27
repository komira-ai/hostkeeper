# =============================================================================
# stage_gate.mojo -- the gate the plan of a service puts on ordering a host.
# =============================================================================
#
# The port of `gate` and `uninstall_gate` of crates/hostkeeper-coordinator/src/stages.rs. `gate` is the gate the plan
# of a service puts on ordering a host the desired version at a moment, after every rule of the decision before it held
# nothing; none when it may be ordered. A host under its own order is never held: it is told the same again. Then, in
# order: a paused plan holds every host (`PAUSED`), and so does a plan that goes on past its failed hosts once they
# reach its ceiling (`STAGE_FAILED`); a service whose rollout is not live waits for the others (`ROLLOUT_ELSEWHERE`);
# while the current stage has a free place, a host is held only by its role's `max_updating` (`NO_SLOT`) and `min_up`
# (`BELOW_MIN_UP`); once it has none, a host waits for its stage: for an operator's Advance (`ADVANCE_WAIT`), for a
# failed host of the stage to be resolved (`STAGE_FAILED`), for the stage's bake (`BAKING`), or for the stage to fill
# and update (`STAGE_WAIT`). A pair the plan does not count (a standing force orders it) is held by none of these.
# `uninstall_gate` is the gate on an uninstall: the service waits for the others' rollouts as an update does, and, in a
# host group, for a slot of the group's `max_updating`; nothing else of the plan holds it. They sit above `elsewhere`
# (`plan_memo.mojo`), which the plan (`stages.mojo`) is below.
#
# This module holds no decision logic yet: the bodies are placeholders until the port.
# =============================================================================

from hostkeeper_wire import HostId

from hostkeeper_decide.decide_types import Gate
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import ServiceDef, Services


def gate(
    services: Services,
    wants: SMap[Desired],
    def_: ServiceDef,
    want: Desired,
    fleet: Fleet,
    id: HostId,
    now: Int,
) -> Optional[Gate]:
    """The gate the plan of `def_` puts on ordering the host `id` the desired version `want` at `now`, after every rule
    of the decision before it held nothing; none when it may be ordered. `wants` is the desired state of every service
    by name."""
    # placeholder until the port
    return Optional[Gate]()


def uninstall_gate(
    services: Services, wants: SMap[Desired], def_: ServiceDef, fleet: Fleet, id: HostId, now: Int
) -> Optional[Gate]:
    """The gate on an uninstall of `def_` ordered to the host `id`: the service waits for the others' rollouts as an
    update does (`ROLLOUT_ELSEWHERE`), and, in a host group, for a slot of the group's `max_updating` (`NO_SLOT`: the
    uninstalls of the group count with its updates); nothing else of the plan holds it."""
    # placeholder until the port
    return Optional[Gate]()
