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
# =============================================================================

from hostkeeper_decide.consts import sat_sub
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.plan import PlanStage
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.settings import FailedHosts, clears_by_itself
from hostkeeper_decide.stage_types import HostState, Member


def continues(def_: ServiceDef) -> Bool:
    """Whether the plan of `def_` goes on past its failed hosts: a package of a host group whose `failed_hosts` is
    `FailedHosts.CONTINUE`."""
    if not def_.scope:
        return False
    return def_.scope.value().failed_hosts == FailedHosts.CONTINUE


def ceiling(def_: ServiceDef, hosts: Int) -> Optional[Int]:
    """The ceiling of the plan of `def_` over `hosts` eligible hosts: how many failed hosts stop it, under
    `FailedHosts.CONTINUE` (`rollback_after_failed`: the larger of its percent of the hosts, rounded up, and its
    `min_hosts`); none under `FailedHosts.STOP`, where one does."""
    if continues(def_):
        return Optional[Int](def_.rollback_after_failed.hosts(hosts))
    return Optional[Int]()


def retrying(def_: ServiceDef, fleet: Fleet, members: List[Member]) -> Int:
    """How many of `members`, the plan of `def_`, failed for a reason they can clear by itself, in a plan that goes on
    past its failed hosts: the coordinator retries them, and they say nothing of the release, so they count for no
    ceiling. None under `FailedHosts.STOP`."""
    if not continues(def_):
        return 0
    var count = 0
    for i in range(len(members)):
        if members[i].state != HostState.FAILED:
            continue
        var host = fleet.get_in(def_.name, members[i].id)
        if host and host.value().beat.last_update and clears_by_itself(host.value().beat.last_update.value()):
            count += 1
    return count


def failed_count(members: List[Member]) -> Int:
    """How many of the plan's hosts failed the desired version (`View.failed`)."""
    var count = 0
    for i in range(len(members)):
        if members[i].state == HostState.FAILED:
            count += 1
    return count


def in_canary(entered_stages: Int, stages: List[PlanStage]) -> Bool:
    """Whether the current stage is the canary: the plan has entered one stage (`entered_stages`, `View.current`) and
    that has no percent (`View.in_canary`)."""
    return entered_stages == 1 and len(stages) > 0 and not stages[0].percent


def at_ceiling(limit: Optional[Int], failed: Int, retried: Int) -> Bool:
    """Whether the plan goes on past its failed hosts (`limit`, `View.ceiling`, is some) and as many have failed as
    that ceiling, the `retried` ones the coordinator retries left out: no host is ordered that was not
    (`View.at_ceiling`)."""
    return Bool(limit) and sat_sub(failed, retried) >= limit.value()


def failed_holds(limit: Optional[Int], failed: Int, retried: Int, canary: Bool) -> Bool:
    """Whether the plan's failed hosts hold it, as an operator must resolve them: under `FailedHosts.STOP` any failed
    host does; under `FailedHosts.CONTINUE` one does while the canary is the current stage (`canary`), and so do as many
    as the ceiling `limit` (`View.failed_holds`)."""
    return failed > 0 and (not limit or canary or at_ceiling(limit, failed, retried))
