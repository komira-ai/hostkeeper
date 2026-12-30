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
# =============================================================================

from hostkeeper_wire import HostId

from hostkeeper_decide.decide_types import Gate
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.plan_memo import elsewhere
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.stage_types import Wait
from hostkeeper_decide.stages import below_min_up, current, no_slot, slots_full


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
    var service = def_.name
    if fleet.is_ordered(service, id, now):
        return Optional[Gate]()
    var view = current(def_, want, fleet, now)
    var member = False
    for i in range(len(view.members)):
        if view.members[i].id == id:
            member = True
            break
    if not member:
        return Optional[Gate]()
    if view.paused:
        return Optional[Gate](Gate.PAUSED)
    if view.at_ceiling():
        return Optional[Gate](Gate.STAGE_FAILED)
    if view.free() > 0:
        # A plan with a free place whose rollout is not live has started no host, or has none left but this one: only
        # then can another service's rollout hold it.
        if elsewhere(services, wants, service, fleet, now):
            return Optional[Gate](Gate.ROLLOUT_ELSEWHERE)
        if no_slot(def_, want, fleet, id, now):
            return Optional[Gate](Gate.NO_SLOT)
        if below_min_up(def_, want, fleet, id, now):
            return Optional[Gate](Gate.BELOW_MIN_UP)
        return Optional[Gate]()
    var waiting = view.wait(def_, want, fleet, now)
    if waiting:
        if waiting.value() == Wait.MANUAL_ADVANCE:
            return Optional[Gate](Gate.ADVANCE_WAIT)
        if waiting.value() == Wait.FAILED_HOST:
            return Optional[Gate](Gate.STAGE_FAILED)
        if waiting.value() == Wait.BAKING:
            return Optional[Gate](Gate.BAKING)
    return Optional[Gate](Gate.STAGE_WAIT)


def uninstall_gate(
    services: Services, wants: SMap[Desired], def_: ServiceDef, fleet: Fleet, id: HostId, now: Int
) -> Optional[Gate]:
    """The gate on an uninstall of `def_` ordered to the host `id`: the service waits for the others' rollouts as an
    update does (`ROLLOUT_ELSEWHERE`), and, in a host group, for a slot of the group's `max_updating` (`NO_SLOT`: the
    uninstalls of the group count with its updates); nothing else of the plan holds it."""
    if elsewhere(services, wants, def_.name, fleet, now):
        return Optional[Gate](Gate.ROLLOUT_ELSEWHERE)
    if not def_.scope:
        return Optional[Gate]()
    if slots_full(def_, def_.scope.value().max_updating, fleet, id, now):
        return Optional[Gate](Gate.NO_SLOT)
    return Optional[Gate]()
