# =============================================================================
# plan_memo.mojo -- whether other services' rollouts hold a service.
# =============================================================================
#
# The port of the functions of crates/hostkeeper-coordinator/src/plan_memo.rs without its cache. The Rust module keeps
# each service's plan and each answer of `elsewhere` for the length of one pass over a fleet that does not change under
# it, a cache only; this one keeps nothing between calls, so a result never outlives a change to the fleet. `current`,
# the plan at its desired version as the decision reads it, is `stages.mojo`'s (`live.mojo`, below this module, reads
# it too); `elsewhere` is here because it asks `live_elsewhere` (`queue.mojo`).
# =============================================================================

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.queue import live_elsewhere
from hostkeeper_decide.services import Services


def elsewhere(services: Services, wants: SMap[Desired], service: String, fleet: Fleet, now: Int) -> Bool:
    """Whether `service` may not start a rollout now: its own is not live and as many other services' are as
    `--live-rollouts` lets be."""
    return Bool(live_elsewhere(services, wants, service, fleet, now))
