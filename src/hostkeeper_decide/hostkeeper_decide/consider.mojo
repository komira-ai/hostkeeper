# =============================================================================
# consider.mojo -- the rules of the decision that come before the plan, for one host and one assigned service.
# =============================================================================
#
# The port of `Considered`, `heard`, `installed_on` and `consider` of crates/hostkeeper-coordinator/src/decide.rs.
# `heard` is what the fleet kept of the service on the host, none for a service the host's last heartbeat no longer
# lists; `installed_on` is whether the host runs the service at any version, the beat of a service it is excluded from
# counting too; `consider` is the rules in their order (a hold, the quiet start, a version marked bad, the minimum
# version, an update running, a repair cordon, another service busy, the host at the version, an agent that cannot
# take the order, a pick that finds no entry, a failed or deferred version) with the update or install the host is
# ordered when none holds it. Every flag is computed whichever rule wins, as `unreachable` reads them all.
#
# This module holds no decision logic yet: the bodies of `heard`, `installed_on` and `consider` are placeholders
# until the port, so the tests written against this API fail until it lands.
# =============================================================================

from hostkeeper_wire import HostId, Version

from hostkeeper_decide.decide_types import Decision, Skip
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Host
from hostkeeper_decide.services import ServiceDef


struct Considered(Copyable, Movable):
    """What the rules before the plan make of one host and one assigned service."""

    var hold: Optional[Decision]
    """The first of those rules that holds the host back."""
    var order: Optional[Decision]
    """The update or install the host is ordered when none does and the plan lets it go."""
    var installed: Bool
    """Whether the host runs the service."""
    var unreachable: Bool
    """Whether the host cannot be ordered the desired version at all, whatever the gates say: its agent cannot take
    the order, the release lists nothing for it, or the fleet has no word of the service from it."""

    def __init__(out self, var hold: Optional[Decision], var order: Optional[Decision], installed: Bool, unreachable: Bool):
        self.hold = hold^
        self.order = order^
        self.installed = installed
        self.unreachable = unreachable


def heard(fleet: Fleet, service: String, id: HostId) -> Optional[Host]:
    """What the fleet kept of the service `service` on the host `id`, none for a service the host's last heartbeat no
    longer lists: that is no word of it."""
    # placeholder until the port
    return Optional[Host]()


def installed_on(fleet: Fleet, service: String, id: HostId) -> Bool:
    """Whether the host `id` runs `service`, at any version, whether or not the service counts the host: the beat of
    a service an operator excluded the host from, or whose selector no longer takes it, is kept apart from the
    service's hosts and counts too. False for a service the host's last heartbeat no longer lists."""
    # placeholder until the port
    return False


def consider(
    def_: ServiceDef, desired: Desired, bad: List[Version], fleet: Fleet, id: HostId, now: Int
) -> Considered:
    """The rules of the decision that come before the plan, for the host `id`, the assigned `def_` and its desired
    state, in their order."""
    # placeholder until the port
    return Considered(
        Optional[Decision](Decision.skip(Skip.NO_DESIRED)), Optional[Decision](), False, True
    )
