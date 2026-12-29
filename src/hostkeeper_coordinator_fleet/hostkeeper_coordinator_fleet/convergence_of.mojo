# =============================================================================
# convergence_of.mojo -- where the hosts of a service stand: the one answer both `GET /v1/convergence` and the status give.
# =============================================================================
#
# The port of `convergence_of` of crates/hostkeeper-coordinator/src/status.rs (the rest of that file, the status of every
# service, is H11's). Every service is counted by `converge_service`: every live host at the desired version and none
# updating; the hosts the service does not count are put on the answer (`members`, `deferred_count`, `account`), the hosts in
# repair that have not reported the service are named beside those that have, the picks of the release are counted, and a
# halted service is `halted` whatever its hosts say.
#
# Differences from the Rust: times are whole seconds; the build's commit is given as `commit`.
# =============================================================================

from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import OpsState

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SSet
from hostkeeper_decide.services import ServiceDef

from hostkeeper_coordinator_fleet.converge import converge_service
from hostkeeper_coordinator_fleet.converge_types import Convergence
from hostkeeper_coordinator_fleet.membership import account, deferred_count, in_repair_unheard, members
from hostkeeper_coordinator_fleet.pick_counts import pick_counts


def convergence_of(
    def_: ServiceDef, desired: Optional[Desired], fleet: Fleet, ops: OpsState, now: Int, commit: String
) -> Convergence:
    """Where the hosts of `def_` stand at `now` against `desired`: `converge_service` with the hosts it does not count, the
    hosts in repair that have not reported the service, the counts of the picks, and the halt that stands."""
    var found = converge_service(def_, desired, fleet, now, commit)
    var deferred = deferred_count(def_, fleet, found.desired, now)
    var out = account(found^, def_, members(def_, fleet, ops, desired, now), deferred)
    # The hosts in repair that have not reported the service are named beside those that have.
    if desired:
        var named = SSet()
        for i in range(len(out.in_repair)):
            _ = named.add(out.in_repair[i])
        var unheard = in_repair_unheard(def_, fleet, ops, desired, now)
        for i in range(len(unheard)):
            _ = named.add(unheard[i])
        out.in_repair = named.keys()
        out.picks = pick_counts(def_, desired.value(), fleet)
    var group = Optional[GroupName]()
    if def_.scope:
        group = Optional[GroupName](GroupName(_checked=def_.scope.value().group.as_str()))
    var halt = ops.halt_in(group, def_.name)
    if halt:
        return out^.halted(halt.value())
    return out^
