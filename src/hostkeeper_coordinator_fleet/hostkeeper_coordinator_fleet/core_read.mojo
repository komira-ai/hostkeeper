# =============================================================================
# core_read.mojo -- where the hosts of a service stand now, read from the core under the fleet's lock.
# =============================================================================
#
# The port of the methods of the `Coordinator` that read the convergence: `convergence_of_def` (service_ci.rs), and `scope_of`
# and `read_groups` (group_converge.rs), which the wait (wait.mojo) reads and the calls of the groups package's group_converge.mojo answer. The
# convergence itself (`convergence_of`, `pair_convergence`, `aggregate`) is the fleet's own, in convergence_of.mojo and
# group_converge.mojo.
#
# Differences from the Rust: the definition of a package in a host group, and whether a group has no enrolled host, are what
# the `Seams` answer (seams.mojo); the Rust makes them from the groups and the enrollment store.
# =============================================================================

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.host_groups import GroupName as StoreGroupName

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.settings import GroupName

from hostkeeper_coordinator_fleet.bridge import desired_of
from hostkeeper_coordinator_fleet.converge_types import Convergence
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_fleet.convergence_of import convergence_of
from hostkeeper_coordinator_fleet.desired_groups import group_desired
from hostkeeper_coordinator_fleet.group_converge import (
    Reading,
    Scope,
    Unreached,
    aggregate,
    pair_convergence,
    scope_of as scope_in,
)
from hostkeeper_coordinator_fleet.seams import Seams


def scope_of[B: Backend](c: Core[B], host_group: String, package: String) raises Unreached -> Scope:
    """Which pairs of `package` a call that names the host group `host_group` (empty: none) reads."""
    return scope_in(c.in_group_mode(), c.desired.held_copy().host_groups, Bool(c.services.get(package)), host_group, package)


def convergence_of_def[B: Backend, S: Seams](c: Core[B], mut seams: S, def_: ServiceDef) -> Convergence:
    """Where the hosts of the service `def_` defines stand against its desired state, now."""
    var now = c.now()
    c.lock_fleet(seams)
    var held = c.desired.get(def_.name)
    var desired = Optional[Desired]()
    if held:
        desired = Optional[Desired](desired_of(held.value()))
    var out = convergence_of(def_, desired, c._cell[].state.fleet, c.ops.state(), now, c.commit)
    c.unlock_fleet()
    return out^


def read_groups[
    B: Backend, S: Seams
](c: Core[B], mut seams: S, package: String, scope: Scope, against: Optional[String]) -> Reading:
    """Where the hosts of the package `package` stand in the groups `scope` reaches that have a desired version of it, now. A
    call that waits for `against` names it (`aggregate`)."""
    var now = c.now()
    c.lock_fleet(seams)
    var ops = c.ops.state()
    var groups = c.desired.held_copy().host_groups.copy()
    var parts = List[Convergence]()
    for i in range(len(groups.groups)):
        var name = groups.groups.key_at(i)
        if scope.kind == Scope.ONE and name != scope.group:
            continue
        var def_ = seams.group_def(GroupName(_checked=name), package)
        if not def_:
            continue
        var want = group_desired(c.desired, StoreGroupName(_checked=name), package)
        if not want:
            continue
        var empty = seams.group_empty(GroupName(_checked=name))
        parts.append(
            pair_convergence(
                def_.value(), Optional[Desired](desired_of(want.value())), c._cell[].state.fleet, ops, now, c.commit, empty
            )
        )
    var reading = Reading(aggregate(parts, c._cell[].state.fleet.is_quiet(now), against, c.commit), len(parts))
    c.unlock_fleet()
    return reading^
