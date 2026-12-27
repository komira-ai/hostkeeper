# =============================================================================
# decide.mojo -- the reconciling decision: whether to tell one host to update, install or uninstall a service now.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/decide.rs. A pure function of the services, their desired states, the
# fleet the heartbeats built, the host and the time, decided per host and service. A host runs the services the
# coordinator assigns to it, and nothing else: a service not assigned to the host is never ordered, whether the host
# runs it or not, unless an operator's unassign ordered the host to uninstall it. A service the coordinator does not
# manage, a host an operator excluded, and a pair the fleet has no word of are `Skip.NOT_A_MEMBER`.
#
# An assigned service the host runs is told to update, and one it does not run is told to install, under the same rules,
# checked in this order: the quiet start; the host not already updating, not cordoned for repair, with no other service
# updating on it or ordered, and not in a maintenance turn; the host behind (a rollback is sent as a `force_rollback`);
# the host not having failed this very version; the host not within the wait of a deferral; in a host group, the order of
# installs; the update plan's gate (`stage_gate.gate`: the live rollouts of the other services, a pause, a free place of
# the current stage, the stage's wait); the stage's `max_updating` and `min_up`. A host moved into its group is told
# `Gate.MOVING` for every package before every rule but a halt, until the group's plans admit it. A version marked bad
# is ordered to nobody, and a desired version below the minimum version that applies to the host is held at
# `Gate.BELOW_MIN_VERSION`. An uninstall is ordered to a host that lists the service, is not assigned it, and has an
# uninstall intent for it, under the halt, the hold, the quiet start, the one update at a time on the host and the
# other services' live rollouts. A pair an operator holds is told nothing, after a halt and the membership check and
# before every numbered rule (`Gate.HELD`).
#
# The decision records nothing: the caller notes an order it returns with `Fleet.order` or `Fleet.order_uninstall`. An
# update goes out as the JSON reply too (`reply_of` maps it to `Reply.update`); an install and an uninstall go only as
# typed orders, and the JSON reply for them is nothing. A `Gate` is a rule that is closed at this moment and opens by
# itself or when something changes; a `Skip` is a question that does not apply. `decide_in` drops the reason;
# `decide_marked` is the only implementation of the rules.
#
# `decide_in` and `decide_why` hand over to `decide_marked`, which settles the service's membership, the move, the
# uninstall intent and the desired state, then hands the host to `_order_or_hold` or `_uninstall`.
# =============================================================================

from hostkeeper_wire import HostId, Outcome, Reply, Version

from hostkeeper_decide.consider import consider
from hostkeeper_decide.consts import INSTALL_FEATURE
from hostkeeper_decide.decide_types import Decision, Gate, Skip, reply_of
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Host
from hostkeeper_decide.install_order import uninstall_waits, waits
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.stage_gate import gate, uninstall_gate


def decide_in(
    services: Services, wants: SMap[Desired], service: String, fleet: Fleet, id: HostId, now: Int
) -> Reply:
    """What to tell the host `id` about `service` at `now`, given every service's desired state `wants` (by name), as
    the JSON reply says it: an update, or nothing. This is `decide_why` without the reason."""
    return reply_of(decide_why(services, wants, service, fleet, id, now))


def decide_why(
    services: Services, wants: SMap[Desired], service: String, fleet: Fleet, id: HostId, now: Int
) -> Decision:
    """The decision for the host `id` about `service` at `now`, with the rule that held when it is not an order, for a
    service none of whose versions is marked bad. `decide_in` drops the reason."""
    return decide_marked(services, wants, List[Version](), service, fleet, id, now)


def decide_marked(
    services: Services,
    wants: SMap[Desired],
    bad: List[Version],
    service: String,
    fleet: Fleet,
    id: HostId,
    now: Int,
) -> Decision:
    """`decide_why` for a service whose versions `bad` are marked bad: the only implementation of the rules."""
    var found = services.get(service)
    if not found:
        return Decision.skip(Skip.NOT_A_MEMBER)
    ref def_ = found.value()
    if def_.scope and fleet.holds_moving(id):
        return Decision.gate(Gate.MOVING)
    var excluded = fleet.is_excluded(service, id)
    var member = not excluded and fleet.is_assigned(def_, id)
    if not member and not excluded:
        var order_id = fleet.uninstall_order(service, id)
        if order_id:
            return _uninstall(services, def_, wants, fleet, id, order_id.value(), now)
    var want = wants.get(service)
    if not want:
        return Decision.skip(Skip.NO_DESIRED)
    if not member:
        return Decision.skip(Skip.NOT_A_MEMBER)
    return _order_or_hold(services, def_, want.value(), wants, bad, fleet, id, now)


