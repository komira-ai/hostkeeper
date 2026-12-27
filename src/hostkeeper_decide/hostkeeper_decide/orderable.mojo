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
#
# This module holds no decision logic yet: the bodies are placeholders until the port.
# =============================================================================

from hostkeeper_wire import HostId

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.install_order import GroupPackage
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.stages import View


def _held(
    def_: ServiceDef, want: Desired, group: List[GroupPackage], fleet: Fleet, id: HostId, now: Int
) -> Bool:
    """Whether a rule before the plan's gate holds the host `id`, a member of the plan of `def_` at `want` that has
    not started, from being ordered now. `group` is every package of the group `def_` was made for with its desired
    state, for the order of installs (empty for a service of the rollout file)."""
    # placeholder until the port
    return True


def can_order(def_: ServiceDef, want: Desired, view: View, fleet: Fleet, now: Int) -> Bool:
    """Whether the plan `view` of `def_` at `want` has a host left to order that the decision can order now: a member
    that has not started, is not deferring, and that no rule before the plan's gate holds."""
    # placeholder until the port
    return False
