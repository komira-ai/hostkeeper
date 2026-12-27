# =============================================================================
# install_order.mojo -- the order a host group's packages are installed on a host in.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/install_order.rs. A host is offered the install of a package only
# when every package listed before it is installed on the host, at any version, or cannot be: the question of that
# package is one of the four that say it is no word for this host to act on (`Skip.NO_DESIRED`, `NO_TARGET`,
# `NO_PACKAGE_FOR_PLATFORM`, `NO_BUILD_FOR_HOST`). Until then the later package waits, told `Gate.INSTALL_ORDER`, and
# takes no place of its plan. Uninstalls go the other way: the uninstall of a package waits while a package whose
# intent has a lower generation is still on the host (`uninstall_waits`). The packages of a host group are the
# services of its `Services`, each with its desired state (`GroupPackage`); a service of the rollout file has no
# group and orders nothing by a list.
# =============================================================================

from hostkeeper_wire import Health, HostId, Version

from hostkeeper_decide.consider import consider, installed_on
from hostkeeper_decide.decide_types import Decision, Gate, Skip
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import ServiceDef, Services


struct GroupPackage(Copyable, Movable):
    """A package of a host group with its desired state: one item of the `group` that `waits_among` reads."""

    var def_: ServiceDef
    """The definition of the package."""
    var want: Optional[Desired]
    """Its desired state, if it has one."""

    def __init__(out self, var def_: ServiceDef, var want: Optional[Desired]):
        self.def_ = def_^
        self.want = want^


def waits(
    services: Services, def_: ServiceDef, wants: SMap[Desired], fleet: Fleet, id: HostId, now: Int
) -> Bool:
    """Whether the install of `def_` on the host `id` waits for a package listed before it, in the group `def_` was
    made for. False for a service of the rollout file. `wants` is the desired state of every package by name."""
    var group = List[GroupPackage]()
    var defs = services.defs()
    for i in range(len(defs)):
        var want = wants.get(defs[i].name)
        group.append(GroupPackage(defs[i].copy(), want^))
    return waits_among(group, def_, fleet, id, now)


def waits_among(group: List[GroupPackage], def_: ServiceDef, fleet: Fleet, id: HostId, now: Int) -> Bool:
    """`waits` over `group`, the packages of the group `def_` was made for, each with its desired state."""
    if not def_.scope:
        return False
    for i in range(len(group)):
        ref earlier = group[i].def_
        if earlier.priority > def_.priority and not earlier.roles.is_empty():
            if _holds_back(earlier, group[i].want, fleet, id, now):
                return True
    return False


def uninstall_waits(services: Services, def_: ServiceDef, fleet: Fleet, id: HostId) -> Bool:
    """Whether the uninstall of `def_` on the host `id` waits for the uninstall of a package that goes before it: a
    package a `Put` took out that the host still runs and whose intent has a lower generation, so that a config
    package listed after its service goes first whichever gate holds it, but for a pair an operator holds on a host
    that is moving. False for a service of the rollout file."""
    if not def_.scope:
        return False
    var defs = services.defs()
    for i in range(len(defs)):
        ref earlier = defs[i]
        if not earlier.roles.is_empty() or earlier.priority <= def_.priority:
            continue
        if not fleet.lists(id, earlier.name):
            continue
        if fleet.is_moving(id) and fleet.is_held(earlier.name, id):
            continue
        var host = fleet.occupant(earlier.name, id)
        if host and host.value().beat.health != Health.ABSENT:
            return True
    return False


def _holds_back(earlier: ServiceDef, want: Optional[Desired], fleet: Fleet, id: HostId, now: Int) -> Bool:
    """Whether `earlier`, which the host `id` is not past, holds the packages listed after it back: it is not
    installed on the host, excluded or not, its own decision is not one of the four that say it cannot be, and the
    host did not decline its install at the desired version while nothing but its wait, its next order or another
    order on the host stands in its way."""
    var name = earlier.name
    if installed_on(fleet, name, id):
        return False
    var version = Optional[Version]()
    if want:
        version = Optional[Version](want.value().version.copy())
    if fleet.halts_host_in(earlier, version, id):
        return True
    if not want:
        return False
    if fleet.is_excluded(name, id):
        return True
    var considered = consider(earlier, want.value(), fleet.bad_versions(name), fleet, id, now)
    if considered.hold:
        ref hold = considered.hold.value()
        if hold.kind == Decision.SKIP:
            if (
                hold.skipped == Skip.NO_TARGET
                or hold.skipped == Skip.NO_PACKAGE_FOR_PLATFORM
                or hold.skipped == Skip.NO_BUILD_FOR_HOST
            ):
                return False
        # Of the holds left, only a wait out of a deferral or another order on the host lets the later packages by.
        var passes = (hold.kind == Decision.SKIP and hold.skipped == Skip.DEFERRED) or (
            hold.kind == Decision.GATE and hold.closed == Gate.BUSY_ELSEWHERE
        )
        if not passes:
            return True
    return not fleet.deferred_until(name, id, want.value().version, earlier.defer_backoff)