def _order_or_hold(
    services: Services,
    def_: ServiceDef,
    want: Desired,
    wants: SMap[Desired],
    bad: List[Version],
    fleet: Fleet,
    id: HostId,
    now: Int,
) -> Decision:
    """The update or the install the host `id`, assigned `def_`, is told, or the first rule that holds it back: the
    rules before the plan (`consider`), a move whose uninstalls are not done, the order of installs, the plan's gate
    (not asked of a host admitted to the plan at this version), then the order, or `Skip.NO_DIGEST`."""
    var considered = consider(def_, want, bad, fleet, id, now)
    if considered.hold:
        return considered.hold.value().copy()
    if def_.scope and fleet.is_moving(id) and fleet.uninstalls_pending(services, id):
        return Decision.gate(Gate.MOVING)
    if not considered.installed and waits(services, def_, wants, fleet, id, now):
        return Decision.gate(Gate.INSTALL_ORDER)
    # A host admitted to the plan at this version has its place: it goes past the gate.
    var admitted_at = fleet.admitted_at(def_, id)
    var admitted = Bool(admitted_at) and admitted_at.value() == want.version
    var closed = gate(services, wants, def_, want, fleet, id, now)
    if closed and not admitted:
        return Decision.gate(closed.value())
    if considered.order:
        return considered.order.value().copy()
    return Decision.skip(Skip.NO_DIGEST)


def _uninstall(
    services: Services,
    def_: ServiceDef,
    wants: SMap[Desired],
    fleet: Fleet,
    id: HostId,
    order_id: String,
    now: Int,
) -> Decision:
    """The uninstall of `def_` the host `id` is ordered by `order_id`, or the first rule that holds it back: the host
    must still list the service, and the hold, the quiet start, the one thing at a time on the host, its failure or
    deferral of this uninstall (keyed by the version the host runs), an uninstall of a package of its group that goes
    before it and the other services' live rollouts hold it."""
    var service = def_.name
    var host = Optional[Host]()
    if fleet.lists(id, service):
        host = fleet.occupant(service, id)
    if not host:
        return Decision.skip(Skip.NOT_A_MEMBER)
    ref beat = host.value().beat
    var failed = False
    if beat.last_update:
        ref report = beat.last_update.value()
        if report.outcome == Outcome.FAILED and report.order_id:
            failed = report.order_id.value().as_str() == order_id
    if fleet.is_held(service, id):
        return Decision.gate(Gate.HELD)
    if fleet.is_quiet(now):
        return Decision.gate(Gate.QUIET)
    if beat.updating:
        return Decision.gate(Gate.UPDATING)
    if fleet.cordoned_for_repair(id):
        return Decision.gate(Gate.CORDONED_FOR_REPAIR)
    if fleet.is_busy_besides(service, id, now) or fleet.in_maintenance(id):
        return Decision.gate(Gate.BUSY_ELSEWHERE)
    if not fleet.announced(id, String(INSTALL_FEATURE)):
        return Decision.skip(Skip.UNSUPPORTED)
    if failed:
        return Decision.skip(Skip.FAILED_HERE)
    var until = fleet.deferred_until(service, id, beat.version, def_.defer_backoff)
    if until and now < until.value():
        return Decision.skip(Skip.DEFERRED)
    if uninstall_waits(services, def_, fleet, id):
        return Decision.gate(Gate.UNINSTALL_ORDER)
    # A host admitted to its move has its place in the group: it goes past the gate.
    var closed = uninstall_gate(services, wants, def_, fleet, id, now)
    if closed and not fleet.is_admitted(id):
        return Decision.gate(closed.value())
    return Decision.uninstall(order_id, beat.version.copy())
