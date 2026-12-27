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
#
# This module holds no decision logic yet: the bodies are placeholders until the port.
# =============================================================================

from hostkeeper_wire import HostId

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
    # placeholder until the port
    return False


def waits_among(group: List[GroupPackage], def_: ServiceDef, fleet: Fleet, id: HostId, now: Int) -> Bool:
    """`waits` over `group`, the packages of the group `def_` was made for, each with its desired state."""
    # placeholder until the port
    return False


def uninstall_waits(services: Services, def_: ServiceDef, fleet: Fleet, id: HostId) -> Bool:
    """Whether the uninstall of `def_` on the host `id` waits for the uninstall of a package that goes before it: a
    package a `Put` took out that the host still runs and whose intent has a lower generation, so that a config
    package listed after its service goes first whichever gate holds it, but for a pair an operator holds on a host
    that is moving. False for a service of the rollout file."""
    # placeholder until the port
    return False


def _holds_back(earlier: ServiceDef, want: Optional[Desired], fleet: Fleet, id: HostId, now: Int) -> Bool:
    """Whether `earlier`, which the host `id` is not past, holds the packages listed after it back: it is not
    installed on the host, excluded or not, its own decision is not one of the four that say it cannot be, and the
    host did not decline its install at the desired version while nothing but its wait, its next order or another
    order on the host stands in its way."""
    # placeholder until the port
    return False
