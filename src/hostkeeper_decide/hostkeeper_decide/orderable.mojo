# =============================================================================
# orderable.mojo -- whether a plan has a host it can order now.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/orderable.rs: what lets a rollout take one of the cluster's
# `--live-rollouts` (`live.mojo`) or a place in the queue for one (`queue.mojo`). The members of a plan that have not
# started are the hosts it orders next. But the decision checks rules before the plan's gate, and one of them can hold
# such a host for as long as its cause stands: a halt the desired version moved past that still holds it, a halt of
# the host's own, the order of installs, a move into its group, another service updating on it, or an agent that cannot
# take the order. A plan whose every host left to order is held so has nothing to order: it takes no place. A host
# that deferred the update is not one left to order, and the quiet start holds every host alike so it is not read here.
# =============================================================================

from hostkeeper_wire import HostId, Version

from hostkeeper_decide.consider import consider
from hostkeeper_decide.decide_types import Decision, Gate
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.install_order import GroupPackage, waits_among
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.stage_types import HostState
from hostkeeper_decide.stages import View


def _held(
    def_: ServiceDef, want: Desired, group: List[GroupPackage], fleet: Fleet, id: HostId, now: Int
) -> Bool:
    """Whether a rule before the plan's gate holds the host `id`, a member of the plan of `def_` at `want` that has
    not started, from being ordered now. `group` is every package of the group `def_` was made for with its desired
    state, for the order of installs (empty for a service of the rollout file)."""
    var service = def_.name
    var halted_here = fleet.halts_host_in(def_, Optional[Version](want.version.copy()), id)
    if not halted_here:
        var host = fleet.occupant(service, id)
        halted_here = Bool(host) and Bool(host.value().beat.local_halt)
    # A host moving into its group is held until it is admitted and, once it is, while its uninstalls are not done, as
    # the decision holds it (`moving`).
    var moving = fleet.holds_moving(id) or (fleet.is_moving(id) and fleet.uninstalls_listed(id))
    if halted_here or (Bool(def_.scope) and moving):
        return True
    var considered = consider(def_, want, fleet.bad_versions(service), fleet, id, now)
    if considered.hold:
        ref hold = considered.hold.value()
        if not (hold.kind == Decision.GATE and hold.closed == Gate.QUIET):
            return True
    return not considered.installed and waits_among(group, def_, fleet, id, now)


def can_order(def_: ServiceDef, want: Desired, view: View, fleet: Fleet, now: Int) -> Bool:
    """Whether the plan `view` of `def_` at `want` has a host left to order that the decision can order now: a member
    that has not started, is not deferring, and that no rule before the plan's gate holds."""
    var group = List[GroupPackage]()
    var name = def_.group()
    if name:
        var entries = fleet.cluster().in_group(name.value())
        for i in range(len(entries)):
            group.append(GroupPackage(entries[i].def_.copy(), entries[i].want.copy()))
    for i in range(len(view.members)):
        ref member = view.members[i]
        if member.state == HostState.WAITING and not member.deferring:
            if not _held(def_, want, group, fleet, member.id, now):
                return True
    return False
