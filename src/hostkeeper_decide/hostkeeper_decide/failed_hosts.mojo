# =============================================================================
# failed_hosts.mojo -- what a host that failed the desired version does to the rest of its plan.
# =============================================================================
#
# The port of the functions and the `View` methods of crates/hostkeeper-coordinator/src/failed_hosts.rs. Under
# `FailedHosts.STOP` a failed host holds its stage: the stage is not done, and the next does not start, until an
# operator resolves the host. Under `FailedHosts.CONTINUE`, a group's default, the failed host stays at the version it
# runs, its stage counts it as done, failed, and the plan goes on ordering the other hosts. Two cases stop the plan
# under either: a failure while the canary is the current stage and, under `CONTINUE`, as many failed hosts as
# `rollback_after_failed` says of the plan's hosts (the ceiling). A host whose failure it can clear by itself, which
# the coordinator retries, counts for no ceiling. A service of the rollout file has no group, and keeps `STOP`.
#
# The `FailedHosts` type and `clears_by_itself` are `settings.mojo`'s. Mojo has no methods added to a type after it,
# so the four reads of the plan (`View.failed`, `failed_holds`, `at_ceiling`, `in_canary`) are the functions here over
# what they read of the plan, and the methods of `View` in `stages.mojo` call them.
#
# This module holds no decision logic yet: the bodies are placeholders until the port.
# =============================================================================

from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.plan import PlanStage
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.stage_types import Member


def continues(def_: ServiceDef) -> Bool:
    """Whether the plan of `def_` goes on past its failed hosts: a package of a host group whose `failed_hosts` is
    `FailedHosts.CONTINUE`."""
    # placeholder until the port
    return False


def ceiling(def_: ServiceDef, hosts: Int) -> Optional[Int]:
    """The ceiling of the plan of `def_` over `hosts` eligible hosts: how many failed hosts stop it, under
    `FailedHosts.CONTINUE` (`rollback_after_failed`: the larger of its percent of the hosts, rounded up, and its
    `min_hosts`); none under `FailedHosts.STOP`, where one does."""
    # placeholder until the port
    return Optional[Int]()


def retrying(def_: ServiceDef, fleet: Fleet, members: List[Member]) -> Int:
    """How many of `members`, the plan of `def_`, failed for a reason they can clear by itself, in a plan that goes on
    past its failed hosts: the coordinator retries them, and they say nothing of the release, so they count for no
    ceiling. None under `FailedHosts.STOP`."""
    # placeholder until the port
    return 0


def failed_count(members: List[Member]) -> Int:
    """How many of the plan's hosts failed the desired version (`View.failed`)."""
    # placeholder until the port
    return 0


def in_canary(entered_stages: Int, stages: List[PlanStage]) -> Bool:
    """Whether the current stage is the canary: the plan has entered one stage (`entered_stages`, `View.current`) and
    that has no percent (`View.in_canary`)."""
    # placeholder until the port
    return False


def at_ceiling(limit: Optional[Int], failed: Int, retried: Int) -> Bool:
    """Whether the plan goes on past its failed hosts (`limit`, `View.ceiling`, is some) and as many have failed as
    that ceiling, the `retried` ones the coordinator retries left out: no host is ordered that was not
    (`View.at_ceiling`)."""
    # placeholder until the port
    return False


def failed_holds(limit: Optional[Int], failed: Int, retried: Int, canary: Bool) -> Bool:
    """Whether the plan's failed hosts hold it, as an operator must resolve them: under `FailedHosts.STOP` any failed
    host does; under `FailedHosts.CONTINUE` one does while the canary is the current stage (`canary`), and so do as many
    as the ceiling `limit` (`View.failed_holds`)."""
    # placeholder until the port
    return False
