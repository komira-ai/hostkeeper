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
# =============================================================================

from hostkeeper_wire import Health, HostId, Outcome, Version, host_order

from hostkeeper_decide.consts import FORCE_ROLLBACK_FEATURE, HEARTBEAT_V2, INSTALL_FEATURE
from hostkeeper_decide.decide_types import Decision, Gate, Skip
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Host, refused_as_update, runs_itself
from hostkeeper_decide.picks import order_of, skip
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


def _listed(fleet: Fleet, service: String, id: HostId) -> Bool:
    """Whether the host `id`'s last heartbeat lists `service`, or the fleet has no node of the host: a service it no
    longer lists is no word of it."""
    var node = fleet.node(id)
    return not node or node.value().announced.contains(service)


def heard(fleet: Fleet, service: String, id: HostId) -> Optional[Host]:
    """What the fleet kept of the service `service` on the host `id`, none for a service the host's last heartbeat no
    longer lists: that is no word of it."""
    if not _listed(fleet, service, id):
        return Optional[Host]()
    return fleet.get_in(service, id)


def installed_on(fleet: Fleet, service: String, id: HostId) -> Bool:
    """Whether the host `id` runs `service`, at any version, whether or not the service counts the host: the beat of
    a service an operator excluded the host from, or whose selector no longer takes it, is kept apart from the
    service's hosts and counts too. False for a service the host's last heartbeat no longer lists."""
    if not _listed(fleet, service, id):
        return False
    var host = fleet.occupant(service, id)
    return Bool(host) and host.value().beat.health != Health.ABSENT


def consider(
    def_: ServiceDef, desired: Desired, bad: List[Version], fleet: Fleet, id: HostId, now: Int
) -> Considered:
    """The rules of the decision that come before the plan, for the host `id`, the assigned `def_` and its desired
    state, in their order."""
    var service = def_.name
    var host = heard(fleet, service, id)
    # A host the service has no word of is told to install it only when its agent lists every service it runs: from
    # any other, a missing entry says nothing.
    if not host and not fleet.announced(id, String(HEARTBEAT_V2)):
        return Considered(Optional[Decision](Decision.skip(Skip.NOT_A_MEMBER)), Optional[Decision](), False, True)
    var installed = Bool(host) and host.value().beat.health != Health.ABSENT
    # The entry picked for the host; a version with no release kept picks none.
    var package = order_of(fleet, service, desired.version, id)
    var unpicked = skip(fleet, service, desired.version, id)
    var order = Optional[Decision]()
    if installed:
        order = Optional[Decision](Decision.update(desired.version.copy()))
    elif package:
        ref found = package.value()
        order = Optional[Decision](
            Decision.install(desired.version.copy(), found.digest.copy(), found.index_digest.copy())
        )
    # A rollback, an update to a version below the one the host runs.
    var rollback = Bool(host) and host_order(desired.version.as_str(), host.value().beat.version.as_str()) < 0
    # A refusal of the `update` a coordinator sent for a rollback before it sent `force_rollback` is no failure of the
    # version: the host is ordered the rollback.
    var failed_here = False
    if host and host.value().beat.last_update:
        ref report = host.value().beat.last_update.value()
        failed_here = (
            report.outcome == Outcome.FAILED
            and report.target == desired.version
            and not refused_as_update(report, host.value().beat.version)
        )
    # The agent's own service, installed at the desired version by an agent that still runs another: an agent that
    # installs its own release without switching to it cannot take an update to the release it has installed, so it
    # waits for the next one.
    var installed_not_run = False
    if installed:
        var node = fleet.node(id)
        if node and runs_itself(node.value(), service):
            ref beat = host.value().beat
            if beat.version != desired.version and beat.last_update:
                ref report = beat.last_update.value()
                installed_not_run = report.outcome == Outcome.SUCCEEDED and report.target == desired.version
    # A rollback goes as a `force_rollback`, which only a daemon that announced it takes: an `update` below the
    # running version is refused `below_running`, and a failed update to the desired version is not ordered again.
    var rollback_unsupported = installed and rollback and not fleet.announced(id, String(FORCE_ROLLBACK_FEATURE))
    var no_install_feature = not installed and not fleet.announced(id, String(INSTALL_FEATURE))
    var below_min = False
    var floor = fleet.min_version(def_, id)
    if floor:
        below_min = not desired.version.at_least(floor.value())
    var bad_here = False
    for i in range(len(bad)):
        if bad[i] == desired.version:
            bad_here = True
    var updating = Bool(host) and Bool(host.value().beat.updating)
    var busy = fleet.is_busy_besides(service, id, now) or fleet.in_maintenance(id)
    var up_to_date = installed and host.value().beat.version == desired.version
    var deferred = False
    var until = fleet.deferred_until(service, id, desired.version, def_.defer_backoff)
    if until:
        deferred = now < until.value()
    var held = fleet.is_held(service, id)
    var quiet = fleet.is_quiet(now)
    var cordoned = fleet.cordoned_for_repair(id)
    var hold = Optional[Decision]()
    if held:
        hold = Optional[Decision](Decision.gate(Gate.HELD))
    elif quiet:
        hold = Optional[Decision](Decision.gate(Gate.QUIET))
    elif bad_here:
        hold = Optional[Decision](Decision.gate(Gate.BAD))
    elif below_min:
        hold = Optional[Decision](Decision.gate(Gate.BELOW_MIN_VERSION))
    elif updating:
        hold = Optional[Decision](Decision.gate(Gate.UPDATING))
    elif cordoned:
        hold = Optional[Decision](Decision.gate(Gate.CORDONED_FOR_REPAIR))
    elif busy:
        hold = Optional[Decision](Decision.gate(Gate.BUSY_ELSEWHERE))
    elif up_to_date:
        hold = Optional[Decision](Decision.skip(Skip.UP_TO_DATE))
    elif no_install_feature or installed_not_run:
        hold = Optional[Decision](Decision.skip(Skip.UNSUPPORTED))
    elif unpicked:
        hold = Optional[Decision](Decision.skip(unpicked.value()))
    elif not order:
        hold = Optional[Decision](Decision.skip(Skip.NO_DIGEST))
    # After the picks: a host no entry is picked for says why, whatever its daemon takes.
    elif rollback_unsupported:
        hold = Optional[Decision](Decision.skip(Skip.UNSUPPORTED))
    elif failed_here:
        hold = Optional[Decision](Decision.skip(Skip.FAILED_HERE))
    elif deferred:
        hold = Optional[Decision](Decision.skip(Skip.DEFERRED))
    var unreachable = (
        no_install_feature or installed_not_run or rollback_unsupported or Bool(unpicked) or not order
    )
    return Considered(hold^, order^, installed, unreachable)
