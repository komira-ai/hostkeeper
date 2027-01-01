# =============================================================================
# converge.mojo -- whether the farm has reached the desired version: the answer CI waits for after a release is published.
# =============================================================================
#
# The port of the functions of crates/hostkeeper-coordinator/src/converge.rs: `role_counts` and `converge_service`, with
# their private `failed_to_reach`, `counted`, `in_repair` and `counts`. A pure function of the desired state, the fleet the
# heartbeats built and the time; it stores nothing. A host counts only while it is live (heard within `DOWN_AFTER`); a
# silent host is `down`. The types of the answer are converge_types.mojo's.
#
# A host the desired version's release picks no entry for, a pair an operator holds, and a host a repair run cordons are
# counted nowhere; the convergence names the cordoned ones (`in_repair`). The hosts a service does not count (missing,
# absent, excluded, unmanaged: membership.mojo) and the picks (`pick_counts.mojo`) are put on the answer by
# `convergence_of` (convergence_of.mojo).
#
# Differences from the Rust: times are whole seconds; `converge_service` takes the build's commit as `commit`, where the
# Rust reads the constant of its build.
# =============================================================================

from hostkeeper_wire import HostId, Outcome, Version

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Host
from hostkeeper_decide.ordered import SSet
from hostkeeper_decide.picks import unpicked
from hostkeeper_decide.services import ServiceDef

from hostkeeper_coordinator_fleet.converge_types import Convergence, RoleCounts, State


def failed_to_reach(host: Host, desired: Desired) -> Bool:
    """Whether the host is behind `desired`, not updating, and its last update to the desired version failed."""
    if host.beat.version == desired.version or host.beat.updating:
        return False
    if not host.beat.last_update:
        return False
    var report = host.beat.last_update.value().copy()
    return report.outcome == Outcome.FAILED and report.target == desired.version


def counted(def_: ServiceDef, desired: Desired, fleet: Fleet, id: HostId) -> Bool:
    """Whether the host `id` of `def_` is counted against `desired`: the service is assigned to it, an operator does not
    hold the pair, the release did not pick it nothing, and it is not cordoned for repair."""
    return (
        fleet.is_assigned(def_, id)
        and not fleet.is_held(def_.name, id)
        and not unpicked(fleet, def_.name, desired.version, id)
        and not fleet.cordoned_for_repair(id)
    )


def in_repair(def_: ServiceDef, fleet: Fleet) -> List[String]:
    """The node ids, in order, of the hosts of `def_` that are assigned it and cordoned for repair: the hosts `counted`
    leaves out for their repair alone or with another reason."""
    var out = List[String]()
    var hosts = fleet.hosts_of(def_.name)
    for i in range(len(hosts)):
        if fleet.is_assigned(def_, hosts[i].id) and fleet.cordoned_for_repair(hosts[i].id):
            out.append(hosts[i].id.as_str())
    return out^


def _mine(def_: ServiceDef, role: String, desired: Desired, fleet: Fleet) -> List[Host]:
    """The counted hosts of `def_` of the role `role`, in id order."""
    var out = List[Host]()
    var hosts = fleet.hosts_of(def_.name)
    for i in range(len(hosts)):
        if counted(def_, desired, fleet, hosts[i].id) and hosts[i].host.role_name() == role:
            out.append(hosts[i].host.copy())
    return out^


def _counts(def_: ServiceDef, role: String, desired: Desired, fleet: Fleet, now: Int) -> RoleCounts:
    var mine = _mine(def_, role, desired, fleet)
    var counts = RoleCounts(role.copy(), 0, 0, 0, 0)
    for i in range(len(mine)):
        var live = mine[i].is_live(now)
        if live and mine[i].beat.version == desired.version:
            counts.at_desired += 1
        if live and mine[i].beat.updating:
            counts.updating += 1
        if live and failed_to_reach(mine[i], desired):
            counts.failed += 1
        if not live:
            counts.down += 1
    return counts^


def role_counts(def_: ServiceDef, desired: Optional[Desired], fleet: Fleet, now: Int) -> List[RoleCounts]:
    """The counts of every role that has a counted host of `def_` (assigned, not held, listed, not cordoned for repair):
    the rollout file's roles first, in their order, then any other role, by name, that holds a host an operator's entry
    assigned; none when no desired state was set."""
    var out = List[RoleCounts]()
    if not desired:
        return out^
    var want = desired.value().copy()
    var assigned = SSet()
    var hosts = fleet.hosts_of(def_.name)
    for i in range(len(hosts)):
        if counted(def_, want, fleet, hosts[i].id):
            _ = assigned.add(hosts[i].host.role_name())
    var base = def_.role_names()
    var order = List[String]()
    for i in range(len(base)):
        if assigned.contains(base[i]):
            order.append(base[i].copy())
    var named = assigned.keys()
    for i in range(len(named)):
        var known = False
        for j in range(len(base)):
            if base[j] == named[i]:
                known = True
        if not known:
            order.append(named[i].copy())
    for i in range(len(order)):
        var counts = _counts(def_, order[i], want, fleet, now)
        if counts.at_desired + counts.updating + counts.failed + counts.down > 0:
            out.append(counts^)
    return out^


def converge_service(
    def_: ServiceDef, desired: Optional[Desired], fleet: Fleet, now: Int, commit: String
) -> Convergence:
    """Where the hosts of the service `def_` stand at `now` against its `desired`, over the hosts that heartbeated the
    service, that it is assigned to, that an operator does not hold and that are not cordoned for repair, which it names
    (`in_repair`). One rule serves every service: converged when every live member runs the desired version and none is
    updating, failed, baking or waiting for a promotion; no number of hosts up is required."""
    var quiet = fleet.is_quiet(now)
    if not desired:
        return Convergence(quiet, State.IN_PROGRESS, commit.copy())
    var want = desired.value().copy()
    var service = def_.name.copy()
    var roles = role_counts(def_, desired, fleet, now)
    var live = 0
    var hosts = fleet.hosts_of(service)
    for i in range(len(hosts)):
        if hosts[i].host.is_live(now) and counted(def_, want, fleet, hosts[i].id):
            live += 1
    var at_desired = 0
    var clear = True
    var blocked = False
    for i in range(len(roles)):
        at_desired += roles[i].at_desired
        if roles[i].updating > 0 or roles[i].failed > 0:
            clear = False
        if roles[i].failed > 0:
            blocked = True
    # A host still baking, or waiting for its promotion, is not yet a host that took the version. A host not counted (a
    # pair an operator holds, a host cordoned for repair) is left out of every count: it never blocks the others.
    var settled = True
    for i in range(len(hosts)):
        var h = hosts[i].host.copy()
        if not h.is_live(now) or not counted(def_, want, fleet, hosts[i].id):
            continue
        if h.beat.promotion_pending or fleet.is_baking(service, hosts[i].id, h, want.version, def_.bake_beats, now):
            settled = False
    var state = State.IN_PROGRESS
    if blocked:
        state = State.BLOCKED
    elif not quiet and live > 0 and at_desired == live and clear and settled:
        state = State.CONVERGED
    var out = Convergence(quiet, state, commit.copy())
    out.desired = Optional[Version](want.version.copy())
    out.roles = roles^
    out.in_repair = in_repair(def_, fleet)
    return out^
